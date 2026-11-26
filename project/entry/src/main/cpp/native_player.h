#ifndef CAM_NATIVE_PLAYER_H
#define CAM_NATIVE_PLAYER_H

#include "video_decoder.h"
#include "rtsp_client.h"
#include "audio_player.h"
#include "mp4_demuxer.h"
#include <cstdint>
#include <atomic>
#include <mutex>
#include <string>
#include <thread>

// 全局单例（一个播放页一个实例足够）
class NativePlayer {
public:
    static NativePlayer &instance();

    // 启动 RTSP（tunnel=true 走 8080 隧道，false 走 8554 直连；tls=true 走 TLS）
    void startRtsp(const std::string &surfaceId, const std::string &host, int port,
                   bool tunnel, bool tls, const std::string &password, const std::string &cookie);
    // 启动 MJPEG（HTTP GET /video，native 解析 JPEG 帧 → MJPEG 解码器）
    // 画面来自 MJPEG 流（不含音轨），音频另开一条 RTSP 隧道会话只取 track1
    void startMjpeg(const std::string &surfaceId, const std::string &host, int port,
                    bool tls, const std::string &cookie, const std::string &password);
    /**
     * 启动 HTTP 完整流（fragmented MP4，服务端 /stream.mp4）。
     *
     * 不走系统 AVPlayer：服务端 moov 里 mvhd.duration=0，AVPlayer 不认这种
     * 「时长未知」的分片流，播到它自己算的末尾（实测 ~21s）就 completed 冻结。
     * 这里自己解封装 moof/trun 拿 sample，直接喂 AVCodec 硬解，与 RTSP 同一条
     * 渲染管线，因此起播水位、时长、帧计数全部可控。
     */
    void startHttp(const std::string &surfaceId, const std::string &host, int port,
                   bool tls, const std::string &cookie, const std::string &password,
                   const std::string &path);
    void stop();

    int decodedFrames() const { return decoder_.decodedFrames(); }
    int audioFrames() const { return audio_.decodedFrames(); }
    int streamWidth() const { return streamW_; }
    int streamHeight() const { return streamH_; }

private:
    NativePlayer() : mjpegRunning_(false), mjpegFd_(-1), lastByte_(0),
                     httpRunning_(false), httpFd_(-1),
                     streamW_(0), streamH_(0), cfgW_(0), cfgH_(0) {}
    void ensureDecoder(const std::string &surfaceId, bool mjpeg,
                       const std::vector<uint8_t> &sps, const std::vector<uint8_t> &pps,
                       int w, int h);
    void mjpegLoop(const std::string &host, int port, bool tls, const std::string &cookie,
                   uint64_t gen);
    void httpLoop(const std::string &host, int port, bool tls, const std::string &cookie,
                  const std::string &path, uint64_t gen);

    VideoDecoder decoder_;
    RtspClient rtsp_;
    AudioPlayer audio_;
    std::mutex mtx_;
    /* 跨线程读写必须是原子量：普通 bool 编译器可以缓存进寄存器，
       极端情况下收流线程的 while 永远读到 true，循环退不出去 */
    std::atomic<bool> mjpegRunning_;
    /** 每次 startMjpeg 递增：旧的 detach 线程（收流 + 音频看门狗）发现代次变了
        就自行退出，避免快速重连时两个 mjpegLoop 同时写同一个 fd。 */
    std::atomic<uint64_t> mjpegGen_{0};
    /* 收流连接的 fd。所有权归 mjpegLoop 所在线程（它自己 net_close），
       stop() 只 shutdown 唤醒它，绝不 close —— 两处 close 会误关被复用的新 fd */
    int mjpegFd_;
    /* ── HTTP fMP4 会话（与 MJPEG 各自独立的代次，互不作废对方的线程）── */
    std::atomic<bool> httpRunning_;
    int httpFd_;                      // 同样只在 mtx_ 下读写；所有权归 httpLoop
    std::atomic<uint64_t> httpGen_{0};
    uint8_t lastByte_;
    std::string surfaceId_;
    /* volatile 不构成 memory barrier，跨线程读写仍是数据竞争（UB）。
       这些字段由收流线程写、UI 通过 getStats 读，必须用原子量。 */
    std::atomic<int> streamW_;
    std::atomic<int> streamH_;
    std::atomic<int> cfgW_;   // 解码器当前配置的宽高（用来判断是否需要重建）
    std::atomic<int> cfgH_;
};

#endif
