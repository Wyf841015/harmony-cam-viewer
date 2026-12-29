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
};

// 统一保护 g_ctx->tsfn 与 g_aacTsfn 的创建/调用/释放，避免编码回调线程
// 与 JS 线程并发 release/call 导致 use-after-free（CODE_REVIEW_REPORT 阻断项 7）
static std::mutex g_tsfnMutex;

// threadsafe function 在 JS 线程执行：把 EncodedFrame 转成 JS 对象调回调
static bool CheckNapi(napi_env env, napi_status st, const char* what) {
  if (st == napi_ok) { return true; }
  LOGE("CallJs failed at %s, status=%d", what, static_cast<int>(st));
  bool pending = false;
  if (napi_is_exception_pending(env, &pending) == napi_ok && pending) {
    napi_value exc;
    if (napi_get_and_clear_last_exception(env, &exc) != napi_ok) {
      LOGE("cannot clear pending exception");
    }
  }
  return false;
}

// 清理 ArkTS 回调可能抛出的异常，避免污染 threadsafe function 复用的 env
static void ClearPendingException(napi_env env) {
  bool pending = false;
  if (napi_is_exception_pending(env, &pending) == napi_ok && pending) {
    napi_value exc;
    if (napi_get_and_clear_last_exception(env, &exc) != napi_ok) {
      LOGE("cannot clear pending exception after JS callback");
    }
  }
}

static void CallJs(napi_env env, napi_value jsCallback, void* /*context*/, void* data) {
  if (env == nullptr || jsCallback == nullptr || data == nullptr) { return; }
  EncodedFrame* frame = static_cast<EncodedFrame*>(data);

  napi_value undefined;
  if (!CheckNapi(env, napi_get_undefined(env, &undefined), "get_undefined")) { delete frame; return; }

  // 构造参数对象
  napi_value obj;
  if (!CheckNapi(env, napi_create_object(env, &obj), "create_object")) { delete frame; return; }

  // data: Uint8Array
  napi_value arrayBuffer;
  void* copied = nullptr;
  if (!CheckNapi(env, napi_create_arraybuffer(env, frame->data.size(), &copied, &arrayBuffer),
                 "create_arraybuffer")) { delete frame; return; }
  if (copied != nullptr && !frame->data.empty()) {
    memcpy(copied, frame->data.data(), frame->data.size());
  }
  napi_value u8;
  if (!CheckNapi(env, napi_create_typedarray(env, napi_uint8_array, frame->data.size(),
                 arrayBuffer, 0, &u8), "create_typedarray") ||
      !CheckNapi(env, napi_set_named_property(env, obj, "data", u8), "set_data")) {
    delete frame; return;
  }

  // ptsMs：ArkTS number 本身就是 double，避免 napi_create_int64 在部分机型上的异常
  napi_value pts;
  if (!CheckNapi(env, napi_create_double(env, static_cast<double>(frame->ptsMs), &pts),
                 "create_pts") ||
      !CheckNapi(env, napi_set_named_property(env, obj, "ptsMs", pts), "set_pts")) {
    delete frame; return;
  }

  // keyFrame / config bool
  napi_value key;
  napi_value cfg;
  if (!CheckNapi(env, napi_get_boolean(env, frame->keyFrame, &key), "get_key") ||
      !CheckNapi(env, napi_set_named_property(env, obj, "keyFrame", key), "set_key") ||
      !CheckNapi(env, napi_get_boolean(env, frame->config, &cfg), "get_config") ||
      !CheckNapi(env, napi_set_named_property(env, obj, "config", cfg), "set_config")) {
    delete frame; return;
  }

  napi_value argv[1] = { obj };
  napi_value result;
  napi_status st = napi_call_function(env, undefined, jsCallback, 1, argv, &result);
  if (st != napi_ok) {
    LOGE("CallJs call_function failed, status=%d", static_cast<int>(st));
  }
  ClearPendingException(env);
  delete frame;
}

// C++ 编码回调 -> 投递到 threadsafe function
static EncoderContext* g_ctx = nullptr;
static void OnEncoded(const EncodedFrame& frame) {
  std::lock_guard<std::mutex> lock(g_tsfnMutex);
  napi_threadsafe_function tsfn = (g_ctx != nullptr) ? g_ctx->tsfn : nullptr;
  if (tsfn == nullptr) { return; }
  EncodedFrame* copy = new EncodedFrame(frame);  // 拷一份，线程安全
  if (napi_call_threadsafe_function(tsfn, copy, napi_tsfn_nonblocking) != napi_ok) {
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
  if (napi_get_value_int32(env, args[0], &w) != napi_ok ||
      napi_get_value_int32(env, args[1], &h) != napi_ok ||
      napi_get_value_int32(env, args[2], &fps) != napi_ok ||
      napi_get_value_int32(env, args[3], &bitrate) != napi_ok ||
      napi_get_value_int32(env, args[4], &gop) != napi_ok ||
      w < 16 || w > 8192 || h < 16 || h > 8192 ||
      fps < 1 || fps > 120 || bitrate <= 0 || gop < 0) {
    napi_throw_error(env, nullptr, "invalid video encoder parameters");
    return nullptr;
  }

  if (g_ctx == nullptr) { g_ctx = new EncoderContext(); }

  // 重复 start 前先在锁外停掉编码器（stop 会等待回调线程退出），
  // 再持锁释放旧 threadsafe function，避免死锁 / 泄漏 / 旧回调串帧
  if (g_ctx->encoder != nullptr && g_ctx->encoder->isRunning()) {
    g_ctx->encoder->stop();
  }
  {
    std::lock_guard<std::mutex> lock(g_tsfnMutex);
    if (g_ctx->tsfn != nullptr) {
      napi_release_threadsafe_function(g_ctx->tsfn, napi_tsfn_release);
      g_ctx->tsfn = nullptr;
    }
    napi_value resourceName;
    napi_create_string_utf8(env, "CamStreamEncoder", NAPI_AUTO_LENGTH, &resourceName);
    if (napi_create_threadsafe_function(env, args[5], nullptr, resourceName,
        0, 1, nullptr, nullptr, nullptr, CallJs, &g_ctx->tsfn) != napi_ok) {
      g_ctx->tsfn = nullptr;
      napi_throw_error(env, nullptr, "create threadsafe function failed");
      return nullptr;
    }
  }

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
    // 锁外先停编码器：stop 内部等待编码回调线程退出，持锁会与 OnEncoded 死锁
    if (g_ctx->encoder != nullptr) { g_ctx->encoder->stop(); }
    std::lock_guard<std::mutex> lock(g_tsfnMutex);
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
  int32_t bitrate = 0, gop = 0, fps = 0;
  if (argc >= 3 && g_ctx != nullptr && g_ctx->encoder != nullptr &&
      napi_get_value_int32(env, args[0], &bitrate) == napi_ok &&
      napi_get_value_int32(env, args[1], &gop) == napi_ok &&
      napi_get_value_int32(env, args[2], &fps) == napi_ok &&
      bitrate > 0 && gop >= 0 && fps >= 1 && fps <= 120) {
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
  if (!CheckNapi(env, napi_get_undefined(env, &undefined), "aac_get_undefined")) { delete frame; return; }

  napi_value obj;
  if (!CheckNapi(env, napi_create_object(env, &obj), "aac_create_object")) { delete frame; return; }
  napi_value arrayBuffer;
  void* copied = nullptr;
  if (!CheckNapi(env, napi_create_arraybuffer(env, frame->data.size(), &copied, &arrayBuffer),
                 "aac_create_arraybuffer")) { delete frame; return; }
  if (copied != nullptr && !frame->data.empty()) {
    memcpy(copied, frame->data.data(), frame->data.size());
  }
  napi_value u8;
  if (!CheckNapi(env, napi_create_typedarray(env, napi_uint8_array, frame->data.size(),
                 arrayBuffer, 0, &u8), "aac_create_typedarray") ||
      !CheckNapi(env, napi_set_named_property(env, obj, "data", u8), "aac_set_data")) {
    delete frame; return;
  }
  napi_value cfg;
  if (!CheckNapi(env, napi_get_boolean(env, frame->config, &cfg), "aac_get_config") ||
      !CheckNapi(env, napi_set_named_property(env, obj, "config", cfg), "aac_set_config")) {
    delete frame; return;
  }

  napi_value argv[1] = { obj };
  napi_value result;
  napi_status st = napi_call_function(env, undefined, jsCallback, 1, argv, &result);
  if (st != napi_ok) {
    LOGE("CallJsAac call_function failed, status=%d", static_cast<int>(st));
  }
  ClearPendingException(env);
  delete frame;
}

static void OnAacEncoded(const AacEncodedFrame& frame) {
  std::lock_guard<std::mutex> lock(g_tsfnMutex);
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
  if (napi_get_value_int32(env, args[0], &rate) != napi_ok ||
      napi_get_value_int32(env, args[1], &channels) != napi_ok ||
      napi_get_value_int32(env, args[2], &bitrate) != napi_ok ||
      rate < 8000 || rate > 192000 ||
      (channels != 1 && channels != 2) || bitrate <= 0) {
    napi_throw_error(env, nullptr, "invalid audio encoder parameters");
    return nullptr;
  }

  // 锁外先停旧编码器，避免 stop() 等待回调线程时与 OnAacEncoded 抢锁死锁
  if (g_aac != nullptr && g_aac->isRunning()) { g_aac->stop(); }
  {
    std::lock_guard<std::mutex> lock(g_tsfnMutex);
    if (g_aacTsfn != nullptr) {
      napi_release_threadsafe_function(g_aacTsfn, napi_tsfn_release);
      g_aacTsfn = nullptr;
    }
    napi_value resourceName;
    napi_create_string_utf8(env, "CamStreamAac", NAPI_AUTO_LENGTH, &resourceName);
    if (napi_create_threadsafe_function(env, args[3], nullptr, resourceName,
        0, 1, nullptr, nullptr, nullptr, CallJsAac, &g_aacTsfn) != napi_ok) {
      g_aacTsfn = nullptr;
      napi_throw_error(env, nullptr, "create aac threadsafe function failed");
      return nullptr;
    }
  }

  if (g_aac == nullptr) { g_aac = new AacEncoder(); }

  bool ok = g_aac->start(rate, channels, bitrate, OnAacEncoded);
  if (!ok) {
    std::lock_guard<std::mutex> lock(g_tsfnMutex);
    if (g_aacTsfn != nullptr) {
      napi_release_threadsafe_function(g_aacTsfn, napi_tsfn_release);
      g_aacTsfn = nullptr;
    }
  }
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
  {
    std::lock_guard<std::mutex> lock(g_tsfnMutex);
    if (g_aacTsfn != nullptr) {
      napi_release_threadsafe_function(g_aacTsfn, napi_tsfn_release);
      g_aacTsfn = nullptr;
    }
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
