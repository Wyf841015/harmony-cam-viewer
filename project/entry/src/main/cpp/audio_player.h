#ifndef CAM_AUDIO_PLAYER_H
#define CAM_AUDIO_PLAYER_H

#include <multimedia/native_audio_channel_layout.h>
#include <multimedia/player_framework/native_avcodec_audiocodec.h>
#include <multimedia/player_framework/native_avcodec_base.h>
#include <multimedia/player_framework/native_avformat.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <ohaudio/native_audiorenderer.h>
#include <ohaudio/native_audiostreambuilder.h>
#include <ohaudio/native_audiostream_base.h>

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <mutex>
#include <thread>
#include <vector>

// RTSP/隧道音频：AAC(RTP, MPEG4-GENERIC) → OH_AudioCodec 解码 → OHAudio 渲染
// 说明：HTTP 模式走系统 AVPlayer 自带音频；这里只服务自研的原生拉流链路。
class AudioPlayer {
public:
    AudioPlayer();
    ~AudioPlayer();

    // asc: AudioSpecificConfig（SDP fmtp 里的 config 字段）
    bool start(const std::vector<uint8_t> &asc, int sampleRate, int channels);
    void stop();
    bool isRunning() const { return running_.load(); }
    /** 启动失败后的退避闸门：运行时返回 false；未运行时每 3 秒放行一次。
        防止解码器/渲染器创建失败时每个音频 RTP 包都重建一次。 */
    bool canRetry();
    /** 用 start() 保存的参数重试，失败仍走退避 */
    bool retryStart() { return start(asc_, sampleRate_, channels_); }

    // 投递一帧裸 AAC（不带 ADTS 头）
    void feed(const uint8_t *aac, size_t len, int64_t ptsUs);
    int decodedFrames() const { return decoded_.load(); }

private:
    void decodeLoop();
    void pushPcm(const uint8_t *pcm, size_t len);
    static OH_AudioData_Callback_Result onWriteData(OH_AudioRenderer *renderer, void *userData,
                                                    void *audioData, int32_t audioDataSize);
    // 创建/重建解码器：adts=是否给每帧套 ADTS 头；soft=是否使用软件解码器
    bool createCodec(bool adts, bool soft);
    // 用 ASC 里的 profile/freqIdx/channelConfig 给裸 AAC 套 7 字节 ADTS 头
    void buildAdts(const std::vector<uint8_t> &frame, std::vector<uint8_t> &out) const;

    OH_AVCodec *codec_ = nullptr;
    OH_AudioRenderer *renderer_ = nullptr;
    OH_AudioStreamBuilder *builder_ = nullptr;
    int sampleRate_ = 16000;
    int channels_ = 1;
    int64_t ptsUs_ = 0;

    // 解码模式：0=裸 AAC/平台解码器，1=ADTS/平台，2=ADTS/软件
    int mode_ = 0;
    int pushed_ = 0;          // 已推送帧数（用于判断“推了却不出帧”）
    int nextTry_ = 25;        // 达到该帧数仍无输出就升级模式
    // 从 ASC 解析出来的 ADTS 头参数
    int ascProfile_ = 1;      // audioObjectType - 1（AAC-LC = 1）
    int ascFreqIdx_ = 8;      // 16000Hz
    int ascChanCfg_ = 1;      // mono

    std::mutex mtx_;
    std::condition_variable cv_;
    std::deque<std::vector<uint8_t>> aacQ_;
    std::vector<uint8_t> asc_;
    std::thread thread_;
    std::atomic<bool> running_{false};

    // PCM 待播环形缓冲。
    // 旧实现是 vector + 读游标，消费到一定量就 erase 搬移整块（O(n)）；
    // 环形缓冲固定容量，读写下标回绕，不搬内存也不反复分配。
    class PcmRing {
    public:
        void push(const uint8_t *p, size_t n);
        size_t pop(uint8_t *out, size_t n);
        size_t available() const { return size_; }
        void clear() { head_ = tail_ = size_ = 0; }
        /* 采样帧字节数（S16LE 每帧 = 2×声道数）。溢出丢弃必须按它取整对齐：
           按字节丢会把 16-bit 采样切成两半，之后所有样本高低字节错位，
           正常 PCM 也会持续变成白噪音且无法自愈（4K 溢出频繁时必现）。 */
        void setFrameBytes(size_t b) { frameBytes_ = b > 0 ? b : 1; }

    private:
        std::vector<uint8_t> buf_;
        size_t head_ = 0;   // 读位置
        size_t tail_ = 0;   // 写位置
        size_t size_ = 0;   // 已存字节
        size_t frameBytes_ = 2;
    };

    std::mutex pcmMtx_;
    PcmRing pcm_;
    std::atomic<int> decoded_{0};
    // 统计计数改成成员：静态变量跨连接累积，重连后日志无法量化单次问题
    int cbCnt_{0}, emptyCnt_{0}, partialCnt_{0}, feedCnt_{0};
    size_t sumGot_{0}, sumNeed_{0};
    int inFail_{0}, outFail_{0}, inDbg_{0}, outDbg_{0};
    /** 下次允许重试启动的单调时刻（毫秒）。0 表示可立即尝试。 */
    std::atomic<int64_t> nextRetryMs_{0};
    // 累计因欠载补静音的字节数。旧实现用循环波形填充，4K 卡顿时被饿死的
    // 音频线程会产出刺耳电流音，这个计数是判断欠载严重度的关键指标。
    std::atomic<uint64_t> holdBytes_{0};
};

#endif
