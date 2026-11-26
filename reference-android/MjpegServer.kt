package com.hermes.camstream

import android.util.Log
import java.io.BufferedOutputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URLDecoder
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/**
 * 把 Service 侧的摄像头操作暴露给 HTTP 层。
 * 用接口而不是直接引用 CameraService，避免 MjpegServer 知道 Service 内部细节。
 */
interface CameraController {
    /** 切换前后摄像头，返回是否接受 */
    fun switchCamera(): Boolean

    /** 设置分辨率，返回是否接受 */
    fun setResolution(width: Int, height: Int): Boolean

    /** 轮换到下一个分辨率，返回是否接受 */
    fun cycleResolution(): Boolean

    /** 当前是否允许操作（服务已绑定摄像头） */
    fun isReady(): Boolean

    /** 当前 RTSP 会话数。RTSP 客户端不产生 HTTP 请求，得单独问 */
    /** 开关 8554 原生 RTSP */
    fun setRtspEnabled(on: Boolean): Boolean
    /** 开关 8080 上的 RTSP-over-HTTP 隧道 */
    fun setRtspTunnelEnabled(on: Boolean): Boolean
    /** 当前活跃隧道数 */
    fun rtspTunnelClientCount(): Int

    fun rtspClientCount(): Int

    /** 曝光补偿（亮度）：index 是 Camera2 的档位索引 */
    fun setExposure(index: Int): Boolean

    /** 数码变焦倍率 */
    fun setZoom(ratio: Float): Boolean

    /** 手电筒补光 */
    fun setTorch(on: Boolean): Boolean

    /** 画面镜像（前置用） */
    fun setMirror(on: Boolean): Boolean

    /** 手动开启/关闭视频流（关掉后摄像头停止，不再出帧） */
    fun setStreamEnabled(enabled: Boolean): Boolean

    /** JPEG 压缩质量 30..95 */
    fun setQuality(q: Int): Boolean

    /** 帧率上限（0 = 不限） */
    fun setFps(fps: Int): Boolean

    /** 强制摄像头固定帧率（0 = 不干预）。用于对抗暗光自动降帧 */
    fun setFixedFps(fps: Int): Boolean

    /** H.264 码率（bps） */
    fun setBitrate(bps: Int): Boolean

    /** 客户端上报的实际解码 fps，用于自适应码率（连续偏低自动降码率） */
    fun reportClientFps(fps: Float)

    /** 开关自适应码率（用户手动设码率会自动关闭）；返回当前是否开启 */
    fun setAdaptiveBitrate(on: Boolean)
    fun isAdaptiveBitrate(): Boolean

    /** H.264 关键帧间隔（秒） */
    fun setGop(seconds: Int): Boolean

    /** 白平衡模式（0 = 自动交给系统） */
    fun setAwb(mode: Int): Boolean

    /** 对焦模式（0 = 自动交给系统） */
    fun setAf(mode: Int): Boolean

    /** 手动 ISO / 快门（0 = 自动）。shutterUs 单位微秒 */
    fun setManual(iso: Int, shutterUs: Long): Boolean

    /** 夜景模式 */
    fun setNight(on: Boolean): Boolean

    /** 点击对焦，坐标是 0..1 的归一化值 */
    fun focusAt(nx: Float, ny: Float): Boolean

    /** 开关 H.264 编码，返回 SPS/PPS（没有则 null 表示还在等编码器就绪） */
    fun enableH264(on: Boolean): ByteArray?

    /** RTSP 分发段统计快照（encFps/kbps/qDepth/qMax/vDrop/aDrop），供 /api/state 上屏 */
    fun rtspStatsJson(): String = "{}"

    /** 订阅 H.264 NAL 输出，返回是否订阅成功（编码器没起来就是 false） */
    fun addH264Listener(l: (ByteArray, Boolean) -> Unit): Boolean

    fun removeH264Listener(l: (ByteArray, Boolean) -> Unit)
      /** WebRTC 通道开关（新增，独立通道） */
      fun setWebRtcEnabled(on: Boolean): Boolean
      fun webrtcEnabled(): Boolean
      /** WebRTC 信令：处理 offer 返回 answer；ICE 收发 */
      fun webrtcOffer(sdp: String): String?
      fun webrtcAddIce(sdp: String, mid: String, idx: Int): Boolean
      fun webrtcDrainIce(): String
      /** offer 端点用：factory 未就绪返回 503 而非笼统 500 */
      fun webrtcFactoryReady(): Boolean
      /** P1-8：增量 ICE，since<=0 兼容旧语义返回全量 */
      fun webrtcIceSince(since: Int): String
      /** P2-9：可配置 TURN 服务器 */
      fun webrtcConfigureTurn(spec: String): String
      fun webrtcCurrentTurn(): String

    /** 编码器是否已产出 SPS/PPS（可以开始推流） */
    fun isH264Ready(): Boolean

    /** 取当前编码器的 SPS/PPS，没就绪返回 null */
    fun getSpsPps(): ByteArray?

    /** 麦克风开关 */
    fun setAudioEnabled(on: Boolean): Boolean

    /** 取 AAC 的 AudioSpecificConfig（fMP4 的 esds 要用），没就绪返回 null */
    fun getAudioAsc(): ByteArray?

    /** 音频是否真的在采集（权限被拒时为 false） */
    fun isAudioRunning(): Boolean

    /** 注册 AAC 帧回调 */
    fun addAudioListener(l: (ByteArray, Boolean) -> Unit): Boolean

    /** 移除 AAC 帧回调 */
    fun removeAudioListener(l: (ByteArray, Boolean) -> Unit)

    /** 切换取帧引擎：true=Camera2 直连 RECORD 档位(支持真4K)，false=CameraX */
    fun setEngine(camera2: Boolean): Boolean

    /** 当前是否 Camera2 引擎 */
    fun isCamera2Engine(): Boolean
}

/**
 * 极简 HTTP 服务器 + 控制面板。
 *
 *   GET  /                     控制页面（视频 + 切换摄像头/分辨率）
 *   GET  /video                MJPEG 流（multipart/x-mixed-replace）
 *   GET  /snapshot.jpg         单帧快照
 *   GET  /api/state            JSON 状态（含摄像头/分辨率清单）
 *   POST /api/switch-camera    切换前后摄像头
 *   POST /api/cycle-resolution 轮换分辨率
 *   POST /api/resolution       ?w=1920&h=1080 指定分辨率
 *
 * 不用 NanoHTTPD / Ktor —— 手写 ServerSocket 两百行就够，
 * 少一个依赖就少一份构建时长和冲突可能。
 */
class MjpegServer(
    private val port: Int,
    private val onStop: () -> Unit,
    private val controller: CameraController,
    private val appContext: android.content.Context
) {

    companion object {
        private const val TAG = "MjpegServer"
        private const val BOUNDARY = "--hermesframe"
        private const val SOCKET_TIMEOUT_MS = 5000
        private const val MAX_BODY = 64 * 1024

        /** 同时处理的 HTTP 连接上限。每个连接吃一个线程，不设限就是白送的 DoS 面。
         *  32 路长流（/video /stream.mp4）会吃光连接槽，导致控制面板轮询和
         *  外网新连接全被拒（表现「页面打不开」）。提到 64 并给长流单独设上限。 */
        private const val MAX_CLIENTS = 64
        /** 长流（/video /stream.mp4 /stream.h264）上限，由 videoClientCount 精确计数。 */
        private const val MAX_STREAMS = 8

        /** 请求头上限：单行 8KB、总共 64 行 / 32KB */
        private const val MAX_HEADER_LINE = 8 * 1024
        private const val MAX_HEADERS = 64
        private const val MAX_HEADER_BYTES = 32 * 1024

        /** 请求行最大长度。正常请求行 < 8KB，超长说明是攻击或客户端 bug */
        private const val MAX_REQUEST_LINE = 8192
    }

    private var serverSocket: ServerSocket? = null
    private val running = AtomicBoolean(false)

    /*
     * 流版本号：编码器每重建一次（切分辨率/切镜头/改码率/GOP）就 +1。
     *
     * /stream.mp4 的长连接在建立时只取一次 spsPps 和尺寸，之后 Muxer 就固定了。
     * 编码器重建后新帧的 SPS 和分辨率都变了，旧连接却还在按旧参数打包 ——
     * 客户端拿到前后不一致的流，MSE 直接卡在缓冲、App 端花屏。
     * 这个版本号让每条连接自己发现「编码器换过了」，主动收尾，让客户端重连
     * 去拿新的初始化段（网页版有签名重连+看门狗，App 的 ExoPlayer 也会自己重连）。
     */
    @Volatile private var streamGeneration = 0

    /** CameraService 在编码器重建时调用 */
    fun onEncoderRecreated() {
        streamGeneration++
        Log.i(TAG, "编码器重建 → 流版本升到 $streamGeneration（旧连接将收尾，客户端会重连）")
    }

    /**
     * 原生 App 的主题偏好（ThemeManager 存在 camstream_ui / theme_dark）。
     * 控制台和登录页把它注入 html 的 data-theme，让亮色主题用户打开网页不刺眼。
     * 空串表示用户没显式设置过 —— 这时交给前端 prefers-color-scheme 兜底。
     */
    private val themeHtmlAttr: String
        get() = try {
            val p = appContext.getSharedPreferences("camstream_ui", android.content.Context.MODE_PRIVATE)
            if (p.contains("theme_dark")) {
                val mode = if (p.getBoolean("theme_dark", true)) "dark" else "light"
                " data-theme=\"" + mode + "\" data-native-theme=\"1\""
            } else " data-native-theme=\"0\""
        } catch (e: Exception) { " data-native-theme=\"0\"" }

    private val clientCount = java.util.concurrent.atomic.AtomicInteger(0)

    /**
     * 正在看 MJPEG 流（/video）的客户端数。
     *
     * 和 clientCount 不同：后者包含所有 HTTP 连接（包括控制面板每 1.5 秒
     * 一次的状态轮询、单帧快照请求）。空闲省电只认这个 —— 否则页面开着
     * 就永远不算空闲。
     */
    val videoClientCount = java.util.concurrent.atomic.AtomicInteger(0)

    fun start() {
        if (running.get()) {
            Log.w(TAG, "服务器已在运行")
            return
        }
        running.set(true)

        thread(name = "MjpegServer-Accept", isDaemon = true) {
            try {
                val ss = ServerSocket()
                ss.reuseAddress = true
                // 优先绑 IPv6 通配地址 "::"，这样同时接受 IPv6 和 IPv4
                // （双栈）。个别系统关掉了 v6-mapped-v4，那时再回退纯 IPv4。
                val bound = runCatching {
                    ss.bind(InetSocketAddress(java.net.InetAddress.getByName("::"), port))
                    true
                }.getOrElse {
                    Log.i(TAG, "IPv6 双栈绑定失败（${it.message}），回退 IPv4")
                    false
                }
                if (!bound) {
                    ss.bind(InetSocketAddress(port))
                }
                serverSocket = ss
                Log.i(
                    TAG,
                    "HTTP 服务已启动，端口 $port（" +
                            (if (bound) "IPv6 双栈" else "IPv4") + "）"
                )

                while (running.get()) {
                    val socket = try {
                        ss.accept()
                    } catch (e: Exception) {
                        if (running.get()) Log.w(TAG, "accept 异常: ${e.message}")
                        break
                    }
                    /* 连接数守护：每个连接一个线程，无上限时开一万个连接就能把进程打挂。
                       超限直接关掉，不 accept 进处理流程。 */
                    if (clientCount.get() >= MAX_CLIENTS) {
                        Log.w(TAG, "连接数已达上限 $MAX_CLIENTS，拒绝新连接")
                        runCatching { socket.close() }
                        continue
                    }
                    clientCount.incrementAndGet()
                    thread(name = "MjpegClient-${socket.port}", isDaemon = true) {
                        try {
                            handleClient(socket)
                        } catch (e: Exception) {
                            Log.w(TAG, "客户端处理异常: ${e.message}", e)
                        } finally {
                            clientCount.decrementAndGet()
                            runCatching { socket.close() }
                        }
                    }
                }
            } catch (e: Exception) {
                Log.e(TAG, "服务器启动失败: ${e.message}", e)
                running.set(false)
                onStop()
            }
        }
    }

    fun stop() {
        running.set(false)
        runCatching { serverSocket?.close() }
        serverSocket = null
        Log.i(TAG, "HTTP 服务已停止")
    }

    // ─────────────────────────── 请求处理 ───────────────────────────

    private fun handleClient(socket: Socket) {
        socket.soTimeout = SOCKET_TIMEOUT_MS
        val input = socket.getInputStream()
        val reader = input.bufferedReader()

        /*
         * 请求行不能用裸 readLine()。
         *
         * BufferedReader.readLine() 内部是无上限增长的 StringBuilder：对端发一行
         * 500MB 的「请求行」，在下面 MAX_HEADER_LINE 判断执行之前内存就已经爆了
         * → OutOfMemoryError → 整个进程被系统杀掉，推流全断。而这条路径在认证
         * 之前，未认证攻击者就能触发。
         * 这里先读前 MAX_REQUEST_LINE 个字符做判断，超长立刻拒绝。
         */
        val requestLine = readLineLimited(reader, MAX_REQUEST_LINE) ?: return
        if (requestLine.length >= MAX_REQUEST_LINE) {
            Log.w(TAG, "请求行超长（>=$MAX_REQUEST_LINE），断开连接")
            runCatching { sendJson(out = BufferedOutputStream(socket.getOutputStream()), 431, "{\"error\":\"request line too long\"}") }
            return
        }
        val parts = requestLine.split(' ')
        val method = parts.getOrNull(0) ?: "GET"
        val rawPath = parts.getOrNull(1) ?: "/"

        // 逐行读头，记下 Content-Length（POST body 要用）和 Cookie（认证要用）
        var contentLength = 0
        var hostHeader = ""
        // 收集全部头（RTSP 隧道要靠 x-sessioncookie / content-transfer-encoding）
        /*
         * 客户端身份。连接用户和历史记录功能要用：
         *   · IP 从 socket 拿 —— 绑的是 "::"，IPv6 客户端会带 ::ffff: 前缀，去掉
         *   · UA 从请求头拿，用来把「一长串 Mozilla/5.0...」归并成「Chrome · Windows」
         */
        val clientIp = run {
            // 用 inetAddress 而不是 remoteAddress：后者在本项目的 Kotlin 版本下
            // 合成属性解析不了（Unresolved reference: remoteAddress）
            val raw = socket.inetAddress?.hostAddress ?: ""
            when {
                raw.startsWith("::ffff:") -> raw.removePrefix("::ffff:")
                raw == "0:0:0:0:0:0:0:1" || raw == "::1" -> "127.0.0.1"
                raw.isEmpty() -> "未知"
                else -> raw
            }
        }
        val headers = mutableMapOf<String, String>()
        val cookies = mutableMapOf<String, String>()
        /* 头部解析要设上限，否则对端发一个 100MB 的单行 header、或者发一百万行 header
           就能把内存吃干净。真实客户端头部总量很少超过 8KB。 */
        var headerCount = 0
        var headerBytes = 0
        while (true) {
            val line = reader.readLine() ?: break
            if (line.isEmpty()) break
            headerCount++
            headerBytes += line.length
            if (headerCount > MAX_HEADERS || headerBytes > MAX_HEADER_BYTES || line.length > MAX_HEADER_LINE) {
                Log.w(TAG, "请求头超限（${headerCount} 行 / ${headerBytes} 字节），断开连接")
                return
            }
            // 统一收集（小写 key），后面隧道/认证都要用
            val colon = line.indexOf(':')
            if (colon > 0) {
                headers[line.substring(0, colon).trim().lowercase()] =
                    line.substring(colon + 1).trim()
            }
            if (line.startsWith("Host:", ignoreCase = true)) {
                hostHeader = line.substringAfter(':').trim()
            }
            if (line.startsWith("Content-Length:", ignoreCase = true)) {
                contentLength = line.substringAfter(':').trim().toIntOrNull() ?: 0
            }
            if (line.startsWith("Cookie:", ignoreCase = true)) {
                // Cookie: a=1; b=2; c=3
                line.substringAfter(':').split(';').forEach { seg ->
                    val k = seg.substringBefore('=', "").trim()
                    val v = seg.substringAfter('=', "").trim()
                    if (k.isNotEmpty()) cookies[k] = v
                }
            }
        }

        /*
         * POST body。
         *
         * 大部分 API 用 query 传参，body 只是读掉避免连接卡住；但 RTSP 隧道
         * （POST /rtsp）的 body 就是裸 RTSP 请求，必须原样保留下来转发给 8554。
         *
         * 这里已经用 BufferedReader 读了请求头，不能再对底层 InputStream 直接读
         * （reader 内部缓冲会把字节吃掉），所以继续用 reader 读 char，再通过
         * ISO-8859-1 转回字节 —— 它是 1:1 单字节映射，二进制不会失真。
         */
        var bodyBytes = ByteArray(0)
        if (contentLength > 0) {
            // Content-Length: -1 这种非法值会让 CharArray 抛 NegativeArraySizeException
            val buf = CharArray(contentLength.coerceIn(0, MAX_BODY))
            var read = 0
            while (read < buf.size) {
                val n = reader.read(buf, read, buf.size - read)
                if (n <= 0) break
                read += n
            }
            if (read > 0) {
                bodyBytes = String(buf, 0, read).toByteArray(Charsets.ISO_8859_1)
            }
        }

        val pathOnly = rawPath.substringBefore('?')
        val query = parseQuery(rawPath.substringAfter('?', ""))

        socket.soTimeout = 0 // 后续写流不设超时
        val out = BufferedOutputStream(socket.getOutputStream())

        /* 调试：每请求访问日志（高频，默认关闭）。
           日志要过滤凭据：/video?token=xxx 这种会把 token 明文写进 logcat，
           debug 包任何 adb logcat 都能读，崩溃上报也可能采集。 */
        // Log.d(TAG, "$method $pathOnly ${redactQuery(query)}")

        // ─────────── 认证 ───────────
        val cookieToken = cookies["camstream_token"]
        /* token 允许走 URL 参数，但只限媒体端点。
           <img src="/video"> / <video src="/stream.mp4"> 是浏览器自己发起的请求，
           JS 加不了 Authorization 头，只能靠 URL 带凭据。
           但 API 端点没有这个限制，走 Cookie 就够 —— 免得 token 出现在
           浏览器历史、Referer 头和各种代理日志里。 */
        val clientUa = headers["user-agent"] ?: ""

        /*
         * 真实客户端来源。
         *
         * 直连时 socket 地址就是客户端；但挂在反向代理（nginx / Caddy /
         * Cloudflare）后面时，socket 拿到的是代理自己的地址，所有访客都会
         * 显示成同一个 IP。这时真实 IP 在代理头里：
         *
         *   CF-Connecting-IP   Cloudflare 专用，优先级最高
         *   X-Real-IP          nginx proxy_set_header X-Real-IP 常见
         *   X-Forwarded-For    「client, proxy1, proxy2」，最左是真实客户端
         *
         * 注意这些头客户端自己也能伪造 —— 所以这里同时把「怎么来的」记下来
         * （直连 / 反向代理 / CDN），界面上标出来，用户看到「反向代理」就
         * 知道该 IP 是代理声明的、不一定可信。不因为一个头就改变别处的
         * 权限判断（本服务没有基于 IP 的白名单，所以没有越权风险）。
         */
        val origin = resolveOrigin(clientIp, headers)

        val mediaPath = pathOnly == "/video" || pathOnly == "/snapshot.jpg" ||
                pathOnly == "/stream.h264" || pathOnly == "/stream.mp4"
        val queryToken = if (mediaPath) query["token"] else null
        /* 本机回环免认证。
           App 自己的设置界面（MainActivity）调这些接口时走的就是 127.0.0.1，
           如果也要密码就没法自举了 —— 用户还没在浏览器登录过。
           局域网和外网访问 isLoopbackAddress 为 false，照旧要密码。 */
        val isLoopback = socket.inetAddress?.isLoopbackAddress == true
        val authed = isLoopback ||
                AuthManager.verifyToken(cookieToken) || AuthManager.verifyToken(queryToken)

        /*
         * Host 头校验 —— 防 DNS rebinding。
         *
         * 上面的 isLoopback 只看 TCP 源地址。攻击者页面可以把 attacker.com
         * 重新解析到 127.0.0.1，于是浏览器发出的连接源地址确实是回环，免认证
         * 直接成立，同源策略因为域仍是 attacker.com 而失效 —— 攻击者能读
         * /api/state、拉 /video 画面、甚至爆破 /api/password。
         * 校验 Host 必须是本机地址之一即可切断：真正的本机页面访问 127.0.0.1
         * 时 Host 就是 127.0.0.1/localhost，而 rebinding 场景里 Host 是攻击者域名。
         */
        /*
         * 只在「靠回环免认证」这条路径上校验 Host。
         *
         * 全量校验会误伤正常用法：用户可能通过 DDNS / 端口映射 / 反代域名访问，
         * 那些 Host 当然不是本机地址 —— 但它们本来就要输密码，rebinding 攻击
         * 在这里没有额外收益。真正需要切断的是「没密码却因为源地址是回环而放行」
         * 这一条，所以校验范围收到最小。
         */
        val hostName = hostHeader.substringBefore(':').lowercase()
        if (isLoopback && hostName.isNotEmpty() && !isAllowedHost(hostName)) {
            Log.w(TAG, "回环连接但 Host 不是本机（疑似 DNS rebinding）: $hostName")
            sendJson(out, 403, """{"error":"forbidden host"}""")
            out.flush()
            return
        }

        /*
         * 字体必须公开：登录页本身也有图标，而登录前还没有 token。
         * 字体是纯静态资源，不含任何设备信息，公开没有风险。
         */
        /* WebRTC 观看链接：?token=xxx 验证通过后自动写 Cookie，
           并 302 到剥掉 token 的干净 URL（凭据不留在地址栏/历史/Referer）。
           这样观看者从 App 复制一条链接打开即看，不用手输 6 位密码。 */
        if (pathOnly == "/webrtc" && !authed) {
            val t = query["token"]
            if (t != null && AuthManager.verifyToken(t)) {
                    val realToken = AuthManager.currentToken()
                    val header = buildString {
                        append("HTTP/1.1 302 Found\r\n")
                        append("Location: /webrtc?autostart=1\r\n")
                        append("Set-Cookie: " + AuthManager.COOKIE_NAME + "=" + realToken + "; HttpOnly; SameSite=Lax; Path=/\r\n")
                    append("Cache-Control: no-store\r\n")
                    append("Content-Length: 0\r\n")
                    append("Connection: close\r\n\r\n")
                }
                out.write(header.toByteArray())
                out.flush()
                return
            }
        }

        val isPublic = pathOnly == "/login" ||
                pathOnly == "/api/login" ||
                pathOnly == "/api/auth-required" ||
                pathOnly == "/fonts/material_icons.ttf"

        if (!isPublic && !authed) {
            if (pathOnly.startsWith("/api/")) {
                sendJson(out, 401, """{"error":"unauthorized","login":"/login"}""")
            } else {
                // 浏览器访问页面时直接给登录页，比抛 401 友好
                sendLoginPage(out, error = null)
            }
            out.flush()
            return
        }

        /* 长流单独限额：避免 /video /stream.mp4 占满全部连接槽，
           导致外网新连接、控制面板轮询进不来（重启 app 才恢复的根因）。
           注意只拦真正的长流，不拦 /snapshot.jpg 单帧快照。 */
        val isLongStream = pathOnly == "/video" || pathOnly == "/stream.mp4" ||
                pathOnly == "/stream.h264" || pathOnly == "/fmp4"
        if (isLongStream && videoClientCount.get() >= MAX_STREAMS) {
            Log.w(TAG, "长流已达上限 $MAX_STREAMS，拒绝 $pathOnly（当前 ${videoClientCount.get()} 路）")
            sendJson(out, 503, """{"error":"too_many_streams","limit":$MAX_STREAMS}""")
            out.flush()
            return
        }

        when {
            pathOnly == "/login" -> sendLoginPage(out, error = null)

            pathOnly == "/api/login" -> {
                if (method == "POST") {
                    /*
                     * 用 tryLogin 一把做完「检查冷却 → 验证 → 记账」。
                     * 分开写存在 TOCTOU：32 路并发能同时读到 wait==0，
                     * 每个退避窗口白拿 32 次尝试，限流等于没有。
                     */
                    val source = socket.inetAddress?.hostAddress ?: "unknown"
                    when (val result = AuthManager.tryLogin(query["pwd"], source)) {
                        is AuthManager.LoginResult.Limited -> {
                            Log.w(TAG, "来源 $source 登录被限流，还需 ${result.retryAfterMs}ms")
                            sendJson(
                                out, 429,
                                """{"error":"尝试过于频繁，请 ${(result.retryAfterMs + 999) / 1000} 秒后再试","retryAfterMs":${result.retryAfterMs}}"""
                            )
                            out.flush()
                            return
                        }
                        is AuthManager.LoginResult.Failed -> {
                            val penalty = result.retryAfterMs
                            Log.w(TAG, "来源 $source 登录失败：密码错误" + if (penalty > 0) "（限流 ${penalty}ms）" else "")
                            sendJson(
                                out,
                                if (penalty > 0) 429 else 401,
                                if (penalty > 0)
                                    """{"error":"密码错误，${(penalty + 999) / 1000} 秒后可再试","retryAfterMs":$penalty}"""
                                else
                                    """{"error":"wrong password"}"""
                            )
                            out.flush()
                            return
                        }
                        AuthManager.LoginResult.Ok -> {
                            /* fall through：下面按成功处理 */
                        val token = AuthManager.currentToken()
                        // HttpOnly 防 XSS 偷 token；SameSite=Lax 防跨站滥用；
                        // 不设 Secure，因为局域网是 http（设了浏览器会拒收 cookie）
                        val body = """{"ok":true}"""
                        val bytes = body.toByteArray()
                        val header = buildString {
                            append("HTTP/1.1 200 OK\r\n")
                            append("Content-Type: application/json; charset=utf-8\r\n")
                            append("Content-Length: ${bytes.size}\r\n")
                            append("Set-Cookie: camstream_token=$token; Path=/; Max-Age=604800; HttpOnly; SameSite=Lax\r\n")
                            append("Connection: close\r\n")
                            append("\r\n")
                        }
                        out.write(header.toByteArray())
                        out.write(bytes)
                        Log.i(TAG, "来源 $source 登录成功")
                        }
                    }
                } else {
                    sendJson(out, 405, """{"error":"use POST"}""")
                }
            }

            pathOnly == "/api/logout" -> {
                val body = """{"ok":true}"""
                val bytes = body.toByteArray()
                val header = buildString {
                    append("HTTP/1.1 200 OK\r\n")
                    append("Content-Type: application/json; charset=utf-8\r\n")
                    append("Content-Length: ${bytes.size}\r\n")
                    append("Set-Cookie: camstream_token=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax\r\n")
                    append("Connection: close\r\n")
                    append("\r\n")
                }
                out.write(header.toByteArray())
                out.write(bytes)
                Log.i(TAG, "已退出登录")
            }

            pathOnly == "/api/auth-required" ->
                sendJson(out, 200, """{"required":${AuthManager.isEnabled()}}""")

            pathOnly == "/stream.h264" || pathOnly == "/h264" ->
                streamH264(out, origin.ip, origin.via, clientUa)

            pathOnly == "/stream.mp4" || pathOnly == "/fmp4" ->
                streamFmp4(out, origin.ip, origin.via, clientUa)

            /*
             * 图标字体：网页和 App 加载同一个 ttf —— 这是「各端显示一致」的根基。
             * 放在 assets 而不是 res/font，因为这份要走 HTTP 给浏览器。
             * Cache-Control 给一年：字体内容不会变（换图标等于换文件）。
             */
            pathOnly == "/fonts/material_icons.ttf" -> {
                val font = runCatching {
                    appContext.assets.open("material_icons.ttf").use { it.readBytes() }
                }.getOrNull()
                if (font == null) {
                    sendJson(out, 404, """{"error":"icon font missing"}""")
                } else {
                    out.write(
                        (
                            "HTTP/1.1 200 OK\r\n" +
                                "Content-Type: font/ttf\r\n" +
                                "Content-Length: ${font.size}\r\n" +
                                "Cache-Control: public, max-age=31536000, immutable\r\n" +
                                "Connection: close\r\n\r\n"
                            ).toByteArray()
                    )
                    out.write(font)
                    out.flush()
                }
            }

            /*
             * RTSP-over-HTTP 隧道（RFC 2326 §10.12）。
             *
             * 外网通常只把 8080 反代出去，8554 是摸不到的。客户端用
             * `rtsp://<host>:8080/live` + HTTP 隧道时，VLC/live555 会开两条连接：
             *   GET  /rtsp  x-sessioncookie: XXX    收 RTSP 响应（长连接）
             *   POST /rtsp  x-sessioncookie: XXX    发 RTSP 请求
             * 两条靠 cookie 配对，细节都在 RtspTunnel 里。
             *
             * 认证复用上面那套（不在 isPublic 白名单里，所以要带 Cookie），
             * 否则等于给外网开了个免密 RTSP 后门。
             */
            pathOnly == "/rtsp" || pathOnly == "/rtsp-tunnel" -> {
                val sid = RtspTunnel.sessionIdOf(headers, query)
                if (!CameraState.rtspTunnelEnabled) {
                    // 不能在这里 return：out 是 BufferedOutputStream，
                    // 直接退出 handleClient 会跳过末尾的 flush，503 永远发不出去
                    sendJson(out, 503, """{"error":"rtsp tunnel disabled","hint":"在网页控制台「地址」Tab 打开 RTSP 隧道开关"}""")
                } else if (method == "GET") {
                    // handleGet 会阻塞到隧道结束，这层 handleClient 本来就是独立线程
                    RtspTunnel.handleGet(sid, out)
                } else if (method == "POST") {
                    val ctb = headers["content-transfer-encoding"] ?: ""
                    val ok = RtspTunnel.handlePost(sid, bodyBytes, ctb.contains("base64", true))
                    sendJson(out, if (ok) 200 else 404,
                        """{"ok":$ok,"session":"$sid"}""")
                } else {
                    sendJson(out, 405, """{"error":"use GET or POST"}""")
                }
            }

            pathOnly == "/video" -> streamMjpeg(out, origin.ip, origin.via, clientUa)

            pathOnly == "/api/rtsp" -> {
                if (method == "POST") {
                    val on = query["on"] == "1" || query["on"] == "true"
                    controller.setRtspEnabled(on)
                    sendJson(out, 200, """{"ok":true,"rtspEnabled":${CameraState.rtspEnabled},"port":8554}""")
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            pathOnly == "/api/rtsp-tunnel" -> {
                if (method == "POST") {
                    val on = query["on"] == "1" || query["on"] == "true"
                    controller.setRtspTunnelEnabled(on)
                    sendJson(out, 200, """{"ok":true,"tunnelEnabled":${CameraState.rtspTunnelEnabled}}""")
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            pathOnly == "/snapshot.jpg" || pathOnly == "/snapshot" -> sendSnapshot(out)

            /* 诊断用：编码器真实能力（含 isSizeSupported 逐档探测） */
            /* 方案 B：切换取帧引擎。GET/POST /api/engine?mode=camera2|camerax */
            pathOnly == "/api/engine" -> {
                val mode = query["mode"]
                val ok = when (mode) {
                    "camera2" -> controller.setEngine(true)
                    "camerax" -> controller.setEngine(false)
                    else -> false
                }
                val cur = if (controller.isCamera2Engine()) "camera2" else "camerax"
                sendJson(out, 200, "{\"ok\":$ok,\"engine\":\"$cur\",\"mode\":\"$mode\"}")
            }

            pathOnly == "/api/codec-caps" -> sendCodecCaps(out)

            // ── WebRTC 信令（新增通道）──
            pathOnly == "/api/webrtc/enable" && method == "POST" -> {
                val on = query["on"]?.let { it == "1" || it == "true" }
                    ?: try { org.json.JSONObject(String(bodyBytes, Charsets.UTF_8)).optBoolean("on", true) }
                    catch (e: Exception) { true }
                val ok = controller.setWebRtcEnabled(on)
                sendJson(out, 200, "{\"ok\":$ok,\"enabled\":${controller.webrtcEnabled()},\"ready\":${controller.webrtcFactoryReady()}}")
            }
            pathOnly == "/api/webrtc/offer" && method == "POST" -> {
                val sdp = try {
                    org.json.JSONObject(String(bodyBytes, Charsets.UTF_8)).optString("sdp", "")
                } catch (e: Exception) { "" }
                when {
                    sdp.isEmpty() ->
                        sendJson(out, 400, "{\"error\":\"empty_sdp\"}")
                    !controller.webrtcFactoryReady() ->
                        // factory 初始化中：客户端应按 retryAfterMs 退避重试，不是 SDP 错误
                        sendJson(out, 503, "{\"error\":\"initializing\",\"retryAfterMs\":300}")
                    else -> {
                        val answer = controller.webrtcOffer(sdp)
                        if (answer != null) {
                            sendJson(out, 200, org.json.JSONObject().put("answer", answer).toString())
                        } else {
                            sendJson(out, 400, "{\"error\":\"offer 处理失败\",\"hint\":\"SDP 解析或协商失败\"}")
                        }
                    }
                }
            }
            pathOnly == "/api/webrtc/config" && method == "GET" -> {
                sendJson(out, 200, org.json.JSONObject()
                    .put("ok", true).put("turn", controller.webrtcCurrentTurn()).toString())
            }
            pathOnly == "/api/webrtc/config" && method == "POST" -> {
                val spec = try {
                    org.json.JSONObject(String(bodyBytes, Charsets.UTF_8)).optString("turn", "")
                } catch (e: Exception) { "" }
                sendJson(out, 200, controller.webrtcConfigureTurn(spec))
            }
            pathOnly == "/api/webrtc/ice" && method == "POST" -> {
                val o = try { org.json.JSONObject(String(bodyBytes, Charsets.UTF_8)) } catch (e: Exception) { null }
                if (o == null) {
                    sendJson(out, 400, "{\"error\":\"invalid_json\"}")
                } else {
                    val ok = controller.webrtcAddIce(
                        o.optString("candidate", ""),
                        o.optString("sdpMid", ""),
                        o.optInt("sdpMLineIndex", 0)
                    )
                    sendJson(out, 200, "{\"ok\":$ok}")
                }
            }
            pathOnly == "/api/webrtc/ice" && method == "GET" -> {
                val since = query["since"]?.toIntOrNull() ?: 0
                if (since > 0) sendJson(out, 200, controller.webrtcIceSince(since))
                else sendJson(out, 200, controller.webrtcDrainIce())
            }
            pathOnly == "/webrtc" -> sendWebRtcPage(out)

            pathOnly == "/api/state" || pathOnly == "/status" -> sendState(out)

            /*
             * 连接用户 + 历史记录。
             * 单独一个接口而不是塞进 /api/state：历史最多 200 条，每次轮询都
             * 捎带会把 /api/state（1.5 秒一次）撑大好几倍。
             */
            pathOnly == "/api/clients" -> sendJson(out, 200, ConnectionTracker.snapshotJson().toString())

            /*
             * 启动行为。开机自启和无操作锁屏都是本地偏好（SharedPreferences），
             * 网页端要能读写才能和 App 的「服务 → 启动行为」保持一致。
             * auto_lock_min 的键名要和 MainActivity.KEY_AUTO_LOCK_MIN 一致 ——
             * 同一个偏好文件，两边读写同一份数据。
             */
            pathOnly == "/api/behavior" -> {
                if (method == "POST") {
                    val b = runCatching {
                        org.json.JSONObject(String(bodyBytes, Charsets.UTF_8))
                    }.getOrNull()
                    if (b != null) {
                        if (b.has("autoStart")) {
                            LaunchPrefs.setAutoStart(appContext, b.optBoolean("autoStart"))
                        }
                        if (b.has("autoLockMin")) {
                            appContext.getSharedPreferences(
                                "camstream_ui", android.content.Context.MODE_PRIVATE
                            ).edit().putInt("auto_lock_min", b.optInt("autoLockMin", 5)).apply()
                        }
                    }
                    sendJson(out, 200, behaviorJson())
                } else {
                    sendJson(out, 200, behaviorJson())
                }
            }

            /* 三种流地址的完整 URL —— App「服务」Tab 里那三条 */
            pathOnly == "/api/stream-urls" -> {
                // localAddresses() 返回的是 List<String>，优先取非 v6 的
                val all = localAddresses()
                val ip = all.firstOrNull { !it.contains(':') } ?: all.firstOrNull() ?: "127.0.0.1"
                val hostPort = if (ip.contains(':')) "[" + ip + "]:" + port else ip + ":" + port
                val token = AuthManager.currentToken()
                val arr = org.json.JSONArray()
                for ((label, path) in listOf(
                    "MJPEG" to "/video",
                    "H.264" to "/stream.mp4",
                    "快照" to "/snapshot.jpg"
                )) {
                    arr.put(org.json.JSONObject().apply {
                        put("label", label)
                        put("path", path)
                        put("url", "http://" + hostPort + path)
                    })
                }
                // WebRTC 观看链接：带 token，打开即连，免手输密码
                arr.put(org.json.JSONObject().apply {
                    put("label", "WebRTC 观看")
                    put("path", "/webrtc")
                    put("url", "http://" + hostPort + "/webrtc?token=" + token + "&autostart=1")
                })
                sendJson(out, 200, org.json.JSONObject().apply {
                    put("ok", true)
                    put("items", arr)
                }.toString())
            }

            pathOnly == "/api/clients/clear" -> {
                if (method == "POST") {
                    ConnectionTracker.clearHistory()
                    sendJson(out, 200, """{"ok":true}""")
                } else {
                    sendJson(out, 405, """{"error":"use POST"}""")
                }
            }

            pathOnly == "/api/switch-camera" -> {
                if (method == "POST") {
                    val ok = controller.switchCamera()
                    sendJson(out, 200, """{"ok":$ok,"lens":"${CameraState.describeLens()}"}""")
                } else {
                    sendJson(out, 405, """{"error":"use POST"}""")
                }
            }

            pathOnly == "/api/cycle-resolution" -> {
                if (method == "POST") {
                    val ok = controller.cycleResolution()
                    sendJson(
                        out, 200,
                        """{"ok":$ok,"resolution":"${CameraState.describeResolution(CameraState.resolution)}"}"""
                    )
                } else {
                    sendJson(out, 405, """{"error":"use POST"}""")
                }
            }

            pathOnly == "/api/resolution" -> {
                if (method == "POST") {
                    val w = query["w"]?.toIntOrNull() ?: 0
                    val h = query["h"]?.toIntOrNull() ?: 0
                    if (w > 0 && h > 0) {
                        val ok = controller.setResolution(w, h)
                        sendJson(out, 200, """{"ok":$ok,"width":$w,"height":$h}""")
                    } else {
                        sendJson(out, 400, """{"error":"need w and h"}""")
                    }
                } else {
                    sendJson(out, 405, """{"error":"use POST"}""")
                }
            }

            pathOnly == "/api/exposure" -> {
                if (method == "POST") {
                    val v = query["v"]?.toIntOrNull()
                    if (v != null) {
                        controller.setExposure(v)
                        sendJson(
                            out, 200,
                            """{"ok":true,"exposure":${CameraState.exposureIndex},"min":${CameraState.minExposure},"max":${CameraState.maxExposure}}"""
                        )
                    } else {
                        sendJson(out, 400, """{"error":"need v"}""")
                    }
                } else {
                    sendJson(out, 405, """{"error":"use POST"}""")
                }
            }

            pathOnly == "/api/zoom" -> {
                if (method == "POST") {
                    val v = query["v"]?.toFloatOrNull()
                    if (v != null) {
                        controller.setZoom(v)
                        sendJson(
                            out, 200,
                            """{"ok":true,"zoom":${CameraState.zoomRatio},"max":${CameraState.maxZoomRatio}}"""
                        )
                    } else {
                        sendJson(out, 400, """{"error":"need v"}""")
                    }
                } else {
                    sendJson(out, 405, """{"error":"use POST"}""")
                }
            }

            pathOnly == "/api/torch" -> {
                if (method == "POST") {
                    val on = query["on"] == "1" || query["on"] == "true"
                    val ok = controller.setTorch(on)
                    sendJson(out, 200, """{"ok":$ok,"torch":${CameraState.torchOn}}""")
                } else {
                    sendJson(out, 405, """{"error":"use POST"}""")
                }
            }

            pathOnly == "/api/quality" -> {
                if (method == "POST") {
                    query["v"]?.toIntOrNull()?.let { controller.setQuality(it) }
                    sendJson(out, 200, """{"ok":true,"quality":${CameraState.jpegQuality}}""")
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            pathOnly == "/api/fps" -> {
                if (method == "POST") {
                    query["v"]?.toIntOrNull()?.let { controller.setFps(it) }
                    sendJson(out, 200, """{"ok":true,"fpsLimit":${CameraState.fpsLimit}}""")
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            pathOnly == "/api/fixedfps" -> {
                if (method == "POST") {
                    query["v"]?.toIntOrNull()?.let { controller.setFixedFps(it) }
                    sendJson(out, 200, """{"ok":true,"fixedFps":${CameraState.fixedFps}}""")
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            pathOnly == "/api/audio" -> {
                if (method == "POST") {
                    val on = when {
                        query.containsKey("on") -> query["on"] == "1" || query["on"] == "true"
                        query.containsKey("v") -> query["v"] != "0"
                        else -> !CameraState.audioEnabled
                    }
                    controller.setAudioEnabled(on)
                    sendJson(
                        out, 200,
                        """{"ok":true,"audioEnabled":${CameraState.audioEnabled},"audioRunning":${CameraState.audioRunning}}"""
                    )
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            pathOnly == "/api/bitrate" -> {
                if (method == "POST") {
                    query["v"]?.toIntOrNull()?.let { controller.setBitrate(it) }
                    sendJson(
                        out, 200,
                        """{"ok":true,"bitrate":${CameraState.h264Bitrate}}"""
                    )
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            // 客户端上报实际解码 fps，服务端据此自适应降码率
            pathOnly == "/api/feedback" -> {
                if (method == "POST") {
                    val fps = query["fps"]?.toFloatOrNull() ?: -1f
                    if (fps >= 0f) controller.reportClientFps(fps)
                    sendJson(out, 200, """{"ok":true}""")
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            // 自适应码率开关（用户手动设码率后需用此重新开启）
            pathOnly == "/api/adaptive" -> {
                if (method == "POST") {
                    query["on"]?.let { controller.setAdaptiveBitrate(it == "1" || it.equals("true", true)) }
                    sendJson(out, 200, """{"ok":true,"adaptive":${controller.isAdaptiveBitrate()}}""")
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            pathOnly == "/api/gop" -> {
                if (method == "POST") {
                    query["v"]?.toIntOrNull()?.let { controller.setGop(it) }
                    sendJson(
                        out, 200,
                        """{"ok":true,"gop":${CameraState.h264GopSeconds}}"""
                    )
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            pathOnly == "/api/awb" -> {
                if (method == "POST") {
                    query["v"]?.toIntOrNull()?.let { controller.setAwb(it) }
                    sendJson(out, 200, """{"ok":true,"awb":${CameraState.awbMode}}""")
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            pathOnly == "/api/af" -> {
                if (method == "POST") {
                    query["v"]?.toIntOrNull()?.let { controller.setAf(it) }
                    sendJson(out, 200, """{"ok":true,"af":${CameraState.afMode}}""")
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            pathOnly == "/api/manual" -> {
                if (method == "POST") {
                    val iso = query["iso"]?.toIntOrNull() ?: 0
                    val shUs = query["shutter"]?.toLongOrNull() ?: 0L
                    controller.setManual(iso, shUs)
                    sendJson(
                        out, 200,
                        """{"ok":true,"iso":${CameraState.iso},"shutterUs":${CameraState.exposureTimeNs / 1000}}"""
                    )
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            pathOnly == "/api/night" -> {
                if (method == "POST") {
                    val on = query["on"] == "1" || query["on"] == "true"
                    controller.setNight(on)
                    sendJson(
                        out, 200,
                        """{"ok":true,"night":${CameraState.nightMode},"iso":${CameraState.iso},"torch":${CameraState.torchOn}}"""
                    )
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            pathOnly == "/api/focus" -> {
                if (method == "POST") {
                    val nx = query["x"]?.toFloatOrNull() ?: 0.5f
                    val ny = query["y"]?.toFloatOrNull() ?: 0.5f
                    val ok2 = controller.focusAt(nx, ny)
                    sendJson(out, 200, """{"ok":$ok2,"x":$nx,"y":$ny}""")
                } else sendJson(out, 405, """{"error":"use POST"}""")
            }

            /* 随机重置密码（不需要旧密码）—— App「账户」Tab 的「随机重置」同一个实现 */
            pathOnly == "/api/password/reset" -> {
                if (method == "POST") {
                    val newPwd = AuthManager.resetPassword()
                    sendJson(out, 200, org.json.JSONObject().apply {
                        put("ok", true)
                        put("pwd", newPwd)      // 只返回给刚重置的人，与 App 的 toast 一致
                    }.toString())
                } else {
                    sendJson(out, 405, """{"error":"use POST"}""")
                }
            }

            pathOnly == "/api/password" -> {
                if (method == "POST") {
                    val oldPwd = query["old"] ?: ""
                    val newPwd = (query["new"] ?: "").trim()
                    /*
                     * 旧密码校验也要限流。
                     * 原来这里无冷却、无计数，拿到任意一个有效会话（甚至靠回环免认证）
                     * 就能以每请求 ~1ms 的速率爆破 6 位数字密码，且不会触发任何锁定
                     * —— 登录端点的退避在这条路径上完全不存在，等于开了后门。
                     */
                    val pwdSource = socket.inetAddress?.hostAddress ?: "unknown"
                    /* 修复：改密码路径复用 tryLogin 这个原子入口（检查冷却→验证→记账
                       同一把锁）。原来 loginCooldownMs/verifyPassword/recordLoginFailure
                       三步分开调存在 TOCTOU，并发下退避窗口可被反复白拿。 */
                    when (val result = AuthManager.tryLogin(oldPwd, pwdSource)) {
                        is AuthManager.LoginResult.Limited -> {
                            sendJson(
                                out, 429,
                                """{"error":"尝试过于频繁，请稍后再试","retryAfterMs":${result.retryAfterMs}}"""
                            )
                        }
                        is AuthManager.LoginResult.Failed -> {
                            val penalty = result.retryAfterMs
                            Log.w(TAG, "改密码失败：旧密码错误" + if (penalty > 0) "（限流 ${penalty}ms）" else "")
                            sendJson(
                                out,
                                if (penalty > 0) 429 else 401,
                                """{"error":"旧密码不正确","retryAfterMs":$penalty}"""
                            )
                        }
                        AuthManager.LoginResult.Ok -> {
                            if (newPwd.length < 4) {
                                sendJson(out, 400, """{"error":"新密码至少 4 位"}""")
                            } else {
                                AuthManager.setPassword(newPwd)
                                val newToken = AuthManager.currentToken()
                                val body = """{"ok":true,"msg":"密码已修改，其他设备需重新登录"}"""
                                val bytes = body.toByteArray()
                                val header = buildString {
                                    append("HTTP/1.1 200 OK\r\n")
                                    append("Content-Type: application/json; charset=utf-8\r\n")
                                    append("Content-Length: ${bytes.size}\r\n")
                                    append("Set-Cookie: camstream_token=$newToken; Path=/; Max-Age=604800; HttpOnly; SameSite=Lax\r\n")
                                    append("Connection: close\r\n")
                                    append("\r\n")
                                }
                                out.write(header.toByteArray())
                                out.write(bytes)
                                Log.i(TAG, "密码已修改，其他设备会话已失效")
                            }
                        }
                    }
                } else {
                    sendJson(out, 405, """{"error":"use POST"}""")
                }
            }

            pathOnly == "/api/pause" || pathOnly == "/api/stream" -> {
                if (method == "POST") {
                    /*
                     * /api/stream 是"我要看流"的请求：没带参数时按开启处理。
                     * 原来两个端点共用一段代码，缺省一律 on=false，
                     * 于是 /api/stream 变成了"关流"专用端点 ——
                     * 任何不带 on=1 的调用（客户端探活、脚本、顺手 GET 一下再 POST）
                     * 都会把正在跑的流关掉，而返回体还是 {"ok":true}。
                     * /api/pause 保持原语义：只有明确 on=1 才开。
                     */
                    val hasParam = query.containsKey("on") || query.containsKey("enabled")
                    val on = when {
                        query["on"] == "1" || query["on"] == "true" -> true
                        query["enabled"] == "1" || query["enabled"] == "true" -> true
                        !hasParam && pathOnly == "/api/stream" -> true
                        else -> false
                    }
                    controller.setStreamEnabled(on)
                    sendJson(
                        out, 200,
                        """{"ok":true,"streamEnabled":${!CameraState.manualPaused},"paused":${CameraState.isStopped}}"""
                    )
                } else {
                    sendJson(out, 405, """{"error":"use POST"}""")
                }
            }

            pathOnly == "/api/mirror" -> {
                if (method == "POST") {
                    val on = query["on"] == "1" || query["on"] == "true"
                    controller.setMirror(on)
                    sendJson(out, 200, """{"ok":true,"mirror":${CameraState.mirror}}""")
                } else {
                    sendJson(out, 405, """{"error":"use POST"}""")
                }
            }

            else -> sendControlPage(out)
        }
        out.flush()
    }

    /** 把 query 里的敏感值打码，用于日志 */
    /*
     * 日志里脱敏 query 参数。
     *
     * 原来是黑名单（token / pwd / 含 password），但 /api/password 用的键名是
     * old 和 new —— 两个都不在名单里，于是改密码请求会把**新旧明文密码**
     * 原样写进 logcat。debug 包任何 adb logcat 都能读，崩溃上报也会采。
     * 只是补上 old/new 不够：以后再加个 pwdHint、secret、key 一样漏。
     * 改成白名单——只有明确无敏感的键才显示值，其余一律打码。
     */
    private val SAFE_QUERY_KEYS = setOf(
        "on", "enabled", "v", "w", "h", "width", "height", "x", "y",
        "iso", "shutter", "us", "level", "idx", "mode", "fps", "index"
    )

    /**
     * 带长度上限的 readLine。
     *
     * 超过 limit 个字符就停止读取并返回（调用方据此判断"超长"），
     * 不会像 BufferedReader.readLine() 那样边读边无限扩容。
     */
    private fun readLineLimited(reader: java.io.Reader, limit: Int): String? {
        val sb = StringBuilder(minOf(limit, 512))
        while (sb.length < limit) {
            val c = reader.read()
            if (c == -1) return if (sb.isEmpty()) null else sb.toString()
            if (c == '\n'.code) return sb.toString().trimEnd('\r')
            sb.append(c.toChar())
        }
        // 达到上限还没遇到换行 → 返回满长串让调用方判定超长
        return sb.toString()
    }

    /**
     * Host 头白名单：本机回环名 + 本机所有网卡地址。
     *
     * 不用「Host 必须等于某个固定值」是因为本机地址会变（IP 漂移、多网卡/IPv6），
     * 而且用户可能通过局域网 IP 直接访问控制台 —— 那同样是合法用法。
     */
    /**
     * 本机地址缓存（30 秒）。每次请求都枚举网卡开销太大，IP 也不会秒变。
     *
     * 缓存的是 NetAddr 全量结果，两处调用方（Host 白名单 / /api/state 的地址
     * 列表）共用同一份 —— 原来只有 localAddresses() 走了缓存，sendState 里
     * 直接 NetworkUtils.allAddresses()，而那个函数内部会调两次
     * NetworkInterface.getNetworkInterfaces()，逐接口 isUp/inetAddresses 全是
     * ioctl。网页 1.5 秒轮询 + App 每秒一次，合计每秒五六次全量枚举。
     */
    @Volatile private var netAddrCache: Pair<Long, List<NetworkUtils.NetAddr>>? = null

    private fun cachedAddrObjects(): List<NetworkUtils.NetAddr> {
        val now = System.currentTimeMillis()
        netAddrCache?.let { (ts, list) -> if (now - ts < 30_000) return list }
        val list = runCatching { NetworkUtils.allAddresses() }.getOrElse { emptyList() }
        netAddrCache = now to list
        return list
    }

    /**
     * 启动行为快照。键名要和 MainActivity 里的一致（同一个 camstream_ui 偏好文件）。
     * deviceAdmin 一起带出去 —— 网页端好据此提示「未授权，选了时长也不会熄屏」。
     */
    private fun behaviorJson(): String {
        val prefs = appContext.getSharedPreferences(
            "camstream_ui", android.content.Context.MODE_PRIVATE
        )
        return org.json.JSONObject().apply {
            put("ok", true)
            put("autoStart", LaunchPrefs.isAutoStartEnabled(appContext))
            put("autoLockMin", prefs.getInt("auto_lock_min", 5))
            put("deviceAdmin", CamDeviceAdmin.isActive(appContext))
        }.toString()
    }

    private fun localAddresses(): List<String> = cachedAddrObjects().map { it.ip.lowercase() }

    private fun isAllowedHost(host: String): Boolean {
        if (host == "localhost" || host == "127.0.0.1" || host == "[::1]" || host == "::1") return true
        // 回环段的任意地址（127.x.y.z）都算本机
        if (host.startsWith("127.")) return true
        val local = localAddresses()
        return local.any { it == host || "[$it]" == host }
    }

    private fun redactQuery(q: Map<String, String>): String {
        if (q.isEmpty()) return ""
        return q.entries.joinToString("&") { (k, v) ->
            if (SAFE_QUERY_KEYS.contains(k.lowercase())) "$k=$v" else "$k=***"
        }
    }

    private fun parseQuery(q: String): Map<String, String> {
        if (q.isEmpty()) return emptyMap()
        return q.split('&').mapNotNull { pair ->
            val k = pair.substringBefore('=', "")
            if (k.isEmpty()) return@mapNotNull null
            val v = pair.substringAfter('=', "")
            try {
                k to URLDecoder.decode(v, "UTF-8")
            } catch (e: Exception) {
                k to v
            }
        }.toMap()
    }

    // ─────────────────────────── 流与快照 ───────────────────────────

    /**
     * MJPEG：一个连接只发一次响应头，之后无限推送边界 + JPEG 帧。
     * 浏览器 / VLC / ffmpeg 都直接认这个格式。
     */
    /** 客户端来源：真实 IP + 连接方式 */
    private data class ClientOrigin(val ip: String, val via: String)

    /**
     * 结合 socket 地址和代理头，判断真实客户端 IP 与连接方式。
     *
     * @param sockIp 从 socket.inetAddress 拿到的地址（直连时即真实地址）
     * @param headers 请求头（key 已统一小写）
     */
    private fun resolveOrigin(sockIp: String, headers: Map<String, String>): ClientOrigin {
        fun pick(raw: String): String {
            // X-Forwarded-For 可能是「client, proxy1, proxy2」，取最左的客户端
            val first = raw.substringBefore(',').trim()
            val v = first.removePrefix("::ffff:")
            return if (v.isEmpty()) sockIp else v
        }

        headers["cf-connecting-ip"]?.takeIf { it.isNotBlank() }?.let {
            return ClientOrigin(pick(it), ConnectionTracker.VIA_CDN)
        }
        headers["x-real-ip"]?.takeIf { it.isNotBlank() }?.let {
            return ClientOrigin(pick(it), ConnectionTracker.VIA_PROXY)
        }
        headers["x-forwarded-for"]?.takeIf { it.isNotBlank() }?.let {
            return ClientOrigin(pick(it), ConnectionTracker.VIA_PROXY)
        }
        // 没经过代理：socket 地址就是真实地址
        val via = if (sockIp == "127.0.0.1" || sockIp == "::1") {
            ConnectionTracker.VIA_LOCAL
        } else {
            ConnectionTracker.VIA_DIRECT
        }
        return ClientOrigin(sockIp, via)
    }

    private fun streamMjpeg(out: OutputStream, clientIp: String = "", clientVia: String = ConnectionTracker.VIA_DIRECT, clientUa: String = "") {
        // 有观看者了，摄像头省电暂停会被 Service 的巡检恢复
        videoClientCount.incrementAndGet()
        val connId = ConnectionTracker.attach(clientIp, clientVia, clientUa, ConnectionTracker.KIND_MJPEG)
        Log.i(TAG, "视频客户端接入，当前 ${videoClientCount.get()} 个")

        // 用队列解耦：摄像头线程 publish 时只入队，不阻塞在网络写上
        val queue = java.util.concurrent.LinkedBlockingQueue<ByteArray>(2)
        val listener: (ByteArray) -> Unit = { jpeg ->
            // 队列满说明客户端太慢，丢掉旧帧保实时性
            if (!queue.offer(jpeg)) {
                queue.poll()
                queue.offer(jpeg)
            }
        }

        try {
            val header = buildString {
                append("HTTP/1.1 200 OK\r\n")
                append("Connection: close\r\n")
                append("Cache-Control: no-cache, no-store, must-revalidate\r\n")
                append("Pragma: no-cache\r\n")
                append("Content-Type: multipart/x-mixed-replace; boundary=$BOUNDARY\r\n")
                append("\r\n")
            }
            out.write(header.toByteArray())
            out.flush()

            FrameBuffer.addListener(listener)

            while (running.get() && !Thread.currentThread().isInterrupted) {
                // 队列里每帧都是新的（摄像头侧 STRATEGY_KEEP_ONLY_LATEST + 队满丢旧帧），
                // 不需要再比对 FrameBuffer.frameSeq —— 那是全局值，会被后续帧和其他
                // 客户端推进，拿它去重反而可能把这一帧误判成旧帧丢掉。
                val jpeg = queue.poll(2, java.util.concurrent.TimeUnit.SECONDS) ?: continue

                val frameHeader = buildString {
                    append("\r\n$BOUNDARY\r\n")
                    append("Content-Type: image/jpeg\r\n")
                    append("Content-Length: ${jpeg.size}\r\n")
                    append("\r\n")
                }
                out.write(frameHeader.toByteArray())
                out.write(jpeg)
                out.flush()
            }
        } finally {
            FrameBuffer.removeListener(listener)
            videoClientCount.decrementAndGet()
            ConnectionTracker.detach(connId)
            Log.i(TAG, "视频客户端断开，剩余 ${videoClientCount.get()} 个")
        }
    }

    /**
     * H.264 Annex-B 裸流。
     *
     * 为什么是裸流不是 fMP4：VLC / ffmpeg / GStreamer 全部直接吃 Annex-B，
     * 零封装逻辑；浏览器端再单独做一个 fMP4 端点。先把「能用」打通，
     * 封装那层属于锦上添花。
     *
     * 客户端接入时先补发 SPS+PPS —— 没有它解码器不知道分辨率/量化表，
     * 中间接入的客户端会一直等到下一个关键帧才有画面。
     */
    private fun streamH264(out: OutputStream, clientIp: String = "", clientVia: String = ConnectionTracker.VIA_DIRECT, clientUa: String = "") {
        videoClientCount.incrementAndGet()
        val connId = ConnectionTracker.attach(clientIp, clientVia, clientUa, ConnectionTracker.KIND_H264)
        Log.i(TAG, "H.264 客户端接入")

        // 队列解耦，慢客户端丢旧帧
        val queue = java.util.concurrent.LinkedBlockingQueue<ByteArray>(3)
        val listener: (ByteArray, Boolean) -> Unit = { nal, _ ->
            if (!queue.offer(nal)) {
                queue.poll()
                queue.offer(nal)
            }
        }

        try {
            // 启动编码器（幂等）。注意它是异步的：enableH264 会触发
            // rebindCamera，而 MediaCodec 要到下一次 bindCamera 才被创建，
            // 实测大约 200ms。所以这里必须轮询等它起来，不能立刻判失败。
            var spsPps = controller.enableH264(true)
            var subscribed = false
            val deadline = System.currentTimeMillis() + 5000
            while (System.currentTimeMillis() < deadline && running.get()) {
                if (controller.addH264Listener(listener)) {
                    subscribed = true
                    break
                }
                Thread.sleep(120)
                if (spsPps == null) spsPps = controller.enableH264(true)
            }
            if (!subscribed) {
                Log.w(TAG, "H.264 编码器 5 秒内未就绪")
                sendJson(out, 503, """{"error":"H.264 编码器启动超时"}""")
                return
            }
            Log.i(TAG, "H.264 订阅成功，SPS/PPS=${spsPps?.size ?: 0}B")

            // 等第一个 I 帧（已请求过关键帧，通常 100ms 内到）
            val firstNal = queue.poll(3, java.util.concurrent.TimeUnit.SECONDS)
            if (firstNal == null) {
                Log.w(TAG, "H.264 首帧超时")
                sendJson(out, 503, """{"error":"H.264 首帧超时"}""")
                return
            }

            out.write(
                buildString {
                    append("HTTP/1.1 200 OK\r\n")
                    append("Content-Type: video/h264\r\n")
                    append("Cache-Control: no-cache, no-store, must-revalidate\r\n")
                    append("Connection: close\r\n")
                    append("\r\n")
                }.toByteArray()
            )
            // 先补 SPS/PPS，否则解码器不知道分辨率
            spsPps?.let { out.write(it) }
            // 再发刚拿到的首帧
            firstNal?.let { out.write(it) }
            out.flush()

            while (running.get() && !Thread.currentThread().isInterrupted) {
                val nal = queue.poll(2, java.util.concurrent.TimeUnit.SECONDS) ?: continue
                out.write(nal)
                out.flush()
            }
        } catch (e: Exception) {
            Log.w(TAG, "H.264 流中断: ${e.message}")
        } finally {
            controller.removeH264Listener(listener)
            videoClientCount.decrementAndGet()
            ConnectionTracker.detach(connId)
            Log.i(TAG, "H.264 客户端断开")
        }
    }

    /**
     * fMP4 流，给浏览器 MediaSource 用。
     *
     * 相比 /stream.h264 的裸流，这里多了容器封装：
     *   初始化段（ftyp+moov）只发一次，客户端拿它创建 SourceBuffer
     *   之后每个 GOP 发一个 moof+mdat
     *
     * 为什么按 GOP 分段：每个段以关键帧开头，客户端中途接入能立刻解；
     * 而且段边界天然对齐 I 帧，不用在段中间处理「缺参考帧」的情况。
     */
    private fun streamFmp4(out: OutputStream, clientIp: String = "", clientVia: String = ConnectionTracker.VIA_DIRECT, clientUa: String = "") {
        videoClientCount.incrementAndGet()
        val connId = ConnectionTracker.attach(clientIp, clientVia, clientUa, ConnectionTracker.KIND_FMP4)
        Log.i(TAG, "fMP4 客户端接入")

        // 队列要给足空间：一个 GOP 是 iFrameInterval*fps 帧（默认 2*30=60），
        // 槽位小于 GOP 长度就会在发送稍慢时丢掉大量帧（实测 10 秒 300 帧只收到 80 帧）。
        val queue = java.util.concurrent.LinkedBlockingQueue<Pair<ByteArray, Boolean>>(512)

        // 在外层声明，finally 里才拿得到同一个引用来移除
        val audioQueue = java.util.concurrent.LinkedBlockingQueue<ByteArray>(512)
        val audioCleanupListener: (ByteArray, Boolean) -> Unit = { data, isConfig ->
            if (!isConfig) {
                if (!audioQueue.offer(data)) {
                    audioQueue.poll()
                    audioQueue.offer(data)
                }
            }
        }
        val listener: (ByteArray, Boolean) -> Unit = { nal, isKey ->
            if (!queue.offer(nal to isKey)) {
                queue.poll()
                queue.offer(nal to isKey)
            }
        }
        // 记住本连接建立时的编码器代号：一旦变了说明 SPS/尺寸已作废
        val myGen = streamGeneration

        try {
            controller.enableH264(true)
            var subscribed = false
            var spsPps: ByteArray? = null
            val deadline = System.currentTimeMillis() + 5000
            while (System.currentTimeMillis() < deadline && running.get()) {
                // 只在还没订阅成功时注册一次。之前这里是「每轮都调 addH264Listener」，
                // 等 SPS/PPS 期间每 120ms 就多注册一份，最终同一帧被回调了 5 次以上。
                if (!subscribed) {
                    subscribed = controller.addH264Listener(listener)
                }
                spsPps = controller.getSpsPps()
                if (spsPps != null) break
                Thread.sleep(120)
                controller.enableH264(true)
            }
            if (!subscribed || spsPps == null) {
                Log.w(TAG, "fMP4: 编码器未在 5 秒内就绪")
                sendJson(out, 503, """{"error":"编码器未就绪"}""")
                return
            }

            val w = FrameBuffer.actualWidth.takeIf { it > 0 } ?: 1280
            val hh = FrameBuffer.actualHeight.takeIf { it > 0 } ?: 960

            // 音频：麦克风开着且有 ASC 才封装音轨，否则纯视频
            val asc = if (CameraState.audioEnabled && controller.isAudioRunning()) {
                controller.getAudioAsc()
            } else null

            val muxer = Fmp4Muxer(
                width = w,
                height = hh,
                fps = if (CameraState.fixedFps > 0) CameraState.fixedFps else 30,
                spsPps = spsPps,
                audioAsc = asc,
                audioSampleRate = CameraState.audioSampleRate.takeIf { it > 0 } ?: 16000,
                audioChannels = 1,
                audioBitRate = 32_000
            )

            // 音频流用外层已经建好的队列和 listener
            val audioSubscribed = if (asc != null) {
                controller.addAudioListener(audioCleanupListener)
            } else false
            Log.i(TAG, "fMP4 音频: " + if (audioSubscribed) "已启用 ${CameraState.audioSampleRate}Hz" else "未启用")

            // P2#5: SPS/PPS 缺失时 buildInitSegment 返回空数组，MSE 永远拿不到合法
            // 初始化段会卡死。先判空，拿不到就回 503 并结束本连接（finally 会做清理）。
            val initSeg = muxer.buildInitSegmentOrNull()
            if (initSeg == null) {
                Log.w(TAG, "fMP4: SPS/PPS 未就绪，初始化段生成失败，返回 503 并断开")
                out.write(
                    buildString {
                        append("HTTP/1.1 503 Service Unavailable\r\n")
                        append("Content-Type: text/plain\r\n")
                        append("Content-Length: 0\r\n")
                        append("Connection: close\r\n")
                        append("\r\n")
                    }.toByteArray()
                )
                out.flush()
                return
            }

            out.write(
                buildString {
                    append("HTTP/1.1 200 OK\r\n")
                    append("Content-Type: video/mp4\r\n")
                    append("Cache-Control: no-cache, no-store, must-revalidate\r\n")
                    append("Connection: close\r\n")
                    append("\r\n")
                }.toByteArray()
            )
            // 初始化段
            out.write(initSeg)
            out.flush()
            Log.i(TAG, "fMP4 初始化段已发送 (${w}x$hh)")

            /* 从这个时刻开始记真实时间，每帧的 PTS = 现在 - 起点。
               容器时间轴必须反映真实出帧节奏，不然播放器会按 fps 的假设去等帧而"饿"。 */
            val streamStartNanos = System.nanoTime()

            // 每收到一个编码器 buffer 就发一段。
            // 不攒 GOP：攒 GOP 需要把 moof 里的 sample_count 和逐个 sample_size 都算对，
            // 一旦对不上解码器立刻报 missing picture；而每帧一段的 moof 只有 ~100 字节，
            // 30fps 下额外开销 3KB/s，完全值当，换来的是结构永远自洽。
            //
            // 音频攒 8 帧发一段：16kHz 下 AAC 每帧 1024 采样 ≈ 15.6ms，
            // 8 帧约 125ms，既不会让声音延迟可感，又把 moof 开销摊薄了。
            val audioBatch = ArrayList<ByteArray>(8)
            var audioBatchFirstNanos = 0L

            while (running.get() && !Thread.currentThread().isInterrupted) {
                /*
                 * 编码器重建过 → 本连接的 spsPps/尺寸已经和新帧对不上，
                 * 再发下去客户端只会卡住。主动收尾，让客户端重连拿新初始化段。
                 */
                if (myGen != streamGeneration) {
                    Log.i(TAG, "fMP4: 编码器已重建（$myGen → $streamGeneration），结束本连接等客户端重连")
                    break
                }
                var didWrite = false

                // 视频：有多少推多少
                val item = queue.poll(15, java.util.concurrent.TimeUnit.MILLISECONDS)
                if (item != null) {
                    val ptsMs = (System.nanoTime() - streamStartNanos) / 1_000_000
                    val seg = muxer.buildMediaSegment(listOf(item.first), item.second, ptsMs)
                    if (seg.isNotEmpty()) {
                        out.write(seg)
                        didWrite = true
                    }
                }

                // 音频：满 8 帧或距首批 200ms 即 flush——高负载下 8 帧可能攒好几秒，
                // 压在队列里不出发段会让声音越落越后；视频每帧一段，靠时间阈值对齐即可。
                if (audioSubscribed) {
                    audioQueue.poll()?.let {
                        if (audioBatch.isEmpty()) audioBatchFirstNanos = System.nanoTime()
                        audioBatch.add(it)
                    }
                    while (audioBatch.size < 8) {
                        val a = audioQueue.poll() ?: break
                        audioBatch.add(a)
                    }
                    val ageMs = if (audioBatch.isEmpty()) 0L
                                else (System.nanoTime() - audioBatchFirstNanos) / 1_000_000L
                    if (audioBatch.size >= 8 || ageMs >= 200L) {
                        val aseg = muxer.buildAudioSegment(audioBatch.toList())
                        audioBatch.clear()
                        audioBatchFirstNanos = 0L
                        if (aseg.isNotEmpty()) {
                            out.write(aseg)
                            didWrite = true
                        }
                    }
                }

                if (didWrite) out.flush()
            }
        } catch (e: Exception) {
            Log.w(TAG, "fMP4 流中断: ${e.message}")
        } finally {
            controller.removeH264Listener(listener)
            // audioCleanupListener 在外层作用域声明，这里拿到的是同一个引用（可安全移除）
            controller.removeAudioListener(audioCleanupListener)
            videoClientCount.decrementAndGet()
            ConnectionTracker.detach(connId)
            Log.i(TAG, "fMP4 客户端断开")
        }
    }

    private fun sendSnapshot(out: OutputStream) {
        val jpeg = FrameBuffer.latestJpeg
        if (jpeg == null) {
            out.write(
                "HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/plain\r\n\r\nno frame yet"
                    .toByteArray()
            )
            return
        }
        val header = buildString {
            append("HTTP/1.1 200 OK\r\n")
            append("Content-Type: image/jpeg\r\n")
            append("Content-Length: ${jpeg.size}\r\n")
            append("Cache-Control: no-store\r\n")
            append("\r\n")
        }
        out.write(header.toByteArray())
        out.write(jpeg)
    }

    // ─────────────────────────── JSON ───────────────────────────

    /**
     * 输出视频编码器的真实能力。
     *
     * 为什么需要这个：media_codecs.xml 的 <Limit name="size" max="3840x2160">
     * 只是厂商声明；media_codecs_performance.xml 又只测到 1080p。
     * 到底能不能编 4K，只有 MediaCodecInfo.VideoCapabilities 说了算 —— 那是
     * 编解码器自己报的硬上限，也是 isSizeSupported() 真正会用的判据。
     */
    private fun sendCodecCaps(out: java.io.OutputStream) {
        val sb = StringBuilder("{\"codecs\":[")
        var first = true
        try {
            val list = android.media.MediaCodecList(android.media.MediaCodecList.REGULAR_CODECS)
            for (info in list.codecInfos) {
                if (!info.isEncoder) continue
                for (t in info.supportedTypes) {
                    if (!t.equals("video/avc", true) && !t.equals("video/hevc", true)) continue
                    val caps = try { info.getCapabilitiesForType(t) } catch (e: Exception) { null } ?: continue
                    val v = caps.videoCapabilities ?: continue
                    if (!first) sb.append(",")
                    first = false
                    sb.append("{")
                    sb.append("\"name\":\"").append(info.name).append("\",")
                    sb.append("\"type\":\"").append(t).append("\",")
                    sb.append("\"hw\":").append(info.isHardwareAccelerated).append(",")
                    sb.append("\"w\":[").append(v.supportedWidths.lower).append(",")
                        .append(v.supportedWidths.upper).append("],")
                    sb.append("\"h\":[").append(v.supportedHeights.lower).append(",")
                        .append(v.supportedHeights.upper).append("],")
                    sb.append("\"support\":{")
                    val probes = listOf(
                        320 to 240, 640 to 480, 1280 to 720, 1920 to 1080,
                        2560 to 1440, 3840 to 2160, 4096 to 2160
                    )
                    probes.forEachIndexed { i, p ->
                        if (i > 0) sb.append(",")
                        val ok = try { v.isSizeSupported(p.first, p.second) } catch (e: Exception) { false }
                        sb.append("\"").append(p.first).append("x").append(p.second)
                            .append("\":").append(ok)
                    }
                    sb.append("},")
                    val f1080 = try {
                        val r = v.getSupportedFrameRatesFor(1920, 1080)
                        "[${r.lower},${r.upper}]"
                    } catch (e: Exception) { "null" }
                    val f4k = try {
                        val r = v.getSupportedFrameRatesFor(3840, 2160)
                        "[${r.lower},${r.upper}]"
                    } catch (e: Exception) { "null" }
                    sb.append("\"fps1080\":").append(f1080).append(",")
                    sb.append("\"fps4k\":").append(f4k).append(",")
                    val br = try {
                        val r = v.bitrateRange
                        "[${r.lower},${r.upper}]"
                    } catch (e: Exception) { "null" }
                    sb.append("\"bitrate\":").append(br)
                    sb.append("}")
                }
            }
        } catch (e: Exception) {
            sb.append("],\"error\":\"").append((e.message ?: "unknown").replace("\"", "'"))
            sb.append("\"}")
            sendJson(out, 500, sb.toString()); return
        }
        sb.append("]}")
        sendJson(out, 200, sb.toString())
    }

    private fun sendState(out: OutputStream) {
        val resList = CameraState.supportedResolutions.joinToString(",") {
            "{\"w\":${it.width},\"h\":${it.height}}"
        }
        // 本机所有可访问地址（IPv4 + IPv6），页面上列出来方便别的设备直连。
        // 走 30 秒缓存 —— 这是被 1.5 秒轮询打的热路径，不能再每次全量枚举网卡。
        val addrs = cachedAddrObjects()
        // RTSP 端口也报给前端，让控制台直接给出 rtsp:// 地址
        val rtspPort = 8554
        val addrJson = addrs.joinToString(",") { a ->
            "{\"ip\":\"${a.ip}\",\"iface\":\"${a.iface}\"," +
                    "\"v6\":${a.isIpv6},\"linkLocal\":${a.linkLocal}," +
                    "\"url\":\"${NetworkUtils.urlFor(a, port)}\"}"
        }
        val cur = CameraState.resolution
        val body = buildString {
            append("{")
            append("\"running\":${running.get()},")
            append("\"ready\":${controller.isReady()},")
              append("\"camera2Engine\":${controller.isCamera2Engine()},")
            append("\"frameSeq\":${FrameBuffer.frameSeq},")
            append("\"clients\":${clientCount.get()},")
            CameraState.resolutionFallback?.let {
                append("\"resolutionFallback\":\"${it.replace("\\", "\\\\").replace("\"", "\\\"")}\",")
            }
            append("\"lens\":\"${CameraState.describeLens()}\",")
            append("\"lensCode\":${CameraState.lensFacing},")
            append("\"hasFront\":${CameraState.hasFrontCamera},")
            append("\"hasBack\":${CameraState.hasBackCamera},")
            append("\"resolution\":\"${CameraState.describeResolution(cur)}\",")
            append("\"resolutionW\":${cur?.width ?: 0},")
            append("\"resolutionH\":${cur?.height ?: 0},")
            /* 编码器真实输出。和 resolutionW/H 可能不同 —— 超过 1920x1080
               会被等比例缩下来，所以用户选 3840x2160 时这里报 1920x1080。 */
            append("\"encW\":${CameraState.encoderWidth},")
            append("\"encH\":${CameraState.encoderHeight},")
            // 实际出图尺寸：CameraX 可能把请求值 fallback 到别的档位，
            // 页面必须显示这个真实值，否则用户会以为设置没生效
            append("\"actualW\":${FrameBuffer.actualWidth},")
            append("\"actualH\":${FrameBuffer.actualHeight},")
            // 可调参数
            append("\"exposure\":${CameraState.exposureIndex},")
            append("\"minExposure\":${CameraState.minExposure},")
            append("\"maxExposure\":${CameraState.maxExposure},")
            append("\"zoom\":${CameraState.zoomRatio},")
            append("\"maxZoom\":${CameraState.maxZoomRatio},")
            append("\"torch\":${CameraState.torchOn},")
            append("\"hasTorch\":${CameraState.hasTorch},")
            append("\"mirror\":${CameraState.mirror},")
            // 省电状态
            append("\"paused\":${CameraState.isStopped},")
            append("\"idlePaused\":${CameraState.pausedForIdle},")
            /* 暂停时不能再报暂停前的帧率。FrameBuffer.fps 只在收到新帧时更新，
               省电暂停后它停在最后那个值上，前端看到 25fps 会以为还在出帧。 */
            append("\"fps\":${if (CameraState.isStopped) 0f else FrameBuffer.fps},")
            append("\"manualPaused\":${CameraState.manualPaused},")
            // 观看者 = MJPEG 客户端 + RTSP 会话，前端显示的数才是真的「几个人在看」
            append("\"videoClients\":${videoClientCount.get() + (controller.rtspClientCount())},")
            append("\"addresses\":[$addrJson],")
            append("\"port\":$port,")
            append("\"rtspPort\":$rtspPort,")
            append("\"authRequired\":${AuthManager.isEnabled()},")
            append("\"quality\":${CameraState.jpegQuality},")
            append("\"fpsLimit\":${CameraState.fpsLimit},")
            append("\"fixedFps\":${CameraState.fixedFps},")
            append("\"fpsRanges\":${CameraState.fpsRanges.joinToString(",", "[", "]") { "[${it[0]},${it[1]}]" }},")
            append("\"awb\":${CameraState.awbMode},")
            append("\"af\":${CameraState.afMode},")
            append("\"iso\":${CameraState.iso},")
            append("\"minIso\":${CameraState.minIso},")
            append("\"maxIso\":${CameraState.maxIso},")
            append("\"shutterUs\":${CameraState.exposureTimeNs / 1000},")
            append("\"night\":${CameraState.nightMode},")
            append("\"h264\":${CameraState.h264Enabled},")
            append("\"bitrate\":${CameraState.h264Bitrate},")
            append("\"adaptive\":${controller.isAdaptiveBitrate()},")
            append("\"rtspEnabled\":${CameraState.rtspEnabled},")
            append("\"rtspTunnelEnabled\":${CameraState.rtspTunnelEnabled},")
            append("\"rtspTunnelClients\":${controller.rtspTunnelClientCount()},")
            // P2-C：RTSP 分发段统计上屏（encFps/kbps/qDepth/qMax/vDrop/aDrop）
            append("\"rtspStats\":${controller.rtspStatsJson()},")
            append("\"audioEnabled\":${CameraState.audioEnabled},")
            append("\"audioRunning\":${CameraState.audioRunning},")
            append("\"webrtcEnabled\":${controller.webrtcEnabled()},")
            append("\"audioSampleRate\":${CameraState.audioSampleRate},")
            append("\"gop\":${CameraState.h264GopSeconds},")
            append("\"h264Ready\":${controller.isH264Ready()},")
            // P2-18: 暴露真实 codec hex（从当前 SPS 算），前端 MSE 用它拼 MIME
            append("\"codecHex\":\"${Fmp4Muxer.codecHexFromSps(controller.getSpsPps())}\",")
            append("\"supported\":[$resList]")
            append("}")
        }
        sendJson(out, 200, body)
    }

    private fun sendJson(out: OutputStream, code: Int, body: String) {
        val status = when (code) {
            200 -> "200 OK"
            400 -> "400 Bad Request"
            405 -> "405 Method Not Allowed"
            else -> "$code OK"
        }
        val bytes = body.toByteArray()
        val header = buildString {
            append("HTTP/1.1 $status\r\n")
            append("Content-Type: application/json; charset=utf-8\r\n")
            append("Content-Length: ${bytes.size}\r\n")
            append("Cache-Control: no-store, no-cache, must-revalidate, max-age=0\r\n")
            append("Pragma: no-cache\r\n")
            append("Connection: close\r\n")
            append("\r\n")
        }
        out.write(header.toByteArray())
        out.write(bytes)
    }


    // ─────────────────────────── 登录页 ───────────────────────────

    /** WebRTC 观看端：浏览器原生 RTCPeerConnection，零依赖。 */
    private fun sendWebRtcPage(out: OutputStream) {
        /* 复用完整主控制台 UI，只把视频画面区换成 WebRTC 播放。
           做法：对 CONTROL_PAGE 做几处运行时字符串替换，不改动原常量。 */
        var page = CONTROL_PAGE

        // 1) 禁用自动切 H.264/MSE（WebRTC 模式下不建 MSE 流）
        page = page.replace("var msePref = null;", "var msePref = '0';")

        // 2) 把 MJPEG 的 <img id="video"> 换成 WebRTC 的 <video id="video">
        page = page.replace(
            "<img id=\"video\" src=\"/video\" alt=\"stream\" style=\"display:none\">",
            "<video id=\"video\" playsinline muted autoplay style=\"display:block;width:100%;height:100%;object-fit:contain;background:#000\"></video>"
        )

        // 3) 注入 WebRTC 脚本（放在 body 结束前，此时页面元素和主脚本都已就绪）
        val inject = buildString {
            append("<script>")
            append("/* WebRTC 模式：接管画面区，复用主控制台全部控制 */")
            append("(function(){")
            append("var v=document.getElementById('video');")
            append("var pc=null,remoteMs=null,iceTimer=null;")
            append("var seenIce={};  /* 非破坏 ICE 后：服务端候选保留，本地按 sdp 去重，避免重复 add */")
            append("function setBadge(t){var b=document.getElementById('codecBadge');if(b){b.textContent=t;b.classList.remove('h264')}}")
            append("function log(t){var s=document.getElementById('status');if(s)s.textContent=t}")
            append("/* 拦截 video.src 赋值：主控制台会写 src='/video'，WebRTC 下忽略 */")
            append("if(v){try{Object.defineProperty(v,'src',{get:function(){return ''},set:function(){}})}catch(e){}}")
            append("function stopWrtc(){if(iceTimer){clearInterval(iceTimer);iceTimer=null}if(pc){try{pc.close()}catch(e){}pc=null}remoteMs=null;seenIce={};if(v)v.srcObject=null;setBadge('WebRTC')}")
            append("/* 比例跟随 WebRTC 实际流：主脚本写的摄像头分辨率比例（如 4:3）跟流不一致会把画面变形/放大。持续纠正对抗主脚本 pollStatus 的写回 */")
            append("function fixAspect(){if(!v||!v.videoWidth)return;var st=document.getElementById('stage');if(st){var ar=v.videoWidth+' / '+v.videoHeight;if(st.style.aspectRatio!==ar)st.style.aspectRatio=ar;v.style.objectFit='contain';}}")
            append("function startWrtc(){")
            append("  if(typeof resetGesture==='function')resetGesture();  /* 清掉 MJPEG 时代残留的手势缩放，否则 WebRTC 画面被放大 */")
            append("  stopWrtc();")
            append("  pc=new RTCPeerConnection({iceServers:[{urls:'stun:stun.l.google.com:19302'},{urls:'stun:stun.miwifi.com'}]});")
            append("  window.__wrtcPc=pc;  /* 诊断用：控制台可 getStats */");
            append("  pc.addTransceiver('video',{direction:'recvonly'});")
            append("  pc.addTransceiver('audio',{direction:'recvonly'});")
            append("  pc.ontrack=function(e){if(!remoteMs)remoteMs=new MediaStream();if(!remoteMs.getTracks().some(function(t){return t.id===e.track.id}))remoteMs.addTrack(e.track);if(v){v.srcObject=remoteMs;v.play().catch(function(){})}setBadge('WebRTC');fixAspect();};")
            append("  var wrtcRetry=window.__wrtcRetry||0;")
            append("  pc.oniceconnectionstatechange=function(){if(!pc)return;var s=pc.iceConnectionState;if(s==='connected'||s==='completed'){window.__wrtcRetry=0;log('WebRTC 已连接');return;}if(s==='failed'){log('ICE 失败，自动重连中…');try{pc.close()}catch(e){}pc=null;if(iceTimer){clearInterval(iceTimer);iceTimer=null}wrtcRetry++;window.__wrtcRetry=wrtcRetry;if(wrtcRetry<=3){setTimeout(function(){startWrtc()},1500)}else{log('连接失败，刷新页面重试')}}else if(s==='disconnected'){log('连接中断，等待恢复…')}};")
            append("  pc.onicecandidate=function(e){if(e.candidate){fetch('/api/webrtc/ice',{method:'POST',credentials:'same-origin',headers:{'Content-Type':'application/json'},body:JSON.stringify({candidate:e.candidate.candidate,sdpMid:e.candidate.sdpMid,sdpMLineIndex:e.candidate.sdpMLineIndex})}).catch(function(){})}};")
            append("  pc.createOffer().then(function(o){return pc.setLocalDescription(o).then(function(){return fetch('/api/webrtc/offer',{method:'POST',credentials:'same-origin',headers:{'Content-Type':'application/json'},body:JSON.stringify({sdp:o.sdp})}).then(function(r){return r.json()})})}).then(function(r){")
            append("    if(r.error)throw new Error(r.error);")
            append("    return pc.setRemoteDescription({type:'answer',sdp:r.answer});")
            append("  }).then(function(){")
            append("    setBadge('WebRTC');")
            append("    iceTimer=setInterval(function(){fetch('/api/webrtc/ice',{credentials:'same-origin'}).then(function(r){return r.json()}).then(function(arr){if(Array.isArray(arr))arr.forEach(function(c){if(!pc||!c.candidate||seenIce[c.candidate])return;seenIce[c.candidate]=1;pc.addIceCandidate(c).catch(function(){})})}).catch(function(){})},600);fetch('/api/webrtc/ice',{credentials:'same-origin'}).then(function(r){return r.json()}).then(function(arr){if(Array.isArray(arr))arr.forEach(function(c){if(!pc||!c.candidate||seenIce[c.candidate])return;seenIce[c.candidate]=1;pc.addIceCandidate(c).catch(function(){})})}).catch(function(){});")
            append("  }).catch(function(e){log('WebRTC错误: '+e.message)})")
            append("}")
            append("setBadge('WebRTC');")
            append("/* 编码按钮改为 WebRTC 重连；持续纠正徽章（主脚本 updateCodecUi 会覆盖） */")
            append("var mb=document.getElementById('btnMse');")
            append("if(mb){mb.onclick=function(){startWrtc()};mb.classList.remove('codec-on')}")
            append("/* WebRTC 模式下去掉无效按钮：编码切换/麦克风/MJPEG复制/快照复制 */")
            append("function hideUseless(){")
            append("  ['btnMse','btnAudio'].forEach(function(id){var e=document.getElementById(id);if(e)e.style.display='none'});")
            append("  document.querySelectorAll('button').forEach(function(b){")
            append("    var oc=b.getAttribute('onclick')||'';")
            append("    if(oc.indexOf(\"copyLink('/video')\")>=0||oc.indexOf(\"copyLink('/snapshot.jpg')\")>=0)b.style.display='none'")
            append("  })")
            append("}")
            append("hideUseless();")
            append("setInterval(function(){setBadge('WebRTC');if(mb){mb.textContent='WebRTC';mb.title='当前播放：WebRTC — 点击重连';mb.classList.remove('codec-on')}fixAspect();},500);")
            append("/* 覆盖 toggleStream：暂停/恢复改为暂停 WebRTC 推流由服务端处理，画面区 keeps srcObject */")
            append("setTimeout(startWrtc,600);")
            append("window.__wrtcStart=startWrtc;window.__wrtcStop=stopWrtc;")
            append("})();")
            append("</script>")
        }
        page = page.replace("</body>", inject + "</body>")

        val html = page.replace("<html lang=\"zh-CN\">", "<html lang=\"zh-CN\"$themeHtmlAttr>")
        val bytes = html.toByteArray(Charsets.UTF_8)
        val header = buildString {
            append("HTTP/1.1 200 OK\r\n")
            append("Content-Type: text/html; charset=utf-8\r\n")
            append("Content-Length: ${bytes.size}\r\n")
            append("Cache-Control: no-store\r\n")
            append("Connection: close\r\n\r\n")
        }
        out.write(header.toByteArray())
        out.write(bytes)
        out.flush()
    }

        private fun sendLoginPage(out: OutputStream, error: String?) {
        val bytes = LOGIN_PAGE.replace("<html lang=\"zh-CN\">", "<html lang=\"zh-CN\"$themeHtmlAttr>").toByteArray()
        val header = buildString {
            append("HTTP/1.1 200 OK\r\n")
            append("Content-Type: text/html; charset=utf-8\r\n")
            append("Content-Length: ${bytes.size}\r\n")
            append("Cache-Control: no-store\r\n")
            append("Connection: close\r\n")
            append("\r\n")
        }
        out.write(header.toByteArray())
        out.write(bytes)
    }

    private val LOGIN_PAGE = """
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,viewport-fit=cover">
<meta name="theme-color" content="#0a0e14">
<title>CamStream 登录</title>
<style>
@font-face{font-family:CamIcon;src:url('fonts/material_icons.ttf') format('truetype');font-display:block}
  *{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
  /* Ant Design Token（暗色）—— 与控制台同一套，改一处两边一致 */
  :root{
    --bg:#000000; --surface:#141414; --surface2:#1f1f1f; --border:#424242;             /* 对齐 App UiKit.BORDER dark */
  --error:#FF7875;              /* 对齐 App UiKit.ERROR dark */
    --text:rgba(255,255,255,.85); --text2:rgba(255,255,255,.65); --text3:rgba(255,255,255,.45);
    --accent:#1668DC; --accent-hover:#3c89e8; --accent-glow:rgba(22,104,220,.35);
    /* 登录错误文字必须走语义变量，否则亮色主题下是一块看不清的浅红 */
    --danger-fg:#f08a8c;
    /* Ant 主按钮是纯色，不是渐变 */
    --btn-bg:#1668DC;
    --btn-bg-hover:#3c89e8;
    --btn-text:rgba(255,255,255,.95); --tap:44px;
    --radius-sm:2px; --r:4px; --radius-lg:6px; --r-lg:8px;
    --fs-xs:12px; --fs-sm:14px; --fs-md:16px; --fs-lg:20px;
  }
  /* 亮色主题：与控制台同一套语义变量，跟随原生 App / 系统主题 */
  [data-theme="light"]{
    --bg:#F5F5F5; --surface:#FFFFFF; --surface2:#FAFAFA; --border:#D9D9D9;
    --error:#CF1322;              /* 对齐 App UiKit.ERROR light */
    --text:rgba(0,0,0,.88); --text2:rgba(0,0,0,.65); --text3:rgba(0,0,0,.60);
    --accent:#0958D9; --accent-hover:#1677FF; --accent-glow:rgba(22,119,255,.22);
    --danger-fg:#CF1322;
    --btn-bg:#0958D9;
    --btn-bg-hover:#1677FF;
    --btn-text:rgba(255,255,255,.95);
  }
  html,body{height:100%;margin:0}
  html{color-scheme:dark}
  html[data-theme="light"]{color-scheme:light}
  body{background:var(--bg);color:var(--text);display:flex;align-items:center;justify-content:center;padding:22px;
       font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",system-ui,"PingFang SC",sans-serif,CamIcon}
  .card{width:100%;max-width:350px;background:var(--surface);border:1px solid var(--border);
        border-radius:var(--r-lg);padding:30px 26px;position:relative;
        box-shadow:0 6px 16px 0 rgba(0,0,0,.32),0 3px 6px -4px rgba(0,0,0,.48),0 9px 28px 8px rgba(0,0,0,.20);
        animation:rise .45s cubic-bezier(.2,.9,.3,1.1)}
  @keyframes rise{from{opacity:0;transform:translateY(16px) scale(.97)}to{opacity:1;transform:none}}
  .theme-btn{position:absolute;top:8px;right:8px;width:var(--tap);height:var(--tap);min-height:var(--tap);
             padding:0;margin:0;background:transparent;border:1px solid transparent;border-radius:var(--r-lg);
             color:var(--text2);font-size:17px;box-shadow:none}
  .theme-btn:hover:not(:disabled){background:var(--surface2);border-color:var(--border);
             color:var(--text);box-shadow:none}
  .theme-btn:active{transform:scale(.92)}
  .ico{width:54px;height:54px;margin:0 auto 16px;border-radius:var(--radius-lg);
       background:linear-gradient(145deg,#3c89e8,var(--accent));display:flex;align-items:center;
       justify-content:center;font-size:26px;
       box-shadow:none}
  h1{margin:0 0 6px;font-size:19px;font-weight:650;text-align:center;letter-spacing:.2px;color:var(--text)}
  .sub{margin:0 0 24px;font-size:12.5px;color:var(--text2);text-align:center;line-height:1.5}
  label{display:block;font-size:11.5px;color:var(--text2);margin-bottom:7px;font-weight:550}
  input{width:100%;background:var(--surface2);border:1px solid var(--border);border-radius:var(--r);
        padding:13px 15px;font-size:17px;color:var(--text);font-family:inherit;
        letter-spacing:3px;text-align:center;outline:none;transition:.18s;
        -webkit-appearance:none;min-height:var(--tap)}
  input:focus{border-color:var(--accent);background:var(--surface2);
               box-shadow:0 0 0 3px var(--accent-glow)}
  input::placeholder{color:var(--text3);letter-spacing:normal;font-size:13px}
  button{width:100%;margin-top:16px;background:var(--btn-bg);color:var(--btn-text);
         border:none;border-radius:var(--r);padding:13px;font-size:14.5px;min-height:var(--tap);
         font-weight:650;cursor:pointer;font-family:inherit;transition:.16s;
         box-shadow:0 2px 6px rgba(22,104,220,.22)}
  button:hover:not(:disabled){background:var(--btn-bg-hover)}
  button:active:not(:disabled){transform:scale(.975)}
  button:disabled{opacity:.5;cursor:not-allowed}
  .pwd-wrap{position:relative}
  .pwd-wrap input{padding-right:52px}
  .eye-btn{position:absolute;right:2px;top:50%;transform:translateY(-50%);
           width:44px;height:44px;min-height:44px;padding:0;margin:0;
           background:transparent;border:0;border-radius:var(--r-lg);color:var(--text3);
           font-size:18px;display:flex;align-items:center;justify-content:center;box-shadow:none}
  .eye-btn:hover:not(:disabled){background:var(--surface2);color:var(--text);box-shadow:none}
  .err{margin-top:14px;padding:10px 13px;border-radius:var(--r-lg);font-size:12.5px;
       background:rgba(239,68,68,.13);border:1px solid rgba(239,68,68,.35);
       color:var(--danger-fg);display:none;text-align:center}
  .err.show{display:block;animation:shake .35s}
  @keyframes shake{0%,100%{transform:translateX(0)}25%{transform:translateX(-7px)}75%{transform:translateX(7px)}}
  .foot{margin-top:20px;padding-top:16px;border-top:1px solid var(--border);
        font-size:11px;color:var(--text2);text-align:center;line-height:1.6}
  .foot b{color:var(--text)}
</style>
</head>
<body>
<div class="card">
  <button type="button" class="theme-btn" id="themeBtn" onclick="toggleTheme()"
          title="切换深色 / 亮色主题" aria-label="切换深色或亮色主题"></button>
  <div class="ico"></div>
  <h1>CamStream</h1>
  <p class="sub">此设备已启用访问保护<br>请输入手机 App 上显示的访问密码</p>

  <label for="pwd">访问密码</label>
  <div class="pwd-wrap">
    <input type="password" id="pwd" inputmode="numeric" autocomplete="current-password"
           placeholder="请输入密码" aria-label="访问密码" autofocus>
    <button type="button" class="eye-btn" id="pwdEye" onclick="togglePwd('pwd','pwdEye')"
            aria-label="显示密码" aria-pressed="false"></button>
  </div>

  <button id="btn" onclick="doLogin()">进入控制台</button>
  <div class="err" id="err">密码错误，请重试</div>

  <div class="foot">
    在手机上打开 CamStream App<br>
    界面下方会显示<b>访问密码</b>
  </div>
</div>

<script>
/* 密码显示/隐藏：44x44 眼睛按钮，aria-pressed 同步状态。
   内嵌在 Kotlin raw string 里，JS 一律字符串拼接，不能用美元符号模板语法 */
function togglePwd(inputId, btnId) {
  var i = document.getElementById(inputId);
  var b = document.getElementById(btnId);
  if (!i) return;
  var show = i.type === 'password';
  i.type = show ? 'text' : 'password';
  if (b) {
    b.textContent = show ? '' : '';
    b.setAttribute('aria-label', show ? '隐藏密码' : '显示密码');
    b.setAttribute('aria-pressed', show ? 'true' : 'false');
  }
}
/* 主题：服务端注入的原生 App 主题优先，其次本地选择，最后跟随系统 */
var THEME_KEY = 'camstream-theme';
function systemTheme() {
  return (window.matchMedia && window.matchMedia('(prefers-color-scheme: light)').matches)
    ? 'light' : 'dark';
}
function applyTheme(mode) {
  var isLight = (mode === 'light');
  document.documentElement.setAttribute('data-theme', isLight ? 'light' : 'dark');
  var btn = document.getElementById('themeBtn');
  if (btn) {
    btn.textContent = isLight ? '' : '';
    btn.title = isLight ? '切换到深色主题' : '切换到亮色主题';
  }
  var meta = document.querySelector('meta[name=theme-color]');
  if (meta) meta.setAttribute('content', isLight ? '#f4f7fb' : '#0a0e14');
}
function toggleTheme() {
  var cur = document.documentElement.getAttribute('data-theme') || 'dark';
  var next = (cur === 'light') ? 'dark' : 'light';
  try { localStorage.setItem(THEME_KEY, next); } catch (e) {}
  document.documentElement.setAttribute('data-native-theme', '0');
  applyTheme(next);
}
(function initTheme() {
  var html = document.documentElement;
  var native = html.getAttribute('data-native-theme') === '1';
  var saved = null;
  try { saved = localStorage.getItem(THEME_KEY); } catch (e) {}
  applyTheme(native ? (html.getAttribute('data-theme') || systemTheme()) : (saved || systemTheme()));
  if (!saved && !native && window.matchMedia) {
    try {
      window.matchMedia('(prefers-color-scheme: light)').addEventListener('change', function (e) {
        var s2 = null;
        try { s2 = localStorage.getItem(THEME_KEY); } catch (err) {}
        if (!s2) applyTheme(e.matches ? 'light' : 'dark');
      });
    } catch (e) {}
  }
})();
function doLogin() {
  var pwd = document.getElementById('pwd').value.trim();
  var btn = document.getElementById('btn');
  var err = document.getElementById('err');
  if (!pwd) { showErr('请输入密码'); return; }
  btn.disabled = true;
  btn.textContent = '验证中…';
  err.className = 'err';

  fetch('/api/login?pwd=' + encodeURIComponent(pwd), { method: 'POST' })
    .then(function(r){
      if (r.ok) {
        btn.textContent = '成功，进入中…';
        location.replace('/');
      } else {
        throw new Error('bad');
      }
    })
    .catch(function(){
      showErr('密码错误，请重试');
      btn.disabled = false;
      btn.textContent = '进入控制台';
      document.getElementById('pwd').select();
    });
}
function showErr(msg) {
  var err = document.getElementById('err');
  err.textContent = msg;
  err.className = 'err show';
}
document.getElementById('pwd').addEventListener('keydown', function(e){
  if (e.key === 'Enter') doLogin();
});
</script>
</body>
</html>
"""

    // ─────────────────────────── 控制页面 ───────────────────────────

    private fun sendControlPage(out: OutputStream) {
        val bytes = CONTROL_PAGE.replace("<html lang=\"zh-CN\">", "<html lang=\"zh-CN\"$themeHtmlAttr>").toByteArray()
        val header = buildString {
            append("HTTP/1.1 200 OK\r\n")
            append("Content-Type: text/html; charset=utf-8\r\n")
            append("Content-Length: ${bytes.size}\r\n")
            append("Cache-Control: no-cache\r\n")
            append("Connection: close\r\n")
            append("\r\n")
        }
        out.write(header.toByteArray())
        out.write(bytes)
    }

    private val CONTROL_PAGE = """
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,viewport-fit=cover">
<meta name="theme-color" content="#0a0e14">
<title>CamStream 控制台</title>
<style>
@font-face{font-family:CamIcon;src:url('fonts/material_icons.ttf') format('truetype');font-display:block}
  *{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
  /*
   * ═══ Ant Design Token（暗色）═══
   *
   * 全站只允许引用这里的变量，组件里不许再写字面色值 —— 浅色主题靠
   * [data-theme="light"] 一次性换掉整套变量，漏一个就是一块黑斑。
   *
   * 主色取 Ant 的 blue-6 暗色档 #1668DC（不是 Tailwind 的 #3b82f6）。
   * 灰度用 Ant 的十档阶：容器 #141414 / 浮层 #1f1f1f / 描边 #303030。
   * 文字三档用 Ant 的透明度方案（85% / 65% / 45%），比写死灰值在
   * 不同底色上更稳。
   *
   * 圆角阶梯 2/4/6/8 —— Ant 的规定是「小元素 2、控件 4、卡片 6、
   * 浮层 8」。原来 9 种乱值（3/5/7/10/11/13px）全部归入这四档。
   */
  :root{
    /* ── 底色 ── */
    --bg:#000000; --surface:#141414; --surface2:#1f1f1f; --border:#303030;
    /* ── 文字三档 ── */
    --text:rgba(255,255,255,.85); --text2:rgba(255,255,255,.65); --text3:rgba(255,255,255,.45);
    /* ── 品牌色（Ant blue-6 暗色档）── */
    --accent:#1668DC; --accent-hover:#3c89e8; --accent-active:#1554ad;
    --accent-glow:rgba(22,104,220,.35);
    /* ── 功能色（Ant 暗色档）── */
    --success:#49AA19; --warn:#D89614; --danger:#DC4446;
    /* ── 触控与节奏：最小可点 44px，间距 8，圆角四档 ── */
    --tap:44px; --gap:8px;
    --radius-sm:2px; --r:4px; --radius-lg:6px; --r-lg:8px;
    /* ── 字号阶梯（Ant：12/14/16/20/24/30/38）── */
    --fs-xs:12px; --fs-sm:14px; --fs-md:16px; --fs-lg:20px; --fs-xl:24px;
    --ease:cubic-bezier(.4,0,.2,1);
    /* 组件语义色。所有组件只能引用这些，不能写字面色值 ——
       否则亮色主题得逐个组件覆盖，漏一个就是一块黑斑。 */
    /* 原来这里写的是 --btn-bg:var(--btn-bg) —— 自引用，解析结果是
       invalid，等于没定义。补上实值。 */
    --btn-bg:#1f1f1f;
    --btn-bg-hover:#2a2a2a;
    --btn-border:#424242;
    --btn-text:rgba(255,255,255,.88);
    --on-bg:rgba(22,104,220,.16);
    --on-bg-hover:rgba(22,104,220,.24);
    --on-border:rgba(22,104,220,.55);
    --on-text:#7cb2f5;
    --success-fg:#8cd46a;
    --warn-fg:#e8b339;
    --danger-fg:#f08a8c;
    /* 同样是自引用，补实值 */
    --header-bg:#141414;
    --panel-bg:rgba(20,20,20,.78);
    --sheet-bg:rgba(20,20,20,.90);
    --track:#2a2a2a;
    --card-bg:#141414;
    --card-border:#303030;
    --shadow:0 6px 16px 0 rgba(0,0,0,.32),0 3px 6px -4px rgba(0,0,0,.48),0 9px 28px 8px rgba(0,0,0,.20);
    --shadow-lg:0 9px 28px 8px rgba(0,0,0,.25),0 6px 16px 0 rgba(0,0,0,.40),0 3px 6px -4px rgba(0,0,0,.55);
    --hairline:rgba(36,44,56,.65);
    --overlay:rgba(0,0,0,.55);
    /* 浮在视频上的面板：深色主题下视频偏暗，字要提亮一档才读得清 */
    --panel-text:#aab8ca;
    --panel-text-hi:#dbeafe;
    --panel-label:#b6c2d2;
  }

  /* ── 亮色主题 ──
     深色版是主视觉，亮色用于白天户外、投屏、以及不喜欢深色界面的用户。
     所有前景色按 WCAG AA（正文 4.5:1）重新校准过：
       --text  #0f172a on #ffffff = 17.9:1
       --text2 #475569 on #ffffff =  7.6:1
       --text3 #64748b on #ffffff =  4.8:1
     强调色从 #3b82f6 压深到 #2563eb —— 同一个蓝在白底上会显得发灰、对比不足。 */
  [data-theme="light"]{
    /* Ant Design Token（亮色）—— 变量名与暗色完全对齐，只换值 */
    --error:#CF1322;   /* 对齐 App UiKit.ERROR light */
    --bg:#F5F5F5; --surface:#FFFFFF; --surface2:#FAFAFA; --border:#D9D9D9;
    --text:rgba(0,0,0,.88); --text2:rgba(0,0,0,.65); --text3:rgba(0,0,0,.60);
    --accent:#0958D9; --accent-hover:#1677FF; --accent-active:#0958d9;
    --accent-glow:rgba(22,119,255,.22);
    --success:#52C41A; --warn:#FAAD14; --danger:#FF4D4F;
    --btn-bg:#FFFFFF;
    --btn-bg-hover:#FAFAFA;
    --btn-border:#D9D9D9;
    --btn-text:rgba(0,0,0,.88);
    --on-bg:rgba(22,119,255,.10);
    --on-bg-hover:rgba(22,119,255,.16);
    --on-border:rgba(22,119,255,.45);
    --on-text:#0958D9;
    --success-fg:#237804;
    --warn-fg:#AD6800;
    --danger-fg:#CF1322;
    --header-bg:#FFFFFF;
    --panel-bg:rgba(255,255,255,.88);
    --sheet-bg:rgba(255,255,255,.94);
    --track:#F0F0F0;
    --card-bg:#FAFAFA;
    --card-border:#F0F0F0;
    --shadow:0 6px 16px 0 rgba(0,0,0,.08),0 3px 6px -4px rgba(0,0,0,.12),0 9px 28px 8px rgba(0,0,0,.05);
    --shadow-lg:0 9px 28px 8px rgba(0,0,0,.05),0 6px 16px 0 rgba(0,0,0,.08),0 3px 6px -4px rgba(0,0,0,.12);
    --hairline:#F0F0F0;
    --overlay:rgba(0,0,0,.60);
    --panel-text:rgba(0,0,0,.65);
    --panel-text-hi:rgba(0,0,0,.88);
    --panel-label:rgba(0,0,0,.65);
  }
  /* 主题切换时整页过渡，避免"闪一下白" */
  html{color-scheme:dark}
  html[data-theme="light"]{color-scheme:light}
  /* 亮色下 emoji 图标（）在浅色底上偏淡，轻微加饱和提高辨识度 */
  html[data-theme="light"] .tab,
  html[data-theme="light"] button{filter:saturate(1.12)}
  /* 视频舞台内的浮层（H.264 角标/全屏键）始终压在深色画面上，不要被亮色主题影响 */
  html[data-theme="light"] .stage button,
  html[data-theme="light"] .stage .codec-badge,
  html[data-theme="light"] .stage .zoom-badge{filter:none}
  html,body{height:100%;margin:0}
  body{background:var(--bg);color:var(--text);
       font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",system-ui,"PingFang SC",sans-serif,CamIcon;
       display:flex;flex-direction:column;height:100vh;overflow:hidden}
  @supports (height:100dvh){body{height:100dvh}}

  /* ── 顶栏 ── */
  header{display:flex;align-items:center;justify-content:space-between;gap:12px;
         padding:11px 16px;background:var(--header-bg);
         border-bottom:1px solid var(--border);flex:0 0 auto;
         box-shadow:0 1px 12px rgba(0,0,0,.35)}
  .brand{display:flex;align-items:center;gap:9px;font-size:var(--fs-md);font-weight:650;letter-spacing:.2px;
         white-space:nowrap;flex:0 0 auto;min-width:0}
  /* 主题切换：图标按钮，44x44 触控 */
  .theme-btn{width:var(--tap);height:var(--tap);padding:0;font-size:var(--fs-md);
             background:transparent;border:1px solid transparent;border-radius:var(--r-lg);
             color:var(--text2);flex:0 0 auto}
  .theme-btn:hover:not(:disabled){background:var(--surface2);border-color:var(--border);
             color:var(--text);box-shadow:none}
  .theme-btn:active:not(:disabled){transform:scale(.92)}
  .dot{width:9px;height:9px;border-radius:50%;background:var(--success);
       box-shadow:0 0 0 3px rgba(73,170,25,.16),0 0 9px rgba(16,185,129,.7);
       transition:.3s}
  .dot.off{background:var(--danger);box-shadow:0 0 0 3px rgba(239,68,68,.15),0 0 9px rgba(239,68,68,.7)}
  .dot.idle{background:var(--warn);box-shadow:0 0 0 3px rgba(245,158,11,.15),0 0 9px rgba(245,158,11,.7);
            animation:pulse 2s ease-in-out infinite}
  /* 状态徽章：颜色之外必须有文字，色盲用户和强光下的屏幕都靠它 */
  .live-tag{font-size:var(--fs-xs);font-weight:700;padding:3px 8px;border-radius:var(--radius-lg);letter-spacing:.2px;
            white-space:nowrap;flex:0 0 auto;align-self:center;
            background:rgba(16,185,129,.16);color:var(--success-fg);border:1px solid rgba(16,185,129,.4);
            transition:background .2s,color .2s,border-color .2s}
  .live-tag.off{background:rgba(239,68,68,.16);color:var(--danger-fg);border-color:rgba(239,68,68,.4)}
  .live-tag.idle{background:rgba(245,158,11,.16);color:var(--warn-fg);border-color:rgba(245,158,11,.4)}
  /* 开/关按钮加勾，避免"蓝色=开还是关"要靠猜 */
  button.on::before{content:" ";font-weight:900;opacity:.9}
  @keyframes pulse{0%,100%{opacity:1}50%{opacity:.45}}
  .stats{display:flex;gap:14px;font-size:var(--fs-xs);color:var(--text2);font-variant-numeric:tabular-nums;
         align-items:center;white-space:nowrap;flex:0 1 auto;overflow:hidden}
  /* 每一项都不可断行，「2 位观众」被压成两行会很丑 */
  .stats span{white-space:nowrap;display:inline-flex;align-items:baseline;gap:3px}
  .stats b{color:var(--text);font-weight:650;font-size:var(--fs-xs)}

  /* ── 主体 ── */
  /* main 只当定位容器：视频占满整个区域，Tab 面板浮在它上面 */
  /* 视频在 header 和底部浮层之间垂直居中。
     16:9 的画面在 390 宽的手机上最高只能到 210px，而可用区有约 489px，
     必然会剩空间。居中让这部分留白均分到上下两侧（各约 140px），
     比全部堆在视频和面板之间更平衡。 */
  /* 底部预留 = 浮动控制面板的实际高度 + 间距，由 JS 同步（syncPanelSpace）。
     不预留的话 stage 会在整个 main 里居中，而面板 absolute 压在底部，
     结果视频紧贴面板、上方空一大块 —— 实测上下留白比是 285:1。 */
  main{position:relative;flex:1 1 auto;min-height:0;display:flex;flex-direction:column;
       justify-content:center;gap:0;max-width:1280px;width:100%;margin:0 auto;
       padding:10px;padding-bottom:var(--panel-space, 300px)}

  /* ── 视频舞台 ── */
  /* 舞台高度跟随视频真实比例（JS 写入 aspect-ratio）。
     原来写死 flex:1 撑满剩余空间，竖屏手机下 16:9 的画面被放进一个
     竖长容器，上下各留一大块纯黑 —— 画面只占中间一条，看着像"没加载"。
     用 aspect-ratio + max-height 双约束：横屏时按比例占满宽度，
     竖屏时按比例缩到高度上限内，两种情况都不留大片黑边。 */
  /* 视频区在亮色主题下也保持黑底：画面之外的黑边是"画框"，不是界面背景 */
  .stage{position:relative;flex:0 0 auto;min-height:0;background:#000;
         /* 注意：这里不能用 flex:1 —— 撑满会把 16:9 画面塞进竖长容器留出巨大黑边 */
         aspect-ratio:16/9;max-height:calc(100% - 8px);margin:0 auto;width:100%;
         border-radius:var(--r-lg);overflow:hidden;border:1px solid var(--border);
         display:flex;align-items:center;justify-content:center;
         box-shadow:inset 0 1px 0 rgba(255,255,255,.03),0 8px 32px rgba(0,0,0,.45);
         transition:border-color .25s,aspect-ratio .2s var(--ease)}
  .stage:hover{border-color:#31404f}
  .stage img{display:block;max-width:100%;max-height:100%;object-fit:contain;
             transform-origin:center center;will-change:transform;
             transition:transform .12s ease-out}
  /* 手势期间关掉过渡，跟手才不糊 */
  .stage img.grabbing{transition:none}
  /* 关键：不让浏览器抢走双指手势（否则会触发页面缩放/下拉刷新） */
  .stage{touch-action:none;-webkit-user-select:none;user-select:none}

  /* 全屏按钮（在 stage 内，全屏 main 后依然可见） */
  .fs-btn{position:absolute;top:10px;right:10px;width:var(--tap);height:var(--tap);padding:0;
          display:flex;align-items:center;justify-content:center;font-size:var(--fs-md);
          background:rgba(19,24,32,.9);backdrop-filter:blur(12px);
          border:1px solid rgba(255,255,255,.22);border-radius:var(--r-lg);
          color:#fff;cursor:pointer;opacity:.8;transition:.2s;z-index:5;
          box-shadow:0 2px 10px rgba(0,0,0,.5)}
  .stage:hover .fs-btn{opacity:1}
  .fs-btn:hover{background:rgba(59,130,246,.85);border-color:transparent;transform:scale(1.06)}
  .fs-btn:active{transform:scale(.94)}

  /* 点击对焦的视觉反馈 */
  .focus-ring{position:absolute;width:64px;height:64px;border:2px solid var(--accent);
              border-radius:var(--r-lg);opacity:0;pointer-events:none;z-index:6;
              transform:translate(-50%,-50%) scale(1.5);
              box-shadow:0 0 12px rgba(96,165,250,.7),0 0 0 1px rgba(255,255,255,.25) inset}
  .focus-ring.anim{animation:focusPop .55s ease-out}
  @keyframes focusPop{
    0%{opacity:0;transform:translate(-50%,-50%) scale(1.6)}
    35%{opacity:1;transform:translate(-50%,-50%) scale(1)}
    100%{opacity:0;transform:translate(-50%,-50%) scale(.92)}
  }

  /* 手势缩放倍率角标 */
  .zoom-badge{position:absolute;left:10px;top:10px;padding:5px 11px;border-radius:var(--r-lg);
              background:rgba(19,24,32,.88);backdrop-filter:blur(10px);
              border:1px solid rgba(255,255,255,.14);color:var(--on-text);font-size:12px;
              font-weight:650;font-variant-numeric:tabular-nums;
              opacity:0;transition:opacity .2s;pointer-events:none;z-index:5}
  .zoom-badge.show{opacity:1}
  /* 右上角常驻编码徽章：一眼看出当前在用哪种流 */
  /* 右上角：先给全屏按钮让出位置。
     .fs-btn 是 top:10px right:10px 宽 38px，徽章原来也在 right:10px，
     两者完全重叠，全屏按钮 z-index:5 直接把徽章盖住只剩左边一截" H."。
     现在右移 10+38+10=58px，排在按钮左边，互不遮挡。 */
  .codec-badge{position:absolute;right:64px;top:10px;padding:6px 11px;border-radius:var(--r-lg);
    font-size:var(--fs-xs);font-weight:600;letter-spacing:.3px;pointer-events:none;z-index:5;
    background:rgba(0,0,0,.55);backdrop-filter:blur(10px);border:1px solid rgba(255,255,255,.16);
    color:#cbd5e1;transition:all .2s;white-space:nowrap}
  .codec-badge.h264{color:var(--success-fg);border-color:rgba(16,185,129,.5);background:rgba(6,78,59,.6)}
  /* 按钮在 H.264 开启时高亮，明确"我现在用的就是这个" */
  #btnMse.codec-on{background:rgba(16,185,129,.16);border-color:rgba(16,185,129,.5);color:var(--success-fg)}

  /* 省电暂停提示 */
  .idle{position:absolute;inset:0;display:none;flex-direction:column;align-items:center;
        justify-content:center;gap:10px;background:radial-gradient(circle at 50% 45%,var(--surface2),var(--bg));
        color:var(--text2);font-size:var(--fs-sm);text-align:center;padding:24px}
  .idle.show{display:flex}
  .idle .ico{font-size:38px;opacity:.55;animation:breathe 3s ease-in-out infinite}
  @keyframes breathe{0%,100%{transform:scale(1);opacity:.5}50%{transform:scale(1.08);opacity:.85}}
  .idle .t{font-weight:600;color:var(--text);font-size:14px}
  .idle .h{font-size:var(--fs-xs);color:var(--text3)}

  /* 全屏/伪全屏态 */
  /* 全屏：整块 main 进去，视频铺满、面板浮在底部 */
  main:fullscreen,main:-webkit-full-screen{padding:0;max-width:none;background:#000;gap:0}
  main:fullscreen .stage,main:-webkit-full-screen .stage{border-radius:0;border:none;background:#000}
  main:fullscreen .tabs-panel,main:-webkit-full-screen .tabs-panel{left:14px;right:14px;bottom:14px}
  main:fullscreen .stage img,main:-webkit-full-screen .stage img,
  main:fullscreen .stage video,main:-webkit-full-screen .stage video{max-height:100vh;object-fit:contain}

  /* 降级（不支持 Fullscreen API）：main 用 fixed 铺满 */
  main.css-fs{position:fixed;inset:0;z-index:9999;padding:0;margin:0;max-width:none;background:#000}
  main.css-fs .stage{border-radius:0;border:none}
  main.css-fs .tabs-panel{left:14px;right:14px;bottom:14px}
  main.css-fs .stage img,main.css-fs .stage video{max-height:100vh;object-fit:contain}

  /* ── 状态信息条 ──
     16:9 画面在竖屏手机上按比例缩放后，上下必然剩下空间。
     与其让它空着，不如把最该被看到的三个指标放进去 ——
     用户不用点开任何面板就知道「现在是什么画质、多少码率、什么编码」。 */
  .info-strip{display:flex;gap:8px;margin:12px auto 0;width:100%;
              max-width:520px;flex:0 0 auto}
  .info-item{flex:1 1 0;min-width:0;background:var(--surface);
             border:1px solid var(--border);border-radius:var(--r);
             padding:9px 11px;display:flex;flex-direction:column;gap:2px;
             box-shadow:var(--shadow)}
  .info-item .k{font-size:var(--fs-xs);color:var(--text3);font-weight:600;letter-spacing:.3px}
  .info-item b{font-size:14px;font-weight:700;color:var(--text);
               font-variant-numeric:tabular-nums;
               white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .info-item b.hi{color:var(--success-fg)}

  /* ── 控制面板 ── */
  .panel{background:var(--surface);border:1px solid var(--border);border-radius:var(--r-lg);
         padding:13px 15px;flex:0 0 auto;box-shadow:var(--shadow)}

  .ctl{display:flex;align-items:center;gap:13px;min-height:36px}
  .ctl+.ctl{margin-top:9px;padding-top:9px;border-top:1px solid var(--hairline)}
  .ctl-label{font-size:var(--fs-sm);color:var(--text2);min-width:64px;display:flex;align-items:center;gap:5px;flex:0 0 auto}
  /* padding-right 是给滚动条留的位置：默认滚动条会吃掉内容宽度，
     数值列贴到边缘就被裁掉半个字（"+6" 只剩 "6"）*/
  /* 滑块数值原来用 --accent（Ant blue-6 #1668DC）—— 品牌色是为大色块调的，
   当正文压在小字号上不够：#1668DC 在深色面板里只有 3.68:1，达不到 4.5。
   换成 --on-text（深色 #7cb2f5 / 浅色 #073A91，两套主题各自按可读性定过）。 */
  .ctl-val{font-size:var(--fs-xs);color:var(--on-text);font-weight:650;min-width:52px;text-align:right;
           font-variant-numeric:tabular-nums;flex:0 0 auto;padding-right:8px}
  /* 夜景那行说明是提示文字，不该跟着 ctl-val 变成强调色 */
  .ctl-val.hint-muted{color:var(--text2)}

  /* 滑块 */
  .slider{-webkit-appearance:none;appearance:none;flex:1 1 auto;height:44px;min-width:70px;
          border-radius:var(--r);outline:none;cursor:pointer;
          /* 已填充部分由 JS 用 inline gradient 覆盖，这里只是兜底。
             可点区撑到 44px（WCAG 2.5.5），视觉轨道仍 6px：靠 background-size 画细线 */
          background:linear-gradient(90deg,var(--accent) 0%,var(--accent) 0%,var(--track) 0%,var(--track) 100%);
          background-size:100% 6px;background-repeat:no-repeat;background-position:center;
          transition:box-shadow .2s}
  .slider::-webkit-slider-thumb{-webkit-appearance:none;appearance:none;width:17px;height:17px;
          border-radius:50%;background:var(--accent);
          border:2px solid var(--surface);cursor:pointer;
          box-shadow:0 0 0 3px var(--accent-glow),0 2px 6px rgba(0,0,0,.4);
          transition:transform .15s,box-shadow .15s}
  .slider::-webkit-slider-thumb:hover{transform:scale(1.13);box-shadow:0 0 0 5px var(--accent-glow),0 2px 8px rgba(0,0,0,.5)}
  .slider::-webkit-slider-thumb:active{transform:scale(1.04)}
  .slider::-moz-range-thumb{width:15px;height:15px;border-radius:50%;border:2px solid var(--surface);
          background:var(--accent);cursor:pointer;
          box-shadow:0 0 0 3px var(--accent-glow)}
  .slider:disabled{opacity:.35;cursor:not-allowed}
  .slider:disabled::-webkit-slider-thumb{cursor:not-allowed;box-shadow:none}

  /* 按钮 */
  button{font-family:inherit;background:var(--btn-bg);color:var(--btn-text);
         border:1px solid var(--btn-border);border-radius:var(--r-lg);padding:10px 15px;
         /* 44px 是最小可靠触控尺寸（WCAG 2.5.5 / Apple HIG 都是这个数）。
            原来 9px 上下内距 + 12.5px 字，实际只有 36px，手指点偏率高。 */
         min-height:var(--tap);
         font-size:14px;font-weight:600;cursor:pointer;
         touch-action:manipulation;
         transition:background .16s,border-color .16s,transform .1s,box-shadow .16s;
         display:inline-flex;align-items:center;justify-content:center;gap:6px;white-space:nowrap}
  button:hover:not(:disabled){background:var(--btn-bg-hover);border-color:var(--btn-border);
         box-shadow:0 2px 10px rgba(0,0,0,.3)}
  /* 键盘用户需要看得见焦点，触摸用户不该看到多余的光圈 */
  button:focus-visible,.tab:focus-visible,select:focus-visible,
  .addr-item:focus-visible,input:focus-visible{
    outline:2px solid var(--accent);outline-offset:2px}
  button:active:not(:disabled){transform:scale(.965)}
  button:disabled{opacity:.36;cursor:not-allowed}
  button.on{background:var(--on-bg);border-color:var(--on-border);
            color:var(--on-text);box-shadow:0 0 0 1px rgba(59,130,246,.2) inset}
  button.on:hover:not(:disabled){background:var(--on-bg-hover)}
  button.danger-on{background:rgba(245,158,11,.16);border-color:rgba(245,158,11,.55);color:var(--warn-fg)}

  .row{display:flex;flex-wrap:wrap;gap:var(--gap);align-items:center}
  /* 分组标题：把「摄像头设置」和「采集输出」分开，否则 7 个按钮挤成一片 */
  .grp-title{font-size:var(--fs-xs);font-weight:700;letter-spacing:.6px;text-transform:uppercase;
             color:var(--text2);margin:2px 0 7px}
  .grp-title:not(:first-child){margin-top:10px}

  /* ── Tab 面板：浮在视频上方，可收起 ──
     原来它是视频下方的独立卡片，占掉 136px 高度。
     改成浮层后视频能吃满整个 main 区域，需要调参数时点开就行。 */
  .tabs-panel{
    position:absolute;left:16px;right:16px;bottom:16px;z-index:20;
    padding:8px 11px 10px;
    text-shadow:0 1px 3px rgba(0,0,0,.55);
    background:var(--panel-bg);
    /*
     * blur(26px) 是这一屏最贵的一笔开销：面板浮在持续刷新的视频画面上，
     * 每一帧都要对背后整块做一次大半径模糊，移动端 GPU 直接吃满，拖动
     * tab / 滚列表都会掉帧。降到 10px 视觉上几乎看不出差别（背后的画面
     * 本来就被 78% 不透明的底衬压住），帧率提升明显。
     */
    backdrop-filter:blur(10px) saturate(150%);
    -webkit-backdrop-filter:blur(10px) saturate(150%);
    border:1px solid rgba(255,255,255,.1);
    border-radius:var(--r-lg);
    box-shadow:var(--shadow-lg), 0 1px 0 rgba(255,255,255,.05) inset;
    /*
     * 高度随视口走，不再写死 215px。
     * 原来 215px 是按「设备 / 画面」两页的内容量定的，后来「服务」页塞进
     * 服务通道 + 启动行为 + 流地址 + 地址列表四块（实测 575px）、「连接」页
     * 两个列表，215px 只够露出第一块，用户看到的就是「显示不全」。
     * 改成 flex 纵向布局，由 tab-body 自己吃掉剩余高度并内部滚动。
     */
    display:flex;flex-direction:column;
    max-height:min(80vh, 680px);overflow:hidden;
    transition:max-height .28s cubic-bezier(.4,0,.2,1),
               padding .28s cubic-bezier(.4,0,.2,1),
               background .2s, box-shadow .2s;
  }
  /* 收起态：只留 Tab 栏 */
  .tabs-panel.collapsed{
    max-height:45px;min-height:45px;padding-bottom:9px;
    background:var(--sheet-bg);
  }
  .tabs-panel.collapsed .tab-body{opacity:0;pointer-events:none}
  /* 面板压在视频上，原来的 --text2 灰在这个背景下偏暗，单独提亮一档 */
  .tabs-panel .tab{color:var(--panel-text)}
  .tabs-panel .tab.active{color:var(--panel-text-hi)}
  .tabs-panel .ctl-label{color:var(--panel-label)}
  /* 系统里开了「减弱动态效果」就把所有过渡/动画关掉。
     无障碍 Severity=High：前庭功能敏感的人会被位移/缩放类动画直接弄难受。
     只压时长，保留终态，不影响任何功能。 */
  @media (prefers-reduced-motion: reduce) {
    *,*::before,*::after{
      animation-duration:.01ms !important;
      animation-iteration-count:1 !important;
      transition-duration:.01ms !important;
      scroll-behavior:auto !important;
    }
  }
  .tab-body{transition:opacity .18s}
  .tabs{display:flex;gap:5px;margin-bottom:7px;padding-bottom:6px;
        border-bottom:1px solid rgba(255,255,255,.08)}
  /* 收起/展开按钮：和 Tab 同排，靠右 */
  /* 实心蓝底：半透明底在同色系的选中 Tab 旁边会被当成装饰，认不出来是按钮 */
  .tab-fold{flex:0 0 auto;width:var(--tap);min-height:var(--tap);padding:0;font-size:16px;line-height:1;
            background:linear-gradient(180deg,var(--accent),var(--accent));
            border:1px solid var(--accent);border-radius:var(--r-lg);color:#fff;cursor:pointer;font-weight:800;
            box-shadow:0 2px 10px rgba(37,99,235,.42);
            transition:transform .28s cubic-bezier(.4,0,.2,1), filter .16s, box-shadow .16s}
  .tab-fold:hover{filter:brightness(1.14);box-shadow:0 2px 8px rgba(22,104,220,.45)}
  .tab-fold:active{transform:scale(.93)}
  .tabs-panel.collapsed .tab-fold{transform:rotate(180deg)}

  .tab{flex:1 1 0;padding:10px 8px;font-size:var(--fs-sm);font-weight:600;
       background:transparent;border:1px solid transparent;border-radius:var(--r-lg);
       color:var(--text2);cursor:pointer;transition:all .16s;min-width:0;
       min-height:var(--tap);display:flex;align-items:center;justify-content:center;
       touch-action:manipulation;
       white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .tab:hover:not(.active){background:var(--surface2);color:var(--text)}
  .tab.active{background:var(--on-bg);border-color:var(--on-border);
              color:var(--on-text);box-shadow:0 0 0 1px rgba(22,104,220,.14) inset}
  /* 固定高度而不是 min-height：账户 tab 比设备 tab 高，
     用 min-height 会让视频区随 tab 切换而抖动 */
  /*
   * max-height 交给 .tabs-panel 统一控制 —— 两层 max-height 会取小者，
   * 原来 calc(55vh - 62px) 在 437px 高的窗口里只算出 178px，比面板本身
   * 的配额还小，等于白让出一截。
   * flex:1 1 auto 让内容区吃掉面板剩余高度，min-height:0 是 flex 里
   * overflow 生效的必要条件（否则子项 min-height:auto 会撑破容器）。
   */
  .tab-body{flex:1 1 auto;min-height:0;height:auto;overflow-y:auto;overflow-x:hidden;
            scrollbar-width:thin;scrollbar-color:rgba(120,135,160,.26) transparent}
  /* 滚动条做细：默认样式有 15px 宽，会明显挤压右侧数值列 */
  .tab-body::-webkit-scrollbar{width:6px}
  .tab-body::-webkit-scrollbar-track{background:transparent}
  .tab-body::-webkit-scrollbar-thumb{background:rgba(120,135,160,.26);border-radius:var(--radius-sm)}
  .tab-body::-webkit-scrollbar-thumb:hover{background:rgba(120,135,160,.45)}
  .tab-pane{display:none;animation:fadeIn .18s ease-out;
            display:none;flex-direction:column;justify-content:center;min-height:100%}

  /* 「画面」Tab 有 10 个控件，单列排在 136px 里只能看到 3 个，翻起来太费劲。
     双列能同时看到 6 个，翻动减半。夜景那行文字长，单独占满两列。 */
  #pane-adjust{display:none;grid-template-columns:1fr 1fr;gap:2px 18px;
               align-content:center;padding-bottom:4px}
  #pane-adjust.active{display:grid}
  #pane-adjust .ctl{min-height:44px;margin:0;padding:0;border:0}
  #pane-adjust .ctl+.ctl{margin-top:0;padding-top:0;border-top:0}
  /* 标签统一宽度：不统一的话「亮度」比「H264 码率」短一截，
     两列的滑条起点不齐，看着就歪 */
  #pane-adjust .ctl-label{min-width:70px;flex:0 0 auto;font-size:var(--fs-xs);gap:4px}
  #pane-adjust .ctl-val{min-width:46px;padding-right:2px}
  #pane-adjust .slider{min-width:0}
  /* 夜景：描述文字长，横跨整行 */
  #pane-adjust .ctl:last-child{grid-column:1 / -1;border-top:1px solid var(--hairline);
                               margin-top:3px;padding-top:5px}
  .tab-pane.active{display:flex}

  /* ── 连接用户 / 历史记录 ──
     全部用 Ant token，不引入新色值：类型徽章用 accent 的半透明底，
     断开态用 text2 弱化，让「当前连接」和「历史」在扫视时区分得开。 */
  /* ── 启动行为 ──
     用 label 包住整行，点哪都能切；开关本身仍是原生 checkbox（只做外观替换），
     键盘和读屏都能用。 */
  .beh-row{display:flex;align-items:center;gap:10px;padding:7px 0;min-height:44px;
    border-bottom:1px solid var(--border);cursor:pointer}
  .beh-row:last-of-type{border-bottom:none}
  .beh-main{flex:1 1 auto;min-width:0;display:flex;flex-direction:column;gap:2px}
  .beh-name{font-size:var(--fs-sm);color:var(--text)}
  .beh-desc{font-size:var(--fs-xs);color:var(--text2)}
  /* checkbox 本体不用撑到 44（会挤掉文字），整行 label 已是 44+ 的可点热区；
     勾选框从 20 提到 22 让它在视觉上和 14px 文字成比例。 */
  .beh-row input[type=checkbox]{flex:0 0 auto;width:22px;height:22px;
    accent-color:var(--accent);cursor:pointer}
  .beh-sel{flex:0 0 auto;padding:5px 8px;border-radius:var(--r);
    background:var(--surface2);border:1px solid var(--border);
    color:var(--text);font-size:var(--fs-xs);cursor:pointer;
    min-height:44px}
  /* ── 流地址 ── */
  .stream-urls{display:flex;flex-direction:column;gap:6px}
  .su-row{display:flex;align-items:center;gap:8px;padding:5px 8px;
    background:var(--surface2);border:1px solid var(--border);border-radius:var(--r)}
  /* 原来是 accent 蓝压在 16% accent 底上，两色同源 → 深色 2.77:1、浅色更低，
     等于标签看不成。改成「浅蓝字 + 更低透明度底」，靠明度差拉开。 */
  .su-label{flex:0 0 auto;padding:2px 7px;border-radius:var(--radius-sm);
    background:rgba(22,104,220,.16);color:var(--on-text);
    font-size:var(--fs-xs);font-weight:600}
  /* 这行是「点一下复制地址」的目标，原来只有 17px 高（= 一行 12px 文字），
     手指根本按不准。撑到 44 并纵向居中，视觉高度不变、热区翻倍。 */
  .su-url{flex:1 1 auto;min-width:0;font-size:var(--fs-xs);color:var(--text2);
    font-family:ui-monospace,Menlo,Consolas,monospace;
    white-space:nowrap;overflow:hidden;text-overflow:ellipsis;cursor:pointer;
    display:flex;align-items:center;min-height:44px}
  /* min-height 28 达不到 44 的触控下限，实测点不准；宽度保持紧凑，高度撑到 44 */
  .su-copy{flex:0 0 auto;padding:3px 12px;border-radius:var(--radius-sm);
    background:var(--surface);border:1px solid var(--border);
    color:var(--text2);font-size:var(--fs-xs);cursor:pointer;min-height:44px;
    min-width:44px}
  .su-copy:active{background:var(--border)}
  .sec-head{display:flex;align-items:center;gap:8px;margin-bottom:8px}
  .sec-title{font-size:var(--fs-sm);font-weight:600;color:var(--text)}
  .sec-badge{min-width:20px;height:18px;padding:0 6px;border-radius:9px;
    background:rgba(22,104,220,.16);color:var(--accent);
    font-size:var(--fs-xs);font-weight:600;line-height:18px;text-align:center}
  .conn-clear{margin-left:auto;padding:3px 10px;border-radius:var(--radius-sm);
    background:transparent;border:1px solid var(--border);color:var(--text2);
    font-size:var(--fs-xs);cursor:pointer}
  .conn-clear:active{background:var(--surface2)}
  /*
   * 高度不能写 calc(55vh - 180px)。
   *
   * 原来那么写，在 437px 高的视口里算出 60px —— 五条连接挤在 60px 里，
   * 只看得到第一条。改成按内容走：min-height 保证至少三条可见，
   * max-height 用 min() 双向钳制（矮屏取 32vh，高屏最多 240px）。
   */
  .conn-list,.conn-hist{display:flex;flex-direction:column;gap:6px;
    min-height:150px;max-height:min(32vh,240px);overflow-y:auto}
  .conn-empty{padding:16px 0;text-align:center;color:var(--text2);
    font-size:var(--fs-xs)}
  .conn-item{display:flex;align-items:center;gap:8px;padding:8px 10px;
    background:var(--surface2);border:1px solid var(--border);
    border-radius:var(--r)}
  .conn-kind{flex:0 0 auto;padding:2px 7px;border-radius:var(--radius-sm);
    font-size:var(--fs-xs);font-weight:600;letter-spacing:.02em}
  .conn-kind.k-mjpeg{background:rgba(22,104,220,.16);color:var(--accent)}
  .conn-kind.k-fmp4{background:rgba(35,120,4,.16);color:var(--success-fg)}
  .conn-kind.k-h264{background:rgba(135,77,0,.18);color:var(--warn-fg)}
  .conn-kind.k-rtsp{background:rgba(114,46,209,.16);color:#9254de}
  .conn-main{flex:1 1 auto;min-width:0}
  .conn-ip{font-size:var(--fs-sm);color:var(--text);white-space:nowrap;
    overflow:hidden;text-overflow:ellipsis}
  .conn-sub{font-size:var(--fs-xs);color:var(--text2);margin-top:2px;
    white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .conn-elapsed{flex:0 0 auto;font-size:var(--fs-xs);color:var(--text2);
    font-variant-numeric:tabular-nums}
  /* 连接方式：跟在 IP 后面的小标签。用极轻的描边而不是填充 —— 它是
     补充说明，不该和左边的类型徽章抢视觉权重。 */
  .conn-via{display:inline-block;margin-left:6px;padding:0 5px;
    border:1px solid var(--border);border-radius:var(--radius-sm);
    font-size:10px;color:var(--text2);vertical-align:1px;white-space:nowrap}
  .conn-hist .conn-item{padding:6px 10px}
  .conn-dot{flex:0 0 auto;width:7px;height:7px;border-radius:50%}
  .conn-dot.on{background:var(--success-fg)}
  .conn-dot.off{background:var(--border)}
  .conn-time{flex:0 0 auto;font-size:var(--fs-xs);color:var(--text2);
    font-variant-numeric:tabular-nums;width:74px}
  .conn-hist .conn-main{font-size:var(--fs-xs)}
  .conn-hist .conn-ip{font-size:var(--fs-xs)}
  @keyframes fadeIn{from{opacity:0;transform:translateY(3px)}to{opacity:1;transform:none}}

  /* 账户页密码表单 */
  .pwd-form{display:flex;flex-direction:column;gap:5px}
  .pwd-form input{background:var(--surface);border:1px solid var(--border);border-radius:var(--r-lg);
                  padding:11px 12px;font-size:14px;color:var(--text);
                  font-family:inherit;outline:none;transition:.16s;width:100%;
                  min-height:var(--tap)}
  .pwd-form input:focus{border-color:var(--accent);background:var(--surface2);
                        box-shadow:0 0 0 3px var(--accent-glow)}
  .pwd-form input::placeholder{color:var(--text2);font-size:var(--fs-sm);letter-spacing:0}
  /* 密码框右侧的眼睛按钮：44x44 触控，盖在输入框内 */
  .pwd-wrap{position:relative}
  .pwd-wrap input{padding-right:52px}
  .eye-btn{position:absolute;right:2px;top:50%;transform:translateY(-50%);
           width:44px;height:44px;min-height:44px;padding:0;margin:0;
           background:transparent;border:0;border-radius:var(--r-lg);color:var(--text3);
           font-size:18px;display:flex;align-items:center;justify-content:center;box-shadow:none}
  .eye-btn:hover:not(:disabled){background:var(--surface2);border-color:transparent;
           color:var(--text);box-shadow:none}
  /* 状态读取失败后的重试按钮 */
  .link-btn{background:transparent;border:0;padding:4px 8px;min-height:var(--tap);
            color:var(--accent);font-size:12px;font-weight:700;text-decoration:underline;
            cursor:pointer;box-shadow:none}

  /* 本机地址列表 */
  .addr-hint{font-size:var(--fs-xs);color:var(--text2);line-height:1.5}
  /* 服务通道开关（RTSP 直连 / 隧道） */
  .ch-title{font-size:12px;color:var(--text2);font-weight:700;letter-spacing:.4px;
    text-transform:uppercase;margin-bottom:6px}
  .ch-row{display:flex;gap:6px;margin-bottom:5px}
  .ch-row button{font-size:var(--fs-sm);padding:10px 8px;min-height:var(--tap);border-radius:var(--r-lg);
    background:var(--btn-bg);border:1px solid var(--btn-border);color:var(--text2);
    transition:background .15s,border-color .15s,color .15s}
  .ch-row button.on{background:rgba(73,170,25,.16);border-color:var(--success);color:var(--success-fg);
    font-weight:700}
  .ch-row button.on.warn{background:rgba(216,150,20,.16);border-color:var(--warn);color:var(--warn-fg)}
  .ch-hint{font-size:12px;line-height:1.5;color:var(--text2);margin-bottom:8px}
  .ch-hint b{color:var(--text2);font-weight:600}

  .addr-list{display:none;flex-direction:column;gap:6px;
             max-height:20vh;overflow-y:auto;padding-right:2px}
  .addr-list.open{display:flex}
  .addr-more{width:100%;margin-top:2px;padding:6px 10px;min-height:36px;
    background:transparent;border:1px dashed var(--border);border-radius:var(--r);
    color:var(--text2);font-size:var(--fs-xs);cursor:pointer}
  .addr-more:hover{background:var(--surface2);color:var(--text)}
  .addr-more:active{transform:scale(.99)}
  .addr-item{display:flex;align-items:center;gap:9px;padding:8px 11px;border-radius:var(--r-lg);
             background:var(--card-bg);border:1px solid var(--card-border);cursor:pointer;
             transition:background .15s,border-color .15s;min-width:0}

/* RTSP 那条要明显区别于 HTTP 地址：
   绿色系 = 低延迟通道，配合 mpv/VLC 使用；HTTP 是浏览器控制台。
   小灰字标签看不出区别，用实心徽标 + 淡绿底把层级拉开。 */
.addr-item.rtsp {
  background: linear-gradient(90deg, rgba(16, 185, 129, .16), rgba(16, 185, 129, .04));
  border: 1px solid rgba(16, 185, 129, .42);
  margin-bottom: 6px;
}
.addr-item.rtsp:hover {
  background: linear-gradient(90deg, rgba(73, 170, 25, .24), rgba(73, 170, 25, .08));
  border-color: rgba(73, 170, 25, .65);
}
.addr-item.rtsp .v.rtsp-tag {
  background: var(--success);
  color: rgba(0,0,0,.88);
  font-weight: 800;
  padding: 2px 7px;
  border-radius:var(--r);
  letter-spacing: .3px;
}
.addr-item.rtsp .addr {
  color: var(--success-fg);
  font-weight: 600;
}
/* RTSP 行下面的小字说明 */
.rtsp-hint {
  font-size:var(--fs-xs);
  color: var(--text2);
  padding: 0 2px 6px 2px;
  line-height: 1.45;
}
.rtsp-hint b { color: var(--success-fg); font-weight: 700; }
  .addr-item:hover{background:var(--surface2);border-color:var(--accent)}
  .addr-item:active{transform:scale(.995)}
  .addr-item .v{font-size:var(--fs-xs);font-weight:700;padding:2px 6px;border-radius:var(--r);
                flex:0 0 auto;letter-spacing:.4px}
  .addr-item .v.v4{background:rgba(73,170,25,.16);color:var(--success-fg);border:1px solid rgba(73,170,25,.32)}
  .addr-item .v.v6{background:rgba(22,104,220,.15);color:var(--on-text);border:1px solid rgba(22,104,220,.30)}
  .addr-item .ip{font-family:ui-monospace,SFMono-Regular,Menlo,monospace,CamIcon;
                 font-size:12px;color:var(--text);flex:1 1 auto;min-width:0;
                 overflow:hidden;text-overflow:ellipsis;white-space:nowrap;
                 font-variant-numeric:tabular-nums}
  .addr-item .ifn{font-size:var(--fs-xs);color:var(--text3);flex:0 0 auto}
  .addr-item .cp{font-size:var(--fs-xs);color:var(--accent);flex:0 0 auto;opacity:.75}
  .addr-item.ll .ip{color:var(--text2)}

  /* 视频流按钮：关闭操作本身是"停止"语义，平时就用警示色，
     避免和旁边的补光/镜像混成一片导致误触 */
  #btnStream{background:rgba(239,68,68,.1);border-color:rgba(239,68,68,.32);color:var(--danger-fg)}
  #btnStream:hover:not(:disabled){background:rgba(239,68,68,.2);border-color:rgba(239,68,68,.55)}
  button.stream-off{background:rgba(16,185,129,.14);border-color:rgba(16,185,129,.45);color:var(--success-fg)}
  .row+.row{margin-top:10px;padding-top:10px;border-top:1px solid var(--hairline)}

  select{font-family:inherit;background:var(--btn-bg);color:var(--btn-text);
         border:1px solid var(--btn-border);border-radius:var(--r-lg);padding:10px 12px;
         min-height:var(--tap);font-size:14px;font-weight:550;cursor:pointer;min-width:140px;
         touch-action:manipulation;
         transition:background .16s,border-color .16s}
  select:hover:not(:disabled){background:var(--surface2);border-color:var(--btn-border)}
  select:disabled{opacity:.36;cursor:not-allowed}
  select option{background:var(--surface);color:var(--text)}

  /* Toast */
  .toast{position:fixed;bottom:22px;left:50%;transform:translate(-50%,90px);
         background:var(--success);color:#fff;
         padding:11px 22px;border-radius:var(--r-lg);font-size:var(--fs-sm);font-weight:550;
         opacity:0;transition:transform .3s cubic-bezier(.2,.9,.3,1.2),opacity .3s;
         pointer-events:none;z-index:10000;white-space:nowrap;
         box-shadow:0 8px 26px rgba(0,0,0,.45),0 0 0 1px rgba(255,255,255,.09) inset}
  .toast.show{transform:translate(-50%,0);opacity:1}
  .toast.err{background:var(--danger)}

  /* 尊重系统「减少动态效果」设置：动画全部降级为瞬时切换 */
  @media (prefers-reduced-motion: reduce){
    *,*::before,*::after{
      animation-duration:.01ms !important;animation-iteration-count:1 !important;
      transition-duration:.01ms !important;scroll-behavior:auto !important}
  }

  /* 移动端 */
  @media (max-width:560px){
    header{padding:9px 12px}
    .stats{gap:11px;font-size:var(--fs-xs)}
    .stats b{font-size:12px}
    main{padding:8px;padding-bottom:var(--panel-space, 300px);gap:8px}
    .info-strip{gap:6px;margin-top:10px}
    .info-item{padding:8px 9px}
    .info-item b{font-size:var(--fs-sm)}
    .panel{padding:11px 12px;border-radius:var(--r-lg)}
    .ctl-label{min-width:56px;font-size:var(--fs-xs)}
    .ctl-val{min-width:46px;font-size:var(--fs-xs)}
    /* 浮层在窄屏贴边更紧，留出的视频区域更大 */
    /* 窄屏下面板必须按内容自适应高度。
       原来 .tab-body 固定 126px，桌面端面板宽（按钮一行排得下）没事，
       但 390px 宽时「设备」页的 7 个按钮会折成三行，第三行「MJPEG/H.264/快照」
       就压到滚动区外 —— 用户不手动滚就以为按钮没了。
       改成 height:auto + 相对视口的上限：内容少时面板自然矮（少挡视频），
       内容多时能长到 55vh 把控件都露出来。
       collapsed 状态用 max-height 收起，所以要给独立的更小值。 */
    .tabs-panel{left:8px;right:8px;bottom:8px;max-height:min(82vh, 680px)}
      /* 地址列表在窄屏别再用 20vh 限制。
         桌面 20vh 有 200+px 够用，但 390x844 手机上 20vh 只有 169px，
         而「RTSP 条 + 用法说明 + 5 个地址」要 250px —— 后两个 IPv6 地址
         直接被裁在框外，用户以为地址没列全。
         .tab-body 已有 max-height:calc(55vh - 62px) 兜着，这里放开，
         让整块内容随 tab-body 一起滚，避免滚动区套滚动区的双层手感。 */
      .addr-list{max-height:none;overflow-y:visible}
    .tabs-panel.collapsed{max-height:43px}
    /*
     * 这里必须跟基础规则一致用 flex:1 1 auto / min-height:0。
     *
     * 曾经写过 min-height:min-content + flex:0 0 auto，本意是「别把内容压扁」，
     * 实际效果是 .tab-body 按内容高度撑开（服务页在 360dp 宽下实测 1172px），
     * 而 .tabs-panel 有 overflow:hidden 且只有 532px —— 多出来的 640px
     * 直接被裁掉，用户看到的就是「显示不全」。
     *
     * 内容压扁的问题在别处解决（面板上限已抬到 74vh），不该靠取消弹性来治。
     */
    .tab-body{
        height:auto;max-height:none;
        min-height:0;
        flex:1 1 auto;
    }
      .tab-pane{flex:0 0 auto}
    /* 窄屏两列会挤成一团，回到单列 */
    /* 窄屏按钮收紧一点：padding 和字号各降一档，
       7 个功能按钮能从三行压回两行，配合自适应高度基本一屏放下 */
    .tabs-panel .tab{padding:8px 4px;font-size:var(--fs-sm)}
    /* 只收 padding，字号守住 13px —— 手机上字更小等于更难读 */
    .tab-body .row button{padding:8px 10px;font-size:var(--fs-sm)}
    #pane-adjust{grid-template-columns:1fr;gap:0}
    #pane-adjust .ctl{min-height:44px;border-top:1px solid rgba(36,44,56,.5)}
    #pane-adjust .ctl:first-child{border-top:0}
    #pane-adjust .ctl:last-child{grid-column:auto}
    button{padding:10px 12px;font-size:var(--fs-sm)}
    select{min-width:110px;font-size:12px}
    .row{gap:7px}

  /* 窄屏 IPv6 有 39 个字符，右侧还挤着 wlan0 和「复制」，
     用 ellipsis 截断后头部 2408:8234:912:7c02 都一样、尾部接口标识读不到，
     而尾部恰恰是区分多个地址的关键。窄屏允许折行，双行也比分不清强。
     点击复制仍能拿完整串，这里只是让肉眼读得全。 */
  .addr-item{flex-wrap:wrap;row-gap:4px;align-items:flex-start}
  .addr-item .ip{
    flex:1 1 100%;min-width:0;
    white-space:normal;word-break:break-all;
    overflow:visible;text-overflow:clip;
    line-height:1.45;
  }
  .addr-item .ifn{order:2}
  .addr-item .cp{order:3;margin-left:auto}

  /* 折行后每张卡片从 35px 涨到 75px，4 张 + RTSP + 说明 + 统计 = 435px，
     超出 .tab-body 的 402px 上限，底部统计行被挤到滚动区外。
     收紧内边距和字号，压回 55px 一张，整块一屏装得下。 */
  .addr-item{padding:6px 9px;row-gap:2px}
  .addr-item .ip{font-size:var(--fs-xs);line-height:1.35}
  .addr-item .ifn{font-size:var(--fs-xs)}
  .addr-item .cp{font-size:var(--fs-xs)}
  .addr-item .v{font-size:var(--fs-xs);padding:1px 5px}
  .rtsp-hint{font-size:var(--fs-xs);line-height:1.35;padding-bottom:4px}
  /* 面板贴底时给系统手势条留位置，否则最后的统计行容易被 Home Indicator 压住 */
  .tabs-panel{padding-bottom:calc(10px + env(safe-area-inset-bottom, 0px))}
  }

  /*
   * 分辨率回退提示条。
   *
   * 这段规则原来被误塞进了 JS 脚本块的第二行（紧跟 var state = null;），
   * 导致整块 48KB 的脚本从第 3 行起语法错误、一行都不执行 ——
   * 表现是页面能显示但状态栏永远是 -- fps / 0 帧、四个 Tab 面板全空。
   * 两个样式块里都没有它，所以 #resFallback 一直是个裸 div。
   *
   * 注意：注释正文里不要写真实的标签名，否则按标签切分这段源码的工具
   * 会把注释里的字当成标签，切出错误的块边界。
   */
  .res-fallback {
    margin: 6px 0 0;
    padding: 6px 10px;
    border-left: 3px solid var(--warn);
    background: rgba(216, 150, 20, .12);
    color: var(--warn-fg);
    font-size: var(--fs-xs);
    line-height: 1.45;
    border-radius: var(--radius-sm);
    word-break: break-all;
  }
  /*
   * 空状态的文字必须显式写浅色。
   *
   * #idleBox 叠在 .stage 上，而 .stage 是纯黑（视频容器，任何主题下都黑）。
   * 原来 .idle .ico/.t/.h 用的是 var(--text*) —— 浅色主题下变量变成黑字，
   * 于是黑字配黑底，实测对比度 1.00:1，整个「等待连接」提示完全看不见。
   *
   * 这几个元素不在页面底色上，不能跟主题走。
   */
  .idle, .idle .ico, .idle .t, .idle .h { color: rgba(255,255,255,.85); }
  .idle .ico { color: rgba(255,255,255,.55); }
  .idle .h { color: rgba(255,255,255,.50); }

  /* 收/展面板的箭头：原来在浅色下是白字白底，1.00:1 */
  .tab-fold { color: var(--accent); font-weight: 700; font-size: 14px; }
  /*
   * 叠在视频上的三个浮层（编码徽章 / 缩放徽章 / toast）底色永远是深的，
   * 因为它们压在视频画面上，浅色底会看不清内容。所以它们的文字色不能
   * 跟主题走 —— 浅色主题下实测过：codec-badge 1.74:1、zoom-badge 2.89:1、
   * toast 2.27:1，全都读不清。这里显式钉死为浅色文字，并加深底色。
   */
  /*
   * 注意特异性：.codec-badge 单类压不过 .codec-badge.h264 的双类，
   * 第一次只写单类时实测仍是 1.74:1（没生效）。这里用同特异性覆盖。
   */
  .codec-badge { background: rgba(6, 40, 30, .92); color: #7ee2a8; }
  .codec-badge.h264 { background: rgba(6, 40, 30, .92); color: #7ee2a8;
                      border-color: rgba(73, 170, 25, .55); }
  .codec-badge.avc1 { background: rgba(6, 40, 30, .92); color: #7ee2a8; }
  .zoom-badge  { background: rgba(15, 18, 24, .92); color: #9ec5ff; }
  .zoom-badge.show { background: rgba(15, 18, 24, .92); color: #9ec5ff; }

  /*
   * toast 是纯色功能底：白字压在 --success（亮色 #52C41A）上只有 2.27:1。
   * 功能色作背景时必须用深一档，白字才够对比。
   */
  .toast       { background: #237804; color: #fff; }
  .toast.err   { background: #A8071A; color: #fff; }
  .toast.show  { color: #fff; }

  /* gold-8 #AD6800 在白底上 4.41:1，差一点点。再深一档到 gold-9 */
  [data-theme="light"] {
    --warn-fg: #874D00;
    /* 浅色下 --on-text 是给深色底用的浅蓝，压在淡蓝底上会看不见 */
    --on-text: #073A91;
  }
</style>
</head>
<body>

<header>
  <div class="brand">
    <span class="dot" id="dot" aria-hidden="true"></span>
    <span>CamStream</span>
    <span class="live-tag" id="liveTag" role="status" aria-live="polite">推流中</span>
  </div>
  <div class="stats">
    <span title="当前帧率"><b id="fps">--</b> fps</span>
    <span title="累计输出帧数"><b id="seq">0</b> 帧</span>
    <span title="正在观看的客户端数"><span aria-hidden="true"></span><b id="viewers">0</b></span>
  </div>
  <button class="theme-btn" id="themeBtn" onclick="toggleTheme()"
          title="切换深色 / 亮色主题" aria-label="切换深色或亮色主题"></button>
</header>

<main>
  <div class="stage" id="stage">
    <img id="video" src="/video" alt="stream" style="display:none">
    <video id="msePlayer" playsinline muted style="display:none;position:absolute;inset:0;width:100%;height:100%;object-fit:contain;background:#000"></video>
    <div class="idle" id="idleBox">
      <div class="ico"></div>
      <div class="t" id="idleTitle">等待连接</div>
      <div class="h">没有观看者时摄像头会自动休眠省电</div>
    </div>
    <button class="fs-btn" id="fsBtn" onclick="toggleFs()" title="全屏 (F)"
            aria-label="切换全屏"></button>
    <div class="zoom-badge" id="zoomBadge">1.0x</div>
    <div class="codec-badge" id="codecBadge">MJPEG</div>
    <div class="focus-ring" id="focusRing"></div>
  </div>

  <div class="info-strip" id="infoStrip" aria-label="当前推流状态">
    <div class="info-item"><span class="k">分辨率</span><b id="iRes">--</b></div>
    <div id="resFallback" class="res-fallback" style="display:none"></div>
    <div class="info-item"><span class="k">码率</span><b id="iBr">--</b></div>
    <div class="info-item"><span class="k">编码</span><b id="iCodec">--</b></div>
  </div>

  <div class="panel tabs-panel">
    <div class="tabs" id="tabs">
      <button class="tab" data-tab="control" onclick="switchTab('control')"> 设备</button>
      <button class="tab" data-tab="adjust" onclick="switchTab('adjust')"> 画面</button>
      <button class="tab" data-tab="addr" onclick="switchTab('addr')"> 服务</button>
      <button class="tab" data-tab="account" onclick="switchTab('account')"> 账户</button>
      <button class="tab" data-tab="clients" onclick="switchTab('clients')"> 连接</button>
      <button class="tab-fold" id="tabFold" onclick="toggleTabsPanel()" title="收起/展开面板 (H)"
              aria-label="收起或展开控制面板" aria-expanded="true">▼</button>
    </div>

    <div class="tab-body">
      <div class="tab-pane" id="pane-control">
        <div class="grp-title">摄像头</div>
        <div class="row" style="margin:0">
          <button id="btnLens" onclick="switchCamera()" disabled>后置</button>
          <select id="resSelect" onchange="setResolution(this.value)" disabled></select>
          <button id="btnCycle" onclick="cycleResolution()" disabled title="轮换到下一档分辨率"
                  aria-label="切换到下一档分辨率"
                  style="min-width:var(--tap);flex:0 0 auto"></button>
        </div>
        <div class="grp-title">采集与输出</div>
        <div class="row">
          <button id="btnStream" onclick="toggleStream()"
                  title="暂停后本机不再产生画面，其他设备将看不到视频"> 暂停出图</button>
          <button id="btnTorch" onclick="toggleTorch()" disabled title="闪光灯常亮补光"> 补光</button>
          <button id="btnMirror" onclick="toggleMirror()" title="水平翻转画面"> 镜像</button>
          <button id="btnAudio" onclick="toggleAudio()" title="麦克风开关（音频只能通过 H.264/fMP4 传输）"> 麦克风</button>
          <button onclick="copyLink('/video')" title="复制 MJPEG 流地址（兼容性最好）"> MJPEG</button>
          <button id="btnMse" onclick="toggleMse()" title="用 fMP4 (MSE) 播放，码率只有 MJPEG 的 1/5"> MJPEG</button>
          <button onclick="copyLink('/snapshot.jpg')" title="复制单帧快照地址"> 快照</button>
        </div>
      </div>

      <div class="tab-pane" id="pane-adjust">
        <div class="ch-title" style="margin-top:9px">基础</div>
                <div class="ctl" style="margin-top:0">
          <span class="ctl-label"> 亮度</span>
          <input type="range" class="slider" id="expSlider" min="-12" max="12" value="0" step="1" disabled>
          <span class="ctl-val" id="expVal">--</span>
        </div>
        <div class="ctl">
          <span class="ctl-label"> 缩放</span>
          <input type="range" class="slider" id="zoomSlider" min="1" max="6" value="1" step="0.1" disabled>
          <span class="ctl-val" id="zoomVal">1.0x</span>
        </div>
        <div class="ch-title" style="margin-top:9px">编码与帧率</div>
        <div class="ctl">
          <span class="ctl-label"> 画质</span>
          <input type="range" class="slider" id="qSlider" min="30" max="95" value="70" step="5">
          <span class="ctl-val" id="qVal">70</span>
        </div>
        <div class="ctl">
          <span class="ctl-label"> 帧率</span>
          <input type="range" class="slider" id="fpsSlider" min="0" max="30" value="0" step="1">
          <span class="ctl-val" id="fpsVal">不限</span>
        </div>
        <div class="ctl">
          <span class="ctl-label"> 锁定帧率</span>
          <input type="range" class="slider" id="fixSlider" min="0" max="30" value="0" step="5">
          <span class="ctl-val" id="fixVal">自动</span>
        </div>
        <div class="ctl">
          <span class="ctl-label"> H264 码率</span>
          <input type="range" class="slider" id="brSlider" min="300" max="20000" value="2000" step="100">
          <span class="ctl-val" id="brVal">2.0M</span>
        </div>
        <div class="ctl">
          <span class="ctl-label"> 自适应码率</span>
          <button id="btnAdaptive" onclick="toggleAdaptive()" class="btn-ghost" style="margin-left:auto;min-height:var(--tap)">开启中</button>
          <span class="ctl-val" id="adaptiveHint" style="font-size:var(--fs-xs);max-width:48%;white-space:normal">卡顿时自动降码率</span>
        </div>
        <div class="ctl">
          <span class="ctl-label"> 关键帧</span>
          <input type="range" class="slider" id="gopSlider" min="1" max="10" value="2" step="1">
          <span class="ctl-val" id="gopVal">2s</span>
        </div>
        <div class="ch-title" style="margin-top:9px">传感器</div>
        <div class="ctl">
          <span class="ctl-label"> 白平衡</span>
          <select id="awbSelect" onchange="setAwb(this.value)" style="flex:1 1 auto;min-width:0">
            <option value="0">自动（系统）</option>
            <option value="1">白炽灯</option>
            <option value="2">日光</option>
            <option value="3">阴天</option>
            <option value="4">阴影</option>
            <option value="5">荧光灯</option>
            <option value="6">暖光荧光</option>
            <option value="7">冷光荧光</option>
          </select>
        </div>
        <div class="ctl">
          <span class="ctl-label"> ISO</span>
          <input type="range" class="slider" id="isoSlider" min="0" max="3200" value="0" step="50">
          <span class="ctl-val" id="isoVal">自动</span>
        </div>
        <div class="ctl">
          <span class="ctl-label"> 夜景</span>
          <button id="btnNight" onclick="toggleNight()" style="flex:0 0 auto;padding:6px 14px">开启</button>
          <span class="ctl-val hint-muted" id="nightHint" style="min-width:auto;flex:1 1 auto;text-align:left">高 ISO + 长曝光 + 补光</span>
        </div>
      </div>

      <div class="tab-pane" id="pane-addr">
        <div class="ch-title">服务通道</div>
        <div class="ch-row">
          <button id="btnRtsp" onclick="toggleRtsp()" style="flex:1 1 0"> RTSP 直连</button>
          <button id="btnTunnel" onclick="toggleRtspTunnel()" style="flex:1 1 0"> RTSP 隧道</button>
        </div>
        <div class="ch-hint" id="chHint">读取中…</div>
        <div class="addr-hint" id="addrHint" style="margin-top:6px">读取中…</div>

        <!-- 启动行为：和 App「服务 → 启动行为」同一份偏好 -->
        <div class="ch-title" style="margin-top:9px">启动行为</div>
        <label class="beh-row" for="behAutoStart">
          <span class="beh-main">
            <span class="beh-name">开机自动推流</span>
            <span class="beh-desc">开机后自动启动推流（需系统允许自启）</span>
          </span>
          <input type="checkbox" id="behAutoStart" onchange="saveBehavior()">
        </label>
        <label class="beh-row" for="behAutoLock">
          <span class="beh-main">
            <span class="beh-name">无操作自动锁屏</span>
            <span class="beh-desc" id="behLockDesc">读取中…</span>
          </span>
          <select id="behAutoLock" class="beh-sel" onchange="saveBehavior()">
            <option value="0">已关闭</option>
            <option value="1">1 分钟</option>
            <option value="2">2 分钟</option>
            <option value="5">5 分钟</option>
            <option value="10">10 分钟</option>
            <option value="15">15 分钟</option>
            <option value="30">30 分钟</option>
          </select>
        </label>

        <!-- 流地址：App「服务 → 流地址」那三条 -->
        <div class="ch-title" style="margin-top:9px">流地址</div>
        <div class="stream-urls" id="streamUrls"><div class="conn-empty">读取中…</div></div>

        <div class="ch-title" style="margin-top:9px">本机访问地址（启动后生效）</div>
        <div class="addr-list open" id="addrList"></div>
      </div>

      <div class="tab-pane" id="pane-clients">
        <div class="sec-head">
          <span class="sec-title">当前连接</span>
          <span class="sec-badge" id="connNow">0</span>
        </div>
        <div class="conn-list" id="connCurList">
          <div class="conn-empty">暂无设备连接</div>
        </div>

        <div class="sec-head" style="margin-top:14px">
          <span class="sec-title">连接历史</span>
          <span class="sec-badge" id="connHisCount">0</span>
          <button class="conn-clear" id="connClearBtn" onclick="clearConnHistory()">清空</button>
        </div>
        <div class="conn-hist" id="connHisList">
          <div class="conn-empty">暂无记录</div>
        </div>
      </div>

      <div class="tab-pane" id="pane-account">
        <div class="pwd-form">
          <div class="pwd-wrap">
            <input type="password" id="oldPwd" placeholder="当前密码" autocomplete="current-password"
                   aria-label="当前密码">
            <button type="button" class="eye-btn" id="oldPwdEye" onclick="togglePwd('oldPwd','oldPwdEye')"
                    aria-label="显示密码" aria-pressed="false"></button>
          </div>
          <div class="pwd-wrap">
            <input type="password" id="newPwd" placeholder="新密码（至少 4 位）" autocomplete="new-password"
                   aria-label="新密码">
            <button type="button" class="eye-btn" id="newPwdEye" onclick="togglePwd('newPwd','newPwdEye')"
                    aria-label="显示密码" aria-pressed="false"></button>
          </div>
          <div class="pwd-wrap">
            <input type="password" id="newPwd2" placeholder="确认新密码" autocomplete="new-password"
                   aria-label="确认新密码">
            <button type="button" class="eye-btn" id="newPwd2Eye" onclick="togglePwd('newPwd2','newPwd2Eye')"
                    aria-label="显示密码" aria-pressed="false"></button>
          </div>
        </div>
        <div class="row" style="margin-top:6px">
          <button id="btnChgPwd" onclick="changePassword()" style="padding:6px 13px">修改密码</button>
          <button onclick="doLogout()" title="退出当前浏览器的登录" style="padding:6px 13px"> 退出登录</button>
          <button <button onclick="randomizePwd()" title="生成随机密码并立即生效" style="padding:6px 13px;color:var(--warn-fg)">随机重置</button>
        </div>
      </div>
    </div>
  </div>
</main>

<div class="toast" id="toast"></div>

<script>
var state = null;

/* MSE 流绑定了初始化段的 codec/分辨率；切分辨率后编码器重建、SPS 变了，
   SourceBuffer 还是旧 codec，会一直缓冲。记录签名，变化时自动重连 MSE。 */
var lastStreamSignature = '';
/* 上次因编码签名变化重连的时刻：编码器重建期间 encW/codecHex 会短暂抖动，
   不加冷却会连着触发两次 stopMse + toggleMse，画面闪两下。 */
var lastSigReconnectAt = 0;
var lastSeq = -1;
var stalled = 0;
var busy = false;

function toast(msg, err) {
  var t = document.getElementById('toast');
  t.textContent = msg;
  t.className = 'toast show' + (err ? ' err' : '');
  setTimeout(function(){ t.className = 'toast' + (err ? ' err' : ''); }, 2100);
}

function api(path, method) {
  return fetch(path, { method: method || 'GET' }).then(function(r){
    if (!r.ok) throw new Error('HTTP ' + r.status);
    return r.json();
  });
}

/* ── 全屏 ── */
function toggleFs() {
  /* 全屏 main 而不是 stage —— 面板在 main 里，全屏 stage 的话面板就被关在外面了 */
  var el = document.querySelector('main');
  var d = document;
  if (d.fullscreenElement || d.webkitFullscreenElement) {
    if (d.exitFullscreen) d.exitFullscreen();
    else if (d.webkitExitFullscreen) d.webkitExitFullscreen();
    return;
  }
  if (el.requestFullscreen) {
    el.requestFullscreen().catch(function(){ fallbackFs(el); });
  } else if (el.webkitRequestFullscreen) {
    el.webkitRequestFullscreen();
  } else {
    fallbackFs(el);
  }
}
/* iOS Safari / 部分 WebView 不支持 requestFullscreen，用 fixed 铺满降级 */
function fallbackFs(el) {
  el.classList.toggle('css-fs');
  document.getElementById('fsBtn').textContent = el.classList.contains('css-fs') ? '' : '';
}
/* ═══════ 触摸手势：双指缩放 + 单指平移 ═══════
   两种缩放是不同层次的，别混淆：
   - 页面滑块 /api/zoom  → 摄像头数码变焦，画质真的提升
   - 这里的双指手势      → 只是把已经收到的画面放大看，不改摄像头
   用户往往想要"放大看清某个角落"，那就是手势缩放；想要整体放大细节用滑块。 */
var gScale = 1, gPanX = 0, gPanY = 0;
var G_MIN = 1, G_MAX = 6;
var gesture = { mode: '', dist: 0, scale: 1, x: 0, y: 0, panX: 0, panY: 0 };

function applyTransform(animate) {
  var v = document.getElementById('video');
  if (!v) return;
  v.classList.toggle('grabbing', !animate);
  v.style.transform = 'translate(' + gPanX + 'px,' + gPanY + 'px) scale(' + gScale + ')';
  var badge = document.getElementById('zoomBadge');
  if (badge) {
    badge.textContent = gScale.toFixed(1) + 'x';
    badge.classList.toggle('show', gScale > 1.01);
  }
}

function resetGesture() {
  gScale = 1; gPanX = 0; gPanY = 0;
  applyTransform(true);
}

function touchDist(t1, t2) {
  var dx = t1.clientX - t2.clientX;
  var dy = t1.clientY - t2.clientY;
  return Math.sqrt(dx * dx + dy * dy);
}

var stageEl = document.getElementById('stage');

stageEl.addEventListener('touchstart', function(e) {
  if (e.touches.length === 2) {
    e.preventDefault();
    gesture.mode = 'pinch';
    gesture.dist = touchDist(e.touches[0], e.touches[1]);
    gesture.scale = gScale;
    document.getElementById('video').classList.add('grabbing');
  } else if (e.touches.length === 1) {
    gesture.mode = 'pan';
    gesture.x = e.touches[0].clientX;
    gesture.y = e.touches[0].clientY;
    gesture.panX = gPanX;
    gesture.panY = gPanY;
  }
}, { passive: false });

stageEl.addEventListener('touchmove', function(e) {
  if (gesture.mode === 'pinch' && e.touches.length === 2) {
    e.preventDefault();
    var d = touchDist(e.touches[0], e.touches[1]);
    if (gesture.dist > 0) {
      var ns = gesture.scale * (d / gesture.dist);
      gScale = Math.max(G_MIN, Math.min(G_MAX, ns));
      /* 缩回 1x 时把平移也归零，避免画面卡在偏移位置 */
      if (gScale <= 1.01) { gPanX = 0; gPanY = 0; }
      applyTransform(false);
    }
  } else if (gesture.mode === 'pan' && e.touches.length === 1 && gScale > 1.01) {
    e.preventDefault();
    /* 位移要除以缩放比，否则放得越大拖得越"快"，手感不对 */
    gPanX = gesture.panX + (e.touches[0].clientX - gesture.x);
    gPanY = gesture.panY + (e.touches[0].clientY - gesture.y);
    applyTransform(false);
  }
}, { passive: false });

stageEl.addEventListener('touchend', function(e) {
  if (gesture.mode === 'pinch' && e.touches.length < 2) {
    document.getElementById('video').classList.remove('grabbing');
    gesture.mode = '';

    /* 双指缩放要和滑条一样走「真数码变焦」，否则两个入口各干各的：
       滑条动的是摄像头（画质真的变清晰），双指动的是 CSS 拉伸（只是把像素拉大）。
       用户看到的就是"滑条拖了画面不变、双指捏了滑条不动"。

       做法：手指松开时把 gScale 作为目标倍数下发给摄像头，然后把 CSS 缩放复位——
       摄像头已经真变焦了，CSS 再拉一次就成了双重放大。 */
    var cap = (state && state.maxZoom) ? state.maxZoom : 6;
    var target = Math.max(1, Math.min(cap, gScale));
    if (Math.abs(target - 1) < 0.05) {
      resetGesture();
      postApi('/api/zoom?v=1.0');
    } else {
      postApi('/api/zoom?v=' + target.toFixed(2));
      resetGesture();          // CSS 归位，改由摄像头的真变焦来看细节
      toast('变焦 ' + target.toFixed(1) + 'x');
    }
    setTimeout(refresh, 250);
  } else if (gesture.mode === 'pan' && e.touches.length === 0) {
    gesture.mode = '';
  }
}, { passive: false });

stageEl.addEventListener('touchcancel', function() {
  gesture.mode = '';
  document.getElementById('video').classList.remove('grabbing');
});

/* 桌面端滚轮缩放 */
stageEl.addEventListener('wheel', function(e) {
  if (!e.ctrlKey && Math.abs(e.deltaY) < 2) return;
  e.preventDefault();
  var step = e.deltaY > 0 ? 0.9 : 1.1;
  gScale = Math.max(G_MIN, Math.min(G_MAX, gScale * step));
  if (gScale <= 1.01) { gPanX = 0; gPanY = 0; }
  applyTransform(true);
}, { passive: false });

/* 双击：放大状态下复位，正常状态下全屏 */
stageEl.addEventListener('dblclick', function(e) {
  if (gScale > 1.01) {
    resetGesture();
    toast('已复位 1.0x');
  } else {
    toggleFs();
  }
});

/* 滑块已填充进度（视觉反馈，让用户一眼看出当前值在范围内的位置） */
/* ── 滑块「用户正在操作」保护 ──
   状态是 1.5 秒轮询回来的，而滑块有 350-400ms 的 debounce 才发请求。
   这段空窗期里轮询会拿后端旧值把滑块冲掉，表现就是：
   从 3 拖到 1 → 先跳回 3 → 半秒后又到 1。
   光靠 document.activeElement 判断不够：触摸设备上拖 range input
   不一定让它拿到焦点，判定会漏。
   所以记一个「最近被用户碰过」的时间戳，1.5 秒内的同步直接跳过。 */
var sliderTouched = {};

function markSliderTouched(id) {
  sliderTouched[id] = Date.now();
}

function canSyncSlider(id) {
  return Date.now() - (sliderTouched[id] || 0) > 1500;
}

function fillSlider(el) {
  if (!el || el.disabled) return;
  var mn = parseFloat(el.min) || 0;
  var mx = parseFloat(el.max) || 100;
  var v  = parseFloat(el.value) || 0;
  var pct = mx > mn ? ((v - mn) / (mx - mn) * 100) : 0;
  pct = Math.max(0, Math.min(100, pct));
  el.style.background = 'linear-gradient(90deg,#3b82f6 0%,#60a5fa ' + pct + '%,#2a3341 ' + pct + '%,#2a3341 100%)';
  /* background 简写会重置 background-size，重新声明保住 6px 细轨 + 44px 可点区 */
  el.style.backgroundSize = '100% 6px';
  el.style.backgroundRepeat = 'no-repeat';
  el.style.backgroundPosition = 'center';
}

/* ── 状态刷新 ── */
/* ── 主题系统 ──
   优先级：用户手动选过就用他的（记 localStorage）；
   没选过则跟随系统 prefers-color-scheme；系统主题变化时实时跟随。
   <html> 上的 data-theme 决定 :root 变量块，所有组件靠变量自动换肤。 */
var THEME_KEY = 'camstream-theme';
function systemTheme() {
  return (window.matchMedia && window.matchMedia('(prefers-color-scheme: light)').matches)
    ? 'light' : 'dark';
}
function applyTheme(mode) {
  var isLight = (mode === 'light');
  document.documentElement.setAttribute('data-theme', isLight ? 'light' : 'dark');
  var btn = document.getElementById('themeBtn');
  if (btn) {
    btn.textContent = isLight ? '' : '';
    btn.title = isLight ? '切换到深色主题' : '切换到亮色主题';
  }
  /* 状态栏/地址栏跟着换色，否则亮色主题下顶部还是黑的，很割裂 */
  var meta = document.querySelector('meta[name=theme-color]');
  if (meta) meta.setAttribute('content', isLight ? '#f4f7fb' : '#0a0e14');
}
function toggleTheme() {
  var cur = document.documentElement.getAttribute('data-theme') || 'dark';
  var next = (cur === 'light') ? 'dark' : 'light';
  try { localStorage.setItem(THEME_KEY, next); } catch (e) {}
  document.documentElement.setAttribute('data-native-theme', '0');
  applyTheme(next);
  toast(next === 'light' ? '已切换到亮色主题' : '已切换到深色主题');
}
(function initTheme() {
  var html = document.documentElement;
  var native = html.getAttribute('data-native-theme') === '1';
  var saved = null;
  try { saved = localStorage.getItem(THEME_KEY); } catch (e) {}
  /* 服务端注入的原生 App 主题优先；读不到偏好时才用本地选择 / 系统主题兜底 */
  applyTheme(native ? (html.getAttribute('data-theme') || systemTheme()) : (saved || systemTheme()));
  /* 面板高度就绪后再算占位，避免读到 0 */
  setTimeout(syncPanelSpace, 60);
  /* 用户没手动选过时，跟随系统实时切换 */
  if (!saved && !native && window.matchMedia) {
    try {
      window.matchMedia('(prefers-color-scheme: light)')
        .addEventListener('change', function (e) {
          var s2 = null;
          try { s2 = localStorage.getItem(THEME_KEY); } catch (err) {}
          if (!s2) applyTheme(e.matches ? 'light' : 'dark');
        });
    } catch (e) {}
  }
})();

/* 把浮动面板的实际高度写回 main 的 padding-bottom，
   让视频在「header 到面板顶部」之间真正居中。
   面板可收起（高度从 ~276 掉到 ~60），所以要在切换和窗口变化时都重算。 */
function syncPanelSpace() {
  var p = document.querySelector('.tabs-panel');
  var m = document.querySelector('main');
  if (!p || !m) return;
  var r = p.getBoundingClientRect();
  /* 面板 bottom 距视口底 = 16 + 安全区，再留 12 呼吸 */
  var space = r.height + 16 + 12;
  m.style.setProperty('--panel-space', Math.round(space) + 'px');
}
window.addEventListener('resize', syncPanelSpace);
window.addEventListener('orientationchange', function(){ setTimeout(syncPanelSpace, 120); });

/* 大数字缩写，避免顶栏被 1234567 帧撑爆 */
function fmtNum(n) {
  n = Number(n) || 0;
  if (n >= 1000000) return (n / 1000000).toFixed(1) + 'M';
  if (n >= 10000) return (n / 1000).toFixed(1) + 'k';
  return String(n);
}

function refresh() {
  api('/api/state').then(function(s){
    state = s;
    syncChannels(s);

    /* ── 切分辨率/码率后自动重连 MSE（解决一直缓冲中）──
       fMP4 的初始化段（avcC/SPS/PPS）在流开始时固定，切分辨率会让编码器
       重建、SPS 变化。MSE 的 SourceBuffer 用旧 codec 解不出新帧 → 卡缓冲。
       检测到编码签名变化就静默重连：重新拉流拿新的初始化段。
       首次（lastStreamSignature 空）不触发，避免刚开播就重连。 */
    /* bitrate 也要进签名：华为的编码器改码率必须重建（setParameters 不生效），
       重建期间流上留一段 PTS 空洞，MSE 按时间轴等那一截就永远卡在「缓冲中」。
       分辨率没变但码率变了，同样得重连。 */
    var sig = (s.encW || 0) + 'x' + (s.encH || 0) + '|' + (s.codecHex || '') + '|' + (s.gop || 0) + '|' + (s.bitrate || 0);
    if (lastStreamSignature && sig !== lastStreamSignature && (typeof mse !== 'undefined' && mse.on)) {
      var nowMs = Date.now();
      /* 3 秒冷却：编码器重建那几秒里 encW/codecHex 会抖，
         冷却期内跳过；真卡住还有看门狗兜底，不会漏。 */
      if (nowMs - lastSigReconnectAt > 3000) {
        lastSigReconnectAt = nowMs;
        toast('编码参数已变，正在重连画面…');
        stopMse();
        setTimeout(function () { toggleMse(true); }, 500);
      }
    }
    lastStreamSignature = sig;

    document.getElementById('fps').textContent = (s.fps || 0).toFixed(1);
    document.getElementById('seq').textContent = fmtNum(s.frameSeq);
    document.getElementById('viewers').textContent = s.videoClients;

    /* 状态同时用颜色 + 文字表达，不依赖单一颜色通道 */
    var dot = document.getElementById('dot');
    var tag = document.getElementById('liveTag');
    if (!s.running) {
      dot.className = 'dot off';
      if (tag) { tag.className = 'live-tag off'; tag.textContent = '已停止'; }
    } else if (s.paused) {
      dot.className = 'dot idle';
      if (tag) { tag.className = 'live-tag idle'; tag.textContent = s.manualPaused ? '已关闭' : '休眠中'; }
    } else {
      dot.className = 'dot';
      if (tag) { tag.className = 'live-tag'; tag.textContent = '推流中'; }
    }

    /* 状态信息条：把「现在什么画质/多少码率」直接摊给用户看 */
    var iRes = document.getElementById('iRes');
    var iBr = document.getElementById('iBr');
    var iCodec = document.getElementById('iCodec');
    if (iRes) {
      /* 注意用 resolutionW/H 而不是 actualW/H ——
         后者是 ImageAnalysis（MJPEG/快照）的尺寸，H.264 编码器走的是
         resolutionW/H（会被宏块对齐到 16 的倍数，如 1080 → 1088）。 */
      /* 优先级：编码器真实输出 > 请求档位 > ImageAnalysis 尺寸。
         encW/H 才是别的设备真正收到的画面尺寸。 */
      var rw = s.encW || s.resolutionW || s.actualW || 0;
      var rh = s.encH || s.resolutionH || s.actualH || 0;
      var rTxt = (rw > 0 && rh > 0) ? (rw + '×' + rh) : '--';
      /*
       * 切分辨率是异步的：接口返回 ok 只代表请求已受理。
       * 真正失败时（镜头不支持 / 编码器超限 / 相机被占）后端会把原因放在
       * resolutionFallback 里，这里必须显示出来 —— 否则用户只看到
       * 「点了没反应、数字没变」，完全不知道发生了什么。
       */
      if (s.resolutionFallback) {
        rTxt += ' ⚠';
        iRes.title = s.resolutionFallback;
        iRes.style.color = 'var(--warn, #d97706)';
      } else {
        iRes.title = '当前编码分辨率';
        iRes.style.color = '';
      }
      iRes.textContent = rTxt;
      /* 完整原因放在状态条里，别指望用户去悬停找 */
      var fbEl = document.getElementById('resFallback');
      if (fbEl) {
        if (s.resolutionFallback) {
          fbEl.textContent = s.resolutionFallback;
          fbEl.style.display = '';
        } else {
          fbEl.style.display = 'none';
        }
      }
    }
    if (iBr) {
      var br = Number(s.bitrate) || 0;
      iBr.textContent = br > 0 ? (br / 1000000).toFixed(1) + ' Mbps' : '--';
    }
    if (iCodec) {
      var usingH264 = !!s.h264;
      iCodec.textContent = usingH264 ? 'H.264' : (s.h264Ready === false ? '不可用' : 'MJPEG');
      iCodec.classList.toggle('hi', usingH264);
    }

    /* 舞台比例跟随真实画面：竖屏手机里 16:9 不再被塞进竖长容器留一大片黑 */
    var stageEl = document.getElementById('stage');
    var sw = s.resolutionW || s.actualW || 0;
    var sh2 = s.resolutionH || s.actualH || 0;
    if (stageEl && sw > 0 && sh2 > 0) {
      var ar = sw + '/' + sh2;
      if (stageEl.style.aspectRatio !== ar) stageEl.style.aspectRatio = ar;
    }

    /* 画面 / 省电遮罩 */
    var v = document.getElementById('video');
    var idleBox = document.getElementById('idleBox');
    if (s.paused) {
      idleBox.classList.add('show');
      document.getElementById('idleTitle').textContent =
        s.manualPaused ? '已暂停出图' : '摄像头已休眠';
      /* 提示里的按钮名必须和面板上那个按钮的实际文案一致，
         否则用户照着找会找不到（按钮已经从「开启视频流」改成「恢复出图」）。 */
      document.querySelector('#idleBox .h').textContent =
        s.manualPaused ? '点下方「 恢复出图」重新开始' : '没有观看者时摄像头会自动休眠省电';
      v.style.display = 'none';
    } else if (s.frameSeq > 0) {
      idleBox.classList.remove('show');
      if (v.style.display === 'none') v.style.display = 'block';
    } else {
      idleBox.classList.add('show');
      document.getElementById('idleTitle').textContent = '等待首帧…';
    }

    /* 断流自愈：帧号连续不变就重建连接 */
    if (s.frameSeq === lastSeq) {
      stalled++;
      if (stalled >= 3 && s.videoClients > 0) {
        v.src = '/video?t=' + Date.now();
        stalled = 0;
      }
    } else {
      stalled = 0;
    }
    lastSeq = s.frameSeq;

    /* ── 亮度滑块 ── */
    var expS = document.getElementById('expSlider');
    var expV = document.getElementById('expVal');
    if (s.maxExposure !== s.minExposure) {
      expS.min = s.minExposure;
      expS.max = s.maxExposure;
      if (canSyncSlider('expSlider')) {
        expS.value = s.exposure;
        expV.textContent = (s.exposure > 0 ? '+' : '') + s.exposure;
        fillSlider(expS);
      }
      expS.disabled = !s.ready;
    } else {
      expS.disabled = true;
      expV.textContent = 'N/A';
    }

    /* ── 缩放滑块 ── */
    var zS = document.getElementById('zoomSlider');
    var zV = document.getElementById('zoomVal');
    if (s.maxZoom > 1) {
      zS.max = s.maxZoom;
      if (canSyncSlider('zoomSlider')) {
        zS.value = s.zoom;
        zV.textContent = (s.zoom * 1).toFixed(1) + 'x';
        fillSlider(zS);
      }
      zS.disabled = !s.ready;
    } else {
      zS.disabled = true;
      zV.textContent = 'N/A';
    }

    /* ── 镜头按钮 ── */
    var bl = document.getElementById('btnLens');
    bl.textContent = s.lens;
    bl.classList.toggle('on', s.lensCode === 1);
    bl.disabled = !(s.hasFront && s.hasBack && s.ready);

    /* ── 分辨率下拉 ── */
    var sel = document.getElementById('resSelect');
    var opts = s.supported.map(function(x){ return x.w + 'x' + x.h; });
    if (sel.dataset.sig !== opts.join(',')) {
      sel.innerHTML = '';
      var d0 = document.createElement('option');
      d0.value = '';
      d0.textContent = '默认 (720p 优先)';
      sel.appendChild(d0);
      s.supported.forEach(function(x){
        var o = document.createElement('option');
        o.value = x.w + ',' + x.h;
        o.textContent = x.w + ' × ' + x.h;
        sel.appendChild(o);
      });
      sel.dataset.sig = opts.join(',');
    }
    var curVal = (s.actualW > 0) ? (s.actualW + 'x' + s.actualH) : '';
    var reqVal = (s.resolutionW > 0) ? (s.resolutionW + 'x' + s.resolutionH) : '';
    if (opts.indexOf(reqVal) >= 0) sel.value = s.resolutionW + ',' + s.resolutionH;
    else sel.value = '';
    sel.disabled = !s.supported.length || !s.ready;
    document.getElementById('btnCycle').disabled = !s.supported.length || !s.ready;

    /* ── 画质参数 ── */
    var qS = document.getElementById('qSlider');
    var qV = document.getElementById('qVal');
    if (canSyncSlider('qSlider')) {
      qS.value = s.quality;
      qV.textContent = s.quality;
      fillSlider(qS);
    }

    var fS = document.getElementById('fpsSlider');
    var fV = document.getElementById('fpsVal');
    if (canSyncSlider('fpsSlider')) {
      fS.value = s.fpsLimit;
      fV.textContent = s.fpsLimit > 0 ? s.fpsLimit : '不限';
      fillSlider(fS);
    }

    var awbSel = document.getElementById('awbSelect');
    if (canSyncSlider('awbSelect')) awbSel.value = s.awb;

    var iS = document.getElementById('isoSlider');
    var iV = document.getElementById('isoVal');
    if (s.maxIso > 0) {
      iS.min = 0;
      iS.max = s.maxIso;
      iS.step = Math.max(50, Math.round(s.maxIso / 100));
      if (canSyncSlider('isoSlider')) {
        iS.value = s.iso;
        iV.textContent = s.iso > 0 ? s.iso : '自动';
        fillSlider(iS);
      }
      iS.disabled = !s.ready;
    } else {
      iS.disabled = true;
      iV.textContent = 'N/A';
    }

    var bn = document.getElementById('btnNight');
    bn.classList.toggle('danger-on', s.night);
    bn.textContent = s.night ? '已开启' : '开启';

    /* ── 麦克风按钮 ── */
    var ba = document.getElementById('btnAudio');
    if (ba) {
      var on = !!s.audioEnabled;
      ba.classList.toggle('danger-on', on);
      // 文字固定写「麦克风」，开关状态靠颜色和图标区分 ——
      // 只写"开/关"看不出是什么东西的开关
      ba.textContent = on ? (s.audioRunning ? ' 麦克风' : ' 无权限') : ' 麦克风';
      ba.title = on
        ? (s.audioRunning ? ('麦克风采集 ' + (s.audioSampleRate || 0) + 'Hz，仅 H.264 流可听') : '麦克风已开但拿不到权限')
        : '麦克风已关闭';
    }

    /* ── 手电筒 / 镜像 ── */
    var bt = document.getElementById('btnTorch');
    bt.classList.toggle('danger-on', s.torch);
    bt.disabled = !s.hasTorch || !s.ready;
    bt.textContent = s.torch ? ' 已开' : ' 补光';

    var bm = document.getElementById('btnMirror');
    bm.classList.toggle('on', s.mirror);

    /* ── 视频流开关按钮 ── */
    var bs = document.getElementById('btnStream');
    /* 按钮文字永远描述"点下去会发生什么"，而不是当前状态 ——
       原来暂停后还写着「关闭视频流」，用户不知道这是开关。 */
    if (bs) {
      bs.textContent = s.manualPaused ? ' 恢复出图' : ' 暂停出图';
      bs.classList.toggle('stream-off', !!s.manualPaused);
    }

    /* ── 本机地址 ── */
    renderAddresses(s.addresses, s.port, s.rtspPort);

    /* 新加的三个滑块：后端值回填（用户可能从 App 端改过） */
    if (canSyncSlider('fixSlider')) {
      var fx = document.getElementById('fixSlider');
      if (fx) {
        fx.value = s.fixedFps || 0;
        var fl = document.getElementById('fixVal');
        if (fl) fl.textContent = (s.fixedFps || 0) > 0 ? (s.fixedFps + 'fps') : '自动';
        fillSlider(fx);
      }
    }
    if (canSyncSlider('brSlider')) {
      var br = document.getElementById('brSlider');
      if (br) {
        var kbb = Math.round((s.bitrate || 2000000) / 1000);
        br.value = Math.min(Math.max(kbb, 300), 20000);
        var bl = document.getElementById('brVal');
        if (bl) bl.textContent = kbb >= 1000 ? (kbb / 1000).toFixed(1) + 'M' : kbb + 'k';
        fillSlider(br);
      }
    }
    /* 自适应码率状态：手动拖码率滑块后服务端会自动关，UI 要跟上 */
    if (typeof s.adaptive === 'boolean' && s.adaptive !== adaptiveOn) {
      adaptiveOn = s.adaptive;
      updateAdaptiveBtn();
    }
    if (canSyncSlider('gopSlider')) {
      var gp = document.getElementById('gopSlider');
      if (gp) {
        gp.value = s.gop || 2;
        var gl = document.getElementById('gopVal');
        if (gl) gl.textContent = (s.gop || 2) + 's';
        fillSlider(gp);
      }
    }
  }).catch(function(){
    var dot = document.getElementById('dot');
    if (dot) dot.className = 'dot off';
    /* 只灭一个圆点太隐蔽：明确告诉用户失败，并给一键重试入口 */
    var failHtml = '状态读取失败 <button type="button" class="link-btn" onclick="refresh()">重试</button>';
    var ch = document.getElementById('chHint');
    if (ch) ch.innerHTML = failHtml;
    var ah = document.getElementById('addrHint');
    if (ah) ah.innerHTML = failHtml;
  });
}

/* ── 操作 ── */
function switchCamera() {
  api('/api/switch-camera', 'POST').then(function(r){
    toast('已切换到' + r.lens);
    refresh();                     // CameraState 已同步更新，立即刷 UI
    setTimeout(refresh, 200);      // 补刷一次拿硬件的真实值
  }).catch(function(e){ toast('切换失败', true); });
}

function cycleResolution() {
  api('/api/cycle-resolution', 'POST').then(function(r){
    toast('分辨率 → ' + r.resolution);
    refresh();
    setTimeout(refresh, 200);
  }).catch(function(e){ toast('切换失败', true); });
}

function setResolution(val) {
  if (!val) return;
  var p = val.split(',');
  api('/api/resolution?w=' + p[0] + '&h=' + p[1], 'POST').then(function(){
    toast('请求 ' + p[0] + '×' + p[1]);
    refresh();
    setTimeout(refresh, 250);      // 分辨率要重绑相机，稍长一点
  }).catch(function(e){ toast('设置失败', true); });
}

function toggleTorch() {
  var on = !(state && state.torch);
  api('/api/torch?on=' + (on ? '1' : '0'), 'POST').then(function(r){
    toast(on ? '补光灯已开' : '补光灯已关');
    refresh();
    setTimeout(refresh, 120);
  }).catch(function(e){ toast('操作失败', true); });
}

/* 修改密码。成功后下发新 cookie 保持当前登录，其他设备因 token 轮换而掉线 */
function changePassword() {
  var oldP = document.getElementById('oldPwd').value;
  var newP = document.getElementById('newPwd').value.trim();
  var newP2 = document.getElementById('newPwd2').value.trim();
  var btn = document.getElementById('btnChgPwd');

  if (!oldP) { toast('请输入当前密码', true); return; }
  if (newP.length < 4) { toast('新密码至少 4 位', true); return; }
  if (newP !== newP2) { toast('两次输入的新密码不一致', true); return; }
  if (newP === oldP) { toast('新密码不能和当前密码相同', true); return; }

  btn.disabled = true;
  btn.textContent = '提交中…';

  fetch('/api/password?old=' + encodeURIComponent(oldP) + '&new=' + encodeURIComponent(newP),
        { method: 'POST' })
    .then(function(r) { return r.json().then(function(j) { return { ok: r.ok, body: j }; }); })
    .then(function(res) {
      if (res.ok) {
        toast('密码已修改，其他设备需重新登录');
        document.getElementById('oldPwd').value = '';
        document.getElementById('newPwd').value = '';
        document.getElementById('newPwd2').value = '';
      } else {
        toast(res.body.error || '修改失败', true);
      }
    })
    .catch(function() { toast('请求失败', true); })
    .then(function() {
      btn.disabled = false;
      btn.textContent = '修改密码';
    });
}

function doLogout() {
  fetch('/api/logout', { method: 'POST' })
    .then(function() { location.replace('/login'); })
    .catch(function() { location.replace('/login'); });
}

/* ── 画质参数 ── */
function setQuality(v) {
  api('/api/quality?v=' + v, 'POST').then(function(){ setTimeout(refresh, 200); })
    .catch(function(){ toast('设置失败', true); });
}
function setFpsLimit(v) {
  api('/api/fps?v=' + v, 'POST').then(function(){
    toast(v > 0 ? ('帧率上限 ' + v + ' fps') : '帧率不限');
    setTimeout(refresh, 200);
  }).catch(function(){ toast('设置失败', true); });
}
function setAwb(v) {
  markSliderTouched('awbSelect');
  api('/api/awb?v=' + v, 'POST').then(function(){ toast('白平衡已切换');
    setTimeout(refresh, 200); }).catch(function(){ toast('设置失败', true); });
}
function setIso(v) {
  api('/api/manual?iso=' + v, 'POST').then(function(){ setTimeout(refresh, 200); })
    .catch(function(){ toast('设置失败', true); });
}
function toggleNight() {
  var on = !(state && state.night);
  api('/api/night?on=' + (on ? '1' : '0'), 'POST').then(function(){
    toast(on ? '夜景模式已开启' : '夜景模式已关闭');
    setTimeout(refresh, 200);
  }).catch(function(){ toast('操作失败', true); });
}

/* ── 点击对焦 ── */
function focusAt(clientX, clientY) {
  var stage = document.getElementById('stage');
  var r = stage.getBoundingClientRect();
  var nx = (clientX - r.left) / r.width;
  var ny = (clientY - r.top) / r.height;
  if (nx < 0 || nx > 1 || ny < 0 || ny > 1) return;

  var ring = document.getElementById('focusRing');
  ring.style.left = (clientX - r.left) + 'px';
  ring.style.top = (clientY - r.top) + 'px';
  ring.classList.remove('anim');
  void ring.offsetWidth;   /* 强制重排，让动画能重播 */
  ring.classList.add('anim');

  api('/api/focus?x=' + nx.toFixed(3) + '&y=' + ny.toFixed(3), 'POST')
    .catch(function(){});
}

/* 视频单击对焦（触屏用 touchend 判断不是拖拽/缩放） */
var tapStart = { x: 0, y: 0, t: 0 };
stageEl.addEventListener('touchend', function(e) {
  if (e.changedTouches.length !== 1) return;
  var t = e.changedTouches[0];
  var dt = Date.now() - tapStart.t;
  var dx = Math.abs(t.clientX - tapStart.x);
  var dy = Math.abs(t.clientY - tapStart.y);
  /* 快速、位移小的才算点击，避免拖动/缩放误触 */
  if (dt < 300 && dx < 12 && dy < 12 && gScale < 1.01) {
    focusAt(t.clientX, t.clientY);
  }
});
stageEl.addEventListener('touchstart', function(e) {
  if (e.touches.length === 1) {
    tapStart = { x: e.touches[0].clientX, y: e.touches[0].clientY, t: Date.now() };
  }
});
/* 桌面端点击对焦（双击已用于全屏，这里只处理单击且排除双击间隔） */
var clickTimer = null;
stageEl.addEventListener('click', function(e) {
  if (e.target.id === 'fsBtn') return;
  if (clickTimer) { clearTimeout(clickTimer); clickTimer = null; return; }
  clickTimer = setTimeout(function() {
    clickTimer = null;
    focusAt(e.clientX, e.clientY);
  }, 240);
});

/* ── fMP4 / MSE 播放 ──
   浏览器 <video> 认容器不认裸流，所以服务端把 H.264 封成 fMP4：
   一个初始化段（ftyp+moov）+ 每帧一个 moof+mdat。
   这里按 box 边界切开，初始化段和 moof+mdat 分别塞进 SourceBuffer。 */
/* MJPEG 走 CPU 逐帧 JPEG 编码，实测稳定只有 16fps 且帧间隔抖动；
   H.264 走硬件编码器能稳 30fps（同样 1280x960）。所以只要浏览器支持 MSE，
   默认就用 H.264。用户手动关掉会记在 localStorage，别每次刷新都强行开回来。 */
var msePref = null;
try { msePref = localStorage.getItem('camstream_h264'); } catch (e) {}
var mse = { on: false, reader: null, sb: null, ms: null, url: null };

/* 自动切 H.264：等页面元素都挂好后（600ms 足够 bindSlider 那些跑完）再动视频源，
   太早调用会因为 video 元素还没布局好而启动失败。 */
setTimeout(function () {
  updateCodecUi();          /* 先把当前编码显示出来（默认 MJPEG） */
  if (msePref === '0') return;
  if (typeof toggleMse === 'function') toggleMse(true);
}, 600);

/*
 * MSE 卡死看门狗。
 *
 * 直播流只要在播，currentTime 就必须持续前进。连续 6 秒不动说明解码管线
 * 已经死了 —— 常见成因是编码器重建（改码率/分辨率/切镜头）在流上留了
 * PTS 空洞，或者初始化段过期，这类状态不会自己恢复，只能重连拿新初始化段。
 *
 * 上限 3 次：服务端真的停了的时候重连也没用，无限重连只会刷屏。
 * 一旦 currentTime 恢复前进就把计数清零。
 */
var mseWatchTimer = null;
var mseLastTime = -1;
var mseStuckCount = 0;
var mseReconnectCount = 0;

function stopMseWatch() {
  if (mseWatchTimer) { clearInterval(mseWatchTimer); mseWatchTimer = null; }
  mseLastTime = -1;
  mseStuckCount = 0;
}

function startMseWatch() {
  stopMseWatch();
  mseWatchTimer = setInterval(function () {
    if (!mse.on) { stopMseWatch(); return; }
    var v = document.getElementById('msePlayer');
    if (!v) return;
    if (v.currentTime === mseLastTime) {
      mseStuckCount++;
      if (mseStuckCount >= 3) {
        stopMseWatch();
        if (mseReconnectCount >= 3) {
          toast('画面持续无法恢复，点  手动重试');
          return;
        }
        mseReconnectCount++;
        toast('画面卡住，正在重连…');
        stopMse();
        setTimeout(function () { toggleMse(true); }, 400);
      }
    } else {
      mseLastTime = v.currentTime;
      mseStuckCount = 0;
      mseReconnectCount = 0;
    }
  }, 2000);
}

/* 服务端切分辨率/码率 → 重建编码器 → streamGeneration 变化 → 服务端主动收尾连接。
   浏览器看到的是 reader.done，那不是「播放结束」，要自动重连接上新流。
   计数必须放模块级：stopMse() 里会把 mse 对象整个重建，放里面每次都被清零。 */
var mseReconnects = 0;

function stopMse() {
  setTimeout(updateCodecUi, 0);
  stopMseWatch();
  mse.on = false;
  mse.busy = false;
  var mb = document.getElementById('btnMse');
  if (mb) mb.disabled = false;
  try { if (mse.reader) mse.reader.cancel(); } catch (e) {}
  var v = document.getElementById('msePlayer');
  if (v) { try { v.pause(); } catch (e) {} v.style.display = 'none'; try { v.removeAttribute('src'); v.load(); } catch (e) {} }
  try { if (mse.url) URL.revokeObjectURL(mse.url); } catch (e) {}
  mse = { on: false, busy: false, reader: null, sb: null, ms: null, url: null };
}

/* 当前编码状态显示。按钮文字表示「当前正在用什么」，
   不是「点了会变成什么」——之前那样写会让人以为正在用 MJPEG。 */
function updateCodecUi() {
  var btn = document.getElementById('btnMse');
  var badge = document.getElementById('codecBadge');
  var on = (typeof mse !== 'undefined' && mse.on);
  if (btn) {
    if (on) {
      btn.textContent = ' H.264';
      btn.title = '当前播放：H.264 (fMP4/MSE) — 点击切换到 MJPEG';
      btn.classList.add('codec-on');
    } else {
      btn.textContent = ' MJPEG';
      btn.title = '当前播放：MJPEG — 点击切换到 H.264（更省带宽、30fps 更流畅）';
      btn.classList.remove('codec-on');
    }
  }
  if (badge) {
    badge.textContent = on ? 'H.264' : 'MJPEG';
    if (on) badge.classList.add('h264'); else badge.classList.remove('h264');
  }
}

async function toggleMse(forceOn) {
  var btn = document.getElementById('btnMse');
  var img = document.getElementById('video');
  /* 防重复提交：建流是异步多分支的，连点会在 sourceopen 前重复 createObjectURL，
     导致流卡死。busy 在建流开始置位，按钮禁用并显示「连接中…」，
     在 sourceopen / 失败分支 / stopMse 里统一复位。 */
  function mseRelease() {
    mse.busy = false;
    if (btn) btn.disabled = false;
    updateCodecUi();
  }
  if (mse.busy) return;
  /* forceOn === true  强制开（页面加载自动调用）
     forceOn === false 强制关
     不传        当前行为取反（按钮点击） */
  if (forceOn === true && mse.on) return;
  if (forceOn === false && mse.on) {
    stopMse();
    if (img) { img.src = '/video?t=' + Date.now(); img.style.display = ''; }
    updateCodecUi();
    if (forceOn === undefined) { try { localStorage.setItem('camstream_h264', '0'); } catch (e) {} }
    return;
  }
  if (mse.on) {
    stopMse();
    if (img) { img.src = '/video?t=' + Date.now(); img.style.display = ''; }
    if (btn) updateCodecUi()
    toast('已切回 MJPEG');
    return;
  }
  if (!window.MediaSource) { toast('浏览器不支持 MSE，请继续用 MJPEG'); return; }

  /* 从这里开始真正建流：置 busy 锁住按钮，防止重复点击 */
  mse.busy = true;
  if (btn) { btn.disabled = true; btn.textContent = '连接中…'; }

  /* codec 串必须和实际轨道严格一致：
     服务端有音轨而这里没声明 mp4a → 音频被丢掉；
     服务端没音轨而这里声明了 mp4a → addSourceBuffer 抛 NotSupportedError。
     所以先问一次 /api/state。 */
  var st = null;
  try {
    st = await (await fetch('/api/state', { credentials: 'same-origin' })).json();
  } catch (e) {}
  var hasAudio = !!(st && st.audioRunning);
  /* P2-18: codec 串用服务端从真实 SPS 算出的 hex，不再硬编码 Baseline 3.1。
     编码器输出 High 4.1 时用 avc1.42E01E 会被 isTypeSupported 拒绝。 */
  var codecHex = (st && st.codecHex) || '42E01E';
  var MIME = 'video/mp4; codecs="avc1.' + codecHex + (hasAudio ? ',mp4a.40.2' : '') + '"';
  if (!MediaSource.isTypeSupported(MIME) && hasAudio) {
    MIME = 'video/mp4; codecs="avc1.' + codecHex + '"';
    hasAudio = false;
  }
  if (!MediaSource.isTypeSupported(MIME)) { toast('浏览器不支持 H.264 解码（avc1.' + codecHex + '）'); mseRelease(); return; }

  var v = document.getElementById('msePlayer');
  /* 原来是 muted（自动播放横幅需要）。有音轨时要取消静音，
     否则用户会以为"没声音"。非静音自动播放可能被浏览器拦，拦了就提示点一下。 */
  v.muted = !hasAudio;
  var ms = new MediaSource();
  mse.on = true; mse.ms = ms;
  mse.url = URL.createObjectURL(ms);
  v.src = mse.url;
  if (img) img.style.display = 'none';
  v.style.display = '';
  if (btn) updateCodecUi()

  ms.addEventListener('sourceopen', function () {
    mseRelease();   /* 已连上：解除 busy，按钮文字交给 updateCodecUi */
    var sb;
    try { sb = ms.addSourceBuffer(MIME); } catch (e) { toast('MSE 初始化失败'); stopMse(); return; }
    /* segments 模式不要求缓冲连续，直播流边走边播不用等，延迟比默认的 sequence 模式低 */
    try { sb.mode = 'segments'; } catch (e) {}
    mse.sb = sb;
    var queue = [];
    var pending = null;

    function pump() {
      if (!sb || sb.updating || queue.length === 0) return;
      try { sb.appendBuffer(queue.shift()); } catch (e) { return; }
      try { v.play().catch(function () {}); } catch (e) {}
      /* 直播流必须一直贴着"最新一帧"播，否则延迟只会越积越大：
         浏览器是按 currentTime 匀速播的，而摄像头每秒都在往后怼新帧，
         一旦某次解码慢了一点，落后量就永久留在那里，看几分钟就延迟几十秒。

         两条规则：
           落后 > 1.5s → 直接跳到直播边缘前 0.3s（宁可丢一小段也要追上）
           缓冲 > 6s   → 砍掉 currentTime 之前的老数据，控制内存 */
      try {
        var b = v.buffered;
        if (b.length > 0) {
          var liveEdge = b.end(b.length - 1);
          if (liveEdge - v.currentTime > 1.5) {
            v.currentTime = Math.max(b.start(0), liveEdge - 0.3);
          }
          /* 缓冲清理阈值放宽到 60 秒：remove() 会触发 SourceBuffer 的 updating 状态，
             频繁调用反而制造卡顿和音频爆音。正常观看时缓冲增长对播放毫无影响
             （追直播边缘的规则已经把 currentTime 钉在最新位置），
             只在长时间挂机、内存压力确实大了才清一次，一次砍掉大半。 */
          if (liveEdge - b.start(0) > 60 && v.currentTime - b.start(0) > 30) {
            sb.remove(b.start(0), v.currentTime - 10);
          }
        }
      } catch (e) {}
    }
    sb.addEventListener('updateend', pump);
    startMseWatch();

    fetch('/stream.mp4', { credentials: 'same-origin' }).then(function (res) {
      if (!res.ok) { toast('H.264 流 HTTP ' + res.status); stopMse(); return; }
      var reader = res.body.getReader();
      mse.reader = reader;
      var buf = new Uint8Array(0);

      function concat(a, b) {
        var out = new Uint8Array(a.length + b.length);
        out.set(a, 0); out.set(b, a.length);
        return out;
      }

      function loop() {
        reader.read().then(function (r) {
          if (!mse.on) { return; }
          if (r.done) {
            /* 流被服务端收尾（切分辨率/码率）——自动重连，别显示成「流已结束」 */
            if (mseReconnects < 5) {
              mseReconnects++;
              setTimeout(function () {
                if (!mse.on) { return; }
                stopMse();
                toggleMse(true);
              }, 250);
            } else {
              mseReconnects = 0;
              toast('流已结束（重连 5 次仍未恢复）');
              stopMse();
            }
            return;
          }
          mseReconnects = 0;   // 收到数据 = 连接健康，计数归零
          buf = concat(buf, r.value);
          while (buf.length >= 8) {
            var dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
            var size = dv.getUint32(0);
            if (size < 8 || size > buf.length) break;
            var type = String.fromCharCode(buf[4], buf[5], buf[6], buf[7]);
            var box = buf.slice(0, size);
            buf = buf.slice(size);
            /* 队列上限：解码跟不上时丢最老的段，别让延迟越积越大。
               保留 ftmp/moov（初始化段）否则后面的段解不出来。 */
            if (queue.length > 60) {
              var init = [];
              for (var qi = 0; qi < queue.length; qi++) {
                var qb = queue[qi];
                if (qb.length >= 8) {
                  var qt = String.fromCharCode(qb[4], qb[5], qb[6], qb[7]);
                  if (qt === 'ftyp' || qt === 'moov') init.push(qb);
                }
              }
              queue = init;
            }
            if (type === 'ftyp' || type === 'moov') queue.push(box);
            else if (type === 'moof') pending = box;
            else if (type === 'mdat' && pending) { queue.push(concat(pending, box)); pending = null; }
            pump();
          }
          loop();
        }).catch(function () {});
      }
      loop();
    }).catch(function (e) { toast('连接失败: ' + e.message); stopMse(); });
  }, { once: true });
}

/* ── 固定帧率：对抗暗光自动降帧 ──
   手机在暗光下会主动把帧率从 30 降到 15 甚至 7.5（AE 挑低档换长曝光）。
   锁到固定档能强制它保持帧率，代价是暗处画面会更暗一点。 */
var fixTimer = null;
function bindFixSlider() {
  var el = document.getElementById('fixSlider');
  if (!el) return;
  el.addEventListener('input', function () {
    var v = parseInt(el.value, 10);
    markSliderTouched('fixSlider');
    document.getElementById('fixVal').textContent = v > 0 ? (v + 'fps') : '自动';
    fillSlider(el);
    clearTimeout(fixTimer);
    fixTimer = setTimeout(function () { postApi('/api/fixedfps?v=' + v); }, 350);
  });
}

/* ── H.264 码率 ── */
var brTimer = null;
function bindBrSlider() {
  var el = document.getElementById('brSlider');
  if (!el) return;
  el.addEventListener('input', function () {
    var kb = parseInt(el.value, 10);
    markSliderTouched('brSlider');
    document.getElementById('brVal').textContent = kb >= 1000
      ? (kb / 1000).toFixed(1) + 'M' : kb + 'k';
    fillSlider(el);
    clearTimeout(brTimer);
    brTimer = setTimeout(function () { postApi('/api/bitrate?v=' + (kb * 1000)); }, 400);
  });
}

/* ── 自适应码率开关 ──
   客户端 App 每秒上报解码 fps，服务端连续低 fps 自动降码率。
   手动拖码率滑块会自动关闭自适应，这里可以重新开启。 */
var adaptiveOn = true;
function toggleAdaptive() {
  adaptiveOn = !adaptiveOn;
  postApi('/api/adaptive?on=' + (adaptiveOn ? '1' : '0')).then(function () {
    updateAdaptiveBtn();
    toast(adaptiveOn ? '自适应码率已开启' : '自适应码率已关闭');
  }).catch(function () {});
}
function updateAdaptiveBtn() {
  var b = document.getElementById('btnAdaptive');
  if (!b) return;
  b.textContent = adaptiveOn ? '开启中' : '已关闭';
  b.classList.toggle('on', adaptiveOn);
  var h = document.getElementById('adaptiveHint');
  if (h) h.textContent = adaptiveOn ? '卡顿时自动降码率' : '手动模式';
}

/* ── 关键帧间隔：越短，新客户端出图越快 ── */
var gopTimer = null;
function bindGopSlider() {
  var el = document.getElementById('gopSlider');
  if (!el) return;
  el.addEventListener('input', function () {
    var v = parseInt(el.value, 10);
    markSliderTouched('gopSlider');
    document.getElementById('gopVal').textContent = v + 's';
    fillSlider(el);
    clearTimeout(gopTimer);
    gopTimer = setTimeout(function () { postApi('/api/gop?v=' + v); }, 400);
  });
}

function postApi(path) {
  return fetch(path, { method: 'POST', credentials: 'same-origin' }).catch(function () {});
}

function initNewSliders() {
  bindFixSlider(); bindBrSlider(); bindGopSlider();
  ['fixSlider', 'brSlider', 'gopSlider'].forEach(function (id) {
    var el = document.getElementById(id);
    if (el) fillSlider(el);
  });
}

function toggleStream() {
  var stopping = !(state && state.manualPaused);
  /* 停止是破坏性操作：别的设备正在看的时候尤其不能一键就断 */
  if (stopping) {
    var viewers = (state && state.videoClients) || 0;
    var msg = viewers > 0
      ? '当前有 ' + viewers + ' 位观众正在观看，关闭后他们的画面会立即中断。确定关闭？'
      : '关闭后本机停止出图，需要时再点「 恢复出图」重新开始。确定关闭？';
    if (!window.confirm(msg)) return;
  }
  var btn = document.getElementById('btnStream');
  btn.disabled = true;

  api('/api/pause?on=' + (stopping ? '0' : '1'), 'POST').then(function(){
    var v = document.getElementById('video');
    if (stopping) {
      /* 断开 MJPEG 连接：光调后端 API 不够，浏览器那条 <img> 流还连着 */
      v.src = '';
      v.style.display = 'none';
      toast('已暂停出图');
    } else {
      v.style.display = 'block';
      v.src = '/video?t=' + Date.now();
      toast('已恢复出图');
    }
    setTimeout(refresh, 200);
  }).catch(function(){
    toast('操作失败', true);
  }).then(function(){
    btn.disabled = false;
  });
}

/* Tab 切换。默认停在「控制」，因为那是最高频的操作 */
var currentTab = 'control';
/* ── 面板收起/展开 ──
   收起后只留 Tab 栏，视频能看全。状态记在 localStorage，
   下次打开还是你上次的习惯。 */
function toggleTabsPanel() {
  var p = document.querySelector('.tabs-panel');
  var fold = document.getElementById('tabFold');
  if (!p) return;
  var collapsed = p.classList.toggle('collapsed');
  if (fold) {
    fold.textContent = collapsed ? '▴' : '▼';
    fold.setAttribute('aria-expanded', collapsed ? 'false' : 'true');
  }
  /* 面板高度变了，视频的居中基准跟着变。
     等过渡（.28s）跑完再量，否则读到的是动画中途的高度。 */
  setTimeout(syncPanelSpace, 320);
  try { localStorage.setItem('camstream_tabs_collapsed', collapsed ? '1' : '0'); } catch (e) {}
}

function initTabsPanel() {
  var saved = null;
  try { saved = localStorage.getItem('camstream_tabs_collapsed'); } catch (e) {}
  setTimeout(syncPanelSpace, 200);
  if (saved === '1') {
    var p = document.querySelector('.tabs-panel');
    var fold = document.getElementById('tabFold');
    if (p) p.classList.add('collapsed');
    if (fold) fold.textContent = '▴';
  }
}

function switchTab(name) {
  currentTab = name;
  var tabs = document.querySelectorAll('.tab');
  for (var i = 0; i < tabs.length; i++) {
    tabs[i].classList.toggle('active', tabs[i].getAttribute('data-tab') === name);
  }
  var panes = document.querySelectorAll('.tab-pane');
  for (var j = 0; j < panes.length; j++) {
    panes[j].classList.toggle('active', panes[j].id === 'pane-' + name);
  }
  /* 连接 Tab 的数据只有切进去才拉，且只在可见时轮询 —— 主循环的 /api/state
     已经每 1.5 秒一次，历史最多 200 条，再塞进去会把那个响应撑大好几倍 */
  if (name === 'clients') {
    loadClients();
    if (!connTimer) connTimer = setInterval(loadClients, 3000);
  } else if (connTimer) {
    clearInterval(connTimer);
    connTimer = null;
  }
  /* 「服务」页：启动行为和流地址都现拉 —— 这些可能被 App 端改过 */
  if (name === 'addr') {
    loadBehavior();
    loadStreamUrls();
  }
}

/* ── 连接用户 / 历史记录 ── */

var connTimer = null;

/** HTML 转义。IP 和 User-Agent 是对端可控的字符串，直接拼进 innerHTML 会被注入 */
function escHtml(v) {
  if (v === null || v === undefined) return '';
  return String(v)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

/** 时长友好化：秒 / 分秒 / 时分 */
function fmtDur(ms) {
  var s = Math.floor((ms || 0) / 1000);
  if (s < 60) return s + ' 秒';
  var m = Math.floor(s / 60);
  if (m < 60) return m + ' 分' + (s % 60 < 10 ? '0' : '') + (s % 60) + ' 秒';
  var h = Math.floor(m / 60);
  return h + ' 时' + (m % 60 < 10 ? '0' : '') + (m % 60) + ' 分';
}

function loadClients() {
  fetch('/api/clients', { credentials: 'same-origin' })
    .then(function (r) { return r.json(); })
    .then(function (d) { renderClients(d); })
    .catch(function () { /* 轮询失败静默，下一轮再试 */ });
}

function renderClients(d) {
  var curBox = document.getElementById('connCurList');
  var hisBox = document.getElementById('connHisList');
  if (!curBox || !hisBox) return;

  /* ── 当前连接 ── */
  var cur = (d && d.current) || [];
  document.getElementById('connNow').textContent = cur.length;
  if (cur.length === 0) {
    curBox.innerHTML = '<div class="conn-empty">暂无设备连接</div>';
  } else {
    var h = '';
    for (var i = 0; i < cur.length; i++) {
      var c = cur[i];
      var k = String(c.kind || '').toLowerCase();
      h += '<div class="conn-item">' +
             '<span class="conn-kind k-' + escHtml(k) + '">' + escHtml(c.kind) + '</span>' +
             '<div class="conn-main">' +
               '<div class="conn-ip">' + escHtml(c.ip) +
                 '<span class="conn-via">' + escHtml(c.via) + '</span>' +
               '</div>' +
               '<div class="conn-sub">' + escHtml(c.client) + ' · ' + escHtml(c.startedText) + ' 起</div>' +
             '</div>' +
             '<span class="conn-elapsed">' + fmtDur(c.elapsedMs) + '</span>' +
           '</div>';
    }
    curBox.innerHTML = h;
  }

  /* ── 历史 ── */
  var his = (d && d.history) || [];
  document.getElementById('connHisCount').textContent = his.length;
  if (his.length === 0) {
    hisBox.innerHTML = '<div class="conn-empty">暂无记录</div>';
    return;
  }
  var g = '';
  for (var j = 0; j < his.length; j++) {
    var e = his[j];
    var on = e.type === 'connect';
    var k2 = String(e.kind || '').toLowerCase();
    var tail = on ? '连接' : ('断开 · 持续 ' + fmtDur(e.durationMs));
    g += '<div class="conn-item">' +
           '<span class="conn-dot ' + (on ? 'on' : 'off') + '"></span>' +
           '<span class="conn-time">' + escHtml(e.timeText) + '</span>' +
           '<span class="conn-kind k-' + escHtml(k2) + '">' + escHtml(e.kind) + '</span>' +
           '<div class="conn-main">' +
             '<div class="conn-ip">' + escHtml(e.ip) +
               '<span class="conn-via">' + escHtml(e.via) + '</span>' +
               ' · ' + tail + '</div>' +
             '<div class="conn-sub">' + escHtml(e.client) + '</div>' +
           '</div>' +
         '</div>';
  }
  hisBox.innerHTML = g;
}

/* ── 启动行为 ── */

var behLoaded = false;

function loadBehavior() {
  fetch('/api/behavior', { credentials: 'same-origin' })
    .then(function (r) { return r.json(); })
    .then(function (d) {
      behLoaded = true;
      document.getElementById('behAutoStart').checked = !!d.autoStart;
      var sel = document.getElementById('behAutoLock');
      sel.value = String(d.autoLockMin || 0);
      var desc = document.getElementById('behLockDesc');
      var min = d.autoLockMin || 0;
      var tail = d.deviceAdmin ? '' : ' · 未授权，选了时长也不会熄屏';
      desc.textContent = (min <= 0 ? '已关闭' : ('无人操作 ' + min + ' 分钟后熄屏')) + tail;
      desc.style.color = d.deviceAdmin ? '' : 'var(--warn-fg)';
    })
    .catch(function () {});
}

function saveBehavior() {
  if (!behLoaded) return;          // 还在加载中就别回写，会把刚拉的覆盖掉
  var body = {
    autoStart: document.getElementById('behAutoStart').checked,
    autoLockMin: parseInt(document.getElementById('behAutoLock').value, 10) || 0
  };
  fetch('/api/behavior', {
    method: 'POST',
    credentials: 'same-origin',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body)
  })
    .then(function (r) { return r.json(); })
    .then(function () { loadBehavior(); toast('已保存'); })
    .catch(function () { toast('保存失败', true); });
}

/* ── 流地址 ── */

function loadStreamUrls() {
  fetch('/api/stream-urls', { credentials: 'same-origin' })
    .then(function (r) { return r.json(); })
    .then(function (d) {
      var box = document.getElementById('streamUrls');
      if (!box) return;
      var items = (d && d.items) || [];
      if (!items.length) { box.innerHTML = '<div class="conn-empty">暂无</div>'; return; }
      /* 内容没变就别重写 innerHTML —— 每次赋值都会重建 DOM 并触发一次重排，
         1.5 秒一轮询下来就是持续掉帧。用字符串比对跳过无变化的情况。 */
      var h0 = '';
      for (var j = 0; j < items.length; j++) { h0 += items[j].label + '|' + items[j].url + ';'; }
      if (box.__sig === h0) return;
      box.__sig = h0;
      var h = '';
      for (var i = 0; i < items.length; i++) {
        var it = items[i];
        h += '<div class="su-row">' +
               '<span class="su-label">' + escHtml(it.label) + '</span>' +
               '<span class="su-url" onclick="copyUrl(this)" title="' + escHtml(it.url) + '">' +
                 escHtml(it.url) + '</span>' +
               '<button class="su-copy" onclick="copyUrl(this)">复制</button>' +
             '</div>';
      }
      box.innerHTML = h;
    })
    .catch(function () {});
}

function copyUrl(el) {
  // 传进来的可能是 .su-url（点文字）也可能是 .su-copy（点按钮）
  var t = el.classList.contains('su-url')
    ? (el.textContent || '')
    : ((el.parentNode.querySelector('.su-url') || el).textContent || '');
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(t).then(function () { toast('已复制'); })
      .catch(function () { fallbackCopy(t); });
  } else {
    fallbackCopy(t);
  }
}

function fallbackCopy(t) {
  /* 局域网是 http，navigator.clipboard 需要安全上下文可能不可用，退回 execCommand */
  try {
    var ta = document.createElement('textarea');
    ta.value = t; ta.style.position = 'fixed'; ta.style.opacity = '0';
    document.body.appendChild(ta); ta.select();
    document.execCommand('copy');
    document.body.removeChild(ta);
    toast('已复制');
  } catch (e) { toast('复制失败', true); }
}

function randomizePwd() {
  if (!confirm('随机重置会生成一个新密码，并使所有已登录的浏览器失效。继续？')) return;
  fetch('/api/password/reset', { method: 'POST', credentials: 'same-origin' })
    .then(function (r) { return r.json(); })
    .then(function (d) {
      if (!d || !d.ok) { toast('重置失败', true); return; }
      /* 新密码直接弹出来让人抄 —— toast 两秒就没了，密码抄不下来 */
      alert('新密码：' + d.pwd + '\n\n旧登录已全部失效，请用新密码重新登录。');
      var el = document.getElementById('newPwd');
      if (el) el.value = '';
    })
    .catch(function () { toast('重置失败', true); });
}

function clearConnHistory() {
  if (!confirm('清空全部连接历史记录？此操作不可撤销。')) return;
  fetch('/api/clients/clear', { method: 'POST', credentials: 'same-origin' })
    .then(function (r) { return r.json(); })
    .then(function () { loadClients(); })
    .catch(function () {});
}

/*
 * 地址列表折叠状态。
 * 一台机器常见 1 个 IPv4 + 6 个 IPv6（每块网卡一个 link-local + 一个全局），
 * 全列出来实测 628px —— 单这一块就占满一屏，服务页其余三组全被挤下去。
 * 默认只露 3 条，需要的人点一下展开。
 */
var addrExpanded = false;

function renderAddresses(list, port, rtspPort) {
  var box = document.getElementById('addrList');
  var hint = document.getElementById('addrHint');
  if (!list || !list.length) {
    hint.textContent = '未检测到可用地址';
    box.innerHTML = '';
    return;
  }
  var v4 = list.filter(function(a){ return !a.v6; });
  var v6 = list.filter(function(a){ return a.v6; });
  hint.textContent = 'IPv4 ' + v4.length + ' 个 · IPv6 ' + v6.length + ' 个，点击复制';

  var sig = list.map(function(a){ return a.ip; }).join('|');
  if (box.dataset.sig === sig) return;
  box.dataset.sig = sig;
  box.innerHTML = '';

  /* RTSP 低延迟通道：单独放最上面。
     和下面的 HTTP 地址不是一回事 —— HTTP 走 fMP4/MSE 有缓冲延迟，
     RTSP 是 RTP/UDP 直发，专业播放器（mpv/VLC）和 NVR 都用这个。 */
  var v4first = null;
  for (var i = 0; i < list.length; i++) { if (!list[i].v6) { v4first = list[i]; break; } }
  if (v4first && rtspPort) {
    var rtspUrl = 'rtsp://' + v4first.ip + ':' + rtspPort + '/live';
    var rrow = document.createElement('div');
    rrow.className = 'addr-item rtsp';
    rrow.title = '点击复制 ' + rtspUrl;
    var rtag = document.createElement('span');
    rtag.className = 'v rtsp-tag';
    rtag.textContent = 'RTSP';
    var rtxt = document.createElement('span');
    rtxt.className = 'addr';
    rtxt.textContent = rtspUrl;
    rrow.appendChild(rtag);
    rrow.appendChild(rtxt);
    rrow.addEventListener('click', function() {
      if (window.__copyRtsp) { window.__copyRtsp(rtspUrl); }
      else if (navigator.clipboard) { navigator.clipboard.writeText(rtspUrl); }
    });
    box.appendChild(rrow);

    // 一行小字说明这个地址怎么用 —— 光给 URL 用户不知道该拿它干嘛
    var rhint = document.createElement('div');
    rhint.className = 'rtsp-hint';
    rhint.innerHTML = '<b>低延迟通道</b> · mpv / VLC / ffplay 直接打开，也可接入 Frigate、Home Assistant';
    box.appendChild(rhint);
  }

  var ADDR_COLLAPSED = 3;
  var shown = addrExpanded ? list : list.slice(0, ADDR_COLLAPSED);
  shown.forEach(function(a) {
    var row = document.createElement('div');
    row.className = 'addr-item' + (a.linkLocal ? ' ll' : '');
    row.title = '点击复制 ' + a.url;

    var tag = document.createElement('span');
    tag.className = 'v ' + (a.v6 ? 'v6' : 'v4');
    tag.textContent = a.v6 ? 'v6' : 'v4';

    var ip = document.createElement('span');
    ip.className = 'ip';
    ip.textContent = a.ip + (a.linkLocal ? '  (仅本链路)' : '');

    var ifn = document.createElement('span');
    ifn.className = 'ifn';
    ifn.textContent = a.iface;

    var cp = document.createElement('span');
    cp.className = 'cp';
    cp.textContent = '复制';

    row.appendChild(tag);
    row.appendChild(ip);
    row.appendChild(ifn);
    row.appendChild(cp);

    row.addEventListener('click', function() {
      copyText(a.url, '已复制 ' + a.url);
    });

    box.appendChild(row);
  });
  /* 多于 3 条时给一个展开/收起入口 —— 折叠不该让人以为「地址就这么多」 */
  if (list.length > ADDR_COLLAPSED) {
    var more = document.createElement('button');
    more.type = 'button';
    more.className = 'addr-more';
    more.textContent = addrExpanded
      ? '收起地址'
      : ('展开全部 ' + list.length + ' 个地址');
    more.addEventListener('click', function() {
      addrExpanded = !addrExpanded;
      box.dataset.sig = '';          // 清掉去重标记，强制重渲染
      renderAddresses(list, port, rtspPort);
    });
    box.appendChild(more);
  }

}

function copyText(text, okMsg) {
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(text).then(function(){ toast(okMsg); })
      .catch(function(){ toast(text); });
  } else {
    var ta = document.createElement('textarea');
    ta.value = text;
    ta.style.position = 'fixed'; ta.style.opacity = '0';
    document.body.appendChild(ta); ta.select();
    try { document.execCommand('copy'); toast(okMsg); } catch(e) { toast(text); }
    document.body.removeChild(ta);
  }
}

/* 麦克风开关。注意：音频只走 fMP4（/stream.mp4），
   MJPEG 和裸 H.264 都没有音轨，切过去就听不到声音。 */
/* ── 服务通道开关 ── */
function toggleRtsp() {
  var next = !(state && state.rtspEnabled);
  fetch('/api/rtsp?on=' + (next ? '1' : '0'), { method: 'POST', credentials: 'same-origin' })
    .then(function (r) { return r.json(); })
    .then(function (d) {
      toast(d.rtspEnabled ? 'RTSP 直连已开启（8554）' : 'RTSP 直连已关闭，8554 端口释放');
      refresh();
    })
    .catch(function () { toast('设置失败', true); });
}

function toggleRtspTunnel() {
  var next = !(state && state.rtspTunnelEnabled);
  fetch('/api/rtsp-tunnel?on=' + (next ? '1' : '0'), { method: 'POST', credentials: 'same-origin' })
    .then(function (r) { return r.json(); })
    .then(function (d) {
      toast(d.tunnelEnabled ? 'RTSP 隧道已开启（走 8080）' : 'RTSP 隧道已关闭');
      refresh();
    })
    .catch(function () { toast('设置失败', true); });
}

/* 把 /api/state 的通道开关同步到按钮和提示文字 */
function syncChannels(s) {
  if (!s) return;
  var br = document.getElementById('btnRtsp');
  var bt = document.getElementById('btnTunnel');
  var hint = document.getElementById('chHint');
  if (br) {
    br.className = s.rtspEnabled ? 'on' : '';
    br.textContent = (s.rtspEnabled ? ' RTSP 直连 已开' : ' RTSP 直连 已关');
  }
  if (bt) {
    bt.className = s.rtspTunnelEnabled ? 'on warn' : '';
    bt.textContent = (s.rtspTunnelEnabled ? ' RTSP 隧道 已开' : ' RTSP 隧道 已关');
  }
  if (hint) {
    var parts = [];
    parts.push(s.rtspEnabled ? '直连 <b>rtsp://&lt;IP&gt;:8554/live</b>（需能访问 8554）'
                             : '直连已关（8554 不监听）');
    parts.push(s.rtspTunnelEnabled
      ? '隧道 <b>rtsp://&lt;IP&gt;:8080/live</b>（VLC 勾选 HTTP 隧道，只走 8080）'
      : '隧道已关');
    if (s.rtspTunnelClients > 0) parts.push('当前隧道连接 <b>' + s.rtspTunnelClients + '</b> 条');
    hint.innerHTML = parts.join(' · ');
  }
}

function toggleAudio() {
  var btn = document.getElementById('btnAudio');
  var next = !(state && state.audioEnabled);
  fetch('/api/audio?on=' + (next ? '1' : '0'), { method: 'POST', credentials: 'same-origin' })
    .then(function (r) { return r.json(); })
    .then(function (d) {
      toast(d.audioEnabled ? '麦克风已开启' : '麦克风已关闭');
      // 音频状态变了，正在播的 fMP4 需要重连才能带/不带音轨
      if (mse && mse.on) {
        stopMse();
        setTimeout(function () { toggleMse(); }, 300);
      }
      refresh();
    })
    .catch(function () { toast('设置失败', true); });
}

function toggleMirror() {
  var on = !(state && state.mirror);
  api('/api/mirror?on=' + (on ? '1' : '0'), 'POST').then(function(){
    toast(on ? '画面已镜像' : '镜像已关闭');
    setTimeout(refresh, 200);
  }).catch(function(e){ toast('操作失败', true); });
}

function copyLink(path) {
  var url = location.origin + path;
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(url).then(function(){ toast('已复制 ' + url); });
  } else {
    var ta = document.createElement('textarea');
    ta.value = url;
    ta.style.position = 'fixed'; ta.style.opacity = '0';
    document.body.appendChild(ta); ta.select();
    try { document.execCommand('copy'); toast('已复制 ' + url); } catch(e) { toast(url); }
    document.body.removeChild(ta);
  }
}

/* ── 滑块事件（松手才提交，避免拖动时刷接口）── */
function bindSlider(id, path, scale) {
  var el = document.getElementById(id);
  el.addEventListener('input', function(){
    markSliderTouched(id);
    var v = parseFloat(el.value);
    if (id === 'expSlider') document.getElementById('expVal').textContent = (v > 0 ? '+' : '') + v;
    else document.getElementById('zoomVal').textContent = v.toFixed(1) + 'x';
    fillSlider(el);
  });
  el.addEventListener('change', function(){
    var v = el.value;
    api(path + '?v=' + v, 'POST').then(function(){ setTimeout(refresh, 300); })
      .catch(function(){ toast('设置失败', true); });
  });
}
bindSlider('expSlider', '/api/exposure');
/* 滑条调的是摄像头真变焦，所以要把双指手势留下的 CSS 缩放清掉，
   不然就是「摄像头放大 + CSS 也放大」的双重放大。 */
bindSlider('zoomSlider', '/api/zoom');
(function () {
  var zs = document.getElementById('zoomSlider');
  if (zs) {
    zs.addEventListener('input', function () {
      if (gScale > 1.01) resetGesture();
    });
  }
})();
bindSlider('qSlider', '/api/quality');

/* 新增的三个滑块（固定帧率 / H.264 码率 / 关键帧间隔）*/
initNewSliders();

/* 恢复上次的面板收起状态 */
initTabsPanel();
bindSlider('fpsSlider', '/api/fps');
bindSlider('isoSlider', '/api/manual');

/* ── 键盘快捷键 ── */
document.addEventListener('keydown', function(e){
  if (e.target.tagName === 'INPUT' || e.target.tagName === 'SELECT') return;
  var k = e.key.toLowerCase();
  if (k === 'f') { e.preventDefault(); toggleFs(); }
  else if (k === 'c') { e.preventDefault(); switchCamera(); }
  else if (k === 'r') { e.preventDefault(); cycleResolution(); }
  else if (k === 't') { e.preventDefault(); toggleTorch(); }
  else if (k === 'm') { e.preventDefault(); toggleMirror(); }
  else if (k === 'h') { e.preventDefault(); toggleTabsPanel(); }
  else if (k === 'escape') {
    var mn = document.querySelector('main');
    if (mn && mn.classList.contains('css-fs')) fallbackFs(mn);
  }
});

/* ── 启动 ── */
switchTab('control');
refresh();
setInterval(refresh, 1500);

/* 页面隐藏时停止轮询省流量；失败自动重连视频 */
document.addEventListener('visibilitychange', function(){
  if (!document.hidden) {
    var v = document.getElementById('video');
    if (v && v.style.display !== 'none') v.src = '/video?t=' + Date.now();
    refresh();
  }
});
</script>
</body>
</html>
"""
}
