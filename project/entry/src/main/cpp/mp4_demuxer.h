#ifndef CAM_MP4_DEMUXER_H
#define CAM_MP4_DEMUXER_H

#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <vector>

/**
 * fMP4（分片 MP4）解封装器。
 *
 * 为什么自己写：服务端 /stream.mp4 是 fragmented MP4——moov 里 mvhd.duration=0，
 * 真实时长藏在每个 moof 的 tfdt/trun 里。系统 AVPlayer 不认这种「时长未知」的
 * 直播式 mp4，播到它自己算出的末尾（实测 ~21s）就发 completed，然后画面冻结。
 * 安卓端 ExoPlayer 有 FragmentedMp4Extractor，自己累加分片时长，所以不受影响；
 * 鸿蒙这边没有等价物，只能自己做一层——解析出 sample 直接喂给已有的 AVCodec
 * 硬解管线（见 native_player.cpp 的 startHttp）。
 *
 * 只做「够用」的部分：
 *   - 单视频轨（H.264，avcC 参数集）；音频轨的 sample 会占位跳过，不解析
 *   - 流式增量解析，边收边发，不缓存整个分片（4K 一段 mdat 好几 MB）
 *   - 时间戳以 tfdt.baseMediaDecodeTime 为准，trun 内逐 sample 累加 duration
 */
struct Mp4InitInfo {
    std::vector<uint8_t> sps;
    std::vector<uint8_t> pps;
    int width = 0;
    int height = 0;
    uint32_t timescale = 90000;
    int lengthSize = 4;   // AVCC 长度前缀字节数（1/2/4）
};

/** 一个 sample 的原始数据（AVCC 格式：长度前缀 + NAL，未转 Annex-B） */
struct Mp4Sample {
    const uint8_t *data;
    size_t size;
    int64_t ptsUs;
    bool key;
};

class Mp4Demuxer {
public:
    using InitCb = std::function<void(const Mp4InitInfo &)>;
    using SampleCb = std::function<void(const Mp4Sample &)>;
    /** 音频轨初始化：asc 是 AudioSpecificConfig，直接给 AudioPlayer::start 用 */
    using AudioInitCb = std::function<void(const std::vector<uint8_t> &asc, int sampleRate, int channels)>;
    using AudioSampleCb = std::function<void(const uint8_t *aac, size_t len, int64_t ptsUs)>;

    /**
     * 四个回调都可为空。
     *
     * 音频为什么也要自己解：HTTP 通路如果另开一条 RTSP 会话取声音，服务端
     * 会多认一个 client（/api/state 的 clients 从 3 涨到 4），手机端的 HTTP
     * 线程池被占满后连 /api/state 都排不上队，页面 15~60 秒收不到状态就判定
     * 离线去重连——表现为画面每隔几十秒黑一下。fMP4 里本来就有 mp4a 轨，
     * 自己解出来只占一个连接，和 AVPlayer 的行为一致。
     */
    void setCallbacks(InitCb onInit, SampleCb onSample,
                      AudioInitCb onAudioInit = nullptr, AudioSampleCb onAudioSample = nullptr);
    /** 清空所有状态（换连接/重连时调用，避免把上一段的 dts 累加带过来） */
    void reset();
    /** 追加收到的字节，粒度随意；内部按 box 边界切分并回调 */
    void feed(const uint8_t *data, size_t len);

    bool inited() const { return inited_; }
    int lengthSize() const { return lengthSize_; }
    long samples() const { return samples_; }
    /** 解析到的视频轨 track_id（0 表示还没解析到 moov） */
    uint32_t videoTrackId() const { return videoTrackId_; }
    /** moov 里是否出现过音频轨（上层据此决定要不要另开 RTSP 补音频） */
    bool hasAudio() const { return hasAudio_; }

private:
    struct SampleSpec {
        uint32_t trackId;
        uint32_t size;
        int64_t ptsUs;
        bool key;
    };

    void pump();
    void consumeSamples();
    void compact();
    /** box 头非法时向后找下一个已知 box，避免解析跑飞后一路读垃圾 */
    void resync();
    void handleBox(uint32_t type, uint64_t absStart, uint64_t headerLen,
                   const uint8_t *payload, size_t len);
    void parseMoov(const uint8_t *p, size_t n);
    void parseMvex(const uint8_t *p, size_t n);
    void parseTrak(const uint8_t *p, size_t n);
    void parseMoof(uint64_t absStart, const uint8_t *p, size_t n);
    void emitSample(const uint8_t *data, const SampleSpec &s);
    void emitAudio(const uint8_t *data, const SampleSpec &s);

    InitCb onInit_;
    SampleCb onSample_;
    AudioInitCb onAudioInit_;
    AudioSampleCb onAudioSample_;

    /* ── 收流缓冲 ──
       buf_[0] 对应的绝对流偏移是 bufAbs_，所有游标都用绝对偏移表示，
       这样 compact 时只改 bufAbs_，不用到处换算。 */
    std::vector<uint8_t> buf_;
    uint64_t bufAbs_ = 0;
    uint64_t parsePos_ = 0;   // 下一个待解析 box 头的绝对偏移
    uint64_t dataPos_ = 0;    // mdat 内下一个待发 sample 的绝对偏移

    std::deque<SampleSpec> pending_;
    bool mdatActive_ = false;

    /* ── moov 结果 ── */
    bool inited_ = false;
    bool hasAudio_ = false;
    uint32_t videoTrackId_ = 0;
    uint32_t timescale_ = 90000;
    int lengthSize_ = 4;
    std::vector<uint8_t> sps_;
    std::vector<uint8_t> pps_;
    int width_ = 0;
    int height_ = 0;

    /* ── 音频轨（mp4a/esds）── */
    uint32_t audioTrackId_ = 0;
    uint32_t audioTimescale_ = 44100;
    std::vector<uint8_t> audioAsc_;
    int audioRate_ = 0;
    int audioChannels_ = 0;

    /* ── mvex/trex 默认值（按 track_id 存，1 起） ── */
    struct Trex { uint32_t dur = 0; uint32_t size = 0; uint32_t flags = 0; };
    Trex trex_[8];

    /* ── 解码时间轴（timescale 单位）── */
    int64_t dtsTicks_ = 0;
    int64_t audioDtsTicks_ = 0;
    uint32_t lastDur_ = 0;

    long samples_ = 0;
    bool badStream_ = false;
};

#endif
