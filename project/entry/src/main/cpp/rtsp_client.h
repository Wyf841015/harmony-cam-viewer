#ifndef CAM_RTSP_CLIENT_H
#define CAM_RTSP_CLIENT_H

#include "rtp_depacketizer.h"
#include "tls_support.h"
#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

// 状态回调
typedef std::function<void(int code, const std::string &msg)> RtspStatusCallback;
// 流信息回调（握手拿到 SPS/PPS/宽高后触发，上层据此配置解码器）
typedef std::function<void(const std::vector<uint8_t> &sps, const std::vector<uint8_t> &pps,
                           int width, int height)> StreamInfoCallback;
// 音频配置回调（SDP 里有 m=audio 时触发；asc = AudioSpecificConfig）
typedef std::function<void(const std::vector<uint8_t> &asc, int sampleRate, int channels)>
    AudioConfigCallback;
// 音频帧回调（AAC 裸帧，不带 ADTS）
typedef std::function<void(const uint8_t *aac, size_t len, int64_t ptsUs)> AudioFrameCallback;

class RtspClient {
public:
    RtspClient();
    ~RtspClient();

    // 连接并持续收流。tunnel=true 走 HTTP 隧道(8080)，false 走原生 RTSP(8554)
    // tls=true 时连接先做 TLS 握手（https 反代场景）
    // 阻塞式：内部起线程，start() 立即返回，状态经回调送出
    void start(const std::string &host, int port, bool tunnel, bool tls,
               const std::string &password, const std::string &cookie,
               NalCallback onNal, CodecConfigCallback onCodec,
               RtspStatusCallback onStatus, StreamInfoCallback onStreamInfo);
    void stop();

    // 音频回调（可选）：SDP 有音频轨时才会触发
    void setAudioCallbacks(AudioConfigCallback onCfg, AudioFrameCallback onFrame) {
        onAudioCfg_ = onCfg;
        onAudioFrame_ = onFrame;
    }

    bool isRunning() const { return running_; }

private:
    void runLoop();
    void runLoopImpl();
    bool openSockets();
    void closeSockets();
    bool doHandshake(std::string &spsOut, std::string &ppsOut, int &w, int &h);

    // 发送 RTSP 请求：原生直连写 TCP；隧道新建 POST 连接
    bool sendRequest(const std::string &method, const std::string &url,
                     const std::string &extraHeaders, const std::string &session,
                     std::string &responseOut);
    std::string buildRequest(const std::string &method, const std::string &url,
                             const std::string &extraHeaders, const std::string &session);
    bool sendRtspBytes(const std::string &req);
    // 从 GET/直连通道读一条 RTSP 响应（跳过 RTP 交织数据）
    bool readResponse(int expectCSeq, std::string &responseOut);
    // 播放中读响应：边读边把交错 RTP 帧派发下去，不丢画面
    bool readResponseStreaming(int expectCSeq, std::string &responseOut, int timeoutMs);
    // 播放中发请求（用 readResponseStreaming 收响应）
    bool sendRequestStreaming(const std::string &method, const std::string &url,
                              const std::string &extraHeaders, const std::string &session,
                              std::string &responseOut);
    // 派发一个交错帧到对应通道
    void dispatchInterleaved(const uint8_t *pkt, size_t len, int channel);
    // 解析 SDP 中的音频轨，成功返回 true
    bool parseAudioSdp(const std::string &sdp);
    // SETUP 音频轨（track1）
    bool setupAudioTrack(const std::string &baseUrl, bool useStreaming = false);
    // SDP 无音频轨时：播放几秒唤醒相机端麦克风，再补 DESCRIBE + SETUP
    void upgradeAudio();
    void startAudioOnce();
    // 读隧道数据（解 chunked）
    int readTunnelData(uint8_t *buf, size_t len);
    // 解一个音频 RTP 包（channel 2）：AU-header(13bit size) + AAC 裸帧
    void handleAudioRtp(const uint8_t *pkt, size_t len);

    std::string basicAuth() const;

    std::string host_;
    int port_;
    bool tunnel_;
    bool tls_;
    std::string password_;
    std::string cookie_;
    std::string sid_;          // 隧道会话 cookie
    std::string session_;      // RTSP Session
    int cseq_;

    /** stop() 在主线程 shutdown、runLoop 在工作线程 close，
        用同一把锁把「取指针→shutdown/close」配对串行化，
        避免 shutdown 拿到已被 close 释放的悬空指针。 */
    std::mutex connMtx_;
    NetConn *conn_ = nullptr;
    bool chunked_;
    size_t chunkRemaining_;
    /** chunk 长度行跨段恢复缓存：行读了一半遇到超时返回 -2 时，
        已消费的字符存在这里，下次调用续读（否则数字丢失 → 解析失步）。
        lineLen_ = -1 表示当前没有未完成的行。 */
    char chunkLineBuf_[16];
    int chunkLineLen_ = -1;
    /** readResponseStreaming 退出时未消费的流数据（含 RTP）。
        必须移交给 runLoop 主循环继续解析——局部缓冲直接丢弃会造成
        字节缺口 → RTP seq 断档 → 整个 IDR 被判 broken 丢弃。 */
    std::vector<uint8_t> pendingStream_;
    /** 派发层视频 seq 连续性追踪（诊断：缺口产生在解析层还是解包层） */
    int lastDispatchSeq_ = -1;
    /** 服务端出帧率统计（RTP 时间戳变化 = 新帧） */
    uint32_t lastDispatchTs_ = 0;
    int serverFrameCnt_ = 0;
    int serverPktCnt_ = 0;
    int64_t lastRateNs_ = 0;
    std::atomic<bool> running_;
    std::thread thread_;   // 必须 joinable：stop() 要等线程真正退出再拆解码器

    RtpDepacketizer depacketizer_;
    RtspStatusCallback onStatus_;
    StreamInfoCallback onStreamInfo_;
    AudioConfigCallback onAudioCfg_;
    AudioFrameCallback onAudioFrame_;
    std::string audioControl_;  // 音频轨 control（如 track1）
    std::string audioSession_;
    bool hasAudio_ = false;
    bool audioStarted_ = false;  // 音频管线是否已通知上层启动（防止重复 start）
    int audioRtpCnt_ = 0;       // 已收到的音频 RTP 包数（判断唤醒是否成功）
    std::atomic<int> audioOkCnt_{0};  // 成功解析的 AU 数（成员，跨连接可归零）
    int audioBadCnt_ = 0;
    /** 音频 RTP seq 连续性追踪：量化 4K 突发拥堵时音频丢包规模 */
    int audioLastSeq_ = -1;
    int audioGapCnt_ = 0;
    int audioChannel_ = 2;      // 由 SETUP 响应头覆盖
    int videoChannel_ = 0;
    int audioPt_;               // 由 SDP 覆盖
    int audioRate_ = 16000;
    int audioCh_ = 1;
    std::vector<uint8_t> audioAsc_;
};

#endif
