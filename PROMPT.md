# 任务：鸿蒙摄像头服务端 v1.1 —— 补齐 RTSP-over-HTTP 隧道、强制 IDR、观看者去重，并收尾控制 API

> 这份文件是给你（远程 Agent）的完整工作指令。你没有此前的对话上下文，所有必要信息都在本文件与同目录的 `CONTEXT.md`、`TASKS.md` 里，请先读完这三份文档再动代码。

---

## 一、你的角色与最终目标

你接手的是一个**已经能跑通**的鸿蒙（HarmonyOS NEXT / API 12）应用：把手机变成局域网摄像头，对外提供 HTTP 控制台、MJPEG、fMP4（`/stream.mp4`）和 RTSP（8554）四种通道，含 H.264 硬编与 AAC 音频。

M1/M2/M3 已全部实现并在真机验证通过，**fMP4 的容器合规性问题（MSE 无法解析）也已修复**：443 个分片全部 append 成功。**不要重做已完成的部分，不要重构架构。**

本轮目标（v1.1）只有一件事：**把「安卓客户端互通」这条唯一没闭环的验收项打通，并顺手修掉与其相关的三个确定缺陷**。

按优先级：

| 编号 | 任务 | 为什么必须做 |
|---|---|---|
| **T1** | 实现 RTSP-over-HTTP 隧道 `/rtsp`（GET+POST 双连接、`x-sessioncookie` 配对） | 安卓客户端和 VLC 走反代/单端口时只能用这条通道；没有它，「与安卓客户端互通」永远无法验收 |
| **T2** | `forceIdr` 真实实现（`OH_MD_KEY_REQUEST_I_FRAME`） | 现在 `/api/force-idr` 恒返回 `false`，新客户端接入要等下一个 GOP 才有画面 |
| **T3** | 观看者计数按会话/IP 去重 | MJPEG 模式「视频走 /video + 音频走 RTSP」会把 1 个观众算成 2，UI 显示「2 人在看」 |
| **T4** | 收尾控制 API：`/api/quality`、`/api/af`、`/api/clients/clear`、`/api/behavior` | 安卓控制台会调用；目前返回 `unsupported`，能做的应该做掉，不能做的写进文档 |
| **T5** | fMP4 补 live duration（`mvhd/tkhd/mdhd` 6 小时） | 兼容 AVPlayer / ffplay 等按「有限时长」理解的播放器；MSE 与 native 解封装不受影响 |
| **T6** | 回归与长稳验证脚本 | 保证 T1~T5 没把已通过的 443 分片 / RTSP / 音频链路搞坏 |
| **T7** | 修复 MJPEG `/video` 与 `/snapshot.jpg` 无帧源 | **网页控制台（`GET /`）就是 `<img src="/video">`，现在等于黑屏**；`pushFrame()` 没有任何调用方。详见 T7 |

> **重要发现（交接时核实过代码）**：M1 从 JPEG 链路切到 H.264 硬编后，`MjpegServer.pushFrame()` 已经没有任何调用点，项目里也不存在 `ImageReceiver` / `ImagePacker` / `photoOutput.capture`。所以 `/video`、`/stream.mjpeg`、`/snapshot.jpg` 三个端点虽然返回 200，但拿不到帧。M2/M3 文档里没有记录这一点，按本文件 T7 处理；如果设备实测证明有帧（例如某处运行时注入），以实测为准并在 DELIVERY 记录。

**验收的终局标准**：一台安卓手机（跑 `android-cam-stream` 客户端）在只映射 8080 一个端口的网络环境下，能通过 HTTP 隧道看到鸿蒙手机的实时画面与声音，控制台能改码率/分辨率/手电筒，UI 人数显示正确。

---

## 二、工作目录与工程

```
<交接包根>/
├── PROMPT.md              ← 本文件
├── CONTEXT.md             ← 架构、数据流、协议细节、已知坑（必读）
├── TASKS.md               ← 任务分解与验收清单（必读，按它交付）
├── project/               ← 可编译的工程快照（就是你要改的代码）
├── docs/                  ← 原项目文档（差距分析 / M2M3 实现说明 / HTTP fMP4 修复记录）
├── reference-android/     ← 安卓服务端参考实现（隧道/RTSP/鉴权/fMP4 的原始 Kotlin）
├── tools/                 ← 离线校验与播放验证脚本
└── samples/               ← 两个真实抓流样本，用于离线回归
```

工程根是 `project/`，关键路径：

- `project/entry/src/main/ets/model/MjpegServer.ets`（774 行）— HTTP 服务端 + 全部控制 API
- `project/entry/src/main/ets/model/RtspServer.ets`（703 行）— RTSP 服务端（8554）
- `project/entry/src/main/ets/model/Fmp4Muxer.ets`（490 行）— fMP4 封装
- `project/entry/src/main/ets/pages/Server.ets`（1570 行）— 推流页，把相机/编码器/各服务接线起来
- `project/entry/src/main/cpp/h264_encoder.cpp`、`encoder_bridge.cpp` — H.264 硬编与 NAPI
- `project/entry/src/main/cpp/audio_encoder.cpp` — AAC 编码

**先读这四份再动手**（顺序建议）：
1. `CONTEXT.md`（本包）
2. `docs/HARMONY_SERVER_M2_M3_IMPLEMENTATION.md`
3. `project/entry/src/main/ets/model/MjpegServer.ets`
4. `reference-android/RtspTunnel.kt`（T1 的移植蓝本，含注释里的协议说明）

---

## 三、环境与构建

- 需要 DevEco Studio 5.0 或 command-line-tools，**API 12（`compatibleSdkVersion: 5.0.0(12)`）**，含 native（CMake/NDK）工具链。
- 首次构建前在 `project/` 下执行 `ohpm install`（根 `oh-package.json5` 依赖 `@ohos/webrtc@1.0.2`，供客户端 WebRTC 播放用；拉不到依赖会编译失败，此时**不要**为了绕过而删客户端代码，直接向用户说明网络限制）。
- 工程**没有附带 `hvigorw` / `hvigorw.bat` 包装脚本**，用 DevEco 或 command-line-tools 自带的全局 `hvigorw`，并在 `local.properties` 里指向你的 SDK 路径。
- native 里的 mbedtls 是**预编译 ARM64 静态库**（`third_party/mbedtls/lib/*.a`）。为**真机（arm64）**构建；x86_64 模拟器会因架构不匹配链接失败，这不是代码问题，别去改 CMake。
- 构建命令（在 `project/` 下）：
  ```bash
  hvigorw assembleHap --no-daemon
  ```
  成功标志：`BUILD SUCCESSFUL`，产物 `project/entry/build/default/outputs/default/entry-default-unsigned.hap`（未配签名时为 unsigned）。
- 交接包里的 `project/build-profile.json5` **已剥离本机签名配置**（原文件另存为 `build-profile.origin-with-signing.json5`，仅作参考，含本机绝对路径与密码哈希，不要使用、不要提交）。若你要装真机，用自己的 DevEco 自动签名生成 `signingConfigs` 即可。
- 现有构建日志样例在 `docs/` 之外没有附带，只看 `BUILD SUCCESSFUL` 与错误行即可。

**如果环境里没有鸿蒙 SDK / 无法编译**：允许只交付代码 + 静态审查结论，但**必须在交付说明的第一行明确写「未编译验证」**，不允许暗示已通过编译。

---

## 四、任务详情

### T1（P0）RTSP-over-HTTP 隧道 `/rtsp`

**现状**：`MjpegServer.ets` 里 `/api/rtsp-tunnel` 只是一个开关（等价于 `/api/rtsp`），**没有任何隧道实现**；`RtspServer` 只监听 8554 TCP/UDP。`StreamStats` 接口里已预留 `tunnelClients: number` 字段但没有赋值。

**协议要求**（与 `reference-android/RtspTunnel.kt` 完全一致，安卓客户端 `TunnelRtspClient.kt` 按这套实现）：

1. 客户端开**两条** HTTP 连接，用同一个 `x-sessioncookie: <sid>` 配对：
   - `GET /rtsp` + `x-sessioncookie` → 服务端回 `200 OK`、`Content-Type: application/x-rtsp-tunneled`，**此后不再有 HTTP 分帧**，裸字节就是 RTSP 响应流（长连接）。
   - `POST /rtsp` + 同一 `x-sessioncookie` → body 是裸 RTSP 请求（可能是 base64，见下），原样写进上游。
2. 每条隧道在内部开一条到 `127.0.0.1:8554` 的 TCP 连接；POST 字节写进去，8554 吐出来的字节写回 GET 通道。**不要在这一层重新实现 RTSP**，认证/SDP/RTP/省电联动全部复用 `RtspServer`。
3. `Content-Transfer-Encoding: base64` 时先解码一次；解不开就按原始字节转发。
4. 上限 16 条隧道；空闲 90s（既无 POST、上游也无数据）主动关闭；30s 巡检一次。`sid` 只允许 `[A-Za-z0-9_-]{1,64}`。
5. GET 先到、POST 后到是常态，必须**先建占位再配对**，不能要求顺序。
6. 关闭语义：任一侧断开，另一端与上游一起关；`GET` 通道关闭要能从 tunnel 表中移除并递减计数。

**实现落点建议**：
- 新增 `project/entry/src/main/ets/model/RtspTunnel.ets`（不要塞进 `MjpegServer.ets`，它已经 774 行），对外暴露 `acceptGet(client, sid)` / `acceptPost(client, sid, initialBody)` / `stats()` / `shutdown()`。
- `MjpegServer.dispatch()` 目前返回 `boolean`（true=长连接），隧道需要异步建上游连接。**给 `dispatch` 增加一条隧道分支**：GET 命中时直接接管该连接的后续 `message` 事件（`isStream` 语义要扩展，不能让 `handleClient` 的 `buffer=''` 与 `close` 逻辑把它踢掉），POST 命中时不回 HTTP 响应、持续读 body 转发。改 `handleClient` 时注意：现在所有 `message` 都 `bufToStr` 拼字符串并清空 buffer，**隧道的 POST body 必须走原始字节路径**（`value.message` 直接转 `ArrayBuffer`），不能经过字符串往返，否则 base64/二进制会被破坏。
- ArkTS 里建客户端 TCP：`socket.constructTCPSocketInstance()` → `connect({ address: { address: '127.0.0.1', port: 8554 } })` → `on('message')` 回写 GET 通道。**不要用 `net.connect`**。
- 所有写 GET 通道的字节必须走 `MjpegServer` 现有的发送链（`sendChains`）或在隧道内部自建串行队列，**禁止并发 `send`**（这是本项目已踩过的坑：并发写会导致字节交错、首字节不是 `ftyp`）。
- `Server.ets` 注入的 `rtspStats` 回调里补 `tunnelClients: tunnel.stats().clients`，并在 `/api/state` 输出（安卓控制台会读）。

**验收（A 级，离线可做）**：
- 用 `tools/` 里自带的脚本或新写一个 `tools/tunnel_probe.py`：本机起一个假上游（`127.0.0.1:8554` echo RTSP `OPTIONS` 响应），验证 GET+POST 配对后 POST 的 `OPTIONS` 能收到 `RTSP/1.0 200 OK`，且响应不带 HTTP 头。
- base64 分支：POST body 用 base64 包装同一请求，结果一致。
- 断开 GET 后隧道表清空、计数归零。

**验收（B 级，需真机+反代）**：
```bash
# 只映射 8080 的场景
ffplay -rtsp_transport http "rtsp://<手机IP>:8080/live"
vlc "rtsp://<手机IP>:8080/live"
```
出画即通过。安卓客户端在「隧道」模式下能连上并出画（这一步由用户执行）。

---

### T2（P0）`forceIdr` 真实实现

**现状**：`Server.ets:294` 里 `forceIdr: (): boolean => { return false; }`，`/api/force-idr` 因此恒返回 `ok:false`。`h264_encoder.cpp` 的 `setParameter()` 只处理码率/GOP/帧率。M2 文档把它列为「已知限制 4」。

**结论先行：平台是支持的。** 华为官方文档明确给出运行时请求 IDR 的写法（`OH_MD_KEY_REQUEST_I_FRAME`，`native_avcodec_base.h` 中定义，`OH_VideoEncoder_SetParameter` 调用后下一帧即为关键帧）：

```cpp
OH_AVFormat* f = OH_AVFormat_Create();
OH_AVFormat_SetIntValue(f, OH_MD_KEY_REQUEST_I_FRAME, 1);
int32_t ret = OH_VideoEncoder_SetParameter(impl_->codec, f);
OH_AVFormat_Destroy(f);
```

改动链路（四处，缺一不可）：
1. `h264_encoder.h/.cpp`：新增 `bool requestIdr()`（检查 `running` 与 `codec` 非空，失败打日志返回 false）。
2. `encoder_bridge.cpp`：新增 NAPI `forceIdr`（无参，返回 boolean），加入 `napi_property_descriptor desc[]`。
3. `NativeEncoder.ets`：`NativeEncoderModule` 接口加 `forceIdr(): boolean`，类上加方法（未运行返回 false）。
4. `Server.ets`：`forceIdr: (): boolean => enc.forceIdr()`（按现有成员名接线）。

**不要**在 ArkTS 层用「把 GOP 改成 1 再改回来」的假实现——会产生 1 秒全 I 帧的码率尖峰。

**验收（A 级）**：编译通过；`/api/force-idr` 返回 `{"ok":true}`；`onH264Frame` 里 config 帧之后紧跟 keyFrame（日志可验证）。
**验收（B 级）**：浏览器打开 `/stream.mp4`，点控制台「强制 IDR」，黑屏到出画 < 300ms。

---

### T3（P0）观看者计数去重

**现状**：`MjpegServer.ets:203`
```ts
videoClientCount(): number { return this.mp4Clients.length + this.mjpegClients.length; }
```
`/api/state` 里 `videoClients = videoClientCount() + rtspClients`。MJPEG 模式下一个观看者是「`/video` 一条 + RTSP 音频一条」，于是 `videoClients` 恒为 2；客户端 `Watch.ets:684` 只要 `videoClients > 1` 就渲染「2 人在看」，所以单人观看显示成了 2 人。

另外同一处还有第二个语义混乱：`this.state.clients = videoClients`（内部 CamState 字段被赋成了观看者数），而 JSON 输出里的 `clients` 又是 `this.clients.length`（全部 HTTP socket，含 `/api/state` 轮询与隧道 GET/POST 双连接）。两个 `clients` 含义不同，读的人极易误判。

**目标**：`videoClients` 表达「有多少个不同的人在看画面」，而不是「开了多少条连接」。

**实现要求**：
- 按「会话/IP + 通道类型」归并：同一 `ip` 的 `/video`、`/stream.mp4`、RTSP（含隧道）只算 1 个观看者。
- `mp4Clients` 与 `mjpegClients` 同一 IP 也去重（浏览器可能同时拉 `/video` 与 `/stream.mp4`）。
- `clients` 保持「全部 HTTP socket 连接数」语义（安卓控制台用它判断负载），**不要**再等于 `videoClients`；内部 `state.clients` 也应存真实连接数，两个字段各自独立。
- IP 来源：`connMeta` 里已经有 `ip`（`client.getRemoteAddress()`），RTSP 侧用 `session.peerIp`；取不到时归入 `unknown`，不要把 `unknown` 合并成 1 个。
- 隧道 GET/POST 两条连接属于同一个观看者，按 `sid` 归并。

**验收（A 级）**：写一个纯函数 `countDistinctViewers(...)` 并附最小单测式自检（可放在 `tools/` 下的 Node/Python 脚本里，把输入输出表列出来即可，不要求 ArkTS 测试框架）。
**验收（B 级）**：1 个观看者任意模式（MJPEG / HTTP 完整流 / RTSP / 隧道）下 `/api/state` 的 `videoClients` 恒为 1，`clients` 可为 2~3。

---

### T4（P1）控制 API 收尾

现在 `/api/quality`、`/api/af`、`/api/awb`、`/api/manual`、`/api/clients/clear`、`/api/behavior` 统一返回 `{"ok":false,"unsupported":...}`（`MjpegServer.ets:724`）。逐项处理：

| 端点 | 处理方式 |
|---|---|
| `/api/quality`（JPEG 质量 30–95） | 若 T7 做了 ImagePacker 链路，就在这里用 `packing(quality)` 真实生效并写进 `/api/state`；若 T7 跳过，则保持 `unsupported` + `reason:"no jpeg encoder"` |
| `/api/clients/clear` | 真实实现：清空连接历史（`ClientStore` / `connHistory`），返回 `{"ok":true,"cleared":N}`。低风险，必做 |
| `/api/af`（对焦模式/点按对焦） | `CameraSvc` 已有 `setFocus` 回调占位。用 `session.setFocusMode` / `setFocusPoint`（CameraKit）。平台不支持则保持 `unsupported` 并在文档写明原因 |
| `/api/behavior`（运动侦测/行为） | 两端都没有真实能力，**保持 unsupported**，但响应体加 `"reason"` 字段说明，便于控制台展示 |
| `/api/awb`、`/api/manual` | 鸿蒙 CameraKit 无手动白平衡/ISO 稳定接口，保持 `unsupported` + `reason` |

原则：**能做的做掉，不能做的如实上报，绝不返回假 `ok:true`。**

---

### T5（P1）fMP4 live duration

**现状**：`Fmp4Muxer.ets` 的 `mvhd`（第 95 行）、`tkhd`（118 行）、视频 `mdhd`（135 行）duration 全写 `0`。MSE 认，但 AVPlayer / 部分播放器会把它当「已结束」。

**目标**：按安卓 `Fmp4Muxer.kt` 的做法给 6 小时有限时长（`LIVE_DURATION_MS = 6*3600*1000`）：
- `mvhd.duration = 6h`（timescale=1000）
- `tkhd.duration = 6h`（movie timescale）
- 视频 `mdhd.duration = fps*1000*6*3600`
- 音频 `mdhd.duration = sampleRate*6*3600`

注意 version 0 是 32 位无符号：`fps=60` 时 1.296e9 < 2^32，安全；若将来支持更高帧率需改 version 1，请在代码注释里写明上限。

**必须回归**：改完用 `tools/mp4check.py samples/sample-dual-track-415frag.mp4` 的同类校验跑新抓的流，确认 `moov` 结构不变、`moof/mdat` 数量不变、MSE 仍能 append（`tools/mse_probe.html`）。**如果 MSE 出现任何回归，回滚这一项**，它优先级最低。

---

### T6（P0）回归与验证工具

1. `tools/mp4dump.py`（看 box 树）、`tools/mp4check.py`（结构校验）已存在，直接用：
   ```bash
   python tools/mp4dump.py samples/sample-dual-track-415frag.mp4
   # 期望：ftyp×1 moov×1 moof×415 mdat×415，tracks 1=vide/avc1 2=soun/mp4a
   ```
2. 新增 `tools/tunnel_probe.py`（T1 用）与 `tools/state_probe.py`（拉 `/api/state` 断言 `videoClients`/`clients`/`tunnelClients`）。
3. 真机（若可用）：
   ```bash
   hdc tconn <ip>:<port>          # 必须与后续命令写在同一条 shell 里，跨命令会掉线
   hdc list targets
   hdc install -r entry-default-signed.hap
   hdc shell aa start -a EntryAbility -b com.hermes.camviewer
   hdc fport tcp:18080 tcp:8080   # 同样每条命令内重建
   curl -s "http://127.0.0.1:18080/api/login?pwd=<6位密码>" -c ck.txt
   curl -s -b ck.txt "http://127.0.0.1:18080/api/state"
   curl -s -b ck.txt "http://127.0.0.1:18080/stream.mp4" -o out.mp4 --max-time 8
   ```
   **每次 `install -r` 后密码会重置**，需在手机「当摄像头 → 账户」页重新读取 6 位数字。

---

### T7（P1）修复 MJPEG `/video` 与 `/snapshot.jpg` 的帧源

**现状（已在代码中核实）**：
- `MjpegServer.pushFrame(frame, w, h)` 是唯一写入 `latestFrame` 的入口，但 `grep -rn "pushFrame" entry/src/main/ets` **只有定义与注释，没有任何调用**。
- `CameraSvc.ets` 只创建 `PreviewOutput` 与给编码器用的 `VideoOutput`，没有 photo 输出、没有 `ImageReceiver`、没有 `ImagePacker`。
- 结果：`GET /video` 会进 MJPEG 循环但 `latestFrame.byteLength === 0` → 客户端一直空白；`/snapshot.jpg` 返回 404 `no frame`。而 `GET /` 的观看页正是 `<img src="/video">`，**所以网页控制台目前看不到画面**（只能靠 `/stream.mp4` + MSE）。

**目标**：以最低成本恢复一条 JPEG 帧源，**不影响 H.264 主链路**（帧率、码率、编码器 surface 都不能动）。

两个方案，选一个并说明理由：

1. **ImageReceiver（推荐）**：`camera.createImageReceiver(size, ImageFormat.JPEG, capacity)`，加进相机 session；`on('imageArrival')` 里 `readNextImage` 取 `image.getComponent(Jpeg)` 的 buffer → `server.pushFrame(buf, w, h)`。用节流器限制到 1~2fps（MJPEG 只需要看个大概），避免占带宽。
   - 风险：同一 session 同时挂 `VideoOutput`（编码器 surface）与 `ImageReceiver` 是否被 CameraKit 允许需实测；不允许就再建一个 `NORMAL_PHOTO` 的轻量 session 只做 JPEG 抓帧（不预览），或退到方案 2。
2. **预览帧转码**：`PreviewOutput` 的 surface 用 `OH_NativeImage` 取帧 → `ImagePacker` 编 JPEG（native 侧已有 window 相关能力，但要新写一条从 preview surface 读帧的路径，成本更高）。

**实现要求**：
- 帧源独立于编码器：编码器暂停/空闲省电时，JPEG 可以继续（或按空闲策略一起停，但要有明确语义）。
- `pushFrame()` 内部已经维护 `frameSeq/fps/frameBytes`，`noteEncodedFrame()` 维护编码侧统计——**两套统计不要互相覆盖**（`/api/state` 的 `frameSeq/fps` 以编码侧为准）。
- JPEG 质量：T4 的 `/api/quality` 如果做了，就在这里用上；没做则固定 80 并在 `/api/state` 如实报 `quality`。

**验收**
- [ ] `curl -b ck.txt "http://<ip>:8080/snapshot.jpg" -o s.jpg` → `file s.jpg` 显示 JPEG，能打开看到画面
- [ ] 浏览器 `http://<ip>:8080/`（登录后）出画面，`/video` 的 `Content-Type` 是 `multipart/x-mixed-replace`
- [ ] H.264 主链路无回归：`/stream.mp4` 分片速率与之前一致（±10%），RTSP 仍出流
- [ ] 空闲省电语义明确：无人观看 10s 后 JPEG 帧源是否停，写进 DELIVERY

**注意**：如果实测发现设备上 `/video` 其实有画面（说明存在本文件没看到的注入路径），**不要照着重写**，只需记录实际情况并跳过 T7。

---

## 五、硬性约束（违反即返工）

1. **不改客户端**。`Watch.ets`、`Fmp4Player.ets`、`NativePlayer.ets`、`mp4_demuxer.cpp`、`video_decoder.cpp`、`audio_player.cpp`、`rtsp_client.cpp`、`Connect.ets` 一律不动。本轮所有工作都在服务端（`MjpegServer` / `RtspServer` / `RtspTunnel` / `Fmp4Muxer` / `h264_encoder` / `Server.ets` 的接线部分）。
2. **不重构**。不重命名现有类/方法，不改 `/api/*` 现有字段语义，不动已经验证通过的 fMP4 容器写法（`tfhd flags=0x020000`、`trun` 单样本含 4 字节长度前缀、`avcC` 的 `numOfPictureParameterSets=1`、`trex` 24 字节 payload、`mfhd` version+flags+seq）。**这些是花了很久才对齐 MSE 的，改一个字节就可能全盘回退。**
3. **不改构建产物**。不提交 `build/`、`.hvigor/`、`.idea/`、`oh_modules/`；不修改 `AppScope/app.json5` 的包名 `com.hermes.camviewer`。
4. **ArkTS 严格模式**：禁止 `any`、`// @ts-ignore`、对象字面量裸传（需显式接口 + `as`）、`import` 必须在文件顶部、`Record<string, Object>` 赋值要显式声明类型。历史踩坑：`UDPSendOptions.address` 是 `NetAddress` 不是 string；`NetAddress.port` 是 `number|undefined` 要 `?? 0`；`AudioCapturerInfo` 字段是 `source` 不是 `sourceType`。
5. **Socket 写入必须串行**。任何 `client.send()` 都要走每条连接的单条 Promise 链（`sendChains`）或自建队列；并发写 = 字节交错 = 播放器解析失败。
6. **不欺骗控制台**：做不到的能力返回 `{"ok":false,"unsupported":...}` 或 `{"ok":false,"reason":...}`，不许返回 `ok:true` 但什么也没做。
7. **每改一处就编译一次**，日志写到 `build_<topic>.log`，最终交付里给出最后一次 `BUILD SUCCESSFUL` 的证据（日志尾部 20 行）。
8. **T7 不得破坏编码器 surface 链路**。「相机 → `VideoOutput(encoderSurfaceId)` → 编码器」是花了很久才调通的（`VideoOutput.start()` 必须在 `session.start()` 之后；`NORMAL_PHOTO` 没有 `videoProfiles`）。加 JPEG 帧源只能**增加**一路输出或另起轻量 session，不能改动现有预览/编码输出的创建顺序与 profile 选择。

---

## 六、交付格式

在 `project/` 下产出代码改动，并在 `project/DELIVERY.md` 交付说明（根目录 `DELIVERY-TEMPLATE.md` 是模板，复制后填写），包含：

1. **改动清单**：文件 → 改了什么 → 为什么（按任务编号）。
2. **编译证据**：最后一条 `hvigorw assembleHap --no-daemon` 的尾部输出（含 `BUILD SUCCESSFUL`）。
3. **验证记录**：T1~T6 每项的 A 级结果（贴命令与输出关键行）；B 级标 `NOT RUN (需要真机)` 并给出可复制执行的命令。
4. **未完成/风险**：任何没做成的事，写清卡在哪里、下一步怎么查，不要用「已优化」「基本可用」糊过去。
5. **回归确认**：明确写出「443 分片 MSE append 未回归 / RTSP 817 包未回归」这两个历史基线是否仍然成立，或说明未验证。

---

## 七、给你的排查提示（省时间用）

- `dispatch()` 里所有非流响应都是「先 send 再 close」，且 close 前要等 `sendChains` 排空，否则响应会被截断成空（curl 000）。隧道不要走这条路径。
- `/stream.mp4` 新连接必须从**最近关键帧**起播：`mp4Segments` 是从关键帧起的队列，`mp4NeedKey` 集合负责跳过 P 帧。T1 的隧道不要复用这套缓存（RTSP 自己有 SPS/PPS 补发）。
- RTSP 的每连接状态在 `SessionHolder` 里，多客户端不能共享；响应与 RTP 共用一条发送链。
- 音频 ASC 是**手工合成**的 2 字节 `0x12 0x10`（16k/mono/AAC-LC），华为 Hisi 编码器不会通过 `OnOutputFormatChanged` 给 `OH_MD_KEY_CODEC_CONFIG`。不要试图「等编码器给 ASC」，会又卡一次。
- 相机 `VideoOutput.start()` 必须在 `session.start()` **之后**调用；有编码器 surface 时用 `SceneMode.NORMAL_VIDEO`（`NORMAL_PHOTO` 的 `videoProfiles` 为空）。
- 华为编码器常常不置 keyFrame flag，RTSP 侧用 `nal type==5` 兜底判 IDR；fMP4 侧同理。

---

## 八、开工顺序

1. 读 `CONTEXT.md` → `TASKS.md` → `docs/HARMONY_SERVER_M2_M3_IMPLEMENTATION.md`
2. `ohpm install` + 跑一次基线编译，确认「我拿到的代码本身就能编译」
3. T2（最小、最快见效，建立信心）→ T3（纯逻辑）→ T1（主体）→ T7（帧源）→ T5（可跳过）→ T4（收尾）→ T6（回归）
4. 每完成一项更新 `DELIVERY.md`，不要攒到最后写

有任何与本文档冲突的现状（比如某文件已经改过、行号对不上），**以代码为准并在 DELIVERY.md 记录差异**，不要为了对齐文档去改代码。
