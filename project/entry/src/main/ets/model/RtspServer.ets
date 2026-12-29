/**
 * 鸿蒙端 RTSP 服务端（RFC 2326）—— 从安卓 RtspServer.kt 移植核心协议栈。
 *
 * 设计要点：
 *  - 8554 端口 TCPSocketServer，OPTIONS/DESCRIBE/SETUP/PLAY/PAUSE/TEARDOWN/GET_PARAMETER
 *  - DESCRIBE 回 SDP，sprop-parameter-sets 带 SPS/PPS；有 AAC ASC 时追加 track1 音轨
 *  - SETUP 支持 RTP/AVP/UDP（client_port）与 RTP/AVP/TCP interleaved（同一连接发 RTP）
 *  - H264 按 RFC 6184 打包：单 NAL 或 FU-A 分片（payload ≤ 1400B）
 *  - AAC 按 RFC 3640 AAC-hbr 打包（sizelength=13/indexlength=3）
 *  - Basic 鉴权与 HTTP 共用密码；OPTIONS 免认证，401 后保持连接等客户端重发
 *  - 每会话独立 seq/timestamp/ssrc；TCP 发送串行化，避免响应与 RTP 交错
 */
import { socket } from '@kit.NetworkKit';
import { Log } from '../common/Log';
import { NetConst } from '../common/Constants';
import { H264Frame } from './NativeEncoder';
import { Fmp4Muxer } from './Fmp4Muxer';
import { bufToStr, strToBuf, utf8Bytes } from './HttpUtil';

const TAG: string = 'RtspServer';

const MAX_CLIENTS: number = 6;
const RTP_PAYLOAD_MAX: number = 1400;
const CLOCK_RATE: number = 90000;
const SESSION_IDLE_MS: number = 180000;
const AUDIO_CLOCK: number = 16000;

/* ───────── 字节工具（不依赖平台 API，可独立验证） ───────── */

const B64: string = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

function b64Encode(data: Uint8Array): string {
  let out: string = '';
  let i: number = 0;
  while (i + 2 < data.length) {
    const n: number = (data[i] << 16) | (data[i + 1] << 8) | data[i + 2];
    out += B64[(n >>> 18) & 63] + B64[(n >>> 12) & 63] + B64[(n >>> 6) & 63] + B64[n & 63];
    i += 3;
  }
  if (i + 1 === data.length) {
    const n: number = data[i] << 16;
    out += B64[(n >>> 18) & 63] + B64[(n >>> 12) & 63] + '==';
  } else if (i + 2 === data.length) {
    const n: number = (data[i] << 16) | (data[i + 1] << 8);
    out += B64[(n >>> 18) & 63] + B64[(n >>> 12) & 63] + B64[(n >>> 6) & 63] + '=';
  }
  return out;
}

function b64Decode(s: string): Uint8Array {
  let cleaned: string = '';
  for (let i = 0; i < s.length; i++) {
    const c: string = s[i];
    if (c !== '=' && c !== '\r' && c !== '\n' && c !== ' ' && c !== '+') {
      // '+' 在 Basic 认证里被 URL 编码成空格，这里统一把空格还原成 '+'
      cleaned += c === ' ' ? '+' : c;
    } else if (c === '+') {
      cleaned += c;
    }
  }
  const out: number[] = [];
  let acc: number = 0;
  let bits: number = 0;
  for (let i = 0; i < cleaned.length; i++) {
    const idx: number = B64.indexOf(cleaned[i]);
    if (idx < 0) { break; }
    acc = (acc << 6) | idx;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out.push((acc >>> bits) & 0xFF);
    }
  }
  return new Uint8Array(out);
}

function hexOf(data: Uint8Array): string {
  const d: string = '0123456789ABCDEF';
  let s: string = '';
  for (let i = 0; i < data.length; i++) {
    s += d[(data[i] >>> 4) & 0xF] + d[data[i] & 0xF];
  }
  return s;
}

function headerOf(headers: Record<string, string>, key: string): string {
  const v: string | undefined = headers[key.toLowerCase()];
  return v === undefined ? '' : v;
}

function paramAfter(text: string, key: string): string {
  const i: number = text.indexOf(key);
  if (i < 0) { return ''; }
  const rest: string = text.substring(i + key.length);
  const eq: number = rest.indexOf('=');
  if (eq < 0) { return ''; }
  const tail: string = rest.substring(eq + 1);
  const m: RegExpMatchArray | null = tail.match(/^\d+/);
  return m === null ? '' : m[0];
}

/* ───────── 会话 ───────── */

interface RtspSession {
  id: number;
  conn: socket.TCPSocketConnection;
  peerIp: string;
  ssrc: number;
  seq: number;
  timestamp: number;
  udp: socket.UDPSocket | null;
  udpPort: number;
  clientRtpPort: number;
  clientRtcpPort: number;
  tcpInterleaved: boolean;
  rtpChannel: number;
  audioChannel: number;
  audioSetup: boolean;
  clientAudioPort: number;
  audioSeq: number;
  audioTimestamp: number;
  playing: boolean;
  lastActivityMs: number;
  sendChain: Promise<void>;
  requestedPause: boolean;
}

/** 每条 TCP 连接独立持有的会话引用，避免多客户端串线 */
interface SessionHolder {
  s: RtspSession | null;
}

/** 对外暴露的统计快照（/api/state 用） */
export interface RtspStats {
  enabled: boolean;
  clients: number;
  packets: number;
  frames: number;
  tunnelClients: number;
  /** T3：每条 RTSP 会话的对端 IP，供观看者按 IP 去重（HTTP MJPEG + RTSP 音频 = 1 人） */
  peerIps: string[];
}

export class RtspServer {
  private static readonly MAX_CONN_PENDING: number = 64;
  private tcpServer: socket.TCPSocketServer = socket.constructTCPSocketServerInstance();
  private sessions: RtspSession[] = [];
  /** 每条 RTSP 连接未排空的 send() 次数，防死连接积压吃内存 */
  private pendingByConn: Map<socket.TCPSocketConnection, number> =
    new Map<socket.TCPSocketConnection, number>();
  private started: boolean = false;
  private pwd: string = '';
  private nextSessionId: number = 1;
  private sweepTimer: number = -1;

  /* SDP 用参数：由 Server 页在拿到 SPS/PPS 后注入 */
  private spsB64: string = '';
  private ppsB64: string = '';
  private profileLevelId: string = '42E01E';
  private width: number = 0;
  private height: number = 0;
  private fps: number = 30;
  /* 可选 AAC 轨：拿到 ASC 后注入 */
  private asc: Uint8Array | null = null;
  private audioRate: number = AUDIO_CLOCK;
  private audioChannels: number = 1;

  /* 全局时间戳基准：所有会话共用同一步长，各自累加自己的时间戳 */
  private lastFrameMs: number = 0;
  private lastAudioMs: number = 0;
  private packetCount: number = 0;
  private frameCount: number = 0;

  configure(pwd: string): void {
    this.pwd = pwd;
  }

  /** 有 SPS/PPS 时更新 SDP；nalus 为 splitAnnexB 结果 */
  setSpsPps(nalus: ArrayBuffer[], w: number, h: number, fps: number): void {
    let sps: Uint8Array | null = null;
    let pps: Uint8Array | null = null;
    for (const n of nalus) {
      const u: Uint8Array = new Uint8Array(n);
      if (u.length === 0) { continue; }
      const type: number = u[0] & 0x1F;
      if (type === 7) { sps = u; }
      if (type === 8) { pps = u; }
    }
    if (sps === null || pps === null) { return; }
    this.spsB64 = b64Encode(sps);
    this.ppsB64 = b64Encode(pps);
    if (sps.length >= 4) {
      const d: string = '0123456789ABCDEF';
      this.profileLevelId = d[(sps[1] >>> 4) & 0xF] + d[sps[1] & 0xF] +
        d[(sps[2] >>> 4) & 0xF] + d[sps[2] & 0xF] +
        d[(sps[3] >>> 4) & 0xF] + d[sps[3] & 0xF];
    }
    this.width = w;
    this.height = h;
    this.fps = fps > 0 ? fps : 30;
    Log.info(TAG, 'SDP 参数就绪 ' + w + 'x' + h + ' profile=' + this.profileLevelId);
  }

  setAudio(asc: ArrayBuffer, sampleRate: number, channels: number): void {
    if (asc.byteLength === 0) { return; }
    this.asc = new Uint8Array(asc);
    this.audioRate = sampleRate > 0 ? sampleRate : AUDIO_CLOCK;
    this.audioChannels = channels > 0 ? channels : 1;
    Log.info(TAG, 'RTSP 音轨就绪 ' + this.audioRate + 'Hz ' + this.audioChannels + 'ch asc=' + asc.byteLength);
  }

  clearAudio(): void {
    this.asc = null;
  }

  /** PLAY 时请求编码器立即产出 IDR，新客户端不必等下一个 GOP */
  onForceIdr: (() => void) | null = null;

  async start(): Promise<boolean> {
    if (this.started) { return true; }
    // 每次 start 用新的监听实例，stop() close() 后旧实例不保证可复用
    this.tcpServer = socket.constructTCPSocketServerInstance();
    const onConnect = (conn: socket.TCPSocketConnection): void => {
      if (this.sessions.length >= MAX_CLIENTS) {
        conn.close().catch(() => {});
        return;
      }
      this.handleClient(conn);
    };
    this.tcpServer.on('connect', onConnect);
    try {
      await this.tcpServer.listen({ address: '0.0.0.0', port: NetConst.RTSP_PORT });
      this.started = true;
      this.sweepTimer = setInterval(() => { this.sweepIdle(); }, 30000);
      Log.info(TAG, 'RTSP 服务已启动 :' + NetConst.RTSP_PORT);
      return true;
    } catch (e) {
      this.tcpServer.off('connect');
      Log.error(TAG, 'RTSP listen 失败: ' + JSON.stringify(e));
      return false;
    }
  }

  async stop(): Promise<void> {
    if (this.sweepTimer >= 0) { clearInterval(this.sweepTimer); this.sweepTimer = -1; }
    if (!this.started) { return; }
    this.started = false;
    try { this.tcpServer.off('connect'); } catch (e) {}
    const all: RtspSession[] = this.sessions.slice();
    this.sessions = [];
    this.pendingByConn.clear();
    this.sendChains.clear();
    for (const s of all) {
      s.playing = false;
      try { await s.udp?.close(); } catch (e) {}
      try { await s.conn.close(); } catch (e) {}
    }
    try { await this.tcpServer.close(); } catch (e) {}
    Log.info(TAG, 'RTSP 服务已停止');
  }

  stats(): RtspStats {
    let tunnel: number = 0;
    const peerIps: string[] = [];
    for (const s of this.sessions) {
      if (s.tcpInterleaved) { tunnel++; }
      if (s.peerIp.length > 0) { peerIps.push(s.peerIp); }
    }
    return {
      enabled: this.started,
      clients: this.sessions.length,
      packets: this.packetCount,
      frames: this.frameCount,
      tunnelClients: tunnel,
      peerIps: peerIps
    };
  }

  isReady(): boolean {
    return this.spsB64.length > 0 && this.ppsB64.length > 0;
  }

  /* ───────── 帧分发 ───────── */

  pushH264(frame: H264Frame): void {
    if (!this.started || this.sessions.length === 0) { return; }
    const nalus: ArrayBuffer[] = Fmp4Muxer.splitAnnexB(frame.data);
    if (nalus.length === 0) { return; }

    // 每会话独立时间戳，步长取真实出帧间隔（90kHz），防止暗光降帧时画面变快
    const now: number = Date.now();
    let step: number = 3000;
    if (this.lastFrameMs > 0) {
      step = Math.max(90, Math.min(180000, (now - this.lastFrameMs) * 90));
    }
    this.lastFrameMs = now;

    let hasIdr: boolean = frame.keyFrame;
    let hasParams: boolean = false;
    for (const n of nalus) {
      const u: Uint8Array = new Uint8Array(n);
      if (u.length === 0) { continue; }
      const t: number = u[0] & 0x1F;
      if (t === 5) { hasIdr = true; }
      if (t === 7 || t === 8) { hasParams = true; }
    }

    for (const s of this.sessions) {
      if (!s.playing) { continue; }
      if ((this.pendingByConn.get(s.conn) ?? 0) > RtspServer.MAX_CONN_PENDING) {
        Log.warn(TAG, 'RTSP 会话积压超过上限，回收 id=' + s.id);
        this.dropSession(s);
        continue;
      }
      s.lastActivityMs = Date.now();
      // 新客户端中途接入 / 参数集丢包：IDR 前补一次 SPS/PPS
      if (hasIdr && !hasParams && this.spsB64.length > 0) {
        this.sendSpsPps(s);
      }
      for (let i = 0; i < nalus.length; i++) {
        this.sendNal(s, new Uint8Array(nalus[i]), i === nalus.length - 1);
      }
      s.timestamp += step;
    }
    this.frameCount++;
  }

  /** config=false 的裸 AAC 帧；ASC 只在 SDP 里给，不进 RTP */
  pushAac(data: ArrayBuffer, isConfig: boolean): void {
    if (isConfig || !this.started || data.byteLength === 0) { return; }
    const au: Uint8Array = new Uint8Array(data);
    const now: number = Date.now();
    let step: number = 1024;
    if (this.lastAudioMs > 0) {
      step = Math.max(1, Math.min(this.audioRate / 2, (now - this.lastAudioMs) * this.audioRate / 1000));
    }
    this.lastAudioMs = now;
    for (const s of this.sessions) {
      if (!s.playing || !s.audioSetup) { continue; }
      if ((this.pendingByConn.get(s.conn) ?? 0) > RtspServer.MAX_CONN_PENDING) {
        this.dropSession(s);
        continue;
      }
      const rtp: ArrayBuffer = this.buildAudioRtp(s, au);
      if (s.tcpInterleaved) {
        this.enqueue(s.conn, this.wrapInterleaved(s.audioChannel, rtp));
      } else if (s.udp !== null && s.clientAudioPort > 0) {
        s.udp.send({ data: rtp, address: { address: s.peerIp, port: s.clientAudioPort } }).catch(() => {});
      }
      s.audioTimestamp += step;
    }
  }

  /* ───────── TCP 请求处理 ───────── */

  private handleClient(conn: socket.TCPSocketConnection): void {
    // 每个连接独立 holder：不能用 this 上的共享字段，否则多客户端 SETUP 会串会话
    const holder: SessionHolder = { s: null };
    let buffer: string = '';

    conn.on('close', () => {
      if (holder.s !== null) { this.removeSession(holder.s); }
      this.sendChains.delete(conn);
    });

    conn.on('error', () => {
      if (holder.s !== null) { this.removeSession(holder.s); }
    });

    conn.on('message', (value: socket.SocketMessageInfo) => {
      if (typeof value.message === 'string') {
        buffer += value.message;
      } else {
        buffer += bufToStr(value.message as ArrayBuffer);
      }
      const end: number = buffer.indexOf('\r\n\r\n');
      if (end < 0) { return; }
      const raw: string = buffer.substring(0, end + 4);
      // 一条消息可能粘包带下一条；RTSP 请求体基本为空，剩余部分留着下一轮解析
      buffer = buffer.substring(end + 4);
      this.onRequest(conn, raw, holder);
    });
  }

  private onRequest(conn: socket.TCPSocketConnection, raw: string,
    holder: SessionHolder): void {
    const lines: string[] = raw.split('\r\n');
    const parts: string[] = lines[0].split(' ');
    const method: string = parts.length > 0 ? parts[0].toUpperCase() : '';
    const url: string = parts.length > 1 ? parts[1] : '/';
    const headers: Record<string, string> = {};
    for (let i = 1; i < lines.length; i++) {
      const colon: number = lines[i].indexOf(':');
      if (colon <= 0) { continue; }
      headers[lines[i].substring(0, colon).trim().toLowerCase()] =
        lines[i].substring(colon + 1).trim();
    }
    const cseq: string = headerOf(headers, 'cseq') || '0';

    // Basic 鉴权：OPTIONS 免认证，401 不断连接，等客户端带凭据重发
    if (this.pwd.length > 0 && method !== 'OPTIONS') {
      const auth: string = headerOf(headers, 'authorization');
      let ok: boolean = false;
      if (auth.toLowerCase().startsWith('basic ')) {
        const decoded: string = Array.from(b64Decode(auth.substring(6).trim()))
          .map((c: number) => String.fromCharCode(c)).join('');
        const colon: number = decoded.indexOf(':');
        const pwd: string = colon >= 0 ? decoded.substring(colon + 1) : decoded;
        ok = pwd === this.pwd;
      }
      if (!ok) {
        this.reply(conn, 401, 'Unauthorized', cseq, '',
          ['WWW-Authenticate: Basic realm="CamStream"']);
        return;
      }
    }

    switch (method) {
      case 'OPTIONS':
        this.reply(conn, 200, 'OK', cseq, '',
          ['Public: OPTIONS, DESCRIBE, SETUP, PLAY, PAUSE, TEARDOWN, GET_PARAMETER']);
        break;

      case 'DESCRIBE': {
        const sdp: string = this.buildSdp();
        if (sdp.length === 0) {
          this.reply(conn, 503, 'Service Unavailable', cseq, '',
            ['X-Error: H264 not ready']);
        } else {
          const base: string = this.rtspBase(url);
          this.reply(conn, 200, 'OK', cseq, sdp,
            ['Content-Type: application/sdp', 'Content-Base: ' + base + '/']);
        }
        break;
      }

      case 'SETUP': {
        const transport: string = headerOf(headers, 'transport');
        const s: RtspSession | null = holder.s;
        if (url.toLowerCase().indexOf('track1') >= 0) {
          if (s === null) {
            this.reply(conn, 455, 'Method Not Valid in This State', cseq, '',
              ['X-Error: setup video first']);
            break;
          }
          const ch: string = paramAfter(transport, 'interleaved');
          const cp: string = paramAfter(transport, 'client_port');
          s.audioChannel = ch.length > 0 ? Number(ch) : s.rtpChannel + 2;
          s.clientAudioPort = cp.length > 0 ? Number(cp) : 0;
          s.audioSetup = true;
          const assrc: number = (s.ssrc ^ 0x5A5A5A5A) >>> 0;
          const tr: string = s.tcpInterleaved
            ? 'Transport: RTP/AVP/TCP;unicast;interleaved=' + s.audioChannel + '-' + (s.audioChannel + 1) +
              ';ssrc=' + hexOf(new Uint8Array([
                (assrc >>> 24) & 0xFF, (assrc >>> 16) & 0xFF, (assrc >>> 8) & 0xFF, assrc & 0xFF]))
            : 'Transport: RTP/AVP/UDP;unicast;client_port=' + s.clientAudioPort + '-' +
              (s.clientAudioPort + 1) + ';ssrc=' + hexOf(new Uint8Array([
                (assrc >>> 24) & 0xFF, (assrc >>> 16) & 0xFF, (assrc >>> 8) & 0xFF, assrc & 0xFF]));
          this.reply(conn, 200, 'OK', cseq, '', [tr, 'Session: ' + s.id]);
          break;
        }
        // 重复 SETUP：释放旧会话，避免泄漏 UDP socket 和名额
        if (s !== null) { this.removeSession(s); holder.s = null; }
        this.setupSession(conn, transport).then((created: RtspSession | null) => {
          if (created === null) {
            this.reply(conn, 461, 'Unsupported Transport', cseq, '', ['X-Error: bad transport']);
            return;
          }
          holder.s = created;
          this.sessions.push(created);
          const ss: string = hexOf(new Uint8Array([
            (created.ssrc >>> 24) & 0xFF, (created.ssrc >>> 16) & 0xFF,
            (created.ssrc >>> 8) & 0xFF, created.ssrc & 0xFF]));
          const tr: string = created.tcpInterleaved
            ? 'Transport: RTP/AVP/TCP;unicast;interleaved=' + created.rtpChannel + '-' +
              (created.rtpChannel + 1) + ';ssrc=' + ss
            : 'Transport: RTP/AVP/UDP;unicast;client_port=' + created.clientRtpPort + '-' +
              created.clientRtcpPort + ';server_port=' + created.udpPort + '-' +
              (created.udpPort + 1) + ';ssrc=' + ss;
          this.reply(conn, 200, 'OK', cseq, '', [tr, 'Session: ' + created.id]);
          Log.info(TAG, 'SETUP 完成 ' + (created.tcpInterleaved ? 'TCP interleaved' : 'UDP') +
            ' id=' + created.id);
        });
        break;
      }

      case 'PLAY': {
        const s: RtspSession | null = holder.s;
        if (s === null || !this.sessions.includes(s)) {
          this.reply(conn, 454, 'Session Not Found', cseq, '', ['X-Error: no session']);
        } else {
          s.playing = true;
          s.requestedPause = false;
          s.lastActivityMs = Date.now();
          // 新客户端 PLAY 立即催一个 IDR：让新接入者不必等下一个 GOP
          if (this.onForceIdr !== null) {
            try { this.onForceIdr(); } catch (e) { Log.warn(TAG, '强制 IDR 失败'); }
          }
          this.reply(conn, 200, 'OK', cseq, '', ['Session: ' + s.id, 'Range: npt=0.000-']);
          Log.info(TAG, 'PLAY id=' + s.id);
        }
        break;
      }

      case 'PAUSE': {
        const s: RtspSession | null = holder.s;
        if (s !== null) {
          s.playing = false;
          s.requestedPause = true;
        }
        this.reply(conn, 200, 'OK', cseq, '', s === null ? [] : ['Session: ' + s.id]);
        break;
      }

      case 'TEARDOWN': {
        const s: RtspSession | null = holder.s;
        if (s !== null) { this.removeSession(s); holder.s = null; }
        this.reply(conn, 200, 'OK', cseq, '', []);
        conn.close().catch(() => {});
        break;
      }

      case 'GET_PARAMETER':
        this.reply(conn, 200, 'OK', cseq, '', []);
        break;

      default:
        this.reply(conn, 405, 'Method Not Allowed', cseq, '',
          ['Allow: OPTIONS, DESCRIBE, SETUP, PLAY, PAUSE, TEARDOWN, GET_PARAMETER']);
        break;
    }
  }

  private reply(conn: socket.TCPSocketConnection, status: number, reason: string,
    cseq: string, body: string, extra: string[]): void {
    const head: string = 'RTSP/1.0 ' + status + ' ' + reason + '\r\n' +
      'CSeq: ' + cseq + '\r\n' + 'Server: CamStream/1.0\r\n' +
      extra.map((h: string) => h + '\r\n').join('') +
      'Content-Length: ' + utf8Bytes(body) + '\r\n\r\n';
    this.enqueue(conn, strToBuf(head + body));
  }

  /** 同一连接上的 RTSP 响应与 interleaved RTP 必须串行，否则字节交错 */
  private enqueue(conn: socket.TCPSocketConnection, data: ArrayBuffer): void {
    // session.sendChain 只在存在时用；响应阶段还没有 session，用连接级弱映射
    this.pendingByConn.set(conn, (this.pendingByConn.get(conn) ?? 0) + 1);
    const dec = (): void => {
      const n: number = (this.pendingByConn.get(conn) ?? 1) - 1;
      if (n > 0) { this.pendingByConn.set(conn, n); } else { this.pendingByConn.delete(conn); }
    };
    let chain: Promise<void> = this.sendChains.get(conn) ?? Promise.resolve();
    chain = chain.then(() => {
      return conn.send({ data: data });
    }).then(() => {
      dec();
    }).catch(() => {
      dec();
      /* 发送失败必须立刻回收会话：原来吞掉异常，死连接的 lastActivityMs
         又被每帧刷新，会话会永远留在 sessions 里吃内存。 */
      for (const s of this.sessions) {
        if (s.conn === conn) { this.dropSession(s); break; }
      }
      this.sendChains.delete(conn);
    });
    this.sendChains.set(conn, chain);
  }

  private sendChains: Map<socket.TCPSocketConnection, Promise<void>> = new Map();

  private async setupSession(conn: socket.TCPSocketConnection,
    transport: string): Promise<RtspSession | null> {
    const lower: string = transport.toLowerCase();
    const tcpMode: boolean = lower.indexOf('rtp/avp/tcp') >= 0 || lower.indexOf('interleaved=') >= 0;
    let addr: socket.NetAddress;
    try {
      addr = await conn.getRemoteAddress();
    } catch (e) {
      addr = { address: '127.0.0.1', port: 0 };
    }
    const ssrc: number = Math.floor(Math.random() * 0x7FFFFFFF) >>> 0;
    const base: RtspSession = {
      id: this.nextSessionId++, conn: conn, peerIp: addr.address, ssrc: ssrc,
      seq: Math.floor(Math.random() * 65535) & 0xFFFF, timestamp: Math.floor(Math.random() * 1000000),
      udp: null, udpPort: 0, clientRtpPort: 0, clientRtcpPort: 0,
      tcpInterleaved: tcpMode, rtpChannel: 0, audioChannel: 2, audioSetup: false,
      clientAudioPort: 0, audioSeq: Math.floor(Math.random() * 65535) & 0xFFFF,
      audioTimestamp: 0, playing: false, lastActivityMs: Date.now(),
      sendChain: Promise.resolve(), requestedPause: false
    };
    if (tcpMode) {
      const ch: string = paramAfter(lower, 'interleaved');
      const chNum: number = ch.length > 0 ? Number(ch) : 0;
      // interleaved 通道占 2 个（RTP+RTCP），且必须是 0~254 的整数，否则
      // wrapInterleaved 写入单字节 channel 会截断、音频通道溢出 255
      if (!isFinite(chNum) || chNum < 0 || chNum > 254 || Math.floor(chNum) !== chNum) {
        return null;
      }
      base.rtpChannel = chNum;
      base.audioChannel = chNum + 2;
      Log.info(TAG, 'SETUP TCP interleaved channel=' + base.rtpChannel);
      return base;
    }
    const cp: string = paramAfter(lower, 'client_port');
    if (cp.length === 0) { return null; }
    const rtpPort: number = Number(cp);
    if (!(rtpPort > 0 && rtpPort <= 65535)) { return null; }
    base.clientRtpPort = rtpPort;
    base.clientRtcpPort = rtpPort + 1;
    const udp: socket.UDPSocket = socket.constructUDPSocketInstance();
    try {
      await udp.bind({ address: '0.0.0.0', port: 0 });
      const local: socket.NetAddress = await udp.getLocalAddress();
      base.udp = udp;
      base.udpPort = local.port ?? 0;
    } catch (e) {
      Log.warn(TAG, 'UDP bind 失败: ' + JSON.stringify(e));
      try { await udp.close(); } catch (e2) {}
      return null;
    }
    return base;
  }

  private dropSession(s: RtspSession): void {
    this.removeSession(s);
    s.conn.close().catch(() => {});
  }

  private removeSession(s: RtspSession): void {
    const i: number = this.sessions.indexOf(s);
    if (i >= 0) { this.sessions.splice(i, 1); }
    s.playing = false;
    if (s.udp !== null) { s.udp.close().catch(() => {}); s.udp = null; }
    this.sendChains.delete(s.conn);
    this.pendingByConn.delete(s.conn);
    Log.info(TAG, '会话移除 id=' + s.id);
  }

  private sweepIdle(): void {
    const now: number = Date.now();
    const dead: RtspSession[] = [];
    for (const s of this.sessions) {
      if (now - s.lastActivityMs > SESSION_IDLE_MS) { dead.push(s); }
    }
    for (const s of dead) { this.dropSession(s); }
    if (dead.length > 0) { Log.info(TAG, '巡检清理 ' + dead.length + ' 个僵尸会话'); }
  }

  /* ───────── SDP / RTP ───────── */

  private rtspBase(url: string): string {
    const idx: number = url.lastIndexOf('/');
    return idx > 8 ? url.substring(0, idx) : url;
  }

  private buildSdp(): string {
    if (this.spsB64.length === 0 || this.ppsB64.length === 0) { return ''; }
    let sdp: string = 'v=0\r\n' +
      'o=- 0 0 IN IP4 0.0.0.0\r\n' +
      's=CamStream\r\n' +
      'i=HarmonyOS IP Camera\r\n' +
      'c=IN IP4 0.0.0.0\r\n' +
      't=0 0\r\n' +
      'a=control:*\r\n' +
      'm=video 0 RTP/AVP 96\r\n' +
      'a=rtpmap:96 H264/90000\r\n' +
      'a=fmtp:96 packetization-mode=1;profile-level-id=' + this.profileLevelId +
      ';sprop-parameter-sets=' + this.spsB64 + ',' + this.ppsB64 + '\r\n' +
      'a=control:track0\r\n';
    if (this.asc !== null && this.asc.length > 0) {
      sdp += 'm=audio 0 RTP/AVP 97\r\n' +
        'a=rtpmap:97 MPEG4-GENERIC/' + this.audioRate + '/' + this.audioChannels + '\r\n' +
        'a=fmtp:97 profile-level-id=1;mode=AAC-hbr;sizelength=13;indexlength=3;' +
        'indexdeltalength=3;config=' + hexOf(this.asc) + '\r\n' +
        'a=control:track1\r\n';
    }
    return sdp;
  }

  private sendSpsPps(s: RtspSession): void {
    // SPS/PPS 已编码成 b64，直接用相同的 b64 解码还原成裸 NAL
    this.sendNal(s, b64Decode(this.spsB64), false);
    this.sendNal(s, b64Decode(this.ppsB64), false);
  }

  private buildRtp(seq: number, ts: number, ssrc: number, pt: number,
    marker: boolean, payload: Uint8Array): ArrayBuffer {
    const pkt: Uint8Array = new Uint8Array(12 + payload.length);
    pkt[0] = 0x80;
    pkt[1] = (marker ? 0x80 : 0x00) | pt;
    pkt[2] = (seq >>> 8) & 0xFF;
    pkt[3] = seq & 0xFF;
    pkt[4] = (ts >>> 24) & 0xFF;
    pkt[5] = (ts >>> 16) & 0xFF;
    pkt[6] = (ts >>> 8) & 0xFF;
    pkt[7] = ts & 0xFF;
    pkt[8] = (ssrc >>> 24) & 0xFF;
    pkt[9] = (ssrc >>> 16) & 0xFF;
    pkt[10] = (ssrc >>> 8) & 0xFF;
    pkt[11] = ssrc & 0xFF;
    pkt.set(payload, 12);
    return pkt.buffer as ArrayBuffer;
  }

  private sendNal(s: RtspSession, nal: Uint8Array, marker: boolean): void {
    if (nal.length === 0) { return; }
    const doSend = (payload: Uint8Array, m: boolean): void => {
      const pkt: ArrayBuffer = this.buildRtp(s.seq, s.timestamp, s.ssrc, 96, m, payload);
      s.seq = (s.seq + 1) & 0xFFFF;
      this.packetCount++;
      if (s.tcpInterleaved) {
        this.enqueue(s.conn, this.wrapInterleaved(s.rtpChannel, pkt));
      } else if (s.udp !== null) {
        s.udp.send({ data: pkt, address: { address: s.peerIp, port: s.clientRtpPort } }).catch(() => {});
      }
    };
    if (nal.length <= RTP_PAYLOAD_MAX) {
      doSend(nal, marker);
      return;
    }
    // FU-A：首字节拆成 FU indicator(28) + FU header(S/E/type)
    const nri: number = nal[0] & 0x60;
    const type: number = nal[0] & 0x1F;
    let offset: number = 1;
    while (offset < nal.length) {
      const chunk: number = Math.min(RTP_PAYLOAD_MAX - 2, nal.length - offset);
      const first: boolean = offset === 1;
      const last: boolean = offset + chunk >= nal.length;
      const payload: Uint8Array = new Uint8Array(2 + chunk);
      payload[0] = nri | 28;
      payload[1] = (first ? 0x80 : 0x00) | (last ? 0x40 : 0x00) | type;
      payload.set(nal.subarray(offset, offset + chunk), 2);
      doSend(payload, marker && last);
      offset += chunk;
    }
  }

  private buildAudioRtp(s: RtspSession, au: Uint8Array): ArrayBuffer {
    const payload: Uint8Array = new Uint8Array(4 + au.length);
    payload[0] = 0x00;
    payload[1] = 0x10;                                  // AU-headers-length = 16 bit
    const sizeBits: number = (au.length << 3) & 0xFFFF; // 13 位长度 + 3 位 index=0
    payload[2] = (sizeBits >>> 8) & 0xFF;
    payload[3] = sizeBits & 0xFF;
    payload.set(au, 4);
    const assrc: number = (s.ssrc ^ 0x5A5A5A5A) >>> 0;
    const pkt: ArrayBuffer = this.buildRtp(s.audioSeq, s.audioTimestamp, assrc, 97, true, payload);
    s.audioSeq = (s.audioSeq + 1) & 0xFFFF;
    this.packetCount++;
    return pkt;
  }

  private wrapInterleaved(channel: number, rtp: ArrayBuffer): ArrayBuffer {
    const u: Uint8Array = new Uint8Array(rtp);
    const out: Uint8Array = new Uint8Array(4 + u.length);
    out[0] = 0x24;  // '$'
    out[1] = channel & 0xFF;
    out[2] = (u.length >>> 8) & 0xFF;
    out[3] = u.length & 0xFF;
    out.set(u, 4);
    return out.buffer as ArrayBuffer;
  }
}
