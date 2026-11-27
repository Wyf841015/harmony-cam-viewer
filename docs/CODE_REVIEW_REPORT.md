# 云眸 · 全面代码审查报告

> 审查日期：2026-11-26　范围：ArkTS 13,403 行 + C++ Native 层（不含 third_party）
> 依据：`docs/CODE_REVIEW_STANDARD.md`。聚焦安全与性能，兼顾正确性与生命周期。
> 标注说明：🔴 阻断（修完才能合并）／🟡 建议（应修或记录理由）／💭 细节。

## 总体评价

工程质量高于"参差不齐"的平均线：录像链路的异步背压与写后读回、Native 播放的代次（generation）机制、DNS rebinding 防护、AES-GCM 加密存储都体现了扎实的工程判断，注释也在解释"为什么"而非"做什么"。问题集中在**公网暴露面**——项目已从"局域网工具"演进为"可公网远程访问"，但鉴权与传输安全仍停留在局域网假设，这是本轮最需要补齐的一层。

---

## 🔴 阻断级（必须修复）

### 1. TLS 完全不校验证书——公网中间人可截流
`cpp/tls_support.cpp:121`：`mbedtls_ssl_conf_authmode(&c->conf, MBEDTLS_SSL_VERIFY_NONE)`
- **为什么**：观看端 `Watch.ets:341` 根据用户粘贴的 `https://` 地址开启 TLS。VERIFY_NONE 下攻击者用自签证书即可冒充服务器，截获完整视频流、Cookie 与登录密码；`mbedtls_ssl_set_hostname` 在此模式下不起校验作用。局域网可接受，公网不可接受。
- **建议**：默认 `MBEDTLS_SSL_VERIFY_REQUIRED` + 受信任 CA；自签/中转场景改为"用户显式导入证书并 pinning"，而不是全局关闭校验。至少在检测到公网地址时强制校验。

### 2. token 由 6 位密码确定性派生，可离线爆破
`ets/model/MjpegServer.ets:215-225`：`token = 'cs' + FNV1a(pwd).toString(36) + 'x'`
- **为什么**：密码仅 6 位数字（10⁶ 组合，见 `:1186`），FNV-1a 是公开非加密哈希。攻击者拿到任意一条含 `?token=` 的观看链接（`:859`），即可在本地枚举 100 万个密码，几分钟内还原出密码，进而登录获得改密码、改配置、拉流的全部权限。24 小时有效的 token（`:862`）放大了危害。
- **建议**：token 改用密码学随机源（`cryptoFramework.createRandom()` ≥16 字节），与密码内容解耦；密码提高到 ≥8 位混合字符并加尝试次数限制。

### 3. 重置密码使用 `Math.random()`
`ets/model/MjpegServer.ets:1186`：`pwd += Math.floor(Math.random() * 10)`
- **为什么**：`Math.random()` 是非密码学 PRNG，状态可被推断；配合 6 位数字空间，公网下可被预测或爆破。
- **建议**：改用 `cryptoFramework.createRandom().generateRandomSync()` 取模，或直接用随机 token 当临时密码。

### 4. `/api/clients` 未鉴权泄露连接信息
`ets/model/MjpegServer.ets:1018-1023`：位于 `if (!authed)`（`:1028`）之前，任何人可读取 `connections()` 返回的全部 `ConnEntry`（客户端 IP、连接时间等）。
- **建议**：移到鉴权门之后；若登录页确实需要，改为只返回 `count` 不含明细。

### 5. Native 解析外部数据存在越界读崩溃点
`cpp/mp4_demuxer.cpp:525` 起：`uint8_t ver = trun[0]`、`rd32(trun + 4)` 在校验 `trunLen` 长度**之前**读取；`cpp/sps_parser.cpp:22-23`：`1u << zeros` 当 `zeros == 32` 是未定义行为。
- **为什么**：两者解析的都是远端视频流字节，构造一个短 `trun` box 或畸形 SPS 即可触发越界读 / UB，导致播放进程崩溃（拒绝服务）。
- **建议**：读 `trun` 字段前先 `if (trunLen < 8) return;`；`ue()` 中 `zeros >= 31` 时用 64 位或饱和处理。

### 6. AAC 帧长除零风险
`cpp/audio_encoder.cpp:125`：`impl_->pcm.size() / impl_->frameBytes`，`frameBytes` 在 `:122` 由传入 `sampleRate` 计算；`encoder_bridge.cpp:239` 的 `napi_get_value_int32` 未检查返回值与范围，`sampleRate=0` 时 `frameBytes=0` → 除零崩溃。
- **建议**：NAPI 入口校验 `sampleRate ∈ [8000, 192000]` 且 `channels ∈ {1,2}`；`frameBytes` 计算后断言 >0。

### 7. thread-safe function 生命周期竞态
`cpp/encoder_bridge.cpp:28-30` 声明了 `std::mutex mutex`，但 `:78-81`、`:224` 的 `napi_call_threadsafe_function` / `:138-140` 的 `release` 路径未见同一把锁保护。
- **为什么**：编码回调线程与 JS 线程并发 release/call 时，可能出现 use-after-free。
- **建议**：用同一 mutex 包住 `tsfn` 的空判断、call 与 release，或改用引用计数 / `napi_tsfn_release` 回调同步。

---

## 🟡 建议级（应修或记录理由）

1. **密码出现在 URL query**：`CamApi.ets:172` 的 `POST /api/login?pwd=xxx` 会把密码写进代理/访问日志。改用请求体传参。
2. **token 走查询参数**：`MjpegServer.ets:859,1305` 的 `?token=` 虽经 302 换 Cookie（设计上有考虑），但首次请求已进历史/Referer。建议一次性 token。
3. **Cookie 缺 Secure 且 24h 有效**：`:862,900` 的 `Set-Cookie` 无 `Secure`，公网明文 HTTP 下可被嗅探；建议缩短 Max-Age 并加 `Secure`（https 时）。
4. **日志泄露完整 URL / host**：`Recorder.ets:162`（`开始录像 -> url`）、`DeviceStore.ets:210,280`。若 url 含 `?token=`，token 会落日志。建议统一脱敏。
5. **看门狗 setTimeout 未保存引用**：`Watch.ets:205,655,852` 的 `setTimeout(..., 320)` 未存句柄，`aboutToDisappear`（`:213`）无法清理，页面销毁后可能操作已释放的 XComponent 控制器。
6. **凭据文件未纳入 gitignore**：`samples/ck_rec.txt`（cookie 产物）未忽略，虽未入库但有误提交风险；补进 `.gitignore`。
7. **NAPI 端口无范围校验**：`napi_bridge.cpp:40,67,94` 的 port 可能为负数或 >65535，建议校验 `[1,65535]` 并检查 `napi_get_value_int32` 返回值。
8. **录像单段 512MB 上限偏大**：`Recorder.ets:134`，2Mbps 约 35 分钟；超长录像会被截断。建议分片或明确提示上限。

---

## 💭 细节

- `MjpegServer.ets:218` 注释仍写"FNV-1a 32 位，局域网够用"——与当前公网定位矛盾，建议同步更新注释与实现。
- `MjpegServer.ets:1026` 注释"局域网里任何人 POST"为历史事实描述，非用户可见文案，可保留但建议标注时态。

---

## 做得好的地方（值得保持）

- **SecretStore**：AES-256-GCM + 每次随机 IV + 旧明文自动迁移，加密与混淆边界说明清晰。
- **鉴权集中**：相机控制 API 统一放在 `if (!authed)` 之后，没有散落的鉴权判断。
- **DNS rebinding 防护**：`hostRejected()` 只针对"回环免认证"路径，避免过度拦截合法 DDNS/反代，权衡说明到位。
- **录像数据完整性**：`flushPending()` 先于 `closeFile()`；`Mp4DurationPatcher` 写后读回验证，不信任内存视图。
- **Native 代次机制**：`httpGen_/mjpegGen_` + "先摘 fd 再由线程关闭"的注释，正确规避了旧线程误关新 fd 的竞态。
- **异常隔离**：`napi_bridge.cpp` 所有入口都有 `try/catch`，C++ 异常不会穿越 NAPI 边界导致进程 terminate。
- **RTP 解包边界**：`rtp_depacketizer.cpp` 对 padding、扩展头、FU-A 分片都有长度校验。

---

## 修复优先级建议

1. **第一批（发布阻断）**：#1 TLS 校验、#2 token 随机化、#3 随机密码、#4 鉴权遗漏、#5 Native 越界、#6 除零。
2. **第二批（1 个迭代内）**：🟡 全部 8 项，重点是 URL 密码、Cookie 属性、定时器清理。
3. **第三批**：💭 与文档同步；把本轮缺陷回填到 `CODE_REVIEW_STANDARD.md` 清单，防止再次引入。
