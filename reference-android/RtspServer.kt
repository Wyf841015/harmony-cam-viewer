package com.hermes.camstream

import android.util.Base64
import android.util.Log
import java.io.BufferedReader
import java.io.InputStreamReader
import java.io.OutputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 极简 RTSP 服务器。
 *
 * 为什么值得单独写一个：
 *   HTTP + fMP4（MSE）这条路要经过「容器封装 → 浏览器 SourceBuffer → 缓冲排期」，
 *   延迟天然在 1 秒以上，而且一旦缓冲策略没调好就会周期性顿。
 *   RTSP/RTP 是 UDP 直发，没有应用层缓冲，客户端收到就能解 —— 延迟通常 200ms 以内，
 *   mpv / VLC / Frigate / Home Assistant / 各种 NVR 都能直接拉。
 *
 * 实现取舍：
 *   - 只做单路 H.264 视频，不带音频（AAC 进 RTSP 要另外打包，先不做）
 *   - 只支持 RTP/AVP/UDP unicast（TCP interleaved 不做，局域网 UDP 足够）
 *   - 不做 ONVIF / RTCP 反馈（收不到 NACK 就不重传，UDP 丢了就丢了）
 *   - 时间戳按固定帧率推进（90kHz 时钟）
 *
 * 协议流程（标准 RFC 2326）：
 *   OPTIONS  → 告诉客户端支持哪些方法
 *   DESCRIBE → 回 SDP，里面带 SPS/PPS（sprop-parameter-sets）
 *   SETUP    → 协商端口，服务器建 UDP socket
 *   PLAY     → 开始推
 *   TEARDOWN → 结束
 */
class RtspServer(
    private val port: Int = 8554,
    private val controller: CameraController,
    private val frameRate: () -> Int = { 30 }
) {
    companion object {
        private const val TAG = "RtspServer"

        /** 同时连的 RTSP 客户端上限（每路都要单独 UDP 发包，太多会拖垮主线程） */
        private const val MAX_CLIENTS = 6

        /** 单个 RTP 包的 payload 上限。以太网 MTU 1500 - IP头20 - UDP头8 - RTP头12 = 1460，
         *  留点余量取 1400，避免某些网络路径上被分片 */
        private const val RTP_PAYLOAD_MAX = 1400

        /** RTP 时间戳时钟：H.264 固定 90kHz */
        private const val CLOCK_RATE = 90000

        /** 后台巡检间隔：PLAY 后读超时被关掉，靠它兜底识别僵尸会话 */
        private const val SESSION_SWEEP_INTERVAL_MS = 30_000L
        /** 会话超过这个时长没有任何活动就清理（播放期间由帧回调持续刷新） */
        private const val SESSION_IDLE_TIMEOUT_MS = 180_000L
    }

    private var serverSocket: ServerSocket? = null
    /** 后台巡检线程：soTimeout=0 后 readLine() 会永久阻塞，只能靠定时巡检清理僵尸会话 */
    private var sweepThread: Thread? = null
    private val running = AtomicBoolean(false)
    private val sessions = CopyOnWriteArrayList<Session>()

    /**
     * 已 accept 的客户端 TCP socket。
     *
     * ServerSocket.close() 不影响已建立的连接，而 PLAY 之后 soTimeout=0，
     * 读线程会永久阻塞在 readLine()。不记下这些 socket，stop() 之后
     * 客户端线程、socket、以及对 sessions 的引用全部泄漏 —— 客户端看到的是
     * 「连接还挂着但没画面」而不是干净断开，再次 start() 还会新旧线程共存。
     */
    private val clientSockets = java.util.Collections.newSetFromMap(
        java.util.concurrent.ConcurrentHashMap<java.net.Socket, Boolean>()
    )

    /** 编码器回调，转发给所有正在 PLAY 的会话 */
    private val h264Listener: (ByteArray, Boolean) -> Unit = { annexB, isKey ->
        onH264Frame(annexB, isKey)
    }

    private var listenerRegistered = false
    private var audioListenerRegistered = false

    /** 麦克风 AAC 帧回调，转发给所有 SETUP 过音频的会话 */
    private val audioListener: (ByteArray, Boolean) -> Unit = { au, isConfig ->
        onAacFrame(au, isConfig)
    }

    // ─────────────────────────── 会话 ───────────────────────────

    /**
     * 一个客户端会话。
     *
     * seq 和 timestamp 是 per-session 的：每个客户端有独立的 RTP 序列空间，
     * 共用一个会导致客户端看到跳变然后开始丢包重同步。
     */
    private class Session(
        val clientAddr: InetAddress,
        val clientRtpPort: Int,
        val clientRtcpPort: Int,
        val serverRtpPort: Int,
        val serverRtcpPort: Int,
        val ssrc: Int,
        /**
         * true = RTP/AVP/TCP interleaved（RFC 2326 §10.12）。
         *
         * HTTP 隧道场景下必须走这个 —— 客户端和服务端之间只有一条
         * TCP 连接，没有地方建 UDP socket。RTSP-over-HTTP 标准做法就是
         * 把 RTP 包用 "$<channel><len><payload>" 混在同一条流里发。
         */
        val tcpInterleaved: Boolean = false,
        /** interleaved 用的 RTP channel 号（RTCP 用 channel+1） */
        val rtpChannel: Int = 0
    ) {
        /**
         * 音频 track 是否已 SETUP。
         *
         * 同一个 Session 同时承载视频和音频两路 RTP —— RTSP 里两个 track 各有自己的
         * SETUP，但共用一个 Session ID 和同一条 TCP 连接（interleaved 时）。
         * 客户端可以只要视频（不 SETUP track1），所以必须单独记这个标志。
         */
        @Volatile var audioSetup = false
        /** interleaved 音频 channel：视频占 rtpChannel/rtpChannel+1，音频错开 2 位 */
        var audioChannel = 0
        /** 音频的 RTP 序列/时间戳空间独立于视频 */
        var audioSeq: Int = (Math.random() * 65535).toInt()
        var audioTimestamp: Long = 0
        /** P1-6：音频时间戳的 nanoTime 基准；0 表示尚未发过帧，首帧回退 1024 采样 */
        var lastAudioFrameNano: Long = 0L
        /** P1-4：UDP 音频连续发送失败次数，达阈值就停推，避免拖死 pump 高优先级线程 */
        var audioSendFailCount: Int = 0
        /** UDP 模式下音频发往客户端哪个端口（SETUP 时给的 client_port） */
        var clientAudioRtpPort = 0

        /** 缓存的目标地址：每帧每 NAL 都 new InetSocketAddress 是纯浪费，地址在会话内不变。 */
        val videoDest: InetSocketAddress = InetSocketAddress(clientAddr, clientRtpPort)
        @Volatile private var cachedAudioPort = 0
        @Volatile private var cachedAudioDest: InetSocketAddress? = null
        fun audioDest(): InetSocketAddress? {
            val p = clientAudioRtpPort
            if (p <= 0) return null
            if (p == cachedAudioPort) cachedAudioDest?.let { return it }
            val d = InetSocketAddress(clientAddr, p)
            cachedAudioPort = p
            cachedAudioDest = d
            return d
        }

        /** 最后一次收到 RTCP/任何客户端报文的时刻，用来识别僵尸会话 */
        @Volatile var lastActivityMs: Long = System.currentTimeMillis()
        var seq: Int = (Math.random() * 65535).toInt()
        var timestamp: Long = (Math.random() * 1000000).toLong()
        var rtpSocket: DatagramSocket? = null
        /** TCP interleaved 模式下，RTP 直接写到这条 RTSP 连接上 */
        var rtspOut: java.io.OutputStream? = null
        /** RTCP socket。必须存下来 —— 之前只取 localPort 就把引用丢了，谁都不关它，
         *  每次 TEARDOWN/超时/stop 都留一个绑定在随机端口的 UDP socket 到 GC 才回收。 */
        var rtcpSocket: DatagramSocket? = null
        /** 对应的 TCP 连接：巡检判定僵尸时要关掉它，唤醒阻塞在 readLine() 的线程 */
        var clientSocket: Socket? = null
        @Volatile var playing = false

        /*
         * TCP interleaved 的发送队列 + 写线程。
         *
         * RTP 发送原来是在编码器的 drain 线程上直接 os.write() + flush()，
         * 而 rtspOut 是裸 socket 流、没有发送超时。只要有一个客户端连上后
         * 不读数据，这个 write 就会永久阻塞 —— 阻塞的是 H264-Drain 线程，
         * 于是 fMP4、其它 RTSP 会话、所有 H264 回调一起停摆。
         *
         * P0-1 修复（4K 丢包根因）：原容量 64 包在 1080p 够用（~0.3s），
         * 但 4K IDR 一帧 200KB / 1400B ≈ 143 个 RTP 包，单帧就远超 64，
         * 队满触发 drop-oldest → seq missing 1~12。容量扩到 512（≥3 帧 IDR），
         * 且视频包一律不主动丢（满时阻塞 put，由独立写线程吸收），仅保留
         * 极端老化保护（队列里全是过期 P 帧才丢，关键帧/音频永不丢）。
         *
         * P0-2 修复：音频独立小队列，写线程每轮先清空音频再写视频，
         * 音频不再排在视频后面被 IDR 突发挤掉/延迟。
         */
        val tcpQueue = java.util.concurrent.LinkedBlockingQueue<ByteArray>(512)
        /** P0-2：音频专用队列（独立，不因视频积压被 drop-oldest） */
        val audioQueue = java.util.concurrent.LinkedBlockingQueue<ByteArray>(128)
        /** P1：丢包/队列统计（仅日志，不影响对外 API） */
        var videoDroppedPackets = 0L
        var audioDroppedPackets = 0L
        var maxVideoQueueDepth = 0

        /** 每个 TCP interleaved 会话一个写线程 */
        @Volatile var tcpWriter: Thread? = null
    }

    // ─────────────────────────── 生命周期 ───────────────────────────

    fun isRunning(): Boolean = running.get()

    /**
     * 当前"有客户端在看"的数量。
     *
     * 注意要把**已连上 TCP 但还没 PLAY 的客户端**算进来。
     * RTSP 握手是 OPTIONS → DESCRIBE → SETUP → PLAY 四步，而 `sessions` 只在
     * SETUP 之后才有条目。CameraService 的省电巡检（10 秒无观看者就 unbind 摄像头）
     * 只看 sessions.size 的话，DESCRIBE 阶段正把编码器拉起来的那一瞬间会被判定
     * "无人观看" → 摄像头当场被停 → SPS/PPS 拿不到 → DESCRIBE 回 503，
     * 客户端看到的就是"连不上"。
     * 日志里的表现：
     *     [H.264] bindCamera 编码器分支: enabled=true 现有实例=false
     *     [省电] 10 秒无观看者，暂停摄像头（RTSP 会话 0）
     *     [省电] 摄像头已停止（等待观看者）
     */
    fun clientCount(): Int = maxOf(sessions.size, clientSockets.size)

    fun start(): Boolean {
        if (running.get()) {
            Log.w(TAG, "RTSP 服务已在运行")
            return true
        }
        return try {
            val ss = ServerSocket()
            ss.reuseAddress = true
            ss.bind(InetSocketAddress(port))
            serverSocket = ss
            running.set(true)

            // 订阅编码器输出。H.264 编码器是懒启动的（第一个客户端连进来才有 SPS/PPS），
            // 这里先尝试订阅，失败不阻塞 RTSP 服务本身启动
            listenerRegistered = controller.addH264Listener(h264Listener)
            if (!listenerRegistered) {
                Log.i(TAG, "H.264 编码器尚未就绪，等客户端 PLAY 时再补订阅")
            }
            // 音频可能还没起（麦克风关闭 / 没权限），失败就不订，PLAY 时会再试
            audioListenerRegistered = controller.addAudioListener(audioListener)
            Log.i(TAG, "RTSP 音频订阅: ${if (audioListenerRegistered) "已启用" else "未启用（麦克风未开）"}")

            Thread({
                Log.i(TAG, "RTSP 服务已启动 rtsp://<ip>:$port/live")
                while (running.get()) {
                    val socket = try {
                        ss.accept()
                    } catch (e: Exception) {
                        if (running.get()) Log.w(TAG, "accept 异常: ${e.message}")
                        break
                    }
                    /*
                     * 必须按「连接数」判，不能按 sessions.size 判。
                     *
                     * sessions 只有 SETUP 成功之后才有条目，而下面那个 Thread 是
                     * 无条件对每条 accept 的连接创建的 —— 于是「连上但不发 SETUP」
                     * 的裸 TCP 连接完全绕过上限，想开多少开多少（每条 1MB 栈
                     * 虚拟地址 + 1 个 fd）。到 fd 上限之前会先堆出上千个线程。
                     *
                     * clientSockets 是在 Thread 里加、finally 里减的，正好覆盖
                     * 「已 accept 尚未断开」的连接全集，用它才和 MjpegServer:251
                     * 那处 clientCount 的语义对齐。
                     */
                    if (clientSockets.size >= MAX_CLIENTS) {
                        Log.w(TAG, "RTSP 连接已满（$MAX_CLIENTS），拒绝新客户端")
                        runCatching { socket.close() }
                        continue
                    }
                    /*
                     * 注意这里只能有一层大括号。
                     * 写成 Thread({ { ... } }) 时，内层 `{ ... }` 在 Kotlin 里是一个
                     * 裸 lambda 字面量 —— 只是把函数对象创建出来然后丢掉，永不调用。
                     * 表现为：端口在 LISTEN、TCP 也连得上，但服务端一行日志都没有，
                     * 客户端全部 timeout。排查时非常容易误判成"网络/防火墙"问题。
                     */
                    Thread({
                        clientSockets.add(socket)
                        try {
                            handleClient(socket)
                        } finally {
                            clientSockets.remove(socket)
                        }
                    }, "Rtsp-Client").apply {
                        isDaemon = true
                        start()
                    }
                }
                Log.i(TAG, "RTSP accept 线程退出")
            }, "Rtsp-Accept").apply {
                isDaemon = true
                start()
            }

            // 修复：后台定时巡检，按 lastActivityMs 清理超时会话，兜住 PLAY 后 soTimeout=0 的僵尸
            sweepThread = Thread({
                while (running.get()) {
                    try {
                        Thread.sleep(SESSION_SWEEP_INTERVAL_MS)
                    } catch (e: InterruptedException) {
                        break
                    }
                    if (running.get()) sweepIdleSessions()
                }
            }, "Rtsp-Sweep").apply { isDaemon = true; start() }
            true
        } catch (e: Exception) {
            Log.e(TAG, "RTSP 启动失败: ${e.message}", e)
            running.set(false)
            false
        }
    }

    fun stop() {
        running.set(false)
        // 隧道复用本服务，RTSP 停时必须一起关：否则 upstream socket/泵线程残留，
        // clientCount 不释放，重启 app 才恢复。
        RtspTunnel.closeAll()
        // 修复：停掉后台巡检线程，别在 stop 后还去动 sessions
        sweepThread?.interrupt()
        sweepThread = null
        runCatching { serverSocket?.close() }
        serverSocket = null
        if (listenerRegistered) {
            runCatching { controller.removeH264Listener(h264Listener) }
            listenerRegistered = false
        }
        if (audioListenerRegistered) {
            runCatching { controller.removeAudioListener(audioListener) }
            audioListenerRegistered = false
        }
        for (s in sessions) runCatching { s.rtpSocket?.close(); s.rtcpSocket?.close() }
        sessions.clear()
        // 关掉所有已 accept 的 TCP 连接，让阻塞在 readLine() 的线程立刻返回
        for (cs in clientSockets) runCatching { cs.close() }
        clientSockets.clear()
        Log.i(TAG, "RTSP 服务已停止")
    }

    /**
     * 修复：后台定时巡检（30s 一次）清理超时会话。
     * PLAY 之后 soTimeout=0，readLine() 会永久阻塞，客户端异常掉线时既不 TEARDOWN
     * 也不关 socket，会话/RTP/RTCP/线程全泄漏。lastActivityMs 由每次请求与每次
     * 实际发帧刷新，超过阈值即判定僵尸。
     */
    private fun sweepIdleSessions() {
        val now = System.currentTimeMillis()
        for (s in sessions.toList()) {
            if (now - s.lastActivityMs <= SESSION_IDLE_TIMEOUT_MS) continue
            Log.i(TAG, "巡检清理超时会话: ${s.clientAddr.hostAddress}")
            s.playing = false
            runCatching { s.rtpSocket?.close() }
            runCatching { s.rtcpSocket?.close() }
            // 关掉 TCP 连接，唤醒还阻塞在 readLine() 上的客户端处理线程
            runCatching { s.clientSocket?.close() }
            sessions.remove(s)
        }
    }

    // ─────────────────────────── RTSP 请求处理 ───────────────────────────

    private fun handleClient(socket: Socket) {
        var session: Session? = null
        try {
            socket.soTimeout = 20000
            // 修复：开启 TCP keepAlive，PLAY 后读超时归零时由内核探测对端是否还活着
            socket.keepAlive = true
            /* P0-1：发送缓冲扩到 1MB，吸收 4K IDR 突发（单帧 ~200KB）。
               内核默认发送缓冲往往只有几十 KB，IDR 一帧就能填满，
               导致 write 阻塞/队列堆积 → 丢包。1MB 至少容纳 4~5 帧 IDR。 */
            try { socket.sendBufferSize = 1024 * 1024 } catch (e: Exception) {
                Log.w(TAG, "设置 sendBufferSize=1MB 失败: ${e.message}")
            }
            val input = BufferedReader(InputStreamReader(socket.getInputStream(), Charsets.ISO_8859_1))
            val out = socket.getOutputStream()

            while (running.get()) {
                val requestLine = input.readLine() ?: break
                if (requestLine.isBlank()) continue

                val parts = requestLine.trim().split(" ")
                val method = parts.getOrNull(0)?.uppercase() ?: continue
                val url = parts.getOrNull(1) ?: "/"

                // 读头（RTSP 头和 HTTP 一样，冒号分隔，空行结束）
                val headers = mutableMapOf<String, String>()
                while (true) {
                    val line = input.readLine() ?: break
                    if (line.isEmpty()) break
                    val idx = line.indexOf(':')
                    if (idx > 0) {
                        headers[line.substring(0, idx).trim().lowercase()] =
                            line.substring(idx + 1).trim()
                    }
                }
                val cseq = headers["cseq"] ?: "0"
                // 调试：每 RTSP 请求打印（高频）
                // Log.d(TAG, "RTSP $method $url (CSeq=$cseq)")
                // 修复：每次请求都刷新活动时间，后台巡检据此识别长期无活动的僵尸会话
                session?.lastActivityMs = System.currentTimeMillis()

                /*
                 * RTSP 认证。
                 *
                 * HTTP 侧有密码 + Cookie，而 8554 原来是个**完全免认证的明文本后门**：
                 * 局域网内任何人 ffplay rtsp://ip:8554/live 就能看画面，而且仅发
                 * 一个 DESCRIBE 就能把休眠中的摄像头/编码器拉起来（耗电、亮指示灯、
                 * 隐私）。而 App 界面把「访问密码」当作安全承诺展示给用户 —— 两套
                 * 通道的安全等级必须一致。
                 * 认证跟随 AuthManager.isEnabled()：用户设了密码就要求认证，没设
                 * 就保持开放（和老行为一致，不影响只想局域网随便看的用法）。
                 * OPTIONS 允许匿名 —— 客户端要先探能力才知道能不能播。
                 */
                val authRequired = AuthManager.isEnabled() && method != "OPTIONS"
                val source = socket.inetAddress?.hostAddress ?: "unknown"
                /* 修复：Basic 认证改走 tryLogin（同一把锁内 检查冷却→验证→记账），
                   不再裸调 verifyPassword 绕过退避与 10 次锁定；Limited 也回 401。 */
                val authResult = if (authRequired) checkBasicAuth(headers["authorization"], source)
                else AuthManager.LoginResult.Ok
                if (authResult != AuthManager.LoginResult.Ok) {
                    Log.w(TAG, "RTSP $method 未授权，要求 Basic 认证 ($authResult)")
                    val body = ""
                    val bytes = body.toByteArray(Charsets.ISO_8859_1)
                    val header = buildString {
                        append("RTSP/1.0 401 Unauthorized\r\n")
                        append("CSeq: $cseq\r\n")
                        append("Server: CamStream/1.0\r\n")
                        append("WWW-Authenticate: Basic realm=\"CamStream\"\r\n")
                        if (authResult is AuthManager.LoginResult.Limited) {
                            append("Retry-After: ${(authResult.retryAfterMs + 999) / 1000}\r\n")
                        }
                        append("Content-Length: ${bytes.size}\r\n")
                        append("\r\n")
                    }
                    runCatching { out.write(header.toByteArray(Charsets.ISO_8859_1)); out.flush() }
                    /*
                     * 不能 return —— 那会退出 handleClient，把 TCP 连接关掉，
                     * 客户端就没机会在同一连接上重发带 Authorization 的请求。
                     * RTSP 的 Basic 认证就是「401 → 客户端带凭据重发」两轮握手，
                     * 关连接等于永远认证不成功（ffmpeg 直接报 Invalid data）。
                     * continue 回到读请求循环即可。
                     */
                    continue
                }

                when (method) {
                    "OPTIONS" -> reply(
                        out, cseq, null,
                        listOf("Public: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN, GET_PARAMETER")
                    )

                    "DESCRIBE" -> {
                        /* DESCRIBE 比 PLAY 早，而 H.264 编码器是懒启动的（第一个观看者
                           连进来才创建）。不在这一步就把编码器拉起来，getSpsPps() 返回
                           null，SDP 里没有 sprop-parameter-sets，ffprobe/VLC 会直接报
                           "Invalid data found when processing input"。
                           拉起后还要等编码器真正吐出第一帧的 SPS/PPS，通常几十毫秒。 */
                        ensureEncoder()
                        var spsPps = controller.getSpsPps()
                            ?: runCatching { controller.enableH264(true) }.getOrNull()
                        val deadline = System.currentTimeMillis() + 4000
                        while (spsPps == null && System.currentTimeMillis() < deadline) {
                            Thread.sleep(80)
                            spsPps = controller.getSpsPps()
                        }

                        val sdp = buildSdp()
                        if (sdp == null) {
                            Log.w(TAG, "DESCRIBE: 4 秒内没拿到 SPS/PPS，编码器可能没起来")
                            reply(out, cseq, null, listOf("X-Error: H.264 not ready"),
                                status = 503, reason = "Service Unavailable")
                        } else {
                            reply(
                                out, cseq, "application/sdp", sdp,
                                listOf("Content-Base: ${rtspBase(url)}/")
                            )
                        }
                    }

                    "SETUP" -> {
                        val transport = headers["transport"] ?: ""
                        /*
                         * 音频 track（track1）不新建会话，只在已有会话上补音频通道：
                         * 同一个 RTSP 会话共用一个 Session ID，客户端先 SETUP track0
                         * 再 SETUP track1，两路 RTP 混在一条连接里（interleaved）
                         * 或各发各的 UDP 端口。
                         */
                        if (url.contains("track1", ignoreCase = true)) {
                            val cur = session
                            if (cur == null) {
                                reply(out, cseq, null, listOf("X-Error: setup video first"),
                                    status = 455, reason = "Method Not Valid in This State")
                            } else {
                                val ch = Regex("interleaved=(\\d+)").find(transport)
                                    ?.groupValues?.get(1)?.toIntOrNull()
                                val cport = Regex("client_port=(\\d+)").find(transport)
                                    ?.groupValues?.get(1)?.toIntOrNull()
                                cur.audioChannel = ch ?: (cur.rtpChannel + 2)
                                cur.clientAudioRtpPort = cport ?: 0
                                cur.audioSetup = true
                                val assrc = cur.ssrc xor 0x5A5A5A5A
                                val audioTransport = if (cur.tcpInterleaved) {
                                    "Transport: RTP/AVP/TCP;unicast;" +
                                        "interleaved=${cur.audioChannel}-${cur.audioChannel + 1};" +
                                        "ssrc=${"%08x".format(assrc)}"
                                } else {
                                    "Transport: RTP/AVP/UDP;unicast;client_port=" +
                                        "${cur.clientAudioRtpPort}-${cur.clientAudioRtpPort + 1};" +
                                        "ssrc=${"%08x".format(assrc)}"
                                }
                                Log.i(TAG, "SETUP 音频 track: interleaved=${cur.tcpInterleaved} " +
                                        "channel=${cur.audioChannel} udpPort=${cur.clientAudioRtpPort}")
                                reply(out, cseq, null,
                                    listOf(audioTransport, "Session: ${cur.ssrc}"))
                            }
                            headers.clear()
                            continue
                        }
                        /*
                         * 同一连接上重复 SETUP（双 track 客户端、重试、部分播放器先探一次）
                         * 会再建一个 Session。原来旧的既不移除也不关 socket，
                         * session 变量被覆盖后 finally 只清理最后一个 ——
                         * 每重复一次泄漏 2 个 DatagramSocket 并永久消耗一个 MAX_CLIENTS 名额。
                         */
                        session?.let { old ->
                            Log.i(TAG, "重复 SETUP，先释放旧会话")
                            runCatching { old.rtpSocket?.close() }
                            runCatching { old.rtcpSocket?.close() }
                            sessions.remove(old)
                            session = null
                        }
                        val newSession = setupSession(socket, transport)
                        if (newSession == null) {
                            reply(out, cseq, null, listOf("X-Error: bad transport"),
                                status = 461, reason = "Unsupported Transport")
                        } else {
                            session = newSession
                            sessions.add(newSession)
                            val transportReply = if (newSession.tcpInterleaved) {
                                "Transport: RTP/AVP/TCP;unicast;interleaved=${newSession.rtpChannel}-${newSession.rtpChannel + 1};" +
                                        "ssrc=${"%08x".format(newSession.ssrc)}"
                            } else {
                                "Transport: RTP/AVP/UDP;unicast;client_port=" +
                                        "${newSession.clientRtpPort}-${newSession.clientRtcpPort};" +
                                        "server_port=${newSession.serverRtpPort}-${newSession.serverRtcpPort};" +
                                        "ssrc=${"%08x".format(newSession.ssrc)}"
                            }
                            reply(
                                out, cseq, null,
                                listOf(transportReply, "Session: ${newSession.ssrc}")
                            )
                        }
                    }

                    "PLAY" -> {
                        val s = session
                        if (s == null) {
                            reply(out, cseq, null, listOf("X-Error: no session"),
                                status = 454, reason = "Session Not Found")
                        } else {
                            // 确保编码器真的在跑（H.264 是懒启动的）
                            /* PLAY 之后客户端只顾着收 RTP，不会再发 RTSP 请求，
                               readLine() 会一直阻塞。若保留 20 秒读超时，超时会抛
                               SocketTimeoutException，finally 就把会话连同 socket 一起
                               拆掉 —— 客户端表现为「刚播几秒就断流」。
                               设成 0（无限等待），线程阻塞在这里是正常的：
                               会话要一直活着发流，直到客户端主动 TEARDOWN 或 socket 断开。
                               keepAlive 已在连接建立时打开，僵尸会话另由 30s 巡检按
                               lastActivityMs 超时清理。 */
                            runCatching { socket.soTimeout = 0 }

                            ensureEncoder()
                            if (!controller.isH264Ready()) {
                                // 已经 SETUP 完但编码器还没好，等一小会儿再回 PLAY 响应
                                val dl = System.currentTimeMillis() + 2000
                                while (!controller.isH264Ready() &&
                                    System.currentTimeMillis() < dl) {
                                    Thread.sleep(80)
                                }
                            }
                            s.playing = true
                            Log.i(TAG, "客户端开始播放: ${s.clientAddr.hostAddress}")
                            reply(
                                out, cseq, null,
                                listOf(
                                    "Session: ${s.ssrc}",
                                    "Range: npt=0.000-"
                                )
                            )
                        }
                    }

                    "TEARDOWN" -> {
                        session?.let {
                            it.playing = false
                            runCatching { it.rtpSocket?.close() }
                            runCatching { it.rtcpSocket?.close() }   // 修复：RTCP socket 也要关
                            sessions.remove(it)
                            Log.i(TAG, "客户端断开: ${it.clientAddr.hostAddress}")
                        }
                        reply(out, cseq, null, null)
                        break
                    }

                    "GET_PARAMETER" -> reply(out, cseq, null, null)

                    else -> reply(out, cseq, null, listOf("X-Error: unsupported $method", "Allow: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN, GET_PARAMETER"),
                        status = 405, reason = "Method Not Allowed")
                }
            }
        } catch (e: Exception) {
            if (running.get()) Log.w(TAG, "RTSP 客户端异常: ${e.message}")
        } finally {
            session?.let {
                it.playing = false
                runCatching { it.rtpSocket?.close() }
                runCatching { it.rtcpSocket?.close() }   // 修复：异常退出同样别泄漏 RTCP socket
                sessions.remove(it)
            }
            runCatching { socket.close() }
        }
    }

    private fun rtspBase(url: String): String {
        // rtsp://ip:8554/live/track0 → rtsp://ip:8554/live
        val idx = url.lastIndexOf('/')
        return if (idx > 8) url.substring(0, idx) else url
    }

    /** 解析 Transport 头，建两个 UDP socket（RTP + RTCP） */
    private fun setupSession(socket: Socket, transport: String): Session? {
        /*
         * 两种传输方式都支持：
         *
         *   RTP/AVP/UDP;unicast;client_port=xxxx-yyyy   → 建两个 UDP socket 直发
         *   RTP/AVP/TCP;unicast;interleaved=0-1         → RTP 混在 RTSP 连接里发
         *
         * 第二种是 HTTP 隧道的前提：隧道客户端和服务端之间只有一条 TCP，
         * 建不出 UDP 端口，只能把 RTP 用 "$<channel><len><payload>" 塞进
         * 同一条流（RFC 2326 §10.12）。原来这里一律拒绝 TCP，隧道就在
         * SETUP 这一步挂掉，客户端表现是"连上了但黑屏"。
         */
        val lower = transport.lowercase()
        val tcpMode = lower.contains("rtp/avp/tcp") || lower.contains("interleaved=")

        if (tcpMode) {
            val channels = Regex("interleaved=(\\d+)(?:-(\\d+))?").find(lower)
            val ch = channels?.groupValues?.get(1)?.toIntOrNull() ?: 0
            return Session(
                clientAddr = socket.inetAddress ?: return null,
                clientRtpPort = 0,
                clientRtcpPort = 0,
                serverRtpPort = 0,
                serverRtcpPort = 0,
                ssrc = (Math.random() * Int.MAX_VALUE).toInt(),
                tcpInterleaved = true,
                rtpChannel = ch
            ).also { session ->
                session.rtspOut = socket.getOutputStream()
                session.clientSocket = socket   // 供巡检超时时关闭 TCP 连接
                startTcpWriter(session)          // RTP 不再占编码线程，交给专属写线程
                Log.i(TAG, "SETUP 走 TCP interleaved，channel=$ch")
            }
        }

        // UDP unicast
        val clientPorts = Regex("client_port=(\\d+)(?:-(\\d+))?").find(lower)
        val rtpPort = clientPorts?.groupValues?.get(1)?.toIntOrNull() ?: return null
        val rtcpPort = clientPorts?.groupValues?.get(2)?.toIntOrNull() ?: (rtpPort + 1)
        return runCatching {
            val rtp = DatagramSocket()
            val rtcp = DatagramSocket()
            rtp.soTimeout = 0
            Session(
                clientAddr = socket.inetAddress,
                clientRtpPort = rtpPort,
                clientRtcpPort = rtcpPort,
                serverRtpPort = rtp.localPort,
                serverRtcpPort = rtcp.localPort,
                ssrc = (Math.random() * Int.MAX_VALUE).toInt()
            ).also {
                it.rtpSocket = rtp
                it.rtcpSocket = rtcp
                it.clientSocket = socket   // 供巡检超时时关闭 TCP 连接
            }
        }.getOrElse {
            Log.w(TAG, "建 UDP socket 失败: ${it.message}")
            null
        }
    }

    /**
     * 确保 H.264 编码器起来【并且订阅上了】。
     *
     * 注意顺序：不能写成「编码器就绪就直接返回」。
     * 服务刚启动时编码器还没创建，addH264Listener 会失败；等第一个客户端来的时候
     * 编码器已经就绪了，如果这时提前 return 就永远补不上订阅，表现就是
     * RTSP 握手全成功、SDP 正常、却一个 RTP 包都收不到。
     * 所以订阅要独立判断，跟编码器是否就绪分开。
     */
    /**
     * 编码器被重建了（切镜头 / 改分辨率 / 改码率都会触发）。
     *
     * ensureEncoder() 里「每次 PLAY 都强制重绑」只覆盖了「客户端连进来的那一刻」。
     * 但重建发生在 PLAY 之后 —— 会话已经建立、正在收流，CameraService 这时
     * h264?.stop() 掉旧实例，挂在旧 CopyOnWriteArrayList 上的 h264Listener 跟着
     * 一起没了，新实例的 listener 列表是空的。
     * 结果：RTSP 会话看起来还在（DESCRIBE/SETUP/PLAY 全 200），但一个 RTP 包都不再
     * 产生，客户端画面永久卡死 —— 这就是「点切镜头后视频好久切不过来」的真身。
     *
     * 由 CameraService 在重建编码器之后主动调用。
     */
    fun onEncoderRecreated() {
        runCatching { controller.removeH264Listener(h264Listener) }
        listenerRegistered = controller.addH264Listener(h264Listener)
        Log.i(TAG, "编码器已重建，回调重绑${if (listenerRegistered) "成功" else "失败（编码器还没就绪）"}，当前会话 ${sessions.size}")
        if (!listenerRegistered) {
            // 编码器还在异步创建，起个线程等它就绪再补绑
            Thread {
                val deadline = System.currentTimeMillis() + 5000
                while (System.currentTimeMillis() < deadline) {
                    if (controller.isH264Ready()) {
                        runCatching { controller.removeH264Listener(h264Listener) }
                        listenerRegistered = controller.addH264Listener(h264Listener)
                        if (listenerRegistered) {
                            Log.i(TAG, "编码器重建后补绑成功")
                            return@Thread
                        }
                    }
                    try {
                        Thread.sleep(120)
                    } catch (e: InterruptedException) {
                        return@Thread
                    }
                }
                Log.w(TAG, "编码器重建后 5 秒仍绑不上，客户端会黑屏")
            }.start()
        }
    }

    private fun ensureEncoder() {
        /* 每次 PLAY 都强制重绑 listener。
           原因：CameraService 在码率/GOP/帧率变化时会重建 H264Encoder 实例
           （h264?.stop() + 新 H264Encoder），旧实例上的 listener 随之失效。
           如果只靠「注册过一次就不再注册」的标记，重建之后就永远收不到帧，
           表现是 RTSP 握手全成功但客户端黑屏。
           先 remove 再 add，避免 CopyOnWriteArrayList 里堆积重复回调。 */
        runCatching { controller.removeH264Listener(h264Listener) }
        listenerRegistered = controller.addH264Listener(h264Listener)
        if (listenerRegistered) {
            Log.i(TAG, "已绑定 H.264 编码器回调")
        }

        /*
         * 音频也要每次（DESCRIBE/PLAY）重绑，不能只在 start() 里订一次：
         * ① RTSP 常比麦克风先启用，那时 addAudioListener 必然返回 false；
         * ② AudioCapture 实例在麦克风开关时会重建，旧 listener 随之失效。
         * 只在 start() 订一次的后果就是「SDP 里有音轨、客户端也 SETUP 了，
         * 但服务端一帧音频都不发」—— 听起来就是隧道完全没声音。
         */
        runCatching { controller.removeAudioListener(audioListener) }
        audioListenerRegistered = controller.addAudioListener(audioListener)
        Log.i(TAG, "音频回调绑定: ${if (audioListenerRegistered) "成功" else "失败（麦克风未启动）"}")

        if (!controller.isH264Ready() || !listenerRegistered) {
            // enableH264 会顺带把编码器拉起来
            runCatching { controller.enableH264(true) }

            /*
             * 轮询等编码器真正就绪再订阅。
             *
             * 编码器是异步创建的：CameraService 要 bindCamera、等 CameraX 绑定、
             * MediaCodec.configure + createInputSurface，几百毫秒到几秒。
             * 原来这里同步调一次 addH264Listener，几乎必然落空 —— 于是
             * 「RTSP 握手全 200、SDP 正常、一个 RTP 包都没有」。
             * 加上空闲省电会把摄像头整个 unbind，客户端一来要先唤醒再建编码器，
             * 这个等待窗口更长。
             */
            val deadline = System.currentTimeMillis() + 8000
            var waited = 0L
            while (System.currentTimeMillis() < deadline) {
                if (controller.isH264Ready()) {
                    runCatching { controller.removeH264Listener(h264Listener) }
                    listenerRegistered = controller.addH264Listener(h264Listener)
                    if (listenerRegistered) {
                        Log.i(TAG, "编码器就绪后绑定回调成功（等了 ${waited}ms）")
                        break
                    }
                }
                Thread.sleep(150)
                waited += 150
            }
            if (!listenerRegistered) {
                Log.w(TAG, "等 8 秒仍未拿到编码器，客户端会黑屏")
            }
        }
    }

    /**
     * 校验 `Authorization: Basic base64(user:password)`。
     *
     * RTSP 的 Basic 认证里用户名没有意义（客户端普遍用任意用户名或空），
     * 所以只认密码部分 —— 和 HTTP 侧用的是同一个 AuthManager 密码。
     */
    private fun checkBasicAuth(header: String?, source: String): AuthManager.LoginResult {
        val pwd: String? = if (header.isNullOrEmpty()) null else runCatching {
            val value = header.trim()
            if (!value.startsWith("Basic ", ignoreCase = true)) {
                null
            } else {
                val decoded = String(
                    android.util.Base64.decode(value.substring(6).trim(), android.util.Base64.DEFAULT),
                    Charsets.UTF_8
                )
                // "user:pass" —— 取冒号后的部分；没有冒号就把整串当密码
                if (decoded.contains(':')) decoded.substringAfter(':') else decoded
            }
        }.getOrNull()
        /* 修复：统一走 tryLogin（检查冷却 → 验证 → 记账，同一把锁），不再裸调
           verifyPassword 绕过退避与 10 次锁定；畸形头也记失败，返回 Limited 由上层回 401。 */
        return AuthManager.tryLogin(pwd, source)
    }

    /**
     * 发 RTSP 响应。
     *
     * 原来状态行是硬编码的 `200 OK`，所有错误（拿不到 SPS、坏 Transport、
     * PLAY 无会话、未知方法）都回 200 + 自定义 `X-Error` 头 —— 标准客户端
     * （ffmpeg / ExoPlayer / Frigate）只看状态码，遇到 "200 但没有 SDP"
     * 会当成解析失败，遇到 "200 的 PLAY" 会一直等永远不来的 RTP。
     */
    private fun reply(
        out: OutputStream,
        cseq: String,
        contentType: String?,
        bodyOrHeaders: Any?,
        extraHeaders: List<String> = emptyList(),
        status: Int = 200,
        reason: String = "OK"
    ) {
        val body = bodyOrHeaders as? String
        val headers = buildString {
            append("RTSP/1.0 $status $reason\r\n")
            append("CSeq: $cseq\r\n")
            append("Server: CamStream/1.0\r\n")
            for (h in extraHeaders) append("$h\r\n")
            if (bodyOrHeaders is List<*>) {
                for (h in bodyOrHeaders) append("$h\r\n")
            }
            contentType?.let { append("Content-Type: $it\r\n") }
            if (body != null) append("Content-Length: ${body.toByteArray().size}\r\n")
            append("\r\n")
        }
        out.write(headers.toByteArray(Charsets.ISO_8859_1))
        if (body != null) out.write(body.toByteArray(Charsets.ISO_8859_1))
        out.flush()
    }

    // ─────────────────────────── SDP ───────────────────────────

    /**
     * 生成 SDP。
     *
     * 关键字段是 sprop-parameter-sets —— SPS/PPS 的 Base64。客户端靠它建解码器，
     * 不提供的话有些播放器会一直黑屏等第一个 IDR 帧里的 SPS。
     */
    private fun buildSdp(): String? {
        val spsPps = controller.getSpsPps() ?: return null
        val nals = splitAnnexB(spsPps)
        val sps = nals.firstOrNull { it.isNotEmpty() && (it[0].toInt() and 0x1F) == 7 } ?: return null
        val pps = nals.firstOrNull { it.isNotEmpty() && (it[0].toInt() and 0x1F) == 8 } ?: return null

        val spsB64 = Base64.encodeToString(sps, Base64.NO_WRAP)
        val ppsB64 = Base64.encodeToString(pps, Base64.NO_WRAP)
        // profile-level-id 取 SPS 的 1~3 字节（profile_idc, constraint_flags, level_idc）
        val profileLevel = if (sps.size >= 4) {
            "%02X%02X%02X".format(sps[1], sps[2], sps[3])
        } else "42E01E"

        val ip = NetworkUtils.allAddresses()
            .firstOrNull { !it.isIpv6 && !it.linkLocal }?.ip ?: "0.0.0.0"

        return buildString {
            append("v=0\r\n")
            append("o=- 0 0 IN IP4 $ip\r\n")
            append("s=CamStream\r\n")
            append("i=Android IP Camera\r\n")
            append("c=IN IP4 0.0.0.0\r\n")
            append("t=0 0\r\n")
            append("a=control:*\r\n")
            append("m=video 0 RTP/AVP 96\r\n")
            append("a=rtpmap:96 H264/90000\r\n")
            append("a=fmtp:96 packetization-mode=1;profile-level-id=$profileLevel;")
            append("sprop-parameter-sets=$spsB64,$ppsB64\r\n")
            append("a=control:track0\r\n")

            /*
             * 音频轨：麦克风开着、并且拿到 AudioSpecificConfig 才加。
             * 拿不到 ASC 时宁可只报视频 —— 报一条解不了的 track 会让客户端
             * 建解码器失败，连带整个会话都起不来。
             */
            val asc = controller.getAudioAsc()
            /*
             * 除了 ASC，还必须确认音频回调真的订上了 —— 否则 SDP 报了 m=audio、
             * 客户端老老实实 SETUP 并等数据，服务端却永远不发，客户端只能静音。
             * 宁可不报这条轨（客户端会明确显示无音频），也不要给个假的。
             */
            if (asc != null && asc.isNotEmpty() && audioListenerRegistered) {
                val rate = CameraState.audioSampleRate.takeIf { it > 0 } ?: 16000
                // AudioCapture 固定单声道（构造默认 channelCount=1），这里不需要查状态
                val ch = 1
                append("m=audio 0 RTP/AVP 97\r\n")
                append("a=rtpmap:97 MPEG4-GENERIC/$rate/$ch\r\n")
                append("a=fmtp:97 profile-level-id=1;mode=AAC-hbr;")
                append("sizelength=13;indexlength=3;indexdeltalength=3;")
                append("config=${asc.joinToString("") { "%02X".format(it) }}\r\n")
                append("a=control:track1\r\n")
            }
        }
    }

    // ─────────────────────────── RTP 发送 ───────────────────────────

    @Volatile private var frameCount = 0L
    @Volatile private var rtpPacketCount = 0L
    /** P1：每秒聚合统计（帧率/码率/队列深度/丢包），验收 4K 是否真达编码输出帧率 */
    private var statWindowStartNano = 0L
    private var statBytes = 0L
    private var statFrames = 0L

    /* P2-C：最近一秒统计快照，供 /api/state 上屏（不新增对外语义，只暴露已有日志值） */
    @Volatile private var lastEncFps = 0f
    @Volatile private var lastKbps = 0f
    @Volatile private var lastQDepth = 0
    @Volatile private var lastQMax = 0
    @Volatile private var lastVDrop = 0L
    @Volatile private var lastADrop = 0L

    /** 供控制台 /api/state 读取 RTSP 分发段统计，日志同源 */
    fun statsJson(): String {
        val enc = lastEncFps
        val kb = lastKbps
        return "{\"encFps\":${String.format(java.util.Locale.US, "%.1f", enc)}," +
            "\"kbps\":${String.format(java.util.Locale.US, "%.0f", kb)}," +
            "\"qDepth\":$lastQDepth,\"qMax\":$lastQMax," +
            "\"vDrop\":$lastVDrop,\"aDrop\":$lastADrop}"
    }

    /**
     * P1 修复：上一帧 H.264 回调到达的单调时钟（ns）。
     * 用真实出帧间隔推进 90kHz 时间戳，替代按标称 fps 硬算的 tsStep ——
     * 暗光/前置实际只有 12~21fps 时，按 30fps 推进会让画面变快、音画不同步。
     */
    private var lastFrameNano = 0L

    private fun onH264Frame(annexB: ByteArray, isKeyFlag: Boolean) {
        frameCount++
        statBytes += annexB.size
        statFrames++
        val nowStat = System.nanoTime()
        if (statWindowStartNano == 0L) statWindowStartNano = nowStat
        if (nowStat - statWindowStartNano >= 1_000_000_000L) {
            val sec = (nowStat - statWindowStartNano) / 1_000_000_000.0
            val depth = sessions.firstOrNull()?.tcpQueue?.size ?: 0
            val maxDepth = sessions.firstOrNull()?.maxVideoQueueDepth ?: 0
            val vDrop = sessions.sumOf { it.videoDroppedPackets }
            val aDrop = sessions.sumOf { it.audioDroppedPackets }
            val encFps = statFrames / sec
            val kbps = statBytes * 8 / sec / 1000
            // P2-C：更新快照供 /api/state 上屏
            lastEncFps = encFps.toFloat()
            lastKbps = kbps.toFloat()
            lastQDepth = depth
            lastQMax = maxDepth
            lastVDrop = vDrop
            lastADrop = aDrop
            Log.i(TAG, String.format(
                java.util.Locale.US,
                "RTSP统计 encFps=%.1f kbps=%.0f qDepth=%d qMax=%d vDrop=%d aDrop=%d",
                encFps, kbps, depth, maxDepth, vDrop, aDrop))
            statWindowStartNano = nowStat
            statBytes = 0
            statFrames = 0
        }
        if (sessions.isEmpty()) {
            // 调试：无会话时的帧回调计数（每 60 帧一条）
            // if (frameCount % 60 == 1L) Log.d(TAG, "帧回调 #$frameCount，但当前无 RTSP 会话")
            return
        }
        val nals = splitAnnexB(annexB)
        if (nals.isEmpty()) return

        /*
         * 关键帧判定不能只信编码器的 BUFFER_FLAG_KEY_FRAME。
         *
         * 华为的 OMX.hisi.video.encoder.avc 经常不置这个 flag（实测帧大小
         * 6800~8300B 明显是 I 帧，flag 却一直是 false），于是这里当成
         * 纯 P 帧发出去，客户端解码器有「等首个 IDR」的门禁，永远等不到，
         * 一帧都不喂 → 黑屏。
         *
         * 直接看 NAL 类型最可靠：type 5 = IDR，一定是关键帧。
         */
        val hasIdr = nals.any { it.isNotEmpty() && (it[0].toInt() and 0x1F) == 5 }
        val isKey = isKeyFlag || hasIdr
        if (hasIdr && !isKeyFlag) {
            Log.i(TAG, "编码器没标 key flag，但码流里有 IDR，按关键帧处理")
        }

        /* P1 修复：用真实出帧间隔推进 90kHz 时间戳。
           回调只给 (annexB, isKey)，没有帧时间戳，所以在回调入口取 System.nanoTime()，
           用相邻两帧的单调时钟差值换算成 90kHz 步长；标称 fps（frameRate()）只作首帧兜底。
           实际掉到 12~21fps 时，播放器不会再按 30fps 解释时间戳而画面变快/音画不同步。 */
        val fps = frameRate().coerceIn(5, 60)
        val nominalStep = (CLOCK_RATE / fps.toDouble()).toLong().coerceAtLeast(1)
        val nowNano = System.nanoTime()
        val tsStep = if (lastFrameNano == 0L) {
            nominalStep                                   // 首帧：无上一帧基准，退回标称帧率
        } else {
            // 单调差值换算；强制 >=1 保证严格递增，上限 2s 防止异常大间隔让时间轴跳变
            ((nowNano - lastFrameNano).toDouble() * CLOCK_RATE / 1_000_000_000.0)
                .toLong().coerceIn(1L, CLOCK_RATE * 2L)
        }
        lastFrameNano = nowNano

        /*
         * 顺手清掉死会话，避免客户端异常断开后占着 MAX_CLIENTS。
         *
         * 注意必须排除 TCP interleaved 会话 —— 那种模式本来就不建 UDP socket，
         * rtpSocket 恒为 null。原来不加判断，每一帧回调都把它当"死会话"删掉，
         * 于是 TCP 客户端永远收不到数据，日志刷「帧回调但当前无 RTSP 会话」。
         */
        /* CopyOnWriteArrayList 的 iterator 是快照，直接遍历时 remove 安全，
           省掉 filter{} 每帧新建的临时 ArrayList。 */
        for (dead in sessions) {
            if (dead.tcpInterleaved) continue
            if (dead.rtpSocket == null || dead.rtpSocket!!.isClosed) {
                sessions.remove(dead)
                Log.i(TAG, "清理死会话（UDP socket 已关）")
            }
        }
        if (sessions.isEmpty()) return

        for (s in sessions) {
            if (!s.playing) continue
            // 修复：实际在推流就刷新活动时间，避免正常长直播被 30s 巡检误杀
            s.lastActivityMs = System.currentTimeMillis()
            /* 关键帧之前补发一次 SPS/PPS：
               客户端可能在中途连进来，或者丢了之前的 SPS/PPS 包，
               不发的话解码器报 "no frame!" 一直黑屏。
               但如果编码器自己已经在本帧开头带了 SPS/PPS，就不要重复发 ——
               重复的参数集会打乱部分播放器的 AU 边界判断。 */
            val frameHasParams = nals.any { nal ->
                nal.isNotEmpty() && ((nal[0].toInt() and 0x1F) == 7 || (nal[0].toInt() and 0x1F) == 8)
            }
            if (isKey && !frameHasParams) {
                val spsPps = controller.getSpsPps()
                if (spsPps != null) {
                    for (nal in splitAnnexB(spsPps)) {
                        sendNal(s, nal, marker = false)
                    }
                }
            }
            /*
             * RTP marker(M) 位只能出现在一个访问单元（AU）的**最后一个包**上（RFC 6184 §5.1）。
             * 原来这里对每个 NAL 都传 marker=true：多 slice 编码器（部分高通/联发科）
             * 会把每个 slice 当成独立帧交给解码器 → 花屏、时间戳错乱；
             * 部分播放器还会因为「一帧多个结束标记」直接报 no frame。
             */
            for ((idx, nal) in nals.withIndex()) {
                sendNal(s, nal, marker = idx == nals.lastIndex)
            }
            s.timestamp += tsStep
        }

        // 调试：每 60 帧发送统计
        // if (frameCount % 60 == 1L) {
        //     Log.d(
        //         TAG,
        //         "已发 #$frameCount 帧（${annexB.size}B key=$isKey）→ " +
        //                 "${sessions.size} 个会话，累计 $rtpPacketCount 个 RTP 包"
        //     )
        // }
    }

    /** 把单个 NAL 打包成 RTP 发出（超过 MTU 就 FU-A 分片） */
    private fun sendNal(s: Session, nal: ByteArray, marker: Boolean) {
        if (nal.isEmpty()) return
        if (s.tcpInterleaved) {
            sendNalTcp(s, nal, marker)
            return
        }
        val sock = s.rtpSocket ?: return
        val dest = s.videoDest
        try {
            if (nal.size <= RTP_PAYLOAD_MAX) {
                // 单 NAL 单元包
                val pkt = buildRtpPacket(s, nal, marker)
                sock.send(DatagramPacket(pkt, pkt.size, dest))
                rtpPacketCount++
            } else {
                // FU-A 分片：首字节拆成 FU indicator + FU header
                val nalHeader = nal[0].toInt()
                val nri = nalHeader and 0x60          // NAL ref idc 原样保留
                val type = nalHeader and 0x1F         // 原始 NAL 类型（1=非IDR, 5=IDR）

                var offset = 1                         // 跳过原 NAL 头
                while (offset < nal.size) {
                    val chunk = minOf(RTP_PAYLOAD_MAX - 2, nal.size - offset)
                    val isFirst = offset == 1
                    val isLast = offset + chunk >= nal.size

                    val payload = ByteArray(2 + chunk)
                    payload[0] = (nri or 28).toByte()  // FU-A 的 type = 28
                    payload[1] = (
                        (if (isFirst) 0x80 else 0x00) or  // S bit
                        (if (isLast) 0x40 else 0x00) or   // E bit
                        type
                    ).toByte()
                    System.arraycopy(nal, offset, payload, 2, chunk)

                    val pkt = buildRtpPacket(s, payload, marker && isLast)
                    sock.send(DatagramPacket(pkt, pkt.size, dest))
                    offset += chunk
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "RTP 发送失败: ${e.message}")
        }
    }

    /**
     * TCP interleaved 模式发 RTP。
     *
     * 帧格式（RFC 2326 §10.12）：
     *   '$' | channel(1B) | length(2B, big-endian) | RTP 包
     *
     * 客户端（含我们自己的 TunnelRtspClient）就是靠这个 4 字节头
     * 从混着 RTSP 响应的流里切出 RTP 包。
     */
    private fun sendNalTcp(s: Session, nal: ByteArray, marker: Boolean) {
        // 只判空，实际的 socket 写由 startTcpWriter 起的线程负责
        if (s.rtspOut == null) return
        try {
            if (nal.size <= RTP_PAYLOAD_MAX) {
                writeInterleaved(s, s.rtpChannel, buildRtpPacket(s, nal, marker))
                rtpPacketCount++
            } else {
                val nalHeader = nal[0].toInt()
                val nri = nalHeader and 0x60
                val type = nalHeader and 0x1F
                var offset = 1
                while (offset < nal.size) {
                    val chunk = minOf(RTP_PAYLOAD_MAX - 2, nal.size - offset)
                    val isFirst = offset == 1
                    val isLast = offset + chunk >= nal.size
                    val payload = ByteArray(2 + chunk)
                    payload[0] = (nri or 28).toByte()
                    payload[1] = (
                        (if (isFirst) 0x80 else 0x00) or
                        (if (isLast) 0x40 else 0x00) or
                        type
                    ).toByte()
                    System.arraycopy(nal, offset, payload, 2, chunk)
                    writeInterleaved(s, s.rtpChannel, buildRtpPacket(s, payload, marker && isLast))
                    offset += chunk
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "TCP interleaved 发送失败: ${e.message}")
            s.playing = false
        }
    }

    /**
     * 把一帧 interleaved 数据塞进会话队列，立即返回。
     *
     * 真正的 socket 写在 [startTcpWriter] 起的那个线程里做。这样编码线程
     * 永远不会被慢客户端拖住。
     */
    private fun writeInterleaved(s: Session, channel: Int, rtp: ByteArray) {
        val frame = ByteArray(4 + rtp.size)
        frame[0] = 0x24              // '$'
        frame[1] = channel.toByte()
        frame[2] = ((rtp.size shr 8) and 0xFF).toByte()
        frame[3] = (rtp.size and 0xFF).toByte()
        System.arraycopy(rtp, 0, frame, 4, rtp.size)

        if (channel == s.rtpChannel) {
            /* P0-2：视频走独立队列。原音视频共用一个 64 包队列，4K IDR 突发
               （单帧 ~143 包）时把队列塞满，音频被挤掉/延迟 → 客户端噪音。
               视频队列扩到 512 后用带超时的 offer() 阻塞入队，正常突发绝不丢包；
               写线程持续消费，只有客户端真不读 2 秒才超时丢弃并计数。 */
            try {
                // 带超时阻塞入队：正常 4K IDR 突发（写线程持续消费）瞬间成功、不丢包；
                // 只有客户端真不读导致队列满 2 秒才超时丢弃并计数，同时避免无限 put
                // 在会话被清理后无人唤醒造成编码线程永久死锁。
                val ok = s.tcpQueue.offer(frame, 2, java.util.concurrent.TimeUnit.SECONDS)
                if (!ok) {
                    s.videoDroppedPackets++
                    Log.w(TAG, "RTSP 视频队列满 2s，丢 1 包（累计 ${s.videoDroppedPackets}）")
                    // 队列持续满 = 写线程卡在死客户端的 os.write，客户端不读。
                    // 原巡检靠 lastActivityMs，但推帧每次都刷新它 → 死客户端永不超时
                    // （实测 8 个僵尸连接长期占满队列）。连续满 3 次(6s)主动断会话，
                    // 关 socket 唤醒写线程，释放队列，避免持续丢包。
                    if (s.videoDroppedPackets >= 3 && s.videoDroppedPackets % 3 == 0L) {
                        Log.w(TAG, "RTSP 会话队列持续满 6s，判定死客户端并断开: ${s.clientAddr.hostAddress}")
                        s.playing = false
                        runCatching { s.clientSocket?.close() }
                    }
                } else {
                    val depth = s.tcpQueue.size
                    if (depth > s.maxVideoQueueDepth) s.maxVideoQueueDepth = depth
                }
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
                s.videoDroppedPackets++
            }
        } else {
            /* P0-B：音频走独立小队列。原 drop-oldest 在 4K 视频积压时会丢音频包
               （客户端偶发 audio seq gap）；音频帧仅 ~50B，改成与视频同款
               带超时阻塞入队，写线程持续 drain 时 200ms 内必成功，不丢包。 */
            val ok = try {
                s.audioQueue.offer(frame, 200, java.util.concurrent.TimeUnit.MILLISECONDS)
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
                false
            }
            if (!ok) {
                // 真等 200ms 还满 = 写线程彻底卡死，才降级丢最旧并计数
                s.audioQueue.poll()
                s.audioQueue.offer(frame)
                s.audioDroppedPackets++
                Log.w(TAG, "RTSP 音频队列满 200ms，丢 1 包（累计 ${s.audioDroppedPackets}）")
            }
        }
    }

    /**
     * 给一个 TCP interleaved 会话起专属写线程。
     *
     * 线程里唯一的事就是把 tcpQueue 里的东西写出去。客户端不读时会阻塞在
     * 这里 —— 那正是我们要的：阻塞的是这个线程，不是编码器的 drain 线程。
     */
    private fun startTcpWriter(s: Session) {
        if (s.tcpWriter != null) return
        s.tcpWriter = Thread({
            /* P2-10：写 socket 的线程宜略高于普通后台任务（BACKGROUND），
               取默认优先级即可，避免慢客户端场景下被后台优先级饿死；
               个别 ROM 上设置可能失败，用 runCatching 兜住不让线程起不来。 */
            runCatching {
                android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_DEFAULT)
            }.onFailure { Log.w(TAG, "设置 TcpWriter 线程优先级失败: ${it.message}") }
            while (running.get() && !Thread.currentThread().isInterrupted) {
                val os = s.rtspOut ?: break
                try {
                    /* P0-2：每轮先清空音频队列，音频不受视频积压影响。
                       音频队列小、帧短，drain 完几乎不耗时，但能消除 4K IDR
                       突发时音频被视频包挤到队尾造成的延迟/丢包（客户端噪音）。 */
                    synchronized(os) {
                        var audioFrame = s.audioQueue.poll()
                        while (audioFrame != null) {
                            os.write(audioFrame)
                            audioFrame = s.audioQueue.poll()
                        }
                    }
                    // 再写一个视频包（视频队列入队用带超时 offer，这里 poll 短等）
                    val videoFrame = try {
                        s.tcpQueue.poll(200, java.util.concurrent.TimeUnit.MILLISECONDS)
                    } catch (e: InterruptedException) {
                        break
                    }
                    /*
                     * 写 socket 加锁：RTSP 响应（handleClient 线程）和 RTP
                     * （本线程）共用同一条输出流，不加锁会交错成乱码，
                     * 客户端解析器直接崩。flush 只在两个队列都空了才做，
                     * 避免每包一次系统调用。
                     *
                     * 注意：不能因为「本轮没写出数据且 s.playing=false」退出写线程。
                     * SETUP 时写线程就已启动，此时 playing=false、编码器还没出帧，
                     * 若 break，写线程在 PLAY 之前就死了 → 队列塞满 512、一包 RTP
                     * 都发不出去（隧道客户端解不出画面的根因）。写线程常驻，
                     * 靠 running/中断/写异常退出，空等由 poll(200ms) 承担。
                     */
                    synchronized(os) {
                        if (videoFrame != null) os.write(videoFrame)
                        if (s.audioQueue.isEmpty() && s.tcpQueue.isEmpty()) os.flush()
                    }
                } catch (e: Throwable) {
                    Log.w(TAG, "TCP interleaved 写线程退出: ${e.javaClass.simpleName}: ${e.message}")
                    s.playing = false
                    break
                }
            }
            Log.d(TAG, "TCP interleaved 写线程结束")
        }, "Rtsp-TcpWriter").apply {
            isDaemon = true
            start()
        }
    }

    /**
     * AAC → RTP 负载（RFC 3640，mode=AAC-hbr）。
     *
     *   AU-headers-length (2B, 位数)  |  AU-header (2B)  |  AAC 裸帧
     *
     * AU-header 按 SDP fmtp 里声明的 sizelength=13 / indexlength=3 /
     * indexdeltalength=3 打包；只放一个 AU、index 恒 0，
     * 所以低 3 位留 0，高 13 位是这一帧的字节数。
     */
    private fun buildAudioRtpPacket(s: Session, au: ByteArray): ByteArray {
        val payload = ByteArray(4 + au.size)
        payload[0] = 0x00
        payload[1] = 0x10                                    // AU-headers-length = 16 bit
        val sizeBits = (au.size shl 3) and 0xFFFF            // 13 位长度 + 3 位 index=0
        payload[2] = ((sizeBits shr 8) and 0xFF).toByte()
        payload[3] = (sizeBits and 0xFF).toByte()
        System.arraycopy(au, 0, payload, 4, au.size)

        val pkt = ByteArray(12 + payload.size)
        pkt[0] = 0x80.toByte()                               // V=2
        pkt[1] = (0x80 or 97).toByte()                       // M=1 + PT=97(MPEG4-GENERIC)
        pkt[2] = ((s.audioSeq shr 8) and 0xFF).toByte()
        pkt[3] = (s.audioSeq and 0xFF).toByte()
        val ts = s.audioTimestamp
        pkt[4] = ((ts shr 24) and 0xFF).toByte()
        pkt[5] = ((ts shr 16) and 0xFF).toByte()
        pkt[6] = ((ts shr 8) and 0xFF).toByte()
        pkt[7] = (ts and 0xFF).toByte()
        // SSRC 与视频区分开：客户端按 SSRC 分路，混用会被判成视频包
        val assrc = s.ssrc xor 0x5A5A5A5A
        pkt[8] = ((assrc shr 24) and 0xFF).toByte()
        pkt[9] = ((assrc shr 16) and 0xFF).toByte()
        pkt[10] = ((assrc shr 8) and 0xFF).toByte()
        pkt[11] = (assrc and 0xFF).toByte()
        System.arraycopy(payload, 0, pkt, 12, payload.size)

        s.audioSeq = (s.audioSeq + 1) and 0xFFFF
        /* P1-6：音频 RTP 时钟是采样率（不是视频的 90kHz）。pump 被饿时墙钟间隔远大于
           64ms，固定 +1024 会让时间轴与真实时间脱节；改用 nanoTime 差值换算采样步长，
           coerceIn 保单调并防大跳变，首帧无基准回退 1024。 */
        val rate = CameraState.audioSampleRate.takeIf { it > 0 } ?: 16000
        val nowNano = System.nanoTime()
        val step = if (s.lastAudioFrameNano == 0L) {
            1024L
        } else {
            ((nowNano - s.lastAudioFrameNano).toDouble() * rate / 1_000_000_000.0)
                .toLong().coerceIn(1L, (rate / 2).toLong())
        }
        s.lastAudioFrameNano = nowNano
        s.audioTimestamp += step
        return pkt
    }

    /** 音频帧分发。配置帧（AudioSpecificConfig）不进 RTP —— 已经写在 SDP 的 fmtp 里 */
    private fun onAacFrame(au: ByteArray, isConfig: Boolean) {
        if (isConfig || au.isEmpty() || sessions.isEmpty()) return
        for (s in sessions) {
            if (!s.playing || !s.audioSetup) continue
            runCatching {
                val rtp = buildAudioRtpPacket(s, au)
                if (s.tcpInterleaved) {
                    if (s.rtspOut == null) return@runCatching
                    writeInterleaved(s, s.audioChannel, rtp)
                } else {
                    val sock = s.rtpSocket ?: return@runCatching
                    if (s.clientAudioRtpPort <= 0) return@runCatching
                    val dest = s.audioDest() ?: return@runCatching
                    /* P1-4：UDP 音频在 pump 高优先级线程同步发，NAT 变更/缓冲满时 send
                       会抛异常甚至卡住；捕获 SocketException/IOException，连续失败 3 次
                       就停掉该会话，别让一个死客户端拖停整个音频产出。 */
                    try {
                        sock.send(java.net.DatagramPacket(rtp, rtp.size, dest))
                        s.audioSendFailCount = 0
                    } catch (e: java.net.SocketException) {
                        onAudioSendFailure(s, e)
                    } catch (e: java.io.IOException) {
                        onAudioSendFailure(s, e)
                    }
                }
            }.onFailure { Log.w(TAG, "音频 RTP 发送失败: ${it.message}") }
        }
    }

    /** P1-4：UDP 音频连续失败计数，达 3 次停推，避免高优先级 pump 线程被死会话拖停 */
    private fun onAudioSendFailure(s: Session, e: java.io.IOException) {
        if (++s.audioSendFailCount >= 3) {
            s.playing = false
            Log.w(TAG, "音频 UDP 连续发送失败 ${s.audioSendFailCount} 次，停止会话: ${e.message}")
        }
    }

    private fun buildRtpPacket(s: Session, payload: ByteArray, marker: Boolean): ByteArray {
        val pkt = ByteArray(12 + payload.size)
        pkt[0] = 0x80.toByte()                                  // V=2
        pkt[1] = ((if (marker) 0x80 else 0x00) or 96).toByte()  // M + PT=96(H264)
        pkt[2] = ((s.seq shr 8) and 0xFF).toByte()
        pkt[3] = (s.seq and 0xFF).toByte()
        val ts = s.timestamp
        pkt[4] = ((ts shr 24) and 0xFF).toByte()
        pkt[5] = ((ts shr 16) and 0xFF).toByte()
        pkt[6] = ((ts shr 8) and 0xFF).toByte()
        pkt[7] = (ts and 0xFF).toByte()
        pkt[8] = ((s.ssrc shr 24) and 0xFF).toByte()
        pkt[9] = ((s.ssrc shr 16) and 0xFF).toByte()
        pkt[10] = ((s.ssrc shr 8) and 0xFF).toByte()
        pkt[11] = (s.ssrc and 0xFF).toByte()
        System.arraycopy(payload, 0, pkt, 12, payload.size)
        s.seq = (s.seq + 1) and 0xFFFF
        return pkt
    }

    // ─────────────────────────── NAL 拆分 ───────────────────────────

    /**
     * 把 Annex-B 字节流拆成裸 NAL 单元（去掉起始码）。
     *
     * 起始码可能是 3 字节 (00 00 01) 也可能是 4 字节 (00 00 00 01)，
     * MediaCodec 两种都可能给，必须都处理。
     */
    private fun splitAnnexB(data: ByteArray): List<ByteArray> {
        val out = ArrayList<ByteArray>(8)
        var i = 0
        var start = -1
        while (i < data.size - 2) {
            val isStart = data[i] == 0.toByte() && data[i + 1] == 0.toByte() &&
                    (data[i + 2] == 1.toByte() ||
                            (data[i + 2] == 0.toByte() && i + 3 < data.size && data[i + 3] == 1.toByte()))

            if (isStart) {
                if (start >= 0) {
                    val end = i
                    if (end > start) out.add(data.copyOfRange(start, end))
                }
                // 跳过起始码本身
                start = if (data[i + 2] == 1.toByte()) i + 3 else i + 4
                i = start
            } else {
                i++
            }
        }
        if (start >= 0 && start < data.size) {
            out.add(data.copyOfRange(start, data.size))
        }
        // 全部都没有起始码时，把整段当一个 NAL（AVCC 转过来前可能这样）
        if (out.isEmpty() && data.isNotEmpty()) out.add(data)
        return out
    }
}
