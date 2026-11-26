#include "video_decoder.h"
#include "base64.h"

#include <multimedia/player_framework/native_avcodec_videodecoder.h>
#include <multimedia/player_framework/native_avformat.h>
#include <native_window/external_window.h>
#include <hilog/log.h>

#include <thread>
#include <chrono>
#include <algorithm>
#include <ctime>

#undef LOG_TAG
#define LOG_TAG "cam_decoder"
#define LOGI(...) OH_LOG_INFO(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)

static const int64_t TIMEOUT_US = 50000; // 50ms：4K 单帧解码 30~80ms，10ms 会在突发时白丢新帧

/* ── 到达节奏驱动的摊平渲染（方案 B，performance-analyst 裁决）──
   服务端 RTP 时间戳按"标称帧率 × 帧计数"推进，pts 不携带真实出帧节奏，
   基于 pts 的平滑在此工况整体失效。改为客户端本地方案：
   - 同一轮 drain 里渲出 ≥2 帧 = 网络突发到达，按 EWMA 到达间隔摊开渲染；
   - hold 上限 200ms（直播场景延迟预算），超出立即渲染；
   - 相邻 due 至少隔一个 VSYNC（同 VSYNC 多缓冲只有最后一张上屏）；
   - pts 仅用于断流/跳变检测（回绕、重启时重置摊开调度）。 */
static const int64_t HOLD_MAX_NS = 200LL * 1000 * 1000;      // 突发摊平的延迟上限
static const int64_t MIN_DUE_SPACING_NS = 16666666LL;        // 一个 60Hz VSYNC
static const int SPREAD_MAX_DEPTH = 3;                       // 最多 hold 3 帧，防占满输出池
static const int64_t PACE_MAX_GAP_US = 2LL * 1000 * 1000;    // pts 跳变 > 2s 视为断流
static const int64_t EWMA_WINDOW_NS = 3LL * 1000 * 1000 * 1000; // 超过 3s 的到达间隔不进 EWMA

static int64_t steadyNowNs() {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000000000LL + ts.tv_nsec;
}

VideoDecoder::VideoDecoder()
    : codec_(nullptr), window_(nullptr), started_(false), mjpeg_(false),
      width_(0), height_(0), decodedFrames_(0), feedRunning_(false), configPending_(false),
      configSent_(false), queueLimit_(30) {}

VideoDecoder::~VideoDecoder() {
    stop();
}

bool VideoDecoder::configure(const std::string &surfaceId,
                             const std::vector<uint8_t> &sps,
                             const std::vector<uint8_t> &pps,
                             int width, int height, bool mjpeg) {
    std::lock_guard<std::mutex> life(lifeMtx_);
    mjpeg_ = mjpeg;
    width_ = width > 0 ? width : 1280;
    height_ = height > 0 ? height : 720;
    sps_ = sps;
    pps_ = pps;
    /* 队列背压按分辨率自适应：4K 一帧 H.264 解码耗时长、数据量大，
       30 帧队列会积压几百 MB 并让画面越拖越晚（卡顿感加剧）。
       4K 收紧到 8 帧、2K 12 帧、1080p 及以下 24 帧，优先追上实时画面。 */
    const int pixels = width_ * height_;
    if (pixels >= 3840 * 2160 * 0.8) queueLimit_ = 8;
    else if (pixels >= 2560 * 1440 * 0.8) queueLimit_ = 12;
    else queueLimit_ = 24;
    LOGI("queue limit %{public}zu for %{public}dx%{public}d", queueLimit_, width_, height_);

    /* 失败统一清理：configure 中途 return 时若不销毁已创建的 window/codec，
       反复切分辨率会累积 NativeWindow 句柄。调用方 ensureDecoder 在失败后
       直接返回不调 stop()，所以这里必须自清。 */
    auto fail = [this]() -> bool {
        if (codec_ != nullptr) { OH_VideoDecoder_Destroy(codec_); codec_ = nullptr; }
        if (window_ != nullptr) { OH_NativeWindow_DestroyNativeWindow(window_); window_ = nullptr; }
        return false;
    };

    uint64_t sid = 0;
    try { sid = std::stoull(surfaceId); }
    catch (...) { LOGE("invalid surfaceId: %{public}s", surfaceId.c_str()); return fail(); }

    int rc = OH_NativeWindow_CreateNativeWindowFromSurfaceId(sid, &window_);
    if (rc != 0 || window_ == nullptr) {
        // surface 可能正处于重建过渡态，重试一次再判失败
        LOGI("CreateNativeWindowFromSurfaceId rc=%{public}d, retry", rc);
        window_ = nullptr;
        std::this_thread::sleep_for(std::chrono::milliseconds(120));
        rc = OH_NativeWindow_CreateNativeWindowFromSurfaceId(sid, &window_);
    }
    if (rc != 0 || window_ == nullptr) {
        LOGE("CreateNativeWindowFromSurfaceId failed rc=%{public}d", rc);
        return fail();
    }

    const char *mime = mjpeg_ ? OH_AVCODEC_MIMETYPE_VIDEO_MJPEG
                              : OH_AVCODEC_MIMETYPE_VIDEO_AVC;
    codec_ = OH_VideoDecoder_CreateByMime(mime);
    if (codec_ == nullptr) {
        LOGE("CreateByMime failed mime=%{public}s", mime);
        return fail();
    }

    OH_AVFormat *fmt = OH_AVFormat_CreateVideoFormat(mime, width_, height_);
    if (fmt == nullptr) { LOGE("CreateVideoFormat failed"); return fail(); }

    if (!mjpeg_ && !sps_.empty() && !pps_.empty()) {
        std::vector<uint8_t> cfg = annex_b_nals({sps_, pps_});
        bool ok = OH_AVFormat_SetBuffer(fmt, OH_MD_KEY_CODEC_CONFIG, cfg.data(), cfg.size());
        LOGI("set CODEC_CONFIG %{public}d bytes ok=%{public}d", (int)cfg.size(), (int)ok);
    }
    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_VIDEO_ENABLE_LOW_LATENCY, 1);
    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_ENABLE_SYNC_MODE, 1); // 同步模式 API20+
    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_WIDTH, width_);
    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_HEIGHT, height_);
    /* 4K 高码率 IDR 帧可达 1MB 以上；默认输入 buffer 若小于帧大小，
       旧逻辑会把帧截断喂入（解码必失败）。显式申请 4MB 输入 buffer，
       保证任何一帧都能完整装下。 */
    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_MAX_INPUT_SIZE, 4 * 1024 * 1024);

    // 顺序必须为 Configure → SetSurface → Prepare（同步模式官方要求；
    // 先 SetSurface 再 Configure 在 API 20+ 会返回 AV_ERR_INVALID_STATE=8，永不渲染）
    OH_AVErrCode e = OH_VideoDecoder_Configure(codec_, fmt);
    OH_AVFormat_Destroy(fmt);
    if (e != AV_ERR_OK) { LOGE("Configure failed %{public}d", (int)e); return fail(); }
    e = OH_VideoDecoder_SetSurface(codec_, window_);
    if (e != AV_ERR_OK) { LOGE("SetSurface failed %{public}d", (int)e); return fail(); }
    e = OH_VideoDecoder_Prepare(codec_);
    if (e != AV_ERR_OK) { LOGE("Prepare failed %{public}d", (int)e); return fail(); }
    LOGI("configure ok %{public}dx%{public}d mjpeg=%{public}d", width_, height_, (int)mjpeg_);
    return true;
}

void VideoDecoder::start() {
    std::lock_guard<std::mutex> life(lifeMtx_);
    if (codec_ == nullptr || started_) return;
    OH_AVErrCode e = OH_VideoDecoder_Start(codec_);
    if (e != AV_ERR_OK) { LOGE("Start failed %{public}d", (int)e); return; }
    started_ = true;
    feedRunning_ = true;
    // csd 下发状态复位：新连接重新走「无输出超 1s 重发 csd」流程
    configSent_ = false;
    lastSeenDecoded_ = 0;
    lastDecChangeNs_ = steadyNowNs();
    // 平滑渲染状态复位：新连接重新统计
    lastPtsUs_ = -1;
    lastDrainNs_ = 0;
    ewmaIntervalNs_ = 0;
    spreadDueNs_ = 0;
    spreadDepth_ = 0;
    pacedCnt_ = 0;
    immCnt_ = 0;
    // 必须持有线程句柄：stop() 要 join，否则喂帧线程会拿着已销毁的
    // codec_ 指针继续 QueryInputBuffer → use-after-free → SIGABRT
    feedThread_ = std::thread(&VideoDecoder::feedLoop, this);
    LOGI("decoder started");
}

void VideoDecoder::stop() {
    std::lock_guard<std::mutex> life(lifeMtx_);
    started_ = false;
    feedRunning_ = false;
    cv_.notify_all();
    if (feedThread_.joinable()) feedThread_.join(); // 等喂帧线程彻底退出
    flushFrames();
    if (codec_ != nullptr) {
        OH_VideoDecoder_Stop(codec_);
        OH_VideoDecoder_Destroy(codec_);
        codec_ = nullptr;
    }
    if (window_ != nullptr) {
        OH_NativeWindow_DestroyNativeWindow(window_);
        window_ = nullptr;
    }
    LOGI("decoder stopped, frames=%{public}d", decodedFrames_.load());
}

void VideoDecoder::pushNal(const uint8_t *nal, size_t len, bool key, int64_t ptsUs) {
    if (!started_ || nal == nullptr || len == 0) return;
    // SPS(7)/PPS(8) 不能进解码帧队列：它们不产生解码输出，却会把输出 pts
    // FIFO 推错位（P1 缺陷修复），并白白占一个队列槽位。改走 codec config 路径。
    const int nalType = nal[0] & 0x1F;
    if (!mjpeg_ && (nalType == 7 || nalType == 8)) {
        /* 只在内容真正变化时才重新下发 codec config。
           服务端每个 GOP 的 IDR 前都带一份 SPS/PPS，如果每次都置 configPending_，
           feedLoop 就每秒往运行中的解码器塞一次 CODEC_DATA buffer——安卓客户端
           从不这样做（SPS/PPS 只缓存、尺寸没变就不动解码器），实测安卓同码率 4K
           流畅而鸿蒙 ~1fps，这是两端最大的行为差异。中途 CODEC_DATA 会让解码器
           重新解析参数集并可能丢掉直到下一个 IDR 的全部输出，GOP=1s 时表现
           恰好是渲染频率 ≈ 1fps。 */
        std::lock_guard<std::mutex> lk(mtx_);
        std::vector<uint8_t> &slot = (nalType == 7) ? sps_ : pps_;
        bool same = slot.size() == len && std::equal(nal, nal + len, slot.begin());
        slot.assign(nal, nal + len);
        if (!same && !sps_.empty() && !pps_.empty() && started_) {
            configPending_ = true;
            cv_.notify_one();
        }
        return;
    }
    DecFrame f;
    {
        std::lock_guard<std::mutex> lk(mtx_);
        /* IDR 前内联 SPS/PPS（标准 Annex-B 直播流做法，服务端本来就这么发）。
           真机实测海思 hi.vdec 在流断续/fatal error 后会丢失参数集
           （EVNT_PARAMETER_SETS_LOST → 永不输出直到重建），而我们把 SPS/PPS
           从码流里过滤掉只走 csd 路径——出错后解码器再也拿不到参数集。
           每个 IDR 前自带参数集让解码器每个 GOP 都重新武装，任何断流/
           出错后都能随下一个 IDR 自愈（安卓 MediaCodec 不需要，hi.vdec 需要）。
           pts 已改从输出 buffer 直读，SPS/PPS 入队不会再造成 FIFO 错位。 */
        if (!mjpeg_ && nalType == 5 && !sps_.empty() && !pps_.empty()) {
            f.data.push_back(0); f.data.push_back(0); f.data.push_back(0); f.data.push_back(1);
            f.data.insert(f.data.end(), sps_.begin(), sps_.end());
            f.data.push_back(0); f.data.push_back(0); f.data.push_back(0); f.data.push_back(1);
            f.data.insert(f.data.end(), pps_.begin(), pps_.end());
        }
        // 加 4 字节 Annex-B 起始码（安卓踩坑：裸 NAL 不转起始码 → 永不输出帧）
        f.data.push_back(0); f.data.push_back(0); f.data.push_back(0); f.data.push_back(1);
        f.data.insert(f.data.end(), nal, nal + len);
        f.ptsUs = ptsUs;
        f.key = key;
        applyBackpressure(std::move(f));
    }
    cv_.notify_one();
}

void VideoDecoder::pushRawFrame(const uint8_t *data, size_t len, bool key, int64_t ptsUs) {
    if (!started_ || data == nullptr || len == 0) return;
    DecFrame f;
    f.data.assign(data, data + len);
    f.ptsUs = ptsUs;
    f.key = key;
    std::lock_guard<std::mutex> lk(mtx_);
    applyBackpressure(std::move(f));
    cv_.notify_one();
}

/* 队列背压。策略：
   - 新关键帧直接清队接管：长时间停滞后最早恢复画面（旧行为丢新关键帧、
     继续解过期 P 帧，卡顿感被拉长好几秒）；
   - 队头是 P 帧时丢最老的 P 帧，画面逐步追实时；
   - 队头是关键帧且新来的是 P 帧：丢新 P 帧，保住 GOP 完整性。 */
void VideoDecoder::applyBackpressure(DecFrame &&f) {
    if (queue_.size() > queueLimit_) {
        if (f.key) {
            queue_.clear();
        } else if (!queue_.front().key) {
            queue_.pop_front();
        } else {
            return;
        }
    }
    queue_.push_back(std::move(f));
}

void VideoDecoder::updateCodecConfig(const std::vector<uint8_t> &sps,
                                     const std::vector<uint8_t> &pps) {
    if (sps.empty() || pps.empty()) return;
    {
        std::lock_guard<std::mutex> lk(mtx_);
        /* 与 pushNal 的 SPS/PPS 分支同一策略：内容没变就不下发。
           STAP-A 每个 GOP 都会触发 onCodec 回调，无条件置位会让 feedLoop
           每秒往运行中的解码器塞一次 CODEC_DATA（安卓只在尺寸变化时才动）。 */
        bool changed = sps.size() != sps_.size() || pps.size() != pps_.size() ||
                       !std::equal(sps.begin(), sps.end(), sps_.begin()) ||
                       !std::equal(pps.begin(), pps.end(), pps_.begin());
        if (!changed) return;
        sps_ = sps;
        pps_ = pps;
        configPending_ = true;
    }
    cv_.notify_one();
    // 尺寸可能变化；尺寸变化时重建解码器由上层判断（当前先记录）
    LOGI("codec config updated sps=%{public}zu pps=%{public}zu", sps.size(), pps.size());
}

void VideoDecoder::flushFrames() {
    std::lock_guard<std::mutex> lk(mtx_);
    queue_.clear();
    lastPtsUs_ = -1;
    spreadDepth_ = 0;
}

void VideoDecoder::onNewOutput(uint32_t index, int drainSeq) {
    ++decodedFrames_;  // 上报 fps 依赖此计数（漏掉会让服务端自适应码率误判并压到最低）
    /* pts 直接从输出 buffer 读（debug-specialist 根治方案）：
       不再维护投递 FIFO——FIFO 会因解码器内部丢帧、config 帧等永久错位。 */
    int64_t ptsUs = 0;
    OH_AVBuffer *buf = OH_VideoDecoder_GetOutputBuffer(codec_, index);
    if (buf != nullptr) {
        OH_AVCodecBufferAttr attr{0, 0, 0, 0};
        if (OH_AVBuffer_GetBufferAttr(buf, &attr) == AV_ERR_OK) ptsUs = attr.pts;
    }
    renderAt(index, ptsUs, drainSeq);
}

void VideoDecoder::renderAt(uint32_t index, int64_t ptsUs, int drainSeq) {
    /* A/B 裁决依据：安卓客户端 releaseOutputBuffer(idx, true) 零 hold 立即渲染，
       同码率 4K 流畅；鸿蒙 hold 摊平在 4K 低帧率下反而制造最多 200ms 额外延迟，
       且 hold 期间占用输出 buffer 反压解码器（输出池本就有限）。默认旁路，
       保留代码便于后续开关对比。 */
    static const bool PACE_ENABLED = false;
    int64_t nowNs = steadyNowNs();
    if (!PACE_ENABLED) {
        OH_VideoDecoder_RenderOutputBuffer(codec_, index);
        ++immCnt_;
        return;
    }
    // pts 断流/回绕检测：重置摊开调度（仅信号作用，不再据此排渲染时刻）
    if (ptsUs > 0 && lastPtsUs_ > 0 &&
        ((ptsUs - lastPtsUs_) > PACE_MAX_GAP_US || ptsUs < lastPtsUs_)) {
        spreadDepth_ = 0;
    }
    lastPtsUs_ = ptsUs;

    if (drainSeq == 0) {
        /* 本轮 drain 的第一帧：立即渲染，并以它为突发摊开的起点。 */
        OH_VideoDecoder_RenderOutputBuffer(codec_, index);
        spreadDueNs_ = nowNs;
        spreadDepth_ = 0;
        ++immCnt_;
        return;
    }
    /* 同一轮 drain 里的后续帧 = 网络突发到达的积压帧，按 EWMA 到达间隔摊开。 */
    int64_t intervalNs = ewmaIntervalNs_ > 0 ? ewmaIntervalNs_ : 33000000; // 默认 30fps 节奏
    int64_t dueNs = spreadDueNs_ + std::max(intervalNs, MIN_DUE_SPACING_NS);
    if (spreadDepth_ >= SPREAD_MAX_DEPTH || dueNs > nowNs + HOLD_MAX_NS) {
        /* hold 已达上限（防占满输出池）或超出 200ms 延迟预算：立即渲染。 */
        OH_VideoDecoder_RenderOutputBuffer(codec_, index);
        ++immCnt_;
        return;
    }
    OH_VideoDecoder_RenderOutputBufferAtTime(codec_, index, dueNs);
    spreadDueNs_ = dueNs;
    ++spreadDepth_;
    ++pacedCnt_;
    // 每 100 帧汇报一次平滑比例，验证突发吸收是否生效
    if (pacedCnt_ + immCnt_ >= 100 && (pacedCnt_ + immCnt_) % 100 == 0) {
        LOGI("render paced=%{public}d imm=%{public}d (节奏平滑比例 %{public}d%%)",
             pacedCnt_, immCnt_, pacedCnt_ * 100 / (pacedCnt_ + immCnt_));
    }
}

void VideoDecoder::feedLoop() {
    while (feedRunning_) {
        /* 先确认有没有工作，但不取帧：P3 修复——旧流程先 pop 帧再等
           input buffer，4K 突发时 buffer 10ms 等不到就把突发里的新帧白丢。
           现在 buffer 到手后才 pop，等不到就整帧留在队列里下次再推。 */
        bool hasConfig = false;
        bool hasFrame = false;
        // 在锁内就把 sps_/pps_ 序列化成局部副本：updateCodecConfig() 会并发改写
        // 这两个 vector，解锁后再读会与扩容/赋值产生数据竞争（花屏或崩溃）。
        std::vector<uint8_t> cfg;
        {
            std::unique_lock<std::mutex> lk(mtx_);
            cv_.wait_for(lk, std::chrono::milliseconds(20), [this] {
                return !feedRunning_ || configPending_ || !queue_.empty();
            });
            if (!feedRunning_) break;
            /* csd 兜底重发：真机实测海思 hi.vdec 解码器不从 Configure 阶段的
               OH_MD_KEY_CODEC_CONFIG 武装参数集（missing parameter sets、
               pps is null），必须在输入流里喂 CODEC_DATA。策略：
               - 超过 1 秒没有新的解码输出就重发一次（覆盖启动与 fatal error
                 后的重武装；正常出帧时永不触发）；
               - 配合 IDR 前内联 SPS/PPS，双保险。 */
            int64_t lockNowNs = steadyNowNs();
            int decNow = decodedFrames_.load();
            if (decNow != lastSeenDecoded_) {
                lastSeenDecoded_ = decNow;
                lastDecChangeNs_ = lockNowNs;
            } else if (lockNowNs - lastDecChangeNs_ > 1000000000LL &&
                       !sps_.empty() && !pps_.empty()) {
                configPending_ = true;
                lastDecChangeNs_ = lockNowNs;
            }
            if (configPending_) {
                hasConfig = true;
                configPending_ = false;
                cfg = annex_b_nals({sps_, pps_});
            }
            hasFrame = !queue_.empty();   // 只看不取，防止 buffer 超时白丢
        }
        // 既无新 config 也无帧：什么都不做（关键！原来这里投递 size=0 的空
        // buffer，导致 av_codec_service 疯狂报 ExtractCsdData failed 并打满 CPU）
        if (!hasConfig && !hasFrame) continue;

        // 输入：等 buffer（50ms），到手后才真正取帧
        uint32_t inIdx = 0;
        OH_AVErrCode e = OH_VideoDecoder_QueryInputBuffer(codec_, &inIdx, TIMEOUT_US);
        if (e == AV_ERR_OK) {
            bool pushed = false;
            OH_AVBuffer *buf = OH_VideoDecoder_GetInputBuffer(codec_, inIdx);
            if (buf != nullptr) {
                uint8_t *addr = OH_AVBuffer_GetAddr(buf);
                int cap = OH_AVBuffer_GetCapacity(buf);
                OH_AVCodecBufferAttr attr{0, 0, 0, 0};
                if (hasConfig && !mjpeg_) {
                    size_t n = std::min<size_t>(cfg.size(), static_cast<size_t>(cap));
                    if (addr && n > 0) {
                        memcpy(addr, cfg.data(), n);
                        attr.pts = 0; attr.size = static_cast<int32_t>(n);
                        attr.offset = 0; attr.flags = AVCODEC_BUFFER_FLAGS_CODEC_DATA;
                        OH_AVBuffer_SetBufferAttr(buf, &attr);
                        OH_VideoDecoder_PushInputBuffer(codec_, inIdx);
                        pushed = true;
                        configSent_ = true;
                        LOGI("codec config (csd) pushed %zu B", n);
                    }
                } else {
                    // buffer 已到手，此时才取帧（feedLoop 是唯一消费者，hasFrame 仍有效）
                    DecFrame frame;
                    {
                        std::lock_guard<std::mutex> lk(mtx_);
                        if (!queue_.empty()) {
                            frame = std::move(queue_.front());
                            queue_.pop_front();
                        }
                    }
                    // 输入 buffer 容量诊断：只打一次，用来确认 4K IDR 是否装得下
                    static bool capLogged = false;
                    if (!capLogged && cap > 0) {
                        capLogged = true;
                        LOGI("decoder input buffer capacity %{public}d B", cap);
                    }
                    if (!frame.data.empty() && addr && cap > 0) {
                        if (static_cast<size_t>(cap) < frame.data.size()) {
                            /* 装不下整帧：整帧丢弃（对齐安卓），绝不能截断喂入——
                               残缺 H.264 解码必然失败，后续 P 帧还会参考坏帧。 */
                            static int oversizeCnt = 0;
                            if (oversizeCnt++ < 5 || oversizeCnt % 100 == 0) {
                                LOGI("frame %{public}zu B > input cap %{public}d B, drop whole frame (n=%{public}d)",
                                     frame.data.size(), cap, oversizeCnt);
                            }
                        } else {
                            memcpy(addr, frame.data.data(), frame.data.size());
                            attr.pts = frame.ptsUs;
                            attr.size = static_cast<int32_t>(frame.data.size());
                            attr.offset = 0;
                            attr.flags = frame.key ? AVCODEC_BUFFER_FLAGS_SYNC_FRAME : AVCODEC_BUFFER_FLAGS_NONE;
                            OH_AVBuffer_SetBufferAttr(buf, &attr);
                            OH_VideoDecoder_PushInputBuffer(codec_, inIdx);
                            pushed = true;
                        }
                    }
                }
            }
            /* 拿到 buf 却没推数据时，必须把 buffer 还回去。
               旧代码这几条出口都没归还，输入端口几次就耗尽 →
               QueryInputBuffer 恒超时、画面停在最后一帧而音频还在响。 */
            if (!pushed) {
                static int dryRun = 0;
                if (dryRun++ < 3 || dryRun % 200 == 0) {
                    LOGI("input buffer returned empty (n=%{public}d)", dryRun);
                }
                OH_AVCodecBufferAttr zero{0, 0, 0, 0};
                if (buf != nullptr) { OH_AVBuffer_SetBufferAttr(buf, &zero); }
                OH_VideoDecoder_PushInputBuffer(codec_, inIdx);
            }
        } else if (e == AV_ERR_TIMEOUT || e == AV_ERR_TRY_AGAIN_LATER) {
            /* 没有可用输入 buffer：帧留在队列（P3），本轮直接进入输出 drain。
               日志 1/50 采样，避免同步写 hilog 本身拖慢解码。 */
            static int busyCnt = 0;
            if (busyCnt++ % 50 == 0) {
                LOGI("input buffer busy (err=%{public}d, n=%{public}d), keep frame", (int)e, busyCnt);
            }
        }

        // 输出：渲染所有可用帧。先更新到达间隔 EWMA（摊开节奏的依据）
        int64_t nowNs = steadyNowNs();
        if (lastDrainNs_ > 0) {
            int64_t iv = nowNs - lastDrainNs_;
            if (iv > 0 && iv < EWMA_WINDOW_NS) {
                ewmaIntervalNs_ = ewmaIntervalNs_ == 0
                    ? iv : (ewmaIntervalNs_ * 7 + iv * 3) / 10;
            }
        }
        lastDrainNs_ = nowNs;
        // 每 2s 打一次解码帧率（真机验证用：区分服务端出帧慢 vs 客户端解码慢）
        static int fpsLastCnt = 0;
        static int64_t fpsLastNs = 0;
        if (nowNs - fpsLastNs > 2000000000LL) {
            if (fpsLastNs > 0) {
                int dfps = (decodedFrames_.load() - fpsLastCnt) * 1000 /
                           (int)((nowNs - fpsLastNs) / 1000000LL);
                LOGI("decode fps=%{public}d total=%{public}d", dfps, decodedFrames_.load());
            }
            fpsLastCnt = decodedFrames_.load();
            fpsLastNs = nowNs;
        }
        uint32_t outIdx = 0;
        int guard = 0;
        int drainSeq = 0;
        while (OH_VideoDecoder_QueryOutputBuffer(codec_, &outIdx, 0) == AV_ERR_OK) {
            onNewOutput(outIdx, drainSeq++);
            if (++guard > 32) break;
        }
    }
    LOGI("feed loop exited, frames=%{public}d", decodedFrames_.load());
}
