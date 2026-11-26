import { ByteWriter } from './ByteWriter';

/**
 * 给 AVPlayer 的「足够大的有限时长」（秒）：直播给 6 小时。
 * fMP4 规范写法是 duration=0，MSE/ExoPlayer 认，但鸿蒙 AVPlayer 不认 0，
 * 会把已收到内容推算成几秒的有限时长，播到就 EOF 冻结。
 * 各 box 用各自 timescale，duration 单位是「本 box 的 timescale」。
 *
 * version 0 的 duration 是 32 位无符号（ByteWriter.u32 按低 32 位写）：
 *   mvhd/tkhd: 1000 × 21600 = 2.16e7                 ✓
 *   mdhd(视频): 本实现 timescale=1000 → 2.16e7        ✓
 *               （若改用 fps*1000 作 timescale，fps=60 → 1.296e9 < 2^32 也安全）
 *   mdhd(音频): 48000 × 21600 = 1.0368e9              ✓
 * 上限：timescale × LIVE_DURATION_SEC 必须 < 2^32（timescale < 198842，
 * 即 fps*1000 时 fps ≤ 198），超过必须改 mdhd/tkhd/mvhd 为 version 1（64 位）。
 */
const LIVE_DURATION_SEC: number = 6 * 3600;   // 21600

/**
 * fMP4（fragmented MP4）封装器 —— 从 Android Fmp4Muxer.kt 移植核心逻辑。
 *
 * 输出两段：
 *   init segment  = ftyp + moov(avcC from SPS/PPS)  —— MSE addSourceBuffer 后先喂这段
 *   media segment = moof + mdat(AVCC 长度前缀的 NALU) —— 每帧喂一段
 *
 * 这是纯字节拼装，不依赖任何 @ohos API，可在 Node 里完整验证。
 * 数据源（H.264 编码后的 NALU + SPS/PPS）由上层编码器提供 ——
 * 注意：ArkTS 层当前拿不到编码后字节流（AVRecorder 只落文件），
 * 编码器接入需 C++ AVCodec 或等华为暴露 ArkTS encoder API。
 */
export class Fmp4Muxer {
  private w: number;
  private h: number;
  private fps: number;
  private sps: number[];
  private pps: number[];
  private timescale: number = 1000;
  private trackId: number = 1;
  private seq: number = 1;

  /* 可选 AAC 音轨：拿到 AudioSpecificConfig 后注入 */
  private asc: number[] = [];
  private audioRate: number = 16000;
  private audioChannels: number = 1;
  private audioTrackId: number = 2;

  constructor(w: number, h: number, fps: number, sps: ArrayBuffer, pps: ArrayBuffer) {
    this.w = w;
    this.h = h;
    this.fps = fps;
    this.sps = Array.from(new Uint8Array(sps));
    this.pps = Array.from(new Uint8Array(pps));
  }

  /** 从 SPS[1..3] 取 profile/compat/level，算 avc1.XXXXXX（对齐 Android codecHexFromSps） */
  codecHex(): string {
    const digits: string = '0123456789ABCDEF';
    const hex = (b: number): string => digits[(b >> 4) & 0xF] + digits[b & 0xF];
    return 'avc1' +
      hex(this.sps.length > 1 ? this.sps[1] : 0x42) +
      hex(this.sps.length > 2 ? this.sps[2] : 0x00) +
      hex(this.sps.length > 3 ? this.sps[3] : 0x1E);
  }

  /** 注入 AAC 音轨参数；必须在 buildInitSegment 之前调用 */
  setAudio(asc: ArrayBuffer, sampleRate: number, channels: number): void {
    this.asc = Array.from(new Uint8Array(asc));
    this.audioRate = sampleRate > 0 ? sampleRate : 16000;
    this.audioChannels = channels > 0 ? channels : 1;
  }

  hasAudio(): boolean { return this.asc.length > 0; }

  /** 构造 avcC：configurationVersion=1, profile/compat/level, lengthSizeMinusOne=3, SPS/PPS */
  private avcC(): number[] {
    const b: ByteWriter = new ByteWriter();
    b.u8(1);
    b.u8(this.sps.length > 1 ? this.sps[1] : 0x42);
    b.u8(this.sps.length > 2 ? this.sps[2] : 0x00);
    b.u8(this.sps.length > 3 ? this.sps[3] : 0x1E);
    b.u8(0xFF);  // 0b11111111: reserved + lengthSizeMinusOne=3
    b.u8(0xE0 | 1);                        // numOfSequenceParameterSets = 1
    b.u16(this.sps.length); b.nums(this.sps);
    b.u8(1);                               // numOfPictureParameterSets = 1（不是长度！）
    b.u16(this.pps.length); b.nums(this.pps);
    return b.toArray();
  }

  /**
   * 标准 unity matrix（9 × 32bit 定点数）。
   * 之前手写时字段顺序错位，会让解析器把 matrix 当成其它字段读。
   */
  private static writeMatrix(b: ByteWriter): void {
    b.u32(0x00010000); b.u32(0); b.u32(0);
    b.u32(0); b.u32(0x00010000); b.u32(0);
    b.u32(0); b.u32(0); b.u32(0x40000000);
  }

  /**
   * mvhd（version 0）：24 字节时间/时长 + rate/volume + reserved + matrix +
   * pre_defined[6] + next_track_ID。
   * 规范总长 100 字节 payload，少写任何一个 u32 都会让后面所有字段错位 ——
   * 之前就是漏了 modification_time，导致 timescale 被读成 0。
   */
  private mvhd(): number[] {
    const b: ByteWriter = new ByteWriter();
    b.u32(0);                      // version + flags
    b.u32(0);                      // creation_time
    b.u32(0);                      // modification_time
    b.u32(this.timescale);         // timescale
    b.u32(this.timescale * LIVE_DURATION_SEC);  // duration：直播给 6h 有限值（AVPlayer 不认 0）
    b.u32(0x00010000);             // rate = 1.0
    b.u16(0x0100);                 // volume = 1.0
    b.u16(0);                      // reserved
    b.u32(0); b.u32(0);            // reserved
    Fmp4Muxer.writeMatrix(b);
    for (let i = 0; i < 6; i++) { b.u32(0); }   // pre_defined
    b.u32(this.asc.length > 0 ? 3 : 2);         // next_track_ID
    return b.toArray();
  }

  /**
   * tkhd（version 0）：规范 payload 84 字节。
   * 关键点：track_ID 之后必须紧跟 reserved(4) + duration(4)；
   * 之前只写了 reserved，后面 layer/matrix/width 全部左移 4 字节，
   * 浏览器读到的 width/height 就是垃圾值。
   */
  private tkhd(trackId: number, isAudio: boolean): number[] {
    const b: ByteWriter = new ByteWriter();
    b.u32(0x000003);                       // flags: enabled | in_movie
    b.u32(0); b.u32(0);                    // creation / modification
    b.u32(trackId);                        // track_ID
    b.u32(0);                              // reserved
    b.u32(this.timescale * LIVE_DURATION_SEC);  // duration：movie timescale 下 6h（视频/音频 tkhd 都用此函数）
    b.u32(0); b.u32(0);                    // reserved
    b.u16(0);                              // layer
    b.u16(0);                              // alternate_group
    b.u16(isAudio ? 0x0100 : 0);           // volume
    b.u16(0);                              // reserved
    Fmp4Muxer.writeMatrix(b);
    b.u32(isAudio ? 0 : ((this.w << 16) >>> 0));   // width  16.16
    b.u32(isAudio ? 0 : ((this.h << 16) >>> 0));   // height 16.16
    return b.toArray();
  }

  /** mdhd（version 0）：timescale 必须与 tfdt/trun 的单位一致 */
  private mdhd(timescale: number): number[] {
    const b: ByteWriter = new ByteWriter();
    b.u32(0); b.u32(0); b.u32(0);
    b.u32(timescale);
    b.u32(timescale * LIVE_DURATION_SEC); // duration：本 track timescale 下 6h（视频 timescale=1000 / 音频=sampleRate）
    b.u16(0x55C4);               // language = und
    b.u16(0);                    // pre_defined
    return b.toArray();
  }

  /**
   * hdlr：version/flags(4) + pre_defined(4) + handler_type(4) + reserved[3](12) + name。
   * 之前漏了 pre_defined，handler_type 落在 pre_defined 位置，
   * 解析器读到的是 0，轨道类型变成未知。
   */
  private hdlr(handler: string): number[] {
    const b: ByteWriter = new ByteWriter();
    b.u32(0);                    // version + flags
    b.u32(0);                    // pre_defined
    b.str(handler === 'vide' ? 'vide' : 'soun');
    for (let i = 0; i < 3; i++) { b.u32(0); }
    b.str(handler === 'vide' ? 'VideoHandler' : 'SoundHandler');
    b.u8(0);
    return b.toArray();
  }

  /** dinf/dref：声明媒体数据与文件同处（self-contained），部分解析器缺这个直接拒绝 */
  private dinf(): number[] {
    const url: ByteWriter = new ByteWriter();
    url.u32(1);                  // version 0 + flags 1 = self-contained
    const dref: ByteWriter = new ByteWriter();
    dref.u32(0); dref.u32(1);
    dref.nums(ByteWriter.box('url ', url.toArray()));
    return ByteWriter.box('dref', dref.toArray());
  }

  /** 空样本表（fragmented MP4 由 moof 描述样本，这里只占位） */
  private emptyStblWithEntry(entryType: string, entry: number[]): number[] {
    const stsd: ByteWriter = new ByteWriter();
    stsd.u32(0); stsd.u32(1);
    stsd.nums(ByteWriter.box(entryType, entry));

    /* 空表也必须是 version/flags(4) + entry_count(4) = 8 字节。
       只写 4 字节会让解析器把后面盒子的字节读成条目数。 */
    const emptyTable: number[] = [0, 0, 0, 0, 0, 0, 0, 0];
    const stbl: ByteWriter = new ByteWriter();
    stbl.nums(ByteWriter.box('stsd', stsd.toArray()));
    stbl.nums(ByteWriter.box('stts', emptyTable));
    stbl.nums(ByteWriter.box('stsc', emptyTable));
    const stsz: ByteWriter = new ByteWriter();
    stsz.u32(0); stsz.u32(0); stsz.u32(0);
    stbl.nums(ByteWriter.box('stsz', stsz.toArray()));
    stbl.nums(ByteWriter.box('stco', emptyTable));
    return stbl.toArray();
  }

  /** init segment：缺 SPS/PPS 返回空 */
  buildInitSegment(): ArrayBuffer {
    if (this.sps.length === 0 || this.pps.length === 0) {
      return new ArrayBuffer(0);
    }
    const w: ByteWriter = new ByteWriter();

    // ftyp
    const ftyp: ByteWriter = new ByteWriter();
    ftyp.str('isom'); ftyp.u32(512);
    ftyp.str('isom'); ftyp.str('iso5'); ftyp.str('avc1'); ftyp.str('mp41');
    w.nums(ByteWriter.box('ftyp', ftyp.toArray()));

    // ---- 视频 trak ----
    // avc1 视觉样本项：6 reserved + 2 data_ref_index + 2 pre_defined
    //   + 2 reserved + 12 pre_defined + 2 width + 2 height + 4/4 resolution
    //   + 4 reserved + 2 frame_count + 32 compressorname + 2 depth + 2 pre_defined
    const avc1: ByteWriter = new ByteWriter();
    for (let i = 0; i < 6; i++) { avc1.u8(0); }        // reserved
    avc1.u16(1);                                       // data_reference_index
    avc1.u16(0); avc1.u16(0);                          // pre_defined / reserved
    for (let i = 0; i < 3; i++) { avc1.u32(0); }       // pre_defined[3]
    avc1.u16(this.w); avc1.u16(this.h);
    avc1.u32(0x00480000); avc1.u32(0x00480000);        // 72dpi
    avc1.u32(0);                                       // reserved
    avc1.u16(1);                                       // frame_count
    for (let i = 0; i < 32; i++) { avc1.u8(0); }       // compressorname
    avc1.u16(0x0018);                                  // depth = 24
    avc1.u16(0xFFFF);                                  // pre_defined = -1
    avc1.nums(ByteWriter.box('avcC', this.avcC()));

    const vmhd: ByteWriter = new ByteWriter();
    vmhd.u32(1);                                       // flags = 1
    vmhd.u16(0); vmhd.u16(0); vmhd.u16(0); vmhd.u16(0);
    const minfV: ByteWriter = new ByteWriter();
    minfV.nums(ByteWriter.box('vmhd', vmhd.toArray()));
    minfV.nums(ByteWriter.box('dinf', this.dinf()));
    minfV.nums(ByteWriter.box('stbl', this.emptyStblWithEntry('avc1', avc1.toArray())));

    const mdiaV: ByteWriter = new ByteWriter();
    mdiaV.nums(ByteWriter.box('mdhd', this.mdhd(this.timescale)));
    mdiaV.nums(ByteWriter.box('hdlr', this.hdlr('vide')));
    mdiaV.nums(ByteWriter.box('minf', minfV.toArray()));

    const trakV: ByteWriter = new ByteWriter();
    trakV.nums(ByteWriter.box('tkhd', this.tkhd(this.trackId, false)));
    trakV.nums(ByteWriter.box('mdia', mdiaV.toArray()));

    const moov: ByteWriter = new ByteWriter();
    moov.nums(ByteWriter.box('mvhd', this.mvhd()));
    moov.nums(ByteWriter.box('trak', trakV.toArray()));
    if (this.asc.length > 0) {
      moov.nums(ByteWriter.box('trak', this.buildAudioTrak().toArray()));
    }
    // mvex 声明 fragment 模式
    // trex payload 固定 24 字节：ver/flags + track_ID + default_sample_description_index
    //   + default_sample_duration + default_sample_size + default_sample_flags
    const trex: ByteWriter = new ByteWriter();
    trex.u32(0); trex.u32(this.trackId); trex.u32(1);
    trex.u32(0); trex.u32(0); trex.u32(0);
    const mvex: ByteWriter = new ByteWriter();
    mvex.nums(ByteWriter.box('trex', trex.toArray()));
    if (this.asc.length > 0) {
      const atrex: ByteWriter = new ByteWriter();
      atrex.u32(0); atrex.u32(this.audioTrackId); atrex.u32(1);
      atrex.u32(1024); atrex.u32(0); atrex.u32(0);
      mvex.nums(ByteWriter.box('trex', atrex.toArray()));
    }
    moov.nums(ByteWriter.box('mvex', mvex.toArray()));

    w.nums(ByteWriter.box('moov', moov.toArray()));
    return w.toArrayBuffer();
  }

  /** ESDS：ES_Descriptor > DecoderConfigDescriptor > DecoderSpecificInfo(ASC) */
  private esds(): number[] {
    const dsi: ByteWriter = new ByteWriter();
    dsi.u8(0x05); dsi.u8(this.asc.length); dsi.nums(this.asc);

    const dcd: ByteWriter = new ByteWriter();
    dcd.u8(0x40);                      // objectTypeIndication = AAC
    dcd.u8(0x15);                      // streamType=5(audio), upStream=0
    dcd.u16(0); dcd.u8(0);             // bufferSizeDB = 0
    dcd.u32(0); dcd.u32(0);            // max / avg bitrate
    dcd.nums(dsi.toArray());

    const sl: ByteWriter = new ByteWriter();
    sl.u8(0x02);

    const es: ByteWriter = new ByteWriter();
    es.u16(0); es.u8(0);                // ES_ID = 0
    es.u8(0x04); es.u8(dcd.length); es.nums(dcd.toArray());
    es.u8(0x06); es.u8(sl.length); es.nums(sl.toArray());

    const out: ByteWriter = new ByteWriter();
    out.u8(0x03); out.u8(es.length); out.nums(es.toArray());
    return out.toArray();
  }

  /** 音频 trak：tkhd + mdhd + hdlr(soun) + minf(smhd/dinf/stbl) */
  private buildAudioTrak(): ByteWriter {
    const mp4a: ByteWriter = new ByteWriter();
    for (let i = 0; i < 6; i++) { mp4a.u8(0); }        // reserved
    mp4a.u16(1);                                       // data_reference_index
    mp4a.u16(0); mp4a.u16(0);                          // version / revision
    mp4a.u32(0);                                       // vendor
    mp4a.u16(this.audioChannels);                      // channelcount
    mp4a.u16(16);                                      // samplesize
    mp4a.u16(0); mp4a.u16(0);                          // pre_defined / reserved
    mp4a.u32((this.audioRate << 16) >>> 0);            // samplerate 16.16
    mp4a.nums(ByteWriter.box('esds', this.esds()));

    const smhd: ByteWriter = new ByteWriter();
    smhd.u16(0); smhd.u16(0); smhd.u32(0);             // balance / reserved
    const minf: ByteWriter = new ByteWriter();
    minf.nums(ByteWriter.box('smhd', smhd.toArray()));
    minf.nums(ByteWriter.box('dinf', this.dinf()));
    minf.nums(ByteWriter.box('stbl', this.emptyStblWithEntry('mp4a', mp4a.toArray())));

    const mdia: ByteWriter = new ByteWriter();
    mdia.nums(ByteWriter.box('mdhd', this.mdhd(this.audioRate)));
    mdia.nums(ByteWriter.box('hdlr', this.hdlr('soun')));
    mdia.nums(ByteWriter.box('minf', minf.toArray()));

    const trak: ByteWriter = new ByteWriter();
    trak.nums(ByteWriter.box('tkhd', this.tkhd(this.audioTrackId, true)));
    trak.nums(ByteWriter.box('mdia', mdia.toArray()));
    return trak;
  }

  /**
   * 一路 AAC AU 封成独立 audio fragment（moof + mdat）。
   * ptsMs 是毫秒，内部换算到音频 track timescale。
   */
  buildAudioSegment(au: ArrayBuffer, ptsMs: number): ArrayBuffer {
    if (this.asc.length === 0 || au.byteLength === 0) {
      return new ArrayBuffer(0);
    }
    const u: Uint8Array = new Uint8Array(au);
    const mdat: ByteWriter = new ByteWriter();
    mdat.nums(Array.from(u));

    const mfhd: ByteWriter = new ByteWriter();
    mfhd.u32(0);                 // version + flags
    mfhd.u32(this.seq++);

    const tfhd: ByteWriter = new ByteWriter();
    // 只能用 default-base-is-moof：MSE 明确禁止 base-data-offset-present（0x01），
    // 置了它 Chrome 会直接 "TFHD base-data-offset not allowed by MSE"。
    tfhd.u32(0x020000);
    tfhd.u32(this.audioTrackId);

    const tfdt: ByteWriter = new ByteWriter();
    tfdt.u32(0);
    tfdt.u32(Math.floor(ptsMs * this.audioRate / 1000) >>> 0);

    const trun: ByteWriter = new ByteWriter();
    // flags: data-offset(0x1) + sample-duration(0x100) + sample-size(0x200)
    //       + sample-flags(0x400)。刻意不含 composition-time-offset(0x800)，
    //       否则解析器会多读 4 字节/样本，整个 trun 失配。
    trun.u32(0x00000701);
    trun.u32(1);                 // sample_count = 1
    const dataOffsetPos: number = trun.length;
    trun.u32(0);
    trun.u32(1024);
    trun.u32(u.length);
    trun.u32(0x02000000);

    const traf: ByteWriter = new ByteWriter();
    traf.nums(ByteWriter.box('tfhd', tfhd.toArray()));
    traf.nums(ByteWriter.box('tfdt', tfdt.toArray()));
    traf.nums(ByteWriter.box('trun', trun.toArray()));
    const moof: ByteWriter = new ByteWriter();
    moof.nums(ByteWriter.box('mfhd', mfhd.toArray()));
    moof.nums(ByteWriter.box('traf', traf.toArray()));

    const trunBytes: number[] = trun.toArray();
    const dataOffset: number = ByteWriter.box('moof', moof.toArray()).length + 8;
    trunBytes[dataOffsetPos] = (dataOffset >>> 24) & 0xFF;
    trunBytes[dataOffsetPos + 1] = (dataOffset >>> 16) & 0xFF;
    trunBytes[dataOffsetPos + 2] = (dataOffset >>> 8) & 0xFF;
    trunBytes[dataOffsetPos + 3] = dataOffset & 0xFF;

    const traf2: ByteWriter = new ByteWriter();
    traf2.nums(ByteWriter.box('tfhd', tfhd.toArray()));
    traf2.nums(ByteWriter.box('tfdt', tfdt.toArray()));
    traf2.nums(ByteWriter.box('trun', trunBytes));
    const moof2: ByteWriter = new ByteWriter();
    moof2.nums(ByteWriter.box('mfhd', mfhd.toArray()));
    moof2.nums(ByteWriter.box('traf', traf2.toArray()));

    const out: ByteWriter = new ByteWriter();
    out.nums(ByteWriter.box('moof', moof2.toArray()));
    out.nums(ByteWriter.box('mdat', mdat.toArray()));
    return out.toArrayBuffer();
  }

  /**
   * media segment：moof + mdat。
   * nalus 为每个 NALU（不含起始码），内部转成 4 字节长度前缀（AVCC）。
   * isKey=true 时置 key frame 标志。
   */
  buildMediaSegment(nalus: ArrayBuffer[], isKey: boolean, ptsMs: number): ArrayBuffer {
    // mdat payload：每个 NALU 前加 4 字节大端长度
    const mdat: ByteWriter = new ByteWriter();
    let payloadBytes: number = 0;
    for (let i = 0; i < nalus.length; i++) {
      const n: Uint8Array = new Uint8Array(nalus[i]);
      mdat.u32(n.length);
      mdat.nums(Array.from(n));
      payloadBytes += 4 + n.length;
    }

    // moof > mfhd
    const mfhd: ByteWriter = new ByteWriter();
    mfhd.u32(0);                 // version + flags
    mfhd.u32(this.seq++);

    // moof > traf > tfhd / tfdt / trun
    const tfhd: ByteWriter = new ByteWriter();
    // 只能用 default-base-is-moof：MSE 明确禁止 base-data-offset-present（0x01），
    // 置了它 Chrome 会直接 "TFHD base-data-offset not allowed by MSE"。
    tfhd.u32(0x020000);  // default-base-is-moof（data_offset 相对 moof 起点）
    tfhd.u32(this.trackId);

    const tfdt: ByteWriter = new ByteWriter();
    tfdt.u32(0); tfdt.u32(ptsMs >= 0 ? ptsMs : 0);

    const trun: ByteWriter = new ByteWriter();
    // flags 必须与实际写入的字段严格一致：data-offset + duration + size + flags。
    // 曾经写成 0xF01（多带 composition-time-offset），但每样本只写 3 个字段，
    // 解析器多读 4 字节直接判定码流非法。
    trun.u32(0x00000701);
    /* 一帧 = 一个样本：把该帧所有 NALU（可能含 SPS/PPS + IDR）合成一个样本。
       样本大小必须是 mdat 里实际写入的字节数（含每个 NALU 的 4 字节长度前缀），
       少了这 4 字节解码器会读到截断帧 → "Failed to prepare video sample"。 */
    trun.u32(1);
    // data_offset 指向 mdat payload（moof 8 + mfhd box + traf box 结构算出来）
    // 这里先占位，构造完再回填
    const dataOffsetPos: number = trun.length;
    trun.u32(0);
    trun.u32(this.fps > 0 ? Math.floor(this.timescale / this.fps) : 33);
    trun.u32(payloadBytes);
    trun.u32(isKey ? 0x02000000 : 0x01010000);  // sample_depends_on: 2=I帧, 1=P帧

    const traf: ByteWriter = new ByteWriter();
    traf.nums(ByteWriter.box('tfhd', tfhd.toArray()));
    traf.nums(ByteWriter.box('tfdt', tfdt.toArray()));
    traf.nums(ByteWriter.box('trun', trun.toArray()));

    const moof: ByteWriter = new ByteWriter();
    moof.nums(ByteWriter.box('mfhd', mfhd.toArray()));
    moof.nums(ByteWriter.box('traf', traf.toArray()));

    // 回填 trun 的 data_offset：moof 总长 + mdat box 头(8)
    const trunBytes: number[] = trun.toArray();
    const moofBox: number[] = ByteWriter.box('moof', moof.toArray());
    const dataOffset: number = moofBox.length + 8;
    trunBytes[dataOffsetPos] = (dataOffset >>> 24) & 0xFF;
    trunBytes[dataOffsetPos + 1] = (dataOffset >>> 16) & 0xFF;
    trunBytes[dataOffsetPos + 2] = (dataOffset >>> 8) & 0xFF;
    trunBytes[dataOffsetPos + 3] = dataOffset & 0xFF;

    // 用回填后的 trun 重构造 moof
    const traf2: ByteWriter = new ByteWriter();
    traf2.nums(ByteWriter.box('tfhd', tfhd.toArray()));
    traf2.nums(ByteWriter.box('tfdt', tfdt.toArray()));
    traf2.nums(ByteWriter.box('trun', trunBytes));
    const moof2: ByteWriter = new ByteWriter();
    moof2.nums(ByteWriter.box('mfhd', mfhd.toArray()));
    moof2.nums(ByteWriter.box('traf', traf2.toArray()));

    const out: ByteWriter = new ByteWriter();
    out.nums(ByteWriter.box('moof', moof2.toArray()));
    out.nums(ByteWriter.box('mdat', mdat.toArray()));
    return out.toArrayBuffer();
  }

  /** Annex-B 起始码（00 00 01 / 00 00 00 01）切分成 NALU 数组 */
  static splitAnnexB(data: ArrayBuffer): ArrayBuffer[] {
    const b: Uint8Array = new Uint8Array(data);
    const out: ArrayBuffer[] = [];
    let start: number = -1;
    for (let i = 0; i < b.length - 2; i++) {
      if (b[i] === 0 && b[i + 1] === 0 && b[i + 2] === 1) {
        if (start >= 0) {
          // 4 字节起始码 00 00 00 01 时，本轮 i 指向第 2 个 0，
          // 切分点要前移一格，否则上一个 NALU 末尾会多带一个 00 ——
          // 对 SPS 来说这就是坏 avcC，MSE SourceBuffer 会直接 fatal。
          const end: number = (i > 0 && b[i - 1] === 0) ? i - 1 : i;
          if (end > start) {
            out.push(b.slice(start, end).buffer as ArrayBuffer);
          }
        }
        start = i + 3;
        i += 2;
      }
    }
    if (start >= 0 && start < b.length) {
      out.push(b.slice(start).buffer as ArrayBuffer);
    }
    return out;
  }
}
