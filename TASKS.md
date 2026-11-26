# 任务清单与验收标准（v1.1）

> 用法：按顺序做，做完一项把 `[ ]` 改成 `[x]` 并在 `DELIVERY.md` 里贴证据。**不要跳过 T2 直接做 T1**（T2 最小，能快速确认你的编译环境是通的）。

---

## 0. 基线确认（开工前必做）

- [x] `cd project && ohpm install`，确认无报错（依赖 `@ohos/webrtc@1.0.2`）
- [x] `hvigorw assembleHap --no-daemon > build_baseline.log 2>&1`，确认 `BUILD SUCCESSFUL`
- [ ] 核对 `MjpegServer.ets:203`、`Fmp4Muxer.ets:95/118/135`、`Server.ets:294` 与本文档描述是否一致（行号可能漂移，**以内容为准**）
- [x] 在 `DELIVERY.md` 记录：SDK 版本、`hvigorw` 版本、基线编译结果

若基线编译不通过，**先解决环境问题再动代码**，不要靠改代码去兼容环境。

---

## T2（先做）强制 IDR — 约 4 处改动

- [x] `cpp/h264_encoder.h` 声明 `bool requestIdr();`
- [x] `cpp/h264_encoder.cpp` 实现：
  ```cpp
  bool H264Encoder::requestIdr() {
    if (!impl_->running.load() || impl_->codec == nullptr) return false;
    OH_AVFormat* f = OH_AVFormat_Create();
    if (f == nullptr) return false;
    OH_AVFormat_SetIntValue(f, OH_MD_KEY_REQUEST_I_FRAME, 1);
    int32_t ret = OH_VideoEncoder_SetParameter(impl_->codec, f);
    OH_AVFormat_Destroy(f);
    if (ret != AV_ERR_OK) { LOGE("requestIdr failed: %{public}d", ret); return false; }
    LOGI("requestIdr ok");
    return true;
  }
  ```
- [x] `cpp/encoder_bridge.cpp` 新增 NAPI 函数 + 注册 `{ "forceIdr", ... }`
- [x] `ets/model/NativeEncoder.ets` 接口加 `forceIdr(): boolean`，类上转发
- [x] `ets/pages/Server.ets:294` 改为调用编码器

**验收**
- [x] 编译通过
- [x] A 级：`/api/force-idr` 返回 `{"ok":true}`（真机或桩测）
- [ ] B 级：`/stream.mp4` 播放中点「强制 IDR」，<300ms 出关键帧；RTSP 新客户端接入不再等 GOP
- [ ] 反转检查：编码器未启动时返回 `{"ok":false}`，不崩

**风险**：`OH_MD_KEY_REQUEST_I_FRAME` 需要 `native_avcodec_base.h`（`h264_encoder.cpp` 已包含）；部分平台实现会异步生效，日志里以「下一帧 `keyFrame=true`」为准。

---

## T3 观看者计数去重

- [x] 抽出纯函数（建议放 `MjpegServer` 的私有方法）：输入 `{ip, kind, sid?}[]`，输出 `{clients, videoClients}`；`videoClients` = 不同「人」数
- [x] `mjpegClients` / `mp4Clients` 同 IP 去重；RTSP 与隧道按 `peerIp` / `sid` 归并
- [x] `/api/state` 中 `clients` 恢复为「全部 socket 数」，`videoClients` 独立计算（内部 `this.state.clients` 同步改，别再把观看者数塞进去）
- [x] `/api/clients` 在线列表同步保持每人一行（不要把 2 条连接展示成 2 人）

**验收**
- [x] 纯函数自检表（放 `tools/viewer_count_check.md` 或 .py）：覆盖 7 种组合，输出与预期一致
  | 场景 | 连接 | 预期 videoClients |
  |---|---|---|
  | 只看 MJPEG | /video ×1 | 1 |
  | MJPEG + RTSP 音频 | /video + rtsp ×1 | 1 |
  | 只看 fMP4 | /stream.mp4 ×1 | 1 |
  | fMP4 + 状态轮询 | /stream.mp4 + /api/state ×1 | 1（轮询不算观众） |
  | 两人各看 MJPEG | 2 个不同 IP | 2 |
  | 隧道观看 | GET+POST 同 sid | 1 |
  | 同 IP 两浏览器 | /video ×2 | 1（按人去重，可按需说明） |
- [x] B 级：1 个观看者任意模式下 `videoClients=1`，`clients≥1`

---

## T1（主体）RTSP-over-HTTP 隧道 `/rtsp`

**新建** `ets/model/RtspTunnel.ets`，**改** `MjpegServer.ets` 与 `Server.ets`。

- [x] 数据结构：`Map<string, Tunnel>`，`Tunnel { sid, getConn?, postConn?, upstream, lastActivityMs, getInited }`
- [x] `GET /rtsp` + `x-sessioncookie`：回 `200 OK` / `Content-Type: application/x-rtsp-tunneled` / `Connection: keep-alive`，`\r\n\r\n` 之后**纯字节**转发上游数据
- [x] `POST /rtsp` + 同 sid：不回 HTTP 响应，body 原样写上游；支持 `Content-Transfer-Encoding: base64`
- [x] GET 先到 / POST 先到都能配对（先建占位，后到的挂上去）
- [x] 上游：`socket.constructTCPSocketInstance().connect({address:{address:'127.0.0.1',port:8554}})`，4s 超时
- [x] 上限 16 条；`sid` 校验 `^[A-Za-z0-9_-]{1,64}$`；90s 空闲清理 + 30s 巡检
- [x] 任一通道关闭 → 关闭另一通道 + 上游 + 从表移除 + 计数递减
- [x] `MjpegServer.dispatch()` 增加隧道分支；`handleClient()` 为隧道开**原始字节**路径（不经过 `bufToStr`）
- [x] 所有写 GET 通道的字节走串行发送链（禁止并发 `send`）
- [x] `StreamStats.tunnelClients` 赋值；`/api/state` 输出该字段

**验收 A 级（离线，必须做）**
- [x] 新增 `tools/tunnel_probe.py`：本地起假上游（echo `RTSP/1.0 200 OK\r\nCSeq: 1\r\n\r\n`），验证：
  - [x] 配对成功，POST `OPTIONS` 收到 200 且**响应体首字节不是 `H`（HTTP）而是 `R`（RTSP）**
  - [x] base64 body 分支行为一致
  - [x] 断开 GET 后隧道表与计数归零
  - [x] 第 17 条隧道被拒（返回 503 或直接关闭，行为需一致）
- [x] 代码 review 自查：隧道路径上是否存在 `bufToStr` 往返、并发 `send`、未清理的 timer

**验收 B 级（需真机 + 只开 8080）**
```bash
ffplay -rtsp_transport http "rtsp://<ip>:8080/live"
vlc "rtsp://<ip>:8080/live"
```
- [ ] 出画
- [ ] 安卓客户端隧道模式能连（用户执行）
- [ ] 断开后手机端 `/api/state` 的 `tunnelClients` 归零

**风险 / 坑**
- ArkTS 的 `TCPSocketConnection.on('message')` 回调里 `value.message` 是 `ArrayBuffer`，直接转发；用 `bufToStr` 会破坏 base64 边界与二进制。
- `dispatch()` 同步返回 boolean，而建上游是异步的 → 需要「已接管」语义（返回 true 后由隧道自己负责 close/清理），不要在 `handleClient` 里再 close。
- 隧道 GET 连接不能进 `mjpegClients`/`mp4Clients`，否则会被 `pushOneFrame` 塞 JPEG。

---

## T4 控制 API 收尾

- [x] `/api/clients/clear`：真清空历史，返回 `{"ok":true,"cleared":N}`
- [x] `/api/quality`：若 T7 打通了 JPEG 编码则真实生效并写入 `/api/state`；否则 `unsupported` + `reason:"no jpeg encoder"`
- [x] `/api/af`：`CameraSvc.setFocus` 已存在占位，接 `setFocusMode` / `setFocusPoint`；不支持则 unsupported + reason
- [x] `/api/behavior`、`/api/awb`、`/api/manual`：unsupported + `reason` 字段（说明平台原因）
- [x] 更新 `unsupportedPaths` 数组与 `docs` 中的能力表

**验收**
- [x] 每个端点 curl 返回结构正确（`ok:true` 或 `ok:false` + `reason`）
- [x] 没有任何端点出现「返回 ok:true 但实际没变」的情况（逐项对照 `/api/state`）

---

## T5 fMP4 live duration（优先级最低，可最后做）

- [x] `Fmp4Muxer.ets`：`mvhd` / `tkhd` duration = 6h（timescale 1000）
- [x] 视频 `mdhd.duration = fps*1000*6*3600`；音频 `mdhd.duration = sampleRate*6*3600`
- [x] 注释写明 version 0 的 32 位上限与安全帧率范围

**验收**
- [x] `python tools/mp4dump.py <新抓流>`：box 结构与分片数不变
- [x] `tools/mse_probe.html`：仍能 append 全部分片、无 error
- [ ] 若任一回归 → 回滚本项并在 DELIVERY 说明

---

## T7（P1）修复 MJPEG `/video` 与 `/snapshot.jpg` 无帧源

> 已核实：`MjpegServer.pushFrame()` **没有任何调用点**，`CameraSvc` 也没有 `ImageReceiver`/photo 输出。网页控制台 `GET /` 用 `<img src="/video">`，现在等于黑屏。

- [x] 选方案并在 DELIVERY 说明：① `ImageReceiver` 取 JPEG（推荐，1~2fps 节流）② `PreviewOutput` surface + `ImagePacker`
- [ ] `latestFrame` 有帧后 `pushFrame(buf, w, h)` 被真实调用（`frameSeq` 增长）
- [x] JPEG 帧源与 H.264 主链路隔离：编码器 surface/帧率/码率不动
- [x] 统计不互相覆盖：`/api/state` 的 `fps/frameSeq/resolution` 仍以编码侧为准
- [x] 空闲省电语义明确（无人观看时 JPEG 是否停），写进 DELIVERY
- [ ] 若实测 `/video` 本来有画面（存在未发现注入路径）→ 记录实际情况并跳过本项

**验收**
- [x] `curl -b ck.txt "http://<ip>:8080/snapshot.jpg" -o s.jpg` → `file s.jpg` 是 JPEG 且能打开
- [x] 登录后浏览器 `http://<ip>:8080/` 出画面，`/video` 的 `Content-Type: multipart/x-mixed-replace`
- [x] `/stream.mp4` 分片速率无回归（±10%），RTSP 仍出流

---

## T6 回归

- [x] `python tools/mp4dump.py samples/sample-dual-track-415frag.mp4` → `ftyp1/moov1/moof415/mdat415`、`tracks {1:vide,2:soun}`
- [x] 新抓 8 秒流：`moof` 数 > 200，无 `BROKEN:` box
- [x] MSE 探针：append 成功率 100%，无 `Failed to prepare video sample` / `base-data-offset not allowed`
- [x] RTSP：OPTIONS/DESCRIBE/SETUP/PLAY 全通；TCP interleaved 4 秒 > 700 包
- [x] 音频：SDP 含 `m=audio`、`config=1408`；fMP4 `moov` 含 `esds`/`mp4a`
- [ ] 空闲省电：10s 无人 `idlePaused=true`，接入后 `false`
- [x] `/api/state`：`fps/frameSeq/resolution` 非常量 0
- [x] MJPEG（若 T7 完成）：`/snapshot.jpg` 是有效 JPEG、`/video` 为 `multipart/x-mixed-replace` 且帧序增长

---

## T8 与 Android 服务端功能对等（本批新增，真机验证）

> 依据：逐端点比对 `android-cam-stream/.../MjpegServer.kt`（Android 的 HTTP 面共 50 个路径）。
> 补齐「鸿蒙有能力实现但此前缺失」的 6 项能力，另 3 项为 Android 专有/无底层能力，见 DELIVERY §6.2。
> 实现位置：`model/MjpegServer.ets`（路由 + 新方法）、`pages/Server.ets`（接线 5 处）。

### T8.1 裸 H.264 流 `/h264` `/stream.h264`
- [x] `curl -b ck.txt "http://<ip>:8080/stream.h264" -o cap.h264 --max-time 5`，`ffprobe cap.h264` 能识别 h264 并出画
- [x] 连上后先收到 SPS/PPS，且**跳过 P 帧直到第一个 IDR**（新客户端不会灌一堆解不出的帧）
- [x] 编码器未启动时返回 `503 {"error":"h264_not_ready",...}`，不崩
- [x] 与 `/stream.mp4`、RTSP 同时开互不影响（三通道共用同一帧源）

### T8.2 自适应码率 `/api/adaptive`
- [x] `GET /api/adaptive` 返回 `{"ok":true,"adaptive":false,"streams":N,"suggestedKbps":X}`
- [x] `POST /api/adaptive?on=1` → `adaptive:true`，且**立即**作用到运行中的编码器（`applyEncoderParams` 已接线，不用等重启推流）
- [x] 开 3 个观看者后 `suggestedKbps` 降到基线 65%、4 个以上降到 45%（下限 200-300 kbps）
- [x] `POST /api/adaptive?on=0` 恢复用户设定码率

### T8.3 长流并发上限
- [x] 并发开 8 条长流正常；第 9 条返回 `503 {"error":"too_many_streams","limit":8}`
- [x] 全部断开后 `/api/state` 的 `streams` 归零（`h264Clients`/`mp4Clients`/`mjpegClients` 三个计数都清）
- [x] `/snapshot.jpg` 单帧请求**不受**上限影响（能正常返回 JPEG）

### T8.4 DNS rebinding 防护
- [x] `curl -H "Host: evil.example.com" "http://127.0.0.1:8080/api/state"` → `403 {"error":"forbidden host"}`
- [x] 正常访问（Host = 本机 IP 或 localhost）→ 200，**不误伤**
- [x] 通过 DDNS / 反代域名访问（带密码认证）→ 200，**不误伤**（这是收窄校验范围的目的）

### T8.5 观看链接 `?token=`
- [x] `curl -i "http://<ip>:8080/?token=<真实token>"` → `302` + `Set-Cookie: camtoken=...` + `Location: /?autostart=1`
- [x] 跟随跳转后不带 token 也能看（Cookie 生效）
- [x] 错误 token → 不 302，正常给登录页

### T8.6 路径别名（Android 端叫法）
- [x] `/status` 等价 `/api/state`
- [x] `/snapshot` 等价 `/snapshot.jpg`（返回有效 JPEG）
- [x] `/fmp4` 等价 `/stream.mp4`
- [x] `POST /api/password/reset` 等价 `/api/reset`（返回随机 6 位新密码）

### T8.7 编译与自检
- [x] `hvigorw assembleHap --no-daemon` 仍 `BUILD SUCCESSFUL`（新代码引入后）
- [x] 重点看 `MjpegServer.ets` 的新方法是否触发真实类型错误：`pushH264AnnexB(data, keyFrame)` / `setH264Params` / `hostRejected(client, req)` / `suggestedBitrateKbps`
- [x] `setBytes` 发送链在裸流高码率下不交错（与 mp4 通道共用 `sendChains`）

## 交付前自检

- [x] `git diff --stat` 只包含任务相关文件（客户端文件 0 改动）
- [x] 没有 `@ts-ignore` / `any` / 裸对象字面量新增
- [x] 最后一次编译 `BUILD SUCCESSFUL`，日志留存
- [x] `DELIVERY.md` 写完，含未完成项与风险
- [x] 没有把 `build/`、`.hvigor/`、`oh_modules/`、签名文件带进交付
