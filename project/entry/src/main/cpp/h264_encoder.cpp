#include "h264_encoder.h"

#include <multimedia/player_framework/native_avcodec_videoencoder.h>
#include <multimedia/player_framework/native_avcodec_base.h>
#include <multimedia/player_framework/native_avformat.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <native_window/external_window.h>
#include <hilog/log.h>

#include <atomic>
#include <cstring>

#undef LOG_DOMAIN
#define LOG_DOMAIN 0x0000
#define LOGI(...) OH_LOG_INFO(LOG_APP, "CamStreamEnc: " __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, "CamStreamEnc: " __VA_ARGS__)

/* 提到文件级：静态 C 回调要访问内部状态，私有嵌套类型在回调里不可见。
   同时避免为了取字段给 H264Encoder 加 public friend。 */
struct EncoderImpl {
  OH_AVCodec* codec = nullptr;
  OHNativeWindow* window = nullptr;
  EncodedCallback callback;
  std::atomic<bool> running{false};
  uint64_t framePts = 0;
};

H264Encoder::H264Encoder() : impl_(new EncoderImpl()) {}
H264Encoder::~H264Encoder() { stop(); delete impl_; }

bool H264Encoder::isRunning() const { return impl_->running.load(); }

// ── 静态回调（C 函数指针）──
static void OnError(OH_AVCodec* codec, int32_t errorCode, void* userData) {
  (void)codec; (void)userData;
  LOGE("encoder error: %{public}d", errorCode);
}

static void OnStreamChanged(OH_AVCodec* codec, OH_AVFormat* format, void* userData) {
  (void)codec; (void)format; (void)userData;
  // Surface 模式下码流参数（SPS/PPS）通过 output buffer 的 CODEC_CONFIG flag 给出
}

static void OnNeedInputBuffer(OH_AVCodec* codec, uint32_t index,
                              OH_AVBuffer* buffer, void* userData) {
  // Surface 模式下相机直接写 window，input buffer 由系统管理；
  // 当前 SDK（API 12+）已废弃 FreeInputBuffer，无需也不能手动释放。
  (void)codec; (void)index; (void)buffer; (void)userData;
}

static void OnNewOutputBuffer(OH_AVCodec* codec, uint32_t index,
                              OH_AVBuffer* buffer, void* userData) {
  EncoderImpl* impl = static_cast<EncoderImpl*>(userData);
  if (impl == nullptr || buffer == nullptr) {
    OH_VideoEncoder_FreeOutputBuffer(codec, index);
    return;
  }

  OH_AVCodecBufferAttr attr{};
  OH_AVBuffer_GetBufferAttr(buffer, &attr);

  EncodedFrame frame;
  frame.ptsMs = static_cast<uint64_t>(attr.pts / 1000000);  // ns -> ms
  frame.keyFrame = (attr.flags & AVCODEC_BUFFER_FLAGS_SYNC_FRAME) != 0;
  frame.config = (attr.flags & AVCODEC_BUFFER_FLAGS_CODEC_DATA) != 0;

  uint8_t* data = OH_AVBuffer_GetAddr(buffer);
  if (data != nullptr && attr.size > 0) {
    frame.data.assign(data, data + attr.size);
    if (impl->callback) {
      impl->callback(frame);
    }
  }
  OH_VideoEncoder_FreeOutputBuffer(codec, index);
}

bool H264Encoder::start(int width, int height, int fps, int bitrate, int gopSec,
                        uint64_t* surfaceIdOut, EncodedCallback cb) {
  if (impl_->running.load()) { return true; }

  // 创建 H.264 编码器
  impl_->codec = OH_VideoEncoder_CreateByMime(OH_AVCODEC_MIMETYPE_VIDEO_AVC);
  if (impl_->codec == nullptr) {
    LOGE("CreateByMime failed");
    return false;
  }

  // 配置
  OH_AVFormat* format = OH_AVFormat_Create();
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_WIDTH, width);
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_HEIGHT, height);
  OH_AVFormat_SetDoubleValue(format, OH_MD_KEY_FRAME_RATE, static_cast<double>(fps));
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_PIXEL_FORMAT, AV_PIXEL_FORMAT_NV12);
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_VIDEO_ENCODE_BITRATE_MODE, 1);  // CBR
  OH_AVFormat_SetLongValue(format, OH_MD_KEY_BITRATE, static_cast<int64_t>(bitrate));
  // I 帧间隔（秒）：GOP 由 UI 的「关键帧间隔」控制，0 时用 2 秒兜底
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_I_FRAME_INTERVAL, gopSec > 0 ? gopSec : 2);

  int32_t ret = OH_VideoEncoder_Configure(impl_->codec, format);
  OH_AVFormat_Destroy(format);
  if (ret != AV_ERR_OK) {
    LOGE("Configure failed: %{public}d", ret);
    OH_VideoEncoder_Destroy(impl_->codec);
    impl_->codec = nullptr;
    return false;
  }

  // 拿输入 surface（Surface 模式必须在 Prepare 前调用）
  ret = OH_VideoEncoder_GetSurface(impl_->codec, &impl_->window);
  if (ret != AV_ERR_OK || impl_->window == nullptr) {
    LOGE("GetSurface failed: %{public}d", ret);
    OH_VideoEncoder_Destroy(impl_->codec);
    impl_->codec = nullptr;
    return false;
  }
  // 把编码器的输入 surface 转成 surfaceId（uint64_t）交给 ArkTS ——
  // Camera Kit 的 createVideoOutput(surfaceId) 只认这个，不认 OHNativeWindow 指针。
  // 原来的实现把 window 指针转 BigInt 返回，ArkTS 根本用不了，这是 H264
  // 一直接不上相机的真正原因。API 12+ 官方签名：
  //   int32_t OH_NativeWindow_GetSurfaceId(OHNativeWindow*, uint64_t*)
  if (surfaceIdOut != nullptr) {
    int32_t idRet = OH_NativeWindow_GetSurfaceId(impl_->window, surfaceIdOut);
    if (idRet != 0) {
      LOGE("GetSurfaceId failed: %{public}d", idRet);
      OH_VideoEncoder_Destroy(impl_->codec);
      impl_->codec = nullptr;
      impl_->window = nullptr;
      return false;
    }
    LOGI("encoder surfaceId=%{publicllu}", static_cast<unsigned long long>(*surfaceIdOut));
  }

  impl_->callback = cb;

  OH_AVCodecCallback callbackStruct = {
    OnError,
    OnStreamChanged,
    OnNeedInputBuffer,
    OnNewOutputBuffer
  };
  ret = OH_VideoEncoder_RegisterCallback(impl_->codec, callbackStruct, impl_);
  if (ret != AV_ERR_OK) {
    LOGE("RegisterCallback failed: %{public}d", ret);
    OH_VideoEncoder_Destroy(impl_->codec);
    impl_->codec = nullptr;
    impl_->window = nullptr;
    return false;
  }

  ret = OH_VideoEncoder_Prepare(impl_->codec);
  if (ret != AV_ERR_OK) {
    LOGE("Prepare failed: %{public}d", ret);
    OH_VideoEncoder_Destroy(impl_->codec);
    impl_->codec = nullptr;
    impl_->window = nullptr;
    return false;
  }

  ret = OH_VideoEncoder_Start(impl_->codec);
  if (ret != AV_ERR_OK) {
    LOGE("Start failed: %{public}d", ret);
    OH_VideoEncoder_Destroy(impl_->codec);
    impl_->codec = nullptr;
    impl_->window = nullptr;
    return false;
  }

  impl_->running.store(true);
  LOGI("encoder started %{public}dx%{public}d @{public}fps", width, height, fps);
  return true;
}

bool H264Encoder::setParameter(int bitrate, int gopSec, int fps) {
  if (!impl_->running.load() || impl_->codec == nullptr) { return false; }
  OH_AVFormat* format = OH_AVFormat_Create();
  if (format == nullptr) { return false; }
  if (bitrate > 0) {
    OH_AVFormat_SetLongValue(format, OH_MD_KEY_BITRATE, static_cast<int64_t>(bitrate));
  }
  if (gopSec > 0) {
    OH_AVFormat_SetIntValue(format, OH_MD_KEY_I_FRAME_INTERVAL, gopSec);
  }
  if (fps > 0) {
    OH_AVFormat_SetDoubleValue(format, OH_MD_KEY_FRAME_RATE, static_cast<double>(fps));
  }
  int32_t ret = OH_VideoEncoder_SetParameter(impl_->codec, format);
  OH_AVFormat_Destroy(format);
  if (ret != AV_ERR_OK) {
    LOGE("SetParameter failed: %{public}d", ret);
    return false;
  }
  LOGI("SetParameter ok bitrate=%{public}d gop=%{public}d fps=%{public}d", bitrate, gopSec, fps);
  return true;
}

// 请求下一帧输出 IDR 关键帧（OH_MD_KEY_REQUEST_I_FRAME）。
// SetParameter 成功后下一帧即为关键帧，避免用「GOP 改成 1 再改回来」造成码率尖峰。
bool H264Encoder::requestIdr() {
  if (!impl_->running.load() || impl_->codec == nullptr) { return false; }
  OH_AVFormat* format = OH_AVFormat_Create();
  if (format == nullptr) { return false; }
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_REQUEST_I_FRAME, 1);
  int32_t ret = OH_VideoEncoder_SetParameter(impl_->codec, format);
  OH_AVFormat_Destroy(format);
  if (ret != AV_ERR_OK) {
    LOGE("requestIdr failed: %{public}d", ret);
    return false;
  }
  LOGI("requestIdr ok");
  return true;
}

void H264Encoder::stop() {
  if (!impl_->running.load()) {
    // 即使没 running 也要清残留资源
    if (impl_->codec != nullptr) {
      OH_VideoEncoder_Destroy(impl_->codec);
      impl_->codec = nullptr;
    }
    impl_->window = nullptr;
    return;
  }
  impl_->running.store(false);

  OH_VideoEncoder_NotifyEndOfStream(impl_->codec);
  OH_VideoEncoder_Stop(impl_->codec);
  OH_VideoEncoder_Destroy(impl_->codec);
  impl_->codec = nullptr;
  impl_->window = nullptr;
  impl_->callback = nullptr;
  LOGI("encoder stopped");
}
