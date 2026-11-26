/**
 * WebRTC 接收端封装（@ohos/webrtc，Apache-2.0 / WebRTC 上游 BSD-3-Clause）。
 *
 * 与安卓端 WebRtcClient.kt 对接同一套信令协议：
 *   POST {base}/api/webrtc/offer  {"sdp": "..."} → {"answer": "..."}
 *   POST {base}/api/webrtc/ice    {"candidate", "sdpMid", "sdpMLineIndex"}
 *   GET  {base}/api/webrtc/ice    → 服务端候选数组（trickle，需轮询）
 * 客户端是 offer 方，只收流（video/audio 各一个 recvonly transceiver）。
 *
 * 渲染：远端 VideoTrack 交给 VideoRenderController.setVideoTrack()，
 * 控制器挂在 Watch 页的 XComponent(SURFACE) 上。
 */
import webrtc from '@ohos/webrtc';
import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Log } from '../common/Log';

const TAG: string = 'WebRtcPlayer';

/** 播放状态，供页面显示提示 */
export type WebRtcState = 'idle' | 'connecting' | 'connected' | 'playing' | 'failed' | 'closed';

export interface WebRtcCallbacks {
  onState: (state: WebRtcState, detail: string) => void;
  /** 收到远端视频轨：页面把 track 交给 VideoRenderController */
  onVideoTrack: (track: webrtc.MediaStreamTrack) => void;
}

interface IceCandidateBody {
  candidate: string;
  sdpMid: string;
  sdpMLineIndex: number;
}

interface RemoteIceItem {
  candidate?: string;
  sdpMid?: string;
  sdpMLineIndex?: number;
}

/** SDK 的 RTCStats 只声明了基础字段，实际 inbound-rtp 统计里带 framesDecoded。
    用子类型断言读取（ArkTS 禁用 unknown/any）。 */
interface InboundRtpStats extends webrtc.RTCStats {
  framesDecoded?: number;
}

export class WebRtcPlayerApi {
  private factory: webrtc.PeerConnectionFactory | null = null;
  private pc: webrtc.RTCPeerConnection | null = null;

  private base: string = '';
  private cookie: string = '';
  private req: http.HttpRequest | null = null;

  private state: WebRtcState = 'idle';
  private cb: WebRtcCallbacks | null = null;

  /** 本轮连接是否已停止（防止异步回调在 stop 之后继续工作） */
  private running: boolean = false;
  /** HTTP 请求串行链：一个 HttpRequest 实例不能并发 request（offer/ICE 轮询/
      候选投递会同时发生），并发会导致回调错配或抛异常。用 Promise 链排队。 */
  private httpChain: Promise<void> = Promise.resolve();
  /** 本地 ICE 待发送队列 + 发送定时器（串行，避免安卓端并发丢候选的问题） */
  private iceOutQueue: IceCandidateBody[] = [];
  private iceSendTimer: number = -1;
  /** 服务端 ICE 轮询定时器 */
  private icePollTimer: number = -1;
  private icePollMiss: number = 0;
  /** answer/setRemote 完成前到达的服务端候选，先缓存 */
  private pendingRemoteIce: IceCandidateBody[] = [];
  /** 已投递过的远端候选（服务端返回的是全量列表，不去重会每秒重复 add） */
  private seenRemoteIce: Set<string> = new Set<string>();
  /** ICE 失败自动重建次数 */
  private retryCount: number = 0;
  private static readonly MAX_RETRY: number = 3;

  constructor() {
    try {
      this.req = http.createHttp();
    } catch (e) {
      Log.warn(TAG, 'createHttp 失败: ' + JSON.stringify(e));
    }
  }

  /**
   * 启动 WebRTC 接收。
   * @param base    服务端地址（normalizeHost 后的 http/https 根）
   * @param cookie  登录 cookie（信令端点要认证）
   */
  start(base: string, cookie: string, cb: WebRtcCallbacks): void {
    this.stop();
    this.base = base;
    this.cookie = cookie;
    this.cb = cb;
    this.running = true;
    this.retryCount = 0;
    this.negotiate();
  }

  /** 建立一次 PeerConnection 并完成 offer/answer 协商 */
  private negotiate(): void {
    if (!this.running) { return; }
    this.emit('connecting', '正在建立 WebRTC 连接…');

    try {
      if (this.factory === null) {
        this.factory = new webrtc.PeerConnectionFactory();
      }
      const config: webrtc.RTCConfiguration = {
        iceServers: [
          { urls: 'stun:stun.l.google.com:19302' },
          { urls: 'stun:stun.miwifi.com' }
        ]
      };
      const pc: webrtc.RTCPeerConnection = this.factory.createPeerConnection(config);
      this.pc = pc;

      /* 只收流：视频 + 音频各一个 recvonly transceiver（与安卓端一致） */
      pc.addTransceiver('video', { direction: 'recvonly' });
      pc.addTransceiver('audio', { direction: 'recvonly' });

      pc.ontrack = (ev: webrtc.RTCTrackEvent): void => {
        if (!this.running) { return; }
        const track: webrtc.MediaStreamTrack = ev.track;
        if (track.kind === 'video') {
          Log.info(TAG, '收到远端视频轨');
          if (this.cb !== null) { this.cb.onVideoTrack(track); }
          /* 轨到达不代表媒体已通（ICE 可能仍在打洞），文案保持中性，
             真正连通由 oniceconnectionstatechange 的 connected 报"已连接" */
          this.emit('playing', '正在接收视频…');
        } else {
          Log.info(TAG, '收到远端音频轨');
        }
      };

      pc.onicecandidate = (ev: webrtc.RTCPeerConnectionIceEvent): void => {
        if (!this.running || ev.candidate === undefined || ev.candidate === null) { return; }
        const c: webrtc.RTCIceCandidate = ev.candidate;
        this.queueIce({
          candidate: c.candidate,
          sdpMid: c.sdpMid !== undefined ? c.sdpMid : '',
          sdpMLineIndex: c.sdpMLineIndex !== undefined ? c.sdpMLineIndex : 0
        });
      };

      pc.oniceconnectionstatechange = (): void => {
        if (!this.running) { return; }
        const s: string = pc.iceConnectionState;
        Log.info(TAG, 'ICE 状态: ' + s);
        if (s === 'connected' || s === 'completed') {
          this.emit('connected', 'WebRTC 已连接');
        } else if (s === 'disconnected') {
          this.emit('connecting', '连接中断，重连中…');
        } else if (s === 'failed') {
          if (this.autoRetry()) { return; }
          /* 公网/移动网络下 STUN 打洞可能始终不通，给出可操作的建议 */
          this.emit('failed', 'WebRTC 直连失败（网络不通或对方未开 WebRTC），建议改用「隧道」模式');
        } else if (s === 'closed') {
          this.emit('closed', '连接已关闭');
        }
      };

      /* offer/answer 是异步 Promise 链，全部检查 running 防止 stop 后继续 */
      this.doOffer(pc);
    } catch (e) {
      this.emit('failed', '创建 PeerConnection 失败: ' + this.errText(e));
    }
  }

  /** 创建 offer → 发信令 → 收 answer → setRemote → 启动远端 ICE 轮询 */
  private async doOffer(pc: webrtc.RTCPeerConnection): Promise<void> {
    try {
      const offer: webrtc.RTCSessionDescriptionInit = await pc.createOffer();
      if (!this.running || this.pc !== pc) { return; }
      await pc.setLocalDescription(offer);
      if (!this.running || this.pc !== pc) { return; }

      this.emit('connecting', '发送 offer…');
      const offerSdp: string = offer.sdp !== undefined ? offer.sdp : '';
      const answer: string | null = await this.requestOffer(offerSdp);
      if (!this.running || this.pc !== pc) { return; }
      if (answer === null) {
        /* 服务端刚开 WebRTC 时 PeerConnectionFactory 尚在初始化，头几次 offer
           会返回 500（onOffer 里 factory 未就绪 → null）。延迟重建重试，
           避免用户第一次连接必失败。实测中首连 500、第二次即成功。 */
        if (this.retryLater('服务端未返回 answer')) { return; }
        this.emit('failed', '服务端未返回 answer（确认已开启 WebRTC 通道）');
        return;
      }

      await pc.setRemoteDescription({ type: 'answer', sdp: answer });
      if (!this.running || this.pc !== pc) { return; }

      /* 补加 answer 之前就到达的服务端候选 */
      const early: IceCandidateBody[] = this.pendingRemoteIce;
      this.pendingRemoteIce = [];
      for (const c of early) {
        try { await pc.addIceCandidate(c); } catch (e) { Log.warn(TAG, '补加早期 ICE 失败'); }
      }

      Log.info(TAG, 'offer/answer 完成，开始 ICE 轮询');
      this.startIcePoll();
    } catch (e) {
      if (this.running) { this.emit('failed', '协商失败: ' + this.errText(e)); }
    }
  }

  /** 重建 PeerConnection 并保持重试计数（ ICE 失败 / offer 失败共用） */
  private rebuild(): void {
    const base: string = this.base;
    const cookie: string = this.cookie;
    const cb: WebRtcCallbacks | null = this.cb;
    const keep: number = this.retryCount;
    this.stop();
    if (cb !== null && base.length > 0) {
      this.start(base, cookie, cb);
      /* start 里会清零计数，这里恢复，避免无限重试 */
      this.retryCount = keep;
    }
  }

  /** ICE 失败自动重建，最多 3 次 */
  private autoRetry(): boolean {
    if (this.retryCount >= WebRtcPlayerApi.MAX_RETRY) { return false; }
    this.retryCount++;
    Log.warn(TAG, 'ICE 失败，重建第 ' + this.retryCount + ' 次');
    this.emit('connecting', '连接中断，正在重连（' + this.retryCount + '/3）…');
    this.rebuild();
    return true;
  }

  /** offer 失败（服务端初始化窗口）延迟 1.2 秒重建，最多 3 次 */
  private retryLater(reason: string): boolean {
    if (this.retryCount >= WebRtcPlayerApi.MAX_RETRY) { return false; }
    this.retryCount++;
    Log.warn(TAG, reason + '，延迟重建第 ' + this.retryCount + ' 次');
    this.emit('connecting', '服务端启动中，正在重试（' + this.retryCount + '/3）…');
    setTimeout(() => {
      if (this.running) { this.rebuild(); }
    }, 1200);
    return true;
  }

  /** 本地候选入队，由定时器串行投递 */
  private queueIce(c: IceCandidateBody): void {
    this.iceOutQueue.push(c);
    if (this.iceSendTimer >= 0) { return; }
    this.iceSendTimer = setInterval(() => {
      const item: IceCandidateBody | undefined = this.iceOutQueue.shift();
      if (item === undefined) {
        if (this.iceSendTimer >= 0) { clearInterval(this.iceSendTimer); }
        this.iceSendTimer = -1;
        return;
      }
      this.postIce(item);
    }, 100);
  }

  /** 轮询服务端候选（trickle），对齐安卓端 1 秒间隔 / 60 次超时 */
  private startIcePoll(): void {
    if (this.icePollTimer >= 0) { clearInterval(this.icePollTimer); }
    this.icePollMiss = 0;
    this.icePollTimer = setInterval(() => {
      if (!this.running) { return; }
      this.getRemoteIce().then((list: RemoteIceItem[]) => {
        if (!this.running) { return; }
        if (list.length > 0) {
          this.icePollMiss = 0;
          for (const it of list) {
            const c: IceCandidateBody = {
              candidate: typeof it.candidate === 'string' ? it.candidate as string : '',
              sdpMid: typeof it.sdpMid === 'string' ? it.sdpMid as string : '',
              sdpMLineIndex: typeof it.sdpMLineIndex === 'number' ? it.sdpMLineIndex as number : 0
            };
            if (c.candidate.length === 0 || this.seenRemoteIce.has(c.candidate)) { continue; }
            this.seenRemoteIce.add(c.candidate);
            const pcNow: webrtc.RTCPeerConnection | null = this.pc;
            if (pcNow === null || pcNow.remoteDescription === undefined || pcNow.remoteDescription === null) {
              this.pendingRemoteIce.push(c);
            } else {
              pcNow.addIceCandidate(c).catch(() => { Log.warn(TAG, 'addIceCandidate 失败'); });
            }
          }
        } else {
          this.icePollMiss++;
          if (this.icePollMiss > 60) {
            // 与 ICE failed 一致：先自动重建，次数用尽才报失败，
            // 否则公网偶发候选丢失就直接判死，用户体验差。
            this.stopPoll();
            if (!this.autoRetry()) {
              this.emit('failed', 'ICE 超时（服务端未返回候选），建议改用隧道模式');
            }
          }
        }
      }).catch(() => { /* 网络抖动，下一轮继续 */ });
    }, 1000);
  }

  private stopPoll(): void {
    if (this.icePollTimer >= 0) { clearInterval(this.icePollTimer); }
    this.icePollTimer = -1;
    if (this.iceSendTimer >= 0) { clearInterval(this.iceSendTimer); }
    this.iceSendTimer = -1;
  }

  /** 累计解码帧数：从 inbound-rtp 统计里取 framesDecoded，
      供播放页上报给服务端驱动自适应码率。WebRTC 不经过 native 解码器，
      native.stats() 恒为 0，必须走这里。 */
  async decodedFrames(): Promise<number> {
    const pcNow: webrtc.RTCPeerConnection | null = this.pc;
    if (pcNow === null) { return 0; }
    if (!this.running) { return 0; }
    try {
      const report: webrtc.RTCStatsReport = await pcNow.getStats();
      let frames: number = 0;
      report.stats.forEach((value: webrtc.RTCStats): void => {
        if (value.type === 'inbound-rtp') {
          const stat = value as InboundRtpStats;
          if (stat.framesDecoded !== undefined) { frames += stat.framesDecoded; }
        }
      });
      return frames;
    } catch (e) {
      return 0;
    }
  }

  /** 停止播放并释放 PeerConnection（不销毁 factory，复用避免重复加载 so） */
  stop(): void {
    this.running = false;
    this.stopPoll();
    this.iceOutQueue = [];
    this.pendingRemoteIce = [];
    this.seenRemoteIce.clear();
    try {
      if (this.pc !== null) {
        this.pc.close();
        this.pc = null;
      }
    } catch (e) {
      Log.warn(TAG, 'close pc 失败: ' + this.errText(e));
    }
    this.state = 'idle';
  }

  /** 页面退出时彻底释放 */
  destroy(): void {
    this.stop();
    this.factory = null;
    this.cb = null;
    if (this.req !== null) {
      try { this.req.destroy(); } catch (e) { /* ignore */ }
      this.req = null;
    }
  }

  private emit(state: WebRtcState, detail: string): void {
    this.state = state;
    Log.info(TAG, 'state=' + state + ' detail=' + detail);
    if (this.cb !== null) { this.cb.onState(state, detail); }
  }

  private errText(e: Object): string {
    const be = e as BusinessError;
    if (be !== null && be !== undefined && typeof be.message === 'string') { return be.message; }
    if (e instanceof Error) { return e.message; }
    return String(e);
  }

  /** POST /api/webrtc/offer → answer SDP */
  private async requestOffer(sdp: string): Promise<string | null> {
    try {
      const body: string = JSON.stringify({ sdp: sdp });
      const resp: string = await this.request(http.RequestMethod.POST, '/api/webrtc/offer', body);
      const obj: Object = JSON.parse(resp) as Object;
      const rec = obj as Record<string, Object>;
      const answer: Object | undefined = rec['answer'];
      if (typeof answer === 'string' && (answer as string).length > 0) { return answer as string; }
      return null;
    } catch (e) {
      Log.error(TAG, 'requestOffer 失败: ' + this.errText(e));
      return null;
    }
  }

  /** POST /api/webrtc/ice */
  private async postIce(c: IceCandidateBody): Promise<void> {
    try {
      await this.request(http.RequestMethod.POST, '/api/webrtc/ice', JSON.stringify(c));
    } catch (e) {
      Log.warn(TAG, 'postIce 失败: ' + this.errText(e));
    }
  }

  /** GET /api/webrtc/ice → 服务端候选数组 */
  private async getRemoteIce(): Promise<RemoteIceItem[]> {
    try {
      const resp: string = await this.request(http.RequestMethod.GET, '/api/webrtc/ice', '');
      const arr: Object = JSON.parse(resp) as Object;
      if (!Array.isArray(arr)) { return []; }
      const out: RemoteIceItem[] = [];
      for (const item of arr as Object[]) {
        const o = item as RemoteIceItem;
        if (o !== null && o !== undefined) { out.push(o); }
      }
      return out;
    } catch (e) {
      return [];
    }
  }

  /** 统一 HTTP：带登录 cookie，超时 6 秒。
      通过 httpChain 串行化：HttpResponse 的结果保存在链内传递，任何一个请求
      失败只影响自己，不会让后续请求永远卡在 rejected 链上。 */
  private request(method: http.RequestMethod, path: string, body: string): Promise<string> {
    const task: Promise<string> = this.httpChain.then(async (): Promise<string> => {
      if (this.base.length === 0) { throw new Error('未设置服务端地址'); }
      if (this.req === null) { this.req = http.createHttp(); }
      const header: Record<string, string> = { 'Content-Type': 'application/json' };
      if (this.cookie.length > 0) { header['Cookie'] = this.cookie; }
      const options: http.HttpRequestOptions = {
        method: method,
        header: header,
        extraData: body.length > 0 ? body : undefined,
        connectTimeout: 6000,
        readTimeout: 6000
      };
      const resp: http.HttpResponse = await this.req.request(this.base + path, options);
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        const errBody: string = typeof resp.result === 'string' ? resp.result as string : '';
        Log.error(TAG, 'HTTP ' + resp.responseCode + ' ' + path + ' body=' + errBody);
        throw new Error('HTTP ' + resp.responseCode + ' ' + errBody);
      }
      return typeof resp.result === 'string' ? resp.result as string : '';
    });
    // 无论本请求成功失败，链都恢复为 fulfilled，避免一颗老鼠屎坏一锅汤
    this.httpChain = task.then(() => {}, () => {});
    return task;
  }
}
