#include "native_player.h"
#include <hilog/log.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <errno.h>
#include <cstring>
#include <cstdlib>
#include <chrono>
#include <algorithm>

#undef LOG_TAG
#define LOG_TAG "cam_player"
#define LOGI(...) OH_LOG_INFO(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)

NativePlayer &NativePlayer::instance() {
    static NativePlayer p;
    return p;
}

void NativePlayer::ensureDecoder(const std::string &surfaceId, bool mjpeg,
                                 const std::vector<uint8_t> &sps,
                                 const std::vector<uint8_t> &pps, int w, int h) {
    std::lock_guard<std::mutex> lk(mtx_);
    surfaceId_ = surfaceId;
    decoder_.stop();
    bool ok = decoder_.configure(surfaceId, sps, pps, w, h, mjpeg);
    if (!ok) { LOGE("decoder configure FAILED mjpeg=%{public}d", (int)mjpeg); return; }
    decoder_.start();
    cfgW_ = w;
    cfgH_ = h;
    LOGI("decoder ready mjpeg=%{public}d %{public}dx%{public}d", (int)mjpeg, w, h);
}

void NativePlayer::startRtsp(const std::string &surfaceId, const std::string &host,
                             int port, bool tunnel, bool tls, const std::string &password,
                             const std::string &cookie) {
    stop();
    ++mjpegGen_; // 切换到 RTSP：让残留的 MJPEG detach 线程立即退出
    {
        std::lock_guard<std::mutex> lk(mtx_);
        mjpegRunning_ = false;
        streamW_ = 0; streamH_ = 0;
    }
    // 先用占位尺寸配置 H264 解码器，握手拿到真实 SPS/PPS 后再 updateCodecConfig
    ensureDecoder(surfaceId, false, {}, {}, 1280, 720);

    // 音频：SDP 里带 m=audio 时，握手后创建 AAC 解码 + 渲染
    rtsp_.setAudioCallbacks(
        [this](const std::vector<uint8_t> &asc, int rate, int ch) {
            if (audio_.isRunning()) return;
            if (!audio_.canRetry()) return; // 退避窗口内，别每个 RTP 包都重建解码器
            if (!audio_.start(asc, rate, ch)) {
                LOGE("音频管线启动失败，3 秒后重试");
            }
        },
        [this](const uint8_t *aac, size_t len, int64_t pts) {
            audio_.feed(aac, len, pts);
        });

    rtsp_.start(host, port, tunnel, tls, password, cookie,
        /*onNal*/ [this](const uint8_t *nal, size_t len, bool key, int64_t pts) {
            decoder_.pushNal(nal, len, key, pts);
        },
        /*onCodec*/ [this](const std::vector<uint8_t> &sps, const std::vector<uint8_t> &pps) {
            decoder_.updateCodecConfig(sps, pps);
        },
        /*onStatus*/ [](int code, const std::string &msg) {
            LOGI("RTSP status code=%{public}d msg=%{public}s", code, msg.c_str());
        },
        /*onStreamInfo*/ [this](const std::vector<uint8_t> &sps, const std::vector<uint8_t> &pps,
                                int w, int h) {
            streamW_ = w; streamH_ = h;
            // 握手成功：若已有真实 SPS/PPS，重建解码器以确保用正确尺寸/config
            if (!sps.empty() && w > 0) {
                LOGI("stream info: rebuild decoder %{public}dx%{public}d", w, h);
                std::lock_guard<std::mutex> lk(mtx_);
                decoder_.stop();
                decoder_.configure(surfaceId_, sps, pps, w, h, false);
                decoder_.start();
            }
        });
}

void NativePlayer::startMjpeg(const std::string &surfaceId, const std::string &host,
                              int port, bool tls, const std::string &cookie,
                              const std::string &password) {
    stop();
    const uint64_t gen = ++mjpegGen_; // 作废旧代次的所有 detach 线程
    ensureDecoder(surfaceId, true, {}, {}, 1280, 720);
    {
        std::lock_guard<std::mutex> lk(mtx_);
        mjpegRunning_ = true;
        streamW_ = 0; streamH_ = 0;
    }

    // ── 音频：MJPEG 流本身没有音轨，另开一条 RTSP 隧道会话只为拿 track1 ──
    // 视频回调全部空实现（不参与解码），只要音频回调。
    rtsp_.setAudioCallbacks(
        [this](const std::vector<uint8_t> &asc, int rate, int ch) {
            if (audio_.isRunning()) return;
            if (!audio_.canRetry()) return; // 退避窗口内，别每个 RTP 包都重建解码器
            if (!audio_.start(asc, rate, ch)) {
                LOGE("音频管线启动失败，3 秒后重试");
            }
        },
        [this](const uint8_t *aac, size_t len, int64_t pts) {
            audio_.feed(aac, len, pts);
        });
    LOGI("MJPEG 模式：并行开启 RTSP 音频会话 host=%{public}s port=%{public}d", host.c_str(), port);
    rtsp_.start(host, port, /*tunnel=*/true, tls, password, cookie,
        /*onNal*/ [](const uint8_t *, size_t, bool, int64_t) {},
        /*onCodec*/ [](const std::vector<uint8_t> &, const std::vector<uint8_t> &) {},
        /*onStatus*/ [](int code, const std::string &msg) {
            LOGI("RTSP(audio-only) status code=%{public}d msg=%{public}s", code, msg.c_str());
        },
        /*onStreamInfo*/ [](const std::vector<uint8_t> &, const std::vector<uint8_t> &, int, int) {});

    // 线程入口禁止异常逃逸（terminate → abort 会直接杀掉 App）
    std::thread([this, host, port, tls, cookie, gen]() {
        try {
            mjpegLoop(host, port, tls, cookie, gen);
        } catch (const std::exception &e) {
            LOGE("mjpeg thread exception: %{public}s", e.what());
        } catch (...) {
            LOGE("mjpeg thread unknown exception");
        }
    }).detach();

    // 看门狗：隧道握手偶发失败（502/槽位占用）时音频会静默缺失，
    // 这里在 8s / 16s 各补一次握手，最多 2 次，避免无限重试打爆服务端槽位。
    // 带上 gen：重连后旧看门狗立即退出，不会给新会话补发多余的 SETUP。
    std::thread([this, host, port, tls, cookie, password, gen]() {
        for (int attempt = 1; attempt <= 2; ++attempt) {
            for (int i = 0; i < 80; ++i) {   // 8s
                if (!mjpegRunning_ || gen != mjpegGen_ || audio_.isRunning()) return;
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
            }
            if (!mjpegRunning_ || gen != mjpegGen_ || audio_.isRunning()) return;
            if (rtsp_.isRunning()) continue;  // 还在握手中，别打断
            LOGI("MJPEG 音频未起来，重试 RTSP 音频会话 #%{public}d", attempt);
            rtsp_.start(host, port, /*tunnel=*/true, tls, password, cookie,
                [](const uint8_t *, size_t, bool, int64_t) {},
                [](const std::vector<uint8_t> &, const std::vector<uint8_t> &) {},
                [](int code, const std::string &msg) {
                    LOGI("RTSP(audio-only) status code=%{public}d msg=%{public}s", code, msg.c_str());
                },
                [](const std::vector<uint8_t> &, const std::vector<uint8_t> &, int, int) {});
        }
    }).detach();
}

// ── chunked 解码 ──────────────────────────────────────────────
// 服务端 /video 返回 Transfer-Encoding: chunked。如果不解 chunk，
// chunk 长度行（十六进制文本 + CRLF）会被当成 JPEG 数据拼进帧里，
// 结果就是"能出画面但全是马赛克"。
struct ChunkState {
    size_t remaining = 0;
    bool done = false;
};

// 返回：>0 本次新增字节数；0 流结束；-1 致命错误；-2 暂无数据
static int pumpChunked(NetConn *conn, ChunkState &st, std::vector<uint8_t> &out,
                       std::vector<uint8_t> &ioBuf) {
    if (st.done) return 0;
    if (st.remaining == 0) {
        char line[64]; int n = 0;
        while (n < 63) {
            int r = net_read(conn, (uint8_t *)line + n, 1);
            if (r == -2) return -2;
            if (r <= 0) { st.done = true; return (r < 0) ? -1 : 0; }
            if (line[n] == '\n') { line[n] = 0; break; }
            if (line[n] != '\r') ++n;
        }
        size_t sz = (size_t)strtoul(line, nullptr, 16);
        if (sz == 0) { st.done = true; return 0; } // 末块
        st.remaining = sz;
    }
    size_t want = std::min<size_t>(st.remaining, ioBuf.size());
    int got = net_read(conn, ioBuf.data(), want);
    if (got == -2) return -2;
    if (got <= 0) { st.done = true; return (got < 0) ? -1 : 0; }
    out.insert(out.end(), ioBuf.begin(), ioBuf.begin() + got);
    st.remaining -= (size_t)got;
    if (st.remaining == 0) { // 吃掉 chunk 尾部的 CRLF
        uint8_t crlf[2];
        net_read(conn, crlf, 2);
    }
    return got;
}

// 从累积缓冲里切出一帧完整 JPEG。
// 优先用 multipart 头里的 Content-Length 精确切；缺失时才退回 FFD8/FFD9 扫描
// （4K JPEG 带 EXIF，里面可能还有嵌套的 JPEG 标记，扫描法不可靠）
static bool extractJpeg(std::vector<uint8_t> &acc, std::vector<uint8_t> &jpeg) {
    size_t hdrEnd = std::string::npos;
    for (size_t i = 0; i + 3 < acc.size() && i < 8192; ++i) {
        if (acc[i] == '\r' && acc[i + 1] == '\n' && acc[i + 2] == '\r' && acc[i + 3] == '\n') {
            hdrEnd = i; break;
        }
    }
    if (hdrEnd == std::string::npos) {
        if (acc.size() > 64 * 1024) acc.clear(); // 一堆垃圾，丢掉重来
        return false;
    }
    std::string head((const char *)acc.data(), hdrEnd);
    size_t clPos = head.find("Content-Length:");
    if (clPos == std::string::npos) clPos = head.find("content-length:");
    if (clPos != std::string::npos) {
        size_t v = (size_t)strtoul(head.c_str() + clPos + 15, nullptr, 10);
        if (v > 0) {
            size_t need = hdrEnd + 4 + v;
            if (acc.size() < need) return false; // 数据还没收全，等下一轮
            jpeg.assign(acc.begin() + hdrEnd + 4, acc.begin() + need);
            acc.erase(acc.begin(), acc.begin() + need);
            return jpeg.size() > 2;
        }
    }
    // 兜底：扫描 JPEG 起止标记
    size_t s = std::string::npos;
    for (size_t i = 0; i + 1 < acc.size(); ++i) {
        if (acc[i] == 0xFF && acc[i + 1] == 0xD8) { s = i; break; }
    }
    if (s == std::string::npos) {
        if (acc.size() > 64 * 1024) acc.clear();
        return false;
    }
    size_t e = std::string::npos;
    for (size_t i = s + 2; i + 1 < acc.size(); ++i) {
        if (acc[i] == 0xFF && acc[i + 1] == 0xD9) { e = i + 2; break; }
    }
    if (e == std::string::npos) {
        if (s > 0) acc.erase(acc.begin(), acc.begin() + s);
        return false;
    }
    jpeg.assign(acc.begin() + s, acc.begin() + e);
    acc.erase(acc.begin(), acc.begin() + e);
    return true;
}

// 从 JPEG 的 SOF0/SOF2 段读真实宽高（MJPEG 解码器必须按真实尺寸配置，
// 否则 surface buffer 尺寸不匹配 → 花屏/马赛克）
static bool jpegSize(const std::vector<uint8_t> &jpg, int &w, int &h) {
    size_t i = 2; // 跳过 SOI
    while (i + 9 < jpg.size()) {
        if (jpg[i] != 0xFF) { ++i; continue; }
        uint8_t marker = jpg[i + 1];
        if (marker == 0xD8 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) { i += 2; continue; }
        if (marker == 0xD9) break;
        size_t segLen = ((size_t)jpg[i + 2] << 8) | jpg[i + 3];
        if (segLen < 2) break;
        // SOF0..SOF3 / SOF5..SOF7 / SOF9..SOF11：段内 [len][precision][h][w]
        bool isSof = (marker >= 0xC0 && marker <= 0xC3) || (marker >= 0xC5 && marker <= 0xC7) ||
                     (marker >= 0xC9 && marker <= 0xCB);
        if (isSof && i + 9 < jpg.size()) {
            h = ((int)jpg[i + 5] << 8) | jpg[i + 6];
            w = ((int)jpg[i + 7] << 8) | jpg[i + 8];
            return w > 0 && h > 0;
        }
        i += 2 + segLen;
    }
    return false;
}

void NativePlayer::mjpegLoop(const std::string &host, int port, bool tls, const std::string &cookie,
                             uint64_t gen) {
    // 常见 MJPEG 端点，逐个尝试（服务端实现不同）
    static const char *kPaths[] = {"/video", "/mjpeg", "/mjpegstream", "/stream.mjpg", "/video.mjpg"};
    NetConn *conn = nullptr;
    bool chunked = false;
    for (const char *path : kPaths) {
        if (gen != mjpegGen_.load()) { return; } // 已被新会话取代，别再占服务端连接
        NetConn *c = net_connect(host, port, tls, 12000);
        if (gen != mjpegGen_.load()) {           // connect 期间发生了重连
            if (c != nullptr) net_close(c);
            return;
        }
        if (c == nullptr) {
            LOGE("mjpeg connect failed %{public}s:%{public}d", host.c_str(), port);
            return;
        }
        net_set_timeout(c, 8, 0);
        std::string req = std::string("GET ") + path + " HTTP/1.1\r\nHost: " + host + ":"
            + std::to_string(port) + "\r\n"
            + "User-Agent: CamStream-Harmony/1.0\r\nAccept: multipart/x-mixed-replace,image/jpeg,*/*\r\n"
            + (cookie.empty() ? "" : ("Cookie: " + cookie + "\r\n"))
            + "Connection: keep-alive\r\n\r\n";
        net_write(c, (const uint8_t *)req.data(), req.size());

        std::string head; char ch;
        while (head.size() < 4096) {
            int r = net_read(c, (uint8_t *)&ch, 1);
            if (r <= 0) break;
            head += ch;
            if (head.size() >= 4 && head.compare(head.size() - 4, 4, "\r\n\r\n") == 0) break;
        }
        bool ok = head.find(" 200") != std::string::npos &&
                  head.find("text/html") == std::string::npos &&
                  head.find("Connection Established") == std::string::npos;
        LOGI("mjpeg try %{public}s -> ok=%{public}d chunked=%{public}d",
             path, (int)ok, (int)(head.find("chunked") != std::string::npos));
        if (ok) {
            conn = c;
            chunked = head.find("chunked") != std::string::npos;
            break;
        }
        net_close(c);
    }
    if (conn == nullptr) { LOGE("mjpeg no endpoint available"); return; }
    {
        std::lock_guard<std::mutex> lk(mtx_);
        mjpegFd_ = net_fd(conn);
    }
    net_set_timeout(conn, 3, 0);

    std::vector<uint8_t> acc;      // 已解 chunk 的连续字节流
    std::vector<uint8_t> jpeg;
    std::vector<uint8_t> ioBuf(32768);
    ChunkState cs;
    acc.reserve(1024 * 1024);
    int frames = 0;
    while (mjpegRunning_.load() && gen == mjpegGen_.load()) {
        int got = 0;
        if (chunked) {
            got = pumpChunked(conn, cs, acc, ioBuf);
            if (got == -1) break;
            if (got == 0) { LOGI("mjpeg stream ended"); break; }
        } else {
            int n = net_read(conn, ioBuf.data(), ioBuf.size());
            if (n < 0) { if (n == -2) continue; break; }
            if (n == 0) break;
            acc.insert(acc.end(), ioBuf.begin(), ioBuf.begin() + n);
            got = n;
        }
        // 把缓冲里所有完整的帧都取出来投递
        while (extractJpeg(acc, jpeg)) {
            // 只有真实尺寸与解码器已配置尺寸不一致时才重建（首帧若一致就不闪断）
            int jw = 0, jh = 0;
            bool needRebuild = false;
            if (jpegSize(jpeg, jw, jh)) {
                bool sizeChanged = false;
                {
                    std::lock_guard<std::mutex> lk(mtx_);
                    streamW_ = jw; streamH_ = jh;
                    if (cfgW_ != jw || cfgH_ != jh) {
                        cfgW_ = jw; cfgH_ = jh;
                        sizeChanged = true;
                    }
                }
                needRebuild = sizeChanged;
            }
            if (needRebuild) {
                LOGI("mjpeg size changed -> %{public}dx%{public}d, rebuild decoder", jw, jh);
                ensureDecoder(surfaceId_, true, {}, {}, jw, jh);
            }
            decoder_.pushRawFrame(jpeg.data(), jpeg.size(), true, 0);
            if (++frames % 20 == 1) {
                LOGI("mjpeg frame #%{public}d size=%{public}zu %{public}dx%{public}d",
                     frames, jpeg.size(), jw, jh);
            }
        }
        if (acc.size() > 8 * 1024 * 1024) acc.clear(); // 异常流保护
    }
    /* 先摘掉 fd（让 stop() 不再碰它），再由本线程关闭连接。
       反过来先 close 再清 fd，中间窗口里 stop() 会对已关闭/被复用的 fd 做 shutdown。
       只有当前代次才允许清 fd，否则旧线程退出会摘掉新会话的 fd。 */
    {
        std::lock_guard<std::mutex> lk(mtx_);
        if (gen == mjpegGen_.load()) { mjpegFd_ = -1; }
    }
    net_close(conn);
    LOGI("mjpeg loop ended, frames=%{public}d", frames);
}

void NativePlayer::startHttp(const std::string &surfaceId, const std::string &host, int port,
                             bool tls, const std::string &cookie, const std::string &password,
                             const std::string &path) {
    stop();
    const uint64_t gen = ++httpGen_;
    {
        std::lock_guard<std::mutex> lk(mtx_);
        surfaceId_ = surfaceId;
        streamW_ = 0; streamH_ = 0;
        cfgW_ = 0; cfgH_ = 0;
        httpFd_ = -1;
    }
    /* 解码器先不建：fMP4 的 SPS/PPS 在 moov 的 avcC 里，没拿到之前
       用占位尺寸去 configure 反而要多重建一次（会闪一下黑屏）。 */
    httpRunning_ = true;
    LOGI("http fmp4 start %{public}s:%{public}d path=%{public}s tls=%{public}d",
         host.c_str(), port, path.c_str(), (int)tls);

    /* 音轨不再另开 RTSP 会话：fMP4 里就有 mp4a，自己解更省连接。
       多开一条会话会让服务端多认一个 client，手机端 HTTP 线程池占满后
       /api/state 排不上队，页面几十秒收不到状态就误判离线去重连。 */
    (void)password;

    std::thread([this, host, port, tls, cookie, path, gen]() {
        try {
            httpLoop(host, port, tls, cookie, path, gen);
        } catch (const std::exception &e) {
            LOGE("http thread exception: %{public}s", e.what());
        } catch (...) {
            LOGE("http thread unknown exception");
        }
    }).detach();
}

void NativePlayer::httpLoop(const std::string &host, int port, bool tls, const std::string &cookie,
                            const std::string &path, uint64_t gen) {
    Mp4Demuxer demux;   // 跨重连复用：reset() 只清解析状态，回调保持不变
    demux.setCallbacks(
        /* ── moov 解析完：拿真实参数集和分辨率建解码器 ── */
        [this](const Mp4InitInfo &info) {
            std::string sid;
            bool reuse = false;
            {
                std::lock_guard<std::mutex> lk(mtx_);
                sid = surfaceId_;
                /* 同一路流分片重连（moof 断了又接上）时分辨率不变，
                   重建解码器会让画面黑一下；只有参数集真变了才走 codec config */
                reuse = decoder_.isStarted() && cfgW_ == info.width && cfgH_ == info.height;
            }
            streamW_ = info.width;
            streamH_ = info.height;
            if (reuse) {
                decoder_.updateCodecConfig(info.sps, info.pps);
                LOGI("http fmp4 重连：沿用 %{public}dx%{public}d 解码器", info.width, info.height);
                return;
            }
            ensureDecoder(sid, false, info.sps, info.pps, info.width, info.height);
            LOGI("http fmp4 init %{public}dx%{public}d ts=%{public}u lenSize=%{public}d",
                 info.width, info.height, info.timescale, info.lengthSize);
        },
        /* ── 每个 sample：AVCC 长度前缀切成裸 NAL，逐个喂硬解 ── */
        [this, &demux](const Mp4Sample &s) {
            const int ls = demux.lengthSize();
            size_t pos = 0;
            bool key = s.key;
            int nals = 0;
            while (pos + (size_t)ls <= s.size) {
                size_t l = 0;
                for (int i = 0; i < ls; ++i) { l = (l << 8) | s.data[pos + i]; }
                pos += ls;
                if (l == 0 || pos + l > s.size) break;
                const uint8_t *nal = s.data + pos;
                const int nt = nal[0] & 0x1F;
                if (nt == 5) key = true;
                /* pushNal 内部把 SPS(7)/PPS(8) 截流到 codec config 路径，
                   其余帧进解码队列，所以整段丢进去即可 */
                decoder_.pushNal(nal, l, nt == 5, s.ptsUs);
                pos += l;
                ++nals;
            }
            if (nals == 0) {
                LOGE("sample 无有效 NAL size=%{public}zu lenSize=%{public}d", s.size, ls);
            }
        },
        /* ── 音频轨参数集：ASC 拿到就建 AAC 解码 + 渲染 ── */
        [this](const std::vector<uint8_t> &asc, int rate, int ch) {
            if (audio_.isRunning()) return;      // 重连时保持现有音频管线不重建
            if (!audio_.canRetry()) return;
            if (!audio_.start(asc, rate, ch)) {
                LOGE("HTTP 音频管线启动失败，3 秒后重试");
            } else {
                LOGI("HTTP 音频管线已启动 %{public}dHz %{public}dch asc=%{public}zu",
                     rate, ch, asc.size());
            }
        },
        /* ── 音频 sample：fMP4 里是裸 AAC（不带 ADTS），直接喂 ── */
        [this](const uint8_t *aac, size_t len, int64_t pts) {
            audio_.feed(aac, len, pts);
        });

    /**
     * 单次连接结束后必须自己重连。
     *
     * 服务端有个已实测到的行为：编码器重建时首连接只发完 initSeg（ftyp+moov）
     * 就关连接，5 秒只给 1KB。客户端如果就此收工，画面会一直黑着等服务端
     * 或看门狗来救（AVPlayer 通路就是因为不重连才表现为「卡一会儿」）。
     * 这里 200ms 起退避到 800ms，最多 50 轮，之后交给页面看门狗重载。
     */
    int attempt = 0;
    long totalChunks = 0;
    while (httpRunning_.load() && gen == httpGen_.load()) {
        demux.reset();
        NetConn *conn = net_connect(host, port, tls, 12000);
        if (conn == nullptr) {
            LOGE("http connect failed %{public}s:%{public}d", host.c_str(), port);
            if (++attempt > 6) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(500));
            continue;
        }
        net_set_timeout(conn, 8, 0);
    std::string req = std::string("GET ") + path + " HTTP/1.1\r\nHost: " + host + ":"
        + std::to_string(port) + "\r\n"
        + "User-Agent: CamStream-Harmony/1.0\r\nAccept: video/mp4,video/*,*/*\r\n"
        + (cookie.empty() ? "" : ("Cookie: " + cookie + "\r\n"))
        + "Connection: keep-alive\r\n\r\n";
    net_write(conn, (const uint8_t *)req.data(), req.size());

    std::string head;
    char ch;
    while (head.size() < 4096) {
        int r = net_read(conn, (uint8_t *)&ch, 1);
        if (r <= 0) break;
        head += ch;
        if (head.size() >= 4 && head.compare(head.size() - 4, 4, "\r\n\r\n") == 0) break;
    }
    if (head.find(" 200") == std::string::npos) {
        LOGE("http fmp4 bad status: %{public}.60s", head.c_str());
        net_close(conn);
        if (++attempt > 6) break;
        std::this_thread::sleep_for(std::chrono::milliseconds(500));
        continue;
    }
    const bool chunked = head.find("chunked") != std::string::npos;
    {
        std::lock_guard<std::mutex> lk(mtx_);
        if (gen == httpGen_.load()) { httpFd_ = net_fd(conn); }
    }
    net_set_timeout(conn, 3, 0);

    std::vector<uint8_t> acc;
    std::vector<uint8_t> ioBuf(65536);
    acc.reserve(512 * 1024);
    ChunkState cs;
    long chunks = 0;
    while (httpRunning_.load() && gen == httpGen_.load()) {
        int got = 0;
        if (chunked) {
            got = pumpChunked(conn, cs, acc, ioBuf);
            if (got == -1) { LOGE("http chunked error"); break; }
            if (got == 0) { LOGI("http fmp4 stream ended by peer"); break; }
        } else {
            int n = net_read(conn, ioBuf.data(), ioBuf.size());
            if (n < 0) { if (n == -2) continue; break; }
            if (n == 0) break;
            acc.insert(acc.end(), ioBuf.begin(), ioBuf.begin() + n);
            got = n;
        }
        if (got < 0) continue;                 // -2 超时：没有新数据，别重复喂
        ++chunks;
        demux.feed(acc.data(), acc.size());
        acc.clear();
        if (demux.samples() > 0 && chunks % 500 == 0) {
            LOGI("http fmp4 chunks=%{public}ld samples=%{public}ld",
                 chunks, demux.samples());
        }
    }
    {
        std::lock_guard<std::mutex> lk(mtx_);
        if (gen == httpGen_.load()) { httpFd_ = -1; }
    }
    net_close(conn);
    totalChunks += chunks;
    /* 这次连接正常出过数据 → 重连计数归零。服务端会周期性收尾连接
       （实测 15 秒~3 分钟一次，每次重连都算失败的话 50 次上限撑不过半小时） */
    if (chunks > 20) { attempt = 0; }
    if (!httpRunning_.load() || gen != httpGen_.load()) { break; }
    ++attempt;
    LOGI("http fmp4 连接结束 chunks=%{public}ld，第 %{public}d 次重连", chunks, attempt);
    if (attempt > 50) { LOGE("http 重连次数超限，交给页面看门狗"); break; }
    std::this_thread::sleep_for(std::chrono::milliseconds(attempt <= 3 ? 200 : 800));
    }   // while

    httpRunning_ = false;
    LOGI("http loop ended totalChunks=%{public}ld samples=%{public}ld",
         totalChunks, demux.samples());
}

void NativePlayer::stop() {
    rtsp_.stop();
    audio_.stop();   // 音频必须先于解码器停：否则渲染回调仍在消费 PCM
    {
        std::lock_guard<std::mutex> lk(mtx_);
        mjpegRunning_ = false;
        /* 只 shutdown 不 close：fd 由 mjpegLoop 线程自己关。
           旧代码这里 close 一次、线程末尾 net_close 又一次，重连瞬间会
           把被系统复用的新 fd 关掉，表现就是「切一次协议就断流」。 */
        if (mjpegFd_ >= 0) { shutdown(mjpegFd_, SHUT_RDWR); }
        /* HTTP 会话同理：先作废代次再打断阻塞读，线程退出时自己 net_close */
        httpRunning_ = false;
        ++httpGen_;
        if (httpFd_ >= 0) { shutdown(httpFd_, SHUT_RDWR); }
    }
    decoder_.stop();
    LOGI("player stopped");
}
