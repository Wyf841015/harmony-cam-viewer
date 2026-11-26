# CamStream 观看端（HarmonyOS NEXT）

局域网摄像头 **纯观看客户端**，界面与功能对标 Android 原生版 `com.hermes.camstream` 的观看端（`ClientActivity`），不对接网页控制台。推流端能力已完全移除。

连接 Android / 鸿蒙推流端后，可观看画面、原生遥控、快照、录像、复制流地址、修改对方密码。

---

## 现状（2026-11-23 验证）

| 项 | 状态 |
|---|---|
| 本地编译 | ✅ `BUILD SUCCESSFUL`（纯 ArkTS，无 C++/native so） |
| 产物体积 | ✅ signed 约 388 KB、unsigned 约 355 KB（较双模式版 1.9 MB 大幅瘦身） |
| 入口 | ✅ 启动直达连接页（无模式选择、无推流页） |
| 连接页 | ✅ 地址/密码/显示切换/记住密码/最近设备（AES-GCM 加密） |
| 播放页 UI | ✅ 100% 原生 ArkUI：顶栏状态 + 底部工具栏 + 4 Tab 浮层菜单 |
| 4 Tab 菜单 | ✅ 设备 / 画面 / 地址 / 账户（对齐 Android `menuPanel`） |
| 画面渲染 | ✅ ArkWeb 仅作纯画面管道（注入脚本隐藏服务端网页 UI，铺满） |
| 状态轮询 | ✅ 每 2 秒 `/api/state`（尺寸/编码/fps/镜头/变焦/曝光/补光/镜像/暂停/观看人数） |
| 遥控接口 | ✅ 切镜头/分辨率/暂停/补光/镜像/麦克风 + 6 滑块 |
| 自适应码率 | ✅ 每 10 秒上报 `/api/feedback?fps=` |
| 自动重连 | ✅ Web 失败限次重试 + 友好错误提示 |
| 快照 | ✅ `/snapshot.jpg` → 相册 |
| 录像 | ✅ TCPSocket 拉 `/stream.mp4` fMP4 边收边写 → 相册 |
| 地址复制 | ✅ 拼出网页/MJPEG/fMP4/快照/RTSP 五类地址，点击复制 |
| 手势 | ✅ 双击全屏、单击切控制条 |
| 常亮/全屏 | ✅ 观看期间屏幕常亮、沉浸全屏 |
| 真机安装 | ✅ signed HAP 已产出；装机需真机在线（见下） |

---

## 架构

### 为什么画面层仍用 Web 组件

HarmonyOS 无 Media3/ExoPlayer、无官方 WebRTC 库，原生层没有可直接复用的低延迟 H.264 播放器。而推流端内置控制台有成熟的 MSE 播放 H.264、MJPEG 降级、追直播边缘逻辑。因此：

- **画面管道**：Web 组件加载推流端同源页面，注入脚本隐藏其全部网页 UI，只留纯视频画面铺满容器。
- **交互界面**：100% 原生 ArkUI，对标 Android `ClientActivity`——顶栏、底部工具栏、4 Tab 浮层菜单、全套手势。
- **功能逻辑**：全部走原生 `CamApi`（状态/遥控/快照/改密码/地址复制/录像/重连/码率上报），Web 只负责"把画面显示出来"。

```
┌───────────────────────────────────────┐
│ 原生 ArkUI（用户看到的一切）            │
│  · 连接页：地址/密码/最近设备（加密）    │
│  · 播放页：顶栏状态 / 底栏工具栏        │
│  · 4 Tab 浮层菜单（设备/画面/地址/账户）│
│  · 状态轮询 / 遥控 / 快照 / 录像 / 重连 │
│  · 手势：双击全屏、单击切控制条         │
├───────────────────────────────────────┤
│ Web 层（纯画面管道，UI 已注入隐藏）      │
│  · /stream.mp4 MSE 播放               │
│  · /video MJPEG 降级                  │
└───────────────────────────────────────┘
```

自动登录：原生 HTTP Cookie 与 ArkWeb Cookie 库是两套存储。连接页用原生 HTTP 验证密码，播放页让 Web 在同源里自己发一次 `POST /api/login`，浏览器自动存 Cookie，视频流随后自带凭证。

### 推流端已移除

原双模式版的推流能力已彻底从工程删除：

- 页面：`Index`（模式选择）、`Serve`、`Player`（旧副本）
- 模型：`CameraCapture`、`MjpegServer`、`Fmp4Muxer`、`ByteWriter`、`NativeEncoder`、`ServeStore`、`ServerStore`、`CamState`、`HttpUtil`
- 组件：`RemotePanel`（由 `ControlPanel` 取代）
- C++：`entry/src/main/cpp/` 整个目录（H264 编码器 + NAPI 桥接）
- 资源：`rawfile/player.html`
- 配置：CMake 原生编译、相机权限、`module.json5` 中推流相关声明

---

## 服务端接口

登录：`POST /api/login?pwd=xxx` → `Set-Cookie: camstream_token=<token>`
状态：`GET /api/state`（尺寸/编码/fps/镜头/变焦/曝光/补光/镜像/暂停/观看人数等）
媒体：`/stream.mp4`（fMP4 + H.264）、`/video`（MJPEG）、`/snapshot.jpg`
遥控（POST）：`/api/switch-camera`、`/api/cycle-resolution`、`/api/pause`、`/api/torch`、`/api/mirror`、`/api/audio`、`/api/zoom?v=`、`/api/exposure?v=`、`/api/quality?v=`、`/api/fps?v=`、`/api/bitrate?v=`、`/api/gop?v=`、`/api/awb?v=`、`/api/af?v=`、`/api/focus?x=&y=`、`/api/feedback?fps=`

---

## 构建

本机工具链见 `D:\HarmonyOS\Workspace\env.ps1`：

```powershell
. D:\HarmonyOS\Workspace\env.ps1
python D:\HarmonyOS\Workspace\build_project.py D:\HarmonyOS\Workspace\harmony-cam-viewer
```

产物目录：`entry/build/default/outputs/default/`
- `entry-default-signed.hap`（已签名，可装机）
- `entry-default-unsigned.hap`（未签名）

命令行工具链为 HarmonyOS 6 / API 22（`D:\HarmonyOS\command-line-tools`），DevEco Studio 26.0.0 自带 API 26 SDK（`D:\HarmonyOS\DevEcoStudio\sdk`），两者并存；本项目按 API 22 编译。

### 签名与真机安装

`build-profile.json5` 已写入自动签名配置（debugKey）。真机在线时一键装机：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "D:\HarmonyOS\Workspace\install_only.ps1"
```

该脚本检查 signed HAP、挑选真机 target、`hdc install -r` 后拉起 App。若需连构建带装机，用 `signed_build_install.ps1`。

无线调试（类比 adb）：
```powershell
# USB 连接时开启设备 5555 端口
hdc tmode port 5555
# 之后可拔线，走 WiFi
hdc tconn <设备IP>:5555
```

---

## 已知限制

- **原生 RTSP / WebRTC 播放器未做**：HarmonyOS 无 Media3/ExoPlayer、无官方 libwebrtc，移植成本过高。低延迟场景用浏览器访问推流端 WebRTC 页面，或走本项目 Web 同源 fMP4。
- **录像仅 http 明文**：TCPSocket 不带 TLS，https 反代场景录像不可用（提示不支持）。
- **FIT/ZOOM 比例切换**：原生层与 Web 画面层的渲染比例同步尚有局限，默认铺满。
- 编译仍有 deprecated API 警告（`back` 等），不影响构建与运行。

---

## 目录

| 路径 | 说明 |
|---|---|
| `entry/src/main/ets/pages/Connect.ets` | 连接页（地址/密码/最近设备） |
| `entry/src/main/ets/pages/Watch.ets` | 播放页（原生 UI + Web 画面管道） |
| `entry/src/main/ets/components/ControlPanel.ets` | 4 Tab 浮层菜单（设备/画面/地址/账户） |
| `entry/src/main/ets/model/CamApi.ets` | HTTP 客户端 + 状态模型 + 遥控接口 |
| `entry/src/main/ets/model/DeviceStore.ets` | 最近设备（AES-GCM 加密） |
| `entry/src/main/ets/model/SnapshotUtil.ets` | 快照存相册 |
| `entry/src/main/ets/model/Recorder.ets` | fMP4 录像存相册 |
| `entry/src/main/ets/model/ClipboardUtil.ets` | 地址拼装与复制 |
| `entry/src/main/ets/model/ClientStore.ets` | 本地偏好（记住密码等） |
| `entry/src/main/ets/common/` | 常量、日志 |
