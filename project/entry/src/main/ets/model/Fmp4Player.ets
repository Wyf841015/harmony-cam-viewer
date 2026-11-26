/**
 * HTTP fMP4 播放器（对齐安卓 Media3 ExoPlayer 的 http/tunnel 模式）。
 * 用 ArkTS AVPlayer + XComponent surfaceId 渲染，通过 headers 带登录 Cookie。
 *
 * 除了画面比例回调，还对外上报「正在缓冲」状态：高码率流起播要预缓冲、
 * 网络抖动时会欠载暂停，这期间画面是静止/黑屏的，界面必须给用户反馈，
 * 否则看起来就是卡死。
 */
import media from '@ohos.multimedia.media';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';

const TAG: string = 'Fmp4Player';

/** 【诊断开关】网络层探针：独立拉一次 /stream.mp4，统计 5 秒内到底收到多少字节。
 *  已完成定位作用（证实「服务端发完 initSeg 就关连接」），默认关闭避免多占一路长流。 */
const DIAG_NET_PROBE: boolean = false;

export class Fmp4PlayerApi {
  private player: media.AVPlayer | null = null;
  private onVideoSize: ((w: number, h: number) => void) | null = null;
  private onBuffering: ((buffering: boolean) => void) | null = null;
  private onStall: (() => void) | null = null;
  /* 播放器实例代次：stop() 后旧实例的回调仍可能晚到（release 是异步的），
     用代次把旧实例的事件丢掉，免得把新会话的 loading 状态改错。 */
  private gen: number = 0;

  async start(surfaceId: string, url: string, cookie: string,
              onVideoSize?: (w: number, h: number) => void,
              onBuffering?: (buffering: boolean) => void,
              onStall?: () => void): Promise<void> {
    this.stop();
    const gen: number = ++this.gen;
    this.onVideoSize = onVideoSize ?? null;
    this.onBuffering = onBuffering ?? null;
    this.onStall = onStall ?? null;
    /* 记下这路流的连接参数：EOF 重连要用同一套（URL/Cookie/surface 都不变） */
    this.curUrl = url;
    this.curCookie = cookie;
    this.curSurfaceId = surfaceId;
    this.eofCount = 0;
    this.lastEofAt = 0;

    const alive = (): boolean => gen === this.gen;
    const notifyBuf = (b: boolean): void => {
      if (!alive()) { return; }
      this.bufNow = b;
      const cb = this.onBuffering;
      if (cb !== null) { cb(b); }
    };

    try {
      const p: media.AVPlayer = await media.createAVPlayer();
      if (!alive()) {
        /* start 期间又被 stop 了（快速切协议/退出页面），这个实例直接扔掉 */
        try { p.release(); } catch (e) { /* 已释放 */ }
        return;
      }
      this.player = p;
      p.on('stateChange', (state: string) => {
        if (!alive()) { return; }
        hilog.info(0x0000, TAG, 'state=%{public}s', state);
        if (state === 'completed') {
          /* 【诊断】播完是「真到流末尾」还是 AVPlayer 认为 EOF */
          hilog.warn(0x0000, TAG,
            'completed: cur=%{public}d dur=%{public}d',
            Math.round(p.currentTime), Math.round(p.duration));
          /* 直播流不存在「正常播完」：completed 只可能是服务端收尾了连接
             （空闲唤醒/编码器重建）。补上安卓 ExoPlayer 的重连行为，
             否则画面永远停在最后一帧。 */
          notifyBuf(true);
          this.scheduleEofReconnect(p, gen);
        }
        if (state === 'initialized') {
          // 显式等比缩放（信箱式留黑边），避免铺满裁剪导致"画面被放大"
          p.videoScaleType = media.VideoScaleType.VIDEO_SCALE_TYPE_FIT;
          /* 用记下来的 surfaceId：EOF 重连走的是同一个播放器实例，
             surfaceId 是局部参数，重连时已经不在作用域里了 */
          p.surfaceId = this.curSurfaceId;
          p.prepare().catch((e: BusinessError) => {
            hilog.error(0x0000, TAG, 'prepare fail: %{public}s', JSON.stringify(e));
          });
        } else if (state === 'prepared') {
          hilog.info(0x0000, TAG, 'prepared: video=%{public}dx%{public}d dur=%{public}d',
            p.width, p.height, p.duration);
          if (p.width > 0 && p.height > 0 && this.onVideoSize !== null) {
            this.onVideoSize(p.width, p.height);
          }
          p.play().catch((e: BusinessError) => {
            hilog.error(0x0000, TAG, 'play fail: %{public}s', JSON.stringify(e));
          });
        } else if (state === 'playing') {
          /* 兜底：某些机型起播只走 stateChange、不发 BUFFERING_END */
          notifyBuf(false);
          this.startDiag(p);
        } else if (state === 'stopped' || state === 'released' || state === 'error') {
          notifyBuf(false);
        }
      });
      /* 缓冲事件：起播预缓冲、以及播放中欠载都会走到这里。
         BUFFERING_START/END 是「当前是否在等数据」的权威信号。 */
      p.on('bufferingUpdate', (infoType: media.BufferingInfoType, value: number) => {
        if (!alive()) { return; }
        if (infoType === media.BufferingInfoType.BUFFERING_START) {
          hilog.info(0x0000, TAG, 'buffering start (cached=%{public}dms)', value);
          notifyBuf(true);
        } else if (infoType === media.BufferingInfoType.BUFFERING_END) {
          hilog.info(0x0000, TAG, 'buffering end (cached=%{public}dms)', value);
          notifyBuf(false);
        } else if (infoType === media.BufferingInfoType.CACHED_DURATION) {
          hilog.debug(0x0000, TAG, 'cached duration=%{public}dms', value);
        }
      });
      p.on('error', (err: BusinessError) => {
        if (!alive()) { return; }
        hilog.error(0x0000, TAG, 'AVPlayer error: %{public}s', JSON.stringify(err));
        notifyBuf(false);
      });
      // headers 带 Cookie：/stream.mp4 有访问认证，不带会拿到登录页 HTML
      const headers: Record<string, string> = cookie.length > 0 ? { 'Cookie': cookie } : {};
      const src: media.MediaSource = media.createMediaSourceWithUrl(url, headers);
      /* 缓冲策略对齐安卓端 ExoPlayer 的默认 LoadControl（ClientActivity.kt:4202
         用的是 `ExoPlayer.Builder(this).build()`，没有自定义参数）：
           minBufferMs / maxBufferMs          = 50s / 50s  → 读多远
           bufferForPlaybackMs                = 2.5s       → 攒够多久才起播
           bufferForPlaybackAfterRebufferMs   = 5s         → 卡过之后恢复的门槛
         鸿蒙这边的坑：`preferredBufferDuration` 是**读缓冲大小**，不是起播水位线，
         起播/重缓冲门槛要用 `preferredBufferDurationForPlaying`（API 18+）。 */
      /* 起播到首帧之前的等待也计入「缓冲中」 */
      notifyBuf(true);
      if (DIAG_NET_PROBE) { this.probeNet(url, cookie); }
      await p.setMediaSource(src, this.strategy());
    } catch (e) {
      hilog.error(0x0000, TAG, 'start fail: %{public}s', JSON.stringify(e));
      notifyBuf(false);
    }
  }

  private diagTimer: number = -1;
  /* ── 直播流 EOF 自动重连 ──
     服务端 /stream.mp4 在两种情况下会主动收尾连接（发完初始化段就关）：
       1. 观看端连上时服务端处于空闲停摄，唤醒过程会重建编码器；
       2. 切分辨率/码率/镜头导致编码器重建（streamGeneration++）。
     安卓 ExoPlayer 内置重试，所以能「断一下自己连回来」；AVPlayer 收到 EOF
     只会进 completed，不重连就永远停在最后一帧。这里补齐重连。 */
  private curUrl: string = '';
  private curCookie: string = '';
  private curSurfaceId: string = '';
  private eofTimer: number = -1;
  private eofCount: number = 0;
  private lastEofAt: number = 0;

  private strategy(): media.PlaybackStrategy {
    /* 对齐 ExoPlayer 默认 LoadControl：读缓冲 5s + 起播水位 2.5s。
       （实测读缓冲给 20s 更差：起播即把缓存排空） */
    return {
      preferredBufferDuration: 5,
      preferredBufferDurationForPlaying: 2.5,
      showFirstFrameOnPrepare: false
    };
  }

  /**
   * EOF 后重连：reset → setMediaSource → prepare。
   * 不销毁播放器/surface，画面不会闪黑，只是短暂停一帧。
   * 退避策略：连续 EOF 递增（250ms 起、上限 3s）；间隔超过 5s 说明上次真播起来了，计数归零。
   */
  private scheduleEofReconnect(p: media.AVPlayer, gen: number): void {
    if (this.eofTimer >= 0) { return; }
    const now: number = Date.now();
    this.eofCount = (now - this.lastEofAt < 5000) ? this.eofCount + 1 : 1;
    this.lastEofAt = now;
    const delay: number = this.eofCount <= 2 ? 250 : Math.min(3000, 250 * this.eofCount);
    hilog.warn(0x0000, TAG, '流被服务端收尾，%{public}dms 后重连（第 %{public}d 次）',
      delay, this.eofCount);
    this.eofTimer = setTimeout(() => {
      this.eofTimer = -1;
      if (gen !== this.gen || this.player !== p) { return; }
      const headers: Record<string, string> = this.curCookie.length > 0
        ? { 'Cookie': this.curCookie } : {};
      try {
        /* 只做 reset + setMediaSource：prepare() 由 stateChange('initialized')
           统一发起。这里再调一次会和状态机里的 prepare 撞车（5400102）。 */
        p.reset().then(() => {
          if (gen !== this.gen || this.player !== p) { return; }
          const src: media.MediaSource = media.createMediaSourceWithUrl(this.curUrl, headers);
          return p.setMediaSource(src, this.strategy());
        }).catch((e: BusinessError) => {
          hilog.error(0x0000, TAG, 'EOF 重连失败: %{public}s', JSON.stringify(e));
        });
      } catch (e) {
        hilog.error(0x0000, TAG, 'EOF 重连异常: %{public}s', JSON.stringify(e));
      }
    }, delay);
  }

  /**
   * 【诊断】网络层探针：用独立的 http 请求拉同一路 /stream.mp4，
   * 统计 5 秒内收到的字节数与分片数、以及服务端是否提前断开。
   *
   * 用途：判断「AVPlayer prepared 后立刻 completed」到底是
   *   (a) TCP 上根本没有后续数据（服务端发完 initSeg 就关连接），还是
   *   (b) 数据一直在到，但 AVPlayer 因为 duration=-1 不肯继续播。
   */
  private probeNet(url: string, cookie: string): void {
    let bytes: number = 0;
    let chunks: number = 0;
    let ended: boolean = false;
    const req = http.createHttp();
    const header: Record<string, string> = cookie.length > 0 ? { 'Cookie': cookie } : {};
    req.on('dataReceive', (d: ArrayBuffer) => { bytes += d.byteLength; chunks++; });
    req.on('dataEnd', () => { ended = true; });
    req.requestInStream(url, {
      method: http.RequestMethod.GET,
      header: header,
      connectTimeout: 6000,
      readTimeout: 8000
    }).catch(() => { /* 直播流很正常：destroy 时必然报错 */ });
    setTimeout(() => {
      hilog.warn(0x0000, TAG, 'NETPROBE 5s: bytes=%{public}d chunks=%{public}d serverClosed=%{public}s',
        bytes, chunks, ended ? 'yes' : 'no');
      try { req.destroy(); } catch (e) { /* 已销毁 */ }
    }, 5000);
  }
  /* 位置看门狗：上一采样位置与连续零增长次数 */
  private diagLastCur: number = -1;
  private diagStallCount: number = 0;
  /* 当前是否在缓冲（缓冲期位置本来就不动，不能算卡死） */
  private bufNow: boolean = false;
  /* 旧版服务端的 moov 没有 mehd，AVPlayer 会把直播流当成
     「时长 = 起播缓冲」的点播文件，播到认知的 EOF 就冻结（画面停在最后一帧）。
     这里每秒盯一次播放位置：不在缓冲、位置连续 4 秒零增长就回调 onStall，
     由上层重载换新连接。服务端加上 mehd 后理论上不会再触发，留作兜底。 */
  private startDiag(p: media.AVPlayer): void {
    if (this.diagTimer >= 0) { clearInterval(this.diagTimer); }
    this.diagLastCur = -1;
    this.diagStallCount = 0;
    this.diagTimer = setInterval(() => {
      if (this.player !== p) { clearInterval(this.diagTimer); this.diagTimer = -1; return; }
      try {
        if (this.bufNow) { this.diagStallCount = 0; return; }
        const cur: number = Math.round(p.currentTime);
        const durMs: number = Math.round(p.duration);
        /* AVPlayer 不认 mehd，会把直播流按「已收到的内容」推算成一个有限时长
           （实测 2.6~3.8 秒）。playhead 触到这个认知末尾就冻住 —— 这是典型的
           「到 EOF」特征，跟网络抖动无关，应该立刻重连而不是傻等。 */
        const atEof: boolean = durMs > 0 && cur >= durMs - 250;
        if (cur !== this.diagLastCur) {
          this.diagLastCur = cur;
          this.diagStallCount = 0;
        } else {
          this.diagStallCount++;
          /* 到 EOF 只等 1 秒；其它原因的位置冻结给 4 秒观察窗 */
          const limit: number = atEof ? 1 : 4;
          if (this.diagStallCount === limit) {
            hilog.warn(0x0000, TAG,
              'stall: cur=%{public}d dur=%{public}d frozen (state=%{public}s) atEof=%{public}s',
              cur, durMs, p.state, atEof ? 'yes' : 'no');
            if (atEof) {
              /* 原地重连：reset 后重新拉流，surface 不重建，画面不闪黑 */
              this.scheduleEofReconnect(p, this.gen);
              this.diagStallCount = 0;
            } else {
              const cb = this.onStall;
              if (cb !== null) { cb(); }
            }
          }
        }
      } catch (e) { /* 播放器已释放 */ }
    }, 1000);
  }

  stop(): void {
    this.gen++;
    if (this.diagTimer >= 0) { clearInterval(this.diagTimer); this.diagTimer = -1; }
    if (this.eofTimer >= 0) { clearTimeout(this.eofTimer); this.eofTimer = -1; }
    this.eofCount = 0;
    const p = this.player;
    this.player = null;
    this.onVideoSize = null;
    this.onBuffering = null;
    this.onStall = null;
    if (p === null) return;
    try {
      p.reset();
      p.release();
    } catch (e) {
      hilog.warn(0x0000, TAG, 'stop: %{public}s', JSON.stringify(e));
    }
  }
}
