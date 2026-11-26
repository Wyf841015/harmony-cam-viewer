import { socket } from '@kit.NetworkKit';
import { Log } from '../common/Log';
import { NetConst } from '../common/Constants';
import { CamState, makeCamState, HttpRequest, SupportedRes, ConnEntry } from './CamState';
import {
  parseRequest, bufToStr, strToBuf, buildResponse, jsonResponse,
  unauthorizedResponse, buildMjpegPart, queryParam, cookieValue
} from './HttpUtil';
import { RtspTunnel } from './RtspTunnel';

const TAG: string = 'MjpegServer';

/**
 * 长流并发上限，与 Android 侧 MAX_STREAMS 对齐（8）。
 *
 * 为什么必须有：每条 /video、/stream.mp4、/stream.h264 都是**不会自己结束**的
 * 连接，每个都占一个 socket + 一条发送链 + 一份缓冲。安卓侧曾出现「外网多个
 * 客户端连上后控制面板轮询进不来、必须重启 app」（见 MjpegServer.kt L532 注释）。
 * 达到上限直接 503，让客户端知道是限额而不是服务端死了。
 * 只拦真正的长流，不拦 /snapshot.jpg 这类单帧请求。
 */
const MAX_STREAMS: number = 8;
/** 长流类路径判定（与 Android isLongStream 一致） */
function isLongStreamPath(path: string): boolean {
  return path === '/video' || path === '/stream.mjpeg' ||
    path === '/stream.mp4' || path === '/fmp4' ||
    path === '/stream.h264' || path === '/h264';
}

/** RTSP 通道统计（由 Server 页注入，避免 MjpegServer 反向依赖 RtspServer） */
export interface StreamStats {
  enabled: boolean;
  clients: number;
  packets: number;
  frames: number;
  tunnelClients: number;
  /** T3：每条 RTSP 会话的对端 IP，用于和 HTTP 观看者按 IP 去重 */
  peerIps: string[];
}

/** 登录页面 HTML（内嵌，零外部资源） */
const LOGIN_HTML: string = `<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
<title>CamStream 登录</title><style>
*{box-sizing:border-box;margin:0;padding:0}body{font-family:system-ui,-apple-system,sans-serif;
background:#0a0a0a;color:#e8e8e8;display:flex;align-items:center;justify-content:center;height:100vh;padding:24px}
.card{width:100%;max-width:360px;background:#141414;border:1px solid #252525;border-radius:6px;padding:28px 24px}
h1{font-size:20px;margin-bottom:6px}p{font-size:13px;color:#a6a6a6;margin-bottom:22px}
input{width:100%;height:48px;border-radius:4px;border:1px solid #303030;background:#1f1f1f;color:#e8e8e8;
padding:0 12px;font-size:15px;margin-bottom:14px}button{width:100%;height:48px;border:none;border-radius:4px;
background:#1668dc;color:#fff;font-size:16px;font-weight:600;cursor:pointer}button:active{background:#0958d9}
.err{color:#ff7875;font-size:13px;min-height:18px;margin-bottom:8px}
</style></head><body><div class="card"><h1>CamStream</h1><p>熄屏持续推流 · 局域网摄像头</p>
<div><input type="password" id="pwd" placeholder="访问密码" autofocus>
<div class="err" id="err"></div><button id="go">登录观看</button></div></div>
<script>
/* 和 Android 端一致：POST /api/login?pwd=xxx，密码走 query 不上 body —— 
   原生 HTTP 层只需解析请求行，不必缓冲 form body。 */
function login(){
  var v=document.getElementById('pwd').value;
  if(!v){return;}
  fetch('/api/login?pwd='+encodeURIComponent(v),{method:'POST'}).then(function(r){
    if(r.ok){location.reload();}else{document.getElementById('err').textContent='密码错误，请重试';}
  }).catch(function(){document.getElementById('err').textContent='连接失败';});
}
document.getElementById('go').onclick=login;
document.getElementById('pwd').onkeydown=function(e){if(e.key==='Enter'){login();}};
var p=new URLSearchParams(location.search);if(p.get('e')==='1'){document.getElementById('err').textContent='密码错误，请重试';}
</script></body></html>`;

/**  MJPEG 观看页（给 Android 浏览器 / 任意客户端用，验证互通） */
const VIEW_HTML: string = `<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
<title>CamStream</title><style>
*{box-sizing:border-box;margin:0;padding:0}html,body{height:100%;background:#000;overflow:hidden}
img{width:100%;height:100%;object-fit:contain;display:block}
.badge{position:fixed;left:10px;top:10px;padding:4px 9px;border-radius:4px;background:rgba(0,0,0,.6);
color:#e5e6eb;font:12px monospace;pointer-events:none}
</style></head><body><img src="/video"><span class="badge" id="b">连接中…</span>
<script>var img=document.querySelector('img');
setInterval(function(){fetch('/api/state').then(function(r){return r.json();}).then(function(s){
document.getElementById('b').textContent=(s.running?'● ':'○ ')+s.width+'x'+s.height+' · '+s.fps+'fps · '+s.clients+'人';
/* 镜像：服务端只广播状态位，观看端本地翻转（对齐 Android 协议） */
img.style.transform=s.mirror?'scaleX(-1)':'none';
}).catch(function(){document.getElementById('b').textContent='○ 未推流';});},2000);</script>
</body></html>`;

/**
 * HTTP + MJPEG 服务端。
 *
 * 协议和 Android 端完全对齐：/video 输出 multipart/x-mixed-replace 的 JPEG 帧，
 * /api/state 返回状态 JSON，/api/login 设 Cookie。这样 Android 网页控制台的
 * MJPEG 分支（<img src="/video">）和任意浏览器都能直接观看 —— 两端互通。
 *
 * 注意：纯血鸿蒙无法在熄屏后继续采集摄像头（系统主动释放），
 * 所以本服务端只在前台运行；熄屏推流按用户要求留着不做。
 */
/** 相机控制回调：由 Serve 页把 CameraCapture 的方法绑进来，解耦 HTTP 层 */
export interface CamControl {
  switchCamera: () => boolean;
  setZoom: (v: number) => boolean;
  setTorch: (on: boolean) => boolean;
  setFocus: (mode: string) => boolean;
  setNight: (on: boolean) => boolean;
  setExposure: (v: number) => boolean;
  setBitrate: (kbps: number) => boolean;
  setGop: (sec: number) => boolean;
  setFps: (fps: number, fixed: boolean) => boolean;
  setResolution: (w: number, h: number) => boolean;
  setMirror: (on: boolean) => boolean;
  setAudio: (on: boolean) => boolean;
  setRtsp: (on: boolean) => boolean;
  setPassword: (pwd: string) => boolean;
  forceIdr: () => boolean;
  setJpegQuality: (v: number) => boolean;
  getJpegQuality: () => number;
  snapshot: () => Record<string, Object>;
}

export class MjpegServer {
  private tcpServer: socket.TCPSocketServer = socket.constructTCPSocketServerInstance();
  private clients: socket.TCPSocketConnection[] = [];
  private started: boolean = false;

  /** 最新 JPEG 帧，由相机采集层写入 */
  private latestFrame: ArrayBuffer = new ArrayBuffer(0);
  private frameSeq: number = 0;
  private state: CamState = makeCamState();
  private startMs: number = 0;
  private frontCamera: boolean = false;

  private pwd: string = '123456';
  private token: string = '';

  /** fMP4 流：init 段 + 最近若干媒体分片，新客户端连上先补 init 再追分片 */
  private mp4Init: ArrayBuffer = new ArrayBuffer(0);
  private mp4Segments: ArrayBuffer[] = [];
  private mp4Clients: socket.TCPSocketConnection[] = [];
  /** 还没等到关键帧的客户端：跳过非关键帧，等下一个 IDR 再开始 */
  private mp4NeedKey: Set<socket.TCPSocketConnection> = new Set<socket.TCPSocketConnection>();
  /** 每连接的串行发送链，保证 init/分片按序落 socket */
  private sendChains: Map<socket.TCPSocketConnection, Promise<void>> =
    new Map<socket.TCPSocketConnection, Promise<void>>();
  /** 卡链检测：最近一条发送链的开始/完成时间（对端死亡时 send 永不 resolve） */
  private chainStartMs: Map<socket.TCPSocketConnection, number> = new Map();
  private chainDoneMs: Map<socket.TCPSocketConnection, number> = new Map();
  /** 每连接未排空的 sendBytes 入队数。真机实测：对端 FIN 后 send() 仍立刻 resolve
      （内部队列无界），死连接的帧会无限积压吃内存 —— 超过 MAX_PENDING_SENDS 判死回收 */
  private pendingSends: Map<socket.TCPSocketConnection, number> = new Map();
  private static readonly MAX_PENDING_SENDS: number = 32;
  /** 死连接巡检 timer */
  private reapTimer: number = -1;
  /** MJPEG 长连接（/video），用于区分「正在看画面的人」和短轮询连接 */
  private mjpegClients: socket.TCPSocketConnection[] = [];

  /**
   * 裸 H.264 长连接（/h264、/stream.h264）。
   * 与 mp4Clients 分开管：裸流吃的是 AnnexB NAL，不需要 init 段和 moof 封装，
   * 也不做「等关键帧」——解码器侧本来就要等到 IDR 才能出画。
   */
  private h264Clients: socket.TCPSocketConnection[] = [];
  /** 还没等到关键帧的裸流客户端：跳过 P 帧，等下一个 IDR 再开始（否则解码器永远出不了画） */
  private h264NeedKey: Set<socket.TCPSocketConnection> = new Set<socket.TCPSocketConnection>();
  /** 最近一次的 SPS/PPS（AnnexB 原始 NAL），新客户端连上先补发，否则解不出尺寸 */
  private h264Sps: ArrayBuffer = new ArrayBuffer(0);
  private h264Pps: ArrayBuffer = new ArrayBuffer(0);

  /**
   * 自适应码率开关（对齐 Android /api/adaptive）。
   * 用户手动设过码率后需要它重新接管；关闭时按用户设定值跑。
   */
  private adaptive: boolean = false;
  /** 用户设定的基准码率（kbps），由 Server 页注入；/api/adaptive 用它算建议值 */
  private baseBitrateKbps: number = 2000;

  /** Server 页在码率变化时同步基准值 */
  setBaseBitrate(kbps: number): void {
    if (kbps > 0) { this.baseBitrateKbps = kbps; }
  }
  /** 连接元信息，供「连接」Tab 的在线/历史列表展示 */
  private connMeta: Map<socket.TCPSocketConnection, ConnEntry> = new Map();
  /**
   * T3：RTSP-over-HTTP 隧道的观看者 IP（sid → 真实对端 IP）。
   * GET /rtsp 到达时记录；隧道内部连 127.0.0.1:8554 产生的 RTSP 会话
   *  peerIp 是回环地址，不能当观看者，必须排除后按这里的真实 IP 归并。
   */
  private tunnelViewers: Map<string, string> = new Map();

  /** RTSP 通道统计，由 Server 页注入 */
  rtspStats: (() => StreamStats) | null = null;

  /**
   * 本机网卡 IP 列表，由 Server 页注入。
   * 用于 Host 头校验：用户直接用局域网 IP 打开控制台时 Host 就是这些地址之一，
   * 不能当成 DNS rebinding 拦掉。
   */
  localIps: (() => string[]) | null = null;

  /** T1：RTSP-over-HTTP 隧道（GET/POST 双连接，内部连 8554） */
  private tunnel: RtspTunnel = new RtspTunnel();
  /** T1：POST /rtsp 的 base64 标记（头解析时存，body 注入时取，按连接隔离） */
  private lastPostBase64: Map<socket.TCPSocketConnection, boolean> =
    new Map<socket.TCPSocketConnection, boolean>();
  /** T1：隧道 GET 连接 → sid（close 时清 tunnelViewers，避免观看者计数残留） */
  private clientToSid: Map<socket.TCPSocketConnection, string> =
    new Map<socket.TCPSocketConnection, string>();

  /** 帧回调：相机层拿到 JPEG 后调用 */
  onFrame: ((frame: ArrayBuffer, w: number, h: number) => void) | null = null;
  /** 相机控制回调 */
  control: CamControl | null = null;

  constructor() { }

  configure(pwd: string): void {
    this.pwd = pwd;
    // token 必须由密码**内容**决定，不能只看长度 —— 原来 '123456' 和 'abcdef'
    // 会算出同一个 token，等于任何人都能猜出来。FNV-1a 32 位，局域网够用。
    let h: number = 2166136261;
    for (let i = 0; i < pwd.length; i++) {
      h ^= pwd.charCodeAt(i);
      h = Math.imul(h, 16777619) >>> 0;
    }
    this.token = 'cs' + h.toString(36) + 'x';
  }

  async start(): Promise<boolean> {
    if (this.started) { return true; }
    try {
      const addr: socket.NetAddress = { address: '0.0.0.0', port: NetConst.HTTP_PORT };
      await this.tcpServer.listen(addr);
      this.started = true;
      this.startMs = Date.now();
      this.startReapSweep();
    } catch (e) {
      Log.error(TAG, 'listen 失败: ' + JSON.stringify(e));
      return false;
    }

    this.tcpServer.on('connect', (client: socket.TCPSocketConnection) => {
      this.handleClient(client);
    });
    Log.info(TAG, 'HTTP 服务已启动 :' + NetConst.HTTP_PORT);
    return true;
  }

  /** 相机层每帧调用：缓存最新帧并刷新状态（MJPEG 预览路线） */
  pushFrame(frame: ArrayBuffer, w: number, h: number): void {
    this.latestFrame = frame;
    this.frameSeq++;
    this.state.width = w;
    this.state.height = h;
    this.state.frameBytes = frame.byteLength;
  }

  /**
   * 裸 H.264 通道：记录 SPS/PPS（AnnexB 原始 NAL）。
   * 由 Server 页在建 muxer 时喂；新客户端连上先补发这两段，
   * 否则播放端不知道分辨率/profile，出不了画。
   */
  setH264Params(sps: ArrayBuffer, pps: ArrayBuffer): void {
    this.h264Sps = sps;
    this.h264Pps = pps;
  }

  /**
   * 把剥掉起始码的裸 NAL（SPS/PPS）包成 AnnexB：前置 00 00 00 01。
   * Server 注入的 h264Sps/h264Pps 是裸 NAL（供 avcC 用），裸 H.264 通道必须补起始码。
   */
  private annexBFromNal(nal: ArrayBuffer): ArrayBuffer {
    const src: Uint8Array = new Uint8Array(nal);
    const out: Uint8Array = new Uint8Array(4 + src.byteLength);
    out[0] = 0; out[1] = 0; out[2] = 0; out[3] = 1;
    out.set(src, 4);
    return out.buffer as ArrayBuffer;
  }

  /**
   * 裸 H.264 通道：推一个 AnnexB 帧给所有 /h264 客户端。
   *
   * 和 pushMp4Segment 的差别：这里**不做封装**，编码器给什么就发什么
   * （Server.onH264Frame 拿到的 frame.data 本来就是 AnnexB 多 NAL 拼一起）。
   * 慢客户端不排队等——直接跳过这一帧，避免把内存和延迟堆起来。
   */
  pushH264AnnexB(data: ArrayBuffer, keyFrame: boolean): void {
    if (data.byteLength === 0) { return; }
    for (let i = this.h264Clients.length - 1; i >= 0; i--) {
      const c: socket.TCPSocketConnection = this.h264Clients[i];
      if (!keyFrame && this.h264NeedKey.has(c)) { continue; }
      if (keyFrame) { this.h264NeedKey.delete(c); }
      if (this.congested(c)) { continue; }
      this.sendBytes(c, data);
    }
  }

  /** 自适应码率开关（对齐 Android POST /api/adaptive?on=1） */
  /** adaptive 开关变化时通知 Server 页立即重算编码参数 */
  onAdaptiveChanged: (() => void) | null = null;

  setAdaptive(on: boolean): void {
    this.adaptive = on;
    if (this.onAdaptiveChanged !== null) {
      try { this.onAdaptiveChanged(); } catch (e) { Log.warn(TAG, '应用自适应码率失败'); }
    }
  }
  isAdaptive(): boolean { return this.adaptive; }

  /**
   * 按当前观看人数给出建议码率（kbps）。仅 adaptive=true 时由 Server 页采纳。
   *
   * 分档依据：安卓侧的经验是「人越多越要降，否则上行先满、所有人一起卡」。
   * 阈值取 1 / 2-3 / 4+ 三档，降幅 100% / 65% / 45%。
   */
  suggestedBitrateKbps(baseKbps: number): number {
    if (!this.adaptive || baseKbps <= 0) { return baseKbps; }
    const n: number = this.mjpegClients.length + this.mp4Clients.length + this.h264Clients.length;
    if (n <= 1) { return baseKbps; }
    if (n <= 3) { return Math.max(300, Math.round(baseKbps * 0.65)); }
    return Math.max(200, Math.round(baseKbps * 0.45));
  }

  /** 当前长流连接数（不含单帧快照） */
  streamCount(): number {
    return this.mjpegClients.length + this.mp4Clients.length + this.h264Clients.length;
  }

  /**
   * Host 头校验 —— 防 DNS rebinding（对齐 Android MjpegServer.kt L462-484）。
   *
   * 攻击模型：本机回环连接免认证。攻击者页面把 evil.com 重新解析到 127.0.0.1，
   * 浏览器发出的连接源地址确实是回环 → 免认证直接成立，而同源策略因为域仍是
   * evil.com 而失效，攻击者就能读 /api/state、拉 /video 画面。
   *
   * **只在「靠回环免认证」这条路径上校验**。全量校验会误伤正常用法：用户可能
   * 通过 DDNS / 端口映射 / 反代域名访问，那些 Host 当然不是本机地址——但它们
   * 本来就要输密码，rebinding 在这里没有额外收益。
   */
  private isAllowedHost(host: string): boolean {
    if (host.length === 0) { return true; }   // 无 Host 头（HTTP/1.0 老客户端）放行
    if (host === 'localhost' || host === '127.0.0.1' || host === '[::1]' || host === '::1') {
      return true;
    }
    // 本机各网卡 IP 也算合法（用户直接用局域网 IP 打开）
    const ips: string[] = this.localIps !== null ? this.localIps() : [];
    for (let i = 0; i < ips.length; i++) {
      if (ips[i] === host) { return true; }
    }
    return false;
  }

  /** 回环连接 + Host 不是本机 → 判定为 rebinding，拒绝 */
  private hostRejected(client: socket.TCPSocketConnection, req: HttpRequest): boolean {
    const raw: string = req.headers['host'] !== undefined ? req.headers['host'] : '';
    let host: string = raw.trim().toLowerCase();
    const colon: number = host.lastIndexOf(':');
    if (colon > 0 && host.indexOf(']') < colon) { host = host.substring(0, colon); }
    if (host.length === 0) { return false; }
    if (this.isAllowedHost(host)) { return false; }
    /* 只有「本来会因为回环而免认证」的连接才拦 —— 远端连接照旧走密码，
       rebinding 在那里拿不到额外权限，拦了反而误伤 DDNS / 反代用法。 */
    const meta: ConnEntry | undefined = this.connMeta.get(client);
    const ip: string = meta !== undefined ? meta.ip : '';
    if (ip !== '127.0.0.1' && ip !== '::1') { return false; }
    Log.warn(TAG, '回环连接但 Host 不是本机（疑似 DNS rebinding）: ' + host);
    return true;
  }

  /**
   * T7：只缓存 JPEG 字节供 /video 与 /snapshot.jpg，不碰 frameSeq/fps/width/
   * height 统计——那些以 H.264 编码侧为准（noteEncodedFrame），两套统计互不覆盖。
   */
  pushJpegFrame(frame: ArrayBuffer): void {
    this.latestFrame = frame;
  }

  /**
   * fMP4/H.264 路线每帧调用：只更新统计，不缓存 JPEG。
   * 之前 /api/state 的 frameSeq/fps 只靠 pushFrame 刷新，走硬编 h264 时
   * 全程为 0，导致对端控制台误判「未推流」。这里补上等效计数。
   */
  private h264Frames: number = 0;
  private h264FpsSince: number = 0;
  noteEncodedFrame(w: number, h: number, bytes: number): void {
    this.frameSeq++;
    this.h264Frames++;
    this.state.width = w;
    this.state.height = h;
    this.state.frameBytes = bytes;
    const now: number = Date.now();
    if (this.h264FpsSince === 0) { this.h264FpsSince = now; }
    const elapsed: number = now - this.h264FpsSince;
    if (elapsed >= 1000) {
      this.state.fps = Math.round(this.h264Frames * 1000 / elapsed);
      this.h264Frames = 0;
      this.h264FpsSince = now;
    }
  }

  setRunning(running: boolean): void { this.state.running = running; }
  setFrontCamera(front: boolean): void { this.state.frontCamera = front; }

  /** 所有已 accept 的连接数（含控制连接），空闲省电判定用 */
  clientCount(): number { return this.clients.length; }

  /**
   * T3：视频连接数（原始连接数，不做去重）——仅内部统计用，
   * 对外「观看人数」走 countDistinctViewers()。
   */
  videoClientCount(): number { return this.mp4Clients.length + this.mjpegClients.length; }

  /**
   * T3 纯函数：把「连接」归并成「观看的人」。
   * 规则（与 PROMPT T3 / TASKS.md 的 7 种场景一一对应）：
   *  · HTTP 观看连接（/video + /stream.mp4）按 IP 去重 —— 同一浏览器同时拉
   *    MJPEG 和 fMP4、EOF 重连的新旧连接，都只算 1 个人
   *  · RTSP：按每条会话 peerIp 归并 —— 同机的「MJPEG 看画面 + RTSP 听声音」
   *    算 1 人；内部连 127.0.0.1:8554 的隧道上游会话排除
   *  · HTTP 隧道：每条按 sid 归并（tunnelViewers 里一个 sid 一个真实 IP），
   *    同一 IP 的多条隧道仍算 1 个人
   *  · 取不到 IP 时归 'unknown'，且不同 unknown 不合并（保守，宁可多算不多漏）
   *
   * @param httpIps      HTTP 观看连接（mp4Clients + mjpegClients）的 IP 列表
   * @param rtspPeerIps  RTSP 每条会话的 peerIp（RTSP 音频与 MJPEG 同机可归 1 人）
   * @param tunnelViewers 隧道 sid → 真实对端 IP
   */
  countDistinctViewers(httpIps: string[], rtspPeerIps: string[],
    tunnelViewers: Map<string, string>): number {
    const people: Set<string> = new Set<string>();
    let unknownCount: number = 0;
    const addIp = (ip: string): void => {
      if (ip.length === 0 || ip === 'LAN' || ip === 'unknown') {
        unknownCount++;
      } else if (ip !== '127.0.0.1' && ip !== '::1' && ip !== '::ffff:127.0.0.1') {
        people.add(ip);
      }
    };
    for (let i = 0; i < httpIps.length; i++) { addIp(httpIps[i]); }
    /* RTSP 会话按 peerIp 归并：与 HTTP 同 IP（MJPEG 看画面 + RTSP 听声音）
       只算 1 人。内部回环 127.0.0.1（HTTP 隧道上游）排除，不单独计人。 */
    for (let i = 0; i < rtspPeerIps.length; i++) { addIp(rtspPeerIps[i]); }
    // 隧道按真实 IP 归并
    const tunnelIps: Set<string> = new Set<string>();
    tunnelViewers.forEach((ip: string) => { tunnelIps.add(ip.length > 0 ? ip : 'unknown'); });
    tunnelIps.forEach((ip: string) => {
      if (ip === 'unknown') { unknownCount++; } else { people.add(ip); }
    });
    return people.size + unknownCount;
  }

  /** 在线连接明细（HTTP 真实会话 + RTSP 聚合项） */
  connections(): ConnEntry[] {
    const out: ConnEntry[] = [];
    this.connMeta.forEach((v: ConnEntry) => {
      out.push({ ip: v.ip.length > 0 ? v.ip : 'LAN', ua: v.ua, kind: v.kind, startMs: v.startMs });
    });
    const rtsp: StreamStats | null = this.rtspStats !== null ? this.rtspStats() : null;
    if (rtsp !== null && rtsp.clients > 0) {
      out.push({
        ip: 'RTSP 客户端 × ' + rtsp.clients, ua: 'RTSP/1.0',
        kind: 'RTSP', startMs: Date.now()
      });
    }
    return out;
  }

  private kindOf(path: string): string {
    if (path === '/stream.mp4') { return 'fMP4'; }
    if (path === '/video' || path === '/stream.mjpeg') { return 'MJPEG'; }
    if (path === '/snapshot.jpg') { return '快照'; }
    if (path.indexOf('/api/') === 0) { return 'API'; }
    return 'HTTP';
  }

  /** H264 编码器产出 init 段（SPS/PPS 变化时重建 muxer 后调用） */
  setMp4Init(init: ArrayBuffer): void {
    const changed: boolean = !this.sameBytes(this.mp4Init, init);
    this.mp4Init = init;
    if (!changed) { return; }
    /* init 变了（典型场景：中途开麦新增音轨）。MSE 的 SourceBuffer 一旦
       appendBuffer 过就锁定了轨道集合，继续给它喂"新 init 才有的 track"
       会让浏览器直接报解析失败。这里把旧连接断掉，播放器重连时拿新 init。 */
    this.mp4Segments = [];
    const old: socket.TCPSocketConnection[] = this.mp4Clients;
    this.mp4Clients = [];
    this.mp4NeedKey.clear();
    for (let i = 0; i < old.length; i++) {
      try { old[i].close(); } catch (e) { }
    }
  }

  private sameBytes(a: ArrayBuffer, b: ArrayBuffer): boolean {
    if (a.byteLength !== b.byteLength) { return false; }
    if (a.byteLength === 0) { return true; }
    const x: Uint8Array = new Uint8Array(a);
    const y: Uint8Array = new Uint8Array(b);
    for (let i = 0; i < x.length; i++) {
      if (x[i] !== y[i]) { return false; }
    }
    return true;
  }

  /** 把 fMP4 媒体分片推给所有 /stream.mp4 观看者。
      MSE/解码器必须从 IDR 开始解码，所以缓存只保留"最近一个关键帧之后"的分片，
      新连接从这里开始喂，才不会一上来就是 P 帧导致 prepare 失败。 */
  pushMp4Segment(seg: ArrayBuffer, isKey: boolean): void {
    if (seg.byteLength === 0) { return; }
    if (isKey) {
      this.mp4Segments = [];
      this.mp4NeedKey.clear();
    }
    this.mp4Segments.push(seg);
    if (this.mp4Segments.length > 120) { this.mp4Segments.shift(); }
    for (let i = 0; i < this.mp4Clients.length; i++) {
      const c: socket.TCPSocketConnection = this.mp4Clients[i];
      if (!isKey && this.mp4NeedKey.has(c)) { continue; }
      if (this.congested(c)) { continue; }
      this.sendBytes(c, seg);
    }
  }

  /** 二进制分片串行发送：单次 send 太大会失败，按 60KB 切；
      并且**每个连接一条发送链**，避免 init / 缓存分片 / 实时分片三路并发
      写同一个 socket 造成字节交错（播放器会直接判定码流损坏）。 */
  private sendBytes(client: socket.TCPSocketConnection, buf: ArrayBuffer): void {
    if (buf.byteLength === 0) { return; }
    const prev: Promise<void> | undefined = this.sendChains.get(client);
    /* 卡链检测：死连接的 client.send Promise 永不 resolve（真机 2026-11-25 实测：
       close/error 事件都不触发、send 不报错）。记录链的起止时间，巡检时
       「已开始但超过 15s 未结束」即判定对端死亡并回收。 */
    const startedAt: number = this.chainStartMs.get(client) ?? 0;
    const doneAt: number = this.chainDoneMs.get(client) ?? 0;
    if (startedAt <= doneAt) { this.chainStartMs.set(client, Date.now()); }
    this.pendingSends.set(client, (this.pendingSends.get(client) ?? 0) + 1);
    const chain: Promise<void> = (prev !== undefined ? prev : Promise.resolve())
      .then(() => this.writeChunks(client, buf))
      .then(() => {
        this.chainDoneMs.set(client, Date.now());
        this.pendingSends.set(client, Math.max(0, (this.pendingSends.get(client) ?? 1) - 1));
      })
      .catch(() => { this.reapClient(client); });
    this.sendChains.set(client, chain);
  }

  /** 推帧前调用：对端 FIN 后 send() 永远「成功」（内部队列无界），队列积压
      超过 32 条（MJPEG≈0.5MB）即视为死连接/严重拥塞，回收该连接。 */
  private congested(client: socket.TCPSocketConnection): boolean {
    const p: number = this.pendingSends.get(client) ?? 0;
    if (p > MjpegServer.MAX_PENDING_SENDS) {
      Log.warn(TAG, '连接积压 ' + p + ' 条未排空，判定死连接回收');
      this.reapClient(client);
      return true;
    }
    return false;
  }

  /** 每 5s 巡检：发送链卡住 >15s 的流客户端视为已断开（对端 close 事件不可靠） */
  private startReapSweep(): void {
    this.reapTimer = setInterval(() => {
      const now: number = Date.now();
      const all: socket.TCPSocketConnection[] = [
        ...this.mp4Clients, ...this.mjpegClients, ...this.h264Clients
      ];
      for (const c of all) {
        const startedAt: number = this.chainStartMs.get(c) ?? 0;
        const doneAt: number = this.chainDoneMs.get(c) ?? 0;
        if (startedAt > doneAt && now - startedAt > 15000) { this.reapClient(c); }
      }
    }, 5000);
  }

  /** 发送失败 → 对端大概率已断开（真机实测 close 事件对 peer 主动断开不可靠）。
      主动关 socket 并从所有列表摘除；若 close 事件随后也到，removeClientEverywhere 是幂等的。 */
  private reapClient(client: socket.TCPSocketConnection): void {
    try { client.close().catch(() => { }); } catch (e) { }
    this.removeClientEverywhere(client);
  }

  private removeClientEverywhere(client: socket.TCPSocketConnection): void {
    const idx: number = this.clients.indexOf(client);
    if (idx >= 0) { this.clients.splice(idx, 1); }
    const mi: number = this.mp4Clients.indexOf(client);
    if (mi >= 0) { this.mp4Clients.splice(mi, 1); }
    const mj: number = this.mjpegClients.indexOf(client);
    if (mj >= 0) { this.mjpegClients.splice(mj, 1); }
    const hc: number = this.h264Clients.indexOf(client);
    if (hc >= 0) { this.h264Clients.splice(hc, 1); }
    this.h264NeedKey.delete(client);
    this.sendChains.delete(client);
    this.mp4NeedKey.delete(client);
    this.connMeta.delete(client);
    this.lastPostBase64.delete(client);
    this.chainStartMs.delete(client);
    this.chainDoneMs.delete(client);
    this.pendingSends.delete(client);
    // T1：隧道 GET 关闭 → 清掉该 sid 的观看者记录（否则人数虚高不回落）
    const tsid: string | undefined = this.clientToSid.get(client);
    if (tsid !== undefined) { this.tunnelViewers.delete(tsid); this.clientToSid.delete(client); }
  }

  private writeChunks(client: socket.TCPSocketConnection, buf: ArrayBuffer): Promise<void> {
    const view: Uint8Array = new Uint8Array(buf);
    let off: number = 0;
    const step = (): Promise<void> => {
      if (off >= view.byteLength) { return Promise.resolve(); }
      const end: number = Math.min(off + NetConst.CHUNK, view.byteLength);
      const chunk: Uint8Array = view.subarray(off, end);
      off = end;
      return client.send({ data: chunk.buffer as ArrayBuffer }).then(() => step());
    };
    return step();
  }

  async stop(): Promise<void> {
    if (!this.started) { return; }
    this.tcpServer.off('connect');
    /* T1：关掉所有 HTTP 隧道（含上游 8554 连接与巡检 timer），避免残留 */
    this.tunnel.shutdown();
    if (this.reapTimer >= 0) { clearInterval(this.reapTimer); this.reapTimer = -1; }
    this.tunnelViewers.clear();
    this.clientToSid.clear();
    for (let i = 0; i < this.clients.length; i++) {
      try { await this.clients[i].close(); } catch (e) { }
    }
    this.clients = [];
    this.started = false;
    Log.info(TAG, 'HTTP 服务已停止');
  }

  private handleClient(client: socket.TCPSocketConnection): void {
    this.clients.push(client);
    client.on('close', () => { this.removeClientEverywhere(client); });
    client.on('error', () => { this.reapClient(client); });

    // 一个连接可能先发 HTTP 请求。请求头读到 \r\n\r\n 后解析。
    // 视频流连接（/video）切成长连接：持续推帧，不关闭。
    let buffer: string = '';
    let isStream: boolean = false;
    let streamTimer: number = -1;
    /* T1：POST /rtsp 的 sid。POST 头解析后 body 是原始字节，可能在同一 message
       也可能在下一条 message —— 用这个变量记住「下一个 message 是隧道 body」。 */
    let tunnelPostSid: string = '';

    client.on('message', (value: socket.SocketMessageInfo) => {
      /* T1：POST 隧道 body 走原始字节路径，绝不经过 bufToStr（会破坏
         base64 二进制边界）。每 POST 只有一次 body 注入，随即清空标记。 */
      if (tunnelPostSid.length > 0) {
        const bodyBytes: ArrayBuffer = value.message as ArrayBuffer;
        this.tunnel.acceptPost(tunnelPostSid, bodyBytes,
          this.lastPostBase64.get(client) === true);
        this.lastPostBase64.delete(client);
        tunnelPostSid = '';
        // POST 不回 HTTP 响应、保持连接等下一次请求（同一连接可能复用）
        return;
      }
      if (isStream) { return; }  // 流连接不再解析后续数据
      buffer += bufToStr(value.message);
      const headerEnd: number = buffer.indexOf('\r\n\r\n');
      if (headerEnd < 0) { return; }

      const raw: string = buffer.substring(0, headerEnd + 4);
      const req: HttpRequest = parseRequest(raw);
      /* T1：隧道 POST 的 body 必须从原始字节切出（buffer 经过 bufToStr，
         二进制已损坏）。headerEnd 是字符串索引，ASCII 头里 1 字符=1 字节，
         所以字节偏移与字符偏移一致；bodyStart = headerEnd + 4。 */
      const bodyStartBytes: number = headerEnd + 4;
      const rawBytes: ArrayBuffer = value.message as ArrayBuffer;
      const bodyInSameMsg: ArrayBuffer =
        rawBytes.byteLength > bodyStartBytes
          ? rawBytes.slice(bodyStartBytes) : new ArrayBuffer(0);
      buffer = '';

      if (!this.connMeta.has(client)) {
        const meta: ConnEntry = {
          ip: '', ua: req.headers['user-agent'] ?? '',
          kind: this.kindOf(req.path), startMs: Date.now()
        };
        this.connMeta.set(client, meta);
        client.getRemoteAddress().then((addr: socket.NetAddress) => {
          meta.ip = addr.address;
        }).catch(() => { meta.ip = 'LAN'; });
      }

      /* T1：RTSP 隧道分支 —— GET/POST 双连接靠 sid 配对，配对与转发都在
         RtspTunnel 内部完成。GET 回 200 后裸发上游字节，不注册 MJPEG timer；
         POST 把 body 注入上游，不回 HTTP 响应也不主动 close（连接可复用）。 */
      if (req.path === '/rtsp' || req.path === '/rtsp-tunnel') {
        if (!this.checkAuth(req)) {
          client.send({ data: unauthorizedResponse() }).catch(() => {});
          return;
        }
        const sid: string = req.headers['x-sessioncookie'] ?? queryParam(req.query, 'sid');
        if (req.method === 'GET') {
          /* T1 对齐安卓服务端（reference-android/RtspTunnel.kt:134-165）：
             sid 由**服务端**分配并在响应头下发，绝不用客户端的 cookie 当键——
             否则同名 sid 会顶掉别人的会话。live555/VLC/安卓 TunnelRtspClient 都会
             读响应头的 x-sessioncookie 用于后续 POST。
             响应头要点：无 Content-Length、无 chunked（客户端读到连接关闭为止），
             因此必须是 Connection: close（写 keep-alive 会让客户端等不到结束）。 */
          const serverSid: string = this.tunnel.newSessionId();
          const head: ArrayBuffer = strToBuf(
            'HTTP/1.1 200 OK\r\n' +
            'Content-Type: application/x-rtsp-tunneled\r\n' +
            'x-sessioncookie: ' + serverSid + '\r\n' +
            'Cache-Control: no-store\r\n' +
            'Pragma: no-cache\r\n' +
            'Connection: close\r\n\r\n');
          this.tunnel.acceptGet(client, serverSid, head);
          // 隧道 GET 的真实 IP → sid，供 T3 观看者去重（按真实 IP 归并）
          const meta: ConnEntry | undefined = this.connMeta.get(client);
          this.tunnelViewers.set(serverSid, meta !== undefined ? meta.ip : 'unknown');
          this.clientToSid.set(client, serverSid);
          return;  // 已交给 tunnel，不注册 MJPEG timer、不 close
        }
        if (req.method === 'POST') {
          const isB64: boolean = (req.headers['content-transfer-encoding'] ?? '')
            .toLowerCase().indexOf('base64') >= 0;
          if (bodyInSameMsg.byteLength > 0) {
            this.tunnel.acceptPost(sid, bodyInSameMsg, isB64);
          } else {
            // body 在后续 message：记住 sid + base64，下一条 message 走原始字节路径
            tunnelPostSid = sid;
            this.lastPostBase64.set(client, isB64);
          }
          return;  // POST 不回 HTTP 响应、不 close
        }
      }

      isStream = this.dispatch(client, req);
      if (isStream) {
        /* 真机 2026-11-26 修复：只有 MJPEG 路径才注册 mjpegClients + 66ms 推帧 timer。
           /h264、/stream.mp4 同样是长连接（isStream=true），但各自有独立的推帧路径
           （pushH264AnnexB / pushMp4Segment）。此前这里无条件 pushOneFrame，
           会把 MJPEG 的 --camstreamframe boundary + JPEG 字节塞进 H.264/fMP4 客户端 ——
           抓 /stream.h264 开头能看到 "67 64 00 32 ... --camstreamframe" 污染。 */
        const isMjpeg: boolean = (req.path === '/video' || req.path === '/stream.mjpeg');
        if (isMjpeg) {
          this.mjpegClients.push(client);
          // 推一帧立即开始；之后用 timer 按 ~15fps 推
          this.pushOneFrame(client);
          streamTimer = setInterval(() => {
            this.pushOneFrame(client);
          }, 66);
          client.on('close', () => { if (streamTimer >= 0) { clearInterval(streamTimer); } });
        }
      } else {
        /* 响应头里已经声明 Connection: close。如果这里立刻 close，还没真正
           写进 socket 的响应会被截断 —— 客户端只看到"空响应"（curl 000）。
           先让发送队列排空（无链时给 150ms 缓冲）再关闭。 */
        const pending: Promise<void> | undefined = this.sendChains.get(client);
        const flushed: Promise<void> = pending !== undefined
          ? pending
          : new Promise<void>((resolve: () => void) => { setTimeout(() => { resolve(); }, 150); });
        flushed.then(() => { client.close().catch(() => { }); })
          .catch(() => { client.close().catch(() => { }); });
      }
    });
  }

  /** 分发路由，返回 true 表示这是长连接（MJPEG 流） */
  private dispatch(client: socket.TCPSocketConnection, req: HttpRequest): boolean {
    /* ① DNS rebinding 防护：回环连接但 Host 不是本机 → 403（对齐 Android L484） */
    if (this.hostRejected(client, req)) {
      client.send({ data: jsonResponse(403, 'Forbidden', '{"error":"forbidden host"}') }).catch(() => {});
      return false;
    }

    /* ② 别名归一：这些路径只是 Android 端叫法，实现完全复用（见 DELIVERY §6） */
    let path: string = req.path;
    if (path === '/fmp4') { path = '/stream.mp4'; }
    else if (path === '/snapshot') { path = '/snapshot.jpg'; }
    else if (path === '/status') { path = '/api/state'; }
    else if (path === '/api/password/reset') { path = '/api/reset'; }

    /* ③ 长流并发上限：达到 MAX_STREAMS 直接 503。
          只拦真正的长流，/snapshot.jpg 这类单帧请求不受影响。 */
    if (isLongStreamPath(path) && this.streamCount() >= MAX_STREAMS) {
      Log.warn(TAG, '长流已达上限 ' + MAX_STREAMS + '，拒绝 ' + path +
        '（当前 ' + this.streamCount() + ' 路）');
      client.send({ data: jsonResponse(503, 'Service Unavailable',
        '{"error":"too_many_streams","limit":' + MAX_STREAMS + '}') }).catch(() => {});
      return false;
    }

    const authed: boolean = this.checkAuth(req);

    if (path === '/h264' || path === '/stream.h264') {
      /* 裸 H.264（AnnexB）：给 VLC / ffplay / 安卓 H264Decoder 这类
         不需要容器封装的接收端。与 /stream.mp4 并列的第三条观看通道。 */
      if (!authed) {
        client.send({ data: unauthorizedResponse() }).catch(() => {});
        return false;
      }
      if (this.h264Sps.byteLength === 0 || this.h264Pps.byteLength === 0) {
        client.send({ data: jsonResponse(503, 'Service Unavailable',
          '{"error":"h264_not_ready","reason":"SPS/PPS 尚未产生，编码器未启动"}') }).catch(() => {});
        return false;
      }
      const head: ArrayBuffer = strToBuf('HTTP/1.1 200 OK\r\n' +
        'Content-Type: video/h264\r\nCache-Control: no-store\r\n' +
        'Connection: keep-alive\r\n\r\n');
      /* 顺序不能乱：head → SPS → PPS → 后续实时帧。
         真机 2026-11-26 修复：Server 注入的 h264Sps/h264Pps 来自 splitAnnexB，
         是**剥掉起始码的裸 NAL**（avcC 封装需要裸 NAL，这是对的）。但裸 H.264
         通道发的是 AnnexB 字节流，SPS/PPS 必须带 00 00 00 01 起始码，
         ffplay/VLC 才能识别——否则首帧直接是 0x67 会被当非法 NAL 丢掉。 */
      this.sendBytes(client, head);
      this.sendBytes(client, this.annexBFromNal(this.h264Sps));
      this.sendBytes(client, this.annexBFromNal(this.h264Pps));
      this.h264Clients.push(client);
      this.h264NeedKey.add(client);   // 等下一个 IDR 再开始喂帧
      return true;   // 长连接：后续帧由 pushH264AnnexB 推
    }
    if (path === '/stream.mp4') {
      if (!authed) {
        client.send({ data: unauthorizedResponse() }).catch(() => {});
        return false;
      }
      if (this.mp4Init.byteLength === 0) {
        // 编码器还没吐出 SPS/PPS，先 503 让播放器稍后重试
        client.send({ data: buildResponse(503, 'Service Unavailable',
          'text/plain', 'H264 not ready', '') }).catch(() => {});
        return false;
      }
      const head: ArrayBuffer = strToBuf('HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\n' +
        'Cache-Control: no-store\r\nConnection: keep-alive\r\n\r\n');
      /* 走同一条发送链：head → init → 关键帧起点缓存，顺序不能乱 */
      this.sendBytes(client, head);
      this.sendBytes(client, this.mp4Init);
      if (this.mp4Segments.length > 0) {
        for (let i = 0; i < this.mp4Segments.length; i++) {
          this.sendBytes(client, this.mp4Segments[i]);
        }
      } else {
        // 当前缓存里还没有关键帧：先跳过 P 帧，等下一个 IDR
        this.mp4NeedKey.add(client);
      }
      this.mp4Clients.push(client);
      return true;  // 长连接：后续分片由 pushMp4Segment 推
    }
    if (path === '/video' || path === '/stream.mjpeg') {
      if (!authed) {
        client.send({ data: unauthorizedResponse() }).catch(() => {});
        return false;
      }
      /* 关键：必须先发 multipart 响应头，再进 MJPEG 循环。
         原实现直接 return true，循环只发 "\r\n--boundary" 裸 part，
         客户端永远收不到 HTTP 响应头 → 一直等到超时（真机 2026-11-25 实测）。 */
      const head: ArrayBuffer = strToBuf('HTTP/1.1 200 OK\r\n' +
        'Content-Type: multipart/x-mixed-replace; boundary=' + NetConst.BOUNDARY + '\r\n' +
        'Cache-Control: no-store\r\nConnection: keep-alive\r\n\r\n');
      this.sendBytes(client, head);
      return true;  // 交给 MJPEG 循环
    }
    if (path === '/' || path === '/login') {
      /* 观看链接模式（对齐 Android L494）：带 ?token=xxx 且校验通过时，
         写 Cookie 后 302 跳到剥掉 token 的干净 URL。
         这样观看者从 App 复制一条链接打开即看，不用手输密码；
         同时凭据不会留在地址栏 / 浏览历史 / Referer 里。 */
      const qt: string = queryParam(req.query, 'token');
      if (qt.length > 0 && this.token.length > 0 && qt === this.token) {
        const resp: string = 'HTTP/1.1 302 Found\r\nLocation: /?autostart=1\r\n' +
          'Set-Cookie: camtoken=' + this.token + '; Path=/; Max-Age=86400; HttpOnly; SameSite=Lax\r\n' +
          'Cache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n';
        client.send({ data: strToBuf(resp) }).catch(() => {});
        return false;
      }
      // 未登录要给登录页。原来这里无条件返回 VIEW_HTML，而 LOGIN_HTML 定义了
      // 却从没被用过 —— 未认证用户直接看到 MJPEG 播放器，/video 返回 401 后
      // 一直黑屏，根本不知道要去哪里输密码。
      const page: string = authed ? VIEW_HTML : LOGIN_HTML;
      client.send({ data: buildResponse(200, 'OK', 'text/html; charset=utf-8', page, '') }).catch(() => {});
      return false;
    }
    if (path === '/snapshot.jpg') {
      if (!authed) {
        client.send({ data: unauthorizedResponse() }).catch(() => {});
        return false;
      }
      // 单帧快照：直接发 JPEG 字节
      if (this.latestFrame.byteLength > 0) {
        const head: ArrayBuffer = strToBuf(
          'HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: ' +
          this.latestFrame.byteLength + '\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n');
        const out: Uint8Array = new Uint8Array(head.byteLength + this.latestFrame.byteLength);
        out.set(new Uint8Array(head), 0);
        out.set(new Uint8Array(this.latestFrame), head.byteLength);
        client.send({ data: out.buffer as ArrayBuffer }).catch(() => {});
      } else {
        client.send({ data: buildResponse(404, 'Not Found', 'text/plain', 'no frame', '') }).catch(() => {});
      }
      return false;
    }
    if (path === '/api/login') {
      const pwd: string = req.method === 'POST'
        ? this.parsePostPwd(req, '') : queryParam(req.query, 'pwd');
      if (pwd === this.pwd) {
        const body: string = '{"ok":true}';
        const resp: string =
          'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ' + body.length +
          '\r\nSet-Cookie: camtoken=' + this.token + '; Path=/; Max-Age=86400\r\n' +
          'Cache-Control: no-store\r\nConnection: close\r\n\r\n' + body;
        client.send({ data: resp, encoding: 'utf-8' }).catch(() => {});
      } else {
        client.send({ data: jsonResponse(401, 'Unauthorized', '{"error":"wrong password"}') }).catch(() => {});
      }
      return false;
    }
    if (path === '/api/state') {
      if (!authed) {
        client.send({ data: unauthorizedResponse() }).catch(() => {});
        return false;
      }
      const rtsp: StreamStats | null = this.rtspStats !== null ? this.rtspStats() : null;
      /* T3：收集 HTTP 观看连接的真实 IP，按「人」去重，不按连接数。
         /api/state 轮询、隧道 GET/POST 都不在 mp4Clients/mjpegClients 里，不影响。 */
      const httpIps: string[] = [];
      for (const c of this.mp4Clients) {
        const m: ConnEntry | undefined = this.connMeta.get(c);
        httpIps.push(m !== undefined ? m.ip : 'unknown');
      }
      for (const c of this.mjpegClients) {
        const m: ConnEntry | undefined = this.connMeta.get(c);
        httpIps.push(m !== undefined ? m.ip : 'unknown');
      }
      const videoClients: number = this.countDistinctViewers(
        httpIps, rtsp !== null ? rtsp.peerIps : [], this.tunnelViewers);
      /* T3：state.clients 存真实连接数，不再塞观看者数（原语义混乱，见 CONTEXT §11.3） */
      this.state.clients = this.clients.length;
      this.state.uptimeSec = Math.floor((Date.now() - this.startMs) / 1000);
      const snap: Record<string, Object> = this.control !== null ? this.control.snapshot() : {};
      // 字段对齐 Android 的 sendState()：对端网页控制台会直接读 lens / zoom /
      // torch / mirror / quality / h264 / audioRunning 等，缺一个那块就显示空白。
      // 本端确实没有的能力（H264/RTSP/WebRTC/音频）如实报 false，别让对端误判。
      const json: string = JSON.stringify({
        running: this.state.running,
        ready: this.state.running,
        camera2Engine: false,
        frameSeq: this.frameSeq,
        clients: Math.max(0, this.clients.length),
        videoClients: Math.max(0, videoClients),
        lens: this.state.frontCamera ? 'front' : 'back',
        lensCode: this.state.frontCamera ? 1 : 0,
        hasFront: true, hasBack: true,
        frontCamera: this.state.frontCamera,
        resolution: this.state.width + 'x' + this.state.height,
        resolutionW: this.state.width, resolutionH: this.state.height,
        encW: this.state.width, encH: this.state.height,
        actualW: this.state.width, actualH: this.state.height,
        exposure: snap['exposure'] ?? 0,
        minExposure: snap['minExposure'] ?? 0,
        maxExposure: snap['maxExposure'] ?? 0,
        zoom: snap['zoom'] ?? 1,
        maxZoom: snap['maxZoom'] ?? 1,
        torch: snap['torch'] ?? false,
        hasTorch: snap['hasTorch'] ?? false,
        mirror: snap['mirror'] ?? false,
        paused: snap['manualPaused'] ?? false,
        idlePaused: snap['idlePaused'] ?? false,
        manualPaused: snap['manualPaused'] ?? false,
        fps: this.state.running ? this.state.fps : 0,
        uptimeSec: this.state.uptimeSec,
        frameBytes: this.state.frameBytes,
        addresses: snap['addresses'] ?? [],
        port: NetConst.HTTP_PORT,
        rtspPort: (rtsp !== null && rtsp.enabled) ? NetConst.RTSP_PORT : 0,
        authRequired: true,
        quality: snap['quality'] ?? 70,
        jpegFrameSource: snap['jpegFrameSource'] ?? false,
        fpsLimit: snap['fpsLimit'] ?? 0,
        fixedFps: snap['fixedFps'] ?? 0,
        fpsRanges: [],
        awb: snap['awb'] ?? 'auto', af: String(snap['focus'] ?? 'continuous'),
        iso: snap['iso'] ?? 0, minIso: 0, maxIso: 0, shutterUs: 0,
        night: snap['night'] ?? false,
        h264: this.mp4Init.byteLength > 0,
        h264Ready: this.mp4Init.byteLength > 0,
        bitrate: snap['bitrate'] ?? 2000, adaptive: this.adaptive,
        rtspEnabled: rtsp !== null ? rtsp.enabled : false,
        rtspTunnelEnabled: true,
        rtspTunnelClients: this.tunnel.stats().clients,
        /* 三条观看通道各自的人数（排障用：能一眼看出是人多还是链路问题） */
        mp4Clients: this.mp4Clients.length,
        h264Clients: this.h264Clients.length,
        mjpegClients: this.mjpegClients.length,
        streams: this.streamCount(),
        maxStreams: MAX_STREAMS,
        audioEnabled: snap['audioEnabled'] ?? false,
        audioRunning: snap['audioRunning'] ?? false,
        audioSampleRate: snap['audioSampleRate'] ?? 0,
        webrtcEnabled: false, gop: snap['gop'] ?? 0,
        codecHex: snap['codecHex'] ?? '',
        supported: (snap['supported'] as SupportedRes[]) ??
          [({ w: this.state.width, h: this.state.height }) as SupportedRes]
      });
      client.send({ data: jsonResponse(200, 'OK', json) }).catch(() => {});
      return false;
    }
    if (path === '/api/stream-urls') {
      client.send({ data: jsonResponse(200, 'OK',
        '{"items":[{"label":"MJPEG","path":"/video"},' +
        '{"label":"H264/fMP4","path":"/stream.mp4"}]}') }).catch(() => {});
      return false;
    }
    // 登录页在拿到 cookie 之前就要读 auth-required，必须免认证。
    if (path === '/api/auth-required') {
      client.send({ data: jsonResponse(200, 'OK', '{"required":true}') }).catch(() => {});
      return false;
    }
    if (path === '/api/logout' && req.method === 'POST') {
      // 把 cookie 置为过期；下一轮轮询就会 401，等同登出。
      const body: string = '{"ok":true}';
      client.send({ data: 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ' +
        body.length + '\r\nSet-Cookie: camtoken=; Path=/; Max-Age=0\r\n' +
        'Cache-Control: no-store\r\nConnection: close\r\n\r\n' + body,
        encoding: 'utf-8' }).catch(() => {});
      return false;
    }
    if (path === '/api/clients') {
      const items: ConnEntry[] = this.connections();
      client.send({ data: jsonResponse(200, 'OK',
        JSON.stringify({ items: items, total: items.length })) }).catch(() => {});
      return false;
    }

    /* ══════════ 相机控制 API —— 与 Android 端逐一对齐 ══════════ */
    // 遥控必须认证：原来这里一个都没验 cookie，局域网里任何人 POST 一下
    // 就能改焦、切前后摄、暂停别人的推流。Android 端这些接口都是要登录的。
    if (!authed) {
      client.send({ data: unauthorizedResponse() }).catch(() => {});
      return false;
    }
    const post: boolean = req.method === 'POST';
    const ctl: CamControl | null = this.control;

    if (path === '/api/switch-camera') {
      if (!post) { client.send({ data: jsonResponse(405, 'Method Not Allowed', '{"error":"use POST"}') }).catch(() => {}); return false; }
      const ok: boolean = ctl !== null ? ctl.switchCamera() : false;
      this.frontCamera = !this.frontCamera;
      client.send({ data: jsonResponse(200, 'OK',
        '{"ok":' + ok + ',"lens":"' + (this.frontCamera ? 'front' : 'back') + '"}') }).catch(() => {});
      return false;
    }
    if (path === '/api/zoom') {
      const v: number = Number(queryParam(req.query, 'v'));
      if (!post || isNaN(v)) { client.send({ data: jsonResponse(400, 'Bad Request', '{"error":"need v"}') }).catch(() => {}); return false; }
      const ok: boolean = ctl !== null ? ctl.setZoom(v) : false;
      const snap: Record<string, Object> = ctl !== null ? ctl.snapshot() : {};
      client.send({ data: jsonResponse(200, 'OK',
        '{"ok":' + ok + ',"zoom":' + String(snap['zoom']) + ',"max":' + String(snap['maxZoom']) + '}') }).catch(() => {});
      return false;
    }
    if (path === '/api/torch') {
      const on: boolean = queryParam(req.query, 'on') === '1' || queryParam(req.query, 'on') === 'true';
      if (!post) { client.send({ data: jsonResponse(405, 'Method Not Allowed', '{"error":"use POST"}') }).catch(() => {}); return false; }
      const ok: boolean = ctl !== null ? ctl.setTorch(on) : false;
      client.send({ data: jsonResponse(200, 'OK', '{"ok":' + ok + ',"torch":' + on + '}') }).catch(() => {});
      return false;
    }
    if (path === '/api/focus') {
      const mode: string = queryParam(req.query, 'mode');
      if (!post) { client.send({ data: jsonResponse(405, 'Method Not Allowed', '{"error":"use POST"}') }).catch(() => {}); return false; }
      const ok: boolean = ctl !== null ? ctl.setFocus(mode) : false;
      client.send({ data: jsonResponse(200, 'OK', '{"ok":' + ok + ',"focus":"' + mode + '"}') }).catch(() => {});
      return false;
    }
    if (path === '/api/night') {
      const on: boolean = queryParam(req.query, 'on') === '1' || queryParam(req.query, 'on') === 'true';
      if (!post) { client.send({ data: jsonResponse(405, 'Method Not Allowed', '{"error":"use POST"}') }).catch(() => {}); return false; }
      const ok: boolean = ctl !== null ? ctl.setNight(on) : false;
      client.send({ data: jsonResponse(200, 'OK', '{"ok":' + ok + ',"night":' + on + '}') }).catch(() => {});
      return false;
    }
    if (path === '/api/exposure') {
      const v: number = Number(queryParam(req.query, 'v'));
      if (!post || isNaN(v)) { client.send({ data: jsonResponse(400, 'Bad Request', '{"error":"need v"}') }).catch(() => {}); return false; }
      const ok: boolean = ctl !== null ? ctl.setExposure(v) : false;
      client.send({ data: jsonResponse(200, 'OK', '{"ok":' + ok + ',"exposure":' + v + '}') }).catch(() => {});
      return false;
    }
    if (path === '/api/codec-caps') {
      const snap: Record<string, Object> = ctl !== null ? ctl.snapshot() : {};
      client.send({ data: jsonResponse(200, 'OK', JSON.stringify({
        codec: 'mjpeg', maxZoom: snap['maxZoom'] ?? 1, front: this.frontCamera
      })) }).catch(() => {});
      return false;
    }
    if (path === '/api/pause' || path === '/api/stream') {
      const on: boolean = queryParam(req.query, 'on') === '1' || queryParam(req.query, 'on') === 'true';
      this.state.running = !on;
      client.send({ data: jsonResponse(200, 'OK', '{"ok":true,"paused":' + on + '}') }).catch(() => {});
      return false;
    }
    if (path === '/api/mirror') {
      /* 镜像约定（对齐 Android）：服务端只存状态位并广播（/api/state 的 mirror 字段），
         画面翻转由各观看端本地执行（H.264 流实时翻转代价过高）。
         原实现直接丢弃 on 参数恒回 mirror:false —— 对端切了永远显示没切。 */
      if (post) {
        const on: boolean = queryParam(req.query, 'on') === '1' || queryParam(req.query, 'on') === 'true';
        const ok: boolean = ctl !== null ? ctl.setMirror(on) : false;
        client.send({ data: jsonResponse(200, 'OK', '{"ok":' + ok + ',"mirror":' + (ctl !== null ? ok && on : false) + '}') }).catch(() => {});
        return false;
      }
      const snap: Record<string, Object> = ctl !== null ? ctl.snapshot() : {};
      client.send({ data: jsonResponse(200, 'OK', '{"ok":true,"mirror":' + (snap['mirror'] ?? false) + '}') }).catch(() => {});
      return false;
    }

    /* ───── 编码参数：真实作用到 OH_VideoEncoder，不再是空壳 ───── */
    if (path === '/api/bitrate') {
      const v: number = Number(queryParam(req.query, 'v'));
      if (!post || !isFinite(v) || v <= 0) {
        client.send({ data: jsonResponse(400, 'Bad Request', '{"error":"need v"}') }).catch(() => {});
        return false;
      }
      const ok: boolean = ctl !== null ? ctl.setBitrate(v) : false;
      client.send({ data: jsonResponse(200, 'OK', '{"ok":' + ok + ',"bitrate":' + v + '}') }).catch(() => {});
      return false;
    }
    if (path === '/api/adaptive') {
      /* 自适应码率开关（对齐 Android L987）。用户手动设过码率后要用这个重新接管。
         GET 只读，POST 改。缺 on 参数按当前值返回，不报错。 */
      const raw: string = queryParam(req.query, 'on');
      if (post && raw.length > 0) {
        this.setAdaptive(raw === '1' || raw.toLowerCase() === 'true');
        Log.info(TAG, '自适应码率 ' + (this.adaptive ? '开' : '关') +
          '，当前建议 ' + this.suggestedBitrateKbps(this.baseBitrateKbps) + ' kbps');
      }
      const baseKbps: number = this.baseBitrateKbps;
      const body: string = '{"ok":true,"adaptive":' + this.adaptive +
        ',"streams":' + this.streamCount() +
        ',"suggestedKbps":' + this.suggestedBitrateKbps(baseKbps) + '}';
      client.send({ data: jsonResponse(200, 'OK', body) }).catch(() => {});
      return false;
    }
    if (path === '/api/gop') {
      const v: number = Number(queryParam(req.query, 'v'));
      if (!post || !isFinite(v) || v <= 0) {
        client.send({ data: jsonResponse(400, 'Bad Request', '{"error":"need v"}') }).catch(() => {});
        return false;
      }
      const ok: boolean = ctl !== null ? ctl.setGop(v) : false;
      client.send({ data: jsonResponse(200, 'OK', '{"ok":' + ok + ',"gop":' + v + '}') }).catch(() => {});
      return false;
    }
    if (path === '/api/fps' || path === '/api/fixedfps') {
      const v: number = Number(queryParam(req.query, 'v'));
      if (!post || !isFinite(v) || v < 0) {
        client.send({ data: jsonResponse(400, 'Bad Request', '{"error":"need v"}') }).catch(() => {});
        return false;
      }
      const fixed: boolean = path === '/api/fixedfps';
      const ok: boolean = ctl !== null ? ctl.setFps(v, fixed) : false;
      client.send({ data: jsonResponse(200, 'OK', '{"ok":' + ok + ',"fps":' + v + '}') }).catch(() => {});
      return false;
    }
    if (path === '/api/resolution' || path === '/api/cycle-resolution') {
      let w: number = Number(queryParam(req.query, 'w'));
      let h: number = Number(queryParam(req.query, 'h'));
      if (!post || !isFinite(w) || !isFinite(h) || w <= 0 || h <= 0) {
        client.send({ data: jsonResponse(400, 'Bad Request', '{"error":"need w and h"}') }).catch(() => {});
        return false;
      }
      const ok: boolean = ctl !== null ? ctl.setResolution(Math.floor(w), Math.floor(h)) : false;
      client.send({ data: jsonResponse(200, 'OK', '{"ok":' + ok + ',"resolution":"' +
        Math.floor(w) + 'x' + Math.floor(h) + '"}') }).catch(() => {});
      return false;
    }
    if (path === '/api/audio') {
      const on: boolean = queryParam(req.query, 'on') === '1' || queryParam(req.query, 'on') === 'true';
      if (!post) { client.send({ data: jsonResponse(405, 'Method Not Allowed', '{"error":"use POST"}') }).catch(() => {}); return false; }
      const ok: boolean = ctl !== null ? ctl.setAudio(on) : false;
      client.send({ data: jsonResponse(200, 'OK', '{"ok":' + ok + ',"audio":' + on + '}') }).catch(() => {});
      return false;
    }
    if (path === '/api/rtsp' || path === '/api/rtsp-tunnel') {
      const on: boolean = queryParam(req.query, 'on') === '1' || queryParam(req.query, 'on') === 'true';
      if (!post) { client.send({ data: jsonResponse(405, 'Method Not Allowed', '{"error":"use POST"}') }).catch(() => {}); return false; }
      const ok: boolean = ctl !== null ? ctl.setRtsp(on) : false;
      client.send({ data: jsonResponse(200, 'OK', '{"ok":' + ok + ',"rtsp":' + on + '}') }).catch(() => {});
      return false;
    }
    if (path === '/api/password' || path === '/api/reset') {
      let pwd: string = queryParam(req.query, 'pwd');
      if (path === '/api/reset') {
        pwd = '';
        for (let i = 0; i < 6; i++) { pwd += Math.floor(Math.random() * 10).toString(); }
      }
      if (!post || pwd.length < 4) {
        client.send({ data: jsonResponse(400, 'Bad Request', '{"error":"pwd too short"}') }).catch(() => {});
        return false;
      }
      const ok: boolean = ctl !== null ? ctl.setPassword(pwd) : false;
      if (ok) { this.configure(pwd); }
      client.send({ data: jsonResponse(200, 'OK',
        '{"ok":' + ok + ',"password":"' + (path === '/api/reset' ? pwd : '******') + '"}') }).catch(() => {});
      return false;
    }
    if (path === '/api/feedback') {
      // 客户端上报解码 fps；低于阈值自动降一档码率，对齐安卓自适应策略
      const fps: number = Number(queryParam(req.query, 'fps'));
      if (post && isFinite(fps) && fps > 0 && fps < 20 && ctl !== null) {
        const snapFps: Object = ctl.snapshot()['bitrate'] ?? 2000;
        const cur: number = Number(snapFps);
        if (cur > 800) { ctl.setBitrate(Math.max(800, Math.floor(cur * 0.75))); }
      }
      client.send({ data: jsonResponse(200, 'OK', '{"ok":true}') }).catch(() => {});
      return false;
    }
    if (path === '/api/force-idr') {
      const ok: boolean = ctl !== null ? ctl.forceIdr() : false;
      client.send({ data: jsonResponse(200, 'OK', '{"ok":' + ok + '}') }).catch(() => {});
      return false;
    }

    /* ══════════ T4：控制 API 收尾 ══════════ */
    if (path === '/api/clients/clear') {
      /* 服务端不持久化连接历史（connMeta 只存在线会话），所以「清空」= 断开
         所有在线观看连接并清元数据。轮询/控制连接不动，只清视频观看者。 */
      if (!post) {
        client.send({ data: jsonResponse(405, 'Method Not Allowed', '{"error":"use POST"}') }).catch(() => {});
        return false;
      }
      const cleared: number = this.connMeta.size;
      const viewers: socket.TCPSocketConnection[] = this.mp4Clients.concat(this.mjpegClients);
      for (let i = 0; i < viewers.length; i++) {
        try { viewers[i].close().catch(() => {}); } catch (e) { }
      }
      this.connMeta.clear();
      this.tunnelViewers.clear();
      client.send({ data: jsonResponse(200, 'OK', '{"ok":true,"cleared":' + cleared + '}') }).catch(() => {});
      return false;
    }
    if (path === '/api/af' && post) {
      /* 对焦模式：CameraKit setFocusMode 能力有限，CamControl.setFocus 返回
         false 时如实上报 unsupported，不假装成功（硬性约束 6）。 */
      const mode: string = queryParam(req.query, 'mode');
      const ok: boolean = ctl !== null && mode.length > 0 ? ctl.setFocus(mode) : false;
      if (ok) {
        client.send({ data: jsonResponse(200, 'OK', '{"ok":true}') }).catch(() => {});
      } else {
        client.send({ data: jsonResponse(200, 'OK',
          '{"ok":false,"unsupported":"/api/af","reason":"CameraKit 对焦模式不可用或设备不支持"}') }).catch(() => {});
      }
      return false;
    }
    if (path === '/api/quality') {
      /* T7 修正（真机 2026-11-25）：JPEG 帧源走 NV21→PixelMap→ImagePacker 本地编码，
         quality 参数真实生效（控制 CameraSvc.jpegQuality，clamp 30~95）。 */
      const v: number = Number(queryParam(req.query, 'v'));
      /* 注意：无参数时 Number('') === 0，必须按 <30 视为「读请求」，否则会把 quality 设成 30 */
      if (!post || !isFinite(v) || v < 30) {
        const cur: number = ctl !== null ? ctl.getJpegQuality() : 0;
        client.send({ data: jsonResponse(200, 'OK', '{"ok":true,"quality":' + cur + '}') }).catch(() => {});
        return false;
      }
      const ok: boolean = ctl !== null ? ctl.setJpegQuality(Math.max(30, Math.min(95, v))) : false;
      client.send({ data: jsonResponse(200, 'OK', '{"ok":' + ok + ',"quality":' + Math.max(30, Math.min(95, v)) + '}') }).catch(() => {});
      return false;
    }

    /* Android 控制台还会调到下面这些端点。本端没有对应能力，返回结构化
       unsupported（HTTP 200 + ok:false + reason）而不是 404 —— 控制台
       对 404 只会弹「请求失败」，对 ok:false + reason 能显示原因。 */
    const unsupportedReasons: Record<string, string> = {
      '/api/awb': '鸿蒙 CameraKit 无手动白平衡稳定接口',
      '/api/manual': '鸿蒙 CameraKit 无手动 ISO/快门接口',
      '/api/webrtc/enable': '鸿蒙无官方 WebRTC 栈（P2 暂缓）',
      '/api/webrtc/offer': '鸿蒙无官方 WebRTC 栈（P2 暂缓）',
      '/api/webrtc/ice': '鸿蒙无官方 WebRTC 栈（P2 暂缓）',
      '/api/behavior': '两端均无运动侦测/行为分析能力'
    };
    const unsupportedPaths: string[] = [
      '/api/awb', '/api/manual',
      '/api/webrtc/enable', '/api/webrtc/offer', '/api/webrtc/ice',
      '/api/behavior'
    ];
    if (unsupportedPaths.indexOf(path) >= 0) {
      const reason: string = unsupportedReasons[path] ?? '本设备不支持';
      client.send({ data: jsonResponse(200, 'OK',
        '{"ok":false,"unsupported":"' + path + '","reason":"' + reason + '"}') }).catch(() => {});
      return false;
    }

    client.send({ data: buildResponse(404, 'Not Found', 'text/plain', 'not found', '') }).catch(() => {});
    return false;
  }

  /** 从 POST body 里取 pwd（body 缓存在请求对象外，这里简化：从 query 兜底） */
  private parsePostPwd(req: HttpRequest, body: string): string {
    // 登录表单提交是 application/x-www-form-urlencoded，pwd=xxx
    const q: string = body.length > 0 ? body : req.query;
    return queryParam(q, 'pwd');
  }

  /**
   * 认证：Cookie 为主，**同时接受 ?token= 查询参数**（对齐 Android L451）。
   *
   * 为什么两种都要：观看者从 App 复制一条链接（含 token）直接在浏览器打开，
   * 不用手输 6 位密码；但地址栏里的凭据会进历史/Referer，所以拿到之后
   * 由 302 换成 Cookie 并跳到干净 URL（见 dispatch 里的 /login 处理）。
   */
  private checkAuth(req: HttpRequest): boolean {
    const v: string = cookieValue(req.cookies, 'camtoken');
    if (this.token.length > 0 && v === this.token) { return true; }
    const q: string = queryParam(req.query, 'token');
    return q.length > 0 && this.token.length > 0 && q === this.token;
  }

  /** 推一帧 MJPEG：边界头 + JPEG + CRLF，走发送链（保证在 HTTP 响应头之后按序写出） */
  private pushOneFrame(client: socket.TCPSocketConnection): void {
    // /stream.mp4 的客户端在 mp4Clients 里，只收 H264 分片，不要给它塞 JPEG
    if (this.mp4Clients.indexOf(client) >= 0) { return; }
    // /api/pause?on=1 原来只改了状态位，帧照样在推 —— 必须在这里真正停下来，
    // 否则对端看到的"已暂停"是假的，还在持续收流。
    if (!this.state.running) { return; }
    if (this.latestFrame.byteLength === 0) { return; }
    if (this.congested(client)) { return; }
    /* 关键：必须走 sendBytes 串行链。原实现直发，会把裸 part 抢在
       链上的 "HTTP/1.1 200 OK" 头之前送到，客户端看到 HTTP/0.9
       直接拒绝（真机 2026-11-25 实测）。 */
    this.sendBytes(client, buildMjpegPart(NetConst.BOUNDARY, this.latestFrame));
  }
}
