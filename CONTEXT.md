# 技术现状与实现细节（交接背景）

> 本文档描述**代码当前真实状态**，不是计划。凡标「已验证」的结论都有真机实测记录，修改时请当作不可回退的基线。

---

## 1. 应用定位

`com.hermes.camviewer`（工程名 `harmony-cam-viewer`）是一个鸿蒙手机应用，两种模式：

- **观看端**：连别人的摄像头（RTSP / MJPEG / HTTP fMP4 / WebRTC 客户端）。
- **当摄像头（服务端）**：本机采集 → H.264/AAC 编码 → 对外提供 HTTP 8080 + RTSP 8554。

本轮只改**服务端**。平台限制：鸿蒙第三方应用熄屏/切后台后系统会回收相机与麦克风，所以产品定位是「**前台推流 + 屏幕常亮**」，不做熄屏推流、开机自启、自动锁屏。

---

## 2. 服务端数据流

```
CameraSvc (CameraKit)
  VideoOutput ──surfaceId──> H264Encoder (OH_VideoEncoder, Surface 模式, 零拷贝)
                                │ TSFN 回调 (Annex-B NALU + ptsMs + keyFrame)
                                ▼
AudioSvc (AudioCapturer 16k/mono/S16LE)
  PCM ──writePcm──> AacEncoder (OH_AudioCodec AAC-LC, 20ms 帧)
                                │ TSFN 回调 (AAC 帧) + 合成 ASC
                                ▼
                        Server.ets  (帧总线 / 接线层)
                     ┌──────────┴───────────┬─────────────────┐
                     ▼                      ▼                 ▼
              Fmp4Muxer              MjpegServer         RtspServer
        (init + moof/mdat)      (/stream.mp4 缓存队列)   (RTP 打包/FU-A)
                     │                      │                 │
                     └──────────┬───────────┘                 │
                                ▼                             ▼
                      HTTP 8080: /stream.mp4           TCP/UDP 8554
                      /video (MJPEG) /snapshot.jpg      rtsp://ip:8554/live
                      /api/* 控制面
```

关键接线在 `pages/Server.ets`：

- `aboutToAppear`：`configure(pwd)`、注入 `CamControl`（把相机/编码器方法暴露给 HTTP 层）。
- `startStream()`：先启编码器拿 `surfaceId` → `cam.open(..., surfaceId)` → `server.start()` → `setRunning(true)`。
- `stopStream()`：逆序释放（server → cam → encoder），避免 surface 悬挂。
- `onH264Frame(frame)`：config 帧提 SPS/PPS；`frame.keyFrame` 决定是否刷新 fMP4 起始缓存；每帧调 `server.noteEncodedFrame(w,h,bytes)` 供 `/api/state` 统计。
- 时间轴：视频用 `frame.ptsMs - streamStartMs`，音频用 `Date.now() - streamStartMs`，两条轨统一到推流相对时间（曾经差 5 天，已修）。

---

## 3. 文件职责

| 文件 | 行数 | 职责 | 本轮是否改 |
|---|---|---|---|
| `ets/model/MjpegServer.ets` | 774 | HTTP 1.1 手写服务端、全部 `/api/*`、MJPEG、fMP4 分发、鉴权、连接统计 | ✅ 改（隧道分支、计数、控制 API） |
| `ets/model/RtspServer.ets` | 703 | RTSP 服务端（OPTIONS/DESCRIBE/SETUP/PLAY/PAUSE/TEARDOWN/GET_PARAMETER），UDP + TCP interleaved，FU-A，Basic 鉴权 | ⚠️ 仅补统计/必要接口 |
| `ets/model/RtspTunnel.ets` | — | **待新建**：RTSP-over-HTTP 隧道 | ✅ 新建 |
| `ets/model/Fmp4Muxer.ets` | 490 | fMP4 封装：`buildInitSegment()` / `buildMediaSegment()` / `buildAudioSegment()` | ⚠️ 仅 T5 duration |
| `ets/model/AudioSvc.ets` | 127 | AudioCapturer 采集与 PCM 下送 | ❌ |
| `ets/model/CameraSvc.ets` | 279 | CameraKit 会话、VideoOutput、变焦/曝光/手电 | ⚠️ 仅 T4 对焦 / T7 JPEG 帧源（若做） |
| `ets/model/NativeEncoder.ets` | 72 | NAPI 封装（start/setParameter/stop + 音频） | ✅ 加 forceIdr |
| `ets/pages/Server.ets` | 1570 | 推流页 + 全部接线 + `CamControl` 实现 | ✅ 接线 |
| `cpp/h264_encoder.cpp` | 215 | OH_VideoEncoder Surface 硬编 | ✅ 加 requestIdr |
| `cpp/encoder_bridge.cpp` | 325 | NAPI 导出（start/setParameter/stop/音频） | ✅ 加 forceIdr |
| `cpp/audio_encoder.cpp` | 265 | OH_AudioCodec AAC-LC + ASC 合成 | ❌ |
| `cpp/mp4_demuxer.cpp` | 606 | 客户端 fMP4 解封装 | ❌ 禁改 |
| `ets/pages/Watch.ets` | 1468 | 观看页 | ❌ 禁改 |

---

## 4. 通道现状矩阵

| 通道 | 端点 | 状态 | 备注 |
|---|---|---|---|
| HTTP 控制台 / 登录 | `GET /`、`POST /api/login?pwd=` | ✅ 已验证 | 登录成功 `Set-Cookie: camtoken=...`（Max-Age 86400），媒体端点也接受 Cookie |
| MJPEG | `GET /video`、`/stream.mjpeg` | ⚠️ 端点存在但**无帧源** | `pushFrame()` 无调用方；切硬编后 JPEG 链路缺失（本轮 T7） |
| 快照 | `GET /snapshot.jpg` | ⚠️ 同上，返回 404 `no frame` | 同上 |
| H.264 裸流 | `/stream.h264` | ❌ 未实现 | 安卓有；本轮不做 |
| fMP4 | `GET /stream.mp4` | ✅ 已验证 | `ftyp + moov + moof/mdat` 流式；MSE 443 分片 append 成功 |
| RTSP | `rtsp://ip:8554/live` | ✅ 已验证 | UDP + TCP interleaved；4 秒 817 包/838KB |
| RTSP-over-HTTP 隧道 | `GET/POST /rtsp` | ❌ **本轮 T1** | 安卓 `TunnelRtspClient` 依赖 |
| WebRTC | `/api/webrtc/*` | ❌ 暂缓 | 鸿蒙无官方 WebRTC 栈，P2 |
| HLS | — | ❌ 不做 | 两端都没有，延迟大 |
| 状态 | `GET /api/state` | ✅ | 字段对齐安卓，含 `clients`/`videoClients`/`rtsp`/`audio`/编码参数 |
| 连接明细 | `GET /api/clients` | ✅ | 在线 + 历史 20 条 |

已真实生效的控制 API：
`/api/bitrate`、`/api/gop`、`/api/fps`、`/api/fixedfps`、`/api/resolution`、`/api/cycle-resolution`、`/api/audio`、`/api/rtsp`、`/api/password`、`/api/reset`、`/api/feedback`（低帧率自动降码率）、`/api/pause`、`/api/force-idr`（当前恒 false，T2 修）、`/api/switch`、`/api/zoom`、`/api/torch`、`/api/exposure`、`/api/login`。

仍为 `unsupported`：`/api/quality`、`/api/af`、`/api/awb`、`/api/manual`、`/api/webrtc/*`、`/api/clients/clear`、`/api/behavior`（T4 处理）。

---

## 5. fMP4 容器：不可回退的六条

这些是排查 MSE 报错时逐条对齐出来的，**改任何一个字段都可能让播放器重新报错**：

1. `tfhd` flags = `0x020000`，只置 `default-base-is-moof`。**不能**带 `base-data-offset-present`（MSE 明确禁止）。
2. 一个视频帧的所有 NALU 合成**一个 sample**，`sample_size` = 实际写入字节数（含每个 NALU 前 4 字节长度前缀）。曾经漏算 4 字节导致解码器读截断帧（`Failed to prepare video sample`）。
3. `avcC` 的 `numOfPictureParameterSets` 必须是 1（曾误写成 PPS 字节长度）。
4. `trex` payload 必须 24 字节，含 `default_sample_flags`。
5. `mfhd` 结构是 `version/flags(4) + sequence_number(4)`，不能只写 seq。
6. `moov` 内每个 box 的字段必须齐全（`mvhd`/`tkhd`/`mdhd` 的 version+flags、16 字节 matrix、`stts`/`stsc`/`stco` 的 entry_count）；缺字段会导致 `tkhd track_id` 全 0。

播放侧约束：
- 新连接必须从 **IDR** 起播。`mp4Segments` 是「从最近关键帧起」的分片队列，`mp4NeedKey` 里的连接跳过 P 帧。
- `ftyp/moov` 必须最先到。HTTP 层为此引入每连接串行发送链（`sendChains`），这修掉过一次「首字节不是 ftyp」的乱序事故。

音频轨：`mp4a` + `esds`，ASC = `0x12 0x10`（AAC-LC / 16kHz / mono），由 `audio_encoder.cpp` 在 `start()` 成功后**手工合成**——华为 Hisi 编码器不走 `OnOutputFormatChanged` 的 `OH_MD_KEY_CODEC_CONFIG`，`codec_data` flag 也不触发。SDP 里对应 `config=1408`（base64）。

---

## 6. HTTP 层实现要点（改之前必须知道）

- 手写 HTTP/1.1：`parseRequest(raw)` 解析请求行 + 头（key 统一小写）+ Cookie；不解析 body（`/api/login` 的密码走 query）。
- `handleClient()`：每连接一个 `buffer: string`，收到 `\r\n\r\n` 即认为头完整 → `dispatch()`；`dispatch` 返回 `true` 表示长连接（`/video`、`/stream.mp4`），此后 `isStream=true`，**不再解析后续 message**。
- 非流请求：`send` 之后等发送链排空再 `close()`，否则响应被截断（curl 000）。这个 150ms 兜底不能删。
- `sendBytes()`：所有分片走同一 Promise 链，`writeChunks()` 按 `NetConst.CHUNK` 切片。
- 鉴权：`checkAuth()` 比对 Cookie `camtoken`；`/api/login`、`/`、`/login` 免鉴权；`/api/*` 与媒体端点都要。
- 隧道要插进这套模型，最大障碍是「POST body 是原始字节」而现有 `message` 处理会 `bufToStr` 再清空——必须为隧道单开一条不经过字符串的路径。

---

## 7. RTSP 层实现要点

- `RtspServer` 监听 `0.0.0.0:8554`（`listen({address:'0.0.0.0', port:8554})`）。
- 每连接独立 `SessionHolder`；`SETUP` 分配 `sessionId`；`PLAY` 后由 `FrameBus` 推 RTP。
- 传输：`RTP/AVP/UDP;client_port=x-y`（`UDPSocket` 绑定随机本地端口）或 `RTP/AVP/TCP;interleaved=0-1`（`$<ch><len><payload>`）。
- 打包：H.264 单 NAL / FU-A（payload ≤ 1400B），M 位只在 AU 最后一包；AAC 按 RFC 3640 AAC-hbr（`sizelength=13`）。
- 鉴权：Basic，与 HTTP 共用密码；`OPTIONS` 免认证；401 后**保持连接**等重发。
- 上限 6 路；30s 僵尸巡检（`SESSION_IDLE_MS=180000` 为空闲判定，注意与隧道 90s 区分）。
- 统计通过 `rtspStats` 回调注入 `MjpegServer`（`StreamStats`：`enabled/clients/packets/frames/tunnelClients`）——`tunnelClients` 目前恒 0，T1 要填。

---

## 8. 真机调试（如果远程环境能连设备）

```bash
hdc tconn 192.168.43.94:41389      # 实际 IP 以 hdc list targets 为准
```
- **WiFi hdc 跨命令必掉线**：`tconn` 必须和后续操作写在同一条 shell 里；下一条 Bash 调用要重新连。
- 每次 `install -r` 后 `SecretStore` 解密失败 → 会**重新生成 6 位密码**，必须从手机「当摄像头 → 账户」页读；读法用 `uitest dumpLayout -p /data/local/tmp/x.xml` + `hdc shell cat`，再用 `tools/layout_dump.py` 解析。
- `hdc fport tcp:18080 tcp:8080` 同样每条命令内重建。
- 端口转发后：`curl -s "http://127.0.0.1:18080/api/login?pwd=<pwd>" -c ck.txt`，之后所有请求带 `-b ck.txt`。

---

## 9. 已知限制（写进文档，不要试图硬做）

| 限制 | 原因 |
|---|---|
| 熄屏/后台持续推流 | 系统回收相机/麦克风，长时任务也救不回来 |
| 开机自启、自动锁屏、快捷磁贴 | 鸿蒙不开放 |
| HTTPS 服务端 | socket 只有 TLS 客户端；需前置反代 |
| `forceIdr` | **不成立**，平台支持（T2 要做掉） |
| 热改 GOP/FPS | `OH_VideoEncoder_SetParameter` 是否接受取决于平台；返回 false 时 UI 提示「下次启动生效」 |
| HEVC fMP4 | 客户端解封装只支持 H.264，服务端也只出 H.264 |
| WebRTC | 无官方栈，P2 暂缓 |

---

## 10. 历史验收基线（回归时对照）

| 指标 | 实测值 |
|---|---|
| `/stream.mp4` 8 秒拉流 | 2,049,102 字节（≈256KB/s） |
| fMP4 box 结构 | `ftyp×1 + moov×1 + moof×243 + mdat×243`（M1）；M2 修复后抓包 415 分片双轨 |
| MSE append | 443/443 成功，0 失败 |
| RTSP TCP interleaved | 4 秒 817 个 RTP 包 / 838KB |
| SDP | `sprop-parameter-sets=Z2QAH6y1AoAtk1AQEBB4QCFQ,aO4zyPA=`，音频 `config=1408` |
| `/api/state` | `fps=24, frameSeq=604, resolution=1280x720` |
| 音视频轨时间差 | 45ms（修复前差 5 天） |
| 空闲省电 | 10s 无人 `idlePaused=true`，有人接入自动恢复 |

---

## 11. 交接核实：三处「文档与代码不一致」

打包本交接包时逐项核对过代码，以下三点与 `docs/` 里的历史文档描述不同，**以代码事实为准**：

1. **MJPEG / 快照没有帧源**。`MjpegServer.pushFrame()` 在全工程内没有任何调用点；`CameraSvc` 只建 `PreviewOutput` + 编码器 `VideoOutput`，没有 `ImageReceiver` / photo 输出 / `ImagePacker`。所以 `/video`、`/snapshot.jpg` 端点能应答但没有画面。历史文档写「MJPEG ✅」是 M1 之前的状态。→ 本轮 T7。
2. **`forceIdr` 其实能做**。M2 文档把它写成「native 编码器未暴露强制 IDR 接口」，但华为 AVCodec 明确支持 `OH_MD_KEY_REQUEST_I_FRAME` + `OH_VideoEncoder_SetParameter`（官方文档「典型场景的视频编码配置」示例）。→ 本轮 T2。
3. **`state.clients` 语义被覆盖**。`MjpegServer` 处理 `/api/state` 时有 `this.state.clients = videoClients`，把内部 CamState 的「连接数」字段改写成了「观看者数」；而 JSON 输出里的 `clients` 用的是 `this.clients.length`（全部 socket）。同一个名字三种含义，是「2 人在看」误显的间接原因。→ 本轮 T3。

另外一条经验值得保留：远端服务端返回的 `videoClients` 可能为 0（安卓服务端把隧道会话算成 0 的历史 bug），客户端因此改成「只认 `videoClients`、不回退 `clients`」。服务端这次修好去重后，这个字段才真正可信。
