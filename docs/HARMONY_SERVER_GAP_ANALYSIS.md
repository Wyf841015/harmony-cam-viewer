# 鸿蒙服务端 vs 安卓服务端 · 能力差距与可行性分析

> **进度更新（2026-11-25）**：M1 已真机验证出画；**M2 / M3 代码已完成并全量编译通过**，详见
> `HARMONY_SERVER_M2_M3_IMPLEMENTATION.md`。本文件保留原始差距分析作为基线，
> 下表中的「鸿蒙 ❌」多为分析当时的状态，不代表当前代码状态。

> 对比对象
> - **安卓服务端**：`D:\HarmonyOS\Workspace\android-cam-stream`（CameraService + MjpegServer + RtspServer + RtspTunnel + WebRtcPublisher + H264Encoder + AudioCapture + Fmp4Muxer 等 20+ 类，约 27k 行 Kotlin）
> - **鸿蒙服务端**：`D:\HarmonyOS\Workspace\harmony-cam-viewer` 的「当摄像头」模式（`pages/Server.ets` + `model/CameraSvc.ets`，约 1.3k 行 ArkTS，cpp 侧只有播放器解码）
> 生成时间：2026-11-24

---

## 0. 一句话结论

| | 安卓服务端 | 鸿蒙服务端 |
|---|---|---|
| 形态 | 完整「手机变摄像头」服务：5 条传输通道 + 编码 + 音频 + 30 余个控制 API + 鉴权 + 后台常驻 | **只有本地相机预览 + 参数面板 + 地址文案**，端口 8080/8554 从未监听 |
| 能不能被别的设备看到画面 | 能（MJPEG / H.264 / fMP4 / RTSP / WebRTC） | **不能**（无编码、无 socket server、无鉴权校验） |
| 差距性质 | — | 不是「缺几个功能」，而是**从 0 到 1 补整个推流栈** |

鸿蒙端代码自认：「编码/推流服务（RTSP / HTTP / WebRTC）在下一阶段接入」（`Server.ets:1-5`）、「推流服务通道正在接入」（`Server.ets:1056`）；页面上的「推流中」「8554 已开 / 8080 已开」「录音中」「熄屏持续推流」「H.264 角标」全是静态文案。

---

## 1. 能力矩阵（逐项对比）

图例：✅ 已具备 ｜ ⚠️ 半成品（UI 有、无实际效果）｜ ❌ 缺失

### 1.1 传输通道

| 能力 | 安卓 | 鸿蒙 | 鸿蒙缺口 |
|---|---|---|---|
| HTTP 控制台 + 控制 API（8080） | ✅ MjpegServer，单端口承载全部 | ❌ | 无 TCPSocketServer 监听 |
| MJPEG `/video`（multipart，2 帧队列保实时） | ✅ | ❌ | 无 JPEG 编码链路与 multipart 输出 |
| H.264 Annex-B 裸流 `/stream.h264` | ✅ | ❌ | 无编码器 |
| fMP4 `/stream.mp4`（浏览器 MSE 可直接播） | ✅ Fmp4Muxer | ❌ | 无封装器（`Fmp4Muxer.ets` 已从工作区删除，仅 `Fmp4Player` 播放侧） |
| RTSP 服务端（8554，UDP + TCP interleaved） | ✅ 手写 RFC2326，含 Basic 鉴权、SDP sprop、FU-A 分片 | ❌ | 无服务端（`rtsp_client.cpp` 是客户端） |
| RTSP-over-HTTP 隧道（反代单端口可用） | ✅ | ❌ | 无 |
| WebRTC 发布（VP8，STUN/TURN 可配） | ✅ | ❌ | 无 |
| HLS | ❌（两端都没有） | ❌ | — |

### 1.2 编码

| 能力 | 安卓 | 鸿蒙 |
|---|---|---|
| H.264 硬编（零拷贝 Surface 输入） | ✅ MediaCodec + CBR 探测 + 码率补偿（1080p×1.32 / 2K×1.55 / 4K×1.90） | ❌ 无（cpp 只链接 `libnative_media_vdec` 解码） |
| SPS/PPS 产出与每 IDR 补发 | ✅ | ❌（`sps_parser.cpp` 只能解不能生成） |
| 强制 IDR（对抗华为编码器不认 GOP） | ✅ 定时 1.5s 催帧 + 新客户端接入催帧 | ❌ |
| 码率 / GOP / 固定帧率 / 软件限帧 | ✅ 全套 API + 自适应降档（客户端解码 fps 反馈驱动） | ⚠️ UI 有滑杆，只改状态（`Server.ets:696-722`） |
| 分辨率热切换 | ✅ `/api/resolution` + 尺寸吸附 | ⚠️ 列表可选，选中不重开会话（`Server.ets:945-985`） |
| MJPEG（JPEG 质量 30–95） | ✅ | ⚠️ 质量滑杆只改状态 |
| AAC 编码（16k/单声道/32kbps） | ✅ AudioCapture | ❌ 无采集、无编码 |

### 1.3 音频

| 能力 | 安卓 | 鸿蒙 |
|---|---|---|
| 麦克风采集（带 AEC + NS） | ✅ VOICE_COMMUNICATION | ❌ 无 AudioCapturer |
| 音频随流（RTSP track1 / fMP4 esds / WebRTC） | ✅ | ❌ |
| 麦克风开关 | ✅ `/api/audio` | ⚠️ 只写偏好 + toast「随服务通道接入」 |

### 1.4 控制能力（服务端侧）

| 能力 | 安卓 | 鸿蒙 |
|---|---|---|
| 变焦 | ✅ 数码变焦（CROP_REGION） | ✅ 硬件 `setZoomRatio`（`CameraSvc.ets:184-196`） |
| 曝光补偿 | ✅ | ✅ `setExposureBias` |
| 手电筒 | ✅ | ✅ `setTorchMode` |
| 前后摄切换 | ✅ | ✅ 重开会话 |
| 点按对焦 / AF 模式 | ✅ AF 区域 + AF_TRIGGER_START | ❌ 无 `setFocusMode` / `setFocusPoint` |
| ISO / 白平衡 / 夜景 | ✅手动模式 | ⚠️ 只改状态 |
| 镜像 | ⚠️ 仅 CameraX JPEG 链路 | ⚠️ 只写偏好，画面无变化 |
| 旋转 | ❌ | ❌ |
| 暂停/恢复推流 | ✅ 停引擎+停麦+停编码器 | ❌（`paused` 永远 false，分支不可达） |
| 空闲省电（无人看 10s 停摄） | ✅ | ❌ |
| 服务端录像 | ❌（仅客户端录像） | ❌ |
| 服务端截图 | ✅ `/snapshot.jpg` | ❌ |
| OSD / 水印 / 运动侦测 | ❌ | ❌ |

### 1.5 鉴权与安全

| 能力 | 安卓 | 鸿蒙 |
|---|---|---|
| 默认密码（6 位随机，首次启动生成） | ✅ | ⚠️ 生成并 AES-GCM 存储，但**无人校验** |
| 密码校验 / 改密 / 重置 | ✅ `/api/login` `/api/password` | ❌ |
| Cookie（HttpOnly, 7 天）/ token | ✅ | ❌ |
| 媒体端点 `?token=` 免 Cookie | ✅ | ❌ |
| 登录限流（分桶退避 + 锁 5 分钟） | ✅ | ❌ |
| RTSP Basic 鉴权 | ✅ | ❌ |
| HTTPS / TLS 服务端 | ❌（需反代） | ❌ |
| 回环免认证 + DNS rebinding 防护 | ✅ | ❌ |

### 1.6 运维 / 状态 / 常驻

| 能力 | 安卓 | 鸿蒙 |
|---|---|---|
| `/api/state`（40+ 字段） | ✅ | ❌ |
| 连接数 / 在线明细 / 历史（落盘 200 条） | ✅ ConnectionTracker | ⚠️ UI 有「连接/历史」Tab，数据永远为空 |
| 多通道并发上限与踢人 | ✅ HTTP 64 / 长流 8 / RTSP 6 / 隧道 16 / WebRTC 1 | ❌ |
| mDNS 广播（`_camstream._tcp`） | ✅ | ❌ |
| 前台服务（foregroundServiceType=camera） | ✅ | ❌ 无长时任务、无通知、无 `KEEP_BACKGROUND_RUNNING` |
| WakeLock + WifiLock + 看门狗 | ✅ 专治华为 PowerGenie | ❌ |
| 熄屏推流 | ✅ | ❌（平台限制，见 §4） |
| 开机自启 | ✅ BootReceiver（默认关） | ⚠️ 只写偏好，鸿蒙无此能力 |
| 无操作自动锁屏 | ✅ 设备管理器 lockNow | ⚠️ 明确「鸿蒙暂未开放」 |
| 快捷磁贴开关 | ✅ | ❌ 平台无对应物 |
| Camera2 / CameraX 引擎热切 | ✅ | ❌ 单一 CameraKit 链路 |

---

## 2. 鸿蒙缺失清单（按优先级）

### P0 · 不做就永远是空壳（且可行）

| # | 能力 | 实现路径（鸿蒙 API） | 难度 |
|---|---|---|---|
| 1 | HTTP 服务端（控制页 + 控制 API + 鉴权） | `@ohos.net.socket` 的 `TCPSocketServer`（支持 listen/accept），手写极简 HTTP/1.1（参考 HEAD 版 `MjpegServer.ets`） | 中 |
| 2 | H.264 硬编 + SPS/PPS + 强制 IDR | `@ohos.multimedia.media` `AVCodec VideoEncoder`（native `OH_VideoEncoder_CreateByMime`，Surface 输入零拷贝）；相机 `PreviewOutput`/`VideoOutput` 的 surfaceId 直接给编码器 | 中高 |
| 3 | 一帧分发多路的帧总线 | ArkTS 侧 `FrameBus`（编码出一帧 → 推给所有订阅者队列，满则丢旧帧）；可参考安卓 `RtspServer` 分发模型 | 中 |
| 4 | RTSP 服务端（UDP + TCP interleaved） | 纯应用层：`TCPSocketServer` + 手写 RFC2326 + RTP FU-A 分片（安卓 `RtspServer.kt:441-1124` 可逐段移植） | 高 |
| 5 | `/api/state` 全量状态 | 对齐安卓 40+ 字段（`MjpegServer.kt:1727-1820`） | 低 |
| 6 | 鉴权（密码 token Cookie + 限流） | 纯应用层，ArkTS `cryptoFramework` 做 sha256+salt；参考 `AuthManager.kt` | 低 |
| 7 | 分辨率 / 码率 / GOP / 帧率真实生效 | 分辨率：`camera.createSession` 重建 + profile 选档；码率/GOP/帧率：编码器 `OH_MD_KEY_BITRATE` `OH_MD_KEY_I_FRAME_INTERVAL` `OH_MD_KEY_FRAME_RATE` 运行时 setParameter | 中 |
| 8 | 麦克风采集 + AAC + 随流发送 | `AudioCapturer`（16k/单声道）+ `AVCodec AudioEncoder`(AAC-LC)；打包进 RTSP track1 / fMP4 esds | 中 |

### P1 · 体验与工程完整性（可行）

| # | 能力 | 路径 | 难度 |
|---|---|---|---|
| 9 | fMP4 输出（浏览器 MSE 直接看） | 移植 `Fmp4Muxer.kt` 逻辑到 ArkTS（HEAD 有 `Fmp4Muxer.ets` 可参考） | 中 |
| 10 | RTSP-over-HTTP 隧道 | 在 8080 内桥接 127.0.0.1:8554，`TCPSocket` 双向转发 | 中 |
| 11 | MJPEG `/video` | 相机 `ImageReceiver` 或 photo 输出取 JPEG；或 `ImagePacker` 编码（帧率受限，建议 ≤15fps） | 中 |
| 12 | 点按对焦 / AF 模式 | `session.setFocusMode` + `setFocusPoint`（CameraKit 支持） | 低 |
| 13 | 连接管理（在线/历史） | 自己维护 session 表，落盘 `preferences` 或文件 | 低 |
| 14 | 空闲省电（无人看停摄） | 定时检查订阅者数量 → 停预览/编码器/麦克风 | 低 |
| 15 | 暂停/恢复推流 | 停编码器+麦，保留控制面 | 低 |
| 16 | 客户端解码 fps 反馈驱动自适应降档 | 对齐安卓 `/api/feedback` + 降档策略（`CameraService.kt:185-306`） | 中 |
| 17 | mDNS 广播 | `@ohos.net.mdns` `addLocalService` | 低 |
| 18 | 屏幕常亮（推流时） | `window.setWindowKeepScreenOn(true)` | 低 |
| 19 | 前台长时任务保活 | `backgroundTaskManager.startBackgroundRunning`（类型需选合规项，见 §4） | 中 |

### P2 · 高成本 / 收益存疑

| # | 能力 | 说明 |
|---|---|---|
| 20 | WebRTC 发布 | 鸿蒙无官方 WebRTC 栈，需引入第三方 ohos 版 libwebrtc（体积、许可、稳定性都有风险）。低延迟场景优先 RTSP，浏览器场景用 fMP4/MSE 更稳 |
| 21 | HLS | 两端都没有；且延迟大，不符合摄像头场景，建议不做 |
| 22 | HTTPS 服务端 | `@ohos.net.socket` 无服务端 TLS；只能前置 nginx 反代或引第三方 TLS 库 |

---

## 3. 鸿蒙平台「不能实现」清单（附替代方案）

| # | 安卓能力 | 鸿蒙结论 | 依据 / 替代 |
|---|---|---|---|
| 1 | **熄屏持续推流** | ❌ 不可行 | 鸿蒙第三方应用切后台/熄屏后系统回收相机与麦克风（历史代码注释也写明「纯血鸿蒙无法在熄屏后继续采集摄像头」）。替代：推流时**屏幕常亮 + 保持前台**，并明示用户不可锁屏 |
| 2 | **开机自启** | ❌ 不可行 | 鸿蒙不向三方应用开放 `BOOT_COMPLETED` 类开机广播。替代：去掉开关或改为「桌面卡片一键启动」（若有） |
| 3 | **无操作自动锁屏**（设备管理器 lockNow） | ❌ 不可行 | 无设备管理/锁屏 API（代码已明确「鸿蒙暂未开放主动锁屏能力」）。替代：调用 `power.setScreenOffTime` 调短息屏时间，或直接删除该开关 |
| 4 | **快捷磁贴开关**（QS Tile） | ❌ 不可行 | 鸿蒙无对应机制。替代：服务卡片（Form）或在 App 内提供桌面快捷方式 |
| 5 | **设备管理器防杀 / 保活** | ❌ 不可行 | 鸿蒙无同类 API；只能长时任务 + 前台通知，属系统策略约束 |
| 6 | **WifiLock 高性能模式** | ⚠️ 部分 | 无直接 API；可用长时任务 + 屏幕常亮缓解，实际仍受系统省电策略影响 |
| 7 | **HTTPS 服务端** | ❌ 不可行 | socket 仅提供 TLS 客户端；如需 HTTPS 必须自建反代 |
| 8 | **后台保持相机采集**（后台推流） | ❌ 不可行 | 同上第 1 条，属系统级限制 |

> 结论：安卓服务端里「熄屏/后台常驻/开机自启/自动锁屏/磁贴」这一整块是**平台差异导致的硬缺口**，鸿蒙端应主动收敛产品定位为「前台推流 + 屏幕常亮」，不要承诺熄屏可用。

---

## 4. 值得注意的资产：鸿蒙端历史实现可复用

`git status` 显示以下文件处于「工作区已删除」但仍在 HEAD 提交里，可直接 `git show HEAD:<path>` 取回参考：

| 文件 | 曾具备能力 |
|---|---|
| `ets/model/MjpegServer.ets` | TCPSocketServer 监听、`/video` MJPEG、`/stream.mp4` fMP4、`/snapshot.jpg`、`/api/login`、`/api/state`、遥控端点全套 |
| `ets/model/CameraCapture.ets`、`NativeEncoder.ets` | 相机带编码 surface 的采集、NAPI 编码器封装 |
| `cpp/h264_encoder.cpp/.h` | AVCodec Surface 硬编（提交 2fbbc3c、b259803） |
| `ets/model/Fmp4Muxer.ets`、`ByteWriter.ets` | fMP4 封装 |
| `ets/model/CamState.ets`、`ServerStore.ets`、`HttpUtil.ets` | 状态聚合、配置持久化、HTTP 工具 |

注意：历史版本里 `/api/bitrate` `/api/quality` `/api/audio` `/api/fps` `/api/gop` `/api/af` `/api/awb` `/api/rtsp` `/api/webrtc/enable` 也只是空壳占位，且当时没有 RTSP 服务端、没有音频采集、没有鉴权校验。**真正可借鉴的是「HTTP 服务 + 相机编码 surface 接入 + fMP4 封装」这条骨架**，RTSP/音频/鉴权仍需新写或移植安卓实现。

---

## 5. 建议实施顺序（3 个里程碑）

### M1 · 让画面能被看到（最小闭环）
1. `h264_encoder.cpp`：AVCodec VideoEncoder，Surface 输入，输出 Annex-B，SPS/PPS 缓存 + 每 IDR 补发
2. 相机 `VideoOutput` 绑定编码器 surface（替代当前纯预览）
3. `HttpServer.ets`：TCPSocketServer + `/stream.h264` + `/snapshot` + `/api/state`
4. 鉴权：密码 token + Cookie + 限流
5. 验收：VLC / ffplay 打开 `http://ip:8080/stream.h264` 能看到 1080p 画面；`/api/state` 字段与安卓对齐 ≥80%

### M2 · 补齐主力通道
6. RTSP 服务端（UDP + TCP interleaved）+ SDP + Basic 鉴权 → 验收：VLC `rtsp://ip:8554/live` 可播，与安卓客户端互通
7. 码率/GOP/帧率/分辨率真实生效 + `/api/feedback` 自适应
8. 音频：AudioCapturer + AAC → RTSP track1（验收：VLC 有声音、音画同步 <200ms）
9. fMP4 `/stream.mp4` → 验收：浏览器 MSE 直接播放

### M3 · 体验与收敛
10. 暂停/恢复、空闲省电、连接统计、mDNS、屏幕常亮、长时任务
11. 明确移除平台不支持项（熄屏推流、开机自启、自动锁屏、磁贴），UI 不再展示误导文案
12. 与安卓客户端互通回归（安卓 `TunnelRtspClient` / `ClientActivity` 连鸿蒙服务端）

---

## 6. 验收对照表（与安卓服务端对齐）

| 维度 | 安卓基线 | 鸿蒙目标 |
|---|---|---|
| 传输通道 | MJPEG / H.264 / fMP4 / RTSP(UDP+TCP) / WebRTC | H.264 / fMP4 / RTSP(UDP+TCP)（WebRTC 暂缓） |
| 控制 API | 30+ 端点 | ≥ 20（去 WebRTC、engine、clients/clear） |
| 编码 | 1080p~4K 硬编，CBR，动态码率 | 1080p 硬编起步，动态码率 |
| 音频 | AAC 16k 单声道 | 同 |
| 鉴权 | 密码 + Cookie + 限流 + Basic | 同 |
| 并发 | 长流 8 / RTSP 6 | 长流 4 / RTSP 4（先保守） |
| 后台 | 熄屏推流 | **前台 + 屏幕常亮**（平台限制） |
