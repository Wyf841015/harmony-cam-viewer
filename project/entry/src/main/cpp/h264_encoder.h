#ifndef CAMSTREAM_H264_ENCODER_H
#define CAMSTREAM_H264_ENCODER_H

#include <cstdint>
#include <functional>
#include <mutex>
#include <vector>

// 编码后的一帧：可能是 SPS/PPS（config）或视频帧
struct EncodedFrame {
  std::vector<uint8_t> data;   // H.264 NALU（Annex-B 或 AVCC，见 muxer）
  uint64_t ptsMs = 0;
  bool keyFrame = false;
  bool config = false;         // true = SPS/PPS 变化
};

// 编码输出回调（运行在编码器线程）
using EncodedCallback = std::function<void(const EncodedFrame&)>;

// 前置声明：静态 C 回调需要访问内部状态，定义在 .cpp 中
struct EncoderImpl;

class H264Encoder {
public:
  H264Encoder();
  ~H264Encoder();

  // 创建编码器、配置、拿 surface、注册回调、prepare + start
  // surfaceIdOut: 编码器输入 surface 对应的 surfaceId（十进制字符串所需数值），
  //               ArkTS 侧要用它给相机 createVideoOutput，让相机直接往编码器写帧。
  bool start(int width, int height, int fps, int bitrate, int gopSec,
             uint64_t* surfaceIdOut, EncodedCallback cb);

  // 运行中改码率 / GOP / 帧率（OH_VideoEncoder_SetParameter）
  // 返回 false 表示编码器不支持动态修改，调用方需重建编码器。
  bool setParameter(int bitrate, int gopSec, int fps);

  // 请求下一帧编码为 IDR 关键帧（OH_MD_KEY_REQUEST_I_FRAME）
  // 返回 false 表示编码器未运行或请求失败。
  bool requestIdr();

  // 通知输入结束并释放
  void stop();

  // 是否运行中
  bool isRunning() const;

private:
  EncoderImpl* impl_;

  // 禁止拷贝
  H264Encoder(const H264Encoder&) = delete;
  H264Encoder& operator=(const H264Encoder&) = delete;
};

#endif // CAMSTREAM_H264_ENCODER_H
