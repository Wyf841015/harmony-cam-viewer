# 鸿蒙服务端 M2 / M3 实现说明

> 生成时间：2026-11-25
> 基线：`HARMONY_SERVER_GAP_ANALYSIS.md` 的里程碑定义
> 状态：**代码已实现，hvigor 全量编译通过（含 native 库）；真机端到端验证待设备连接**

---

## 1. 一句话结论

M1（HTTP + H.264 硬编 + fMP4）之上，本轮补齐了 **RTSP 服务端、AAC 音频、编码参数真实生效、全量控制 API**，以及 **空闲省电、连接统计、mDNS、屏幕常亮、UI 收敛**。鸿蒙推流端从「只能被浏览器拉 fMP4」升级为「HTTP / RTSP 双通道 + 音视频」。

---

## 2. AVCodec Kit 文档学习结论

华为文档中心页面为动态渲染，正文抓取不到；改用开发实践镜像 + OpenHarmony 官方样例交叉确认，关键结论：

| 能力 | 接口 / 约束 | 本项目用法 |
|---|---|---|
| 视频硬编 | `OH_VideoEncoder_CreateByMime` → `Configure` → `GetSurface` → `Prepare` → `Start`；Surface 输入零拷贝 | M1 已有，本轮新增 `OH_VideoEncoder_SetParameter` 热改码率/GOP/帧率 |
| 音频编码 | `OH_AudioCodec_CreateByMime(OH_AVCODEC_MIMETYPE_AUDIO_AAC, true)`，必须设置采样率/声道/位深/声道布局/码率，链接 `libnative_media_acodec.so` | 新增 `AacEncoder`，16kHz/mono/S16LE/32kbps AAC-LC |
| AAC 帧粒度 | 官方建议每帧 20ms 采样点，即 `sampleRate * 0.02` | 16kHz → 320 samples → 640B/帧，native 侧做暂存凑帧 |
| 参数集 | 输出 buffer 的 `AVCODEC_BUFFER_FLAGS_CODEC_DATA` 即 ASC/SPS/PPS | ASC 进 SDP `fmtp=config=` 与 fMP4 `esds`；SPS/PPS 进 SDP `sprop-parameter-sets` |
| 采集 | Audio Kit `AudioCapturer`，`AudioCapturerInfo` 字段名是 **`source`**（不是 `sourceType`，该 SDK 版本） | `SOURCE_TYPE_MIC` + `SAMPLE_RATE_16000` + `SAMPLE_FORMAT_S16LE` |

---

## 3. M2 实现明细

### 3.1 编码参数真实生效

| 层 | 改动 |
|---|---|
| `h264_encoder.h/.cpp` | `start()` 增加 `gopSec`；新增 `setParameter(bitrate, gop, fps)` 调 `OH_VideoEncoder_SetParameter` |
| `encoder_bridge.cpp` | NAPI `start` 改为 6 参；新增 `setParameter` 导出 |
| `NativeEncoder.ets` | 封装 `setParameter()`，返回 false 表示需重启编码器 |
| `Server.ets` | 码率/GOP/帧率滑杆 `onCommit` 立即调用；改分辨率/切镜头走整条链路重建（修复旧实现「切镜头丢 encoderSurfaceId 导致黑屏」） |

### 3.2 RTSP 服务端（新增 `RtspServer.ets`，约 600 行）

从安卓 `RtspServer.kt` 移植协议栈，按 ArkTS 异步模型重写：

- **方法**：OPTIONS / DESCRIBE / SETUP / PLAY / PAUSE / TEARDOWN / GET_PARAMETER
- **SDP**：`sprop-parameter-sets=<spsB64>,<ppsB64>`、`profile-level-id` 取自 SPS[1..3]；有 ASC 时追加 `m=audio 97 MPEG4-GENERIC/16000/1`
- **传输**：`RTP/AVP/UDP;client_port=x-y`（UDPSocket bind 随机本地端口）与 `RTP/AVP/TCP;interleaved=0-1`（`$<ch><len><payload>`）
- **打包**：H264 单 NAL / FU-A 分片（payload ≤ 1400B），M 位只在 AU 最后一个包；AAC 按 RFC 3640 AAC-hbr（`sizelength=13`）
- **鉴权**：Basic（与 HTTP 共用密码），OPTIONS 免认证，401 后**保持连接**等重发
- **并发防护**：每连接独立 `SessionHolder`（避免多客户端串会话）；所有 TCP 写入走**同一条 Promise 链**（避免响应与 RTP 字节交错）；30s 僵尸会话巡检；6 路连接上限
- **关键帧**：IDR 前补发 SPS/PPS；NAL type=5 兜底判定关键帧（华为编码器常不置 key flag）

### 3.3 音频链路

```
AudioCapturer(16k/mono/S16LE)
  → NAPI writePcm(ArrayBuffer)
  → AacEncoder（OH_AudioCodec，20ms 帧，TSFN 回传）
  → ① RTSP track1（RFC 3640）
  → ② fMP4 buildAudioSegment()（mp4a + esds）
```

 ASC 与 SPS/PPS 到齐后才建 `Fmp4Muxer`，避免 init segment 中途变更破坏 MSE 会话。

### 3.4 控制 API（`MjpegServer.ets`）

原先返回 `{"ok":false,"unsupported":...}` 的端点已改为真实生效：

`/api/bitrate`、`/api/gop`、`/api/fps`、`/api/fixedfps`、`/api/resolution`、`/api/cycle-resolution`、`/api/audio`、`/api/rtsp`、`/api/password`、`/api/reset`、`/api/feedback`（低帧率自动降码率）、`/api/force-idr`。

`/api/state` 对齐安卓字段：真实 `bitrate/gop/fpsLimit/fixedFps/rtspEnabled/audioRunning/audioSampleRate/codecHex/supported/addresses`；`videoClients` 只统计真正在看画面的连接（MJPEG + fMP4 + RTSP），修复此前误把轮询连接算作观众的问题。

---

## 4. M3 实现明细

| 项 | 实现 |
|---|---|
| 暂停/恢复 | RTSP PAUSE 真实停推；`/api/pause` 停 MJPEG 帧推送 |
| 空闲省电 | 2s 巡检，10s 无人观看 → `CameraSvc.setEncodingEnabled(false)` 停 VideoOutput（保留预览），有人接入秒级恢复 |
| 连接统计 | HTTP 每条连接记录 ip/UA/类型/起始时间；RTSP 按会话聚合；UI「连接」Tab 与 `/api/clients` 显示真实数据，历史保留 20 条 |
| mDNS | `mdns.addLocalService('_camstream._tcp', :8080)`，停止推流时 `removeLocalService`；失败只记日志不影响直连 |
| 屏幕常亮 | 推流期间 `window.setWindowKeepScreenOn(true)`，停止时恢复 |
| UI 收敛 | 「熄屏持续推流」改为「前台推流」；「开机自启」改为「进入本页自动推流」；「无操作自动锁屏」改为「平台不支持」说明；服务通道开关真实启停 RTSP |

---

## 5. 关键文件

**新增**
- `entry/src/main/ets/model/RtspServer.ets`
- `entry/src/main/ets/model/AudioSvc.ets`
- `entry/src/main/cpp/audio_encoder.h/.cpp`

**修改**
- `entry/src/main/cpp/h264_encoder.h/.cpp`、`encoder_bridge.cpp`、`CMakeLists.txt`（链接 `libnative_media_acodec.so`）
- `entry/src/main/ets/model/NativeEncoder.ets`、`MjpegServer.ets`、`Fmp4Muxer.ets`、`CameraSvc.ets`
- `entry/src/main/ets/pages/Server.ets`

---

## 6. 验证状态

- ✅ `hvigorw assembleHap --no-daemon` 全量编译成功（ArkTS + native）
- ✅ 真机端到端验证完成（2026-11-25，WiFi 调试 `192.168.43.94:41389`）：

| 验证项 | 实测结果 |
|---|---|
| RTSP OPTIONS | `200 OK`，Public 列出全部方法 |
| RTSP 鉴权 | 无密码 `401` + `WWW-Authenticate: Basic realm="CamStream"` |
| RTSP DESCRIBE | SDP 含视频 `sprop-parameter-sets=Z2QAH6y1AoAtk1AQEBB4QCFQ,aO4zyPA=` + 音频 `m=audio 0 RTP/AVP 97 ... config=1408` |
| RTSP SETUP/PLAY | TCP interleaved 成功，Session ID 一致；4 秒收到 817 个 RTP 包 / 838KB |
| HTTP fMP4 回归 | 拉到 `ftyp×1 + moov×1 + moof×314 + mdat×314`；`moov` 内 `trak=2, avcC=1, esds=1, mp4a=1`（视频+AAC 双轨） |
| HTTP 控制面 | `/api/login?pwd=xxx` 设 Cookie；`/api/state` 字段齐全且真实 |
| 音频链路 | AudioCapturer 16k/mono → native AAC-LC → RTSP track1 + fMP4 音轨，ASC=`0x12 0x10` |
| 空闲省电 | 10s 无人 `idlePaused=true` 停编码；有人接入自动恢复 `false` |

### 真机验证中发现并修复的两个 bug

1. **`/api/state` 状态字段失真**：h264 硬编路线下 `frameSeq/fps/actualW/actualH` 恒为 0（原统计只挂在 MJPEG `pushFrame`）。新增 `MjpegServer.noteEncodedFrame()`，在 `onH264Frame` 每帧调用，实测恢复为 `fps=24, frameSeq=604, 1280x720`。
2. **AAC ASC 恒为 0，音轨丢失**：华为 Hisi AAC 编码器不通过 `OnOutputFormatChanged` 的 `OH_MD_KEY_CODEC_CONFIG` 给 ASC，导致 SDP 无 `m=audio`、fMP4 只有视频轨。改为按 AAC-LC 标准由采样率/声道数合成 2 字节 ASC（`0x12 0x10`），并在拿到 ASC 时主动 `tryBuildMuxer()`。实测 SDP 出现音频轨、fMP4 `esds/mp4a` 就位。

> 验证方式：WiFi 调试连接（`hdc tconn <ip>:<port>`）不稳定、跨命令会掉线，所有 hdc 操作在同一 shell 会话内串联执行；HTTP 控制面用 curl + Cookie 文件，RTSP 用 Python socket 手写握手。

---

## 7. 已知限制 / 后续

1. **未做**：WebRTC 发布、HLS、HTTPS 服务端（第三方 TLS 栈）。~~RTSP-over-HTTP 隧道~~ 已由 M4/T1 补齐。
2. **未做**：前台长时任务保活。鸿蒙熄屏后系统回收相机/麦克风，即使申请长时任务也无法持续采集；产品定位保持「前台 + 屏幕常亮」。
3. **热改参数**：`OH_VideoEncoder_SetParameter` 是否接受运行时改 GOP 取决于平台编码器实现；返回 false 时 UI 提示「下次启动推流生效」。
4. **`forceIdr`**：已由 M4/T2 打通（`OH_MD_KEY_REQUEST_I_FRAME`），编码器未运行时仍返回 `false`。

---

## 8. M4 本批交付（T1/T2/T3/T4/T5/T7）

> 本批**未在带 SDK 的机器上编译**（交接环境无 DevEco/hvigorw），所有验证为静态符号交叉检查 + 离线协议/算法参考实现自检。真机验收清单见 `DELIVERY.md`。

| 任务 | 内容 | 关键文件 |
|---|---|---|
| T2 | 强制 IDR：`requestIdr()` → NAPI `forceIdr` → `/api/force-idr` 真实生效 | `cpp/h264_encoder.{h,cpp}`、`cpp/encoder_bridge.cpp`、`ets/model/NativeEncoder.ets`、`ets/pages/Server.ets` |
| T3 | 观看者计数按「人」去重；`clients` 恢复为 socket 连接数，`videoClients` 独立 | `ets/model/MjpegServer.ets`、`ets/model/RtspServer.ets`（`RtspStats.peerIps`） |
| T1 | RTSP-over-HTTP 隧道 `GET/POST /rtsp`（sid 配对、内部桥接 8554、base64、上限 16、90s 空闲巡检） | 新建 `ets/model/RtspTunnel.ets`、接线 `MjpegServer.ets` |
| T4 | 控制 API 收尾：`/api/clients/clear` 真清空；`/api/af`、`/api/quality`、`/api/awb`、`/api/manual`、`/api/behavior` 返回结构化 `ok:false + reason` | `ets/model/MjpegServer.ets` |
| T5 | fMP4 live duration 填 6h 有限值（`mvhd`/`tkhd`/`mdhd`），解决鸿蒙 AVPlayer 把直播当有限时长文件、周期冻结 | `ets/model/Fmp4Muxer.ets` |
| T7 | MJPEG `/video` 与 `/snapshot.jpg` 帧源：第二路 `ImageReceiver` 取相机 JPEG（~2fps 节流），与 H.264 统计隔离 | `ets/model/CameraSvc.ets`、`ets/model/MjpegServer.ets` |

**能力表增量**

| 端点 | M3 状态 | M4 状态 |
|---|---|---|
| `POST /api/force-idr` | 恒 `ok:false` | 真实触发编码器 IDR（未运行则 `ok:false`） |
| `GET/POST /rtsp` | 不存在（404） | RTSP-over-HTTP 隧道，单 8080 端口可播 |
| `/api/clients/clear` | 仅清数组 | 断开所有视频观看连接 + 清元数据，返回 `cleared:N` |
| `/api/quality` | 空壳 | `ok:false + reason`（相机无独立 quality 参数） |
| `/api/af` | 空壳 | 走 `CamControl.setFocus`，失败即 `ok:false + reason` |
| `/api/awb`、`/api/manual`、`/api/behavior` | 部分 404 | 统一结构化 `unsupported + reason` |
| `/api/state` | `clients` 被塞成观看人数 | `clients` = socket 连接数；新增 `videoClients`/`tunnelClients`/`peerIps`/`jpegFrameSource` |

