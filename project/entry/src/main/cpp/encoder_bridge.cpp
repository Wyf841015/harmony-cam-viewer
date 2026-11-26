#include "h264_encoder.h"
#include "audio_encoder.h"

#include <napi/native_api.h>
#include <hilog/log.h>

#include <cstring>
#include <cstdio>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#undef LOG_DOMAIN
#define LOG_DOMAIN 0x0000
#define LOGI(...) OH_LOG_INFO(LOG_APP, "CamStreamNapi: " __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, "CamStreamNapi: " __VA_ARGS__)

/*
 * NAPI 桥接：ArkTS <-> C++ H264Encoder。
 *
 * 编码输出在编码器线程，不能直接调 JS，必须用 threadsafe function
 * 切回 ArkTS 主线程。每个编码帧转成 JS 对象：
 *   { data: Uint8Array, ptsMs, keyFrame, config }
 */
struct EncoderContext {
  H264Encoder* encoder = nullptr;
  napi_threadsafe_function tsfn = nullptr;
  napi_ref jsCallbackRef = nullptr;
  std::mutex mutex;
};

// threadsafe function 在 JS 线程执行：把 EncodedFrame 转成 JS 对象调回调
static void CallJs(napi_env env, napi_value jsCallback, void* /*context*/, void* data) {
  if (env == nullptr || jsCallback == nullptr || data == nullptr) { return; }
  EncodedFrame* frame = static_cast<EncodedFrame*>(data);

  napi_value undefined;
  napi_get_undefined(env, &undefined);

  // 构造参数对象
  napi_value obj;
  napi_create_object(env, &obj);

  // data: Uint8Array
  napi_value arrayBuffer;
  void* copied;
  napi_create_arraybuffer(env, frame->data.size(), &copied, &arrayBuffer);
  if (copied != nullptr && !frame->data.empty()) {
    memcpy(copied, frame->data.data(), frame->data.size());
  }
  napi_value u8;
  napi_create_typedarray(env, napi_uint8_array, frame->data.size(), arrayBuffer, 0, &u8);
  napi_set_named_property(env, obj, "data", u8);

  // ptsMs
  napi_value pts;
  napi_create_int64(env, static_cast<int64_t>(frame->ptsMs), &pts);
  napi_set_named_property(env, obj, "ptsMs", pts);

  // keyFrame / config bool
  napi_value key;
  napi_get_boolean(env, frame->keyFrame, &key);
  napi_set_named_property(env, obj, "keyFrame", key);
  napi_value cfg;
  napi_get_boolean(env, frame->config, &cfg);
  napi_set_named_property(env, obj, "config", cfg);

  napi_value argv[1] = { obj };
  napi_value result;
  napi_call_function(env, undefined, jsCallback, 1, argv, &result);
  delete frame;
}

// C++ 编码回调 -> 投递到 threadsafe function
static EncoderContext* g_ctx = nullptr;
static void OnEncoded(const EncodedFrame& frame) {
  if (g_ctx == nullptr || g_ctx->tsfn == nullptr) { return; }
  EncodedFrame* copy = new EncodedFrame(frame);  // 拷一份，线程安全
  napi_status st = napi_call_threadsafe_function(
    g_ctx->tsfn, copy, napi_tsfn_nonblocking);
  if (st != napi_ok) {
    delete copy;  // 队列满/JS线程退出，丢弃本帧
  }
}

// start(width, height, fps, bitrate, gop, callback): 返回编码器 surface 的 surfaceId 字符串
// —— Camera Kit 的 createVideoOutput(surfaceId: string) 直接认这个。
static napi_value Start(napi_env env, napi_callback_info info) {
  size_t argc = 6;
  napi_value args[6];
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 6) {
    napi_throw_error(env, nullptr, "start needs 6 args");
    return nullptr;
  }

  int32_t w = 0, h = 0, fps = 0, bitrate = 0, gop = 0;
  napi_get_value_int32(env, args[0], &w);
  napi_get_value_int32(env, args[1], &h);
  napi_get_value_int32(env, args[2], &fps);
  napi_get_value_int32(env, args[3], &bitrate);
  napi_get_value_int32(env, args[4], &gop);

  if (g_ctx == nullptr) { g_ctx = new EncoderContext(); }

  // 创建 threadsafe function
  napi_value resourceName;
  napi_create_string_utf8(env, "CamStreamEncoder", NAPI_AUTO_LENGTH, &resourceName);
  napi_create_threadsafe_function(env, args[5], nullptr, resourceName,
    0, 1, nullptr, nullptr, nullptr, CallJs, &g_ctx->tsfn);

  if (g_ctx->encoder == nullptr) { g_ctx->encoder = new H264Encoder(); }

  uint64_t surfaceId = 0;
  bool ok = g_ctx->encoder->start(w, h, fps, bitrate, gop, &surfaceId, OnEncoded);
  if (!ok) {
    LOGE("encoder start failed");
    napi_value ret;
    napi_get_boolean(env, false, &ret);
    return ret;
  }

  // 十进制字符串形式返回给 ArkTS（BigInt 的 window 指针在这里没有消费者）
  char idBuf[32] = { 0 };
  snprintf(idBuf, sizeof(idBuf), "%llu", static_cast<unsigned long long>(surfaceId));
  napi_value ret;
  napi_create_string_utf8(env, idBuf, NAPI_AUTO_LENGTH, &ret);
  LOGI("encoder started, surfaceId=%{public}s", idBuf);
  return ret;
}

// stop(): 停止并释放编码器
static napi_value Stop(napi_env env, napi_callback_info info) {
  (void)info;
  if (g_ctx != nullptr) {
    if (g_ctx->encoder != nullptr) { g_ctx->encoder->stop(); }
    if (g_ctx->tsfn != nullptr) {
      napi_release_threadsafe_function(g_ctx->tsfn, napi_tsfn_release);
      g_ctx->tsfn = nullptr;
    }
  }
  napi_value ret;
  napi_get_boolean(env, true, &ret);
  return ret;
}

// setParameter(bitrate, gop, fps): boolean
// 运行中改编码参数；返回 false 时调用方需要重建编码器。
static napi_value SetParameter(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value args[3];
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  bool ok = false;
  if (argc >= 3 && g_ctx != nullptr && g_ctx->encoder != nullptr) {
    int32_t bitrate = 0, gop = 0, fps = 0;
    napi_get_value_int32(env, args[0], &bitrate);
    napi_get_value_int32(env, args[1], &gop);
    napi_get_value_int32(env, args[2], &fps);
    ok = g_ctx->encoder->setParameter(bitrate, gop, fps);
  }
  napi_value ret;
  napi_get_boolean(env, ok, &ret);
  return ret;
}

// isRunning(): boolean
static napi_value IsRunning(napi_env env, napi_callback_info info) {
  (void)info;
  bool running = (g_ctx != nullptr && g_ctx->encoder != nullptr)
    ? g_ctx->encoder->isRunning() : false;
  napi_value ret;
  napi_get_boolean(env, running, &ret);
  return ret;
}

// forceIdr(): boolean
// 请求下一帧编码为 IDR 关键帧；编码器未运行返回 false。
static napi_value ForceIdr(napi_env env, napi_callback_info info) {
  (void)info;
  bool ok = (g_ctx != nullptr && g_ctx->encoder != nullptr)
    ? g_ctx->encoder->requestIdr() : false;
  napi_value ret;
  napi_get_boolean(env, ok, &ret);
  return ret;
}

/* ───────────── AAC 音频编码（与视频同一个 so / 同一个 NAPI 模块） ───────────── */

static AacEncoder* g_aac = nullptr;
static napi_threadsafe_function g_aacTsfn = nullptr;

// AAC 帧回调：{ data: Uint8Array, config: boolean }
static void CallJsAac(napi_env env, napi_value jsCallback, void* /*context*/, void* data) {
  if (env == nullptr || jsCallback == nullptr || data == nullptr) { return; }
  AacEncodedFrame* frame = static_cast<AacEncodedFrame*>(data);
  napi_value undefined;
  napi_get_undefined(env, &undefined);

  napi_value obj;
  napi_create_object(env, &obj);
  napi_value arrayBuffer;
  void* copied = nullptr;
  napi_create_arraybuffer(env, frame->data.size(), &copied, &arrayBuffer);
  if (copied != nullptr && !frame->data.empty()) {
    memcpy(copied, frame->data.data(), frame->data.size());
  }
  napi_value u8;
  napi_create_typedarray(env, napi_uint8_array, frame->data.size(), arrayBuffer, 0, &u8);
  napi_set_named_property(env, obj, "data", u8);
  napi_value cfg;
  napi_get_boolean(env, frame->config, &cfg);
  napi_set_named_property(env, obj, "config", cfg);

  napi_value argv[1] = { obj };
  napi_value result;
  napi_call_function(env, undefined, jsCallback, 1, argv, &result);
  delete frame;
}

static void OnAacEncoded(const AacEncodedFrame& frame) {
  if (g_aacTsfn == nullptr) { return; }
  AacEncodedFrame* copy = new AacEncodedFrame(frame);
  if (napi_call_threadsafe_function(g_aacTsfn, copy, napi_tsfn_nonblocking) != napi_ok) {
    delete copy;
  }
}

// startAudio(sampleRate, channels, bitrate, callback): boolean
static napi_value StartAudio(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value args[4];
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 4) {
    napi_throw_error(env, nullptr, "startAudio needs 4 args");
    return nullptr;
  }
  int32_t rate = 0, channels = 0, bitrate = 0;
  napi_get_value_int32(env, args[0], &rate);
  napi_get_value_int32(env, args[1], &channels);
  napi_get_value_int32(env, args[2], &bitrate);

  if (g_aac == nullptr) { g_aac = new AacEncoder(); }
  napi_value resourceName;
  napi_create_string_utf8(env, "CamStreamAac", NAPI_AUTO_LENGTH, &resourceName);
  napi_create_threadsafe_function(env, args[3], nullptr, resourceName,
    0, 1, nullptr, nullptr, nullptr, CallJsAac, &g_aacTsfn);

  bool ok = g_aac->start(rate, channels, bitrate, OnAacEncoded);
  napi_value ret;
  napi_get_boolean(env, ok, &ret);
  return ret;
}

// writePcm(arrayBuffer): boolean
static napi_value WritePcm(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1];
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  bool ok = false;
  if (argc >= 1 && g_aac != nullptr) {
    void* data = nullptr;
    size_t len = 0;
    if (napi_get_arraybuffer_info(env, args[0], &data, &len) == napi_ok) {
      ok = g_aac->writePcm(static_cast<const uint8_t*>(data), len);
    }
  }
  napi_value ret;
  napi_get_boolean(env, ok, &ret);
  return ret;
}

// getAsc(): ArrayBuffer
static napi_value GetAsc(napi_env env, napi_callback_info info) {
  (void)info;
  std::vector<uint8_t> asc;
  if (g_aac != nullptr) { asc = g_aac->asc(); }
  napi_value ret;
  void* copied = nullptr;
  napi_create_arraybuffer(env, asc.size(), &copied, &ret);
  if (copied != nullptr && !asc.empty()) { memcpy(copied, asc.data(), asc.size()); }
  return ret;
}

// stopAudio(): boolean
static napi_value StopAudio(napi_env env, napi_callback_info info) {
  (void)info;
  if (g_aac != nullptr) { g_aac->stop(); }
  if (g_aacTsfn != nullptr) {
    napi_release_threadsafe_function(g_aacTsfn, napi_tsfn_release);
    g_aacTsfn = nullptr;
  }
  napi_value ret;
  napi_get_boolean(env, true, &ret);
  return ret;
}

static napi_value IsAudioRunning(napi_env env, napi_callback_info info) {
  (void)info;
  bool running = (g_aac != nullptr) ? g_aac->isRunning() : false;
  napi_value ret;
  napi_get_boolean(env, running, &ret);
  return ret;
}

// 模块初始化
static napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    { "start", nullptr, Start, nullptr, nullptr, nullptr, napi_default, nullptr },
    { "setParameter", nullptr, SetParameter, nullptr, nullptr, nullptr, napi_default, nullptr },
    { "stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr },
    { "isRunning", nullptr, IsRunning, nullptr, nullptr, nullptr, napi_default, nullptr },
    { "forceIdr", nullptr, ForceIdr, nullptr, nullptr, nullptr, napi_default, nullptr },
    { "startAudio", nullptr, StartAudio, nullptr, nullptr, nullptr, napi_default, nullptr },
    { "writePcm", nullptr, WritePcm, nullptr, nullptr, nullptr, napi_default, nullptr },
    { "getAsc", nullptr, GetAsc, nullptr, nullptr, nullptr, napi_default, nullptr },
    { "stopAudio", nullptr, StopAudio, nullptr, nullptr, nullptr, napi_default, nullptr },
    { "isAudioRunning", nullptr, IsAudioRunning, nullptr, nullptr, nullptr, napi_default, nullptr },
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

/* 鸿蒙标准 NAPI 模块注册模板（官方文档示例） */
static napi_module camModule = {
  .nm_version = 1,
  .nm_flags = 0,
  .nm_filename = nullptr,
  .nm_register_func = Init,
  .nm_modname = const_cast<char*>("camstream_encoder"),
  .nm_priv = ((void*)0),
  .reserved = { 0 },
};

extern "C" __attribute__((constructor)) void RegisterCamStreamEncoder(void) {
  napi_module_register(&camModule);
}
