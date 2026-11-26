# CamStream 从 API 12 升级到 API 26 可行性评估

> 评估日期：2026-11-26　｜　评估对象：`harmony-cam-server-handoff-20261125/project`（bundleName `com.hermes.camviewer`）
> 结论先行：**技术可行，中等风险**。真正的工作量不在业务代码，而在「工具链升级 + 两个 native 预编译产物/三方库的兼容性 + API 26 真机验证条件」。

---

## 0. 先纠正一个认知：项目其实不是"跑在 API 12 上"

评估前必须先厘清三个版本字段的实际取值，否则会高估工作量：

| 字段 | 项目当前值 | 含义 | 升级动作 |
|---|---|---|---|
| `compatibleSdkVersion` | `5.0.0(12)` | 最低可安装版本 | **保持不变**，继续兼容旧设备 |
| `targetSdkVersion` | **未显式配置** | 运行时按哪个版本的行为对待应用 | 跟随工具链；升级后自动变 26 |
| `compileSdkVersion` | **未显式配置** | 编译时能用哪些 API | 跟随工具链；升级后自动变 26 |
| 本机命令行工具 | 6.0.2.650 / **SDK = API 22 Release** | 实际编译用的 SDK | 需升到 DevEco/命令行工具 26 |

**关键结论**：因为工程没有显式写 `target`/`compile`，用本机 API 22 工具链编译时，实际是「**compile=22、target=22、compatible=12**」在跑。
所以这次升级的实质是：**把 compile/target 从 22 提到 26，compatible 继续留在 12**（约束 `compile ≥ target ≥ compatible` 依然满足）。
业务侧的"12"只是兼容底线，不需要动——这也是官方明确推荐的升级姿势。

### API 26 背景（已核实）
- HarmonyOS 7 = API 26.0.0，2026-06-12 HDC 发布 Beta1，**2026-08-29 正式 Release**（SDK 26.0.0.105，DevEco Studio 26.0.0）。
- 官方公告：**2027-01-01 起**，应用市场将针对目标 SDK 版本偏低的应用给出升级建议提示——不是强制，但有时间窗口压力。
- 存量设备占比：升级公告时 API 24 约 84.93%、API 26 约 4.65%（API 26 设备仍少，这也是"compatible 保持 12"的现实理由）。

---

## 1. 项目 API 使用面盘点（升级影响范围）

### 1.1 ArkTS 层：`@kit.*` 导入（14 个 Kit）
`AbilityKit`、`ArkUI`、`ArkData`、`ArkTS`、`BasicServicesKit`、`PerformanceAnalysisKit`、
`NetworkKit`、`ImageKit`、`MediaLibraryKit`、`CoreFileKit`、`CameraKit`、`AudioKit`、`CryptoArchitectureKit`、
`@ohos.multimedia.media`（**旧式接口，非 `@kit` 化**）、三方 `@ohos/webrtc`。

其中与"行为变更"最相关的敏感 Kit：**CameraKit / AudioKit / NetworkKit（socket+mdns+http） / AbilityKit（生命周期、后台） / ArkUI**。
`@ohos.multimedia.media` 是 API 8 时代的老接口，API 26 下大概率仍可用但已非推荐路径，属于"能编译、建议迁移"项。

### 1.2 Native 层：两个 `.so`，重度依赖 C API
| so | 源文件 | 关键 C API |
|---|---|---|
| `camstream_player` | native_player / video_decoder / audio_player / rtsp_client / rtp_depacketizer / mp4_demuxer / tls_support … | AVCodec（`native_avcodec_*`、`native_avformat`、`native_avbuffer`）、OHAudio（`native_audiorenderer`、`native_audiostreambuilder`）、NativeWindow、`OH_NativeWindow_GetSurfaceId`、NAPI、hilog |
| `camstream_encoder` | h264_encoder / audio_encoder / encoder_bridge | AVCodec Video/Audio Encoder、`OH_NativeWindow_GetSurfaceId`、NAPI |

链接系统库：`libace_napi.z.so`、`libhilog_ndk.z.so`、`libnative_media_codecbase/core/vdec/venc/acodec.so`、`libohaudio.so`、`libnative_window.so`。
另自带 **mbedtls 静态库**（纯 C，无平台 API 依赖，跨版本风险低）。

> 注意：`h264_encoder.cpp` 里已按 API 12+ 签名用了 `OH_NativeWindow_GetSurfaceId`，并注明 `FreeInputBuffer` 已废弃——说明 native 层已做过一轮较新的适配，不是远古 API。

### 1.3 三方库（最大不确定性来源）
`@ohos/webrtc@1.0.2`：
- 元数据：`compatibleSdkVersion=12`、`compatibleSdkType=OpenHarmony`、`stage=beta1`；
- 依赖 `libohos_webrtc.so`（**预编译 native 产物**）——这是风险点：预编译 `.so` 的构建 SDK 与 API 26 runtime 是否匹配，只能实测；
- 积极信号：该库 v1.0.2 更新日志明确写了"修复 **API 7.0.0 下相机采集器崩溃 #99**"，说明维护方已经在适配 7.0.0/API 26 这一档。

---

## 2. 风险分级

| 等级 | 项 | 说明与应对 |
|---|---|---|
| 🔴 高 | 工具链缺口 | 本机只有 API 22 命令行工具，需下载安装 DevEco Studio 26 + **同版本命令行工具**（CI 与 IDE 必须同源，官方明确要求）。属于环境准备，不是代码问题。 |
| 🔴 高 | `@ohos/webrtc` 预编译 `.so` | 预编译产物的构建 SDK 未知；需在 API 26 真机实测 WebRTC 收流/渲染。若失败：优先查库新版本 / 联系维护方，**不要在业务层打补丁**。该项目 WebRTC 只是可选用途，最坏情况可先降级/剥离该路径。 |
| 🟠 中高 | native C API 行为变更 | AVCodec / OHAudio / NativeWindow 在 20→26 间可能有 buffer 机制、参数、错误码变化。**编译通过 ≠ 运行正确**：重点回归 H.264 硬编、AAC 编码、播放器解码出画出声。用 `API Change Assistant` 扫 C API。 |
| 🟠 中 | 权限模型 / 后台策略 | 项目用了 CAMERA/MICROPHONE/INTERNET/GET_NETWORK_INFO/WRITE_IMAGEVIDEO 等，且有后台推流、长连接 socket。API 26 权限向场景化契约演进，后台行为可能变更。需实测后台推流是否被限制。 |
| 🟡 中低 | ArkUI / 旧 media 接口 | ArkUI 有部分类型/Symbol 参数调整（多为可编译小改）；`@ohos.multimedia.media` 建议迁移到 `@kit.MediaKit`（可放到升级之后做）。 |
| 🟢 低 | 业务 ArkTS 逻辑 | fMP4 封包、MSE、HTTP/FMP4/JPEG 服务、socket 长连接、控制 API 等——用的都是稳定系统 API，跨版本兼容好，预计零改动。 |
| 🟢 低 | 自带 mbedtls 静态库 | 纯 C 第三方库，不依赖鸿蒙 API，随源码一起编，无兼容问题。 |

---

## 3. 建议的迁移路线（分阶段，每阶段可独立回退）

**阶段 0｜环境准备（前置，不可跳过）**
1. 安装 DevEco Studio 26.0.0 Release；
2. 同步安装 **命令行工具 26**（否则 CI/命令行编译出的包与 IDE 不一致）；
3. 备份当前 `project/`（建议另存 `project-api22-baseline/`）与现有 signed HAP，保证可回退。

**阶段 1｜最小改动编译通过（目标：不动业务逻辑）**
1. `build-profile.json5` 保持 `compatibleSdkVersion: "5.0.0(12)"`，**不需要**手动加 `target`/`compile`（未显式配置会自动跟随工具链到 26；若要显式写，则写 `"26.0.0"`）；
2. `oh-package.json5` 的 `modelVersion: "5.0.0"` 视新工具模板要求调整（通常无需改）；
3. 跑 `hvigorw assembleHap`，收集所有编译错误并逐个修复（预计多为 ArkTS 类型/废弃 API 小改）。
   - ✅ 验收：`BUILD SUCCESSFUL`，产出 signed HAP。

**阶段 2｜静态扫描与行为变更适配**
1. DevEco `Tools > API Change Assistant`，选中 API 22→26 范围，扫描 **ArkTS API + C API**，按提示逐条核对；
2. 官方变更清单核对重点：权限模型、Ability 生命周期、后台策略、ArkUI 行为变更；
3. 用 `hmos-dependency-scanner` 扫三方依赖兼容范围。
   - ✅ 验收：变更清单逐条有结论（适配 / 无需处理 / 暂缓并说明）。

**阶段 3｜真机回归（决定成败）**
1. **API 26 真机**：跑主流程 —— 启动/权限弹窗 → 服务端推流 → H.264 硬编 → AAC 音频 → fMP4/MJPEG/裸 H.264 → 播放页出画出声 → 后台推流 → WebRTC（若用）；
2. **旧设备（API ≤22）**：验证 compatible=12 的兼容承诺没破，安装与主流程正常；
3. 若无 API 26 真机：用 AppGallery Connect 云调试覆盖多版本。
   - ✅ 验收：新旧设备主流程全通过、无崩溃、无行为异常。

**阶段 4｜收尾（可选，非升级必需）**
- 把 `@ohos.multimedia.media` 迁移到 `@kit.MediaKit`；
- 清理 `@SuppressDeprecation` 临时屏蔽；
- 更新 `DELIVERY.md` 记录升级过程与结论。

---

## 4. 可行性结论

**可行，中等风险，建议做，但按阶段推进、每阶段可回退。**

- **为什么可行**：官方有成熟升级路径；业务代码用的都是稳定 API；native 层已做过 API 12+ 适配；三方库维护方已在处理 API 7.0.0 兼容；compatible 保持 12 不会丢旧设备。
- **为什么是中等而非低风险**：三个"编译通过发现不了"的坑——① `@ohos/webrtc` 预编译 `.so` 的 runtime 兼容；② AVCodec/OHAudio 的行为变更（出画出声是否正常）；③ 权限/后台策略变更（后台推流是否被限制）。这三项**必须有 API 26 真机才能定论**。
- **主要成本**：工具链下载安装 + 一轮完整的新旧设备真机回归。业务代码改动量预计很小。
- **时间窗口**：官方 2027-01-01 起会给低目标 SDK 应用加升级建议提示，现在做正当时，不必赶工但也不宜久拖。

### 前置确认（开始动手前需要你拍板的 3 件事）
1. **目标**：是想"完成一次干净可上架的 API 26 适配"，还是只想"先验证项目能否在 API 26 上跑起来"？前者走完整 4 阶段，后者可只做阶段 0–3 的最小集。
2. **API 26 真机**：手头有没有运行 HarmonyOS 7 / API 26 的设备？没有的话需要走云调试，这会显著影响验证方式。
3. **WebRTC 路径**：项目里 `@ohos/webrtc` 是否仍在用/是否必须保留？如果可以舍弃，能直接消除最高风险项之一。

---

## 5. 附：官方参考
- 升级适配指导：https://developer.huawei.com/consumer/cn/doc/harmonyos-releases/upgrade-adaptation-V14
- 快速适配 API 26 全指南：https://developer.huawei.com/consumer/cn/forum/topic/0208227805407896221
- API 26 行为变更汇总 / 应用兼容性说明：开发者联盟文档中心检索 "changelogs-overview" / "app-compatibility"
- 三方库兼容排查：https://harmonyosdev.csdn.net/6afb28a7e5f4ca4eff91d559.html

> 说明：本评估中标注为"需实测/预计"的判断，均基于代码静态盘点与官方文档核对，未在本机做 API 26 实际编译（本机当前只有 API 22 工具链）。真实工作量以阶段 1 编译结果为准。
