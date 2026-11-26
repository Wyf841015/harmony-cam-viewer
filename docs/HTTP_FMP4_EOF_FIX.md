# HTTP 完整流 `/stream.mp4` 播放异常 —— 根因与修复

## 一、现象

鸿蒙客户端选「HTTP 完整流」连接后：画面闪一下（或直接黑屏），AVPlayer 日志：

```
state=initialized
state=prepared  prepared: video=1280x720 dur=-1
state=completed  completed: cur=-1 dur=-1     ← prepared 后约 0.12 秒
```

界面停在最后一帧，顶栏显示「已暂停」。

## 二、`dur=-1` 不是原因，是结果

`dur=-1` 只说明「AVPlayer 拿到的 moov 里没有可用时长」。它出现的前提是：  
**这条连接只收到了初始化段（moov），一个媒体分片都没收到。**

客户端用独立 HTTP 连接做的网络层探针给出了决定性证据：

| 连接               |   | 5 秒内收到        | 分片数     | 服务端是否关连接                |
| ---------------- | - | ------------- | ------- | ----------------------- |
| 第 1 次（服务端处于空闲停摄） |   | **1114 字节**   | **1**   | **是（serverClosed=yes）** |
| 第 2 次（服务端已唤醒）    |   | **233944 字节** | **117** | 否                       |

1114 字节 ≈ 1280×720 的 moov 大小。即：**服务端发完初始化段就关闭了连接**，  
AVPlayer 收到 EOF 自然进 `completed`。这与 `dur=-1`、与缓冲参数、与网络质量都无关。

## 三、服务端为什么会「发完 initSeg 就关连接」

`MjpegServer.kt` 的 fMP4 处理段（本地参考代码约 1482 / 1577 行）：

```kotlin
val myGen = streamGeneration        // ← 在 enableH264 之前取
try {
    controller.enableH264(true)     // ← 从空闲停摄唤醒会重建编码器 → streamGeneration++
    ... 等 spsPps、建 muxer、发 initSeg ...
    while (running.get() && ...) {
        if (myGen != streamGeneration) { break }   // ← 第一轮就命中，立刻收尾
```

观看端连上时服务端往往处于空闲停摄（`/api/state` 里 `ready:false, paused:true`）。  
`enableH264(true)` 把它唤醒，唤醒过程重建编码器 → `streamGeneration++`，  
而这条连接在唤醒**之前**就取了 `myGen`，于是进入循环第一轮就判定「编码器已重建」→ break → 关连接。

客户端侧的 `frameSeq` 也印证了：连接建立后 1 秒服务端就 `ready:true`、帧号持续增长  
（2420→2521），说明相机和编码器都在正常工作 —— 只是那条 HTTP 连接已经被自己踢掉了。

**修复：`myGen` 必须在编码器就绪、initSeg 写完、即将进入发流循环之前才取。**

```kotlin
    controller.enableH264(true)
    ... 等 spsPps ...
    val initSeg = muxer.buildInitSegmentOrNull() ?: return
    out.write(200 头); out.write(initSeg); out.flush()

    // ← 移到这里：此时唤醒/重建已完成，gen 才是本连接的真实基线
    val myGen = streamGeneration
    while (running.get() && !Thread.currentThread().isInterrupted) {
        if (myGen != streamGeneration) { break }
```

## 四、第二层问题：AVPlayer 把直播流当「有限时长文件」

即使连接正常，AVPlayer 仍会按「已收到的内容」推算时长（实测 `dur=3106/3224/3364`），  
播放位置到达这个推算值就冻结（日志 `stall: cur=3364 dur=3364 atEof=yes`），  
等下一段数据才继续。安卓 ExoPlayer 不这样，它会随分片延长时长。

`mvhd.duration = 0` 是 fMP4 的规范写法，ExoPlayer 认；鸿蒙 AVPlayer 不认，  
`mehd`（fragment_duration）AVPlayer 同样不读。IPTV 通行的做法是**给一个足够大的有限时长**：

`Fmp4Muxer.kt`（本地参考代码 170~~186 / 191~~196 / 211~~217 / 329~~335 行）：

```kotlin
private const val LIVE_DURATION_MS = 6 * 60 * 60 * 1000   // 6 小时

// mvhd（timescale = MOVIE_TIMESCALE = 1000）
mvhd.putInt(LIVE_DURATION_MS)          // 原来是 0

// tkhd（单位同 mvhd，movie timescale）
tkhd.putInt(LIVE_DURATION_MS)          // 原来是 0

// 视频 mdhd（timescale = fps * 1000）：6h = fps*1000*21600
mdhd.putInt(fps * 1000 * 6 * 3600)     // 原来是 0

// 音频 mdhd（timescale = audioSampleRate）
aMdhd.putInt(audioSampleRate * 6 * 3600)   // 原来是 0
```

注意保持 32 位不溢出：

- 视频 `fps=60` → 60000 × 21600 = 1.296e9 < 2.1e9 ✓
- 音频 `16000` → 3.456e8 ✓

`mehd` 保留无害（ExoPlayer/MSE 不读它）。

## 五、验收标准

服务端重新安装后，鸿蒙客户端连「HTTP 完整流」应满足：

1. 首次连接不再出现 `dur=-1` + 立即 `completed`，而是 `dur≈21600000`；
2. 连续播放 60 秒无 `completed`、无 `stall ... atEof=yes`；
3. 客户端网络探针（若临时打开）显示 `serverClosed=no`、字节数持续增长；
4. 安卓端 / 浏览器 MSE 播放行为无回归。

## 六、客户端侧已做的兜底（无需服务端配合也能看）

- **EOF 自动重连**：`completed` 或播放位置触到认知 EOF 后，250ms 起退避重连（`reset → setMediaSource`，不重建 surface）；
- 实测效果：首次连接失败后自动重连能拿到 4K 真流，连续播放约 21 秒、重连约 4 秒；
- 服务端按第三节修好后，首次连接即可成功；按第四节改完后，周期性冻结应完全消失。

## 七、最终方案：HTTP 流改走 native 自解封装（已落地）

前六节是「让 AVPlayer 能忍这条流」，属于治标——AVPlayer 是黑盒，`mvhd.duration`  
不认、`mehd` 不读，服务端以后任何一次封装方式变化都可能再次踩坑。所以这一版把  
HTTP 完整流整个从 AVPlayer 手里拿走，迁到已有的 native 管线：

```
/stream.mp4 → tls_support(TCP+TLS) → 解 chunked → mp4_demuxer(fMP4)
            → H.264 NAL → VideoDecoder(OH_AVCodec 硬解) → OHNativeWindow 直渲
            → mp4a sample → AudioPlayer(OH_AudioCodec + OHAudio)
```

`entry/src/main/cpp/mp4_demuxer.{h,cpp}` 是新增的 fMP4 解封装器（约 700 行）：

| 能力      | 说明                                                                                     |
| ------- | -------------------------------------------------------------------------------------- |
| moov 解析 | `mvhd/trak/tkhd/mdhd/hdlr/stsd`；H.264 取 `avc1/avc3` → `avcC` 里的 SPS/PPS 和 `lengthSize` |
| audio 轨 | `mp4a` → `esds` → `DecoderSpecificInfo`（ASC），喂给现成的 `AudioPlayer`                       |
| 分片解析    | `moof/mfhd/traf/tfhd/tfdt/trun`，支持 `data_offset` 缺失（以 mdat payload 起点为游标）              |
| 时间戳     | `tfdt.baseMediaDecodeTime` 重置 DTS，`trun` 内逐 sample 累加 duration，加 `cts` 得 PTS           |
| 音视频交织   | 按 traf 顺序排队，非目标轨只推进游标不发数据                                                              |
| 流式      | 边收边解，够一个 sample 就投一帧，不等整段 mdat                                                         |
| 容错      | box 头非法时向后 resync；单 box >64MB 判定解析跑飞                                                   |

客户端开关在 `Watch.ets` 顶部 `const NATIVE_HTTP: boolean = true`，改成 `false` 可  
整条回退到 AVPlayer（`Fmp4Player.ets` 保留未删）。

### 7.1 踩到的坑：多开一条 RTSP 音频会让服务端槽位耗尽

第一版为省事，音频沿用 MJPEG 的做法——并行开一条 RTSP 会话只取 track1。结果画面  
每隔 15~60 秒黑一次，日志显示：

```
20:00:17 StartHttp
20:00:38 http chunked error → http loop ended → player stopped → startPlayback（页面重连）
20:01:30 http chunked error → ...
```

同期 `/api/state` 轮询出现 15~60 秒空白，返回体里 `clients` 在 1↔3 之间跳。  
原因是 HTTP 视频 + RTSP 音频 + 状态轮询三个长连接把手机端 HTTP 线程池占满，  
`/api/state` 排不上队 → 页面判定「离线」→ `scheduleReconnect` → `reloadVideo`。

**改法：音频也从 fMP4 的 mp4a 轨解**，只占一个连接（和 AVPlayer 一致）。  
实测 `clients` 稳定为 2（视频 + 状态），不再周期性断开。

### 7.2 实测结果（1280×720 / 8fps / 300kbps 源）

```
20:07:09 http fmp4 start
20:07:10 audio trak=2 16000Hz 1ch ts=16000 asc=2
20:07:10 moov: track=1 1280x720 ts=30000 lenSize=4 sps=16 pps=4 audio=1
20:07:10 decoder ready mjpeg=0 1280x720
20:07:10 HTTP 音频管线已启动 16000Hz 1ch asc=2
20:07:26 chunks=500  samples=135
20:07:58 chunks=1500 samples=398
20:08:45 chunks=3000 samples=792
20:09:14 chunks=4000 samples=1038
```

- 连续 2 分钟以上**零断开、零重载**（旧实现每 20~50 秒一次）；
- 起播到首帧 < 1 秒（AVPlayer 需要等 `preferredBufferDurationForPlaying`）；
- 没有 21 秒冻结（时长由 `tfdt` 自己累加，不存在「认知 EOF」）；
- 分片断流后由 `httpLoop` 内层重连（200ms→800ms 退避），同分辨率时复用现有  
  解码器，只有 SPS/PPS 真的变了才重建，画面不会黑一下。

### 7.3 遗留

- HEVC（`hvc1/hev1`）的 fMP4 暂不支持，会打日志提示。服务端当前只出 H.264。
- 服务端若某天不再给 fMP4 音轨，会无声（不再自动回退到 RTSP 音频，避免重新  
  引入槽位问题）。
