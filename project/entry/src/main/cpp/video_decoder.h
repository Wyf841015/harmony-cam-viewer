#ifndef CAM_VIDEO_DECODER_H
#define CAM_VIDEO_DECODER_H

#include <multimedia/player_framework/native_avcodec_base.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <multimedia/player_framework/native_avbuffer_info.h>

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

// 一帧待解码数据：裸 NAL（内部转成 Annex-B 喂解码器）
struct DecFrame {
    std::vector<uint8_t> data; // Annex-B 格式（含 00 00 00 01）
    int64_t ptsUs;
    bool key;
};

class VideoDecoder {
public:
    VideoDecoder();
    ~VideoDecoder();

    // surfaceId（十进制字符串）→ NativeWindow → 绑定解码器输出
    bool configure(const std::string &surfaceId, const std::vector<uint8_t> &sps,
                   const std::vector<uint8_t> &pps, int width, int height, bool mjpeg);
    void start();
    void stop();

    // 投递一帧（裸 NAL，本类内部加起始码）；线程安全
    void pushNal(const uint8_t *nal, size_t len, bool key, int64_t ptsUs);
    // 投递原始帧（JPEG 等，不加起始码）
    void pushRawFrame(const uint8_t *data, size_t len, bool key, int64_t ptsUs);
    // SPS/PPS 变化时更新 codec config（run 阶段通过 CODEC_DATA flag 送）
    void updateCodecConfig(const std::vector<uint8_t> &sps, const std::vector<uint8_t> &pps);

    bool isStarted() const { return started_; }
    int decodedFrames() const { return decodedFrames_.load(); }

private:
    void feedLoop();
    void onNewOutput(uint32_t index, int drainSeq);
    void renderAt(uint32_t index, int64_t ptsUs, int drainSeq);
    void applyBackpressure(DecFrame &&f);
    void flushFrames();

    OH_AVCodec *codec_;
    OHNativeWindow *window_;
    std::atomic<bool> started_;
    bool mjpeg_;
    int width_;
    int height_;
    std::atomic<int> decodedFrames_;

    std::mutex mtx_;
    std::mutex lifeMtx_; // 保护 configure/start/stop 的生命周期，避免并发 join
    std::condition_variable cv_;
    std::deque<DecFrame> queue_;
    std::atomic<bool> feedRunning_;
    std::thread feedThread_;

    std::vector<uint8_t> sps_;
    std::vector<uint8_t> pps_;
    bool configPending_;
    /** 是否已通过流内 CODEC_DATA 下发过参数集（海思 hi.vdec 不从
        Configure 的 CODEC_CONFIG 武装参数集，必须走输入流 CODEC_DATA） */
    bool configSent_;
    /** csd 兜底重发依据：上次解码计数与变化时刻（>1s 无新输出则重发） */
    int lastSeenDecoded_ = 0;
    int64_t lastDecChangeNs_ = 0;
    /** 队列背压上限：按分辨率动态设置（4K 帧大，队列要短） */
    size_t queueLimit_;

    /* ── 到达节奏驱动的摊平渲染（performance-analyst 方案 B）──
       服务端 RTP pts 按"标称帧率 × 帧计数"推进，不携带真实节奏，
       基于 pts 的平滑在此工况失效。改用客户端本地到达节奏：
       同一轮 drain 渲出多帧 = 网络突发，按 EWMA 到达间隔摊开渲染。
       pts（从输出 buffer attr 直读，无 FIFO 错位问题）仅用于断流检测。 */
    int64_t lastPtsUs_ = -1;        // 断流/回绕检测
    int64_t lastDrainNs_ = 0;       // 上一轮 drain 时刻（算到达间隔）
    int64_t ewmaIntervalNs_ = 0;    // 到达间隔 EWMA（平滑突发摊开节奏）
    int64_t spreadDueNs_ = 0;       // 突发摊开的下一个预定渲染时刻
    int spreadDepth_ = 0;           // 当前已 hold 的帧数
    int pacedCnt_ = 0;              // 按预定时刻渲染的帧数（验证平滑生效）
    int immCnt_ = 0;                // 立即渲染（迟到/超限）的帧数
};

#endif
