/**
 * RTSP-over-HTTP 隧道（RFC 2326 §10.12）—— 从安卓 reference-android/RtspTunnel.kt 移植。
 *
 * 客户端开两条 HTTP 连接，用 x-sessioncookie（sid）配对：
 *   GET  /rtsp  → 先回 HTTP 200 头（headBytes 由 MjpegServer 构造），此后不再有 HTTP
 *                 分帧，裸字节就是 RTSP 响应流（长连接）。
 *   POST /rtsp  → body 是裸 RTSP 请求（可 base64），原样写进内部上游 127.0.0.1:8554。
 *
 * 本层只做字节搬运：认证 / SDP / RTP / 省电联动全部复用 RtspServer，绝不重新实现 RTSP。
 * GET 与 POST 谁先到都能工作：先建占位 Tunnel，等待另一侧配对。
 *
 * 严格模式约束：显式接口 + as，禁 any / @ts-ignore / 裸对象字面量。
 * 所有写 GET 的字节（含 200 头）都走每条隧道一条的 Promise 串行链，禁止并发 send。
 */
import { socket } from '@kit.NetworkKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { Log } from '../common/Log';
import { NetConst } from '../common/Constants';

const TAG: string = 'RtspTunnel';

const UPSTREAM_HOST: string = '127.0.0.1';
/** 上游连接超时，与安卓蓝本一致 4s */
const CONNECT_TIMEOUT_MS: number = 4000;
/** 活跃隧道上限，防伪造 sid 的 GET 打爆 fd / 上游连接 */
const MAX_TUNNELS: number = 16;
/** 空闲超时：POST 注入或上游吐数据都刷新；外网 NAT 断线不给 FIN 时靠它兜底 */
const TUNNEL_IDLE_MS: number = 90000;
/** 空闲巡检周期 */
const SWEEP_INTERVAL_MS: number = 30000;
/** POST 早于 GET 时最多缓存的请求数，防占位隧道无限吃内存 */
const MAX_PENDING_POSTS: number = 64;
/** 单次 POST body 上限：RTSP 请求（含 SDP）通常 < 4KB，超限直接拒绝防内存放大 */
const MAX_POST_BODY_BYTES: number = 64 * 1024;
/** 单次 send 上限，沿用 HTTP 层的分片常量 */
const CHUNK: number = NetConst.CHUNK;

/** 单条隧道发往 GET 的未排空写次数上限（对端死亡但 send 不报错时防积压） */
const MAX_CLIENT_PENDING_WRITES: number = 32;
/** 单条隧道写上游的未排空写次数上限（死上游时防 Promise 链积压） */
const MAX_UPSTREAM_PENDING_WRITES: number = 32;

/** sid 只允许 1~64 位字母数字与 _ - */
const SID_RE: RegExp = /^[A-Za-z0-9_-]{1,64}$/;
const B64_CHARS: string = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

/** 对外统计形状：{ clients: number }（显式接口，不用裸对象字面量） */
export interface TunnelStats {
  clients: number;
}

/** 一条隧道：GET 响应通道 + 到 8554 的上游 TCP */
interface Tunnel {
  sid: string;
  /** GET 长连接；POST 先到时为 null（占位隧道） */
  client: socket.TCPSocketConnection | null;
  /** 内部上游 TCP；GET 到达时才建 */
  upstream: socket.TCPSocket | null;
  upstreamConnecting: boolean;
  /** 写 GET 的串行 Promise 链：200 头与上游字节必须按序，禁止并发 send */
  sendChain: Promise<void>;
  /** 发往 GET 的未排空写次数（超过上限说明对端死亡或严重拥塞） */
  clientPending: number;
  /** 写上游的串行 Promise 链：多条 POST 不能并发写 */
  upstreamChain: Promise<void>;
  /** 发往上游的未排空写次数 */
  upstreamPending: number;
  /** POST 早于 GET（或上游仍在连接）时缓存，连上后冲刷 */
  pendingPosts: ArrayBuffer[];
  lastActivityMs: number;
  closed: boolean;
  /** 连接兜底 timer id，-1 表示无；close 时必须清掉 */
  connectGuard: number;
}

function validSid(sid: string): boolean {
  return SID_RE.test(sid);
}

/**
 * 纯 TS base64 解码（字节进 → 字节出，不经过字符串往返，禁 any）。
 * 严格校验字符集 / 填充 / 长度；任一不合法返回 null，调用方按原始字节转发。
 */
function decodeBase64Bytes(src: ArrayBuffer): ArrayBuffer | null {
  const bytes: Uint8Array = new Uint8Array(src);
  let clean: string = '';
  for (let i = 0; i < bytes.length; i++) {
    const c: number = bytes[i];
    // 忽略 base64 里常见的空白（CR/LF/空格/TAB）
    if (c === 13 || c === 10 || c === 32 || c === 9) { continue; }
    if (c > 127) { return null; }
    const ch: string = String.fromCharCode(c);
    if (c === 61) { // '=' 填充只允许出现在末尾，下面统一校验
      clean += '=';
      continue;
    }
    if (B64_CHARS.indexOf(ch) < 0) { return null; }
    clean += ch;
  }
  if (clean.length === 0 || clean.length % 4 !== 0) { return null; }
  let pad: number = 0;
  if (clean.charAt(clean.length - 1) === '=') {
    pad = 1;
    if (clean.length >= 2 && clean.charAt(clean.length - 2) === '=') { pad = 2; }
  }
  for (let i = 0; i < clean.length - pad; i++) {
    if (clean.charAt(i) === '=') { return null; }
  }
  const outLen: number = clean.length / 4 * 3 - pad;
  if (outLen <= 0) { return null; }
  const out: Uint8Array = new Uint8Array(outLen);
  let o: number = 0;
  for (let i = 0; i < clean.length; i += 4) {
    const a: number = B64_CHARS.indexOf(clean.charAt(i));
    const b: number = B64_CHARS.indexOf(clean.charAt(i + 1));
    const cch: string = clean.charAt(i + 2);
    const dch: string = clean.charAt(i + 3);
    const c: number = cch === '=' ? 0 : B64_CHARS.indexOf(cch);
    const d: number = dch === '=' ? 0 : B64_CHARS.indexOf(dch);
    if (a < 0 || b < 0 || c < 0 || d < 0) { return null; }
    const n: number = (a << 18) | (b << 12) | (c << 6) | d;
    if (o < outLen) { out[o++] = (n >>> 16) & 0xFF; }
    if (o < outLen) { out[o++] = (n >>> 8) & 0xFF; }
    if (o < outLen) { out[o++] = n & 0xFF; }
  }
  return out.buffer as ArrayBuffer;
}

export class RtspTunnel {
  /** sid → Tunnel；占位隧道也占名额，计数即活跃隧道数 */
  private tunnels: Map<string, Tunnel> = new Map<string, Tunnel>();
  /** 全局空闲巡检 timer id，-1 表示未启动 */
  private sweepTimer: number = -1;

  /** 隧道关闭回调：让上层清理按 sid 记录的真实观看者 IP（close 事件不可靠时兜底） */
  onTunnelClosed: ((sid: string) => void) | null = null;

  constructor() { }

  // ───────────────────── GET：接管响应通道 ─────────────────────

  /**
   * 处理 GET /rtsp：先把 headBytes（HTTP 200 头）放进串行链首位，再把上游
   * 8554 吐出的字节持续裸写回 client。本函数立即返回，后续走事件回调。
   * client 的 'close'/'error' 会关掉整条隧道（含上游）。
   */
  acceptGet(client: socket.TCPSocketConnection, sid: string, headBytes: ArrayBuffer): boolean {
    if (!validSid(sid)) {
      Log.warn(TAG, 'GET sid 非法，拒绝: ' + sid.substring(0, 16));
      client.close().catch(() => { });
      return false;
    }
    let found: Tunnel | undefined = this.tunnels.get(sid);
    if (found !== undefined && found.closed) {
      this.tunnels.delete(sid);
      found = undefined;
    }
    let tunnel: Tunnel;
    if (found === undefined) {
      if (this.tunnels.size >= MAX_TUNNELS) {
        Log.warn(TAG, '隧道数已达上限 ' + MAX_TUNNELS + '，拒绝 GET ' + sid.substring(0, 8));
        client.close().catch(() => { });
        return false;
      }
      tunnel = this.newTunnel(sid);
      this.tunnels.set(sid, tunnel);
      this.ensureSweep();
    } else {
      tunnel = found;
    }

    // 重复 GET：旧响应通道必须让位，否则两个 close 回调会互相误伤
    const previous: socket.TCPSocketConnection | null = tunnel.client;
    if (previous !== null && previous !== client) {
      tunnel.client = null;
      previous.close().catch(() => { });
    }
    tunnel.client = client;
    this.touch(tunnel);

    // 200 头第一个入链：保证它一定排在上游任何字节之前
    this.enqueueToClient(tunnel, headBytes);

    client.on('close', () => {
      // 按实例身份判定，旧 GET 的迟到 close 不能关掉新 GET 的隧道
      if (tunnel.client === client) { this.closeTunnel(tunnel); }
    });
    client.on('error', () => {
      if (tunnel.client === client) { this.closeTunnel(tunnel); }
    });

    // GET 到达才建上游；POST 先到的请求会在连上后统一冲刷
    this.connectUpstream(tunnel);
    return true;
  }

  // ───────────────────── POST：注入请求 ─────────────────────

  /**
   * 处理 POST /rtsp：body 写上游 8554。POST 可先于 GET 到达，此时建占位隧道
   * 并缓存 body。返回 true 表示该 sid 的会话已存在/已建立并被接受。
   */
  acceptPost(sid: string, body: ArrayBuffer, isBase64: boolean): boolean {
    if (!validSid(sid)) {
      Log.warn(TAG, 'POST sid 非法，拒绝: ' + sid.substring(0, 16));
      return false;
    }
    if (body.byteLength > MAX_POST_BODY_BYTES) {
      Log.warn(TAG, 'POST body 超过 ' + MAX_POST_BODY_BYTES + ' 字节，拒绝');
      return false;
    }
    let found: Tunnel | undefined = this.tunnels.get(sid);
    if (found !== undefined && found.closed) {
      this.tunnels.delete(sid);
      found = undefined;
    }
    let tunnel: Tunnel;
    if (found === undefined) {
      if (this.tunnels.size >= MAX_TUNNELS) {
        Log.warn(TAG, '隧道数已达上限 ' + MAX_TUNNELS + '，拒绝 POST ' + sid.substring(0, 8));
        return false;
      }
      tunnel = this.newTunnel(sid);
      this.tunnels.set(sid, tunnel);
      this.ensureSweep();
    } else {
      tunnel = found;
    }
    this.touch(tunnel);

    let data: ArrayBuffer = body;
    if (isBase64) {
      const decoded: ArrayBuffer | null = decodeBase64Bytes(body);
      // 解不开就按原始字节转发，真正的协议校验在 8554 那边
      if (decoded !== null) { data = decoded; }
    }

    if (tunnel.upstream === null || tunnel.upstreamConnecting) {
      if (tunnel.pendingPosts.length < MAX_PENDING_POSTS) { tunnel.pendingPosts.push(data); }
      return true;
    }
    this.enqueueToUpstream(tunnel, data);
    return true;
  }

  /**
   * T1：服务端生成隧道 sid（32 位十六进制，对齐安卓 `UUID.randomUUID()` 去横线）。
   *
   * 为什么不让客户端 `x-sessioncookie` 当键：同名 sid 会直接覆盖旧隧道，攻击者
   * 猜到 cookie 就能顶掉别人的会话。对齐安卓服务端行为——**服务端分配、GET 响应
   * 头下发**，客户端（live555/VLC/安卓 TunnelRtspClient）读响应头拿到 sid 后用于
   * 后续 POST。live555 的 RTSP-over-HTTP 就是这么定义的。
   *
   * 威胁模型：sid 只需「不可猜」，不需要密码学强度——能打到 8080 的请求已经过
   * Cookie 鉴权，此处防的是「同权限用户互相顶掉会话」。
   */
  newSessionId(): string {
    const b: Uint8Array = cryptoFramework.createRandom().generateRandomSync(16).data;
    let s: string = '';
    for (let i = 0; i < b.length; i++) {
      s += (b[i] >>> 4).toString(16) + (b[i] & 0x0F).toString(16);
    }
    return s;
  }

  /** 该 sid 是否有活跃隧道（GET/POST 任一已占位） */
  hasSession(sid: string): boolean {
    if (!validSid(sid)) { return false; }
    const tunnel: Tunnel | undefined = this.tunnels.get(sid);
    return tunnel !== undefined && !tunnel.closed;
  }

  /** 活跃隧道数，供 /api/state 的 tunnelClients 使用 */
  stats(): TunnelStats {
    const s: TunnelStats = { clients: this.tunnels.size } as TunnelStats;
    return s;
  }

  /** 关闭全部隧道（含所有 client / upstream / 每隧道 timer）并停巡检 */
  shutdown(): void {
    const all: Tunnel[] = [];
    this.tunnels.forEach((t: Tunnel) => { all.push(t); });
    for (let i = 0; i < all.length; i++) { this.closeTunnel(all[i]); }
    if (this.sweepTimer >= 0) {
      clearInterval(this.sweepTimer);
      this.sweepTimer = -1;
    }
  }

  // ───────────────────── 内部实现 ─────────────────────

  private newTunnel(sid: string): Tunnel {
    const t: Tunnel = {
      sid: sid,
      client: null,
      upstream: null,
      upstreamConnecting: false,
      sendChain: Promise.resolve(),
      clientPending: 0,
      upstreamChain: Promise.resolve(),
      upstreamPending: 0,
      pendingPosts: [],
      lastActivityMs: Date.now(),
      closed: false,
      connectGuard: -1
    } as Tunnel;
    return t;
  }

  private touch(t: Tunnel): void {
    t.lastActivityMs = Date.now();
  }

  /** 内部 TCP 客户端连 127.0.0.1:8554，4s 超时；不重新实现 RTSP */
  private connectUpstream(t: Tunnel): void {
    if (t.closed || t.upstream !== null || t.upstreamConnecting) { return; }
    t.upstreamConnecting = true;
    const up: socket.TCPSocket = socket.constructTCPSocketInstance();
    t.upstream = up;

    // 上游有数据 = 隧道活着：刷新空闲计时，并沿串行链写回 GET
    up.on('message', (value: socket.SocketMessageInfo) => {
      if (t.closed || typeof value.message === 'string' ||
        value.message === null || value.message === undefined) { return; }
      const msg: ArrayBuffer = value.message as ArrayBuffer;
      if (msg.byteLength === 0) { return; }
      this.touch(t);
      this.enqueueToClient(t, msg);
    });
    up.on('close', () => { this.closeTunnel(t); });
    up.on('error', () => { this.closeTunnel(t); });

    // connect() 自带 timeout，这里再加一道兜底 timer，保证异常时也能清理
    t.connectGuard = setTimeout(() => {
      t.connectGuard = -1;
      if (!t.closed && t.upstreamConnecting) {
        Log.warn(TAG, '上游连接超时，关闭隧道 ' + t.sid.substring(0, 8));
        this.closeTunnel(t);
      }
    }, CONNECT_TIMEOUT_MS + 1000);

    up.connect({
      address: { address: UPSTREAM_HOST, port: NetConst.RTSP_PORT } as socket.NetAddress,
      timeout: CONNECT_TIMEOUT_MS
    }).then(() => {
      if (t.connectGuard >= 0) { clearTimeout(t.connectGuard); t.connectGuard = -1; }
      t.upstreamConnecting = false;
      if (t.closed) { up.close().catch(() => { }); return; }
      // 冲刷 POST 先到 / 连接中缓存的请求，顺序与到达顺序一致
      const pending: ArrayBuffer[] = t.pendingPosts;
      t.pendingPosts = [];
      for (let i = 0; i < pending.length; i++) { this.enqueueToUpstream(t, pending[i]); }
    }).catch(() => {
      if (t.connectGuard >= 0) { clearTimeout(t.connectGuard); t.connectGuard = -1; }
      t.upstreamConnecting = false;
      Log.warn(TAG, '连不上本地 8554（RTSP 服务可能未启动），关闭隧道 ' + t.sid.substring(0, 8));
      this.closeTunnel(t);
    });
  }

  /**
   * 写 GET 通道：每条隧道独立 Promise 链，200 头与上游字节绝不并发 send。
   * 大包按 CHUNK 切片，每片复制成独立的 ArrayBuffer（不能用 subarray().buffer，
   * 那是整段底层缓冲，会导致重复发送）。
   */
  private enqueueToClient(t: Tunnel, data: ArrayBuffer): void {
    if (t.closed || data.byteLength === 0 || t.client === null) { return; }
    const client: socket.TCPSocketConnection = t.client;
    t.clientPending++;
    if (t.clientPending > MAX_CLIENT_PENDING_WRITES) {
      Log.warn(TAG, 'GET 通道积压 ' + t.clientPending + ' 次写，关闭隧道 ' + t.sid.substring(0, 8));
      this.closeTunnel(t);
      return;
    }
    t.sendChain = t.sendChain
      .then(() => this.writeChunksToClient(client, data))
      .then(() => { t.clientPending--; })
      .catch(() => {
        t.clientPending--;
        /* 写 GET 失败说明对端已死：必须主动关隧道。否则上游持续吐流会不断
           touch() 刷新空闲计时，sendChain 无限积压吃内存且隧道永不回收。 */
        this.closeTunnel(t);
      });
  }

  private writeChunksToClient(client: socket.TCPSocketConnection, buf: ArrayBuffer): Promise<void> {
    const view: Uint8Array = new Uint8Array(buf);
    let off: number = 0;
    const step = (): Promise<void> => {
      if (off >= view.byteLength) { return Promise.resolve(); }
      const end: number = Math.min(off + CHUNK, view.byteLength);
      const chunk: Uint8Array = new Uint8Array(end - off);
      chunk.set(view.subarray(off, end));
      off = end;
      return client.send({ data: chunk.buffer as ArrayBuffer }).then(() => step());
    };
    return step();
  }

  /** 写上游同样串行，避免多条 POST 的字节交错；失败或积压超限时关隧道 */
  private enqueueToUpstream(t: Tunnel, data: ArrayBuffer): void {
    if (t.closed || data.byteLength === 0 || t.upstream === null) { return; }
    const up: socket.TCPSocket = t.upstream;
    t.upstreamPending++;
    if (t.upstreamPending > MAX_UPSTREAM_PENDING_WRITES) {
      Log.warn(TAG, '上游通道积压 ' + t.upstreamPending + ' 次写，关闭隧道 ' + t.sid.substring(0, 8));
      this.closeTunnel(t);
      return;
    }
    t.upstreamChain = t.upstreamChain
      .then(() => this.writeChunksToUpstream(up, data))
      .then(() => { t.upstreamPending--; })
      .catch(() => {
        t.upstreamPending--;
        this.closeTunnel(t);
      });
  }

  private writeChunksToUpstream(up: socket.TCPSocket, buf: ArrayBuffer): Promise<void> {
    const view: Uint8Array = new Uint8Array(buf);
    let off: number = 0;
    const step = (): Promise<void> => {
      if (off >= view.byteLength) { return Promise.resolve(); }
      const end: number = Math.min(off + CHUNK, view.byteLength);
      const chunk: Uint8Array = new Uint8Array(end - off);
      chunk.set(view.subarray(off, end));
      off = end;
      return up.send({ data: chunk.buffer as ArrayBuffer }).then(() => step());
    };
    return step();
  }

  /**
   * 关隧道：任一侧断开都走这里 —— 关上游 + 关 GET + 从表移除（计数递减）+
   * 清掉该隧道的 timer。按实例身份删除，绝不误伤同 sid 的新隧道。
   */
  private closeTunnel(t: Tunnel): void {
    if (t.closed) { return; }
    t.closed = true;
    if (this.tunnels.get(t.sid) === t) { this.tunnels.delete(t.sid); }
    if (t.connectGuard >= 0) { clearTimeout(t.connectGuard); t.connectGuard = -1; }

    const up: socket.TCPSocket | null = t.upstream;
    t.upstream = null;
    if (up !== null) { up.close().catch(() => { }); }

    const client: socket.TCPSocketConnection | null = t.client;
    t.client = null;
    if (client !== null) { client.close().catch(() => { }); }

    t.pendingPosts = [];
    Log.info(TAG, '隧道已关闭 ' + t.sid.substring(0, 8) + '，剩余 ' + this.tunnels.size);
    if (this.onTunnelClosed !== null) {
      try { this.onTunnelClosed(t.sid); } catch (e) { Log.warn(TAG, 'tunnel closed hook failed'); }
    }
  }

  /** 巡检 timer 延迟到首条隧道时启动，随对象存活，shutdown 时统一清掉 */
  private ensureSweep(): void {
    if (this.sweepTimer >= 0) { return; }
    this.sweepTimer = setInterval(() => { this.sweepIdle(); }, SWEEP_INTERVAL_MS);
  }

  private sweepIdle(): void {
    const now: number = Date.now();
    const dead: Tunnel[] = [];
    this.tunnels.forEach((t: Tunnel) => {
      if (!t.closed && now - t.lastActivityMs > TUNNEL_IDLE_MS) { dead.push(t); }
    });
    for (let i = 0; i < dead.length; i++) { this.closeTunnel(dead[i]); }
    if (dead.length > 0) { Log.info(TAG, '巡检清理 ' + dead.length + ' 条空闲隧道'); }
  }
}
