# 交接提示词：鸿蒙端相机推流服务端 — 真机编译与验收

> 这份文件是给**远端 agent**（有 DevEco Studio / 鸿蒙 SDK / 真机的那台机器）的完整交接说明。
> 你不需要知道前一阶段对话，读这份 + 目录里的 `TASKS.md`、`project/DELIVERY.md` 即可接手。

---

## 0. 你是谁，要做什么

你是接手鸿蒙端相机推流服务端（CamStream Harmony 侧）的 agent。**代码已全部写完，但一行都没真正编译过** —— 上一阶段在无 SDK 的机器上工作。

你的任务按优先级：

1. **编译通过**（`ohpm install` + `hvigorw assembleHap`）—— 这是唯一真正的门槛，也是最高风险点
2. **按 `TASKS.md` 里 52 个未勾选项做真机验证**（全部是真机/编译类，代码侧无待办）
3. **把结果写回 `project/DELIVERY.md`**，把 `TASKS.md` 的对应项打勾

工作目录：`/vol3/1000/hermes/harmony-cam-server-handoff-20261125/`
（该目录**不是 git 仓库**，没有 diff 可看；改动清单见 `project/DELIVERY.md` §1 和 §6）

**已完成两轮**：
- 第一轮 T1~T7：RTSP 隧道、强制 IDR、观看者去重、控制 API、fMP4 duration、MJPEG 帧源
- 第二轮 T8：与 Android 服务端功能对等，补齐 6 项能力（见 §2.2）

---

## 1. 立刻做：编译（第 0 步，先做这个再谈其他）

```bash
cd /vol3/1000/hermes/harmony-cam-server-handoff-20261125/project
ohpm install                                  # 依赖 @ohos.webrtc@1.0.2、@ohos/hypium@1.0.19
hvigorw assembleHap --no-daemon > build_baseline.log 2>&1
tail -30 build_baseline.log                   # 期望看到 BUILD SUCCESSFUL
```

### 报错优先看这三个文件

| 文件 | 情况 | 重点看 |
|---|---|---|
| `entry/src/main/ets/model/RtspTunnel.ets` | 第一轮新建，**426 行** | `@ohos.net.socket` 真实类型：`TCPSocketConnection.send` 返回类型（是否 `Promise<void>`）、`NetAddress` 字段名、`socket.constructTCPSocketInstance()` 调用形式 |
| `entry/src/main/ets/model/CameraSvc.ets` | 新增第二路 `ImageReceiver` | `image.createImageReceiver` 的 capacity 参数、`ImageFormat.JPEG` 是否等价 `image.ImageFormat.JPEG`、第二路 `PreviewOutput` 与 H.264 编码 surface 能否共存 |
| `entry/src/main/ets/model/MjpegServer.ets` | **第二轮新增 6 项能力**（约 +190 行） | 见下方符号清单 |

`MjpegServer.ets` 第二轮新增/改动的符号（报错时对照）：

```
setH264Params(sps, pps)                  // 存 AnnexB 原始 SPS/PPS
pushH264AnnexB(data, keyFrame)           // 裸流帧分发 + 跳 P 帧等 IDR
setAdaptive / isAdaptive / suggestedBitrateKbps / setBaseBitrate
streamCount()
isAllowedHost(host) / hostRejected(client, req)   // 注意 IP 从 connMeta 取，不是 req
dispatch() 里的别名归一 + MAX_STREAMS 检查 + Host 校验
checkAuth() 增加 ?token= 支持
```

`pages/Server.ets` 第二轮新增 5 处接线：

```
this.server.localIps = ...               // 注入本机网卡 IP（Host 校验用）
this.server.onAdaptiveChanged = ...      // adaptive 变更 → applyEncoderParams 立即生效
this.server.setBaseBitrate(baseKbps)     // 基准码率注入
this.server.pushH264AnnexB(frame.data, frame.keyFrame)   // 喂裸流
this.server.setH264Params(this.currentSps, this.currentPps)
```

### 为什么说"编译通过"风险高

上一阶段只做了**类型层静态检查**（自建 `.compiler/`，用鸿蒙官方 `ohos-typescript` fork + 从 `interface_sdk-js` 拉的真实 `.d.ts`，全量 33 个 `.ets` **0 错误**，两轮改动后仍是 0 错误）。这**不等于**能出 HAP：签名、资源、原生 `.so` 链接、ArkUI 渲染都不在类型检查范围内。

你若改代码后想快速自查（约 20 秒，不需要 SDK）：`cd .compiler && ./run.sh`。`.compiler/README.md` 有完整说明与能力边界。

---

## 2. 代码已完成的部分 —— 不要重写

### 2.1 第一轮 T1~T7

| 任务 | 内容 | 关键位置 |
|---|---|---|
| **T1** | RTSP-over-HTTP 隧道（GET/POST 配对、服务端下发 32 hex sid、上限 16 条、串行发送链、`Connection: close`） | `model/RtspTunnel.ets`（新建 426 行）、`MjpegServer.ets` 的 `parseRequest`/`handleClient` 隧道分支 |
| **T2** | 强制 IDR：`/api/force-idr` → `NativeEncoder.forceIdr()` | `Server.ets` 路由、`NativeEncoder.ets`、`CameraSvc.ets` |
| **T3** | 观看者计数去重（按 IP 去重，1 个客户端显示 1 人而不是 2 人） | `MjpegServer.countDistinctViewers()`、`RtspStats.peerIps`/`StreamStats.peerIps` |
| **T4** | 控制 API 收尾（端点返回结构统一 `ok:true` 或 `ok:false + reason`） | `pages/Server.ets` |
| **T5** | fMP4 live duration：`mvhd`/`tkhd`/`mdhd` 的 duration 从 0 改为 6 小时（`timescale × 21600`） | `Fmp4Muxer.ets` |
| **T7** | MJPEG 帧源：相机 `ImageReceiver` 取 JPEG → `/snapshot.jpg` 与 `/video`（multipart） | `CameraSvc.ets`、`MjpegServer.pushJpegFrame` |

### 2.2 第二轮 T8：与 Android 服务端功能对等（新增 6 项）

依据：逐端点比对 `android-cam-stream/app/src/main/java/com/hermes/camstream/MjpegServer.kt`（Android HTTP 面共 50 个路径）。

| 能力 | 端点 | 实现要点 |
|---|---|---|
| **裸 H.264 流** | `/h264`、`/stream.h264` | 第三条观看通道。连接时先发 SPS/PPS 再发帧；新客户端**跳过 P 帧等 IDR**（否则解码器永远出不了画）。数据源是 `Server.onH264Frame` 的 AnnexB 原始 NAL，与 RTSP / fMP4 共用同一帧 |
| **自适应码率** | `/api/adaptive?on=1` | `adaptive=true` 时按观看人数三档下调：1 人 100%、2-3 人 65%、4+ 人 45%（下限 300/200 kbps）。POST 后**立即** `applyEncoderParams()` 生效，不用等下次拖滑杆 |
| **长流并发上限** | 所有长流 | `MAX_STREAMS = 8`，达上限 `503 {"error":"too_many_streams","limit":8}`。只拦长流，`/snapshot.jpg` 单帧不受影响 |
| **DNS rebinding 防护** | 所有路径 | 只在「回环连接 + Host 不是本机」时 `403 {"error":"forbidden host"}`。远端 DDNS/反代不拦（与 Android 收窄策略一致） |
| **观看链接 `?token=`** | `/?token=xxx` | `checkAuth` 同时认 Cookie 和查询参数；校验通过后 **302 → `/?autostart=1`** 并写 Cookie，凭据不留在地址栏/历史/Referer |
| **路径别名** | `/fmp4`、`/snapshot`、`/status`、`/api/password/reset` | 纯路由归一，实现复用；鸿蒙原有 `/stream.mp4`、`/snapshot.jpg`、`/api/state`、`/api/reset` 全部保留 |

另：`/api/state` 增加 `mp4Clients` / `h264Clients` / `mjpegClients` / `streams` / `maxStreams` 字段，`adaptive` 改为真实值（原来硬编码 `false`）。

---

## 3. 你要做的 52 项验证

`TASKS.md` 里未勾的 52 项**全部是真机/编译类**。分组如下（命令可直接跑）。

### §0 基线确认（4 项）
- [ ] `ohpm install` 无报错
- [ ] `hvigorw assembleHap --no-daemon` → `BUILD SUCCESSFUL`
- [ ] 核对 `MjpegServer.ets:203`、`Fmp4Muxer.ets:95/118/135`、`Server.ets:294` 与 `DELIVERY.md` 描述是否一致（**行号可能漂移，以内容为准**）
- [ ] 在 `DELIVERY.md` 记录：SDK 版本、`hvigorw` 版本、基线编译结果

### T2 强制 IDR（4 项）
```bash
# 服务在跑、推流中
curl -b ck.txt -X POST "http://<ip>:8080/api/force-idr"     # 期望 {"ok":true}
# 停推流后再调 → 期望 {"ok":false,...}，进程不崩
```
- [ ] 编译通过
- [ ] `/api/force-idr` 返回 `{"ok":true}`
- [ ] B 级：`/stream.mp4` 播放中点「强制 IDR」，<300ms 出关键帧；RTSP 新客户端接入不再等 GOP
- [ ] 反转检查：编码器未启动时返回 `{"ok":false}`，不崩

### T3 观看者计数（1 项）
```bash
curl -c ck.txt "http://<ip>:8080/api/login?pwd=<6位密码>"
python3 tools/state_probe.py http://<ip>:8080 ck.txt
```
- [ ] 1 个观看者任意模式下 `videoClients=1`、`clients≥1`；**再开第二个同类客户端应 +1（不是 +2）**

### T1 RTSP 隧道（3 项）
```bash
python3 tools/tunnel_probe.py http://<ip>:8080 ck.txt   # 隧道协议自检
# 安卓客户端填 http://<ip>:8080 走隧道模式连接
```
- [ ] 出画（RTSP over HTTP 隧道能拉到流）
- [ ] 安卓客户端隧道模式能连
- [ ] 断开后 `/api/state` 的 `rtspTunnelClients` / tunnel 相关计数归零
- ⚠️ **前置条件**：隧道桥接的是本机 `127.0.0.1:8554`，所以 **RTSP 服务必须开启**（先 `curl -b ck.txt "http://<ip>:8080/api/rtsp?on=1"`），否则隧道无画面
- ⚠️ 只需开放 8080 端口（隧道目的就是让客户端不必直连 8554）

### T4 控制端点（1 项）
- [ ] 每个端点 curl 返回结构正确：要么 `ok:true`，要么 `ok:false` + `reason` 字段（不能出现「返回 ok:true 但实际没生效」）

### T5 fMP4 duration（3 项）
```bash
# 抓 8 秒流
curl -b ck.txt "http://<ip>:8080/stream.mp4" -o cap.mp4 --max-time 8
python3 tools/mp4dump.py cap.mp4        # 看 box 结构与分片数
# 浏览器打开 tools/mse_probe.html，指向该地址，看 append 是否 100% 成功
```
- [ ] `mp4dump` 结构与分片数不变（相对 `samples/sample-dual-track-415frag.mp4` 的基线）
- [ ] `mse_probe.html` 仍能 append 全部分片、无 error
- [ ] 若任一回归 → **回滚本项**并在 `DELIVERY.md` 说明

### T7 MJPEG 帧源（3 项）
```bash
curl -b ck.txt "http://<ip>:8080/snapshot.jpg" -o s.jpg && file s.jpg   # 期望 JPEG image data
# 浏览器开 http://<ip>:8080/  → 首页 <img src="/video"> 应出画面
```
- [ ] `latestFrame` 有帧后 `pushJpegFrame` 被真实调用（`/api/state.jpegFrameSource` 为 ready、fps 非 0）
- [ ] 若实测 `/video` 本来就有画面（存在未发现的注入路径）→ 记录实际情况并跳过本项
- [ ] `/snapshot.jpg` 是有效 JPEG

### T8 第二轮新增功能（24 项，逐条见 `TASKS.md` T8 章节）
```bash
# T8.1 裸 H.264（第三条观看通道）
curl -b ck.txt "http://<ip>:8080/stream.h264" -o cap.h264 --max-time 5
ffprobe cap.h264                     # 或 vlc cap.h264 —— 应识别 h264 并出画

# T8.2 自适应码率
curl -b ck.txt "http://<ip>:8080/api/adaptive"                    # {"ok":true,"adaptive":false,...}
curl -b ck.txt -X POST "http://<ip>:8080/api/adaptive?on=1"       # adaptive:true，立即生效
curl -b ck.txt "http://<ip>:8080/api/adaptive"                    # 看 suggestedKbps

# T8.3 长流上限（MAX_STREAMS=8，开 9 条）
for i in $(seq 1 9); do curl -s -o /dev/null -b ck.txt "http://<ip>:8080/stream.h264" & done
# 第 9 条应 503 too_many_streams；全部断开后 /api/state 的 streams 归零

# T8.4 DNS rebinding 防护
curl -s -H "Host: evil.example.com" "http://127.0.0.1:8080/api/state"   # 期望 403
curl -s "http://127.0.0.1:8080/api/state"                               # 期望 200

# T8.5 token 观看链接
curl -s -i "http://<ip>:8080/?token=<真实token>" | head -5      # 期望 302 + Set-Cookie + Location

# T8.6 路径别名
curl -s -b ck.txt "http://<ip>:8080/status" | head -c 80                # 同 /api/state
curl -s -b ck.txt "http://<ip>:8080/snapshot" -o s2.jpg && file s2.jpg
curl -s -b ck.txt -X POST "http://<ip>:8080/api/password/reset"         # 同 /api/reset
```
- [ ] T8.1~T8.7 共 24 项全过
- [ ] 重点：裸流连上后 **<1 秒内等到第一个 IDR** 才开始有数据（不是立刻灌 P 帧）
- [ ] 重点：`/snapshot.jpg` **不受** MAX_STREAMS 限制
- [ ] 重点：DDNS/反代域名访问**不被** Host 校验误伤
- [ ] 重点：`POST /api/adaptive` 后码率真的变了（不是只改了 JSON 字段）

### T6 回归（8 项，最容易漏，逐条跑）
- [ ] `/stream.mp4` 分片速率无回归（±10%），RTSP 仍出流
- [ ] 新抓 8 秒流：`moof` 数 > 200，无 `BROKEN:` box
- [ ] MSE 探针：append 成功率 100%，无 `Failed to prepare video sample` / `base-data-offset not allowed`
- [ ] RTSP：OPTIONS/DESCRIBE/SETUP/PLAY 全通；TCP interleaved 4 秒 > 700 包
- [ ] 音频：SDP 含 `m=audio`、`config=1408`；fMP4 `moov` 含 `esds`/`mp4a`
- [ ] 空闲省电：10s 无人 `idlePaused=true`，接入后 `false`
- [ ] `/api/state`：`fps`/`frameSeq`/`resolution` 非常量 0
- [ ] MJPEG：`/snapshot.jpg` 有效 JPEG、`/video` 为 `multipart/x-mixed-replace` 且帧序增长

### 交付前自检（2 项）
- [ ] 最后一次编译 `BUILD SUCCESSFUL`，日志留存（`build_baseline.log` / `build_after.log`）
- [ ] `TASKS.md` 对应项已打勾，`DELIVERY.md` §3/§0 已记录实测结果

---

## 4. 已知偏差 / 有意占位 —— 不要当成 bug 去"修"

| 项 | 现状 | 你要做什么 |
|---|---|---|
| `/api/af`（对焦） | 恒 `ok:false + reason`。因为鸿蒙 `session.setFocusMode/setFocusPoint` 的确切签名无法离线确认（`session` 是 `PhotoSession \| VideoSession` 联合类型，写错会直接编译失败） | **有 SDK 了可以补**：`camera.VideoSession.setFocusMode(camera.FocusMode.FOCUS_MODE_CONTINUOUS_AUTO)` + `setFocusPoint({x,y})`，用 try/catch 包裹，成功后 `return true`。不确定就先保持 unsupported |
| `/api/quality` | 恒 unsupported | 保持。T7 的 JPEG 来自相机 `ImageReceiver`，相机侧没有 quality 参数，如实上报优于假成功 |
| `/api/engine`（切取帧引擎） | 不实现 | **Android 专有概念**（Camera2 vs CameraX）。鸿蒙只有一套 `@ohos.multimedia.camera`，没有双引擎可选 |
| `/webrtc` 页 + `/api/webrtc/config`（TURN） | 不实现 | **鸿蒙无官方 WebRTC 栈**（P2 暂缓）。`/api/webrtc/enable`、`/offer`、`/ice` 已如实返回 `ok:false + "鸿蒙无官方 WebRTC 栈（P2 暂缓）"`。没有底层能力却给页面/TURN 配置只会让对端误判 |
| `/fonts/material_icons.ttf` | 不实现 | 鸿蒙的 `VIEW_HTML`/`LOGIN_HTML` **不引用该字体**（已 grep 确认无 `@font-face`/`fonts/`/`material_icons`），图标用内联 SVG |
| Host 校验只对回环生效 | **收窄是故意的** | 不要"顺手"扩大成全量校验 —— 那会误伤 DDNS / 端口映射 / 反代域名 |
| `/video` 用 `pushJpegFrame` 而非 `pushFrame` | **有意为之**。`TASKS.md` T7 第 2 条要求 `pushFrame` 被调用、第 4 条又要求「fps/frameSeq 以编码侧为准」，两条互相矛盾。本批满足第 4 条：`frameSeq`/`fps`/`w`/`h` 全部由 H.264 编码侧 `noteEncodedFrame` 独占，避免同一帧双计（正是安卓侧"1 客户端显示 2 人"的同源问题） | 不要改。验证时判据是「`/api/state` 的 fps/frameSeq 在走，且不被 JPEG 频率污染」 |
| JPEG 帧源常开（~2fps） | 不因无人观看而停，因为控制台首页是 `<img src="/video">`，按观看者停开会导致首帧黑屏 | 若真机测出功耗/带宽偏高，再改为「`mjpegClients.size>0` 才开第二路预览」（需在 `MjpegServer` 与 `CameraSvc` 间加回调，本批未做） |
| POST 先到会建占位隧道 | 与安卓 `handlePost` 找不到 sid 直接拒绝**有意不同**（`TASKS.md` L78 要求 GET/POST 先到都能配对）。代价是不规范客户端会留占位隧道占用 16 名额之一，由 90s 空闲巡检回收 | 主路径（正常客户端读响应头 sid）不受影响，不用改 |
| 隧道鉴权 | 走 **Cookie**（与 `/video`、`/stream.mp4` 同一套），不是 RTSP Basic。已核实与安卓客户端 `TunnelRtspClient.kt` 天然吻合 | **不需要为此改代码**。RTSP 层的 `Authorization: Basic` 只存在于被搬运的 RTSP 报文内部，与 HTTP 层无关 |
| `/api/clients/clear` | 服务端不持久化连接历史（`connMeta` 只存在线会话），"清空" = 断开所有视频连接 + 清元数据 | 若前端期望清空后仍有历史列表，需服务端加持久化（本批未做） |

---

## 5. 硬性约束（来自原始任务，继续生效）

- 禁用 `@ts-ignore` / `any` / 裸对象字面量；必须显式接口 + `as`
- **不允许"返回 `ok:true` 但实际没变"** —— 要么真生效，要么 `ok:false + unsupported + reason`
- 不自行删除任何东西；需要删先问
- 不锁屏推流（明确留着不做，别去碰）
- 对外行为（发消息、推代码、发布）先确认再动

---

## 6. 回报格式

每完成一组验证，按这个结构回报（便于用户判断能否收工）：

```
## T8.1 裸 H.264 — 通过 / 部分通过 / 失败
- 编译：BUILD SUCCESSFUL（hvigorw x.x.x，SDK x.x.x）
- ffprobe cap.h264：h264, yuv420p, 1280x720（粘贴实际输出）
- 等 IDR 时延：约 xx ms
- 与 /stream.mp4 同时开：两条都正常，无交错
```

**报阻塞时给三样东西**：① 完整报错文本（不要截断）② 触发命令 ③ 你的判断（是环境问题 / 代码问题 / SDK 版本问题）。不要只说"编译失败"。

---

## 7. 万一编译报错集中在 RtspTunnel.ets

这是第一轮唯一从零写的大文件（426 行），最可能出问题的是真实 API 签名。排查顺序：

1. `@ohos.net.socket` 的 `TCPSocket.send(data: string | ArrayBuffer)` 返回 `Promise<void>` 还是 `void`？
2. `NetAddress` 是 `{ address: string, port: number, family?: number }` 还是别的字段名？
3. `socket.constructTCPSocketInstance()` 拿到的对象上，`on('message')` 回调参数是 `{ message: ArrayBuffer, remoteInfo: NetAddress }`？
4. 连接建立用 `connect()` 还是 `connect(options)`，是否需要 `timeout`？

**先按真实 SDK 的 `.d.ts` 校正签名，不要改业务逻辑**（GET/POST 配对、sid 生成、16 条上限、串行发送链、`Connection: close` 这些是与安卓对齐过的协议行为，改了会联调不通）。参考基准：`reference-android/RtspTunnel.kt`（安卓侧已上线的同类实现）。

---

## 8. 万一编译报错集中在 MjpegServer.ets 的新代码

第二轮的改动都是纯 ArkTS 逻辑（没有新的原生 API 调用），最可能的问题只有三类：

1. **`Record<string, string>` 索引访问**：`req.headers['host']` 取值可能是 `string | undefined`，代码里用 `!== undefined ? ... : ''` 兜底；若真机 ArkTS 要求先 `hasOwnProperty` 就改成先判后取。
2. **`catch (e)` 里用 `e`**：编译配置已设 `useUnknownInCatchVariables: false`；若真机 ArkTS 仍报 unknown，改成 `catch (e) { Log.warn(TAG, '' + e); }`。
3. **`Set<socket.TCPSocketConnection>`**：`mp4NeedKey` 原本就在用同类型 `Set`，照抄即可；若报泛型约束问题，改用数组 + `indexOf`。

**这三处都不要改业务语义**，只调类型写法。
