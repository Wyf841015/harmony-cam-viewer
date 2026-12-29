#include "audio_encoder.h"

#include <multimedia/player_framework/native_avcodec_audiocodec.h>
#include <multimedia/player_framework/native_avcodec_base.h>
#include <multimedia/player_framework/native_avformat.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <multimedia/native_audio_channel_layout.h>
#include <hilog/log.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <queue>
#include <mutex>

#undef LOG_DOMAIN
#define LOG_DOMAIN 0x0000
#define LOGI(...) OH_LOG_INFO(LOG_APP, "CamStreamAac: " __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, "CamStreamAac: " __VA_ARGS__)

struct AacEncoderImpl {
  OH_AVCodec* codec = nullptr;
  AacEncodedCallback cb;
  std::atomic<bool> running{false};

  // onNeedInputBuffer 回调把可用槽位放入队列，writePcm 从队列取
  std::mutex inMutex;
  std::queue<uint32_t> inIndices;
  std::queue<OH_AVBuffer*> inBuffers;

  // 不足一帧的 PCM 暂存（AAC-LC 一帧 = 采样率 * 0.02 个采样点）
  std::mutex pcmMutex;
  std::vector<uint8_t> pcm;
  size_t frameBytes = 640;     // 16000Hz * 0.02 * 1ch * 2B
  int sampleRate = 16000;
  int channels = 1;
  uint64_t samplesWritten = 0;  // 每声道采样点累计

  std::mutex ascMutex;
  std::vector<uint8_t> audioSpecificConfig;
};

static void OnAacError(OH_AVCodec* /*codec*/, int32_t code, void* /*userData*/) {
  LOGE("aac error: %{public}d", code);
}

static void OnAacFormatChanged(OH_AVCodec* /*codec*/, OH_AVFormat* format, void* userData) {
  // 华为 Hisi AAC 编码器把 AudioSpecificConfig 放在 output format 的
  // OH_MD_KEY_CODEC_CONFIG 里（不是 output buffer 的 CODEC_DATA flag）。
  // 之前这里为空，导致 asc() 一直返回 0 字节，SDP/fMP4 都拿不到音轨。
  AacEncoderImpl* impl = static_cast<AacEncoderImpl*>(userData);
  if (impl == nullptr || format == nullptr) { return; }
  uint8_t* addr = nullptr;
  size_t size = 0;
  if (OH_AVFormat_GetBuffer(format, OH_MD_KEY_CODEC_CONFIG, &addr, &size) && addr != nullptr && size > 0) {
    std::lock_guard<std::mutex> lock(impl->ascMutex);
    impl->audioSpecificConfig.assign(addr, addr + size);
    LOGI("ASC from format %{public}zu bytes", size);
  }
}

static void OnAacNeedInput(OH_AVCodec* /*codec*/, uint32_t index,
                           OH_AVBuffer* buffer, void* userData) {
  AacEncoderImpl* impl = static_cast<AacEncoderImpl*>(userData);
  if (impl == nullptr || buffer == nullptr) { return; }
  std::lock_guard<std::mutex> lock(impl->inMutex);
  impl->inIndices.push(index);
  impl->inBuffers.push(buffer);
}

static void OnAacNewOutput(OH_AVCodec* codec, uint32_t index,
                           OH_AVBuffer* buffer, void* userData) {
  AacEncoderImpl* impl = static_cast<AacEncoderImpl*>(userData);
  if (impl == nullptr || buffer == nullptr) {
    if (codec != nullptr) { OH_AudioCodec_FreeOutputBuffer(codec, index); }
    return;
  }
  OH_AVCodecBufferAttr attr{};
  OH_AVBuffer_GetBufferAttr(buffer, &attr);
  AacEncodedFrame frame;
  frame.config = (attr.flags & AVCODEC_BUFFER_FLAGS_CODEC_DATA) != 0;
  const uint8_t* data = OH_AVBuffer_GetAddr(buffer);
  if (data != nullptr && attr.size > 0) {
    frame.data.assign(data, data + attr.size);
    if (frame.config) {
      std::lock_guard<std::mutex> lock(impl->ascMutex);
      impl->audioSpecificConfig = frame.data;
      LOGI("ASC %{public}zu bytes", frame.data.size());
    }
    if (impl->cb) { impl->cb(frame); }
  }
  OH_AudioCodec_FreeOutputBuffer(codec, index);
}

AacEncoder::AacEncoder() : impl_(new AacEncoderImpl()) {}
AacEncoder::~AacEncoder() { stop(); delete impl_; }

bool AacEncoder::isRunning() const { return impl_->running.load(); }

std::vector<uint8_t> AacEncoder::asc() const {
  std::lock_guard<std::mutex> lock(impl_->ascMutex);
  return impl_->audioSpecificConfig;
}

bool AacEncoder::start(int sampleRate, int channels, int bitrate, AacEncodedCallback cb) {
  if (impl_->running.load()) { return true; }
  if (sampleRate <= 0 || channels <= 0 || bitrate <= 0) { return false; }

  impl_->codec = OH_AudioCodec_CreateByMime(OH_AVCODEC_MIMETYPE_AUDIO_AAC, true);
  if (impl_->codec == nullptr) {
    LOGE("CreateByMime failed");
    return false;
  }

  OH_AVFormat* format = OH_AVFormat_Create();
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_AUD_CHANNEL_COUNT, channels);
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_AUD_SAMPLE_RATE, sampleRate);
  OH_AVFormat_SetLongValue(format, OH_MD_KEY_BITRATE, static_cast<int64_t>(bitrate));
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_AUDIO_SAMPLE_FORMAT,
                          static_cast<int32_t>(OH_BitsPerSample::SAMPLE_S16LE));
  OH_AVFormat_SetLongValue(format, OH_MD_KEY_CHANNEL_LAYOUT,
                           static_cast<int64_t>(channels == 1
                             ? OH_AudioChannelLayout::CH_LAYOUT_MONO
                             : OH_AudioChannelLayout::CH_LAYOUT_STEREO));
  // 每 20ms 一帧：采样率 * 0.02；单声道 S16LE
  impl_->frameBytes = static_cast<size_t>(sampleRate * 0.02) * channels * sizeof(int16_t);
  if (impl_->frameBytes == 0) {
    LOGE("invalid frameBytes (sampleRate=%{public}d, channels=%{public}d)", sampleRate, channels);
    return false;
  }
  impl_->sampleRate = sampleRate;
  impl_->channels = channels;
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_MAX_INPUT_SIZE,
                          static_cast<int32_t>(impl_->frameBytes));

  int32_t ret = OH_AudioCodec_Configure(impl_->codec, format);
  OH_AVFormat_Destroy(format);
  if (ret != AV_ERR_OK) {
    LOGE("Configure failed: %{public}d", ret);
    OH_AudioCodec_Destroy(impl_->codec);
    impl_->codec = nullptr;
    return false;
  }

  OH_AVCodecCallback callbacks = {
    OnAacError, OnAacFormatChanged, OnAacNeedInput, OnAacNewOutput
  };
  ret = OH_AudioCodec_RegisterCallback(impl_->codec, callbacks, impl_);
  if (ret != AV_ERR_OK) {
    LOGE("RegisterCallback failed: %{public}d", ret);
    OH_AudioCodec_Destroy(impl_->codec);
    impl_->codec = nullptr;
    return false;
  }

  ret = OH_AudioCodec_Prepare(impl_->codec);
  if (ret != AV_ERR_OK) {
    LOGE("Prepare failed: %{public}d", ret);
    OH_AudioCodec_Destroy(impl_->codec);
    impl_->codec = nullptr;
    return false;
  }

  impl_->cb = cb;
  {
    std::lock_guard<std::mutex> lock(impl_->pcmMutex);
    impl_->pcm.clear();
    impl_->samplesWritten = 0;
  }
  ret = OH_AudioCodec_Start(impl_->codec);
  if (ret != AV_ERR_OK) {
    LOGE("Start failed: %{public}d", ret);
    OH_AudioCodec_Destroy(impl_->codec);
    impl_->codec = nullptr;
    return false;
  }

  impl_->running.store(true);

  // 兜底构造 AudioSpecificConfig：华为 Hisi AAC 编码器在部分版本不通过
  // OnOutputFormatChanged 给出 CODEC_CONFIG，导致 asc() 恒为 0、SDP/fMP4 无法声明音轨。
  // ASC 是标准 2 字节：5bit audioObjectType(2=AAC-LC) + 4bit samplingFreqIndex
  // + 4bit channelConfiguration，补齐到字节边界。16kHz=idx8, 单声道=1 => 0x12 0x10。
  {
    std::lock_guard<std::mutex> lock(impl_->ascMutex);
    if (impl_->audioSpecificConfig.empty()) {
      static const int kRates[] = {96000, 88200, 64000, 48000, 44100, 32000,
                                   24000, 22050, 16000, 12000, 11025, 8000, 7350};
      int freqIdx = 8;  // 默认 16k
      for (int i = 0; i < 13; ++i) {
        if (kRates[i] == sampleRate) { freqIdx = i; break; }
      }
      const int aot = 2;               // AAC-LC
      const int chanCfg = channels;    // 1=mono, 2=stereo
      // 16-bit ASC: aot(5) | freqIdx(4) | chanCfg(4) | padding(3)
      const uint16_t ascBits = static_cast<uint16_t>((aot << 11) |
        (freqIdx << 7) | (chanCfg << 3));
      impl_->audioSpecificConfig.push_back(static_cast<uint8_t>(ascBits >> 8));
      impl_->audioSpecificConfig.push_back(static_cast<uint8_t>(ascBits & 0xFF));
      LOGI("ASC synthesized rate=%{public}d idx=%{public}d ch=%{public}d", sampleRate, freqIdx, channels);
    }
  }
  LOGI("AAC started rate=%{public}d ch=%{public}d frameBytes=%{public}zu",
       sampleRate, channels, impl_->frameBytes);
  return true;
}

bool AacEncoder::writePcm(const uint8_t* data, size_t len) {
  if (!impl_->running.load() || impl_->codec == nullptr || data == nullptr || len == 0) {
    return false;
  }
  // 先追加到暂存缓冲，凑够一帧再送；避免 AudioCapturer 回调长度不固定导致编码失败
  std::vector<uint8_t> ready;
  {
    std::lock_guard<std::mutex> lock(impl_->pcmMutex);
    impl_->pcm.insert(impl_->pcm.end(), data, data + len);
    const size_t frames = impl_->pcm.size() / impl_->frameBytes;
    if (frames == 0) { return true; }
    const size_t take = frames * impl_->frameBytes;
    ready.assign(impl_->pcm.begin(), impl_->pcm.begin() + take);
    impl_->pcm.erase(impl_->pcm.begin(), impl_->pcm.begin() + take);
  }

  size_t off = 0;
  while (off < ready.size()) {
    uint32_t index = 0;
    OH_AVBuffer* buffer = nullptr;
    {
      std::lock_guard<std::mutex> lock(impl_->inMutex);
      if (impl_->inIndices.empty() || impl_->inBuffers.empty()) { break; }
      index = impl_->inIndices.front(); impl_->inIndices.pop();
      buffer = impl_->inBuffers.front(); impl_->inBuffers.pop();
    }
    uint8_t* dst = OH_AVBuffer_GetAddr(buffer);
    if (dst == nullptr) {
      OH_AudioCodec_PushInputBuffer(impl_->codec, index);
      break;
    }
    const size_t chunk = std::min(impl_->frameBytes, ready.size() - off);
    memcpy(dst, ready.data() + off, chunk);
    OH_AVCodecBufferAttr attr{};
    attr.size = static_cast<int32_t>(chunk);
    attr.flags = AVCODEC_BUFFER_FLAGS_NONE;
    // pts = 采样点 / 采样率（纳秒）。原来按「采样点 × 20ms」算，
    // 16kHz 下每帧 320 点会被算成 6.4s 而非 20ms，导致音画完全不同步。
    attr.pts = static_cast<int64_t>(impl_->samplesWritten) * 1000000000LL /
               static_cast<int64_t>(impl_->sampleRate);
    impl_->samplesWritten += static_cast<uint64_t>(chunk / (sizeof(int16_t) * impl_->channels));
    OH_AVBuffer_SetBufferAttr(buffer, &attr);
    OH_AudioCodec_PushInputBuffer(impl_->codec, index);
    off += chunk;
  }
  return true;
}

void AacEncoder::stop() {
  if (impl_->codec == nullptr) { return; }
  impl_->running.store(false);
  OH_AudioCodec_Stop(impl_->codec);
  OH_AudioCodec_Destroy(impl_->codec);
  impl_->codec = nullptr;
  impl_->cb = nullptr;
  {
    std::lock_guard<std::mutex> lock(impl_->inMutex);
    while (!impl_->inIndices.empty()) { impl_->inIndices.pop(); }
    while (!impl_->inBuffers.empty()) { impl_->inBuffers.pop(); }
  }
  LOGI("AAC stopped");
}
