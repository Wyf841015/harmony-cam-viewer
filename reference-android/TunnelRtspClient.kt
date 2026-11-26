package com.hermes.camstream

import android.util.Base64
import android.util.Log
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import kotlin.concurrent.thread

/**
 * RTSP over HTTP 隧道客户端（RFC 2326 §10.12）。
 *
 * 为什么要自己写：
 *   Media3 的 RtspMediaSource 只支持 UDP 和 TCP-interleaved 两种传输，
 *   RtpDataSource 没有给自定义传输层留任何接缝，所以想走 HTTP 隧道
 *   只能绕开它，自己完成「隧道握手 + RTP 收包 + 解包」这段。
 *
 * 隧道的工作方式（这也是 VLC 勾"使用 HTTP 隧道"时干的事）：
 *   1. 开一条 GET 连接，带上 x-sessioncookie: <客户端随机串>；服务端在响应头里
 *      下发**服务端生成**的不可预测 sid，所有 RTSP 响应和 RTP 都往这条连接上写
 *   2. 每发一条 RTSP 请求单独开一条 POST 连接（服务端每条连接只处理一个请求就关闭），
 *      带**服务端下发的** sid —— 不能复用长连接，也不能用客户端自选的 cookie
 *   3. 两条连接靠这个 sid 在服务端配对，之后就是纯字节转发
 *
 * 关键细节：
 *   - GET 必须是第一条建立，服务端要在 POST 到达时才能找到配对的 reader
 *   - RTSP 响应头和 RTP 包可能在同一个 TCP 段里，必须边走边分辨
 *   - RTP 用 UDP 时是独立端口，这里全在一条流上，只能靠 RTSP 响应里的
 *     interleaved=0-1 判断「0x24 + channel」开头的才是 RTP
 */
class TunnelRtspClient(
    private val host: String,
    private val port: Int,
    private val tls: Boolean,
    private val password: String,
    /**
     * 网页认证用的 Cookie（形如 camstream_token=xxx）。
     *
     * 隧道的 GET/POST 打的是 /rtsp，这个路径跟 /stream.mp4 一样在
     * MjpegServer 的认证范围里，靠的是 Cookie 而不是 RTSP 的 Basic 认证。
     * 不带它服务端直接判未登录，隧道根本建立不起来。
     */
    private val cookie: String = "",
    /** RTSP 资源路径，比如 /live —— 用在 DESCRIBE/SETUP/PLAY 的 URL 里 */
    private val path: String = "/live",
    /** HTTP 隧道端点，服务端固定是 /rtsp —— 用在 GET/POST 请求行里 */
    private val tunnelPath: String = "/rtsp",
    private val listener: Listener
) {

    /*
     * 码流里出现的 SPS/PPS。
     *
     * SDP 里的 sprop-parameter-sets 不是每个服务端都给（我们自己的服务端就不给），
     * 这时 SPS/PPS 会随后面的 STAP-A 包发过来。原来这两种 NAL 被直接丢弃
     * （注释写「已在 SDP 给过」），结果 SDP 没带时上层永远拿不到参数集 ——
     * 录像的 muxer 起不来、解码器也只能靠猜。
     */
    private var streamSps: ByteArray? = null
    private var streamPps: ByteArray? = null

    interface Listener {
        /** 收到一帧完整的 H.264 数据（已去掉 RTP 头，FU-A 已重组） */
        fun onNal(nal: ByteArray, isKeyFrame: Boolean, ptsUs: Long)
        /** 拿到 SPS/PPS，解码器需要它来配置 */
        fun onCodecConfig(sps: ByteArray, pps: ByteArray)
        /** 收到一个 AAC 帧（已剥掉 RTP 的 AU header）。默认空实现：只要视频的调用方不用管 */
        fun onAacFrame(au: ByteArray) {}
        /** SDP 里带了音频轨，给出 AudioSpecificConfig 和采样率 */
        fun onAudioConfig(asc: ByteArray, sampleRate: Int) {}
        fun onError(message: String)
        fun onConnected()
    }

    companion object {
        private const val TAG = "TunnelRtsp"
        private const val CONNECT_TIMEOUT_MS = 12000
        private const val READ_TIMEOUT_MS = 15000
        /** RTSP 响应最长这么长，超过按协议错误处理（防止服务端返回垃圾把内存吃光） */
        private const val MAX_RESPONSE = 64 * 1024
    }

    @Volatile private var running = false
    private val connected = AtomicBoolean(false)

    private var getSocket: Socket? = null
    private var getIn: InputStream? = null

    private var cseq = 0
    private var session = ""
    private var ssrc = 0
    /** 客户端自带的 cookie（仅用于 GET 握手；真正的隧道 sid 由服务端下发） */
    private val sessionId = randomCookie()
    /** 修复：服务端在 GET 响应里下发的不可预测 sid，后续 POST 必须带回它 */
    @Volatile private var tunnelSid = ""
    /** POST/TEARDOWN 带回服务端下发的 sid；没拿到时回退本地 cookie（兼容旧服务端） */
    private fun effectiveSid(): String = tunnelSid.ifEmpty { sessionId }

    /** RTP FU-A 重组缓冲 */
    private var fuBuffer: ByteArray? = null
    private var fuSize = 0
    private var lastPtsUs = 0L

    private var thread: Thread? = null

    fun start() {
        if (running) return
        running = true
        thread = thread(name = "TunnelRtsp", isDaemon = true) {
            try {
                runLoop()
            } catch (e: Exception) {
                if (running) {
                    // 带上异常对象，logcat 才会打出完整堆栈（之前只传 message，查不动）
                    Log.w(TAG, "隧道异常: ${e.javaClass.simpleName} ${e.message}", e)
                    listener.onError(humanize(e))
                }
            } finally {
                closeQuietly()
            }
        }
    }

    fun stop() {
        running = false
        closeQuietly()
        thread?.interrupt()
        thread = null
    }

    // ═══════════════════════════════ 主流程 ═══════════════════════════════

    private fun runLoop() {
        // ── 1. GET 连接（先建，服务端靠它注册 cookie）──
        getSocket = openSocket()
        getIn = getSocket!!.getInputStream()
        val get = "GET $tunnelPath HTTP/1.1\r\n" +
                "Host: $host:$port\r\n" +
                "x-sessioncookie: $sessionId\r\n" +
                (if (cookie.isNotEmpty()) "Cookie: $cookie\r\n" else "") +
                "Accept: application/x-rtsp-tunnelled, */*\r\n" +
                (if (password.isNotEmpty()) "Authorization: ${basicAuth()}\r\n" else "") +
                "User-Agent: CamStream-Tunnel/1.0\r\n" +
                "Pragma: no-cache\r\n" +
                "\r\n"
        sendRawGet(get)
        Log.i(TAG, "GET 隧道已建立 (cookie=${sessionId.take(8)}…)")

        /*
         * 必须在这里就把 GET 通道的 HTTP 响应头吃掉。
         *
         * 顺序很关键：GET 建立后服务端先回一段 "HTTP/1.1 200 OK ... \r\n\r\n"，
         * 之后才是 RTSP 响应和 RTP 数据。原来这段是在 readStream() 里读的，
         * 而 readStream() 在 DESCRIBE 之后才调用 —— 于是 request() 把 HTTP 头
         * 当成 RTSP 响应返回，解析出来 SDP 自然是空的。
         */
        consumeHttpHeader()

        /*
         * ── 2. 不再预建 POST 长连接 ──
         *
         * VLC 的惯例是开一条 POST 长连接、Content-Length 写 32767、
         * 之后所有 RTSP 请求都从这条连接上流过去。但服务端（我们的
         * MjpegServer）是按 Content-Length 老实读满的 —— 写 32767
         * 就真的等 32767 字节，实际只来 100 多字节，于是卡死，
         * DESCRIBE 永远到不了 8554。
         *
         * 这里改成：每发一条 RTSP 请求单独开一条 POST 连接，
         * Content-Length 用真实长度。服务端读满即处理，干净利落。
         */

        // ── 3. RTSP 握手 ──
        val url = "rtsp://$host:$port$path"
        val describe = request("DESCRIBE", url, "Accept: application/sdp")
            ?: throw IllegalStateException("DESCRIBE 无响应")
        if (!describe.contains("200")) {
            throw IllegalStateException(when {
                describe.contains("401") -> "访问密码不对（服务端 401）"
                describe.contains("404") -> "对方没有这个流路径"
                else -> "DESCRIBE 失败：${describe.lineSequence().firstOrNull() ?: ""}"
            })
        }
        val sdp = describe.substringAfter("\r\n\r\n", "")
        if (sdp.isBlank()) {
            Log.w(TAG, "DESCRIBE 响应 ${describe.length} 字节但 SDP 为空: ${describe.take(200).replace("\r\n", " | ")}")
            throw IllegalStateException("SDP 为空")
        }
        Log.i(TAG, "SDP ${sdp.length} 字节")

        val sdpInfo = parseSdp(sdp)
        if (sdpInfo.sps != null && sdpInfo.pps != null) {
            listener.onCodecConfig(sdpInfo.sps, sdpInfo.pps)
            Log.i(TAG, "SDP 拿到 SPS ${sdpInfo.sps.size}B / PPS ${sdpInfo.pps.size}B")
        } else {
            Log.w(TAG, "SDP 没带 sprop-parameter-sets，等码流里出 SPS/PPS")
        }

        Log.i(TAG, "隧道参数: host=$host port=$port tls=$tls 密码长度=${password.length} cookie长度=${cookie.length}")

        val setup = request(
            "SETUP", sdpInfo.controlUrl,
            "Transport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n" +
                    "Blocksize: 65535"
        ) ?: throw IllegalStateException("SETUP 无响应")
        if (!setup.contains("200")) {
            throw IllegalStateException("SETUP 失败：${setup.lineSequence().firstOrNull() ?: ""}")
        }
        session = Regex("(?i)Session:\\s*([^;\\r\\n]+)").find(setup)?.groupValues?.get(1)?.trim() ?: ""
        ssrc = Regex("(?i)ssrc=([0-9A-Fa-f]+)").find(setup)?.groupValues?.get(1)
            ?.toIntOrNull(16) ?: 0
        Log.i(TAG, "SETUP ok, session=${if (session.isBlank()) "无" else session.take(8) + "…"}, ssrc=${Integer.toHexString(ssrc)}")

        /*
         * 音频 track（可选）。服务端 SDP 里有 m=audio 才 SETUP；
         * 失败不影响视频，降级成纯视频继续播。
         * interleaved 用 2-3：视频占了 0-1，同一会话里 channel 不能撞。
         */
        if (sdpInfo.audioControlUrl.isNotEmpty() && sdpInfo.audioConfig != null) {
            runCatching {
                listener.onAudioConfig(sdpInfo.audioConfig, sdpInfo.audioSampleRate)
                val asetup = request(
                    "SETUP", sdpInfo.audioControlUrl,
                    "Transport: RTP/AVP/TCP;unicast;interleaved=2-3\r\n" +
                        "Blocksize: 65535",
                    sessionHeader()
                )
                if (asetup != null && asetup.contains("200")) {
                    audioPayloadType = sdpInfo.audioPayloadType
                    // 服务端回的 Transport 里带实际 channel，读它最可靠；拿不到就按约定用 2
                    audioChannel = Regex("interleaved=(\\d+)").find(asetup)
                        ?.groupValues?.get(1)?.toIntOrNull() ?: 2
                    Log.i(TAG, "SETUP 音频 ok（PT=$audioPayloadType ${sdpInfo.audioSampleRate}Hz, channel 2-3）")
                } else {
                    Log.w(TAG, "SETUP 音频失败，降级纯视频")
                }
            }.onFailure { Log.w(TAG, "SETUP 音频异常: ${it.message}") }
        } else {
            Log.i(TAG, "SDP 无音频轨（服务端麦克风未开），纯视频")
        }

        val play = request("PLAY", url, "Range: npt=0.000-", sessionHeader())
            ?: throw IllegalStateException("PLAY 无响应")
        if (!play.contains("200")) {
            throw IllegalStateException("PLAY 失败：${play.lineSequence().firstOrNull() ?: ""}")
        }

        connected.set(true)
        listener.onConnected()
        Log.i(TAG, "PLAY ok，开始收流")

        // ── 4. 收流循环 ──
        readStream()
    }

    /**
     * 从 GET 通道读数据。
     *
     * 这条流上混着两类东西：
     *   ① HTTP 响应头（第一次读时，服务端会先回 "HTTP/1.1 200 OK\r\n..."）
     *   ② 之后全是 RTSP 响应 + interleaved RTP（0x24 开头）
     *
     * 所以先吃掉 HTTP 头，再进自己的解析循环。
     */
    private fun readStream() {
        val input = getIn ?: return
        getSocket?.soTimeout = READ_TIMEOUT_MS

        // HTTP 头已经在 consumeHttpHeader() 里吃掉了，这里直接是 RTSP + RTP

        val buf = ByteArray(64 * 1024)
        var pending = 0
        val acc = ByteArray(256 * 1024)

        while (running) {
            val n = try {
                readTunnelData(buf)
            } catch (e: java.net.SocketTimeoutException) {
                continue
            }
            if (n < 0) break
            if (n == 0) continue

            // 把新数据接到未处理部分后面
            if (pending + n > acc.size) {
                if (n > acc.size) continue   // 单次超大，丢
                pending = 0                  // 积压过多，丢掉重来
            }
            System.arraycopy(buf, 0, acc, pending, n)
            pending += n

            var off = 0
            while (off < pending) {
                val avail = pending - off
                if (avail < 1) break
                when (acc[off].toInt() and 0xFF) {
                    0x24 -> {   // '$' —— interleaved RTP/RTCP
                        if (avail < 4) break
                        val channel = acc[off + 1].toInt() and 0xFF
                        val len = ((acc[off + 2].toInt() and 0xFF) shl 8) or (acc[off + 3].toInt() and 0xFF)
                        if (avail < 4 + len) break
                        // 0 = 视频 RTP；audioChannel = 音频 RTP；1/3 才是 RTCP，丢掉
                        if (channel == 0 || channel == audioChannel) {
                            handleRtp(acc, off + 4, len)
                        }
                        off += 4 + len
                    }
                    /*
                     * RTSP 响应。
                     *
                     * 原来写的是 .let { if (consumed <= 0) return@let; off += consumed }。
                     * return@let 只退出 let 这个 lambda，off 原地不动，回到内层
                     * while (off < pending) 又判同一位置 —— 而循环体里没有任何 IO
                     * 或 sleep，纯计算，于是无限自旋把一核打满。
                     *
                     * 触发条件不难遇到：parseRtspResponse 在 avail < 4 时返回 0，
                     * 而 chunked 分片下缓冲区尾部剩 1~3 字节是必然会出现的。表现为
                     * 隧道画面冻结 + 手机发烫（持续到 App 重启）。
                     *
                     * 数据不够就该 break 出去等下一次 recv，不能原地重试。
                     */
                    'R'.code, 'R'.code -> {
                        val consumed = parseRtspResponse(acc, off, avail)
                        if (consumed <= 0) break
                        off += consumed
                    }
                    else -> {
                        // 不是已知开头，这一字节丢掉，避免死循环
                        off++
                    }
                }
                if (off >= pending) break
            }

            if (off > 0) {
                if (off < pending) {
                    System.arraycopy(acc, off, acc, 0, pending - off)
                    pending -= off
                } else {
                    pending = 0
                }
            }
        }
    }

    /**
     * chunked 传输解码。
     *
     * 格式：`<hex 长度>\r\n<数据>\r\n<hex 长度>\r\n<数据>\r\n...0\r\n\r\n`
     * 解出来的字节就是原本的 RTSP 响应 + interleaved RTP，交给同一套解析。
     */



    /** GET 通道上的 HTTP 头是否读到过（只读一次） */
    @Volatile private var httpHeaderDone = false
    /** 反代是否把响应改成了 chunked */
    @Volatile private var chunked = false
    /** chunked 解码状态 */
    private var chunkRemaining = -1

    /**
     * 吃掉 GET 通道开头的 HTTP 响应头，并记录是否为 chunked。
     * 必须在任何 RTSP 交互之前调用，否则后面的读会把 HTTP 头当成 RTSP 响应。
     */
    private fun consumeHttpHeader() {
        val input = getIn ?: return
        if (httpHeaderDone) return
        val head = StringBuilder()
        getSocket?.soTimeout = READ_TIMEOUT_MS
        while (head.length < 8192) {
            val b = input.read()
            if (b < 0) throw IllegalStateException("隧道被对方关闭（连 HTTP 头都没收到）")
            head.append(b.toChar())
            if (head.endsWith("\r\n\r\n")) break
        }
        httpHeaderDone = true
        val text = head.toString()
        val firstLine = text.lineSequence().firstOrNull() ?: ""
        Log.i(TAG, "GET 通道响应: $firstLine")
        if (!firstLine.contains("200")) {
            throw IllegalStateException(
                when {
                    firstLine.contains("401") || firstLine.contains("403") ->
                        "隧道拒绝：认证失败（Cookie 可能过期）"
                    firstLine.contains("302") || firstLine.contains("303") ->
                        "隧道被重定向到登录页，认证未通过"
                    else -> "隧道被拒绝：$firstLine"
                }
            )
        }
        chunked = text.contains("chunked", ignoreCase = true)
        if (chunked) Log.i(TAG, "GET 通道是 chunked 编码，边读边解")
        // 修复：读取服务端在 GET 响应里下发的 sid，后续 POST 必须原样带回
        val serverSid = Regex("(?i)x-sessioncookie:\\s*([A-Za-z0-9_-]{1,64})")
            .find(text)?.groupValues?.get(1)
        if (!serverSid.isNullOrEmpty()) {
            tunnelSid = serverSid
            Log.i(TAG, "服务端下发隧道 sid: ${serverSid.take(8)}…")
        } else {
            Log.w(TAG, "GET 响应未下发 x-sessioncookie，回退本地 cookie")
        }
    }

    /**
     * 从 GET 通道读「业务数据」：已剥掉 HTTP 头、已解 chunked。
     *
     * @return 读到的字节数，-1 表示流结束
     */
    private fun readTunnelData(buf: ByteArray): Int {
        val input = getIn ?: return -1
        if (!httpHeaderDone) consumeHttpHeader()
        if (!chunked) return input.read(buf)

        // chunked：先读长度行，再读对应字节，最后吃掉 CRLF
        while (true) {
            if (chunkRemaining < 0) {
                val line = readLineFromStream(input, 128) ?: return -1
                val size = line.substringBefore(';').trim().toIntOrNull(16) ?: return -1
                if (size == 0) {
                    Log.i(TAG, "chunked 流结束")
                    return -1
                }
                chunkRemaining = size
            }
            if (chunkRemaining == 0) {
                // 吃掉 chunk 末尾的 CRLF
                val cr = input.read(); val lf = input.read()
                if (cr < 0 || lf < 0) return -1
                chunkRemaining = -1
                continue
            }
            val want = minOf(buf.size, chunkRemaining)
            val n = input.read(buf, 0, want)
            if (n < 0) return -1
            chunkRemaining -= n
            return n
        }
    }

    /** 从流里读一行（不超过 max），返回去掉 CRLF 的字符串 */
    private fun readLineFromStream(input: InputStream, max: Int): String? {
        val sb = StringBuilder()
        while (sb.length < max) {
            val b = input.read()
            if (b < 0) return null
            if (b == '\n'.code) break
            if (b != '\r'.code) sb.append(b.toChar())
        }
        return sb.toString()
    }

    /** 遇到 RTSP 响应（多半是 OPTIONS 心跳或 TEARDOWN 的回复），吃掉它不处理 */
    private fun parseRtspResponse(buf: ByteArray, off: Int, avail: Int): Int {
        // 找 "\r\n\r\n"
        var i = off
        val limit = off + minOf(avail, 8192)
        while (i + 3 < limit) {
            if (buf[i] == '\r'.code.toByte() && buf[i + 1] == '\n'.code.toByte() &&
                buf[i + 2] == '\r'.code.toByte() && buf[i + 3] == '\n'.code.toByte()
            ) {
                return (i + 4) - off
            }
            i++
        }
        return if (avail < 4) 0 else 1
    }

    // ═══════════════════════════════ RTP 解包 ═══════════════════════════════

    /** 当前音频 payload type（0 = 没有音轨）；SETUP 音频成功后才置位 */
    @Volatile private var audioPayloadType: Int = 0

    /**
     * 音频 RTP 用的 interleaved channel（-1 = 没有音频轨）。
     *
     * 读流时必须同时放行 channel 0（视频）和这个值（音频）——
     * 原来两处解析都写死 `channel == 0`，音频 channel 2 的包被当成 RTCP
     * 直接丢掉，表现就是「隧道有画面但完全没声音」。
     */
    @Volatile private var audioChannel: Int = -1

    /**
     * 音频 RTP（RFC 3640 AAC-hbr）：
     *   AU-headers-length(2B，单位 bit) | AU-header(2B) | AAC 裸帧
     * 我们服务端每包只放一个 AU，所以取第一个 AU 即可。
     */
    private fun handleAudioRtp(buf: ByteArray, off: Int, headerLen: Int, payloadLen: Int) {
        if (payloadLen < 4) return
        val p = off + headerLen
        val auHeadersBits = ((buf[p].toInt() and 0xFF) shl 8) or (buf[p + 1].toInt() and 0xFF)
        val auHeadersBytes = (auHeadersBits + 7) / 8
        if (auHeadersBytes < 0 || 2 + auHeadersBytes >= payloadLen) return
        val auStart = p + 2 + auHeadersBytes
        val auLen = payloadLen - 2 - auHeadersBytes
        if (auLen <= 0) return
        val au = ByteArray(auLen)
        System.arraycopy(buf, auStart, au, 0, auLen)
        listener.onAacFrame(au)
    }

    private fun handleRtp(buf: ByteArray, off: Int, len: Int) {
        if (len < 12) return          // RTP 头至少 12 字节
        val b0 = buf[off].toInt() and 0xFF
        val padding = (b0 and 0x20) != 0
        val extension = (b0 and 0x10) != 0
        val csrcCount = b0 and 0x0F

        var headerLen = 12 + csrcCount * 4
        if (extension) {
            if (len < headerLen + 4) return
            val extLen = ((buf[off + headerLen + 2].toInt() and 0xFF) shl 8) or
                    (buf[off + headerLen + 3].toInt() and 0xFF)
            headerLen += 4 + extLen * 4
        }
        var payloadLen = len - headerLen
        if (padding) {
            if (payloadLen < 1) return
            payloadLen -= (buf[off + len - 1].toInt() and 0xFF)
        }
        if (payloadLen <= 0) return

        /*
         * 按 payload type 分流：96 = H.264，97 = AAC。
         * 两路 RTP 混在同一条 interleaved 流里，只能靠 PT 区分。
         */
        val pt = buf[off + 1].toInt() and 0x7F
        if (pt == audioPayloadType) {
            handleAudioRtp(buf, off, headerLen, payloadLen)
            return
        }

        val timestamp = ((buf[off + 4].toInt() and 0xFF).toLong() shl 24) or
                ((buf[off + 5].toInt() and 0xFF).toLong() shl 16) or
                ((buf[off + 6].toInt() and 0xFF).toLong() shl 8) or
                (buf[off + 7].toInt() and 0xFF).toLong()
        // 90kHz 时钟 → 微秒
        val ptsUs = timestamp * 1_000_000L / 90_000L
        lastPtsUs = ptsUs

        val pOff = off + headerLen
        val id = buf[pOff].toInt() and 0xFF
        val nalType = id and 0x1F

        when {
            // 单包（一个 NAL 装得下）
            nalType in 1..23 -> {
                val nal = ByteArray(payloadLen)
                System.arraycopy(buf, pOff, nal, 0, payloadLen)
                listener.onNal(nal, nalType == 5, ptsUs)
            }
            // STAP-A：多个小 NAL 打成一包（SPS/PPS 常这样发）
            nalType == 24 -> {
                var p = pOff + 1
                val end = pOff + payloadLen
                while (p + 2 <= end) {
                    val sz = ((buf[p].toInt() and 0xFF) shl 8) or (buf[p + 1].toInt() and 0xFF)
                    p += 2
                    if (sz <= 0 || p + sz > end) break
                    val sub = ByteArray(sz)
                    System.arraycopy(buf, p, sub, 0, sz)
                    when (val t = sub[0].toInt() and 0x1F) {
                        7 -> {
                            // SPS
                            if (streamSps == null) {
                                streamSps = sub
                                streamPps?.let { listener.onCodecConfig(sub, it) }
                                Log.i(TAG, "码流里拿到 SPS ${sub.size}B")
                            }
                        }
                        8 -> {
                            // PPS
                            if (streamPps == null) {
                                streamPps = sub
                                streamSps?.let { listener.onCodecConfig(it, sub) }
                                Log.i(TAG, "码流里拿到 PPS ${sub.size}B")
                            }
                        }
                        else -> listener.onNal(sub, t == 5, ptsUs)
                    }
                    p += sz
                }
            }
            // FU-A：一个 NAL 分成多包
            nalType == 28 -> {
                if (payloadLen < 2) return
                val fuHeader = buf[pOff + 1].toInt() and 0xFF
                val isStart = (fuHeader and 0x80) != 0
                val isEnd = (fuHeader and 0x40) != 0
                val realType = fuHeader and 0x1F
                val dataLen = payloadLen - 2

                if (isStart) {
                    // 用局部变量拿住引用 —— fuBuffer 是可变的成员属性，
                    // Kotlin 不会为它做 smart cast（多线程下可能被换掉）
                    var fb = fuBuffer
                    if (fb == null || fb.size < 256 * 1024) {
                        fb = ByteArray(256 * 1024)
                        fuBuffer = fb
                    }
                    fuSize = 0
                    // 重建 NAL 头：F + NRI 来自原 id，type 来自 FU header
                    fb[0] = ((id and 0xE0) or realType).toByte()
                    fuSize = 1
                    if (dataLen > 0) {
                        System.arraycopy(buf, pOff + 2, fb, fuSize, dataLen)
                        fuSize += dataLen
                    }
                } else {
                    val fb = fuBuffer
                    if (fb != null && fuSize > 0 && dataLen > 0 && fuSize + dataLen <= fb.size) {
                        System.arraycopy(buf, pOff + 2, fb, fuSize, dataLen)
                        fuSize += dataLen
                    }
                }

                if (isEnd) {
                    val fb = fuBuffer
                    if (fb != null && fuSize > 0) {
                        val nal = ByteArray(fuSize)
                        System.arraycopy(fb, 0, nal, 0, fuSize)
                        listener.onNal(nal, (nal[0].toInt() and 0x1F) == 5, ptsUs)
                        fuSize = 0
                    }
                }
            }
        }
    }

    // ═══════════════════════════════ RTSP 请求 ═══════════════════════════════

    /**
     * 发一条 RTSP 请求并从 GET 通道读它的响应。
     *
     * 隧道里请求和响应走的是两条不同的 TCP 连接，所以这里必须
     * 「POST 写完 → 从 GET 读响应」，不能像原生 RTSP 那样一问一答。
     */
    /* 修复：删除 postSocket 缓存。服务端每条 POST 连接只处理一个请求就关闭，
       复用同一条连接会让后续请求写到已关闭的 socket 上；改为每条请求新建并立即关闭。 */

    private fun request(method: String, url: String, vararg headers: String): String? {
        val input = getIn ?: return null
        cseq++
        val sb = StringBuilder()
        sb.append("$method $url RTSP/1.0\r\n")
        sb.append("CSeq: $cseq\r\n")
        sb.append("User-Agent: CamStream-Tunnel/1.0\r\n")
        /*
         * RTSP 层的 Basic 认证必须带上。
         *
         * 服务器 RtspServer 校验的是 RTSP 请求头里的 Authorization，
         * 跟 HTTP 隧道那层的 Authorization 是两套东西 —— 只在 GET/POST 上加
         * 认证，DESCRIBE 照样吃 401（日志：「RTSP DESCRIBE 未授权」）。
         */
        if (password.isNotEmpty() && headers.none { it.startsWith("Authorization:", true) }) {
            sb.append("Authorization: ${basicAuth()}\r\n")
        }
        for (h in headers) {
            if (h.isNotBlank()) sb.append(h).append("\r\n")
        }
        sb.append("\r\n")
        val rtspBody = sb.toString().toByteArray(Charsets.ISO_8859_1)

        /* 修复：每条 RTSP 请求新建一条 POST 连接，写完立刻关闭 —— 服务端
           MjpegServer 按 Content-Length 读满一个请求就回包并关闭连接，复用必然失败。 */
        val ps = try {
            openSocket()
        } catch (e: Exception) {
            throw IllegalStateException("隧道 POST 连接建立失败：${e.message ?: e.javaClass.simpleName}")
        }
        try {
            val postHead = "POST $tunnelPath HTTP/1.1\r\n" +
                    "Host: $host:$port\r\n" +
                    "x-sessioncookie: ${effectiveSid()}\r\n" +
                    (if (cookie.isNotEmpty()) "Cookie: $cookie\r\n" else "") +
                    "Content-Type: application/x-rtsp-tunnelled\r\n" +
                    (if (password.isNotEmpty()) "Authorization: " + basicAuth() + "\r\n" else "") +
                    "Content-Length: ${rtspBody.size}\r\n" +
                    "Pragma: no-cache\r\n" +
                    "\r\n"
            val os = ps.getOutputStream()
            os.write(postHead.toByteArray(Charsets.ISO_8859_1))
            os.write(rtspBody)
            os.flush()
            // 调试：每次隧道 POST 打印
            // Log.d(TAG, "POST $method (${rtspBody.size}B, auth=${password.isNotEmpty()})")
        } catch (e: Exception) {
            throw IllegalStateException("隧道已断开，无法发送 $method：${e.message ?: e.javaClass.simpleName}")
        } finally {
            runCatching { ps.close() }
        }

        // 从 GET 通道等响应（可能先来一堆 RTP，跳过它们）
        val resp = ByteArray(MAX_RESPONSE)
        var len = 0
        getSocket?.soTimeout = READ_TIMEOUT_MS
        val deadline = System.currentTimeMillis() + READ_TIMEOUT_MS

        while (System.currentTimeMillis() < deadline) {
            if (len > 0 && containsHeaderEnd(resp, len)) {
                val text = String(resp, 0, len, Charsets.ISO_8859_1)
                val end = text.indexOf("\r\n\r\n")
                val head = if (end >= 0) text.substring(0, end) else text
                val cseqLine = Regex("(?i)CSeq:\\s*(\\d+)").find(head)?.groupValues?.get(1)
                if (cseqLine == null || cseqLine.toIntOrNull() == cseq) {
                    /*
                     * 头部到齐 ≠ 响应完整。
                     *
                     * RTSP 响应分两次到达是常态：先来响应头，SDP 之类的 body
                     * 在后面一个 TCP 段。原来这里一看到 "\r\n\r\n" 就返回，
                     * 调用方再 substringAfter("\r\n\r\n") 拿到的就是空串 ——
                     * 表现成「DESCRIBE 成功但 SDP 为空」，隧道直接失败。
                     *
                     * 有 Content-Length 就老实等够字节数；没有（比如 OPTIONS
                     * 的 200）就按已收到的返回。
                     */
                    val bodyLen = Regex("(?i)Content-Length:\\s*(\\d+)")
                        .find(head)?.groupValues?.get(1)?.toIntOrNull() ?: 0
                    val need = end + 4 + bodyLen
                    if (bodyLen > 0 && len < need) {
                        // body 还没到齐，继续读
                    } else {
                        return text
                    }
                } else {
                    // CSeq 不匹配：这条响应属于别的请求，清掉重找
                    len = 0
                }
            }
            val got = try {
                val tmp = ByteArray(resp.size - len)
                val r = readTunnelData(tmp)
                if (r > 0) System.arraycopy(tmp, 0, resp, len, r)
                r
            } catch (e: java.net.SocketTimeoutException) {
                break
            }
            if (got < 0) throw IllegalStateException("隧道在等待 $method 响应时关闭")
            if (got == 0) continue
            len += got
            if (len >= resp.size) len = 0
        }
        Log.w(TAG, "$method 等响应超时")
        return null
    }

    private fun containsHeaderEnd(b: ByteArray, len: Int): Boolean {
        var i = 0
        while (i + 3 < len) {
            if (b[i] == '\r'.code.toByte() && b[i + 1] == '\n'.code.toByte() &&
                b[i + 2] == '\r'.code.toByte() && b[i + 3] == '\n'.code.toByte()
            ) return true
            i++
        }
        return false
    }

    private fun sessionHeader() = if (session.isBlank()) "" else "Session: $session"

    // ═══════════════════════════════ SDP ═══════════════════════════════

    private data class SdpInfo(
        val controlUrl: String,
        val sps: ByteArray?,
        val pps: ByteArray?,
        /** 音频 track 的 control URL；服务端没开麦克风时为空串 */
        val audioControlUrl: String = "",
        /** AudioSpecificConfig（fmtp 里的 config=hex），AAC 解码器要用 */
        val audioConfig: ByteArray? = null,
        val audioSampleRate: Int = 16000,
        val audioPayloadType: Int = 97
    )

    private fun parseSdp(sdp: String): SdpInfo {
        var control = ""
        var audioControl = ""
        var sps: ByteArray? = null
        var pps: ByteArray? = null
        var audioConfig: ByteArray? = null
        var audioRate = 16000
        var audioPt = 97
        // SDP 是按 m= 分段描述的，control/rtpmap/fmtp 都归属它前面最近的那个 m=
        var section = ""
        val base = "rtsp://$host:$port$path"

        for (line in sdp.split("\r\n", "\n")) {
            val l = line.trim()
            when {
                l.startsWith("m=video") -> section = "video"
                l.startsWith("m=audio") -> {
                    section = "audio"
                    // m=audio 0 RTP/AVP 97
                    Regex("RTP/AVP (\\d+)").find(l)
                        ?.groupValues?.get(1)?.toIntOrNull()?.let { audioPt = it }
                }
                l.startsWith("a=control:") -> {
                    val c = l.removePrefix("a=control:").trim()
                    if (c.isNotEmpty() && c != "*") {
                        if (section == "audio") audioControl = c else control = c
                    }
                }
                section == "audio" && l.startsWith("a=rtpmap:") -> {
                    // a=rtpmap:97 MPEG4-GENERIC/16000/1
                    Regex("MPEG4-GENERIC/(\\d+)").find(l)
                        ?.groupValues?.get(1)?.toIntOrNull()?.let { audioRate = it }
                }
                section == "audio" && l.startsWith("a=fmtp:") && l.contains("config=") -> {
                    val hex = l.substringAfter("config=").substringBefore(';').trim()
                    audioConfig = runCatching {
                        ByteArray(hex.length / 2) {
                            hex.substring(it * 2, it * 2 + 2).toInt(16).toByte()
                        }
                    }.getOrNull()
                }
                l.startsWith("a=fmtp:") && l.contains("sprop-parameter-sets=") -> {
                    val v = l.substringAfter("sprop-parameter-sets=").substringBefore(';').trim()
                    val parts = v.split(',')
                    if (parts.isNotEmpty()) {
                        sps = try { Base64.decode(parts[0], Base64.NO_WRAP) } catch (e: Exception) { null }
                    }
                    if (parts.size > 1) {
                        pps = try { Base64.decode(parts[1], Base64.NO_WRAP) } catch (e: Exception) { null }
                    }
                }
            }
        }

        val controlUrl = when {
            control.isEmpty() -> base
            control.startsWith("rtsp://") -> control
            control.startsWith("/") -> "rtsp://$host:$port$control"
            else -> "$base/$control"
        }
        val audioUrl = if (audioControl.isEmpty()) "" else when {
            audioControl.startsWith("rtsp://") -> audioControl
            audioControl.startsWith("/") -> "rtsp://$host:$port$audioControl"
            else -> "$base/$audioControl"
        }
        return SdpInfo(controlUrl, sps, pps, audioUrl, audioConfig, audioRate, audioPt)
    }

    // ═══════════════════════════════ 底层 IO ═══════════════════════════════

    private fun openSocket(): Socket {
        // 诊断：把解析结果打出来，区分「解析成 IPv4 还是 IPv6」「实际要连哪个地址」
        runCatching {
            val addrs = java.net.InetAddress.getAllByName(host)
            Log.i(TAG, "openSocket: host=$host port=$port tls=$tls 解析=" +
                addrs.joinToString { "${it.hostAddress}(v${if (it is java.net.Inet4Address) 4 else 6})" })
        }
        val s = if (tls) {
            val plain = Socket()
            plain.connect(InetSocketAddress(host, port), CONNECT_TIMEOUT_MS)
            val f = SSLSocketFactory.getDefault() as SSLSocketFactory
            (f.createSocket(plain, host, port, true) as SSLSocket).apply {
                soTimeout = CONNECT_TIMEOUT_MS
                startHandshake()
            }
        } else {
            val raw = Socket()
            val addr = InetSocketAddress(host, port)
            Log.i(TAG, "openSocket(明文): 目标=${addr.address?.hostAddress ?: "未解析"} " +
                "port=$port 超时=${CONNECT_TIMEOUT_MS}ms")
            raw.connect(addr, CONNECT_TIMEOUT_MS)
            Log.i(TAG, "openSocket(明文): 连接成功 local=${raw.localAddress?.hostAddress}")
            raw
        }
        s.tcpNoDelay = true
        s.soTimeout = READ_TIMEOUT_MS
        return s
    }

    private fun sendRawGet(request: String) {
        val out = getSocket?.getOutputStream() ?: throw IllegalStateException("GET socket 未建立")
        out.write(request.toByteArray(Charsets.ISO_8859_1))
        out.flush()
    }

    private fun basicAuth(): String {
        // 服务端只校验密码，用户名任意
        val raw = "camstream:$password"
        return "Basic " + Base64.encodeToString(raw.toByteArray(), Base64.NO_WRAP)
    }

    private fun closeQuietly() {
        connected.set(false)
        // 先发 TEARDOWN，让服务端放掉会话（失败无所谓）
        try {
            if (session.isNotBlank()) {
                cseq++
                val td = "TEARDOWN rtsp://$host:$port$path RTSP/1.0\r\n" +
                        "CSeq: $cseq\r\nSession: $session\r\n\r\n"
                val ps = openSocket()
                try {
                    val head = "POST $tunnelPath HTTP/1.1\r\nHost: $host:$port\r\n" +
                            "x-sessioncookie: ${effectiveSid()}\r\n" +
                            (if (cookie.isNotEmpty()) "Cookie: $cookie\r\n" else "") +
                            "Content-Type: application/x-rtsp-tunnelled\r\n" +
                            "Content-Length: ${td.toByteArray().size}\r\n\r\n"
                    val os = ps.getOutputStream()
                    os.write(head.toByteArray(Charsets.ISO_8859_1))
                    os.write(td.toByteArray(Charsets.ISO_8859_1))
                    os.flush()
                } finally { try { ps.close() } catch (e: Exception) {} }
            }
        } catch (e: Exception) { /* ignore */ }

        try { getIn?.close() } catch (e: Exception) {}
        try { getSocket?.close() } catch (e: Exception) {}
        // 修复：POST 连接已改为每条请求即开即关，这里不再有缓存的连接要清理
        getIn = null
        getSocket = null
    }

    private fun randomCookie(): String {
        val chars = "abcdefghijklmnopqrstuvwxyz0123456789"
        return (1..16).map { chars.random() }.joinToString("")
    }

    private fun humanize(e: Exception): String = when {
        e is java.net.UnknownHostException -> "域名解析不了，检查地址是否拼错"
        e is java.net.ConnectException -> "连不上 ${host}:$port，端口可能没映射出来"
        e is java.net.SocketTimeoutException -> "连接超时，网络或反代太慢"
        e is javax.net.ssl.SSLException -> "TLS 握手失败，反代证书可能不被信任"
        e.message?.contains("401") == true -> "访问密码不对"
        else -> e.message ?: e.javaClass.simpleName
    }
}
