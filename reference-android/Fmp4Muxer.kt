package com.hermes.camstream

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * 把 H.264 Annex-B 裸流封装成 fMP4（Fragmented MP4），供浏览器 MediaSource 播放。
 *
 * 为什么要这一层：浏览器 `<video>` 只能吃 MP4/WebM 这类容器格式，直接喂 Annex-B
 * 裸是一点都不认。而 fMP4 的「初始化段 + 一个个媒体段」结构天然适合流式传输 ——
 * 初始化段只需发一次，之后每个 GOP 发一个 moof+mdat 就能持续播。
 *
 * 结构：
 *   初始化段: ftyp + moov（含 avc1 采样描述 + avcC 里的 SPS/PPS）
 *   媒体段:   moof（mfhd + traf/tfhd/tfdt/trun）+ mdat
 *
 * 每个关键帧开一个新段，这样客户端中途接入也能从最近的 I 帧开始解。
 */
class Fmp4Muxer(
    private val width: Int,
    private val height: Int,
    private val fps: Int = 30,
    private val spsPps: ByteArray,
    /** 有音频时传 AAC 的 AudioSpecificConfig，没有就传 null（纯视频） */
    private val audioAsc: ByteArray? = null,
    private val audioSampleRate: Int = 16_000,
    private val audioChannels: Int = 1,
    private val audioBitRate: Int = 32_000
) {

    companion object {
        private const val TAG = "Fmp4Muxer"

        /**
         * P2-18 衔接：从 SPS 的 profile/compat/level 三个字节算 avc1.XXXXXX。
         * 提取成静态供 /api/state 暴露给前端 MSE，避免 HTML 里硬编码
         * avc1.42E01E（Baseline 3.1）与实际 High 档位不符导致 addSourceBuffer 抛错。
         */
        fun codecHexFromSps(sps: ByteArray?): String {
            val digits = "0123456789ABCDEF"
            fun hex(b: Byte): String {
                val v = b.toInt() and 0xFF
                return "${digits[(v shr 4) and 0xF]}${digits[v and 0xF]}"
            }
            val s = sps ?: return "42E01E"
            // buildSpsPps 返回 Annex-B（前面带 00 00 00 01 或 00 00 01），
            // 先跳过起始码，否则读到的 "profile/compat/level" 其实是 00 00 01。
            var off = 0
            if (s.size >= 4 && s[0] == 0.toByte() && s[1] == 0.toByte() && s[2] == 0.toByte() && s[3] == 1.toByte()) {
                off = 4
            } else if (s.size >= 3 && s[0] == 0.toByte() && s[1] == 0.toByte() && s[2] == 1.toByte()) {
                off = 3
            }
            return hex(s.getOrNull(off + 1) ?: 0x42.toByte()) +
                    hex(s.getOrNull(off + 2) ?: 0x00.toByte()) +
                    hex(s.getOrNull(off + 3) ?: 0x1E.toByte())
        }

        /** 音轨的 track_ID 固定 2（视频是 1） */
        private const val AUDIO_TRACK_ID = 2

        private const val MOVIE_TIMESCALE = 1000
        private const val TRACK_ID = 1
    }

    /** SPS 与 PPS 分开存（avcC 需要分别写长度） */
    private val sps: ByteArray
    private val pps: ByteArray

    /*
     * 段/mdat 的复用缓冲。
     *
     * Fmp4Muxer 是「每个 fMP4 客户端连接一个实例」—— MjpegServer:1211 在
     * streamFmp4 里 new，同一个实例只被那一个发送线程调用，复用不存在并发问题。
     *
     * 原来每帧要 new 两个 ByteArrayOutputStream：mdatData 收 AVCC 数据后再
     * toByteArray() 复制一份；box("mdat") 内部又攒一遍、再 toByteArray() 复制；
     * 最后 out.toByteArray() 第三次。1080p 单帧 19.6KB，走完就是 40KB 起步的
     * 垃圾，30fps 下约 11MB/s。这条路径只要客户端连着就不会停。
     *
     * 现在只保留最终返回给调用方的那一次复制 —— 调用方 out.write(seg) 之后
     * 就不管这份数据了，但它必须独立，不能和下一帧共用缓冲。
     */
    private val segBuf = ByteArrayOutputStream(128 * 1024)
    private val mdatBuf = ByteArrayOutputStream(128 * 1024)

    private var sequenceNumber = 0
    private var baseDecodeTimeMs = 0L

    /**
     * 上一帧的真实到达时间（毫秒，相对流开始）。
     *
     * 原来的时间轴是按「帧数 × (1000/fps)」硬算的，等于假设摄像头铁定跑满 30fps。
     * 实际前置镜头只有 12~21fps、后置暗光下也会掉到 15fps —— 时间轴照样按 30fps 推进，
     * 播放器每秒等 30 帧却只收到 25 帧，中间就"饿"，表现出来就是隔一会儿顿一下。
     * 记真实 PTS 才能让容器时间轴和实际出帧节奏一致。
     */
    private var lastPtsMs = -1L

    /** 音频时间轴，单位是采样数（timescale = sampleRate） */
    private var audioDecodeTime = 0L

    /** 每帧 AAC 的采样数，AAC-LC 固定 1024 */
    private val aacFrameSamples = 1024

    init {
        val nalus = splitAnnexB(spsPps)
        var s: ByteArray? = null
        var p: ByteArray? = null
        for (n in nalus) {
            if (n.isEmpty()) continue
            when (n[0].toInt() and 0x1F) {
                7 -> s = n
                8 -> p = n
            }
        }
        sps = s ?: ByteArray(0)
        pps = p ?: ByteArray(0)
    }

    /*
     * P2#18: codec 串必须从真实 SPS 的 profile/compatibility/level 生成。
     * 原来硬编码 avc1.42E01E（Baseline 3.1），而编码器实际输出 High 4.1，
     * MediaSource.isTypeSupported 判不匹配 → addSourceBuffer 直接抛错。
     * SPS 的 byte[1..3] 就是 avcC 里那三个字节，按 16 进制拼成 avc1.XXXXXX。
     */
    private val codecHex: String by lazy { codecHexFromSps(spsPps) }

    /** 视频轨道的 codec 串（纯视频流） */
    val mimeCodec: String get() = "video/mp4; codecs=\"avc1.$codecHex\""

    /** 带音轨时的 codec 串；音频固定 AAC-LC = mp4a.40.2 */
    val mimeCodecAudio: String get() = "video/mp4; codecs=\"avc1.$codecHex,mp4a.40.2\""

    /**
     * P1#15: 可空变体 —— SPS/PPS 任一缺失时返回 null，供能处理 null 的调用方使用。
     */
    fun buildInitSegmentOrNull(): ByteArray? =
        if (sps.isEmpty() || pps.isEmpty()) null else buildInitSegment()

    /**
     * 生成初始化段。客户端拿到它就能创建 SourceBuffer。
     */
    fun buildInitSegment(): ByteArray {
        // P1#15: SPS 与 PPS 必须齐全。缺 PPS 还照写
        // numOfPictureParameterSets=1 + 长度 0 的坏 avcC，MSE 会直接 SourceBuffer error，
        // 且从这一刻起不可恢复（只能刷新页面）。这里直接拒绝生成。
        // 返回空数组而非 null：唯一调用方 MjpegServer 直接 out.write(结果)，
        // 该文件不在本次可改范围内，改成可空返回会让全工程编译不过；
        // 需要 null 语义的调用方请用上面的 buildInitSegmentOrNull()。
        if (sps.isEmpty() || pps.isEmpty()) return ByteArray(0)

        val out = ByteArrayOutputStream()

        // ── ftyp ──
        val ftyp = box("ftyp")
        ftyp.put("isom".toByteArray())
        ftyp.putInt(512)
        ftyp.put("isom".toByteArray())
        ftyp.put("iso5".toByteArray())
        ftyp.put("avc1".toByteArray())
        ftyp.put("mp41".toByteArray())
        out.write(ftyp.toByteArray())

        // ── moov ──
        val moov = box("moov")

        // mvhd
        val mvhd = boxVf("mvhd", 0)   // version 0
        mvhd.putInt(0)              // creation_time
        mvhd.putInt(0)              // modification_time
        mvhd.putInt(MOVIE_TIMESCALE)
        mvhd.putInt(0)              // duration（fragmented 里填 0）
        mvhd.putInt(0x00010000)     // rate 1.0
        mvhd.putShort(0x0100)       // volume 1.0
        mvhd.putShort(0)            // reserved
        mvhd.putInt(0); mvhd.putInt(0)  // reserved
        // unity matrix
        mvhd.putInt(0x00010000); mvhd.putInt(0); mvhd.putInt(0)
        mvhd.putInt(0); mvhd.putInt(0x00010000); mvhd.putInt(0)
        mvhd.putInt(0); mvhd.putInt(0); mvhd.putInt(0x40000000)
        // pre_defined：规范里是 6 个 32 位字段 = 24 字节（不是 16）
        for (i in 0 until 6) mvhd.putInt(0)
        mvhd.putInt(2)              // next_track_ID
        moov.write(mvhd.toByteArray())

        // ── trak ──
        val trak = box("trak")

        val tkhd = boxVf("tkhd", 0x0000000F)  // flags: enabled|in_movie|in_preview
        tkhd.putInt(0); tkhd.putInt(0)
        tkhd.putInt(TRACK_ID)
        tkhd.putInt(0)              // reserved
        tkhd.putInt(0)              // duration
        tkhd.putInt(0); tkhd.putInt(0)  // reserved
        tkhd.putShort(0)            // layer
        tkhd.putShort(0)            // alternate_group
        tkhd.putShort(0)            // volume（视频轨为 0）
        tkhd.putShort(0)            // reserved
        tkhd.putInt(0x00010000); tkhd.putInt(0); tkhd.putInt(0)
        tkhd.putInt(0); tkhd.putInt(0x00010000); tkhd.putInt(0)
        tkhd.putInt(0); tkhd.putInt(0); tkhd.putInt(0x40000000)
        tkhd.putInt(width shl 16)
        tkhd.putInt(height shl 16)
        trak.write(tkhd.toByteArray())

        // ── mdia ──
        val mdia = box("mdia")

        val mdhd = boxVf("mdhd", 0)
        mdhd.putInt(0); mdhd.putInt(0)
        mdhd.putInt(fps * 1000)     // timescale = 每帧 1000 单位
        mdhd.putInt(0)              // duration
        mdhd.putShort(0x55C4.toShort())  // language = und
        mdhd.putShort(0)
        mdia.write(mdhd.toByteArray())

        val hdlr = boxVf("hdlr", 0)
        hdlr.putInt(0)              // pre_defined
        hdlr.put("vide".toByteArray())
        hdlr.putInt(0); hdlr.putInt(0); hdlr.putInt(0)
        hdlr.put("VideoHandler".toByteArray())
        hdlr.put(0)
        mdia.write(hdlr.toByteArray())

        // ── minf ──
        val minf = box("minf")

        val vmhd = boxVf("vmhd", 0x00000001)
        vmhd.putShort(0); vmhd.putShort(0); vmhd.putShort(0); vmhd.putShort(0)
        minf.write(vmhd.toByteArray())

        val dinf = box("dinf")
        val dref = boxVf("dref", 0)
        dref.putInt(1)
        val url = boxVf("url ", 0x00000001)   // self-contained
        dref.write(url.toByteArray())
        dinf.write(dref.toByteArray())
        minf.write(dinf.toByteArray())

        // ── stbl ──
        val stbl = box("stbl")

        // stsd → avc1 → avcC
        val stsd = boxVf("stsd", 0)
        stsd.putInt(1)              // entry_count

        val avc1 = box("avc1")
        avc1.put(ByteArray(6))      // reserved
        avc1.putShort(1)            // data_reference_index
        avc1.putShort(0)            // pre_defined
        avc1.putShort(0)            // reserved
        avc1.putInt(0); avc1.putInt(0); avc1.putInt(0)  // pre_defined
        avc1.putShort(width.toShort())
        avc1.putShort(height.toShort())
        avc1.putInt(0x00480000)     // horizresolution 72dpi
        avc1.putInt(0x00480000)     // vertresolution
        avc1.putInt(0)              // reserved
        avc1.putShort(1)            // frame_count
        avc1.put(ByteArray(32))     // compressorname
        avc1.putShort(0x0018)       // depth 24bit
        avc1.putShort(0xFFFF.toShort())  // pre_defined = -1

        // avcC
        val avcC = box("avcC")
        avcC.put(1.toByte())        // configurationVersion
        avcC.put(sps.getOrNull(1) ?: 0x42.toByte())   // AVCProfileIndication
        avcC.put(sps.getOrNull(2) ?: 0x00.toByte())   // profile_compatibility
        avcC.put(sps.getOrNull(3) ?: 0x1E.toByte())   // AVCLevelIndication
        avcC.put(0xFF.toByte())     // lengthSizeMinusOne = 3 (4字节长度前缀)
        avcC.put(0xE1.toByte())     // numOfSequenceParameterSets = 1
        avcC.putShort(sps.size.toShort())
        avcC.put(sps)
        avcC.put(1.toByte())        // numOfPictureParameterSets
        avcC.putShort(pps.size.toShort())
        avcC.put(pps)
        avc1.write(avcC.toByteArray())

        stsd.write(avc1.toByteArray())
        stbl.write(stsd.toByteArray())

        // 空表（fragmented 模式下这些表可以为空，但字段必须齐）
        // 注意 stsz 的结构和其他三个不一样：
        //   stts/stsc/stco: entry_count(4)
        //   stsz:           sample_size(4) + sample_count(4)   少写一个字段就报 broken header
        val stts = boxVf("stts", 0); stts.putInt(0); stbl.write(stts.toByteArray())
        val stsc = boxVf("stsc", 0); stsc.putInt(0); stbl.write(stsc.toByteArray())
        val stsz = boxVf("stsz", 0)
        stsz.putInt(0)              // sample_size（0 = 各 sample 不同，由 trun 带）
        stsz.putInt(0)              // sample_count
        stbl.write(stsz.toByteArray())
        val stco = boxVf("stco", 0); stco.putInt(0); stbl.write(stco.toByteArray())

        minf.write(stbl.toByteArray())
        mdia.write(minf.toByteArray())
        trak.write(mdia.toByteArray())
        moov.write(trak.toByteArray())

        // ── 音轨（第二个 trak）──
        // 有麦克风数据时才有。音轨和视频轨结构几乎一样，区别：
        //   minf 里用 smhd（音频头）而不是 vmhd（视频头）
        //   stsd 里是 mp4a（AAC）而不是 avc1（H.264）
        //   mp4a 里要带 esds 描述解码器参数（AudioSpecificConfig）
        //   timescale 用采样率而不是 fps*1000
        if (audioAsc != null) {
            val aTrak = box("trak")

            // tkhd：音轨没有画面尺寸，width/height 填 0；volume 填 1.0
            val aTkhd = boxVf("tkhd", 0x0000000F)
            aTkhd.putInt(0); aTkhd.putInt(0)
            aTkhd.putInt(AUDIO_TRACK_ID)
            aTkhd.putInt(0)
            aTkhd.putInt(0)
            aTkhd.putInt(0); aTkhd.putInt(0)
            aTkhd.putShort(0)
            aTkhd.putShort(0)
            aTkhd.putShort(0x0100)   // volume 1.0（音轨才有音量）
            aTkhd.putShort(0)
            aTkhd.putInt(0x00010000); aTkhd.putInt(0); aTkhd.putInt(0)
            aTkhd.putInt(0); aTkhd.putInt(0x00010000); aTkhd.putInt(0)
            aTkhd.putInt(0); aTkhd.putInt(0); aTkhd.putInt(0x40000000)
            aTkhd.putInt(0)
            aTkhd.putInt(0)
            aTrak.write(aTkhd.toByteArray())

            val aMdia = box("mdia")

            val aMdhd = boxVf("mdhd", 0)
            aMdhd.putInt(0); aMdhd.putInt(0)
            aMdhd.putInt(audioSampleRate)     // 音轨 timescale = 采样率
            aMdhd.putInt(0)
            aMdhd.putShort(0x55C4.toShort())
            aMdhd.putShort(0)
            aMdia.write(aMdhd.toByteArray())

            val aHdlr = boxVf("hdlr", 0)
            aHdlr.putInt(0)
            aHdlr.put("soun".toByteArray())   // soun = 音频
            aHdlr.putInt(0); aHdlr.putInt(0); aHdlr.putInt(0)
            aHdlr.put("SoundHandler".toByteArray())
            aHdlr.put(0)
            aMdia.write(aHdlr.toByteArray())

            val aMinf = box("minf")

            // 音频用 smhd，vmhd 是视频专用的
            val smhd = boxVf("smhd", 0)
            smhd.putShort(0)   // balance
            smhd.putShort(0)   // reserved
            aMinf.write(smhd.toByteArray())

            val aDinf = box("dinf")
            val aDref = boxVf("dref", 0)
            aDref.putInt(1)
            aDref.write(boxVf("url ", 0x00000001).toByteArray())
            aDinf.write(aDref.toByteArray())
            aMinf.write(aDinf.toByteArray())

            val aStbl = box("stbl")

            val aStsd = boxVf("stsd", 0)
            aStsd.putInt(1)

            val mp4a = box("mp4a")
            mp4a.put(ByteArray(6))          // reserved
            mp4a.putShort(1)                // data_reference_index
            mp4a.put(ByteArray(8))          // version/revision/vendor
            mp4a.putShort(audioChannels)    // channelcount
            mp4a.putShort(16)               // samplesize
            mp4a.putShort(0)                // pre_defined
            mp4a.putShort(0)                // reserved
            mp4a.putInt(audioSampleRate shl 16)   // samplerate 16.16 定点
            mp4a.write(buildEsds(audioAsc))
            aStsd.write(mp4a.toByteArray())

            aStbl.write(aStsd.toByteArray())
            for (b in listOf("stts", "stsc", "stco")) {
                val t = boxVf(b, 0); t.putInt(0); aStbl.write(t.toByteArray())
            }
            val aStsz = boxVf("stsz", 0)
            aStsz.putInt(0)   // sample_size
            aStsz.putInt(0)   // sample_count
            aStbl.write(aStsz.toByteArray())

            aMinf.write(aStbl.toByteArray())
            aMdia.write(aMinf.toByteArray())
            aTrak.write(aMdia.toByteArray())
            moov.write(aTrak.toByteArray())
        }

        // ── mvex（movie extends）──
        // 这一个 box 决定了「解析器把文件当 fMP4 还是当普通 MP4」。
        // 没有它，解析器会去 stbl 里找完整的 sample 表（fMP4 里那是空的），
        // 直接报 missing mandatory atoms，连 moof 都不看。
        val mvex = box("mvex")
        /*
         * mehd（movie extends header）：声明「所有分片加起来」的总时长。
         *
         * 没有它，mvhd.duration=0 的直播流在 HarmonyOS AVPlayer 上会被当成
         * 「时长 = 起播时已缓冲的那几秒」的点播文件：播到认知的 EOF 就冻结，
         * 之后每次只能靠内部机制续一小段（实测每次冻 6~10 秒再播 3.8 秒）。
         * Android ExoPlayer / 浏览器 MSE 会随分片自己延长时长，所以从来没这个问题；
         * mehd 对它们是无害的（FragmentedMp4Extractor 不读这个 box）。
         * 这里给一个足够大的值（timescale=1000，即毫秒），0x7FFFFFFF ms ≈ 24.8 天。
         */
        val mehd = boxVf("mehd", 0x01000000)   // version 1：64 位 fragment_duration
        mehd.putLong(0x0000_0000_7FFF_FFFFL)
        mvex.write(mehd.toByteArray())

        val trex = boxVf("trex", 0)
        trex.putInt(TRACK_ID)
        trex.putInt(1)              // default_sample_description_index
        trex.putInt(1000)           // default_sample_duration
        trex.putInt(0)              // default_sample_size（0 = 每个 trun 自己带）
        trex.putInt(0)              // default_sample_flags
        mvex.write(trex.toByteArray())

        // 音轨也要有自己的 trex，否则解析器不知道 track 2 的默认参数
        if (audioAsc != null) {
            val aTrex = boxVf("trex", 0)
            aTrex.putInt(AUDIO_TRACK_ID)
            aTrex.putInt(1)                 // default_sample_description_index
            aTrex.putInt(aacFrameSamples)   // default_sample_duration = 1024 采样
            aTrex.putInt(0)                 // default_sample_size
            aTrex.putInt(0)                 // default_sample_flags
            mvex.write(aTrex.toByteArray())
        }

        moov.write(mvex.toByteArray())

        out.write(moov.toByteArray())

        return out.toByteArray()
    }

    /**
     * 生成一个媒体段（moof + mdat）。
     *
     * @param nalus     这一段的 NAL 单元（Annex-B 拆出来的裸 NAL，不含起始码）
     * @param isKey     是否是关键帧起始段
     */
    fun buildMediaSegment(nalus: List<ByteArray>, isKey: Boolean, ptsMs: Long = -1L): ByteArray {
        /*
         * 关键帧但 SPS/PPS 还没拿到时，不要生成 moof ——
         * 缺 avcC 的初始化段会让 MSE 直接 SourceBuffer error，
         * 整个播放器从这一刻起再也不会好转，只能刷新页面。
         * 返回空数组让调用方跳过这一帧。
         */
        if (isKey && (sps == null || sps!!.isEmpty())) {
            return ByteArray(0)
        }
        sequenceNumber++
        segBuf.reset()
        val out = segBuf

        /*
         * 入参可能是「带起始码的 Annex-B」（H264Encoder 回调给的就是这种），
         * 也可能是裸 NAL。必须先统一拆成裸 NAL 再判类型 —— 否则 nal[0] 是
         * 0x00（起始码首字节），(0x00 & 0x1F) = 0，所有帧都会被当成非图像帧
         * 过滤掉，最后只发得出去初始化段。
         *
         * 只保留图像 NAL（VCL: type 1=P 帧, 5=IDR 帧）。SPS/PPS 已经写在
         * avcC 里，再塞进 mdat 会被解码器当成图像帧，报 "missing picture in
         * access unit"；SEI/AUD 同理。
         *
         * 拆和滤合并成一次遍历：原来是先铺一个 flat 列表再 filter 出第二个，
         * 每帧两个中间 ArrayList。外层 IntArray 常量也改掉了 —— 原来
         * `in intArrayOf(1, 5)` 写在 lambda 里，每判一个 NAL 就 new 一个数组。
         */
        val vcl = ArrayList<ByteArray>(4)
        for (item in nalus) {
            val parts = splitAnnexB(item)
            if (parts.isEmpty()) {
                val t = if (item.isEmpty()) 0 else item[0].toInt() and 0x1F
                if (t == 1 || t == 5) vcl.add(item)
            } else {
                for (p in parts) {
                    val t = if (p.isEmpty()) 0 else p[0].toInt() and 0x1F
                    if (t == 1 || t == 5) vcl.add(p)
                }
            }
        }
        if (vcl.isEmpty()) {
            // 这一段全是参数集，没有画面，直接返回空（不产出 moof/mdat）
            return ByteArray(0)
        }

        // mdat 内容：每个 NAL 前加 4 字节长度（avcC 声明 lengthSize=4）
        mdatBuf.reset()
        for (n in vcl) {
            val len = n.size
            mdatBuf.write((len ushr 24) and 0xFF)
            mdatBuf.write((len ushr 16) and 0xFF)
            mdatBuf.write((len ushr 8) and 0xFF)
            mdatBuf.write(len and 0xFF)
            mdatBuf.write(n)
        }
        val sampleSize = mdatBuf.size()

        // ── moof ──
        val moof = box("moof")

        val mfhd = boxVf("mfhd", 0)
        mfhd.putInt(sequenceNumber)
        moof.write(mfhd.toByteArray())

        val traf = box("traf")

        // tfhd 的 flag 位（极易记错，0x20 不是 base-is-moof！）：
        //   0x000001 base-data-offset-present
        //   0x000002 sample-description-index-present
        //   0x000008 default-sample-duration-present
        //   0x000010 default-sample-size-present
        //   0x000020 default-sample-flags-present      0x20 是这个
        //   0x010000 duration-is-empty
        //   0x020000 default-base-is-moof              只有这个才是 base-is-moof
        // 用 0x020008 = base-is-moof + 默认帧时长
        val tfhd = boxVf("tfhd", 0x020008)
        tfhd.putInt(TRACK_ID)
        /* default_sample_duration：timescale = fps*1000，所以 1ms 的时长 = fps 个时间单位。
           有真实 PTS 就按真实帧间隔算，没有才退回 1/fps。 */
        val durMs = if (ptsMs >= 0 && lastPtsMs >= 0) {
            (ptsMs - lastPtsMs).coerceIn(1L, 1000L)
        } else {
            1000L / fps.coerceAtLeast(1)
        }
        tfhd.putInt((durMs * fps).toInt().coerceAtLeast(1))
        traf.write(tfhd.toByteArray())

        // version 1 → baseMediaDecodeTime 是 64 位。
        // 单位是 mdhd 的 timescale（= fps*1000），所以 1 毫秒 = fps 个时间单位，
        // 乘 1000 会让时长虚高 33 倍（10 秒的流报成 1769 秒就是这么来的）。
        val tfdt = boxVf("tfdt", 0x01000000)  // version 1
        // 有真实 PTS 就用它（单位 ms × fps = timescale 单位），否则退回累加值
        val decodeTimeMs = if (ptsMs >= 0) ptsMs else baseDecodeTimeMs
        tfdt.putLong(decodeTimeMs * fps.toLong())
        traf.write(tfdt.toByteArray())

        // flags 位定义（别记混）：
        //   0x001 data-offset-present
        //   0x004 first-sample-flags-present
        //   0x100 sample-duration-present
        //   0x200 sample-size-present
        //   0x400 sample-flags-present
        //   0x800 sample-composition-time-offsets-present
        // 这里用 data-offset + sample-size 两项，duration 由 tfhd 的默认值覆盖
        // sample_count 必须等于「sample_size 的个数」。
        // 之前写 frameCount 但只给了一个 sample_size，解析器读第二个大小时读到垃圾，
        // 表现为 missing picture / decoding error。这里恒定 1 个 sample = 一帧。
        val trun = boxVf("trun", 0x000201)
        trun.putInt(1)                    // sample_count
        trun.putInt(0)                    // data_offset（下面回填）
        trun.putInt(sampleSize)           // sample_size
        traf.write(trun.toByteArray())

        moof.write(traf.toByteArray())
        val moofBytes = moof.toByteArray()

        // 回填 data_offset：mdat 数据起始位置 = moof 长度 + mdat header(8)
        val trunDataOffsetPos = findTrunDataOffsetPos(moofBytes)
        if (trunDataOffsetPos >= 0) {
            val offset = moofBytes.size + 8
            moofBytes[trunDataOffsetPos] = ((offset shr 24) and 0xFF).toByte()
            moofBytes[trunDataOffsetPos + 1] = ((offset shr 16) and 0xFF).toByte()
            moofBytes[trunDataOffsetPos + 2] = ((offset shr 8) and 0xFF).toByte()
            moofBytes[trunDataOffsetPos + 3] = (offset and 0xFF).toByte()
        }

        out.write(moofBytes)

        /*
         * 直接写 mdat 的 8 字节头 + 内容，不再走 box("mdat")。
         * box() 内部也是个 ByteArrayOutputStream：攒一遍、toByteArray() 再复制
         * 一遍，只为套 8 字节头。这里手写等价，零复制。size 字段 = 8 + 内容
         * 长度，32 位大端，与 BoxWriter.toByteArray 的格式一致。
         */
        val mdatSize = 8 + sampleSize
        out.write((mdatSize ushr 24) and 0xFF)
        out.write((mdatSize ushr 16) and 0xFF)
        out.write((mdatSize ushr 8) and 0xFF)
        out.write(mdatSize and 0xFF)
        out.write('m'.code); out.write('d'.code); out.write('a'.code); out.write('t'.code)
        mdatBuf.writeTo(out)

        /* 时间推进：优先跟着真实 PTS 走，没有 PTS 时才按帧数估算 */
        if (ptsMs >= 0) {
            lastPtsMs = ptsMs
            baseDecodeTimeMs = ptsMs + durMs
        } else {
            baseDecodeTimeMs += (1000L / fps.coerceAtLeast(1)) * vcl.size
        }

        return out.toByteArray()
    }


    /**
     * 生成一个音频媒体段（只有 audio traf，track_ID=2）。
     *
     * 为什么音视频分开封装而不是塞进同一个 moof：
     * 视频 30fps、AAC 在 16kHz 下每帧 1024 采样 ≈ 15.6ms 一帧，两者的帧边界对不上。
     * 硬塞进同一个 moof 就得处理"这一段的音视频帧数不同"的偏移计算，
     * 分开各走各的时间轴反而简单可靠，MSE 自己会按 track 对齐。
     */
    fun buildAudioSegment(aacFrames: List<ByteArray>): ByteArray {
        if (aacFrames.isEmpty()) return ByteArray(0)

        sequenceNumber++
        /* P2#4: 与视频路径对称，复用 segBuf/mdatBuf。
           Fmp4Muxer 每个 fMP4 连接一个实例，buildMediaSegment/buildAudioSegment
           都由同一个 streamFmp4 发送线程串行调用，复用缓冲无并发问题。 */
        segBuf.reset()
        val out = segBuf

        mdatBuf.reset()
        var totalSize = 0
        for (f in aacFrames) {
            mdatBuf.write(f)      // AAC 帧在 mdat 里不需要长度前缀（长度在 trun 里给）
            totalSize += f.size
        }
        // 去掉 mdatBytes 中间拷贝，后续直接 mdatBuf.writeTo(out)

        val moof = box("moof")

        val mfhd = boxVf("mfhd", 0)
        mfhd.putInt(sequenceNumber)
        moof.write(mfhd.toByteArray())

        val traf = box("traf")

        val tfhd = boxVf("tfhd", 0x020008)   // default-base-is-moof + default-sample-duration
        tfhd.putInt(AUDIO_TRACK_ID)
        tfhd.putInt(aacFrameSamples)         // 每帧 1024 采样
        traf.write(tfhd.toByteArray())

        val tfdt = boxVf("tfdt", 0x01000000) // version 1
        tfdt.putLong(audioDecodeTime)
        traf.write(tfdt.toByteArray())

        // 每个 AAC 帧一个 sample，逐个给 size
        val trun = boxVf("trun", 0x000201)   // data-offset-present + sample-size-present
        trun.putInt(aacFrames.size)
        trun.putInt(0)                        // data_offset（下面回填）
        for (f in aacFrames) trun.putInt(f.size)
        traf.write(trun.toByteArray())

        moof.write(traf.toByteArray())
        val moofBytes = moof.toByteArray()

        val pos = findTrunDataOffsetPos(moofBytes)
        if (pos >= 0) {
            val offset = moofBytes.size + 8
            moofBytes[pos] = ((offset shr 24) and 0xFF).toByte()
            moofBytes[pos + 1] = ((offset shr 16) and 0xFF).toByte()
            moofBytes[pos + 2] = ((offset shr 8) and 0xFF).toByte()
            moofBytes[pos + 3] = (offset and 0xFF).toByte()
        }

        out.write(moofBytes)

        /* P2#4: 与视频路径一致，手写 mdat 头 + mdatBuf.writeTo，去掉中间 mdatBytes 拷贝 */
        val mdatSize = 8 + totalSize
        out.write((mdatSize ushr 24) and 0xFF)
        out.write((mdatSize ushr 16) and 0xFF)
        out.write((mdatSize ushr 8) and 0xFF)
        out.write(mdatSize and 0xFF)
        out.write('m'.code); out.write('d'.code); out.write('a'.code); out.write('t'.code)
        mdatBuf.writeTo(out)

        // 音频时间轴按采样数推进
        audioDecodeTime += aacFrames.size.toLong() * aacFrameSamples

        return out.toByteArray()
    }

    /** 在 moof 字节里定位 trun 的 data_offset 字段 */
    private fun findTrunDataOffsetPos(moof: ByteArray): Int {
        // 找 "trun" box 标记
        for (i in 0 until moof.size - 8) {
            if (moof[i] == 't'.code.toByte() && moof[i + 1] == 'r'.code.toByte() &&
                moof[i + 2] == 'u'.code.toByte() && moof[i + 3] == 'n'.code.toByte()
            ) {
                // box: size(4) type(4) version+flags(4) sample_count(4) data_offset(4)
                val p = i - 4 + 4 + 4 + 4 + 4
                if (p + 4 <= moof.size) return p
            }
        }
        return -1
    }


    /**
     * 构造 esds（ES Descriptor）box —— 告诉解析器这条音轨怎么解码。
     *
     * 结构（每个 descriptor 都是 tag + 变长长度 + 内容）：
     *   ES_Descriptor(0x03)
     *     DecoderConfigDescriptor(0x04) → objectType/streamType/码率
     *       DecoderSpecificInfo(0x05)   → AudioSpecificConfig（就是编码器给的 csd-0）
     *     SLConfigDescriptor(0x06)
     *
     * 少写一个 descriptor 或者长度算错，浏览器就报 "无法播放此格式"。
     */
    private fun buildEsds(asc: ByteArray): ByteArray {
        val decoderSpecific = ByteArrayOutputStream().apply {
            write(0x05)
            write(asc.size and 0x7F)   // 长度（ASC 通常 2 字节，单字节长度够）
            write(asc)
        }.toByteArray()

        val decoderConfig = ByteArrayOutputStream().apply {
            write(0x04)
            write(13 + decoderSpecific.size)   // 长度
            write(0x40)                        // objectTypeIndication: MPEG-4 Audio (AAC)
            write(0x15)                        // streamType<<2 | upstream<<1 | reserved = audio
            write(0); write(0); write(0)       // bufferSizeDB
            write((audioBitRate shr 24) and 0xFF)
            write((audioBitRate shr 16) and 0xFF)
            write((audioBitRate shr 8) and 0xFF)
            write(audioBitRate and 0xFF)
            write((audioBitRate shr 24) and 0xFF)
            write((audioBitRate shr 16) and 0xFF)
            write((audioBitRate shr 8) and 0xFF)
            write(audioBitRate and 0xFF)
            write(decoderSpecific)
        }.toByteArray()

        val slConfig = byteArrayOf(0x06, 0x01, 0x02)   // tag=6, len=1, predefined=2

        val esContent = ByteArrayOutputStream().apply {
            write(0x03)                     // ES_Descriptor tag
            write(3 + decoderConfig.size + slConfig.size)
            write(0x00); write(0x00)        // ES_ID
            write(0x00)                     // flags
            write(decoderConfig)
            write(slConfig)
        }.toByteArray()

        val out = boxVf("esds", 0)
        out.put(esContent)
        return out.toByteArray()
    }

    // ─────────────── 工具函数 ───────────────

    /** 容器 box（无 version+flags） */
    private fun box(type: String): BoxWriter = BoxWriter(type, hasVF = false)

    /** 叶子 box（带 version+flags） */
    private fun boxVf(type: String, versionFlags: Int = 0): BoxWriter =
        BoxWriter(type, hasVF = true).also { it.versionFlags = versionFlags }

    /** 把 Annex-B 拆成裸 NAL（去掉起始码） */
    private fun splitAnnexB(data: ByteArray): List<ByteArray> {
        val result = mutableListOf<ByteArray>()
        var i = 0
        var nalStart = -1
        while (i < data.size - 3) {
            val isStart = data[i] == 0.toByte() && data[i + 1] == 0.toByte() &&
                    ((data[i + 2] == 1.toByte()) ||
                            (i + 3 < data.size && data[i + 2] == 0.toByte() && data[i + 3] == 1.toByte()))
            if (isStart) {
                if (nalStart >= 0 && i > nalStart) {
                    result.add(data.copyOfRange(nalStart, i))
                }
                val scLen = if (data[i + 2] == 1.toByte()) 3 else 4
                nalStart = i + scLen
                i += scLen
            } else {
                i++
            }
        }
        if (nalStart >= 0 && nalStart < data.size) {
            result.add(data.copyOfRange(nalStart, data.size))
        }
        return result
    }
}

/**
 * 简单的 box 写入器：先攒内容，最后统一写 size + type。
 *
 * hasVF 很关键：只有 mvhd/tkhd/hdlr/stsd/tfhd/trun 这类「叶子」box 才有
 * version+flags 四字节；moov/trak/mdia/minf/stbl/moof/traf 这些**容器**没有。
 * 搞错这一项会让整个 box 结构错位，播放器连 moov 里的内容都解析不出来。
 */
class BoxWriter(private val type: String, private val hasVF: Boolean = false) {
    private val body = ByteArrayOutputStream()
    var versionFlags: Int = 0

    fun put(b: ByteArray) = body.write(b)
    fun put(b: Byte) = body.write(b.toInt() and 0xFF)
    fun putShort(v: Short) { body.write((v.toInt() shr 8) and 0xFF); body.write(v.toInt() and 0xFF) }
    fun putShort(v: Int) = putShort(v.toShort())
    fun putInt(v: Int) {
        body.write((v shr 24) and 0xFF); body.write((v shr 16) and 0xFF)
        body.write((v shr 8) and 0xFF); body.write(v and 0xFF)
    }
    fun putLong(v: Long) {
        putInt(((v shr 32) and 0xFFFFFFFFL).toInt())
        putInt((v and 0xFFFFFFFFL).toInt())
    }
    fun write(b: ByteArray) = body.write(b)

    /**
     * 序列化成完整 box。
     *
     * 原来是三段复制：body.toByteArray() → 又一个 ByteArrayOutputStream →
     * 最后再 toByteArray()。这里按总长度一次性分配，直接按下标填，只剩
     * body.toByteArray() 那一次（body 本身是 BAOS，绕不开）。
     *
     * moof 里套着 mfhd/tfhd/tfdt/trun/traf 五个 box，每帧都走一遍，省下来的
     * 次数乘上 30fps 是实打实的。
     */
    fun toByteArray(): ByteArray {
        val content = body.toByteArray()
        val vfLen = if (hasVF) 4 else 0
        val total = 8 + vfLen + content.size
        val out = ByteArray(total)
        out[0] = ((total shr 24) and 0xFF).toByte()
        out[1] = ((total shr 16) and 0xFF).toByte()
        out[2] = ((total shr 8) and 0xFF).toByte()
        out[3] = (total and 0xFF).toByte()
        val tb = type.toByteArray()
        System.arraycopy(tb, 0, out, 4, minOf(4, tb.size))
        var p = 8
        if (hasVF) {
            out[p++] = ((versionFlags shr 24) and 0xFF).toByte()
            out[p++] = ((versionFlags shr 16) and 0xFF).toByte()
            out[p++] = ((versionFlags shr 8) and 0xFF).toByte()
            out[p] = (versionFlags and 0xFF).toByte()
        }
        System.arraycopy(content, 0, out, 8 + vfLen, content.size)
        return out
    }
}
