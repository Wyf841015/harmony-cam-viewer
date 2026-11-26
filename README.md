# 交接包：鸿蒙摄像头服务端 v1.1

> 生成时间：2026-11-25
> 来源工程：`D:\HarmonyOS\Workspace\harmony-cam-viewer`（本地原件未改动，本包为复制快照 + 新增文档）
> 用途：交给另一个远程 Agent 继续开发，或打包发给他人复现

---

## 怎么用

1. 把**整个文件夹**（或同名 zip）给远程 Agent，让它有本机/共享盘可读写。
2. 只发一句话即可：

   > 读 `PROMPT.md`、`CONTEXT.md`、`TASKS.md`，按 TASKS.md 的顺序干活。工程在 `project/`。

3. 它应当先跑基线编译，再做 T2（强制 IDR，最小）→ T3（计数）→ T1（隧道，主体）→ T7（MJPEG 帧源）→ T5 → T4 → T6。
4. 交付时它会产出 `project/DELIVERY.md`：改动清单、编译证据、A/B 级验证结果、未完成项。

---

## 目录

| 路径 | 内容 |
|---|---|
| `PROMPT.md` | **主提示词**，直接喂给远程 Agent；含角色、目标、任务详情、硬性约束、交付格式、踩坑提示 |
| `CONTEXT.md` | 技术现状：数据流、文件职责、通道矩阵、fMP4 不可回退的六条、HTTP/RTSP 实现要点、真机调试坑、历史验收基线 |
| `TASKS.md` | 可勾选的任务清单：T1 隧道 / T2 强制 IDR / T3 计数去重 / T4 控制 API / T5 live duration / T6 回归 / T7 MJPEG 帧源 |
| `DELIVERY-TEMPLATE.md` | 交付说明模板（改动清单 / 编译证据 / A·B 级验证 / 未完成项），Agent 复制为 `project/DELIVERY.md` 填写 |
| `project/` | 可编译的鸿蒙工程快照（ArkTS + native + resources），**代码本体** |
| `docs/` | 原项目文档：差距分析、M2/M3 实现说明、HTTP fMP4 EOF 修复记录、原始 README |
| `reference-android/` | 安卓服务端参考实现：`RtspTunnel.kt`（T1 蓝本）、`RtspServer.kt`、`TunnelRtspClient.kt`（客户端侧协议）、`AuthManager.kt`、`ConnectionTracker.kt`、`Fmp4Muxer.kt`、`MjpegServer.kt` |
| `tools/` | 离线工具：`mp4dump.py`（box 树）、`mp4check.py`（结构校验）、`proxy_play.py`、`mse_probe.html`（MSE 探针）、`mse_support.html`、`probe.html`、`layout_dump.py` |
| `samples/` | `sample-dual-track-415frag.mp4`（真实抓流，双轨 415 分片）、`sample-single-idr-1frag.mp4`（单 IDR 帧） |

---

## 关键事实（3 分钟速览）

- 应用包名 `com.hermes.camviewer`，API 12，ArkTS 严格模式 + native（OH_VideoEncoder / OH_AudioCodec）。
- 已跑通：HTTP 控制台 + 鉴权、fMP4 `/stream.mp4`（MSE 443 分片 append 全成功）、RTSP 8554（UDP + TCP interleaved，817 包/4s）、AAC 音轨（RTSP track1 + fMP4 esds）、空闲省电、连接统计、mDNS、屏幕常亮。
- 唯一没闭环的验收项：**与安卓客户端互通**。它卡在 **RTSP-over-HTTP 隧道 `/rtsp` 未实现**——安卓 `TunnelRtspClient` 和 VLC 在只开 8080 的场景必须走这条通道。
- 顺手要修的确定缺陷：`forceIdr` 恒 false（平台其实支持，见 PROMPT T2）、观看者计数重复（1 人显示 2 人）、**MJPEG `/video` 与 `/snapshot.jpg` 没有帧源**（`pushFrame()` 无调用点，网页控制台等于黑屏，见 PROMPT T7）。
- 平台限制（不要硬做）：熄屏/后台推流、开机自启、自动锁屏、快捷磁贴、HTTPS 服务端。
- 客户端代码（`Watch.ets` / `Fmp4Player.ets` / `mp4_demuxer.cpp` 等）**禁止改动**。

---

## 构建与验证前提

- 需要 DevEco Studio 5.0+ 或 command-line-tools（API 12，含 native 工具链）。
- `cd project && ohpm install` 拉依赖（`@ohos/webrtc@1.0.2` 是客户端 WebRTC 播放用，缺了会编译失败）。
- `hvigorw assembleHap --no-daemon` → `BUILD SUCCESSFUL`。
- 本包的 `project/build-profile.json5` **已移除本机签名配置**（原文件存为 `build-profile.origin-with-signing.json5`，含本机绝对路径与密码哈希，仅作对照，不要使用或外传）。
- 真机：`hdc tconn <ip>:<port>`（WiFi 调试跨命令会掉线，需与后续命令同 shell）；每次 `install -r` 后访问密码会重置，需从「当摄像头 → 账户」页重读 6 位数字。

---

## 离线自检（不用设备）

```bash
python tools/mp4dump.py samples/sample-dual-track-415frag.mp4
# 期望：ftyp×1 moov×1 moof×415 mdat×415
#       tracks: {1: ('vide', [('avc1',128)]), 2: ('soun', [('mp4a',71)])}

python tools/mp4check.py samples/sample-dual-track-415frag.mp4
# 期望：problems: [] total 0
```

---

## 注意

- 本包**不含**签名材料（`.p12/.cer/.p7b`）、`oh_modules`、`build/`、`.hvigor/`、`.idea/`，也不含真机密码。
- 本地原工程 `D:\HarmonyOS\Workspace\harmony-cam-viewer` 未被修改；若远程 Agent 的改动要回流，请对 `project/` 做 diff 后再合并，不要整目录覆盖（`build-profile.json5` 的签名段会冲突）。
