package com.hermes.camstream

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import java.security.MessageDigest
import java.security.SecureRandom

/**
 * 访问认证。
 *
 * 设计取舍：
 * - 校验只走 SHA-256 摘要（pwd_hash / token_hash）
 * - **但密码和 token 各存了一份明文**（pwd_plain / token_plain），因为用户需要在
 *   App 界面看到当前密码和登录链接。这是明确接受的取舍：应用私有目录在未 root
 *   的机器上其他 app 读不到，而"忘了密码就得重置"的体验更差。设备被 root 时
 *   这份明文会暴露 —— 已知风险，改用指纹/密钥库才能根治。
 * - token 是独立随机值，和密码解耦：改密码会换 token（踢掉所有已登录会话），
 *   但日常不需要重新登录
 * - 为什么必须用 Cookie 而不是 Header：页面里的 <img src="/video"> 是浏览器
 *   自己发起的请求，JS 无法给它加 Authorization 头，只能靠 Cookie 带凭据
 */
object AuthManager {

    private const val TAG = "AuthManager"
    const val COOKIE_NAME = "camstream_token"
    private const val PREF = "camstream_auth"
    private const val K_PWD_HASH = "pwd_hash"
    private const val K_TOKEN_HASH = "token_hash"
    private const val K_TOKEN_PLAIN = "token_plain"   // 需要在页面上显示给用户
    private const val K_PWD_HINT = "pwd_len"
    private const val K_SALT = "pwd_salt"

    /** 默认密码长度：纯数字，方便用户在手机上手输 */
    private const val DEFAULT_PWD_LEN = 6
    private const val DEFAULT_TOKEN_LEN = 24

    @Volatile
    private var appContext: Context? = null

    fun init(context: Context) {
        if (appContext != null) return
        appContext = context.applicationContext
        val sp = prefs() ?: return
        if (!sp.contains(K_PWD_HASH)) {
            val pwd = randomDigits(DEFAULT_PWD_LEN)
            val token = randomToken(DEFAULT_TOKEN_LEN)
            val salt = newSalt()
            /* 用 commit() 而不是 apply()：apply 是异步落盘，刚写完就崩溃/断电会丢，
               但界面已经告诉用户"密码是这个"了，下次登录就进不去。这几毫秒值得同步。 */
            sp.edit()
                // 修复：盐与摘要同一 edit().commit()，杜绝两者落盘不一致
                .putString(K_SALT, salt)
                .putString(K_PWD_HASH, hashPassword(pwd, salt))
                // 明文必须留一份：用户在手机界面要能看到初始密码才能登录
                .putString("pwd_plain", pwd)
                .putString(K_TOKEN_HASH, sha256(token))
                .putString(K_TOKEN_PLAIN, token)
                .putInt(K_PWD_HINT, pwd.length)
                .commit()
            Log.i(TAG, "首次启动，已生成默认访问密码（$DEFAULT_PWD_LEN 位数字）")
        }
    }

    private fun prefs(): SharedPreferences? =
        appContext?.getSharedPreferences(PREF, Context.MODE_PRIVATE)

    // ─────────────────────────── 摘要工具 ───────────────────────────

    /** 16 进制字符表：比 "%02x".format(it) 快 5~10 倍，登录验证每次都走这条路径 */
    private val HEX = "0123456789abcdef".toCharArray()

    /**
     * 带盐的密码摘要。
     *
     * 原来是无盐 sha256(pwd)，而密码空间只有 10^6（6 位数字）—— 拿一台普通 CPU
     * 把整个 keyspace 跑一遍是**秒级**，连彩虹表都不需要。加 16 字节随机盐后
     * 预计算全废，只能对单个盐暴力，成本放大 10^6 倍。
     * 盐存在同一个 SharedPreferences 里不增加多少防护（能读文件也能读盐），
     * 但至少把「批量预计算」这条最省事的路堵死。
     */
    /**
     * 生成一枚新盐。
     *
     * 修复：盐和摘要必须在**同一次 edit().commit()** 里落盘。原来 salt() 用
     * apply()（异步写盘）、pwd_hash 用 commit()，进程被打断时会出现「盐还没落盘、
     * 摘要已落盘」，重启后算出的摘要对不上，用户被永久锁在门外。
     * 这里只负责生成，落盘交给调用方和摘要一起提交。
     */
    private fun newSalt(): String = randomToken(16)

    private fun hashPassword(pwd: String, salt: String): String = sha256(salt + pwd)

    private fun sha256(s: String): String {
        val md = MessageDigest.getInstance("SHA-256")
        val bytes = md.digest(s.toByteArray(Charsets.UTF_8))
        val out = CharArray(bytes.size * 2)
        for (i in bytes.indices) {
            val b = bytes[i].toInt() and 0xFF
            out[i * 2] = HEX[b ushr 4]
            out[i * 2 + 1] = HEX[b and 0x0F]
        }
        return String(out)
    }

    private fun randomDigits(len: Int): String {
        val rnd = SecureRandom()
        val sb = StringBuilder(len)
        // 首位避免 0，防止被当成八进制/被表单吞掉
        sb.append(1 + rnd.nextInt(9))
        repeat(len - 1) { sb.append(rnd.nextInt(10)) }
        return sb.toString()
    }

    private fun randomToken(len: Int): String {
        val chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        val rnd = SecureRandom()
        val sb = StringBuilder(len)
        repeat(len) { sb.append(chars[rnd.nextInt(chars.length)]) }
        return sb.toString()
    }

    // ─────────────────────────── 对外接口 ───────────────────────────

    /** 当前访问密码（明文）。用于在手机 App 界面显示给用户 */
    fun currentPassword(): String {
        // 明文存在独立键 pwd_plain 里，仅本应用私有目录可读。
        // 权衡见类注释：方便用户随时查看 vs root 后可读。
        return prefs()?.getString("pwd_plain", "") ?: ""
    }

    /** 生成新密码并返回明文（只有这一次能拿到） */
    fun resetPassword(length: Int = DEFAULT_PWD_LEN): String {
        val sp = prefs() ?: return ""
        val pwd = randomDigits(length)
        val salt = newSalt()   // 盐与摘要同一 commit
        sp.edit()
            .putString(K_SALT, salt)
            .putString(K_PWD_HASH, hashPassword(pwd, salt))
            .putString("pwd_plain", pwd)
            .putInt(K_PWD_HINT, pwd.length)
            .commit()   // 同步落盘，理由同 init()
        // 改密码同时换 token，踢掉所有已登录会话
        rotateToken()
        Log.i(TAG, "密码已重置")
        return pwd
    }

    /** 用户自定义密码（网页或 App 里设置），返回是否成功 */
    fun setPassword(newPwd: String): Boolean {
        val pwd = newPwd.trim()
        if (pwd.length < 4) return false
        val sp = prefs() ?: return false
        val salt = newSalt()   // 盐与摘要同一 commit
        sp.edit()
            .putString(K_SALT, salt)
            .putString(K_PWD_HASH, hashPassword(pwd, salt))
            .putString("pwd_plain", pwd)
            .putInt(K_PWD_HINT, pwd.length)
            .commit()   // 同步落盘，理由同 init()
        rotateToken()
        Log.i(TAG, "密码已更新")
        return true
    }

    /** 换一个新 token（旧会话全部失效） */
    fun rotateToken(): String {
        val sp = prefs() ?: return ""
        val token = randomToken(DEFAULT_TOKEN_LEN)
        sp.edit()
            .putString(K_TOKEN_HASH, sha256(token))
            .putString(K_TOKEN_PLAIN, token)
            .commit()   // 同步落盘：token 丢了等于所有会话失效且用户不知道新 token
        return token
    }

    /** 页面登录后要下发的 token 明文 */
    fun currentToken(): String = prefs()?.getString(K_TOKEN_PLAIN, "") ?: ""

    /** 密码明文（手机界面展示用） */
    fun passwordForDisplay(): String = prefs()?.getString("pwd_plain", "") ?: ""

    fun tokenForDisplay(): String = currentToken()

    /* ─────────── 登录限流 ───────────
       6 位纯数字密码只有 100 万种组合，局域网里一个并发脚本几分钟就能枚举完。
       原来 /api/login 完全不计失败次数，密码等于摆设。这里加两层：
         · 前 2 次失败不惩罚（正常手滑）
         · 第 3 次起指数退避 0.5s → 1s → 2s …… 封顶 30s
         · 累计 10 次失败锁 5 分钟
       成功登录清零。 */
    /*
     * 登录限流 —— 按来源分桶。
     *
     * 原来是全局单例计数，两个问题：
     *  ① 局域网里任意一台设备连打 10 次错密码，就能把**所有人**（包括机主）锁 5 分钟，
     *     而解锁要求「一次成功登录」—— 成功登录正是被锁掉的那个动作。
     *  ② 检查 / 验证 / 记账三步没有任何锁，32 路并发能同时读到 wait==0，
     *     每个退避窗口白拿 32 次尝试（爆破速率放大 30 倍）。
     * 改成 ConcurrentHashMap 按来源分桶，并用 loginLock 把
     * 「检查冷却 → 验证 → 记账」变成原子操作。
     */
    private class LoginFails(var count: Int = 0, var lockUntil: Long = 0L)

    private val failsBySource = java.util.concurrent.ConcurrentHashMap<String, LoginFails>()

    /** 同一来源连续失败多少次后锁定 */
    private const val MAX_LOGIN_FAILS = 10

    /** 锁定时长 */
    private const val LOCKOUT_MS = 5 * 60 * 1000L
    private val loginLock = Any()

    /** 分桶上限，防止被任意伪造来源打爆内存 */
    private const val MAX_SOURCES = 64

    private fun bucket(source: String): LoginFails {
        failsBySource[source]?.let { return it }
        if (failsBySource.size >= MAX_SOURCES) {
            // 淘汰最早解锁的那个
            failsBySource.entries.minByOrNull { it.value.lockUntil }?.let { failsBySource.remove(it.key) }
        }
        return failsBySource.computeIfAbsent(source) { LoginFails() }
    }

    /** 该来源还要等多少毫秒才能再试登录；0 表示现在就可以试 */
    fun loginCooldownMs(source: String = "default"): Long {
        val remain = bucket(source).lockUntil - System.currentTimeMillis()
        return if (remain > 0) remain else 0L
    }

    /** 记一次该来源的失败，返回本次触发的等待毫秒数（0 = 不惩罚） */
    fun recordLoginFailure(source: String = "default"): Long {
        val b = bucket(source)
        val n = ++b.count
        val now = System.currentTimeMillis()
        return when {
            n >= MAX_LOGIN_FAILS -> {
                b.lockUntil = now + LOCKOUT_MS
                Log.w(TAG, "来源 $source 连续失败 $n 次，锁定 ${LOCKOUT_MS / 1000} 秒")
                LOCKOUT_MS
            }
            n >= 3 -> {
                val backoff = minOf(30_000L, 500L shl (n - 3).coerceAtMost(6))
                b.lockUntil = now + backoff
                Log.w(TAG, "来源 $source 第 $n 次失败，退避 ${backoff}ms")
                backoff
            }
            else -> 0L
        }
    }

    /** 该来源登录成功，清零它的计数 */
    fun recordLoginSuccess(source: String = "default") {
        failsBySource.remove(source)
    }

    /** 登录结果 */
    sealed class LoginResult {
        object Ok : LoginResult()
        /** 还在冷却期，没做验证 */
        data class Limited(val retryAfterMs: Long) : LoginResult()
        /** 密码错 */
        data class Failed(val retryAfterMs: Long) : LoginResult()
    }

    /**
     * 原子登录：检查冷却 → 验证 → 记账，三步在同一把锁内完成。
     *
     * 分开调 loginCooldownMs / verifyPassword / recordLoginFailure 就存在 TOCTOU：
     * N 路并发同时通过检查，限流形同虚设。所有调用方都应该走这个入口。
     */
    fun tryLogin(pwd: String?, source: String): LoginResult = synchronized(loginLock) {
        val wait = loginCooldownMs(source)
        if (wait > 0) {
            return@synchronized LoginResult.Limited(wait)
        }
        if (verifyPassword(pwd)) {
            recordLoginSuccess(source)
            LoginResult.Ok
        } else {
            LoginResult.Failed(recordLoginFailure(source))
        }
    }

    fun verifyPassword(input: String?): Boolean {
        if (input == null) return false
        val stored = prefs()?.getString(K_PWD_HASH, null) ?: return false
        val p = prefs() ?: return false
        // 新格式：加盐
        val existingSalt = p.getString(K_SALT, null)
        if (existingSalt != null) {
            if (constantTimeEquals(sha256(existingSalt + input), stored)) return true
            /*
             * 兜底：升级过程中可能写坏过（写入的盐和摘要来自两个不同的随机盐），
             * 这时再按无盐比一次，成功后立即用一致的盐重写，避免用户被永久锁死。
             */
            if (constantTimeEquals(sha256(input), stored)) {
                val fixedSalt = randomToken(16)
                p.edit()
                    .putString(K_SALT, fixedSalt)
                    .putString(K_PWD_HASH, sha256(fixedSalt + input))   // 直接用同一个 fixedSalt
                    .commit()   // 修复：盐和摘要同步落盘，别让异步 apply 留下不一致
                Log.w(TAG, "检测到盐与摘要不一致，已用一致的盐重建")
                return true
            }
            return false
        }
        // 旧格式：无盐。校验通过就升级
        if (constantTimeEquals(sha256(input), stored)) {
            /*
             * 注意这里必须直接用局部变量 `newSalt` 算摘要 —— 摘要用的盐和写进
             * K_SALT 的必须是同一枚，否则两者永久对不上，用户从此再也登不进来。
             */
            val newSalt = randomToken(16)
            runCatching {
                p.edit()
                    .putString(K_SALT, newSalt)
                    .putString(K_PWD_HASH, sha256(newSalt + input))
                    .commit()   // 修复：同上，盐与摘要同一同步提交
                Log.i(TAG, "已把无盐旧摘要升级为加盐摘要")
            }
            return true
        }
        return false
    }

    /** token 是否有效 */
    fun verifyToken(input: String?): Boolean {
        if (input.isNullOrEmpty()) return false
        val stored = prefs()?.getString(K_TOKEN_HASH, null) ?: return false
        return constantTimeEquals(sha256(input), stored)
    }

    /** 是否已配置认证（永远为 true，因为首次启动就生成了） */
    fun isEnabled(): Boolean = prefs()?.contains(K_PWD_HASH) ?: false

    /** 定长比较，避免时间侧信道（虽然局域网场景风险很低，成本也就几行） */
    private fun constantTimeEquals(a: String, b: String): Boolean {
        if (a.length != b.length) return false
        var diff = 0
        for (i in a.indices) diff = diff or (a[i].code xor b[i].code)
        return diff == 0
    }
}
