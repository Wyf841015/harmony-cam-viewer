#include "native_player.h"
#include "tls_support.h"
#include <napi/native_api.h>
#include <hilog/log.h>
#include <string>
#include <cctype>

#undef LOG_TAG
#define LOG_TAG "cam_napi"
#define LOGI(...) OH_LOG_INFO(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)
#define LOGW(...) OH_LOG_WARN(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)

static void argStr(napi_env env, napi_value args, std::string &out) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, args, nullptr, 0, &len) != napi_ok || len == 0) {
        out.clear();
        return;
    }
    /* 多留一个字节给 napi 写入的 '\0'，写完后按实际长度 resize，
       避免把结尾的 NUL 一起带进 std::string（旧写法靠 s[size()] 可写侥幸不炸） */
    std::string s(len + 1, '\0');
    size_t written = 0;
    if (napi_get_value_string_utf8(env, args, &s[0], len + 1, &written) == napi_ok) {
        s.resize(written);
        out = s;
    } else {
        out.clear();
    }
}

static bool validPort(int32_t port) {
    return port >= 1 && port <= 65535;
}

static napi_value StartRtsp(napi_env env, napi_callback_info info) {
    size_t argc = 7;
    napi_value args[7];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 7) return nullptr;
    std::string sid, host, pwd, cookie;
    argStr(env, args[0], sid);
    argStr(env, args[1], host);
    argStr(env, args[5], pwd);
    argStr(env, args[6], cookie);
    int32_t port = 8554, tunnel = 0, tls = 0;
    if (napi_get_value_int32(env, args[2], &port) != napi_ok || !validPort(port)) {
        LOGE("startRtsp invalid port=%{public}d", port);
        return nullptr;
    }
    napi_get_value_int32(env, args[3], &tunnel);
    napi_get_value_int32(env, args[4], &tls);
    LOGI("StartRtsp host=%{public}s port=%{public}d tunnel=%{public}d tls=%{public}d",
         host.c_str(), port, tunnel, tls);
    // 异常绝不能穿过 NAPI 边界（会让进程 terminate → abort）
    try {
        NativePlayer::instance().startRtsp(sid, host, port, tunnel != 0, tls != 0, pwd, cookie);
    } catch (const std::exception &e) {
        LOGE("startRtsp exception: %{public}s", e.what());
    } catch (...) {
        LOGE("startRtsp unknown exception");
    }
    return nullptr;
}

static napi_value StartMjpeg(napi_env env, napi_callback_info info) {
    size_t argc = 6;
    napi_value args[6];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 5) return nullptr;
    std::string sid, host, cookie, pwd;
    argStr(env, args[0], sid);
    argStr(env, args[1], host);
    argStr(env, args[4], cookie);
    if (argc >= 6) argStr(env, args[5], pwd);   // MJPEG 并行的 RTSP 音频会话要密码
    int32_t port = 8080, tls = 0;
    if (napi_get_value_int32(env, args[2], &port) != napi_ok || !validPort(port)) {
        LOGE("startMjpeg invalid port=%{public}d", port);
        return nullptr;
    }
    napi_get_value_int32(env, args[3], &tls);
    LOGI("StartMjpeg host=%{public}s port=%{public}d tls=%{public}d pwd=%{public}d",
         host.c_str(), port, tls, (int)!pwd.empty());
    try {
        NativePlayer::instance().startMjpeg(sid, host, port, tls != 0, cookie, pwd);
    } catch (const std::exception &e) {
        LOGE("startMjpeg exception: %{public}s", e.what());
    } catch (...) {
        LOGE("startMjpeg unknown exception");
    }
    return nullptr;
}

static napi_value StartHttp(napi_env env, napi_callback_info info) {
    size_t argc = 7;
    napi_value args[7];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 5) return nullptr;
    std::string sid, host, cookie, pwd, path;
    argStr(env, args[0], sid);
    argStr(env, args[1], host);
    argStr(env, args[4], cookie);
    if (argc >= 6) argStr(env, args[5], pwd);
    if (argc >= 7) argStr(env, args[6], path);
    if (path.empty()) path = "/stream.mp4";
    int32_t port = 8080, tls = 0;
    if (napi_get_value_int32(env, args[2], &port) != napi_ok || !validPort(port)) {
        LOGE("startHttp invalid port=%{public}d", port);
        return nullptr;
    }
    napi_get_value_int32(env, args[3], &tls);
    LOGI("StartHttp host=%{public}s port=%{public}d tls=%{public}d path=%{public}s",
         host.c_str(), port, tls, path.c_str());
    try {
        NativePlayer::instance().startHttp(sid, host, port, tls != 0, cookie, pwd, path);
    } catch (const std::exception &e) {
        LOGE("startHttp exception: %{public}s", e.what());
    } catch (...) {
        LOGE("startHttp unknown exception");
    }
    return nullptr;
}

static napi_value Stop(napi_env env, napi_callback_info info) {
    try {
        NativePlayer::instance().stop();
    } catch (const std::exception &e) {
        LOGE("stop exception: %{public}s", e.what());
    } catch (...) {
        LOGE("stop unknown exception");
    }
    return nullptr;
}

static napi_value GetStats(napi_env env, napi_callback_info info) {
    napi_value obj;
    napi_create_object(env, &obj);
    napi_value frames, w, h;
    napi_create_int32(env, NativePlayer::instance().decodedFrames(), &frames);
    napi_create_int32(env, NativePlayer::instance().streamWidth(), &w);
    napi_create_int32(env, NativePlayer::instance().streamHeight(), &h);
    napi_set_named_property(env, obj, "decodedFrames", frames);
    napi_set_named_property(env, obj, "width", w);
    napi_set_named_property(env, obj, "height", h);
    return obj;
}

static bool validPinHex(const std::string &s) {
    if (s.size() != 64) { return false; }
    for (char c : s) {
        if (!std::isxdigit(static_cast<unsigned char>(c))) { return false; }
    }
    return true;
}

static napi_value SetTlsCaPem(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string pem;
    if (argc >= 1) { argStr(env, args[0], pem); }
    TlsPolicy p = net_get_tls_policy();
    p.caPem = pem;
    net_set_tls_policy(p);
    LOGI("SetTlsCaPem bytes=%{public}zu", pem.size());
    napi_value ret;
    napi_get_boolean(env, !pem.empty(), &ret);
    return ret;
}

/* 用户导入的自定义 CA PEM，与内置公共根 CA 叠加，不互相覆盖 */
static napi_value SetTlsUserCaPem(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string pem;
    if (argc >= 1) { argStr(env, args[0], pem); }
    TlsPolicy p = net_get_tls_policy();
    p.userCaPem = pem;
    net_set_tls_policy(p);
    LOGI("SetTlsUserCaPem bytes=%{public}zu", pem.size());
    napi_value ret;
    napi_get_boolean(env, !pem.empty(), &ret);
    return ret;
}

static napi_value SetTlsCertPin(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string pin;
    if (argc >= 1) { argStr(env, args[0], pin); }
    // 空串表示清除 pin；非空必须是 64 位 hex SHA-256
    bool ok = pin.empty() || validPinHex(pin);
    if (ok) {
        TlsPolicy p = net_get_tls_policy();
        p.pinSha256Hex = pin;
        net_set_tls_policy(p);
        LOGI("SetTlsCertPin %{public}s", pin.empty() ? "cleared" : "ok");
    } else {
        LOGE("SetTlsCertPin invalid sha256 hex");
    }
    napi_value ret;
    napi_get_boolean(env, ok, &ret);
    return ret;
}

static napi_value SetTlsAllowSelfSigned(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t allow = 0;
    if (argc >= 1) { napi_get_value_int32(env, args[0], &allow); }
    TlsPolicy p = net_get_tls_policy();
    p.allowSelfSigned = (allow != 0);
    net_set_tls_policy(p);
    LOGW("SetTlsAllowSelfSigned=%{public}d", (int)p.allowSelfSigned);
    return nullptr;
}

static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"startRtsp", nullptr, StartRtsp, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startMjpeg", nullptr, StartMjpeg, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startHttp", nullptr, StartHttp, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getStats", nullptr, GetStats, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setTlsCaPem", nullptr, SetTlsCaPem, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setTlsUserCaPem", nullptr, SetTlsUserCaPem, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setTlsCertPin", nullptr, SetTlsCertPin, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setTlsAllowSelfSigned", nullptr, SetTlsAllowSelfSigned, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

NAPI_MODULE(camstream_player, Init)
