#ifndef CAMSTREAM_AUDIO_ENCODER_H
#define CAMSTREAM_AUDIO_ENCODER_H

#include <cstdint>
#include <functional>
#include <mutex>
#include <vector>

// AAC 编码输出：data 为裸 AAC 帧（不含 ADTS）；config=true 表示 AudioSpecificConfig
struct AacEncodedFrame {
  std::vector<uint8_t> data;
  bool config = false;
};

using AacEncodedCallback = std::function<void(const AacEncodedFrame&)>;

// 前置声明：C 回调要访问内部状态
struct AacEncoderImpl;

/**
 * 基于 AVCodec Kit OH_AudioCodec 的 AAC-LC 编码器。
 * PCM 由 ArkTS 的 AudioCapturer 采集后经 NAPI writePcm 喂入；
 * 输出码流同时供 RTSP track1（RFC 3640）与 fMP4 音轨使用。
 */
class AacEncoder {
public:
  AacEncoder();
  ~AacEncoder();

  bool start(int sampleRate, int channels, int bitrate, AacEncodedCallback cb);
  bool writePcm(const uint8_t* data, size_t len);
  void stop();
  bool isRunning() const;

  // AudioSpecificConfig（编码器 CODEC_CONFIG 帧），fMP4 esds / SDP fmtp 用
  std::vector<uint8_t> asc() const;

private:
  AacEncoderImpl* impl_;
  AacEncoder(const AacEncoder&) = delete;
  AacEncoder& operator=(const AacEncoder&) = delete;
};

#endif // CAMSTREAM_AUDIO_ENCODER_H
