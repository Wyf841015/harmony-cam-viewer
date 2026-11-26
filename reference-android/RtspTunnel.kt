package com.hermes.camstream

import android.util.Log
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

/**
 * RTSP-over-HTTP 隧道（RFC 2326 §10.12）。
 *
 * 解决的问题：手机在局域网里，外网只能通过反代访问 8080 一个端口，
 * 8554（原生 RTSP）根本没被映射出去 —— 于是外面想低延迟看流就只能走
 * `/stream.h264` 这种裸流端点，很多播放器不认。
 * 这里把 RTSP 请求包进 HTTP，让 VLC 之类的客户端用 `rtsp://...:8080/live`
 * 配合 HTTP 隧道就能连进来。
 *
 * 协议形态（VLC / live555 / ffmpeg 的 rtsp-over-http 都是这套）：
 *
 *   1. 客户端开**两条** HTTP 连接，用 `x-sessioncookie` 头配对：
 *        GET  /rtsp   x-sessioncookie: <随机串>      服务器在这条上回 RTSP 响应（长连接）
 *        POST /rtsp   x-sessioncookie: <同一串>      客户端在这条上发 RTSP 请求
 *   2. GET 那条服务器先回 `200 OK` + `Content-Type: application/x-rtsp-tunneled`，
 *      之后**不再有 HTTP 分帧**，裸字节就是 RTSP 响应流。
 *   3. POST 的 body 是裸 RTSP 请求（也可能是 base64，见下）。
 *
 * 实现取巧之处：**不在这层重新实现 RTSP 协议**。
 * 每条隧道在内部起一条到 `127.0.0.1:8554` 的普通 TCP 连接，
 * POST 收到的字节原样往里写，8554 吐出来的响应原样往 GET 通道写。
 * 这样认证、SDP、RTP、省电联动全都复用 RtspServer 那一套，不会出现
 * 「隧道能连但没画面」这种双份实现漂移。
 *
 * base64：部分客户端（老版 QuickTime 风格）会把 POST body 做 base64，
 * 用 `Content-Transfer-Encoding: base64` 标明。这里检测到就解一次；
 * 解不开就按原始字节转发 —— 反正真正的 RTSP 响应校验在 8554 那边。
 */
object RtspTunnel {

    private const val TAG = "RtspTunnel"
    private const val UPSTREAM_HOST = "127.0.0.1"
    private const val CONNECT_TIMEOUT_MS = 4000

    /** 活跃隧道上限，防止伪造 cookie 的 GET 把 fd / 上游连接打爆 */
    private const val MAX_TUNNELS = 16
    /**
     * 隧道空闲超时：超过这个时间既没有 POST 请求、上游也没吐数据，
     * 判定客户端异常掉线（外网 NAT 超时/网络切换，不给 FIN），主动关闭。
     * 否则 pump 会永久阻塞在 soTimeout=0 的 input.read()，隧道残留占连接槽，
     * 累积到上限后新连接全被拒（重启 app 才恢复）。
     */
    private const val TUNNEL_IDLE_TIMEOUT_MS = 90_000L
    private const val SWEEP_INTERVAL_MS = 30_000L
    /** sid 长度/字符集上限（只允许 1~64 位字母数字与 _ -） */
    private const val MAX_SID_LEN = 64
    private val SID_PATTERN = Regex("^[A-Za-z0-9_-]{1,$MAX_SID_LEN}$")

    /** 一条隧道：GET 通道（回响应）+ 到 8554 的上游连接 */
    private class Tunnel(
        val sessionId: String,
        val getOut: OutputStream,
        val upstream: Socket
    ) {
        val closed = AtomicBoolean(false)
        /** 最近一次活动（POST 注入请求 / 上游吐数据）的单调时钟，用于空闲巡检 */
        @Volatile var lastActivityMs: Long = System.currentTimeMillis()
        fun touch() { lastActivityMs = System.currentTimeMillis() }
    }

    private val tunnels = ConcurrentHashMap<String, Tunnel>()

    /** 空闲隧道巡检线程（延迟启动，随首次建隧道拉起） */
    @Volatile private var sweepThread: Thread? = null

    private fun ensureSweepStarted() {
        if (sweepThread?.isAlive == true) return
        synchronized(this) {
            if (sweepThread?.isAlive == true) return
            sweepThread = Thread({
                while (!Thread.currentThread().isInterrupted) {
                    try {
                        Thread.sleep(SWEEP_INTERVAL_MS)
                        val now = System.currentTimeMillis()
                        for (t in tunnels.values.toList()) {
                            if (now - t.lastActivityMs > TUNNEL_IDLE_TIMEOUT_MS) {
                                Log.w(TAG, "隧道空闲 ${(now - t.lastActivityMs) / 1000}s，判定死连接并关闭: ${t.sessionId.take(8)}")
                                // 关 upstream 会让阻塞在 input.read() 的泵抛异常退出 → finally closeTunnel
                                runCatching { t.upstream.close() }
                                closeTunnel(t)
                            }
                        }
                    } catch (e: InterruptedException) {
                        Thread.currentThread().interrupt()
                        break
                    } catch (e: Exception) {
                        Log.w(TAG, "隧道巡检异常: ${e.message}")
                    }
                }
            }, "RtspTunnel-Sweep").apply { isDaemon = true; start() }
        }
    }

    /** 当前活跃隧道数（省电巡检可以算作「有人在看」） */
    fun activeCount(): Int = tunnels.size

    fun hasClients(): Boolean = tunnels.isNotEmpty()

    // ─────────────────────────── GET：开隧道 ───────────────────────────

    /**
     * 处理 `GET /rtsp`：回 200 + 长连接，把上游 8554 的响应持续写出来。
     *
     * **这个函数会阻塞到隧道关闭**（调用方在独立线程里跑它）。
     */
    fun handleGet(clientCookie: String, out: OutputStream): Boolean {
        // 修复：隧道数上限，别让一堆 GET 把 fd 和上游连接打爆
        if (tunnels.size >= MAX_TUNNELS) {
            Log.w(TAG, "隧道数已达上限 $MAX_TUNNELS，拒绝新隧道")
            return false
        }

        val upstream = runCatching {
            Socket().apply {
                connect(InetSocketAddress(UPSTREAM_HOST, 8554), CONNECT_TIMEOUT_MS)
                soTimeout = 0        // RTSP 会话可能长时间没数据，别超时
                tcpNoDelay = true
            }
        }.getOrElse {
            Log.e(TAG, "连不上本地 8554（RTSP 服务可能没开）: ${it.message}")
            return false
        }

        /* 修复：sid 由服务端生成（UUID，不可预测），不再让客户端的 x-sessioncookie
           决定键 —— 原来同名 sid 直接覆盖旧隧道，别人可以猜中 cookie 顶掉会话。
           putIfAbsent 保证并发建隧道也不会互相覆盖。 */
        var placed: Tunnel? = null
        repeat(5) {
            if (tunnels.size >= MAX_TUNNELS) return@repeat
            val sid = newSessionId()
            val candidate = Tunnel(sid, out, upstream)
            if (tunnels.putIfAbsent(sid, candidate) == null) {
                placed = candidate
                return@repeat
            }
        }
        val tunnel = placed
        if (tunnel == null) {
            runCatching { upstream.close() }
            Log.e(TAG, "分配唯一隧道 sid 失败")
            return false
        }
        Log.i(TAG, "隧道已建立 ${tunnel.sessionId}（客户端 cookie=${clientCookie.take(8)}），当前 ${tunnels.size} 条")
        ensureSweepStarted()

        // HTTP 响应头：无 Content-Length、无 chunked —— 客户端读到连接关闭为止
        val header = buildString {
            append("HTTP/1.1 200 OK\r\n")
            append("Content-Type: application/x-rtsp-tunneled\r\n")
            append("x-sessioncookie: ${tunnel.sessionId}\r\n")   // 修复：把服务端 sid 下发给客户端
            append("Cache-Control: no-store\r\n")
            append("Pragma: no-cache\r\n")
            append("Connection: close\r\n")
            append("\r\n")
        }
        runCatching {
            out.write(header.toByteArray(Charsets.ISO_8859_1))
            out.flush()
        }.onFailure {
            Log.w(TAG, "写隧道响应头失败: ${it.message}")
            closeTunnel(tunnel)
            return false
        }

        // 上游 → 客户端，单向泵
        /* P1-C：buffer 8KB→64KB。4K 4Mbps 下 8KB 每秒上千次 read+flush
           系统调用；64KB 降到约百次。同时每秒统计转发字节，验收公网带宽。 */
        val buf = ByteArray(64 * 1024)
        var byteWindowStart = 0L
        var bytesInWindow = 0L
        try {
            val input = upstream.getInputStream()
            while (!tunnel.closed.get()) {
                val n = input.read(buf)
                if (n < 0) break
                if (n == 0) continue
                tunnel.touch()   // 上游有数据 = 隧道活着，刷新空闲计时
                out.write(buf, 0, n)
                out.flush()
                bytesInWindow += n
                val now = System.nanoTime()
                if (byteWindowStart == 0L) byteWindowStart = now
                if (now - byteWindowStart >= 1_000_000_000L) {
                    val kbps = bytesInWindow * 8 / ((now - byteWindowStart) / 1e9) / 1000
                    Log.i(TAG, String.format(java.util.Locale.US,
                        "[隧道] 转发 %.0f kbps（%.0f KB/s），sid=%s",
                        kbps, bytesInWindow / 1024.0 / ((now - byteWindowStart) / 1e9),
                        tunnel.sessionId.take(8)))
                    byteWindowStart = now
                    bytesInWindow = 0
                }
            }
        } catch (e: Exception) {
            if (!tunnel.closed.get()) Log.w(TAG, "隧道泵退出: ${e.message}")
        } finally {
            closeTunnel(tunnel)
        }
        return true
    }

    // ─────────────────────────── POST：注入请求 ───────────────────────────

    /**
     * 处理 `POST /rtsp`：把 body 原样写给上游 8554。
     *
     * @param isBase64 body 是否被 base64 编码过（看请求头 Content-Transfer-Encoding）
     */
    fun handlePost(sessionId: String, body: ByteArray, isBase64: Boolean): Boolean {
        // 修复：先校验 sid 长度/字符集，畸形键直接拒绝，POST 也不能再用自选 cookie 顶替
        if (!isValidSid(sessionId)) {
            Log.w(TAG, "POST 会话 id 非法（长度/字符集）: ${sessionId.take(16)}")
            return false
        }
        val tunnel = tunnels[sessionId]
        if (tunnel == null) {
            Log.w(TAG, "POST 找不到会话 ${sessionId.take(8)}…（需带回 GET 响应下发的 sid）")
            return false
        }
        tunnel.touch()   // 客户端发 POST = 隧道活着，刷新空闲计时
        val data = if (isBase64) decodeBase64(body) ?: body else body
        return runCatching {
            tunnel.upstream.getOutputStream().apply {
                write(data)
                flush()
            }
            true
        }.getOrElse {
            Log.w(TAG, "写上游失败: ${it.message}")
            closeTunnel(tunnel)
            false
        }
    }

    private fun decodeBase64(src: ByteArray): ByteArray? = runCatching {
        android.util.Base64.decode(src, android.util.Base64.DEFAULT)
    }.getOrNull()

    // ─────────────────────────── 关闭 ───────────────────────────

    fun close(sessionId: String) {
        // 修复：按实例身份关闭，且只移除 map 里仍是同一实例的值
        tunnels[sessionId]?.let { closeTunnel(it) }
    }

    /**
     * 修复：关闭时按 Tunnel 实例身份比对，不再按 sid 盲关 —— 并发下同名 sid
     * 可能是新隧道，remove(key, value) 保证不会误伤。
     */
    private fun closeTunnel(t: Tunnel) {
        if (!t.closed.compareAndSet(false, true)) return
        tunnels.remove(t.sessionId, t)
        runCatching { t.upstream.close() }
        runCatching { t.getOut.flush() }
        Log.i(TAG, "隧道已关闭 ${t.sessionId}，剩余 ${tunnels.size} 条")
    }

    fun closeAll() {
        for (t in tunnels.values.toList()) closeTunnel(t)
        runCatching { sweepThread?.interrupt() }
        sweepThread = null
    }

    /** 修复：服务端生成不可预测 sid（UUID 去横线，32 位十六进制） */
    private fun newSessionId(): String = java.util.UUID.randomUUID().toString().replace("-", "")

    /** 修复：限制 sid 长度与字符集，堵住畸形/超长键 */
    private fun isValidSid(s: String): Boolean = SID_PATTERN.matches(s)

    /**
     * 从 HTTP 头里取会话 id。
     * 兼容三种写法：x-sessioncookie（VLC/live555，大小写不敏感）、
     * 以及 query 里的 session=。非法（超长/含特殊字符）一律返回空。
     */
    fun sessionIdOf(headers: Map<String, String>, query: Map<String, String>): String {
        val fromHeader = headers.entries.firstOrNull { it.key.equals("x-sessioncookie", true) }
            ?.value?.trim()
        if (!fromHeader.isNullOrEmpty() && isValidSid(fromHeader)) return fromHeader
        val fromQuery = query["session"]?.trim()
        if (!fromQuery.isNullOrEmpty() && isValidSid(fromQuery)) return fromQuery
        return ""
    }
}
