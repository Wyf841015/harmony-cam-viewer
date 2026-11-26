#include "audio_player.h"
#include <hilog/log.h>
#include <algorithm>
#include <cstring>
#include <pthread.h>
#include <sched.h>
#include <chrono>

#undef LOG_TAG
#define LOG_TAG "cam_audio"
#define LOGI(...) OH_LOG_INFO(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)

// PCM 缓冲上限：约 300ms，超了就丢最老的（宁可丢音也不要越拖越远）
static const size_t PCM_MAX_BYTES = 16000 * 2 /*S16LE*/ * 2 /*双声道上限*/ / 3;

// 解码通路优先级：实测这台设备（API 26, hisi）的平台 AAC 解码器只吃 ADTS 封装，
// 喂裸 AAC 会“接受输入但永远不吐 PCM”（QueryOutputBuffer 恒定 AV_ERR_TRY_AGAIN_LATER）。
// 所以默认走 ADTS；裸 AAC 与软件解码器留作兜底，换了设备也能自愈。
struct CodecMode {
    bool adts;
    bool soft;
};
static const CodecMode kCodecModes[] = {
    {true, false},   // 0: ADTS + 平台解码器（默认，实测可用）
    {false, false},  // 1: 裸 AAC + 平台解码器（官方文档路径）
    {true, true},    // 2: ADTS + 软件解码器
};
static const int kCodecModeCount = (int)(sizeof(kCodecModes) / sizeof(kCodecModes[0]));

AudioPlayer::AudioPlayer() {}
AudioPlayer::~AudioPlayer() { stop(); }

bool AudioPlayer::canRetry() {
    if (running_.load()) return false;
    const int64_t now = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
    int64_t prev = nextRetryMs_.load();
    if (now < prev) return false;
    // CAS 保证只有一个调用方拿到本次重试窗口；失败后 3 秒才可再试
    if (!nextRetryMs_.compare_exchange_strong(prev, now + 3000)) return false;
    return true;
}

void AudioPlayer::PcmRing::push(const uint8_t *p, size_t n) {
    if (p == nullptr || n == 0) return;
    size_t cap = PCM_MAX_BYTES;
    if (buf_.size() != cap) { buf_.resize(cap); head_ = tail_ = size_ = 0; }
    if (n >= cap) {
        // 一次投递就超过容量：只保留最新的 cap 字节
        p += (n - cap);
        n = cap;
        head_ = tail_ = size_ = 0;
    }
    size_t overflow = (size_ + n > cap) ? (size_ + n - cap) : 0;
    if (overflow > 0) {        // 满了：丢最老的
        /* 白噪音根因修复：丢弃量必须向上取整到采样帧的整数倍。
           按字节丢会把 16-bit 采样拦腰截断，此后每个"样本"都是前后
           两帧的高低字节拼接 —— 解码完全正常的 PCM 也变成持续白噪音，
           且环形缓冲不重建就永远错位。4K 时音频线程被挤压、突发堆积
           溢出频繁，每次溢出约 50% 概率踩中。 */
        const size_t fb = frameBytes_;
        if (fb > 1) {
            overflow = ((overflow + fb - 1) / fb) * fb;
            if (overflow > size_) overflow = size_;
        }
        head_ = (head_ + overflow) % cap;
        size_ -= overflow;
        static std::atomic<int> ovfLog{0};
        if (ovfLog.fetch_add(1) < 3 || ovfLog.load() % 100 == 0) {
            LOGI("pcm ring overflow: dropped %{public}zu B (aligned to %{public}zu B frame)",
                 overflow, fb);
        }
    }
    size_t first = std::min(n, cap - tail_);
    memcpy(buf_.data() + tail_, p, first);
    if (n > first) memcpy(buf_.data(), p + first, n - first);
    tail_ = (tail_ + n) % cap;
    size_ += n;
}

size_t AudioPlayer::PcmRing::pop(uint8_t *out, size_t n) {
    if (out == nullptr || n == 0 || size_ == 0) return 0;
    size_t cap = buf_.size();
    if (cap == 0) return 0;
    size_t take = std::min(n, size_);
    size_t first = std::min(take, cap - head_);
    memcpy(out, buf_.data() + head_, first);
    if (take > first) memcpy(out + first, buf_.data(), take - first);
    head_ = (head_ + take) % cap;
    size_ -= take;
    return take;
}

OH_AudioData_Callback_Result AudioPlayer::onWriteData(OH_AudioRenderer *renderer, void *userData,
                                                     void *audioData, int32_t audioDataSize) {
    (void)renderer;
    auto *self = static_cast<AudioPlayer *>(userData);
    if (self == nullptr || audioData == nullptr || audioDataSize <= 0) {
        return AUDIO_DATA_CALLBACK_RESULT_INVALID;
    }
    uint8_t *out = static_cast<uint8_t *>(audioData);
    const size_t total = (size_t)audioDataSize;
    size_t copied = 0;
    {
        std::lock_guard<std::mutex> lk(self->pcmMtx_);
        copied = self->pcm_.pop(out, total);
    }

    /*
     * 4K 高码率时视频解码吃掉大量 CPU，音频解码线程会被饿死、PCM 环形缓冲
     * 被抽空（underrun）。旧实现在这里把「末尾波形循环复制」填满缺口：
     *   n = min(rest, copied); for (i=n; i<rest; i+=n) memcpy(...)
     * copied 很小时 n 也很小，等于把几个采样点以几百 Hz 反复重放 —— 就是
     * 用户听到的「刺耳电流音」。更糟的是它还把填充后的整块写回 lastBlock_，
     * 下次完全空拉时整块重放，噪音会一直持续。
     *
     * 正确做法：真实样本原样输出，尾部几毫秒线性淡出到 0，其余补静音。
     * 短促断音听感远好于高频周期噪声，且绝不产生自激。
     */
    if (copied < total) {
        if (copied > 0) {
            const size_t channels = self->channels_ > 0 ? (size_t)self->channels_ : 1;
            const size_t bytesPerFrame = 2 * channels; // S16LE 交错
            size_t fadeFrames = (size_t)(self->sampleRate_ * 3 / 1000); // 3ms 淡出
            const size_t availFrames = copied / bytesPerFrame;
            if (fadeFrames > availFrames) fadeFrames = availFrames;
            for (size_t f = 0; f < fadeFrames; ++f) {
                const float g = 1.0f - (float)f / (float)fadeFrames;
                for (size_t c = 0; c < channels; ++c) {
                    const size_t off = (availFrames - fadeFrames + f) * bytesPerFrame + c * 2;
                    int16_t v = 0;
                    memcpy(&v, out + off, sizeof(v));
                    v = (int16_t)((int32_t)v * g);
                    memcpy(out + off, &v, sizeof(v));
                }
            }
        }
        memset(out + copied, 0, total - copied); // 其余静音，绝不循环波形
        self->holdBytes_.fetch_add(total - copied);
    }

    // 统计：每次回调约 40ms，125 次约 5 秒汇总一次。
    // 计数为对象成员，重连后自动归零，便于量化单次连接。
    ++self->cbCnt_;
    self->sumGot_ += copied;
    self->sumNeed_ += total;
    if (copied == 0) ++self->emptyCnt_;
    if (copied > 0 && copied < total) ++self->partialCnt_;
    if (self->cbCnt_ <= 3 || self->cbCnt_ % 125 == 0) {
        int pct = self->sumNeed_ > 0 ? (int)(self->sumGot_ * 100 / self->sumNeed_) : 0;
        LOGI("renderer pull #%{public}d need=%{public}d got=%{public}zu | 累计 %{public}zu/%{public}zu = %{public}d%% 空拉=%{public}d 欠载=%{public}d 静音填充=%{public}lluB",
             self->cbCnt_, audioDataSize, copied, self->sumGot_, self->sumNeed_, pct,
             self->emptyCnt_, self->partialCnt_,
             (unsigned long long)self->holdBytes_.load());
    }
    return AUDIO_DATA_CALLBACK_RESULT_VALID;
}

void AudioPlayer::pushPcm(const uint8_t *pcm, size_t len) {
    if (pcm == nullptr || len == 0) return;
    // 声道数可能在运行中变化（解码器输出描述更新），每次按当前值对齐
    const size_t ch = channels_ > 0 ? (size_t)channels_ : 1;
    pcm_.setFrameBytes(2 * ch); // S16LE
    std::lock_guard<std::mutex> lk(pcmMtx_);
    pcm_.push(pcm, len);
}

void AudioPlayer::buildAdts(const std::vector<uint8_t> &frame, std::vector<uint8_t> &out) const {
    size_t frameLen = 7 + frame.size();
    out.resize(frameLen);
    out[0] = 0xFF;
    out[1] = 0xF1;  // MPEG-4, layer 0, protection absent
    out[2] = (uint8_t)(((ascProfile_ & 0x03) << 6) | ((ascFreqIdx_ & 0x0F) << 2) |
                       ((ascChanCfg_ >> 2) & 0x01));
    out[3] = (uint8_t)(((ascChanCfg_ & 0x03) << 6) | ((frameLen >> 11) & 0x03));
    out[4] = (uint8_t)((frameLen >> 3) & 0xFF);
    out[5] = (uint8_t)(((frameLen & 0x07) << 5) | 0x1F);
    out[6] = 0xFC;
    if (!frame.empty()) memcpy(out.data() + 7, frame.data(), frame.size());
}

bool AudioPlayer::createCodec(bool adts, bool soft) {
    if (codec_ != nullptr) {
        OH_AudioCodec_Stop(codec_);
        OH_AudioCodec_Destroy(codec_);
        codec_ = nullptr;
    }
    codec_ = OH_AudioCodec_CreateByMime(OH_AVCODEC_MIMETYPE_AUDIO_AAC, soft);
    if (codec_ == nullptr) {
        LOGE("CreateByMime AAC failed soft=%{public}d", (int)soft);
        return false;
    }
    OH_AVFormat *fmt = OH_AVFormat_Create();
    if (fmt == nullptr) { LOGE("AVFormat_Create failed"); return false; }
    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_AUD_SAMPLE_RATE, sampleRate_);
    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_AUD_CHANNEL_COUNT, channels_);
    OH_AVFormat_SetLongValue(fmt, OH_MD_KEY_CHANNEL_LAYOUT,
                             channels_ == 1 ? CH_LAYOUT_MONO : CH_LAYOUT_STEREO);
    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_AUDIO_SAMPLE_FORMAT, SAMPLE_S16LE);
    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_MAX_INPUT_SIZE, 8192);
    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_ENABLE_SYNC_MODE, 1);
    if (!asc_.empty()) {
        OH_AVFormat_SetBuffer(fmt, OH_MD_KEY_CODEC_CONFIG, asc_.data(), asc_.size());
    }
    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_AAC_IS_ADTS, adts ? 1 : 0);
    OH_AVErrCode e = OH_AudioCodec_Configure(codec_, fmt);
    OH_AVFormat_Destroy(fmt);
    if (e != AV_ERR_OK) { LOGE("AudioCodec Configure failed %{public}d", (int)e); return false; }
    e = OH_AudioCodec_Prepare(codec_);
    if (e != AV_ERR_OK) { LOGE("AudioCodec Prepare failed %{public}d", (int)e); return false; }
    e = OH_AudioCodec_Start(codec_);
    if (e != AV_ERR_OK) { LOGE("AudioCodec Start failed %{public}d", (int)e); return false; }

    // 输出描述能反映解码器有没有真正接受 ASC/参数（0 说明配置没生效）
    OH_AVFormat *of = OH_AudioCodec_GetOutputDescription(codec_);
    if (of != nullptr) {
        int32_t r = -1, c = -1, sf = -1;
        OH_AVFormat_GetIntValue(of, OH_MD_KEY_AUD_SAMPLE_RATE, &r);
        OH_AVFormat_GetIntValue(of, OH_MD_KEY_AUD_CHANNEL_COUNT, &c);
        OH_AVFormat_GetIntValue(of, OH_MD_KEY_AUDIO_SAMPLE_FORMAT, &sf);
        LOGI("codec ready adts=%{public}d soft=%{public}d out=%{public}dHz/%{public}dch/fmt%{public}d",
             (int)adts, (int)soft, r, c, sf);
        OH_AVFormat_Destroy(of);
    } else {
        LOGE("codec ready adts=%{public}d soft=%{public}d (no output description)",
             (int)adts, (int)soft);
    }
    return true;
}

bool AudioPlayer::start(const std::vector<uint8_t> &asc, int sampleRate, int channels) {
    stop();
    sampleRate_ = sampleRate > 0 ? sampleRate : 16000;
    channels_ = channels > 0 ? channels : 1;
    ptsUs_ = 0;
    asc_ = asc;
    mode_ = 0;
    pushed_ = 0;
    nextTry_ = 25;
    // 统计计数每次连接归零
    cbCnt_ = emptyCnt_ = partialCnt_ = feedCnt_ = 0;
    sumGot_ = sumNeed_ = 0;
    inFail_ = outFail_ = inDbg_ = outDbg_ = 0;

    // 解析 ASC：决定 ADTS 头的 profile / 采样率索引 / 声道配置
    if (asc_.size() >= 2) {
        int aot = (asc_[0] >> 3) & 0x1F;
        ascProfile_ = (aot >= 1 && aot <= 4) ? aot - 1 : 1;
        int fi = ((asc_[0] & 0x07) << 1) | ((asc_[1] >> 7) & 0x01);
        ascFreqIdx_ = (fi >= 0 && fi <= 12) ? fi : 8;
        int cc = (asc_[1] >> 3) & 0x0F;
        ascChanCfg_ = (cc > 0 && cc <= 7) ? cc : channels_;
        LOGI("ASC parsed aot=%{public}d profile=%{public}d freqIdx=%{public}d chanCfg=%{public}d",
             aot, ascProfile_, ascFreqIdx_, ascChanCfg_);
    }

    // ── 1) 创建渲染器（回调模式，低延迟）──
    OH_AudioStream_Result r = OH_AudioStreamBuilder_Create(&builder_, AUDIOSTREAM_TYPE_RENDERER);
    if (r != AUDIOSTREAM_SUCCESS || builder_ == nullptr) {
        LOGE("AudioStreamBuilder_Create failed %{public}d", (int)r);
        builder_ = nullptr;
        return false; // 此时还没有任何资源需要回收
    }
    OH_AudioStreamBuilder_SetSamplingRate(builder_, sampleRate_);
    OH_AudioStreamBuilder_SetChannelCount(builder_, channels_);
    OH_AudioStreamBuilder_SetSampleFormat(builder_, AUDIOSTREAM_SAMPLE_S16LE);
    OH_AudioStreamBuilder_SetEncodingType(builder_, AUDIOSTREAM_ENCODING_TYPE_RAW);
    OH_AudioStreamBuilder_SetLatencyMode(builder_, AUDIOSTREAM_LATENCY_MODE_FAST);
    /* 目标固定 40ms 回调间隔。写死 640 帧在 16kHz 是 40ms，但 48kHz 音轨
       只剩 13ms，回调频率翻 3 倍、CPU 唤醒开销陡增。按采样率换算帧数。 */
    const int framesPerCb = std::max(64, sampleRate_ * 40 / 1000);
    OH_AudioStream_Result fsr = OH_AudioStreamBuilder_SetFrameSizeInCallback(builder_, framesPerCb);
    if (fsr != AUDIOSTREAM_SUCCESS) {
        LOGE("SetFrameSizeInCallback(%{public}d) failed %{public}d", framesPerCb, (int)fsr);
    }
    OH_AudioStreamBuilder_SetRendererInfo(builder_, AUDIOSTREAM_USAGE_MUSIC);
    OH_AudioStreamBuilder_SetRendererWriteDataCallback(builder_, &AudioPlayer::onWriteData, this);
    r = OH_AudioStreamBuilder_GenerateRenderer(builder_, &renderer_);
    if (r != AUDIOSTREAM_SUCCESS || renderer_ == nullptr) {
        LOGE("GenerateRenderer failed %{public}d", (int)r);
        renderer_ = nullptr;
        stop(); // 回收已创建的 builder_，否则失败重试会累积句柄
        return false;
    }

    // ── 2) 创建 AAC 解码器（同步模式，默认 ADTS 封装）──
    if (!createCodec(kCodecModes[0].adts, kCodecModes[0].soft)) {
        stop(); // 同上：解码器创建失败时 renderer_/builder_ 必须一起回收
        return false;
    }

    running_ = true;
    thread_ = std::thread(&AudioPlayer::decodeLoop, this);
    // 4K 时视频解码线程吃满 CPU，音频解码若不提优先级就会被饿死 →
    // PCM 缓冲抽空 → underrun → 杂音。这里尽力提升；普通应用没有
    // CAP_SYS_NICE 时会失败，属预期，日志只打一次即可。
    {
        sched_param sp{};
        sp.sched_priority = sched_get_priority_max(SCHED_RR) - 1;
        int rc = pthread_setschedparam(thread_.native_handle(), SCHED_RR, &sp);
        if (rc != 0) {
            LOGI("音频解码线程提优先级失败(rc=%{public}d)，保持默认调度", rc);
        }
    }

    OH_AudioStream_Result sr = OH_AudioRenderer_Start(renderer_);
    if (sr != AUDIOSTREAM_SUCCESS) LOGE("AudioRenderer_Start failed %{public}d", (int)sr);

    LOGI("audio started %{public}dHz %{public}dch asc=%{public}zu bytes",
         sampleRate_, channels_, asc.size());
    return true;
}

void AudioPlayer::stop() {
    running_ = false;
    cv_.notify_all();

    /* 先停渲染器：OH_AudioRenderer_Stop 会等在途的 onWriteData 回调返回。
       回调里访问 pcm_/channels_/sampleRate_，必须等它静默后才能拆这些资源；
       顺序反过来会出现回调访问已销毁对象的 use-after-free。 */
    if (renderer_ != nullptr) {
        OH_AudioRenderer_Stop(renderer_);
        OH_AudioRenderer_Release(renderer_);
        renderer_ = nullptr;
    }
    if (thread_.joinable()) thread_.join(); // 解码线程用完 codec_ 后才能销毁
    if (builder_ != nullptr) {
        OH_AudioStreamBuilder_Destroy(builder_);
        builder_ = nullptr;
    }
    if (codec_ != nullptr) {
        OH_AudioCodec_Stop(codec_);
        OH_AudioCodec_Destroy(codec_);
        codec_ = nullptr;
    }
    {
        std::lock_guard<std::mutex> lk(mtx_);
        aacQ_.clear();
    }
    {
        std::lock_guard<std::mutex> lk(pcmMtx_);
        pcm_.clear();
    }
}

void AudioPlayer::feed(const uint8_t *aac, size_t len, int64_t ptsUs) {
    (void)ptsUs;
    int &feedCnt = feedCnt_;
    if (!running_ || aac == nullptr || len == 0 || len > 65536) {
        return;
    }
    if (++feedCnt <= 3 || feedCnt % 200 == 0) {
        LOGI("aac feed #%{public}d len=%{public}zu", feedCnt, len);
    }
    std::lock_guard<std::mutex> lk(mtx_);
    /* 背压：AAC 一帧 1024 采样 @16kHz = 64ms，40 帧就是 2.5 秒积压。
       4K 卡顿时解码线程被饿死，队列会一直堆到上限，声音越拖越晚且
       PCM 缓冲照样抽空。收紧到 12 帧（≈0.77s），宁可丢旧音也要跟住画面。 */
    // while 而非 if：突发堆积（如服务端一次性补发多帧）时要把队列收回到上限内，
    // 单帧 pop 会让队列继续膨胀、声音越拖越晚。
    while (aacQ_.size() >= 12) aacQ_.pop_front();
    aacQ_.emplace_back(aac, aac + len);
    cv_.notify_one();
}

void AudioPlayer::decodeLoop() {
    int &inFail = inFail_;
    int &outFail = outFail_;
    std::vector<uint8_t> wire;
    while (running_) {
        std::vector<uint8_t> frame;
        bool haveFrame = false;
        {
            std::unique_lock<std::mutex> lk(mtx_);
            if (aacQ_.empty()) {
                cv_.wait_for(lk, std::chrono::milliseconds(20), [this] {
                    return !running_ || !aacQ_.empty();
                });
            }
            if (!running_) break;
            if (!aacQ_.empty()) {
                frame = std::move(aacQ_.front());
                aacQ_.pop_front();
                haveFrame = true;
            }
        }

        if (haveFrame) {
            const std::vector<uint8_t> *payload = &frame;
            if (kCodecModes[mode_].adts) {
                buildAdts(frame, wire);
                payload = &wire;
            }
            uint32_t inIdx = 0;
            OH_AVErrCode e = OH_AudioCodec_QueryInputBuffer(codec_, &inIdx, 20000); // 官方示例 20ms
            if (e != AV_ERR_OK) {
                if (inFail++ < 5 || inFail % 100 == 0) {
                    LOGE("QueryInputBuffer failed code=%{public}d (n=%{public}d)", (int)e, inFail);
                }
            } else {
                OH_AVBuffer *ib = OH_AudioCodec_GetInputBuffer(codec_, inIdx);
                uint8_t *addr = ib ? OH_AVBuffer_GetAddr(ib) : nullptr;
                int cap = ib ? OH_AVBuffer_GetCapacity(ib) : 0;
                int &inDbg = inDbg_;
                if (addr != nullptr && cap > 0) {
                    size_t n = std::min<size_t>(payload->size(), (size_t)cap);
                    memcpy(addr, payload->data(), n);
                    OH_AVCodecBufferAttr attr;
                    memset(&attr, 0, sizeof(attr));
                    attr.pts = ptsUs_;
                    attr.size = (int32_t)n;
                    attr.offset = 0;
                    attr.flags = AVCODEC_BUFFER_FLAGS_NONE;
                    OH_AVBuffer_SetBufferAttr(ib, &attr);
                    ptsUs_ += 1024LL * 1000000LL / (sampleRate_ > 0 ? sampleRate_ : 16000);
                    OH_AVErrCode pe = OH_AudioCodec_PushInputBuffer(codec_, inIdx);
                    pushed_++;
                    if (inDbg < 3) {
                        inDbg++;
                        LOGI("in#%{public}d mode=%{public}d idx=%{public}u n=%{public}zu push=%{public}d "
                             "head=%{public}02x%{public}02x%{public}02x",
                             inDbg, mode_, inIdx, n, (int)pe, payload->size() > 0 ? (*payload)[0] : 0,
                             payload->size() > 1 ? (*payload)[1] : 0,
                             payload->size() > 2 ? (*payload)[2] : 0);
                    }
                } else {
                    if (inDbg < 3) {
                        inDbg++;
                        LOGE("in buffer unusable idx=%{public}u addr=%{public}p cap=%{public}d",
                             inIdx, (void *)addr, cap);
                    }
                    OH_AudioCodec_PushInputBuffer(codec_, inIdx);
                }
            }
        }

        // 取解码输出 → 送渲染。必须带真实超时：timeout=0 会一直 TRY_AGAIN。
        // 无新帧时不要反复用 50ms 长超时空查 4 次（一次循环白等 200ms，
        // 还会刷满 AVCodec 的 timeout warning 日志，本身就在拖慢系统）。
        // 有帧时查 4 次且只用短超时；无帧时查 1 次即可。
        const int outGuard = haveFrame ? 4 : 1;
        for (int guard = 0; running_ && guard < outGuard; ++guard) {
            uint32_t outIdx = 0;
            OH_AVErrCode e = OH_AudioCodec_QueryOutputBuffer(codec_, &outIdx, haveFrame ? 20000 : 1000);
            if (e == AV_ERR_STREAM_CHANGED) {
                OH_AVFormat *of = OH_AudioCodec_GetOutputDescription(codec_);
                if (of != nullptr) {
                    int32_t r = 0, c = 0, sfmt = 0;
                    OH_AVFormat_GetIntValue(of, OH_MD_KEY_AUD_SAMPLE_RATE, &r);
                    OH_AVFormat_GetIntValue(of, OH_MD_KEY_AUD_CHANNEL_COUNT, &c);
                    OH_AVFormat_GetIntValue(of, OH_MD_KEY_AUDIO_SAMPLE_FORMAT, &sfmt);
                    LOGI("codec output changed %{public}dHz %{public}dch fmt=%{public}d", r, c, sfmt);
                    OH_AVFormat_Destroy(of);
                }
                continue;
            }
            if (e != AV_ERR_OK) {
                if (outFail++ < 3 || outFail % 400 == 0) {
                    LOGI("QueryOutputBuffer no data code=%{public}d (n=%{public}d, mode=%{public}d)",
                         (int)e, outFail, mode_);
                }
                break;
            }
            OH_AVBuffer *ob = OH_AudioCodec_GetOutputBuffer(codec_, outIdx);
            if (ob != nullptr) {
                OH_AVCodecBufferAttr oa;
                memset(&oa, 0, sizeof(oa));
                OH_AVErrCode ge = OH_AVBuffer_GetBufferAttr(ob, &oa);
                int &outDbg = outDbg_;
                if (outDbg < 3) {
                    outDbg++;
                    LOGI("out#%{public}d mode=%{public}d getAttr=%{public}d size=%{public}d flags=0x%{public}x",
                         outDbg, mode_, (int)ge, (int)oa.size, (unsigned)oa.flags);
                }
                if (ge == AV_ERR_OK && oa.size > 0) {
                    uint8_t *pcm = OH_AVBuffer_GetAddr(ob);
                    if (pcm != nullptr) pushPcm(pcm + oa.offset, (size_t)oa.size);
                    decoded_++;
                    if (decoded_ <= 3 || decoded_ % 100 == 0) {
                        LOGI("aac decoded #%{public}d pcm=%{public}d bytes (mode=%{public}d)",
                             decoded_.load(), oa.size, mode_);
                    }
                }
            }
            OH_AudioCodec_FreeOutputBuffer(codec_, outIdx);
        }

        // ── 自适应升级：推了足够多帧却一帧 PCM 都没出，就换解码通路 ──
        if (running_ && decoded_.load() == 0 && pushed_ >= nextTry_ && mode_ < kCodecModeCount - 1) {
            mode_++;
            nextTry_ = pushed_ + 25;
            const CodecMode &m = kCodecModes[mode_];
            LOGE("推了 %{public}d 帧仍无 PCM → 升级解码模式 mode=%{public}d (adts=%{public}d soft=%{public}d)",
                 pushed_, mode_, (int)m.adts, (int)m.soft);
            if (!createCodec(m.adts, m.soft)) {
                LOGE("升级解码模式失败（保留原通路继续尝试）");
            }
        }
    }
    LOGI("audio decode loop exited, frames=%{public}d mode=%{public}d", decoded_.load(), mode_);
}
