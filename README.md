# 云眸（harmony-cam-viewer）

HarmonyOS NEXT 手机摄像头应用，**观看端 + 推流端双模式**，与 Android 端 CamStream 互为主从——一台手机当摄像头，另一台看画面并远程控制。

- 包名：`com.wyf.camviewer`
- 平台：HarmonyOS NEXT，API 26（ArkTS 严格模式 + native C++）
- 许可：MIT

---

## 功能

### 观看端：看别的设备

- 协议：HTTP fMP4（MSE）、MJPEG 降级、RTSP（UDP / TCP interleaved）、WebRTC（可选，依赖 `@ohos/webrtc`）
- 遥控：切镜头 / 分辨率 / 暂停 / 补光 / 镜像 / 麦克风 / 变焦等 6 个滑块
- 状态轮询：`/api/state`（尺寸、编码、fps、镜头、变焦、曝光、补光、镜像、暂停、观看人数）
- 快照 `/snapshot.jpg` 与录像 `/stream.mp4` 存入相册
- 复制五类流地址（网页 / MJPEG / fMP4 / 快照 / RTSP）
- 自适应码率上报、自动重连、双击全屏、单击切换控制条

### 推流端：当摄像头

- 采集：CameraKit → `OH_VideoEncoder` 硬件 H.264（Surface 零拷贝）、`OH_AudioCodec` AAC
- 分发：HTTP 8080（`/stream.mp4` fMP4、`/video` MJPEG、`/snapshot.jpg`、`/api/*` 控制面）+ RTSP 8554（RTP / FU-A / Basic 鉴权）
- 鉴权、连接统计、mDNS、空闲省电、推流期间屏幕常亮

> **平台限制**：鸿蒙第三方应用熄屏 / 切后台后系统会回收相机与麦克风，因此产品定位为**前台推流 + 屏幕常亮**，不做熄屏推流、开机自启、自动锁屏。

---

## 目录

| 路径 | 内容 |
|---|---|
| `project/` | 可编译的 HarmonyOS 工程（ArkTS + native + resources），**代码本体** |
| `project/entry/src/main/ets/` | 页面与模型：Watch（观看）/ Server（推流）/ ModeSelect / CamApi / MjpegServer / RtspServer / Fmp4Muxer 等 |
| `project/entry/src/main/cpp/` | native 编码器与解封装（NAPI 桥接） |
| `docs/` | 差距分析、M2/M3 实现说明、HTTP fMP4 EOF 修复记录、原始工程说明 |
| `reference-android/` | Android 端参考实现：`RtspTunnel.kt`、`RtspServer.kt`、`TunnelRtspClient.kt`、`AuthManager.kt`、`Fmp4Muxer.kt` 等 |
| `samples/` | 真实抓流样本：双轨 415 分片、单 IDR 帧 |
| `tools/` | 离线工具：`mp4dump.py`（box 树）、`mp4check.py`（结构校验）、MSE 探针、布局 dump |
| `CONTEXT.md` | 技术现状与实现细节（代码真实状态，改动前先读） |
| `TASKS.md` | 任务清单与进度 |
| `API26_UPGRADE_ASSESSMENT.md` | API 26 升级评估与真机验证结论 |
| `HANDOFF-TO-REMOTE-AGENT.md` | 远程 Agent 交接说明（含开发任务与约束） |
| `PROMPT.md` / `DELIVERY-TEMPLATE.md` | 交接主提示词与交付模板 |

---

## 编译

```bash
cd project
ohpm install                        # 必做：拉 @ohos/webrtc@1.0.2 等依赖，缺了会报模块找不到
hvigorw assembleHap --no-daemon     # BUILD SUCCESSFUL
```

产物：`project/entry/build/default/outputs/default/entry-default-unsigned.hap`（**未签名**，需自行签名安装）。

签名配置已从 `build-profile.json5` 移除（原文件含本机绝对路径与口令哈希，不外传、不入库）。

## 真机调试

```bash
hdc tconn <设备IP>:<无线调试端口>            # 每次重连端口会变，且跨 shell 易掉线，与后续命令同 shell 执行
hdc shell aa force-stop com.wyf.camviewer   # 调试结束关闭应用，别留在后台
```

安装新版后需在系统里重启应用才加载新代码；访问密码重置后从「当摄像头 → 账户」页重新读取。

## 离线自检（不需要设备）

```bash
python tools/mp4dump.py samples/sample-dual-track-415frag.mp4
# 期望：ftyp×1 moov×1 moof×415 mdat×415
#       tracks: {1: ('vide', [('avc1',128)]), 2: ('soun', [('mp4a',71)])}

python tools/mp4check.py samples/sample-dual-track-415frag.mp4
# 期望：problems: [] total 0
```

---

## Release

预编译 HAP 见 [Releases](https://github.com/Wyf841015/harmony-cam-viewer/releases)，均为未签名包，需自行签名后安装。

> 本仓库不含签名材料（`.p12/.cer/.p7b`）、`oh_modules`、`build/`、`.hvigor/`、`.idea/`，也不含任何真机密码。
