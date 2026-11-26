/**
 * 录像文件时长修补。
 *
 * 背景：直播流 /stream.mp4 的 fMP4 头部（mvhd/tkhd/mdhd）duration 固定写 6 小时，
 * 这是为了让鸿蒙 AVPlayer 接受「duration=0 的永不结束直播流」——见
 * Fmp4Muxer 顶部注释。实时播放没问题，但录像把流原样落盘后，
 * 播放器读文件头就显示 6 小时，与实际录了多久无关。
 *
 * 这里在录像停止、数据全部落盘后，按真实录制秒数就地覆盖这几个 u32 字段：
 *   mvhd.duration = movieTimescale × durationSec
 *   tkhd.duration = movieTimescale × durationSec   （视频/音频轨都改）
 *   mdhd.duration = trackTimescale  × durationSec  （视频=1000，音频=sampleRate）
 * 只改 4 字节，box size 不变，moof/mdat 完全不动，不影响已录内容的可播性。
 */
import { fileIo } from '@kit.CoreFileKit';
import { Log } from '../common/Log';

const TAG: string = 'Mp4DurationPatcher';

/** init segment 通常在文件最前面几 KB，读 256KB 足够覆盖所有 moov box */
const HEAD_BYTES: number = 256 * 1024;

function readU32(u: Uint8Array, off: number): number {
  if (off < 0 || off + 4 > u.length) { return 0; }
  return ((u[off] << 24) >>> 0) | (u[off + 1] << 16) | (u[off + 2] << 8) | u[off + 3];
}

function writeU32Sync(fd: number, off: number, v: number): void {
  const b: Uint8Array = new Uint8Array(4);
  b[0] = (v >>> 24) & 0xFF;
  b[1] = (v >>> 16) & 0xFF;
  b[2] = (v >>> 8) & 0xFF;
  b[3] = v & 0xFF;
  fileIo.writeSync(fd, b.buffer, { offset: off });
}

/** 找 ASCII box type 的所有出现位置；box 起点 = 返回值 - 4 */
function findType(u: Uint8Array, text: string): number[] {
  const out: number[] = [];
  const n: number = text.length;
  for (let i = 0; i + n <= u.length; i++) {
    let hit: boolean = true;
    for (let j = 0; j < n; j++) {
      if (u[i + j] !== text.charCodeAt(j)) { hit = false; break; }
    }
    if (hit) { out.push(i); }
  }
  return out;
}

/**
 * 修补已落盘录像的时长字段。
 * @param path 本地 mp4 缓存文件（必须已写完并关闭写句柄）
 * @param durationSec 真实录制秒数（至少 1）
 * @returns 是否至少成功改写一个 duration 字段
 */
export function patchRecordedDuration(path: string, durationSec: number): boolean {
  if (durationSec <= 0 || path.length === 0) { return false; }
  let file: fileIo.File | null = null;
  try {
    file = fileIo.openSync(path, fileIo.OpenMode.READ_WRITE);
    const fd: number = file.fd;
    const stat: fileIo.Stat = fileIo.statSync(path);
    const len: number = Math.min(stat.size, HEAD_BYTES);
    if (len < 64) { return false; }
    const buf: ArrayBuffer = new ArrayBuffer(len);
    const got: number = fileIo.readSync(fd, buf, { offset: 0, length: len });
    if (got < 64) { return false; }
    const u: Uint8Array = new Uint8Array(buf);

    const clamp = (ts: number): number => {
      const v: number = ts * durationSec;
      return v < 4294967295 ? v : 4294967295;
    };

    /* mvhd：先读它的 timescale（tkhd 的 duration 也用这个 movie timescale） */
    const mvhdHits: number[] = findType(u, 'mvhd');
    let movieTs: number = 0;
    for (let i = 0; i < mvhdHits.length; i++) {
      const start: number = mvhdHits[i] - 4;
      const size: number = readU32(u, start);
      if (start < 0 || size < 100 || size > 200) { continue; }
      const ts: number = readU32(u, start + 8 + 12);
      if (ts > 0 && ts < 198842) { movieTs = ts; break; }
    }
    if (movieTs === 0) { movieTs = 1000; }   // 与 Fmp4Muxer 默认 timescale 一致

    let patched: number = 0;

    /* mvhd.duration 在 payload +16（version/flags, creation, modification, timescale 之后） */
    for (let i = 0; i < mvhdHits.length; i++) {
      const start: number = mvhdHits[i] - 4;
      const size: number = readU32(u, start);
      if (start < 0 || size < 100 || size > 200) { continue; }
      const ts: number = readU32(u, start + 8 + 12);
      if (ts <= 0) { continue; }
      writeU32Sync(fd, start + 8 + 16, clamp(ts));
      patched++;
    }

    /* tkhd.duration 在 payload +20：
       flags(4) + creation(4) + modification(4) + track_ID(4) + reserved(4) */
    const tkhdHits: number[] = findType(u, 'tkhd');
    for (let i = 0; i < tkhdHits.length; i++) {
      const start: number = tkhdHits[i] - 4;
      const size: number = readU32(u, start);
      if (start < 0 || size < 80 || size > 200) { continue; }
      writeU32Sync(fd, start + 8 + 20, clamp(movieTs));
      patched++;
    }

    /* mdhd.duration 在 payload +16，timescale 各轨独立（音频用 sampleRate） */
    const mdhdHits: number[] = findType(u, 'mdhd');
    for (let i = 0; i < mdhdHits.length; i++) {
      const start: number = mdhdHits[i] - 4;
      const size: number = readU32(u, start);
      if (start < 0 || size < 24 || size > 200) { continue; }
      const ts: number = readU32(u, start + 8 + 12);
      if (ts <= 0) { continue; }
      writeU32Sync(fd, start + 8 + 16, clamp(ts));
      patched++;
    }

    /* 写后读回：确认新 duration 真的落盘，而不是只改了内存视图 */
    let headerSec: number = -1;
    try {
      const checkLen: number = Math.min(len, 4096);
      const checkBuf: ArrayBuffer = new ArrayBuffer(checkLen);
      fileIo.readSync(fd, checkBuf, { offset: 0, length: checkLen });
      const cu: Uint8Array = new Uint8Array(checkBuf);
      for (let i = 0; i < mvhdHits.length; i++) {
        const start: number = mvhdHits[i] - 4;
        const size: number = readU32(cu, start);
        if (start < 0 || size < 100 || size > 200) { continue; }
        const ts: number = readU32(cu, start + 8 + 12);
        const du: number = readU32(cu, start + 8 + 16);
        if (ts > 0) { headerSec = Math.round(du / ts); break; }
      }
    } catch (e) {}

    Log.info(TAG, '录像时长修补为 ' + durationSec + ' 秒（' + patched +
      ' 个字段），文件头读回 ' + headerSec + ' 秒');
    return patched > 0;
  } catch (e) {
    Log.warn(TAG, '修补录像时长失败: ' + JSON.stringify(e));
    return false;
  } finally {
    if (file !== null) {
      try { fileIo.closeSync(file.fd); } catch (e) {}
    }
  }
}
