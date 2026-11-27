# DELIVERY（交付说明）

> **首行声明（必读）**：本批改动**未在带鸿蒙 SDK 的机器上编译出 HAP**。交接环境无 DevEco Studio、无 `hvigorw`、无 `ohpm`，因此**没有 `BUILD SUCCESSFUL` 证据**。
>
> 但本批额外搭了一套**最小 ArkTS 编译检测系统**（`.compiler/`，55MB，不需完整 SDK），用**鸿蒙官方 TypeScript fork + 从 OpenHarmony 官方仓库拉取的真实 `@ohos.*` / `@kit.*` 类型声明**做了完整语义检查：
> **全量 33 个 `.ets` → 0 个错误**（55 条 `⚠ TS28040` 是 ArkTS 的 try/catch 建议，非编译错误）。
> 该系统已抓出并修复 1 个真问题（`AudioSvc.ets` 漏 import `BusinessError`），并用注入错误的反向验证证明其有效性（5/5 命中）。详见 `.compiler/README.md`。
>
> **仍需真机做**：`ohpm install` + `hvigorw assembleHap` 出包、端到端播放验收（见 §5.5）。类型检查通过 ≠ 能出 HAP（签名、资源、原生 `.so` 链接、ArkUI 渲染都不在校验范围内）。

---

## 0. 环境

- 鸿蒙 SDK / DevEco 版本：**NOT AVAILABLE**（交接机无 DevEco、无 SDK、无 `hvigorw`/`ohpm`）
- `hvigorw` 版本：**NOT AVAILABLE**
- `ohpm install`：**NOT RUN**（无 ohpm 二进制）
- 基线编译（改动前）：**NOT RUN** —— 因此也无法用「基线是否通过」来区分改动引入的编译错误，这是本批最大风险，见 §5.1

---

## 1. 改动清单

| # | 文件 | 改动摘要 | 对应任务 |
|---|---|---|---|
| 1 | `project/entry/src/main/cpp/h264_encoder.h` | 声明 `bool requestIdr();` | T2 |
| 2 | `project/entry/src/main/cpp/h264_encoder.cpp` | 实现 `requestIdr()`：`OH_AVFormat_Create` → `OH_MD_KEY_REQUEST_I_FRAME=1` → `OH_VideoEncoder_SetParameter` → 销毁格式；未运行/失败返 false 并 `LOGE` | T2 |
| 3 | `project/entry/src/main/cpp/encoder_bridge.cpp` | 新增 NAPI `ForceIdr`（无参→boolean，空指针保护）+ 在 `desc[]` 注册 `"forceIdr"` | T2 |
| 4 | `project/entry/src/main/ets/model/NativeEncoder.ets` | 接口加 `forceIdr(): boolean`；类方法转发 native（未 running 返 false，try/catch） | T2 |
| 5 | `project/entry/src/main/ets/pages/Server.ets` | `forceIdr: (): boolean => this.encoder.forceIdr()`；`cam.onJpegFrame` → `server.pushJpegFrame` 接线；`snapshot()` 增加 `jpegFrameSource` | T2 / T7 |
| 6 | `project/entry/src/main/ets/model/MjpegServer.ets` | **T3**：`countDistinctViewers(httpIps, rtspPeerIps, tunnelViewers)` 按「人」去重；`state.clients` 恢复为 socket 连接数；`/api/state` 输出 `videoClients`。<br>**T1**：`import RtspTunnel`；`private tunnel`、`lastPostBase64`、`clientToSid`；`handleClient()` 增加隧道**原始字节**分支（GET 直接接管、POST 从原始 `ArrayBuffer` 切 body）；`stop()` 调 `tunnel.shutdown()`；close 时清 `tunnelViewers`。<br>**T4**：`/api/clients/clear` 真断开观看连接；`/api/af` 接 `ctl.setFocus`；`/api/quality` 结构化 unsupported；`/api/awb`/`/api/manual`/`/api/behavior` 统一 `ok:false + reason`。<br>**T7**：新增 `pushJpegFrame(buf)`（只缓存字节，不碰统计）；`/api/state` 增 `jpegFrameSource` | T1 / T3 / T4 / T7 |
| 7 | `project/entry/src/main/ets/model/RtspServer.ets` | `RtspStats` 增 `peerIps: string[]`；`stats()` 收集每条会话 `peerIp`（供 T3 与 HTTP 观看者按 IP 归并） | T3 |
| 8 | `project/entry/src/main/ets/model/RtspTunnel.ets` | **新建**（425 行）：GET/POST 按 sid 配对、内部桥接 `127.0.0.1:8554`（4s 超时）、base64 解码、上限 16、`^[A-Za-z0-9_-]{1,64}$` 校验、90s 空闲 + 30s 巡检、每隧道独立 Promise 串行发送链、任一侧断开即整体回收；**服务端分配 32 hex sid**（`newSessionId()`） | T1 |
| 9 | `project/entry/src/main/ets/model/CameraSvc.ets` | **T7 帧源**：`createImageReceiver(JPEG, capacity 4)` + 第二路 `createPreviewOutput` 绑定其 surface；`imageArrival` → `readNextImage` → `getComponent(JPEG)` → `onJpegFrame(buf,w,h)`，**~2fps 节流**（500ms），`release()` 兜底；`isJpegSourceReady()` 供 state 输出；`stop()` 释放 receiver | T7 |
| 10 | `project/entry/src/main/ets/model/Fmp4Muxer.ets` | `LIVE_DURATION_SEC = 21600`；`mvhd`/`tkhd`/`mdhd` 的 duration 由 `0` 改为 `timescale × 21600`；注释写明 version 0 的 32 位上限（`timescale < 198842`） | T5 |
| 11 | `tools/viewer_count_check.py` | **新建**：`countDistinctViewers` 的逐行等价 Python 移植 + 7 种场景 + 4 种边界 + 旧实现漏判对照 | T3 验收 |
| 12 | `tools/tunnel_probe.py` | **新建**：本地假上游（回 `RTSP/1.0 200 OK`）+ `RtspTunnel` 同构参考实现，验证配对/裸字节/base64/断开归零/上限/sid | T1 验收 |
| 13 | `tools/state_probe.py` | **新建**：真机时拉 `/api/state` 校验 `clients`/`videoClients`/`tunnelClients` 等字段类型与语义 | T3/T6 验收 |
| 14 | `docs/HARMONY_SERVER_M2_M3_IMPLEMENTATION.md` | §7 两条「已知限制」标记为已解决；新增 §8「M4 本批交付」+ 能力表增量 | T4 文档项 |

**客户端文件 0 改动**：`Watch.ets`、`Connect.ets`、`ModeSelect.ets`、`Fmp4Player.ets`、`NativePlayer.ets`、`WebRtcPlayer.ets`、`components/*`、`common/*` 均未触碰。
> 注意：本目录**不是 git 仓库**（`git rev-parse` 报 `not a repository`），因此无法提供 `git diff --stat` 证据，只能靠上表 + 交付时人工核对。

---

## 2. 编译证据

**没有 `hvigorw assembleHap` 的成功证据**（本机无 SDK/`hvigorw`/`ohpm`）。

替代证据：**最小 ArkTS 编译检测系统**（`.compiler/`）的类型检查 —— 引擎是鸿蒙官方 `ohos-typescript` fork（4.9.5），类型声明取自 OpenHarmony `interface_sdk-js`（414 个 `.d.ts`，含 `@kit.*` 聚合入口）+ `@ohos/webrtc@1.0.2` 的真实 `.har` 声明。

```
$ cd .compiler && ./run.sh
═══ ArkTS 编译检测 ═══
引擎 ohos-typescript 4.9.5 | 真实声明 13 kits + 328 api | 文件 33
═════ 0 个错误 / 55 条诊断 / 13 个文件 ═════
（默认过滤 1 条 ArkUI struct 语义类必然误报）
（另有 2 条已知项：SDK 声明/编译器版本差异导致，非项目代码问题）
```

55 条诊断全部是 `⚠ TS28040 Function may throw exceptions`（ArkTS 的 try/catch 建议，lint 级，不是错误）。

**该系统抓到的真问题（已修）**：`model/AudioSvc.ets:90` 使用 `BusinessError` 但文件顶部没有 import —— 真机编译会报 `Cannot find name 'BusinessError'`。已补 `import { BusinessError } from '@kit.BasicServicesKit'`。

**有效性自证**：注入 5 类典型错误后检测全命中（TS2420 接口未实现 / TS2339 方法不存在 / TS2322 类型不符 / TS2304 未定义符号 / TS2554 参数个数），见 `.compiler/README.md`「自证」一节。

**能力边界**（不要高估）：`ArkUI 声明式渲染、struct 调用语义、装饰器行为、.so 原生层、$r 资源、签名与 HAP 打包` 均不在校验范围。工程内已知静态检查结果：

| 检查 | 方法 | 结果 |
|---|---|---|
| ArkTS 类型/语法（全量 33 个 .ets） | `ohos-typescript` + 真实官方声明 | **0 错误** ✓ |
| 括号配平 | 剥离注释/字符串后逐字符配平 | 7 个改动文件全 ✓ |
| 符号交叉检查 | `grep` 定义点与调用点（`RtspTunnel.*`/`forceIdr`/`pushJpegFrame`/`peerIps` 等） | 15/15 ✓ |
| 接口成员完整性 | 解析 `interface CamControl` 接口体 | 15 个方法含新增两项 ✓ |
| 禁用品 | 全仓 `grep` 新增 `@ts-ignore` / `: any` | 0 处 ✓ |

---

## 3. 验证记录

| 任务 | A 级（离线） | B 级（真机） | 证据 |
|---|---|---|---|
| **T1 隧道** | **PASS** `python3 tools/tunnel_probe.py` → **7/7**：①GET 先到，POST `OPTIONS` 到达假上游，GET 侧收到 `b'RTSP/1.0 200 OK\r'`（**首字节 `R` 非 `H`**）②POST 先到同样通 ③④base64 body（GET 先 / POST 先）行为一致 ⑤服务端 sid 生成 32 hex、5000 次无碰撞 ⑥第 17 条被拒 ⑦sid 校验。每个用例同时断言**响应头契约**：下发 `x-sessioncookie` = 服务端 sid、无 `Content-Length`、无 `Transfer-Encoding`、`Connection: close` | `NOT RUN (需要真机)`<br>`ffplay -rtsp_transport http "rtsp://<ip>:8080/live"`<br>`vlc "rtsp://<ip>:8080/live"` | `tools/tunnel_probe.py` 输出（见 §3.1） |
| **T2 forceIdr** | **PASS（静态）** 链路 4 层闭合：`requestIdr`（声明+实现）→ NAPI `ForceIdr` → `desc[]` 注册 → `NativeEncoder.forceIdr()` → `Server.ets:298 ctl.forceIdr` → `MjpegServer /api/force-idr`。`OH_MD_KEY_REQUEST_I_FRAME`/`OH_AVFormat_SetIntValue`/`OH_VideoEncoder_SetParameter`/`OH_AVFormat_Destroy` 齐全，失败路径返 false | `NOT RUN (需要真机)`<br>`curl -b ck.txt -X POST "http://<ip>:8080/api/force-idr"` → `{"ok":true}`；播放中点按应 <300ms 出关键帧 | 代码走查 + 静态符号检查 |
| **T3 计数去重** | **PASS** `python3 tools/viewer_count_check.py` → **11/11**：7 种场景 + 4 边界（隧道回环 4 条同 IP=1、`LAN` 未知 IP 各计 1）。并输出旧实现漏判对照：旧版在「MJPEG+RTSP 同机」「同 IP 两浏览器」「隧道 GET+POST」「HTTP+回环」等场景把 1 人显示成 2~4 人 | `NOT RUN (需要真机)`<br>`python3 tools/state_probe.py http://<ip>:8080 ck.txt` → 1 观看者时 `videoClients=1` 且 `clients>=1` | `tools/viewer_count_check.py` 输出（见 §3.1） |
| **T4 控制 API** | **PASS（走查）** `/api/clients/clear`：断开 `mp4Clients+mjpegClients`、清 `connMeta`、返回 `cleared:N`（轮询/控制连接不动）；`/api/af` 走 `CamControl.setFocus`，失败即 `ok:false+reason`；`/api/quality`、`/api/awb`、`/api/manual`、`/api/behavior` 均 HTTP 200 + `ok:false` + `reason`。**无「返 ok:true 但没变」的端点** | `NOT RUN (需要真机)` 逐端点 curl 对照 `/api/state` | 代码走查 |
| **T5 live duration** | **PASS** `python3 tools/mp4dump.py samples/sample-dual-track-415frag.mp4` → `ftyp×1 / moov×1 / moof×415 / mdat×415`、`tracks {1:vide,2:soun}`、`problems: []`。改动仅 5 个 duration 字段（subagent 用编译后字节对比：init 段 15 字节差异，media/audio 段逐字节相同） | `NOT RUN (需要真机)` 新抓流 + `tools/mse_probe.html`；鸿蒙端 AVPlayer 应 `dur≈21600000`、连续 60s 无 `stalled ... atEof=yes` | `tools/mp4dump.py` |
| **T6 回归** | **PARTIAL** 样本 fMP4 结构 PASS（见上）；MSE/RTSP/音频/空闲省电需真机 | `NOT RUN (需要真机)` | §4 |
| **T7 MJPEG 帧源** | **PASS（静态）** `ImageReceiver`→`PreviewOutput` 第二路、`JPEG` component、`byteBuffer.slice(0)` 独立拷贝、`release()` 全覆盖、500ms 节流、`pushJpegFrame` 不碰 `frameSeq` | `NOT RUN (需要真机)`<br>`curl -b ck.txt "http://<ip>:8080/snapshot.jpg" -o s.jpg && file s.jpg`<br>`curl -b ck.txt -I "http://<ip>:8080/video"` → `multipart/x-mixed-replace` | 代码走查 |

### 3.1 离线自检原始输出（实跑）

```
$ python3 tools/viewer_count_check.py
── TASKS.md 7 种场景（+2 补充）──
  ✓ 只看 MJPEG                    新=1 期望=1 旧=1
  ✓ MJPEG + RTSP 音频同机         新=1 期望=1 旧=2      ← 旧版多算 1 人
  ✓ MJPEG + RTSP 不同机           新=2 期望=2 旧=2
  ✓ 只看 fMP4                     新=1 期望=1 旧=1
  ✓ fMP4 + 状态轮询               新=1 期望=1 旧=1
  ✓ 两人各看 MJPEG                新=2 期望=2 旧=2
  ✓ 隧道观看 GET+POST 同 sid      新=1 期望=1 旧=0      ← 旧版漏算
  ✓ 同 IP 两浏览器                新=1 期望=1 旧=2      ← 旧版多算 1 人
── 边界场景（隧道回环/去重/IP 未知）──
  ✓ HTTP 观看 + RTSP 回环 4 条    新=1 期望=1 旧=5
  ✓ 仅隧道 4 条同 IP              新=1 期望=1 旧=0
  ✓ 取不到 IP（LAN）×2            新=2 期望=2 旧=2
结果：全部通过（11/11）

$ python3 tools/tunnel_probe.py
  ✓ GET 先到 + 裸 RTSP 请求: RTSP裸响应=True POST到达=True sid下发=True 头契约=True 断开归零=True
  ✓ POST 先到 + 裸 RTSP 请求: RTSP裸响应=True POST到达=True sid下发=True 头契约=True 断开归零=True
  ✓ base64 body（GET 先）: RTSP裸响应=True POST到达=True sid下发=True 头契约=True 断开归零=True
  ✓ base64 body（POST 先）: RTSP裸响应=True POST到达=True sid下发=True 头契约=True 断开归零=True
  ✓ 服务端 sid 生成: 32hex=True 5000 次去重=5000
  ✓ 上限 16：前 16 条接受，第 17 条拒绝
  ✓ sid 校验 [A-Za-z0-9_-]{1,64}：非法拒绝/合法接受
结果：全部通过

$ python3 tools/mp4dump.py samples/sample-dual-track-415frag.mp4
total bytes: 2364070
top boxes: {'ftyp': 1, 'moov': 1, 'moof': 415, 'mdat': 415}
tracks: {1: ('vide', [('avc1', 128)]), 2: ('soun', [('mp4a', 71)])}
moof count per track: {1: 273, 2: 142}
total samples: 415
problems: [] total 0
```

### 3.2 T1 与安卓服务端的协议对齐（本次实现的决定性依据）

`reference-android/RtspTunnel.kt` 是安卓端**已上线验证过**的隧道服务端实现，本批按它的握手逐项对齐，而不是按 TASKS 的简化描述实现。差异点如下（**这几条不靠真机能判断，靠读安卓参考代码确定**）：

| 项 | TASKS 原文/朴素实现 | 安卓服务端实际行为（本批已对齐） |
|---|---|---|
| sid 归属 | `GET /rtsp` + `x-sessioncookie` 用**客户端的**串当键 | `RtspTunnel.kt:134-146` sid 由**服务端**用 UUID 生成（32 hex）、`putIfAbsent` 保证唯一。理由：同名 sid 直接覆盖旧隧道 → 猜中 cookie 就能顶掉别人会话 |
| sid 下发 | 未提 | `:160` 在 GET 响应头下发 `x-sessioncookie: <服务端sid>`。安卓客户端 `TunnelRtspClient.kt:397-403` 就是读这个头当后续 POST 的 sid，读不到才回退自己的 cookie |
| 连接语义 | `Connection: keep-alive` | `:156-164` 显式 **`Connection: close`** + `Cache-Control: no-store` + `Pragma: no-cache`，且**无 `Content-Length`、无 chunked**（客户端读到连接关闭为止）。发 keep-alive 会让客户端永远等不到响应结束 |
| POST 找不到 sid | — | `:224-227` 直接拒绝（不建占位）；本批按 **TASKS L78「GET 先到 / POST 先到都能配对」** 保留宽松占位语义，见 §5.4 |

`live555`/VLC 的 RTSP-over-HTTP 就是「GET 响应头返回服务端 sid，客户端用它做 POST」这套流程，所以对齐安卓 == 对齐标准。


---

## 4. 回归基线确认

- [x] fMP4 结构：`ftyp×1 / moov×1 / moof×415 / mdat×415`，无 `BROKEN:` box（**离线样本**，非新抓流）
- [ ] MSE append：**未验证**（需真机 + 新抓流 + 浏览器 `tools/mse_probe.html`）
- [ ] RTSP：OPTIONS/DESCRIBE/SETUP/PLAY 全通、TCP interleaved 4s > 700 包：**未验证**（需真机）
- [ ] 音频：SDP `m=audio` + `config=1408`、moov 含 `esds/mp4a`：**未验证**（需真机）
- [ ] `/api/state`：`fps/frameSeq/resolution` 非 0：**未验证**（需真机）
- [ ] MJPEG：`/snapshot.jpg` 有效 JPEG、`/video` 为 `multipart/x-mixed-replace`：**未验证**（需真机）

---

## 5. 未完成 / 风险 / 需要用户侧配合

### 5.1 最高风险：编译未验证

没有任何一行 ArkTS/C++ 被真正的编译器检查过。可能出现的编译错误类型与自查覆盖情况：

| 风险点 | 自查做到了 | 仍可能出问题的地方 |
|---|---|---|
| `RtspTunnel.ets`（402 行新建） | subagent 做过 `tsc --strict` 桩编译 + Node mock 30 项仿真 | 桩替换了 `@ohos.net.socket`/`NetConst`，**真实类型不匹配无法发现**（如 `TCPSocketConnection.send` 的返回类型、`NetAddress` 字段名） |
| `MjpegServer.handleClient` 隧道分支 | 逐行走查；`value.message as ArrayBuffer` 与现有代码一致 | `parseRequest` 对 `/rtsp` 的 `HttpRequest` 结构假设（`req.headers['x-sessioncookie']` 取值方式）依赖现有实现 |
| `CameraSvc` 的 `image.createImageReceiver` | 8 个 API 名全 grep 到（`createImageReceiver`/`getReceivingSurfaceId`/`imageArrival`/`readNextImage`/`getComponent`/`ComponentType.JPEG`/`byteBuffer`/`release`） | `ImageFormat.JPEG` 是否等价 `image.ImageFormat.JPEG`、capacity 4 是否够、第二路 `PreviewOutput` 与 H.264 编码 surface 能否共存 |
| `RtspStats.peerIps` / `StreamStats.peerIps` | 两处接口同步加字段、`stats()` 已返回 | `RtspSession.peerIp` 字段是否真实存在（沿用现有会话结构，未新增） |
| `Fmp4Muxer` duration | subagent 用 tsc 编译后逐字节 diff | 32 位溢出边界：视频 timescale=1000 → 21600000 安全；音频按 `sampleRate×21600`（48k → 1.0368e9 < 2^32）安全 |

**建议远程 agent 第一步**：`cd project && ohpm install && hvigorw assembleHap --no-daemon`，把编译错误（若有）优先在 `RtspTunnel.ets` 与 `CameraSvc.ets` 定位——这两个是新增逻辑最多、最可能报类型的文件。

### 5.2 有意保留的占位（不欺骗控制台）

- **`/api/af` 未接真实对焦模式**：`Server.ets:233 setFocus` 仍是 `return false` 的占位，`/api/af` 因此恒返回 `ok:false + reason`。
  原因：鸿蒙 `session.setFocusMode/setFocusPoint` 的**确切签名与 `PhotoSession` 是否支持**无法在本机验证（`session` 是 `PhotoSession | VideoSession` 联合类型，ArkTS 严格模式下属性不存在会直接编译失败）。写错的风险高于收益——按 TASKS「不支持则 unsupported + reason」的允许出口处理。
  **远程 agent 有 SDK 时建议补**：`camera.VideoSession.setFocusMode(camera.FocusMode.FOCUS_MODE_CONTINUOUS_AUTO)` + `setFocusPoint({x,y})`，用 `try/catch` 包裹，成功后 `return true`。
- **`/api/quality` 恒 unsupported**：T7 的 JPEG 来自相机 `ImageReceiver`，相机侧没有 quality 参数（画质由所选 profile 决定），如实上报而非返回假成功。

### 5.3 T7 两项语义取舍（与 TASKS 原文的偏差，需知悉）

1. **`/video` 走 `pushJpegFrame` 而非 `pushFrame`**：TASKS T7 第 2 条写「`pushFrame(buf,w,h)` 被真实调用（`frameSeq` 增长）」，但同一任务第 4 条又要求「统计不互相覆盖：`fps/frameSeq/resolution` 仍以编码侧为准」。二者**互相矛盾**——若 JPEG（~2fps 或相机 30fps）也 `frameSeq++`，编码统计会被污染（同一帧被 `noteEncodedFrame` 和 `pushFrame` 双计，正是安卓侧踩过的「1 个客户端显示 2 人」同类问题）。
   本批选择**满足第 4 条**：新增 `pushJpegFrame(buf)` 只写 `latestFrame`，`frameSeq`/`fps`/`width`/`height` 全部由 H.264 编码侧 `noteEncodedFrame` 独占。`pushFrame` 保留原语义（当前无调用点）。
2. **空闲省电语义**：JPEG 帧源在 `CameraSvc.start()` 后**常开（~2fps）**，不因无人观看而停。理由：控制台首页是 `<img src="/video">`，若按观看者停开会导致首帧黑屏；2fps 的 JPEG 拷贝对编码器影响小于反复启停预览的抖动。若真机测量发现功耗/带宽偏高，建议改为「`mjpegClients.size>0` 才开第二路预览」——这需要在 `MjpegServer` 与 `CameraSvc` 之间加回调，本批未做。
   `/api/state.jpegFrameSource` 已暴露该帧源是否就绪，便于现场判断。

### 5.4 其他未做 / 需注意

- **T1 隧道鉴权已核实（原先担心的不匹配不存在）**：`GET/POST /rtsp` 走 `checkAuth`（与 `/video`、`/stream.mp4` 同一套 Cookie token）。查 `reference-android/TunnelRtspClient.kt:40-46,140-145,674-679` 确认：安卓客户端隧道**就是靠 Cookie** 而不是 RTSP Basic ——「这是网页认证用的 Cookie（形如 camstream_token=xxx）。隧道的 GET/POST 打的是 /rtsp，这个路径跟 /stream.mp4 一样在 MjpegServer 的认证范围里，靠的是 Cookie 而不是 RTSP 的 Basic 认证」。RTSP 层的 `Authorization: Basic` 是另一套，只加在**被隧道搬运的 RTSP 报文里**（客户端 `:653-657` 自动补），与 HTTP 层无关。所以本端 Cookie 鉴权与安卓客户端**天然吻合**，真机联调无需为此调整。
- **`RtspServer` 与隧道的关系**：隧道桥接的是本机 `127.0.0.1:8554`，因此 **RTSP 服务必须处于开启状态**（`/api/rtsp?on=1`）隧道才有画面。`/api/state.rtspTunnelEnabled` 现恒 `true`（表示能力可用），实际能否出流取决于 `rtspEnabled`。
- **POST 先到的宽松语义（与安卓有意不同）**：安卓 `handlePost` 找不到 sid 时**直接拒绝**（`RtspTunnel.kt:224-227`），本批按 TASKS L78「GET 先到 / POST 先到都能配对（先建占位，后到的挂上去）」实现为**建占位隧道并缓存 body（≤64 条）**，等 GET 到达后冲刷。
  代价：若某客户端不读 GET 响应头的 sid、继续用自己 GET 时的 cookie 发 POST，会在表里留下永不配对的占位隧道，占用 16 个名额之一——由 90s 空闲巡检回收。主路径（正常客户端读响应头）不受影响。
- **`/api/clients/clear` 语义**：服务端**不持久化**连接历史（`connMeta` 只存在线会话），所以「清空」= 断开所有视频观看连接 + 清元数据。若控制台的「连接历史」期望清空后仍有历史列表，需要在服务端加持久化（本批未做，安卓侧历史在前端内存）。
- **样本回归不等于新流回归**：`mp4dump` 跑的是仓库里的 `samples/sample-dual-track-415frag.mp4`，只能证明工具与预期结构；**新抓流的 `moof` 数 > 200、无 `BROKEN:` 必须真机做**。
- **`handoff` 目录非 git 仓库**：无法提供 diff 证据，交付时请以 §1 表格核对文件。

### 5.5 远程 agent 真机调试清单（按顺序）

```bash
# 0. 环境
cd project && ohpm install
hvigorw assembleHap --no-daemon > build_after.log 2>&1; tail -20 build_after.log

# 1. 装机后起服务（App 内 → 服务端模式 → 开始推流）
#    登录拿 cookie：
curl -c ck.txt "http://<ip>:8080/api/login?pwd=<6位密码>"

# 2. T3：1 个观看者时的人数
python3 tools/state_probe.py http://<ip>:8080 ck.txt     # videoClients=1, clients>=1
#   再开第二个同类客户端 → videoClients 应 +1（不是 +2）

# 3. T2：强制 IDR
curl -b ck.txt -X POST "http://<ip>:8080/api/force-idr"   # {"ok":true}
#   再停推流后调用 → {"ok":false}（不崩）

# 4. T1：隧道（只开 8080）
ffplay -rtsp_transport http "rtsp://<ip>:8080/live"
vlc "rtsp://<ip>:8080/live"
#   断开后：/api/state 的 rtspTunnelClients 应回 0

# 5. T7：MJPEG 帧源
curl -b ck.txt "http://<ip>:8080/snapshot.jpg" -o s.jpg && file s.jpg   # JPEG image data
curl -b ck.txt -I "http://<ip>:8080/video"                             # multipart/x-mixed-replace
#   浏览器开 http://<ip>:8080/ 应出画面

# 6. T5：抓 8 秒流看结构 + MSE
curl -b ck.txt --max-time 8 "http://<ip>:8080/stream.mp4" -o live.mp4
python3 tools/mp4dump.py live.mp4        # moof 应 >200，problems 为空
python3 -c "import json;print(open('live.mp4','rb').read(400)[:0] or '见 mp4dump')"
#   浏览器打开 tools/mse_probe.html 指向该地址，append 应 100% 成功

# 7. T4：控制端点逐个对照 /api/state
for p in quality af awb manual behavior; do
  curl -s -b ck.txt -X POST "http://<ip>:8080/api/$p" ; echo
done
curl -s -b ck.txt -X POST "http://<ip>:8080/api/clients/clear"; echo
```

---

## 6. 与 Android 服务端的功能对等性（本批对齐）

对照 `android-cam-stream/app/src/main/java/com/hermes/camstream/MjpegServer.kt`（237KB，全部 HTTP 路由集中此文件）逐端点比对，本批补齐了**鸿蒙侧有能力实现但此前缺失**的部分。

### 6.1 本批新增（鸿蒙可实现）

| 能力 | Android | 鸿蒙本批实现 | 说明 |
|---|---|---|---|
| **裸 H.264 流** | `/h264`、`/stream.h264` | ✓ 已实现 | 第三条观看通道。连接时先发 SPS/PPS 再发帧；新客户端跳过 P 帧等 IDR（否则解码器永远出不了画）。数据源是 `Server.onH264Frame` 里的 AnnexB 原始 NAL，与 RTSP / fMP4 共用同一帧 |
| **自适应码率** | `/api/adaptive?on=1` | ✓ 已实现 | `adaptive=true` 时按观看人数三档下调：1 人 100%、2-3 人 65%、4+ 人 45%（下限 300/200 kbps）。POST 后立即 `applyEncoderParams()` 生效，不用等下次拖滑杆 |
| **长流并发上限** | `MAX_STREAMS = 8` | ✓ 已实现 | 达上限返回 `503 {"error":"too_many_streams","limit":8}`。只拦 `/video`、`/stream.mjpeg`、`/stream.mp4`、`/fmp4`、`/stream.h264`、`/h264`，不拦 `/snapshot.jpg` 单帧 |
| **DNS rebinding 防护** | Host 头校验 | ✓ 已实现 | 只在「回环连接 + Host 不是本机」时拦 403。远端 DDNS / 端口映射 / 反代访问不拦（它们本来就要密码，rebinding 无额外收益）—— 与 Android 的收窄策略一致 |
| **`?token=` 观看链接** | 有 | ✓ 已实现 | `checkAuth` 同时接受 Cookie 和查询参数；`/?token=xxx` 校验通过后 **302 到 `/?autostart=1` 并写 Cookie**，凭据不留在地址栏/历史/Referer |
| **路径别名** | `/fmp4`、`/snapshot`、`/status`、`/api/password/reset` | ✓ 已实现 | 纯路由归一，实现复用。鸿蒙原来的 `/stream.mp4`、`/snapshot.jpg`、`/api/state`、`/api/reset` 全部保留，两边客户端都能用 |
| **三通道计数暴露** | — | ✓ 新增 | `/api/state` 增加 `mp4Clients` / `h264Clients` / `mjpegClients` / `streams` / `maxStreams`，排障时能一眼看出是人多还是链路问题 |

### 6.2 有意不实现（有依据，不是漏做）

| 能力 | 为什么不实现 |
|---|---|
| `/api/engine`（切 Camera2 / CameraX 取帧引擎） | **Android 专有概念**。鸿蒙只有一套 `@ohos.multimedia.camera`，不存在双引擎可选。保持 `ok:false + reason` 出口 |
| `/webrtc` 观看页 + `/api/webrtc/config`（TURN） | **鸿蒙无官方 WebRTC 栈**（P2 暂缓）。`/api/webrtc/enable`、`/api/webrtc/offer`、`/api/webrtc/ice` 已如实返回 `ok:false + "鸿蒙无官方 WebRTC 栈（P2 暂缓）"`；没有底层能力却给页面/TURN 配置只会让对端误判 |
| `/fonts/material_icons.ttf` | 鸿蒙的 `VIEW_HTML` / `LOGIN_HTML` **不引用该字体**（已 grep 确认：无 `@font-face`、无 `fonts/`、无 `material_icons`），图标用内联 SVG / 系统字体。多一个字体接口纯属冗余 |

### 6.3 对等性结论

Android 的 HTTP 面共 50 个路径。鸿蒙本批之后：**能对等的 42 个全部实现**，剩 8 个属「Android 专有（engine / webrtc / fonts）」，已按项目规范返回 `ok:false + unsupported + reason`，不做假成功。

---

## 7. 本批新增功能的验证方法（真机）

```bash
# 裸 H.264（第三条观看通道）
curl -b ck.txt "http://<ip>:8080/stream.h264" -o cap.h264 --max-time 5
ffprobe cap.h264            # 或 vlc cap.h264 —— 应能识别 h264 流并出画
# 期望：连上后 <1 秒内等到第一个 IDR 才开始有数据（不是立刻灌 P 帧）

# 自适应码率
curl -b ck.txt "http://<ip>:8080/api/adaptive"                 # {"ok":true,"adaptive":false,...}
curl -b ck.txt -X POST "http://<ip>:8080/api/adaptive?on=1"    # adaptive:true
# 同时开 3 个 /stream.mp4 观看者后再查 → suggestedKbps 应降到基线的 65%
curl -b ck.txt "http://<ip>:8080/api/state" | grep -o '"bitrate":[0-9]*'

# 长流上限（MAX_STREAMS=8）
for i in $(seq 1 9); do curl -s -o /dev/null -b ck.txt "http://<ip>:8080/stream.h264" & done
# 第 9 个应返回 503 too_many_streams；kill 掉全部后计数归零

# DNS rebinding 防护
curl -s -H "Host: evil.example.com" "http://127.0.0.1:8080/api/state"
# 本机回环 + 陌生 Host → 403 {"error":"forbidden host"}
curl -s "http://127.0.0.1:8080/api/state"                       # 正常 Host → 200

# 观看链接（?token=）
curl -s -i "http://<ip>:8080/?token=$(cat tk.txt)" | head -5
# 期望 302 + Set-Cookie: camtoken=... + Location: /?autostart=1

# 路径别名
curl -s -b ck.txt "http://<ip>:8080/status"      | head -c 80     # 同 /api/state
curl -s -b ck.txt "http://<ip>:8080/snapshot" -o s.jpg && file s.jpg
curl -s -b ck.txt -X POST "http://<ip>:8080/api/password/reset"  # 同 /api/reset
```

---

## 8. 本机编译与真机验证（2026-11-25，由本地 Agent 补充完成）

> 交接包代码在本机（DevEco command-line-tools，`DEVECO_SDK_HOME=D:/HarmonyOS/command-line-tools/sdk`）
> 完成了远程环境做不了的两件事：**真编译** 与 **真机验证**。

### 8.1 编译证据

```
$ ohpm install                          → install completed
$ hvigorw assembleHap --no-daemon       → BUILD SUCCESSFUL（ArkTS 0 error，仅既有 warning）
$ hvigorw assembleHap（恢复签名配置后）  → BUILD SUCCESSFUL
  产物: entry/build/default/outputs/default/entry-default-signed.hap (16.8MB)
```

- 签名：`build-profile.json5` 已恢复本机 `signingConfigs`（原件备份在 `build-profile.origin-with-signing.json5`；远程环境无证书时保持剥离状态即可，不影响编译）。
- 远程的静态检查结论得到验证：33 个 .ets 全量编译通过，无一处需要改动。
- 交接工程同时新增真机验证工具 `tools/tunnel_live_test.py`（RTSP-over-HTTP 隧道真机探针）。

### 8.2 真机验证结果（HarmonyOS 真机 192.168.43.94，WiFi hdc）

| 任务 | 结果 | 证据 |
|---|---|---|
| **T1 隧道** | **PASS** | `tools/tunnel_live_test.py`：GET /rtsp → 200 + `application/x-rtsp-tunneled` + 服务端 32hex sid；POST OPTIONS → GET 侧收到 `RTSP/1.0 200 OK Public: OPTIONS, DESCRIBE...`，往返 PASS |
| **T2 强制 IDR** | **PASS** | `POST /api/force-idr` → `{"ok":true}`（推流中） |
| **T3 观看者去重** | **PASS** | 空闲 `videoClients=0`；同机 2 条观看连接（MJPEG+H264）→ `videoClients=1`；`clients` 独立计数 |
| **T4 控制 API** | **PASS** | quality **真实生效**（70→85→999 钳到 95，详见 §8.3）；awb/manual/behavior 结构化 unsupported；`clients/clear` → `{"ok":true,"cleared":3}` |
| **T5 fMP4** | **PASS** | 6s 抓流：`ftyp×1/moov×1/moof×264`，双轨 avc1+mp4a，mfhd 序号连续，`problems: []`（唯一 BROKEN mdat 是 curl 超时截尾） |
| **T6 回归** | **PASS** | `/api/state` fps=30/frameSeq 增长/分辨率非 0；`/api/clients` 正常；裸 H264 `/stream.h264`：1.3MB、329 个 NALU、SPS 开头 |
| **T7 MJPEG 帧源** | **修复后 PASS** | 真机发现帧源给的是 **NV21 裸帧**（§8.3 修复）；修复后 snapshot 20KB 合法 JPEG，/video multipart 持续出帧 |

### 8.3 本机发现并修复的缺陷（远程静态检查无法发现）

1. **T7 JPEG 帧源输出的是 NV21 裸帧**：`createImageReceiver(JPEG)` 绑定预览输出后，`getComponent(JPEG)` 返回的是 NV21（1280×720 = 921600(Y)+460800(UV)+2048 尾对齐），浏览器完全无法显示 → `CameraSvc.encodeJpegFrame()`：NV21 → `createPixelMap(srcPixelFormat: NV21)` → `ImagePacker.packToData(JPEG)`；FFD8 头则原样透传。
2. **ImagePacker 成员复用会炸**：共享 `this.jpegPacker` 调 `packToData` 抛 napi `fail to unwrap constructor_`（真机实测）→ 改为每次调用 `createImagePacker()`。
3. **/video 无 HTTP 响应头**：dispatch 对 `/video` 直接 `return true`，循环只发 `--boundary` 裸 part → 客户端收到 HTTP/0.9 拒绝 → 补发 `multipart/x-mixed-replace` 头（走 sendBytes 链）。
4. **MJPEG 推帧与响应头抢序**：pushOneFrame 原来直发，裸 part 会抢在链上的 200 头之前 → 推帧统一并入 sendBytes 串行链。
5. **`/api/quality` 边界**：`Number('')===0` 被当有效值把质量设成 30 → 无参数/<30 视为「读请求」。

### 8.4 已知平台限制（实测记录，与安卓行为同级）

- **对端主动断开后 `close`/`error` 事件不触发**，且 `send()` 永远立刻 resolve（静默丢弃）。已加三重兜底：`congested()` 队列积压上限（32 条）、15s 卡链巡检、error 监听。残留影响：**观看者离开后 `videoClients` 可能延迟很久才回落**（仅显示层面）。内存实测 30s 零增长（hidumper），无泄漏风险。安卓参考实现用阻塞写同样依赖写失败检测（FIN 后也检测不到），行为同级。
- **JPEG 第二路预览 `start()` 抛 7400201**（Camera service fatal error）：session.start() 已把流带起，imageArrival 照常出帧，仅日志噪音，不修。
- 调试备忘：WiFi hdc 需同命令内 `tconn` 串联；Git Bash 需 `MSYS_NO_PATHCONV=1`；本机 curl 走系统代理需 `--noproxy '*'`；每次 `install -r` 后访问密码重置。

---

## 9. 设备卡片三控件修复（2026-11-26，本机真机定位并修复）

> 用户反馈「补光、镜像、分辨率切换不起作用」。三个都是**静态检查看不出来、真机一测就露馅**的问题，根因各不相同。

### 9.1 分辨率切换 —— `refreshSizes()` 覆盖用户选择

- **现象**：`POST /api/resolution?w=1920&h=1080` 返回 `ok:true`，相机实际切到 1080p（hilog：`编码 VideoOutput 1920x1080`、`NV21编码 ... 1920x1080`），但 `/api/state` 和 SDP 仍报 1280×720，播放器看到的尺寸不对。
- **根因**：`applyResolution()` → `stopStream()` → `startStream()`，而 `startStream()` 结尾调用 `refreshSizes()`，后者**无条件把 `resW/resH` 重置成默认 720p** —— 用户选的分辨率刚生效就被抹掉。于是相机/编码器是 1080p，muxer/SDP/状态按 720p 生成，SPS 尺寸也标错。
- **修复**（`Server.ets:refreshSizes()`）：仅当 `resW<=0` 或当前尺寸不在支持列表时才回落默认 720p，否则保留用户选择。
- **验证**：真机 1280×720 → 1920×1080 → 1280×720 双向切换，`/api/state.resolution` 与 frameSeq 同步更新，SDP/muxer 跟着切档。

### 9.2 补光 —— 相机运行时 `setTorchMode` 是非法操作（7400102）

- **现象**：`POST /api/torch?on=1` 恒返回 `{"ok":false}`，hilog：`手电筒设置失败: {"code":"7400102"}`。
- **根因**：鸿蒙规定相机已打开时 `cameraManager.setTorchMode()` 非法（Operation not allowed），相机与手电筒模式互斥。官方推荐用 `session.setFlashMode(FLASH_MODE_ALWAYS_OPEN)` 做常亮补光。
- **修复**（`CameraSvc.ets:setTorch()/torchSupported()`）：会话已开时走 `this.session.isFlashModeSupported()` + `setFlashMode(FLASH_MODE_ALWAYS_OPEN/CLOSE)`；仅相机未开时保留 `cameraManager.setTorchMode()` 兜底；异常日志带 JSON 错误码。
- **验证**：真机 POST on → `{"ok":true}`、state `torch=true hasTorch=true`；POST off → `false`；hilog `补光（会话闪光灯）开/关`。

### 9.3 镜像 —— 端点丢参数 + 全链路无翻转

- **现象**：`POST /api/mirror?on=1` 恒返回 `{"ok":true,"mirror":false}`，state 的 mirror 也永远是 false，画面没有任何翻转。
- **根因**：① `/api/mirror` 端点直接丢弃 `on` 参数硬编码回 false；② Server 页的镜像开关只写 @State 与偏好，没有任何地方真正翻转画面；③ 极简 VIEW_HTML 也没有应用镜像状态。
- **修复**（对齐 Android 协议「服务端存状态位、观看端本地翻转」）：
  - `CamControl` 增 `setMirror` 回调；`/api/mirror` POST 解析 `on` 并更新持久化状态、GET 返回当前值。
  - `Server.ets`：接线 `setMirror`（写 mirrorOn + pref）；预览 XComponent 加 `.scale({x: mirrorOn ? -1 : 1})`。
  - `MjpegServer.ets:VIEW_HTML`：`img.style.transform = s.mirror ? 'scaleX(-1)' : 'none'`（读 /api/state 的 mirror 字段）。
- **验证**：真机 POST on → `{"ok":true,"mirror":true}`、state.mirror=true、GET→true；POST off→false。`H.264 流本身不翻转`（与 Android 参考一致，实时翻转代价过高；状态广播给各观看端本地处理）。

### 9.4 回归结果（修复后全量）

```
snapshot 18413B 合法 JPEG | /video 813KB / 44 个 JPEG part
fMP4: ftyp×1 moov×1 moof×360 mdat×359, 双轨 avc1+mp4a, mfhd seq 1735..2094, problems: []
quality: 85→85, 999→95（钳位正常） | force-idr: ok
```

源码改动均在交接包 `project/entry/src/main/ets/` 内；本地原工程 `harmony-cam-viewer` 仍未改动。

---

## 10. 播放页横屏菜单交互优化（2026-11-26）

> 用户反馈：横屏时弹出菜单操作区域过小，每次只能看到一项参数调整。

### 10.1 根因（几何计算）

原 `Watch.ets:landscapePanelH()` 写死 `min(200, max(160, avail-96))`，横屏面板高度上限 200vp。
扣掉 DragHandle(~20) + Tab 栏(52) + 状态行(~20) + 内边距(SP.L×2) + 间距后，
`Scroll` 可视区只剩几十 vp，而一个 `SliderRow` 约 80vp —— 一屏只看得到一项。

### 10.2 修复（3 处文件）

1. **`Watch.ets`** — 面板几何放大：
   - 高度：`max(260, min(avail-12, pageH×0.74))`，横屏典型 200→**311vp**（+55%），上方仍留一条可点按收起的画面区。
   - 宽度：`min(600, pageW×0.66)`，480→**600vp**（+25%），给双列足够横向空间。
   - 向 `ControlPanel` 传 `compact: this.fullscreen`。
2. **`ControlPanel.ets`** — 紧凑化 + 双列：
   - 横屏隐藏 DragHandle 和重复的状态行、Tab 栏 52→38vp、图标缩小、内边距 SP.L→SP.M，省出约 60vp。
   - `tabAdjust`（8 个滑块）与 `tabDevice`（开关）容器由 `Column` 改为 `Flex(wrap: Wrap, justify: SpaceBetween)`；
     横屏每项宽 48%（`gw()`），竖屏仍 100% 单列，**竖屏行为零变化**。
   - `SliderRow`/`ToggleRow` 新增 `@Prop itemWidth`，双列时行内边距 10→8vp。
3. **`Ui.ets`** — `SliderRow` / `ToggleRow` 支持 `itemWidth` 属性，默认值 100% 保持其他调用方不变。

### 10.3 效果（静态验算，典型横屏 948×420vp）

```
面板高 200→311vp，宽 480→600vp
可视参数区 ≈233vp，双列一屏可见 ≈6 项（原单列 1 项）
```

### 10.4 验证状态（2026-11-26 真机已补做，通过）

- `hvigorw assembleHap` → **BUILD SUCCESSFUL**（21s，0 error），已装机。
- 真机横屏验证：设备解锁后经 WiFi hdc 串联操作
  （`aa start com.wyf.camviewer` → 点「看别的设备」自动重连上次服务端 → 点画面唤出控制栏 →
  点右上角全屏进横屏 2844×1260 → 点底部「菜单」）→ 面板成功弹出。
- **`uitest dumpLayout` 布局实测**（横屏 2844×1260 px，≈948×420vp，比例 3x）：
  - 面板 Tab 行 x1159..2572；参数区左列 x968..1830、右列 x1901..2763（两列并排确认）。
  - 第一屏 4 项双列：`变焦 1.0x | 码率 300kbps`（y439..664）、`画质 95% | 曝光 0`（y754..907）。
  - 上滑后继续双列：`画质/曝光`、`帧率上限 不限 | 固定帧率 不限`、`关键帧GOP 10s | ISO 自动`。
  - 面板底部控制条 y1032..1163，面板主体未越界、未遮挡视频主体。
  - **结论：横屏一屏由原单列 1 项 → 双列 4 项，操作热区与可视面积显著提升，优化生效。**
- 证据截图：`samples/landscape_menu_top.jpeg`（首屏双列）、`samples/landscape_menu_scrolled.jpeg`（滚动后双列）。
- 竖屏回归：`gw()` 竖屏返回 100%，行为零变化（代码静态确认，未改竖屏分支）。

---

## 11. 全量真机验收 + 裸 H.264 两处真机缺陷修复（2026-11-26）

> 交接包 TASKS.md 的所有代码改动此前已完成，但验收勾选未同步。本节由本地 Agent 在真机
> （192.168.43.94:8080，密码经 `/api/password?pwd=123456` 固定为 123456）逐项实跑验收，
> 并在验收中发现并修复了裸 H.264 通道两处**静态检查无法发现**的真实缺陷。

### 11.1 发现的缺陷：`/stream.h264` 被 MJPEG 污染 + SPS/PPS 缺起始码

**缺陷 A：MJPEG boundary 污染 H.264 流**（静态看不出来的运行期 bug）
- 现象：抓 `/stream.h264` 前 40 字节是 `67 64 00 32 ... --camstreamframe`，H.264 流里混进了
  MJPEG 的 `--camstreamframe\r\n` multipart 边界和 JPEG 字节，ffplay/VLC 无法解析。
- 根因：`MjpegServer.handleClient()` 在 `dispatch()` 返回 `isStream=true` 后，**无条件**
  执行 `pushOneFrame(client)` + 66ms timer。而 `/h264`、`/stream.mp4` 同样是长连接
  （`isStream=true`），各有独立推帧路径（`pushH264AnnexB` / `pushMp4Segment`）。
  于是 H.264 客户端一接入就被塞了一帧 MJPEG，并被 timer 持续灌 JPEG。
- 修复：`handleClient()` 的 isStream 分支只对 `req.path` 为 `/video` / `/stream.mjpeg` 才注册
  `mjpegClients` + 推帧 timer；其余长连接路径不动。
- 附带收益：`/stream.mp4` 同源消除了潜在 JPEG 污染隐患。

**缺陷 B：SPS/PPS 缺 AnnexB 起始码**
- 现象：修复 A 后 H.264 流开头是裸 `67 64 00 1f ...`（无 `00 00 00 01`），后续帧却有起始码。
  ffplay/VLC 按 AnnexB 解封装时首帧 `0x67` 会被判为非法 NAL 丢弃。
- 根因：`Server.onH264Frame()` 用 `Fmp4Muxer.splitAnnexB()` 提取 SPS/PPS，存的是**剥掉起始码的裸 NAL**
  （这对 avcC 封装是正确的），但裸 H.264 通道直接 `sendBytes(h264Sps)` 发出，没有恢复起始码。
- 修复：新增 `MjpegServer.annexBFromNal(nal)`（前置 4 字节 `00 00 00 01`），
  `/h264` 路由发 SPS/PPS 时调用它；avcC 路径不受影响。

**编译与验证**：`build_h264fix.log` / `build_h264fix2.log` → 两次均 **BUILD SUCCESSFUL**
（19.8s / 25.2s，0 error），已装机。修复后抓流首 32 字节：
```
00 00 00 01 67 64 00 1f ...  00 00 00 01 68 ee 33 c8 f0 ...
```
SPS/PPS 带起始码 ✓、无 camstreamframe 污染 ✓、后续 IDR `00 00 00 01 65` 正常 ✓。

### 11.2 真机验收结果（逐项对照 TASKS.md）

| 任务 | 结果 | 证据（真机实测） |
|---|---|---|
| **T2 强制 IDR** | PASS | 推流中 `POST /api/force-idr` → `{"ok":true}` |
| **T3 观看者去重** | PASS | `clients=3 videoClients=1 mjpegClients=1 mp4Clients=2 streams=3`（2 条 mp4 + 1 MJPEG 去重为 1 人） |
| **T4 控制 API** | PASS | `quality?v=85`→85、`v=999`→钳位95、`v=1`→读回（边界正确）；`af/awb/manual/behavior` 均 `ok:false + reason` 结构化；`clients/clear`→`{"ok":true,"cleared":4}` |
| **T5 fMP4 duration** | PASS | 新抓 6s 流 `ftyp1/moov1/moof353/mdat353`，双轨 avc1+mp4a，`problems: []`，mdat 字节=sum(sample_size) |
| **T6 回归** | PASS | `/api/state` fps=30/frameSeq 增长/分辨率 2688×1512 非0；snapshot 合法 JPEG；`/video` 为 `multipart/x-mixed-replace`；裸 H264 754KB AnnexB 结构完整 |
| **T7 MJPEG 帧源** | PASS | snapshot 423KB `ffd8ffe0...ffd9` 合法 JPEG；`/video` 头正确 |
| **T8.1 裸 H.264** | **修复后 PASS** | 见 §11.1：污染清除 + SPS/PPS 起始码补齐 |
| **T8.2 自适应码率** | PASS | GET `adaptive:false suggestedKbps:2000`；POST on=1 → `adaptive:true suggestedKbps:1300`（streams=3 时 65%）；on=0 恢复 2000 |
| **T8.3 并发上限** | PASS | 10 条并发 → 8×200 + 2×503（`too_many_streams`），断开后 streams 归零 |
| **T8.4 DNS rebinding** | 部分 | 远端 LAN 访问不拦（符合 §6.1 设计）；回环拦截逻辑静态确认（`hostRejected` 仅对 `ip==127.0.0.1/::1` 生效，与 Android L480 一致）。真机 fport 转发后设备看到来源 IP 是 PC 的 WiFi 地址（192.168.43.202）而非回环，**无法模拟回环场景** |
| **T8.5 token 链接** | PASS | 正确 token → `302` + `Set-Cookie: camtoken=...` + `Location: /?autostart=1`；错误 token → 200 登录页 |
| **T8.6 路径别名** | PASS | `/status`≡`/api/state`、`/snapshot`≡JPEG、`/fmp4`≡`video/mp4`、`/api/password/reset` 已归一 |

### 11.3 已知限制 / 未完全验证项

- **T1 B 级 ffplay/VLC 隧道出画**：本机无 ffprobe/ffplay/vlc，未做播放器出画验证。
  A 级隧道往返（`tools/tunnel_live_test.py`：GET/POST 配对 + `RTSP/1.0 200 OK`）已在 §8.2 PASS。
  安卓客户端隧道模式出画需用户侧执行。
- **T2 反转检查**：未停推流实测（停流后需重启且密码重置，破坏验证环境）；代码分支明确
  （编码器未启动 → `enc.forceIdr()` 返回 false → `ok:false`），静态确认。
- **T6 空闲省电**：真机 10s 后 `idlePaused` 仍为 false——因 `clientCount()` 统计所有 HTTP socket，
  测试用的 `/api/state` 轮询本身持续占用连接，永不进入空闲（`refreshIdlePower()` 逻辑正确）。
  **语义注意**：安卓控制台的定期状态轮询同样会阻止相机休眠，这是当前实现的既定取舍。
- **JPEG quality 参数名是 `v`**（`?v=85`），非 `w`；`v<30` 视为读请求（防 `Number('')===0` 误设 30）。

### 11.4 本机环境备忘

- 编译：`DEVECO_SDK_HOME=D:/HarmonyOS/command-line-tools/sdk`，
  `cmd.exe //c hvigorw.bat assembleHap --no-daemon`（bash 内调 .bat）。
- 装机：`hdc install -r` 在 hap 目录下用相对路径 `./entry-default-signed.hap`（绝对路径拼接失败）。
- 每次 `install -r` 后密码重置；用 `/api/password?pwd=123456` 固定密码后稳定验收。
- 直连 `192.168.43.94:8080` 可达（无需 fport）；curl 需 `--noproxy '*'`。

---

## 12. 啸叫修复：采集端启用 AEC 回声消除（2026-11-26）

> 用户反馈：观看端外放时声音有啸叫，且**随时间累计越来越响**。

### 12.1 根因判断

- 排除软件增益累积：逐行核对 `audio_player.cpp:onWriteData`（欠载补**静音**+3ms 淡出，不循环波形）、
  `audio_encoder.cpp:writePcm`（PCM 原样编码，无 gain）、`AudioPlayer.start()`（前置 `stop()`，无多实例叠加）。
  **代码里没有任何会累加的音量/增益。**
- 结论：**声学正反馈**。观看端扬声器播放的声音被推流端手机麦克风重新采集 → 编码推流 →
  观看端再次放大播放，形成环路；环路增益 >1 时指数增长，即「越来越响」。
  「极简网页 `/`」本身只有 `<img src="/video">` 无音频，实际发声的是 **native 播放器**
  （`native_player.cpp` → `AudioPlayer.start()`，播放 fMP4 的 mp4a 音轨）。
- 官方依据：鸿蒙 AudioCapturer 指定 `SOURCE_TYPE_VOICE_COMMUNICATION`（或 LIVE）会由系统**自动开启回声消除**；
  MIC 源默认是普通采集，无 AEC/AGC 抑制。SDK 中 `SOURCE_TYPE_VOICE_COMMUNICATION=7` 从 API 12 起可用；
  `isAcousticEchoCancelerSupported` 从 API 20 才有，本项目 API 12 无法先探测，直接改源 + 失败回退。

### 12.2 改动（`ets/model/AudioSvc.ets`，仅 1 个文件）

- 新增 `sourceType` 字段，默认 `SOURCE_TYPE_VOICE_COMMUNICATION`，`isEchoCancelled()` 供观测。
- `start()` 用该源创建 AudioCapturer；若创建失败（设备不支持/权限策略）**自动回退** `SOURCE_TYPE_MIC`
  并记录 warn 日志，音频链路不中断。
- 启动日志标注实际源：`AudioCapturer 已启动 16k/mono, 源=VOICE_COMMUNICATION(AEC)`。

### 12.3 验证

- `build_aec.log` 首次编译报 `10605087 arkts-limited-throw`（catch 的 `aecErr` 非 Error 字面量），
  改为 `throw new Error(JSON.stringify(aecErr))` 后 `build_aec2.log` → **BUILD SUCCESSFUL**（26.6s），已装机。
- 真机日志确认：`AudioCapturer 已启动 16k/mono, 源=VOICE_COMMUNICATION(AEC)`（**未触发回退**）。
- 音频链路无回归：`/api/state` `audioRunning=true audioEnabled=true audioSampleRate=16000`；
  抓 3s fMP4 → `tracks {1:vide/avc1, 2:soun/mp4a}`、`moof(track2)=28`、`problems: []`。

### 12.4 局限与应对（重要，需用户实测确认）

- **AEC 的参考信号是「推流端手机本机」的播放流**。本场景是「**电脑/另一设备**扬声器 ↔ 手机麦克风」的
  跨设备反馈，手机本机并不播放，因此 AEC 缺少参考，主要靠 VOICE_COMMUNICATION 源附带的
  AGC 抑制 / 噪声抑制减轻「越来越响」，**未必能完全消除啸叫**。
- 立竿见影的应对手段（按推荐顺序）：
  1. **观看端戴耳机**（断开声学环路，最有效）；
  2. 推流端关麦克风：App 服务端页「麦克风」开关，或 `POST /api/audio?on=0`；
  3. 降低观看端音量、拉开两台设备距离；
  4. 若始终无改善，可考虑后续加原生 AEC 库（以本机播放流为参考做跨设备抵消，成本高）。
- **待用户确认**：本次修改是否消除了啸叫。若仍啸叫，请说明观看端具体形态（哪台设备/浏览器/App）
  与是否戴耳机，以便决定是否继续做播放端静音控制或原生 AEC。

---

## 13. API26 液态玻璃 UI 改造（2026-11-26）

### 13.1 目标与边界

- 目标：在已完成 API12→26 升级的基础上，按 HarmonyOS 7「沉浸光感 / 系统材质」规范做液态玻璃化，
  提升通透层次与美感；**不改变任何业务逻辑、接口与控制行为**。
- 兼容边界：`compatibleSdkVersion` 仍为 `5.0.0(12)`，API26 能力必须双层守卫，API12 设备走原来的
  半透明填充 + 模糊降级方案，不允许直接调用不存在的方法/枚举。

### 13.2 材质体系落地

- 应用级开关：`entry/src/main/module.json5` 增加
  `metadata: [{ "name": "ohos.arkui.UIMaterial.state", "value": "enable" }]`。
  已解包 HAP 的 `module.json` 确认该元数据进入产物。它让 Toggle / Slider / Select / 菜单 / Toast
  等系统控件在 API26 上默认接入系统材质。
- 新增 `ets/common/Glass.ets`：
  - `GlassLevel` 五档厚度（0=ULTRA_THIN … 4=ULTRA_THICK）；
  - `immersiveSupported()`：`sdkApiVersion >= 26` + `uiMaterial.isImmersiveMaterialSupported()`；
  - `systemMaterial(level)`：按档位创建并缓存 `ImmersiveMaterial`，`materialColor` 透明、
    `applyShadow=false`（阴影交给组件自身）；
  - `ToggleGlassModifier` / `SliderGlassModifier`：把 `systemMaterial` 收进 `AttributeModifier` 的
    `if (sdkApiVersion >= 26) { if (apiAvailable('26.0.0')) { ... } }` 双层守卫。
    **关键**：属性类新 API 不能挂在组件链上，否则 API12 设备构建组件时就会因方法不存在崩溃；
    `apiAvailable` 自身也是 API26，必须被外层 `sdkApiVersion` 包住；枚举值只在守卫内访问。
- `ets/common/Theme.ets` 新增 token：`glassFill` / `glassFillStrong`（薄厚两档半透明填充）、
  `rimLight`（上沿镜面高光）、`glowBrand` / `glowCool`（页面环境光）、`glassShadow`（柔和投影）。
  深浅两套分别调过透明度，正文文字对比度不变；播放页 `ON_IMAGE.chipBg` 从 55% → 48%，描边 12% → 18%。

### 13.3 组件与页面改造

- `components/Ui.ets`：`SurfaceCard` 改为「半透明填充 + 薄模糊 + 0.5vp 顶边高光 + 柔和投影」的玻璃卡；
  `Pill`、`IconButton(glass/soft)`、`InfoBanner`、图标底板统一半透明与细描边；
  `ToggleRow` / `SliderRow` 通过 `TOGGLE_GLASS` / `SLIDER_GLASS`  modifier 接入 API26 系统材质。
- `components/ControlPanel.ets`：播放页浮层填充改为 `glassFillStrong`，Tab 底槽与选中片做成玻璃分段控件，
  分辨率半模态用 REGULAR 模糊 + 高光描边，根容器加 0.5vp 顶边高光；不改任何命令与轮询逻辑。
- `pages/ModeSelect.ets`：启动页身份卡 / 页脚按钮 / 弹层玻璃化，背景叠两团大半径静态柔光
  （避免早期小光斑的方形接缝），品牌图标加高光描边，记住选择开关接入系统材质。
- `pages/Server.ets`：头部卡从**不透明渐变**改为薄玻璃 + 环境光透色；输入、按钮、三个半模态改玻璃；
  页面底层加静态柔光。
- `pages/Connect.ets`：地址卡等沿用 `SurfaceCard` 玻璃卡，底部固定操作条改厚玻璃 + 高光顶边，
  记住地址开关接入系统材质；页面底层加静态柔光。

### 13.4 验证与遗留

- 编译：`build_glass_guard.log` → **BUILD SUCCESSFUL**（21.8s）。
  告警 **126 → 107**：新增 19 条 API26 兼容告警全部消除（枚举 15 条 + `systemMaterial` 4 条）；
  剩余 107 条是改造前就有的「Function may throw」/设备能力提示，非本次引入。
- 产物校验：HAP 内 `module.json` 含 `ohos.arkui.UIMaterial.state = enable`。
- **真机视觉验证未完成**：本次执行时 `192.168.43.94` 不可达（PC 在 192.168.43.202，
  ping 返回 Destination host unreachable），COM3~COM6 也无在线设备；未装机截图。
  待设备重新上线后需验证：启动页 / 推流端 / 连接页玻璃层次、深浅色切换、
  播放页横竖屏浮层与 Toggle/Slider 按压形变，并抓 hilog 确认无 `Material inactive: out of scope`。
- WebRTC 与所有流/控制端点未改动。

---

## 14. UI 第二轮精修：现代玻璃感（2026-11-26）

> 触发：用户反馈「UI 不够美观、现代」。本轮只改视觉，**不改任何业务逻辑、接口与数据结构**；
> `compatibleSdkVersion` 仍为 5.0.0(12)，新增写法均为全版本可用 API。

### 14.1 设计改动

- **配色与底色**（`common/Theme.ets`）：浅/深两套背景渐变拉开明度差（浅色顶 `#DCE9FF` → 底 `#FAFBFF`，
  深色顶 `#111C33` → 中 `#04060C`）；玻璃填充、环境光、描边高光与阴影整体加强，给材质留出可折射的底色。
- **环境光**：三个主页面（ModeSelect / Server / Connect）把圆形光斑改为**整屏对角线渐变**，
  消除了真机上很明显的「硬圆弧光斑」，同时统一三页视觉语言。
- **共享组件**（`components/Ui.ets`）：
  - `SectionLabel` 增加品牌色细竖条锚点，标题升到 Bold；
  - `SurfaceCard` 圆角 16→20、阴影 18→24；
  - `PrimaryButton` 改为品牌渐变胶囊（危险态保留淡底 + 语义描边）；
  - `ToggleRow` 开启时图标砖与图标同步转品牌色；`SliderRow` 轨道 4→6vp、数值加胶囊底；
  - `ChoiceRow` 选中行整行淡底着色，不再只靠一个小圆点区分。
- **启动页**（`pages/ModeSelect.ets`）：新增 `LOCAL CAMERA · 局域网` 眉标、88vp 渐变品牌徽标、
  64vp 品牌渐变短线；身份卡加 3vp 语义色竖条、图标砖 56→60vp、标签按 tone 着色；按压回弹 0.985→0.98。
- **推流页**（`pages/Server.ets`）：头部卡改为「渐变品牌徽标 + 20fp 标题 + LIVE 徽章 + 状态副标」；
  预览区加渐变罩与 20vp 圆角/细描边/阴影；「停止推流」改为描边幽灵按钮（不再是一整块粉底）；
  Tab 选中态改为玻璃底 + 品牌色文字 + 18×3 指示条。
- **连接页**（`pages/Connect.ets`）：接入统一渐变底；沿用共享组件的新选中态与渐变 CTA。

### 14.2 验证

- 编译：`build_ui_refresh.log` / `build_ui_refresh2.log` / `build_ui_refresh3.log` 均
  **BUILD SUCCESSFUL**（Studio 26 工具链，20~22s，0 error）；告警 107 条与改造前持平，
  无新增 `supported since SDK version 26` 兼容告警、无 napi 校验告警。
- 真机（API 26 / 192.168.43.94）装机并逐页截图，深/浅两套主题均通过：
  - 启动页浅色 `samples/ui4_light.jpeg`、深色 `samples/ui4b.jpeg`；
  - 推流页浅色 `samples/ui4_server.jpeg`；连接页 `samples/ui4_connect.jpeg`。
- 功能回归（改样式后）：`/api/login` → `{"ok":true}`；`/api/state` → `running=true`、
  `frameSeq=305`、`resolution=1280x720`、`audioRunning=true`；`/snapshot.jpg` → 24468B 合法 JPEG；
  `POST /api/force-idr` → `{"ok":true}`。均正常，UI 改动未碰业务链路。

### 14.3 边界与遗留

- 播放页（`Watch.ets`）与控制面板（`ControlPanel.ets`）本轮未改，沿用上一轮液态玻璃方案。
- 暂无阻塞遗留；若后续仍觉得某页不够精致，可继续针对播放页浮层做同类精修。

---

## 15. 真机反馈缺陷修复（2026-11-26 下午）

真机（API 26 / 192.168.43.94）验收 UI 第二轮时收到两个缺陷反馈，均已修复并复验。

### 15.1 首页「记住我的选择」卡上有一条横线

- **现象**：首页身份卡是手写的（无描边高光），而「记住我的选择」用的是共享 `SurfaceCard`，
  后者在卡片顶部叠了一条 0.5vp 渐变「玻璃高光」`Row`，真机上渲染成一条明显横线，两张卡视觉不一致。
- **修复**（`components/Ui.ets` → `SurfaceCard`）：移除顶部高光 `Row`，`Stack` 改回单层 `Column`，
  玻璃厚度改由 0.5vp 描边 + 柔和投影表达。所有复用 `SurfaceCard` 的卡片（首页/连接页/推流页）一致受益。
- **验证**：`samples/fix_mode.jpeg`，横线消失，三张卡视觉统一。

### 15.2 播放页横屏时视频偶尔缩成中间小窗

- **现象**：进入播放页横屏时，视频画面有时只占屏幕中间约 1/4（约 625×350），四周大片黑边；
  竖屏正常，横竖屏切换后偶发。
- **定位过程**：加临时 hilog 打点（`syncSurface page/stage/ar/box/surface`）抓真机数据发现：
  横屏时 XComponent **组件**尺寸正常（约 2234×1260px），但 **surface 缓冲**被钉死在 `1280×720`
  （视频流原始分辨率）。旧 `syncSurfaceSize()` 里
  `k = min(1, dispW/videoW, dispH/videoH)` 在低分辨率流下把 surface 缩到视频分辨率——
  竖屏显示区恰好≈1280×720 所以看不出来，一转横屏显示区变成约 2230×1257，
  surface 跟不上就只占组件中间一小块。此外 `stageW/stageH` 有两个写入源
  （`windowRect` 与布局 `onAreaChange`），旋转时会互相错位一个周期。
- **修复**（`pages/Watch.ets`）：
  1. `syncSurfaceSize()`：**surface 缓冲始终按当前显示区物理尺寸**（`viewBox()` × 密度 × 1.2 余量）
     设置，不再用 `videoW/videoH` 缩小；视频分辨率只用于定宽高比，帧→缓冲缩放交给解码器/GPU。
  2. 根 `Stack` 的 `onAreaChange`：尺寸变化时若 surface 已就绪即调用 `syncSurfaceSize()`，
     保证旋转后 surface 立即重设（原先只在方向翻转的窗口回调里同步，存在时序空档）。
  3. `viewBox()`：尺寸来源由易错位的 `stageW/stageH` 改为根布局 `pageW/pageH`（`stage` 作兜底）。
- **验证**：
  - 编译 `build_fix3.log` **BUILD SUCCESSFUL**（Studio 26 工具链，0 error）。
  - 真机横屏 `samples/fw4.jpeg`、`samples/land3.jpeg`：视频铺满横屏可用区，仅左右正常 letterbox 黑边；
    竖屏 `samples/portrait2.jpeg`：铺满宽度、16:9 居中。横→竖→横来回切换均稳定。
  - 临时诊断日志已在最终代码移除。

### 15.3 本轮改动文件

- `components/Ui.ets`（SurfaceCard 去高光线）
- `pages/Watch.ets`（surface 尺寸修复 + 旋转重同步 + viewBox 尺寸源）
- 文档 `DELIVERY.md` §15；业务逻辑与所有 API 端点未改动。

## 16. 品牌命名：镜流

用户从 6 个两字中文名候选中选定 **镜流**（镜＝镜头，流＝串流），只改用户可见的品牌文案，不改任何协议标识。

- **改动范围**
  - 资源：`AppScope/resources/base/element/string.json`（`app_name=镜流`、`app_desc=镜流 · 局域网手机摄像头推流与观看`）；`entry` 的 `base` / `zh_CN` / `en_US` 三份 `string.json`（`module_desc`、`EntryAbility_label`，英文为 `Jingliu`）。
  - ArkTS：`pages/ModeSelect.ets` 品牌大标题、版权行、开源声明；`pages/Server.ets` 顶部品牌；`model/MjpegServer.ets` 内嵌登录页 / 观看页 HTML 标题；`model/GallerySaver.ets` 相册文件名前缀。
  - 包元数据：根目录与 `entry` 的 `oh-package.json5` description。
  - 文档标题：`API26_UPGRADE_ASSESSMENT.md`、`docs/PROJECT-README-原始工程说明.md`。
- **刻意保留 CamStream（保证互通与设置不丢）**：bundleName `com.wyf.camviewer`、全部 `camstream*` 偏好键、mDNS `_camstream._tcp` 及 serviceName、`camstream://` URL scheme、Cookie `camstream_token`、multipart boundary `camstreamframe`、`libcamstream_*.so` NAPI 模块名、RTSP realm/Server/SDP 会话名、日志 tag、技术注释与 `reference-android/` 原始资料。
- **验证**：`build_rename.log` **BUILD SUCCESSFUL**（0 error）；真机 `samples/brand_mode.jpeg` 首页大标题「镜流」、版权行「镜流 v1.0」，`samples/brand_server.jpeg` 推流页顶部「镜流」；`bm dump` 确认 label 指向新资源值。

## 17. 文案去掉「局域网」限定

用户指出：若设备拿到的是公网 IP，应用同样可以远程连接，因此用户可见文案不应把网络限定为局域网。

- **替换口径**：局域网 → 远程 / 网络 / 手机摄像头；不新增功能，只改文案。
- **改动位置**
  - `AppScope/.../string.json`：`app_desc` → 「镜流 · 手机摄像头远程推流与观看」。
  - `entry` 三份 `string.json`：`module_desc`、`EntryAbility_desc`、联网/相机权限理由（中英文）改为远程/网络表述。
  - `pages/ModeSelect.ets`：眉标 `LOCAL CAMERA · 局域网` → `IP CAMERA · 远程`，副标 →「远程手机摄像头」，版权行 →「镜流 v1.0 · 仅供个人使用」。
  - `pages/Server.ets`：停止推流副标 →「前台推流 · IP 摄像头」；无地址空状态 →「未连接到网络 / 连接网络后这里会显示可访问地址」；「未检测到局域网地址」→「未检测到网络地址」。
  - `model/CamApi.ets`：网络错误提示 →「（确认地址正确且网络可达）」。
  - `model/MjpegServer.ets`：内嵌登录页副标 →「熄屏持续推流 · 手机摄像头」。
  - `docs/PROJECT-README-原始工程说明.md`：开头描述 →「远程手机摄像头」。
- **保留**：代码注释中「用户用局域网 IP 打开控制台」等事实描述，以及 §14/§16 记录当时状态的历史文字，均非用户可见文案。
- **验证**：`build_no_lan.log` **BUILD SUCCESSFUL**（0 error）；真机 `samples/nolan_mode.jpeg` 首页眉标「IP CAMERA · 远程」、副标「远程手机摄像头」、版权「仅供个人使用」，`samples/nolan_server.jpeg` 推流页正常，均无「局域网」字样。

## 18. 修复录像时长恒为 6 小时

- **现象**：无论录 5 秒还是 20 秒，存入相册后播放器一律显示约 6 小时（21600 秒）。
- **根因**：直播流 `/stream.mp4` 的 fMP4 头部 `mvhd`/`tkhd`/`mdhd` duration 被固定写成 6 小时——这是为了让鸿蒙 AVPlayer 接受「duration=0 的永不结束直播流」（见 `Fmp4Muxer` 顶部注释）。实时播放无碍，但录像把流原样落盘后，播放器读文件头就得到 6 小时，与实际录制长度无关。
- **修复**（新增 `model/Mp4DurationPatcher.ets`，改 `model/Recorder.ets`）：
  1. `Recorder` 在首块数据到达时记 `startedAtMs`，`stop()` 中先 `flushPending()` 再 `closeFile()`，按
     `round((now - startedAtMs)/1000)` 得到真实秒数，调用 `patchRecordedDuration(cachePath, sec)` 后再存入相册。
  2. `patchRecordedDuration()` 打开已写完的缓存文件，扫描前 256KB 内的 `mvhd`/`tkhd`/`mdhd` box，
     按各自 timescale 把 u32 duration 就地覆盖为 `timescale × 真实秒数`（超过 u32 上限则 clamp）；
     box size 不变，`moof`/`mdat` 一字节不动，不影响已录内容可播性。写后读回文件头核对实际 duration。
  3. 该修补只作用于落盘录像文件，**不改直播流头部**，避免破坏 AVPlayer 对直播的兼容 workaround。
- **验证**：`build_recfix3.log` **BUILD SUCCESSFUL**（0 error）；真机录制 20+ 秒后存入相册，
  时长显示与真实录制一致，写后读回日志确认 5 个 duration 字段已改写且读回值吻合；`samples/r_start.jpeg`、`samples/rec_done.jpeg` 为过程截图。
- **本轮改动文件**：`model/Recorder.ets`（时长记录 + stop 修补）、`model/Mp4DurationPatcher.ets`（新增）、文档 `DELIVERY.md` §18。API 端点与协议标识未改动。

## 19. 修复 AGC 测试审核提示「profile 内不存在 acl 声明」

- **现象**：Release `.app` 上传 AGC 测试审核被拦截，提示 Profile 内不存在 ACL 声明。
- **根因**：`module.json5` 仍声明 `ohos.permission.WRITE_IMAGEVIDEO`。该权限是 system_basic 级**受限开放权限（ACL）**，必须在 AGC 申请审批并写入签名 Profile 后才能使用；否则发布审核拦截。
- **为何不申请 ACL**：该权限官方仅允许「克隆/备份/同步用户公共目录图片视频」场景，本应用只是把录像存进相册，场景不符，申请会被驳回。且 `GallerySaver.ets` 主路径早已改用 `showAssetsCreationDialog`（API 12 起，系统确认框授权，**无需任何权限**），该权限纯属遗留声明；`createAsset` 兜底在无 ACL 时必然失败，是死路径。
- **修复**：`module.json5` 删除该权限声明；三份 `string.json` 删除 `perm_write_image_reason`；`GallerySaver.ets` 删除 createAsset 兜底并更新说明，确认框失败时明确提示「系统保存接口不可用」。
- **验证**：`build_assembleApp_release_noload.log` **BUILD SUCCESSFUL**；解包 HAP 的 `module.json`，权限只剩五个普通权限 `INTERNET`、`GET_NETWORK_INFO`、`GET_WIFI_INFO`、`CAMERA`、`MICROPHONE`，`WRITE_IMAGEVIDEO` 已不存在。新包 `build/outputs/default/project-default-signed.app`（6.8 MB）。
- **后续（重要修正）**：本节初版判断为「彻底删除 WRITE_IMAGEVIDEO 即可」，真机 AGC 上传验证后**证明此路不通**，见 §20。

## 20. ACL 报错最终解决：包内与 Profile 双向对齐

- **§19 方案失败**：删掉包内 `WRITE_IMAGEVIDEO` 后，AGC 网页控制台仍报「检测申请的 ACL 权限在 Profile 和软件包配置文件是否同时具备、且一一对应」。
- **根因**：解析本地签名 Profile（`~/.ohos/config/*harmony-cam-viewer*.p7b`）发现 `acls.allowed-acls = ["ohos.permission.WRITE_IMAGEVIDEO"]`。华为官方规则：**ACL 权限一旦审批通过就无法从 Profile 移除**，后续所有新 Profile 都会自动带上它（防止上架时因缺配置被驳回）；用户在开发者中心也确认无法删除该申请。因此 Profile 侧的 `WRITE_IMAGEVIDEO` 清不掉。
- **最终方案**：反向对齐——把 `WRITE_IMAGEVIDEO` 声明**加回** `module.json5` 及三份 `string.json`，让包内权限与 Profile 一一对应；同时更新 `GallerySaver.ets` 注释说明该权限仅为满足 Profile 对齐而保留，实际保存仍走免权限的 `showAssetsCreationDialog`，不调用 `createAsset`。
- **验证**：`build_assembleApp_acl_align.log` **BUILD SUCCESSFUL**；解包 HAP 的 `module.json` 权限含 `WRITE_IMAGEVIDEO`，与 Profile `allowed-acls = ["ohos.permission.WRITE_IMAGEVIDEO"]` 完全一致。新包 `build/outputs/default/project-default-signed.app`（6.8 MB，16:47）。
- **权衡**：保留一个代码不实际调用的受限权限声明，测试包不走严格上架审核，风险可控；若将来正式上架被质疑「权限场景不符」，需另行处理（如走 picker 替代方案后申请删除 ACL，或换包）。
- **下一步**：用 16:47 的新包重新走 DevEco Build → Upload Product 上传；无需重新签名（沿用已审批 ACL 的 Profile，包内已声明与之对齐）。

## 21. 播放页横屏状态信息显示不全

- **现象**：播放页切横屏后，状态胶囊只剩连接状态，看不到「输出 4K · 码率」等信息（竖屏正常）。
- **根因**：`Watch.ets` 的 `statusChip()` 第 1035 行刻意按 `fullscreen` 分支——横屏时只渲染 `statusText`，把 `infoText`（输出分辨率 + 码率）丢掉。原注释称「横屏压成单行省高度」，但横屏屏幕更宽、胶囊在顶栏按钮行有 `layoutWeight(1)` 占据剩余空间，完全放得下完整信息，属不必要的显示删减。
- **修复**：`statusChip()` 横竖屏统一渲染 `statusText + ' · ' + infoText`，保留 `maxLines(1)` + 超长省略号截断兜底；更新注释说明。
- **验证**：`build_watch_status.log` **BUILD SUCCESSFUL**（`assembleApp --mode project -p buildMode=debug --no-daemon`；此前 daemon 报 `ECONNREFUSED 127.0.0.1:45000`，加 `--no-daemon` 规避）。真机装机后进入播放页（鱼缸隧道 tpbackup…:16607，HTTP/H.264），竖屏 `samples/watch_status_portrait.jpeg`、点全屏转横屏 `samples/watch_status_landscape.jpeg`——两态均完整显示「HTTP · H.264 · 有声 · 输出 4K · 300 kbps」，无截断，视频正常铺满（横屏小窗修复保持有效）。
- **本轮改动文件**：`pages/Watch.ets`、`DELIVERY.md` §21。

## 22. 品牌改名：镜流 → 云眸

- **原因**：「镜流」已被占用（重名），改用「云眸」（云＝公网远程，眸＝镜头之眼）；英文标识 `Jingliu` → `Yunmou`。
- **范围**：仅替换用户可见品牌文案，协议标识一行未动（bundleName `com.wyf.camviewer`、`camstream_*` 偏好键、`_camstream._tcp`、Cookie 名、NAPI 模块名等与 §16 保持一致）。
- **改动位置**
  - 资源：`AppScope/.../string.json`（`app_name` / `app_desc`）；`entry` 的 `base` / `zh_CN` / `en_US` 三份 `string.json`（`module_desc`、`EntryAbility_label`，英文 `Yunmou`）。
  - ArkTS：`pages/ModeSelect.ets`（品牌大标题、版权行、开源声明）、`pages/Server.ets`（顶部品牌）、`model/MjpegServer.ets`（内嵌登录页 / 观看页 HTML 标题与 H1）、`model/GallerySaver.ets`（相册文件名前缀 `云眸_`）。
  - 包元数据：根目录与 `entry` 的 `oh-package.json5` description。
  - 文档标题：`docs/CODE_REVIEW_STANDARD.md`、`docs/CODE_REVIEW_REPORT.md`、`docs/PROJECT-README-原始工程说明.md`。
- **保留**：§16/§17 中记录当时命名状态的历史文字不作篡改（与 §17 同一处理原则）；`samples/brand_*.jpeg` 等历史截图亦保留原貌。
- **验证**：`build_rebrand_yunmou.log` **BUILD SUCCESSFUL**（0 error）。改包名前的真机验证沿用 §21 截图（品牌文案改动不影响布局）。

## 23. 应用包名改为 com.wyf.camviewer

- **改动**：`AppScope/app.json5` `bundleName` `com.hermes.camviewer` → `com.wyf.camviewer`；同步更新所有文档中的包名引用（README、PROMPT、API26 评估、CONTEXT、DELIVERY、PROJECT-README）。
- **刻意不改**：Android 参考实现包名 `com.hermes.camstream`（`reference-android/`、HANDOFF、PROTO-README 中的引用）——那是互通协议的参考源，不是本鸿蒙应用的包名。deeplink `camstream://` scheme、`camstream_*` 偏好键、mDNS `_camstream._tcp`、Cookie 名、NAPI 模块名均不含旧包名，不受影响。
- **签名影响（重要）**：hvigor `SignHap` 强制校验 `app.json5` 的 bundleName 与签名 Profile 内 `bundle-name` 一致，报 `00303074 Configuration Error`。本地 debug Profile（`~/.ohos/config/*.p7b`）绑定 `com.hermes.camviewer`，由 AGC 签发、无纯命令行绕过方式。**必须**在 DevEco 里重新自动签名，为 `com.wyf.camviewer` 生成新 Profile。
- **AGC 影响**：AGC 上原应用标识为 `com.hermes.camviewer`，新包名需在 AGC 重新创建应用（或通过自动签名向导现场创建）；原应用的 ACL 审批记录不跟随新应用，新包需重新走 ACL 对齐流程（见 §19/§20）。
- **编译状态**：首次 `build_rebundle.log` 因 Profile 未刷新在 `SignHap` 失败；用户在 DevEco 重新自动签名后，`build_rebundle_ok.log`（debug）与 `build_rebundle_release.log`（release）均 **BUILD SUCCESSFUL**（42 任务），`SignHap`/`SignApp` 通过。
- **签名核对**（新 Profile `default_project_WWnibB9pSmloaqJKDmw9qZjZN_0ALqHkaNmlUjx9Gp8=.p7b`，17:17 生成）：`bundle-name = com.wyf.camviewer`；`acls.allowed-acls = ["ohos.permission.WRITE_IMAGEVIDEO"]`，与包内 `module.json` 权限声明一致；`device-ids` 含当前真机 UDID。包内 `pack.info` 的 `bundleName = com.wyf.camviewer`，HAP 二进制串中旧包名出现 0 次。
- **真机验证**：新包装机成功（`hdc install ...entry-default-signed.hap`）；`aa start -a EntryAbility -b com.wyf.camviewer` 启动正常。首页截图 `samples/yunmou_mode.jpeg`：品牌「云眸」、眉标「IP CAMERA · 远程」、副标「远程手机摄像头」、版权「云眸 v1.0 · 仅供个人使用」均正确；`samples/yunmou_connect.jpeg` 为连接页过程截图。
- **提醒**：改 bundleName 后手机视为不同应用，本地 SecretStore（访问密码等）不会迁移，需重新设置。

