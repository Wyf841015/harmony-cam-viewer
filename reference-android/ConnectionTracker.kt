package com.hermes.camstream

import android.content.Context
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.text.SimpleDateFormat
import java.util.ArrayDeque
import java.util.Date
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

/**
 * 连接用户与会话历史。
 *
 * 之前服务器只知道「现在有几个视频客户端」（MjpegServer.videoClientCount 这个
 * 计数器），用户看不到到底是哪台设备在连、连了多久、什么时候连过。这里把计数
 * 升级成会话记录：
 *
 *   · 当前连接：谁在连（IP / 客户端类型 / 浏览器）、连了多久
 *   · 历史记录：每次连接和断开的流水，带持续时长
 *
 * 历史会落盘（filesDir/connections.json），App 重启后仍在 —— 用户想回看「昨晚
 * 有没有人来连过」时不会因为一次重启就丢光。上限 [MAX_HISTORY] 条，超出滚动丢弃。
 *
 * 线程安全：attach/detach 来自每个客户端各自的处理线程，snapshot 来自 HTTP API
 * 线程，都用并发容器 + 局部拷贝，不做全局锁。
 */
object ConnectionTracker {

    private const val TAG = "ConnTracker"

    /** 历史流水上限。再多对用户没意义，也会一直撑大落盘文件 */
    private const val MAX_HISTORY = 200

    private const val FILE_NAME = "connections.json"

    /** 连接类型，用于在界面上区分是哪种客户端 */
    const val KIND_MJPEG = "MJPEG"
    const val KIND_FMP4 = "fMP4"
    const val KIND_H264 = "H264"
    const val KIND_RTSP = "RTSP"

    /** 连接方式 —— 用来告诉用户这个 IP 是直连看到的，还是代理转发来的 */
    const val VIA_DIRECT = "直连"
    const val VIA_PROXY = "反向代理"
    const val VIA_CDN = "CDN"
    const val VIA_TUNNEL = "隧道"
    const val VIA_LOCAL = "本机"

    /**
     * 一条活跃会话。
     *
     * @param id        会话序号，用于 detach 时找到自己
     * @param ip        对端地址
     * @param kind      连接类型（MJPEG / fMP4 / H264 / RTSP）
     * @param client    由 User-Agent 归并出来的友好名，如「Chrome · Windows」
     * @param ua        原始 User-Agent（截断到 [MAX_UA]），排障用
     * @param startedAt 建立时刻（epoch ms）
     */
    data class Session(
        val id: Long,
        val ip: String,
        val via: String,
        val kind: String,
        val client: String,
        val ua: String,
        val startedAt: Long
    )

    /**
     * 一条历史流水。
     *
     * @param type       "connect" 或 "disconnect"
     * @param durationMs 仅 disconnect 有意义：这次连接持续了多久
     */
    data class Event(
        val ts: Long,
        val type: String,
        val ip: String,
        val via: String,
        val kind: String,
        val client: String,
        val durationMs: Long
    )

    private val sessions = ConcurrentHashMap<Long, Session>()
    private val history = ArrayDeque<Event>()
    private val seq = AtomicLong(0)

    /** 落盘用的 Context，start() 之前为 null（那时候也没有写盘的必要） */
    @Volatile
    private var appCtx: Context? = null

    private val uaMax = 160
    private const val MAX_UA = 160

    private fun now() = System.currentTimeMillis()

    /**
     * 把 User-Agent 归并成一行人能看懂的名字。
     *
     * 原始 UA 动辄一百多字符，列表里显示不下，也没人想看内核版本号。
     * 这里只挑「浏览器 + 系统」两个维度，认不出就截断原始串。
     */
    fun describeUa(ua: String): String {
        if (ua.isEmpty()) return "未知客户端"
        val u = ua.lowercase(Locale.US)

        val browser = when {
            u.contains("edg/") || u.contains("edga/") || u.contains("edgios/") -> "Edge"
            u.contains("firefox/") || u.contains("fxios/") -> "Firefox"
            u.contains("chrome/") || u.contains("crios/") -> "Chrome"
            u.contains("safari/") && u.contains("version/") -> "Safari"
            u.contains("okhttp/") -> "OkHttp"
            u.contains("mpv") -> "mpv"
            u.contains("vlc") -> "VLC"
            u.contains("ffplay") || u.contains("lavf") -> "ffplay"
            u.contains("exoplayer") -> "ExoPlayer"
            u.contains("dalvik") -> "Android 原生"
            u.contains("stagefright") -> "Stagefright"
            u.contains("python") || u.contains("curl") || u.contains("wget") -> "命令行工具"
            else -> ""
        }

        val os = when {
            u.contains("harmonyos") || u.contains("openharmony") -> "HarmonyOS"
            u.contains("android") -> "Android"
            u.contains("iphone") || u.contains("ipad") || u.contains("ios") -> "iOS"
            u.contains("windows") -> "Windows"
            u.contains("mac os") || u.contains("macintosh") -> "macOS"
            u.contains("linux") -> "Linux"
            else -> ""
        }

        return when {
            browser.isNotEmpty() && os.isNotEmpty() -> "$browser · $os"
            browser.isNotEmpty() -> browser
            os.isNotEmpty() -> os
            else -> if (ua.length > 28) ua.substring(0, 28) + "…" else ua
        }
    }

    /** 开始跟踪一条连接，返回会话 id（供 detach 用） */
    fun attach(ip: String, via: String, ua: String, kind: String): Long {
        val id = seq.incrementAndGet()
        val client = describeUa(ua)
        val s = Session(
            id = id,
            ip = ip,
            via = via,
            kind = kind,
            client = client,
            ua = if (ua.length > uaMax) ua.substring(0, uaMax) else ua,
            startedAt = now()
        )
        sessions[id] = s
        pushEvent(Event(now(), "connect", ip, via, kind, client, 0))
        Log.i(TAG, "[$kind] 接入 $ip（$via，$client），当前 ${sessions.size} 个")
        return id
    }

    /** 结束跟踪。会话不存在（重复 detach）时静默返回 */
    fun detach(id: Long) {
        val s = sessions.remove(id) ?: return
        val dur = now() - s.startedAt
        pushEvent(Event(now(), "disconnect", s.ip, s.via, s.kind, s.client, dur))
        Log.i(TAG, "[${s.kind}] 断开 ${s.ip} ($(s.client))，持续 ${dur / 1000}s，剩 ${sessions.size} 个")
    }

    /** 当前连接数（含所有类型） */
    fun activeCount(): Int = sessions.size

    private fun pushEvent(e: Event) {
        synchronized(history) {
            history.addFirst(e)
            while (history.size > MAX_HISTORY) {
                history.removeLast()
            }
        }
        saveAsync()
    }

    // ───────────────────────── 持久化 ─────────────────────────

    fun init(ctx: Context) {
        appCtx = ctx.applicationContext
        load()
    }

    private fun file(): File? = appCtx?.let { File(it.filesDir, FILE_NAME) }

    private fun load() {
        val f = file() ?: return
        if (!f.exists()) return
        try {
            val arr = JSONArray(f.readText())
            synchronized(history) {
                history.clear()
                for (i in 0 until arr.length()) {
                    val o = arr.optJSONObject(i) ?: continue
                    history.addLast(
                        Event(
                            ts = o.optLong("ts"),
                            type = o.optString("type"),
                            ip = o.optString("ip"),
                            via = o.optString("via").ifEmpty { VIA_DIRECT },
                            kind = o.optString("kind"),
                            client = o.optString("client"),
                            durationMs = o.optLong("durationMs")
                        )
                    )
                }
            }
            Log.i(TAG, "载入历史 ${history.size} 条")
        } catch (e: Throwable) {
            // 文件损坏不该影响服务启动，丢掉重建即可
            Log.w(TAG, "历史载入失败，忽略: ${e.message}")
            runCatching { f.delete() }
        }
    }

    /**
     * 异步落盘。
     *
     * 不在这里做同步写：attach/detach 是在每个客户端自己的线程上跑的，
     * 写文件几百微秒到几毫秒，同步会拖慢连接建立和断开。用一个专门的
     * 单线程去做，并用一个 flag 合并短时间内的连续请求（连断好几台时
     * 只写最后那次）。
     */
    @Volatile
    private var savePending = false
    private val saveLock = Any()
    private var saver: Thread? = null

    private fun saveAsync() {
        if (appCtx == null) return
        synchronized(saveLock) {
            if (saver != null) {
                savePending = true
                return
            }
            savePending = false
            saver = Thread {
                try {
                    while (true) {
                        writeFile()
                        synchronized(saveLock) {
                            if (!savePending) {
                                saver = null
                                return@Thread
                            }
                            savePending = false
                        }
                    }
                } catch (e: Throwable) {
                    Log.w(TAG, "历史落盘失败: ${e.message}")
                    synchronized(saveLock) { saver = null }
                }
            }.apply {
                name = "CamStream-ConnSave"
                isDaemon = true
                start()
            }
        }
    }

    private fun writeFile() {
        val f = file() ?: return
        val arr = JSONArray()
        val copy: List<Event>
        synchronized(history) { copy = history.toList() }
        for (e in copy) {
            arr.put(
                JSONObject().apply {
                    put("ts", e.ts)
                    put("type", e.type)
                    put("ip", e.ip)
                    put("via", e.via)
                    put("kind", e.kind)
                    put("client", e.client)
                    put("durationMs", e.durationMs)
                }
            )
        }
        val tmp = File(f.parentFile, "$FILE_NAME.tmp")
        tmp.writeText(arr.toString())
        if (!tmp.renameTo(f)) {
            // 某些文件系统 rename 到已存在目标会失败，退一步直接覆盖
            f.writeText(arr.toString())
            runCatching { tmp.delete() }
        }
    }

    /** 清空历史（网页端「清空记录」按钮） */
    fun clearHistory() {
        synchronized(history) { history.clear() }
        saveAsync()
    }

    // ───────────────────────── 快照 ─────────────────────────

    private fun fmtTime(ms: Long): String =
        SimpleDateFormat("MM-dd HH:mm:ss", Locale.US).format(Date(ms))

    /**
     * 供 /api/clients 使用的 JSON 快照。
     *
     * current 按连接时间正序（先连的在上），history 按时间倒序（最新的在上）。
     */
    fun snapshotJson(): JSONObject {
        val nowMs = now()
        val cur = JSONArray()
        sessions.values.sortedBy { it.startedAt }.forEach { s ->
            cur.put(
                JSONObject().apply {
                    put("id", s.id)
                    put("ip", s.ip)
                    put("via", s.via)
                    put("kind", s.kind)
                    put("client", s.client)
                    put("ua", s.ua)
                    put("startedAt", s.startedAt)
                    put("startedText", fmtTime(s.startedAt))
                    put("elapsedMs", nowMs - s.startedAt)
                }
            )
        }
        val his = JSONArray()
        val copy: List<Event>
        synchronized(history) { copy = history.toList() }
        for (e in copy) {
            his.put(
                JSONObject().apply {
                    put("ts", e.ts)
                    put("timeText", fmtTime(e.ts))
                    put("type", e.type)
                    put("ip", e.ip)
                    put("via", e.via)
                    put("kind", e.kind)
                    put("client", e.client)
                    put("durationMs", e.durationMs)
                }
            )
        }
        return JSONObject().apply {
            put("ok", true)
            put("current", cur)
            put("history", his)
            put("activeCount", cur.length())
            put("historyCount", his.length())
        }
    }
}
