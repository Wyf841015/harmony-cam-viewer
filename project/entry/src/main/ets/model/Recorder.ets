/**
 * 录像：把推流端的 fMP4 长流（/stream.mp4）边收边写本地，结束后存入相册。
 *
 * 为什么不一次性 request：/stream.mp4 永不结束，一次性请求要等流断才返回。
 * 为什么不用 TCPSocket 手写 HTTP：https、重定向、chunked 都得自己处理，
 *   实测在部分机型上连接阶段就失败，用户看到的是「当前地址不支持录像」。
 * 现在用 requestInStream + dataReceive 流式接收，TLS 由系统栈负责，
 * 落盘的就是标准 fragmented mp4，VLC / 手机播放器直接能播。
 */
import { http } from '@kit.NetworkKit';
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { saveToGallery, removeTemp, SaveResult } from './GallerySaver';
import { patchRecordedDuration } from './Mp4DurationPatcher';
import { Log } from '../common/Log';

const TAG: string = 'Recorder';

/** 单段录像体积上限：256MB（2Mbps 约 18 分钟），避免 cacheDir / 相册配额被长录打满 */
const MAX_RECORD_BYTES: number = 256 * 1024 * 1024;
/** 单段录像时长上限：30 分钟，低码率下也防止无限录 */
const MAX_RECORD_MS: number = 30 * 60 * 1000;

/** 开始录像的结果 */
export interface RecStart {
  ok: boolean;
  reason: string;
}

/** 返回 \r\n\r\n 首次出现的位置，找不到返回 -1（兜底：有的实现会把响应头一并给出） */
function headerEnd(buf: ArrayBuffer): number {
  const u: Uint8Array = new Uint8Array(buf);
  for (let i: number = 0; i + 3 < u.length; i++) {
    if (u[i] === 13 && u[i + 1] === 10 && u[i + 2] === 13 && u[i + 3] === 10) {
      return i;
    }
  }
  return -1;
}

function mergeBuf(a: ArrayBuffer, b: ArrayBuffer): ArrayBuffer {
  const out: Uint8Array = new Uint8Array(a.byteLength + b.byteLength);
  out.set(new Uint8Array(a), 0);
  out.set(new Uint8Array(b), a.byteLength);
  return out.buffer;
}

/** 首个数据块像不像 mp4（含 ftyp/styp/moof/mdat）—— 用来识别「返回的是错误页」 */
function looksLikeMp4(u: Uint8Array): boolean {
  const text: string = String.fromCharCode(u[0], u[1], u[2], u[3]);
  if (text.startsWith('<') || text.startsWith('{') || text.startsWith('H')) {
    return false;
  }
  return true;
}

export class Recorder {
  private req: http.HttpRequest | null = null;
  private fd: number = -1;
  private cachePath: string = '';
  private ctx: common.Context | null = null;
  private bytes: number = 0;
  /** 首块数据到达时刻，用于把落盘文件的 fMP4 头部时长改成真实录像时长 */
  private startedAtMs: number = 0;
  private active: boolean = false;
  private saving: boolean = false;
  private firstChunk: boolean = false;
  private headerDone: boolean = false;
  private headBuf: ArrayBuffer = new ArrayBuffer(0);
  private failReason: string = '';
  private firstResolve: ((v: boolean) => void) | null = null;
  /* 异步落盘队列：dataReceive 里同步 writeSync 会把主线程按帧切片卡住
     （录 100MB 视频时 UI 明显掉帧）。改成先入队，再串行异步写。 */
  private pending: ArrayBuffer[] = [];
  private pendingBytes: number = 0;
  private writing: boolean = false;
  /** 中断提示只发一次（主动关流和请求 catch 都会走到同一处） */
  private notified: boolean = false;
  /** 流被远端/系统中断时的通知（用户主动停止不会触发） */
  onAbort: (reason: string) => void = () => {};

  isRecording(): boolean {
    return this.active;
  }

  isSaving(): boolean {
    return this.saving;
  }

  /** 开始录像。拿到第一块数据才算成功 */
  async start(ctx: common.Context, base: string, cookie: string): Promise<RecStart> {
    if (this.active) {
      return { ok: false, reason: '已经在录像中' };
    }
    if (base.length === 0) {
      return { ok: false, reason: '没有服务器地址' };
    }
    let url: string = base;
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    url += '/stream.mp4';

    this.ctx = ctx;
    this.bytes = 0;
    this.startedAtMs = 0;
    this.firstChunk = false;
    this.headerDone = false;
    this.headBuf = new ArrayBuffer(0);
    this.failReason = '';
    this.pending = [];
    this.pendingBytes = 0;
    this.writing = false;
    this.notified = false;

    this.cachePath = ctx.cacheDir + '/camstream_rec_' + Date.now() + '.mp4';
    try {
      this.fd = fileIo.openSync(this.cachePath,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC).fd;
    } catch (e) {
      Log.warn(TAG, '创建临时文件失败: ' + JSON.stringify(e));
      return { ok: false, reason: '本地缓存不可写' };
    }

    const req: http.HttpRequest = http.createHttp();
    this.req = req;
    this.active = true;

    req.on('dataReceive', (chunk: ArrayBuffer) => {
      this.onData(chunk);
    });

    const header: Record<string, string> = { 'Accept': '*/*' };
    if (cookie.length > 0) {
      header['Cookie'] = cookie;
    }
    const opt: http.HttpRequestOptions = {
      method: http.RequestMethod.GET,
      header: header,
      expectDataType: http.HttpDataType.ARRAY_BUFFER,
      connectTimeout: 8000,
      readTimeout: 0,                 // 0 = 不限，视频流是长连接
      maxLimit: MAX_RECORD_BYTES + 8 * 1024 * 1024,  // 留 8MB 余量，由本层先主动收尾并保存
      usingCache: false
    };

    req.requestInStream(url, opt).then((code: number) => {
      if (code !== 200) {
        this.failReason = '对端返回 HTTP ' + code;
        Log.warn(TAG, this.failReason);
      }
    }).catch((e: Object) => {
      const reason: string = this.describe(e);
      this.failReason = reason;
      Log.warn(TAG, '录像请求中断: ' + reason);
      /* 用户按停止时 active 已被置 false，这种收尾不算异常 */
      if (this.active && this.bytes > 0 && !this.notified) {
        this.notified = true;
        this.onAbort(reason);
      }
    });

    const got: boolean = await this.waitFirst(4500);
    if (!got) {
      const reason: string = this.failReason.length > 0
        ? this.failReason
        : '对端没有输出视频流（非 H.264 模式无法录像）';
      this.cleanup();
      return { ok: false, reason: reason };
    }
    /* URL 可能带 ?token= 凭据，日志只记路径，避免 token 落盘 */
    const safeUrl: string = url.split('?')[0];
    Log.info(TAG, '开始录像 -> ' + safeUrl);
    return { ok: true, reason: '' };
  }

  /** 等第一块数据，超时返回 false */
  private waitFirst(ms: number): Promise<boolean> {
    return new Promise<boolean>((resolve: (v: boolean) => void) => {
      if (this.firstChunk) {
        resolve(true);
        return;
      }
      this.firstResolve = resolve;
      setTimeout(() => {
        const r = this.firstResolve;
        this.firstResolve = null;
        if (r !== null) { r(false); }
      }, ms);
    });
  }

  private onData(buf: ArrayBuffer): void {
    if (!this.active || this.fd < 0) {
      return;
    }
    let payload: ArrayBuffer = buf;
    if (!this.headerDone) {
      /* 正常情况 dataReceive 只给 body；但个别实现会把响应头一起给，
         这里做一次剥离，避免 mp4 文件头混进 "HTTP/1.1 200" 字样 */
      const merged: ArrayBuffer = mergeBuf(this.headBuf, buf);
      const head: Uint8Array = new Uint8Array(merged);
      const looksHeader: boolean = head.length >= 5 && head[0] === 72 && head[1] === 84 &&
        head[2] === 84 && head[3] === 80 && head[4] === 47;   // "HTTP/"
      if (looksHeader) {
        const idx: number = headerEnd(merged);
        if (idx < 0) {
          this.headBuf = merged;
          if (merged.byteLength > 64 * 1024) {
            this.failReason = '对端返回内容异常';
          }
          return;
        }
        payload = merged.slice(idx + 4);
      } else {
        payload = merged;
      }
      this.headerDone = true;
      if (payload.byteLength > 0 && !looksLikeMp4(new Uint8Array(payload))) {
        this.failReason = '对端返回的不是视频流（可能被要求先登录）';
        Log.warn(TAG, this.failReason);
      }
    }
    if (payload.byteLength > 0) {
      this.enqueue(payload);
    }
    if (!this.firstChunk && this.bytes > 0) {
      this.firstChunk = true;
      this.startedAtMs = Date.now();
      const r = this.firstResolve;
      this.firstResolve = null;
      if (r !== null) { r(true); }
    }
  }

  /** 入队并触发异步落盘 */
  private enqueue(buf: ArrayBuffer): void {
    this.pending.push(buf);
    this.pendingBytes += buf.byteLength;
    this.bytes += buf.byteLength;
    /* 主动收尾而不是等系统报 2300063 后卡住：到上限立即断流，
       上层 onAbort 会自动保存已录部分，避免用户以为还在录。 */
    if (this.bytes >= MAX_RECORD_BYTES) {
      this.abortWith('达到单段录像上限（256MB）');
      return;
    }
    if (this.startedAtMs > 0 && Date.now() - this.startedAtMs >= MAX_RECORD_MS) {
      this.abortWith('达到单段录像时长上限（30 分钟）');
      return;
    }
    /* 落盘明显跟不上网络时不能无限吃内存：停掉收流，但保留 active，
       让用户点「停止录像」时仍能把已录部分存进相册 */
    if (this.pendingBytes > 32 * 1024 * 1024) {
      this.abortWith('本地写入太慢，录像已中断');
      return;
    }
    this.pumpWrite();
  }

  /** 一次性中断：只提示一次，保留已落盘内容供 stop() 保存 */
  private abortWith(reason: string): void {
    if (this.failReason.length > 0) { return; }
    this.failReason = reason;
    Log.warn(TAG, reason);
    this.closeStream();
    if (!this.notified) {
      this.notified = true;
      this.onAbort(reason);
    }
  }

  /** 串行异步写；同一时刻只有一个 write 在飞，保证 mp4 分片顺序正确 */
  private pumpWrite(): void {
    if (this.writing) { return; }
    const fd: number = this.fd;
    if (fd < 0) { this.pending = []; this.pendingBytes = 0; return; }
    const buf: ArrayBuffer | undefined = this.pending.shift();
    if (buf === undefined) { return; }
    this.pendingBytes -= buf.byteLength;
    if (this.pendingBytes < 0) { this.pendingBytes = 0; }
    this.writing = true;
    fileIo.write(fd, buf).then(() => {
      this.writing = false;
      this.pumpWrite();
    }).catch((e: Object) => {
      this.writing = false;
      Log.warn(TAG, '写盘失败: ' + JSON.stringify(e));
      this.pending = [];
      this.pendingBytes = 0;
    });
  }

  /** 等队列写完（停止录像时调用，超时 2 秒兜底） */
  private flushPending(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      let waited: number = 0;
      const tick = () => {
        if (!this.writing && this.pending.length === 0) { resolve(); return; }
        waited += 20;
        if (waited >= 2000) { resolve(); return; }
        setTimeout(tick, 20);
      };
      tick();
    });
  }

  /** 停止录像并存入相册 */
  async stop(): Promise<SaveResult> {
    if (!this.active) {
      return { ok: false, reason: '当前没有在录像' };
    }
    if (this.saving) {
      return { ok: false, reason: '正在保存上一段录像' };
    }
    this.active = false;
    this.saving = true;
    this.closeStream();
    await this.flushPending();   // 队列里的最后几块必须先落盘，否则 mp4 尾部缺失
    this.closeFile();

    const ctx: common.Context | null = this.ctx;
    const cache: string = this.cachePath;
    const size: number = this.bytes;
    /* fMP4 直播流头部 duration 固定 6h（AVPlayer 兼容需要），录像落盘后
       必须按真实录制时长改写，否则相册里任何长度的录像都显示 6 小时。 */
    if (cache.length > 0 && this.startedAtMs > 0) {
      const sec: number = Math.max(1, Math.round((Date.now() - this.startedAtMs) / 1000));
      patchRecordedDuration(cache, sec);
    }
    this.bytes = 0;
    this.startedAtMs = 0;
    this.cachePath = '';

    if (ctx === null || cache.length === 0) {
      this.saving = false;
      return { ok: false, reason: '录像上下文已丢失' };
    }
    if (size < 4096) {
      removeTemp(cache);
      this.saving = false;
      return { ok: false, reason: this.failReason.length > 0 ? this.failReason : '没有收到视频数据' };
    }
    const saved: SaveResult = await saveToGallery(ctx, cache, true);
    removeTemp(cache);
    this.saving = false;
    if (saved.ok) {
      Log.info(TAG, '录像已保存（' + size + ' 字节）');
    } else {
      Log.warn(TAG, '录像保存失败: ' + saved.reason);
    }
    return saved;
  }

  private describe(e: Object): string {
    const be = e as BusinessError;
    const code: number = be?.code ?? 0;
    if (code === 2300007) { return '连不上这台设备'; }
    if (code === 2300028) { return '连接超时'; }
    if (code === 2300052) { return '对端没有返回数据'; }
    if (code === 2300063) { return '超过单次录像大小上限'; }
    /* 2300023：系统 / 对端在传流过程中中断了连接（实测 20~60 秒偶发一次） */
    if (code === 2300023) { return '视频流被中断'; }
    if (code === 2300997) { return '系统禁止明文 HTTP（需要 https 地址）'; }
    const msg: string = be?.message ?? '';
    return msg.length > 0 ? msg : ('错误 code=' + code);
  }

  private closeStream(): void {
    const req: http.HttpRequest | null = this.req;
    this.req = null;
    if (req === null) { return; }
    try {
      req.off('dataReceive');
    } catch (e) {}
    try {
      req.destroy();
    } catch (e) {}
  }

  private closeFile(): void {
    if (this.fd >= 0) {
      try {
        fileIo.closeSync(this.fd);
      } catch (e) {}
      this.fd = -1;
    }
  }

  private cleanup(): void {
    this.active = false;
    this.closeStream();
    this.pending = [];
    this.pendingBytes = 0;
    this.writing = false;
    this.closeFile();
    removeTemp(this.cachePath);
    this.cachePath = '';
  }

  destroy(): void {
    /* 正在保存时绝不能删临时文件，否则用户白录 */
    if (this.saving) { return; }
    this.cleanup();
  }
}
