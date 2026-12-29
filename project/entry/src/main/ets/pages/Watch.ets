import { router } from '@kit.ArkUI';
import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { promptAction } from '@kit.ArkUI';
import { CamApi, CamState } from '../model/CamApi';
import { ControlPanel, CtrlTab } from '../components/ControlPanel';
import { saveSnapshot } from '../model/SnapshotUtil';
import { Recorder } from '../model/Recorder';
import { SaveResult } from '../model/GallerySaver';
import { NativePlayerApi, PlayerProtocol } from '../model/NativePlayer';
import { TlsSettings } from '../model/TlsSettings';
import { Fmp4PlayerApi } from '../model/Fmp4Player';
import { WebRtcPlayerApi, WebRtcState } from '../model/WebRtcPlayer';
import webrtc, { VideoRenderController, ScalingMode } from '@ohos/webrtc';
import { FS, RD, SP, MOTION, ThemeStore, ON_IMAGE } from '../common/Theme';
import { AppIcon } from '../components/Icon';
import { IconButton } from '../components/Ui';
import { readInsets as readWindowInsets } from '../common/Insets';

const TAG = 'Watch';

/**
 * HTTP 完整流（/stream.mp4）的播放通路开关。
 *
 * true  → native 自解封装 fMP4（mp4_demuxer.cpp）后喂 AVCodec 硬解。
 *         服务端的 moov 是 mvhd.duration=0 的分片流，AVPlayer 播到自算末尾
 *         （实测 ~21s）就 completed 冻结；native 自己按 tfdt/trun 累计时长，
 *         没有这个陷阱，起播水位也能自己控制。
 * false → 回退到系统 AVPlayer（Fmp4Player.ets）。native 侧出问题时可临时切回来，
 *         不用动 C++ 代码。
 */
const NATIVE_HTTP: boolean = true;

interface HostPortRtsp {
  host: string;
  port: number;
  rtspPort: number;
}

/** 画面显示尺寸（vp） */
interface ViewBox {
  w: number;
  h: number;
}

/**
 * 原生观看页（对标 Android ClientActivity.buildPlayerUi）。
 *
 * 画面：完全原生，无 WebView。XComponent(SURFACE) 作为统一渲染面：
 *   · rtsp   8554 原生 RTSP/RTP → H264 硬解（C++）
 *   · tunnel 8080 RTSP-over-HTTP 隧道 → H264 硬解（C++）
 *   · mjpeg  /video 原生 MJPEG 解码（C++）
 *   · http   /stream.mp4 fMP4（ArkTS AVPlayer）
 *   · webrtc WebRTC offer/answer + ICE 收流（@ohos/webrtc）
 * 界面/数据：顶栏、底栏、4 Tab 菜单、手势、状态轮询、遥控、快照、录像、重连，全部原生。
 */
@Entry
@Component
struct Watch {
  @State ready: boolean = false;
  @State loadErr: string = '';
  @State fullscreen: boolean = false;
  @State showBar: boolean = true;
  @State statusText: string = '连接中…';
  @State infoText: string = '-- · -- · --';
  @State labelText: string = '';
  @State showPanel: boolean = false;
  @State panelTab: CtrlTab = 'device';
  @State fitMode: boolean = true;
  @State curState: CamState | null = null;
  @State recording: boolean = false;
  @State mirrorView: boolean = false;
  @State digitalZoom: number = 1;
  @State topInset: number = 0;
  @State bottomInset: number = 0;
  /** 底部工具栏实测高度（vp）。面板要靠它让开，写死数值一改按钮高度就不对了 */
  @State barH: number = 0;
  /** 顶栏实测高度（vp，含顶部避让） */
  @State topBarH: number = 0;
  /** 页面可用高度（vp），用来算面板能占多少 */
  @State pageH: number = 0;
  /** 页面可用宽度（vp），横屏面板宽度要按官方规范压到 480vp 以内 */
  @State pageW: number = 0;
  @State videoAspect: number = 0; // 视频宽高比，0=未知（按 16:9 兜底）
  /** 画面可用区（vp），用于按视频比例计算显示尺寸，避免整幅拉伸 */
  @State stageW: number = 0;
  @State stageH: number = 0;
  /** 正在等数据（起播预缓冲 / 播放中欠载）。fMP4 走 AVPlayer，必须显式反馈 */
  @State buffering: boolean = false;
  /** 缓冲超过 8s 才置 true，用于追加「网络较慢」的说明，避免一上来就报慢 */
  @State bufSlow: boolean = false;

  private xcController: XComponentController = new XComponentController();
  private nativePlayer: NativePlayerApi = new NativePlayerApi();
  private fmp4Player: Fmp4PlayerApi = new Fmp4PlayerApi();
  /* WebRTC 用独立的渲染控制器（继承 XComponentController），不能直接复用 native 的 */
  private webrtcController: VideoRenderController = new VideoRenderController();
  private webrtcPlayer: WebRtcPlayerApi = new WebRtcPlayerApi();
  /** XComponent 实际挂载的 controller：webrtc 走 webrtcController，其余走 xcController */
  private activeController: XComponentController = this.xcController;
  private surfaceReady: boolean = false;

  private base: string = '';
  private cookie: string = '';
  private pwd: string = '';
  private protocol: PlayerProtocol = 'http';
  private initial: CamState | null = null;
  private pollTimer: number = -1;
  private barTimer: number = -1;
  private tapTimer: number = -1;
  private lastTapMs: number = 0;
  private reconnectCount: number = 0;
  private reconnectTimer: number = -1;
  private readonly MAX_RECONNECT: number = 5;
  /** 缓冲提示的「慢」判定定时器 */
  private slowTimer: number = -1;
  /** native 协议的首帧探测定时器 */
  private frameProbeTimer: number = -1;
  /** 看门狗/横竖屏切换后的 surface 尺寸同步、surface 重建启动定时器：
      必须保存句柄，否则页面销毁后仍会操作已释放的 XComponent 控制器 */
  private surfaceSyncTimer: number = -1;
  private surfaceStartTimer: number = -1;
  /** 本次连接是否已经出过画面（决定提示文案：首次缓冲 vs 播放中卡顿） */
  private bufSeenFrame: boolean = false;
  private feedbackTick: number = 0;
  /** 静默看门狗：上一次采样的解码帧数与连续零增长次数 */
  private watchdogLastFrames: number = 0;
  private watchdogStall: number = 0;
  /** 连续拉取 /api/state 成功的次数（重连计数清零要用，防半开连接误清零） */
  private pollStreak: number = 0;
  /** 轮询防重入：上一轮还没回来就跳过这一轮（否则半开连接会把请求堆起来） */
  private polling: boolean = false;
  /** 上次上报时累计的解码帧数，用来算真实解码 fps */
  private lastDecodedFrames: number = 0;
  /** 视频原始分辨率缓存：避免每次旋转都跨 NAPI 取一次 stats() */
  private videoW: number = 0;
  private videoH: number = 0;
  /** 捏合变焦的目标倍率（松手时不能被轮询到的旧值拉回去） */
  private zoomTarget: number = 1;
  private pinchBase: number = 1;
  private lastZoomSent: number = 0;
  private win: window.Window | null = null;
  private sizeCb: ((s: window.Size) => void) | null = null;
  private avoidCb: (() => void) | null = null;
  private autoFullscreenSuppressed: boolean = false;
  private winRegistered: boolean = false;
  private lastLandscape: boolean = false;
  private api: CamApi = new CamApi();
  private recorder: Recorder = new Recorder();

  aboutToAppear(): void {
    this.setupWindow();
    /* 兜底确保 TLS 信任策略已加载：内置公共根 CA + 用户 CA / pin */
    TlsSettings.init(this.getUIContext().getHostContext() as common.Context).catch(() => {});
    const params = this.getUIContext().getRouter().getParams() as Record<string, Object>;
    if (params !== undefined && params !== null) {
      this.base = String(params['base'] ?? '');
      this.cookie = String(params['cookie'] ?? '');
      this.pwd = String(params['pwd'] ?? '');
      const proto = String(params['protocol'] ?? 'http');
      this.protocol = (proto === 'rtsp' || proto === 'tunnel' || proto === 'mjpeg' ||
        proto === 'http' || proto === 'webrtc') ? proto as PlayerProtocol : 'http';
      /* WebRTC 必须挂 VideoRenderController：它内部持有 NativeVideoRenderer，
         只有它认识远端轨；其余协议用普通 XComponentController。 */
      this.activeController = this.protocol === 'webrtc' ? this.webrtcController : this.xcController;
      const raw = String(params['state'] ?? '');
      if (raw.length > 0) {
        try {
          this.initial = JSON.parse(raw) as CamState;
          this.curState = this.initial;
          this.updateTexts(this.initial);
        } catch (e) {}
      }
    }
    this.labelText = this.deviceLabel(this.base);
    // 用状态接口给的分辨率预估画面比例，避免第一帧前默认拉伸
    if (this.curState !== null) {
      this.applyVideoAspect(this.curState.encW, this.curState.encH);
    }
    if (this.base.length > 0 && this.cookie.length > 0) {
      this.api.adopt(this.base, this.cookie);
      this.startPolling();
    }
    window.getLastWindow(this.getUIContext().getHostContext() as common.UIAbilityContext).then((w: window.Window) => {
      w.setWindowKeepScreenOn(true).catch(() => {});
    }).catch(() => {});
    /* 流中断 / 达到单段上限时自动保存已录部分，不再要求用户手动点停止 */
    this.recorder.onAbort = (reason: string) => {
      this.recording = false;
      this.getUIContext().getPromptAction().showToast({ message: '录像中断：' + reason + '，正在保存已录部分' });
      this.recorder.stop().then((r: SaveResult) => {
        this.getUIContext().getPromptAction().showToast({
          message: r.ok ? '已录部分保存到相册' : ('录像未保存：' + r.reason)
        });
      }).catch(() => {});
    };
    this.armBarTimer();
  }

  /**
   * 系统返回键：全屏时先退全屏，不直接退出播放（对齐安卓 ClientActivity.onBackPressed）。
   * 全屏状态下顶栏被自动隐藏，用户若按返回键直接回列表会以为「被踢出全屏」，
   * 先退全屏让菜单回来，再按一次才断开。
   * 返回 true = 事件已消费，不再走默认的页面返回。
   */
  onBackPress(): boolean {
    if (this.showPanel) {
      this.showPanel = false;
      this.armBarTimer();
      return true;
    }
    if (this.fullscreen) {
      window.getLastWindow(this.getUIContext().getHostContext() as common.UIAbilityContext).then((win: window.Window) => {
        if (this.lastLandscape) { this.autoFullscreenSuppressed = true; }
        this.applyFullscreen(win, false);
        this.setOrientation(win, window.Orientation.AUTO_ROTATION_RESTRICTED);
        this.armSurfaceSync(320);
        this.getUIContext().getPromptAction().showToast({ message: '已退出全屏 · 再按一次返回' });
      }).catch(() => {});
      return true;
    }
    return false;
  }

  /** 延后同步 surface 尺寸；重复触发时只保留最后一次，且句柄可清理 */
  private armSurfaceSync(delay: number): void {
    if (this.surfaceSyncTimer >= 0) { clearTimeout(this.surfaceSyncTimer); }
    this.surfaceSyncTimer = setTimeout(() => {
      this.surfaceSyncTimer = -1;
      this.syncSurfaceSize();
    }, delay);
  }

  aboutToDisappear(): void {
    window.getLastWindow(this.getUIContext().getHostContext() as common.UIAbilityContext).then((win: window.Window) => {
      win.setWindowKeepScreenOn(false).catch(() => {});
      /* 离开播放页：恢复竖屏，并把系统栏还回去，免得影响其它页面 */
      win.setPreferredOrientation(window.Orientation.PORTRAIT).catch(() => {});
      win.setWindowSystemBarEnable(['status', 'navigation']).catch(() => {});
      /* 上面只是把系统栏显示回来，图标颜色还停在播放页的「白色」。
         回列表页时页面实例还在栈里、不会重跑 aboutToAppear，浅色底上就是白图标 =>
         必须主动按当前主题重套一次。 */
      ThemeStore.syncBar();
    }).catch(() => {});
    /* 解绑窗口监听：不 off 的话页面进出几次就会积累一串回调，
       旧实例的 this 被窗口一直持着（泄漏 + 对已销毁页面 setState） */
    this.detachWindow();
    if (this.pollTimer >= 0) { clearInterval(this.pollTimer); }
    if (this.barTimer >= 0) { clearTimeout(this.barTimer); }
    if (this.tapTimer >= 0) { clearTimeout(this.tapTimer); }
    if (this.reconnectTimer >= 0) { clearTimeout(this.reconnectTimer); }
    if (this.slowTimer >= 0) { clearTimeout(this.slowTimer); }
    if (this.surfaceSyncTimer >= 0) { clearTimeout(this.surfaceSyncTimer); this.surfaceSyncTimer = -1; }
    if (this.surfaceStartTimer >= 0) { clearTimeout(this.surfaceStartTimer); this.surfaceStartTimer = -1; }
    this.stopFirstFrameProbe();
    /* 正在录像时不能直接 destroy（缓存文件会被删掉，用户白录）。
       这里先正常收尾存相册，再拆播放器。 */
    if (this.recorder.isRecording()) {
      this.recorder.stop().then(() => {
        this.nativePlayer.stop();
        this.fmp4Player.stop();
        this.webrtcPlayer.destroy();
        this.recorder.destroy();
        this.api.destroy();
      }).catch(() => {
        this.nativePlayer.stop();
        this.fmp4Player.stop();
        this.webrtcPlayer.destroy();
        this.recorder.destroy();
        this.api.destroy();
      });
      return;
    }
    this.nativePlayer.stop();
    this.fmp4Player.stop();
    this.webrtcPlayer.stop();
    this.webrtcPlayer.destroy();
    this.recorder.destroy();
    this.api.destroy();
  }

  /**
   * 缓冲状态回调：起播预缓冲（2.5s 水位）和播放中欠载都会进来。
   * 没有这个反馈，用户面对的是黑屏或静止画面，会以为应用卡死。
   */
  private onFmp4Buffering(b: boolean): void {
    if (this.buffering === b) { return; }
    this.buffering = b;
    if (b) {
      this.armSlowTimer();
    } else {
      this.bufSeenFrame = true;
      if (this.slowTimer >= 0) { clearTimeout(this.slowTimer); this.slowTimer = -1; }
      this.bufSlow = false;
    }
  }

  /** 缓冲超过 8s 才加「网络较慢」提示，短促的抖动不该吓人 */
  private armSlowTimer(): void {
    if (this.slowTimer >= 0) { clearTimeout(this.slowTimer); }
    this.bufSlow = false;
    this.slowTimer = setTimeout(() => {
      this.slowTimer = -1;
      if (this.buffering) { this.bufSlow = true; }
    }, 8000);
  }

  /** 关掉缓冲提示（切协议/退出/出错时用，避免浮层留在屏幕上） */
  private clearBuffering(): void {
    this.buffering = false;
    this.bufSlow = false;
    if (this.slowTimer >= 0) { clearTimeout(this.slowTimer); this.slowTimer = -1; }
  }

  /** 当前 HTTP 流是否仍交给系统 AVPlayer 播（false = 走 native 解封装） */
  private isAvHttp(): boolean {
    return this.protocol === 'http' && !NATIVE_HTTP;
  }

  /**
   * native 播放器（MJPEG / RTSP / 隧道 / HTTP fMP4）没有「缓冲事件」回调，
   * 只能轮询 stats().decodedFrames 判断首帧是否已出来。
   * 300ms 粒度足够快，20s 兜底：超时说明链路有问题，把浮层收起，
   * 交给顶栏状态和错误面板说明，别让转圈无限转下去。
   */
  private startFirstFrameProbe(): void {
    this.stopFirstFrameProbe();
    if (this.isAvHttp() || this.protocol === 'webrtc') { return; }
    const deadline: number = Date.now() + 20000;
    this.frameProbeTimer = setInterval(() => {
      if (this.isAvHttp() || this.protocol === 'webrtc') { this.stopFirstFrameProbe(); return; }
      const st = this.nativePlayer.stats();
      if (st.decodedFrames > 0) {
        this.bufSeenFrame = true;
        this.clearBuffering();
        this.stopFirstFrameProbe();
        return;
      }
      if (Date.now() > deadline) {
        this.clearBuffering();
        this.stopFirstFrameProbe();
      }
    }, 300);
  }

  private stopFirstFrameProbe(): void {
    if (this.frameProbeTimer >= 0) { clearInterval(this.frameProbeTimer); this.frameProbeTimer = -1; }
  }

  /** 浮层主文案：按协议和「是否出过画面」区分，别让所有情况都说「缓冲」 */
  private bufTitle(): string {
    if (this.bufSeenFrame) { return '网络波动，正在缓冲…'; }
    if (this.protocol === 'webrtc') { return '正在建立实时连接…'; }
    if (this.isAvHttp()) { return '正在缓冲画面…'; }
    return '正在连接画面…';
  }

  /** XComponent surface 就绪后，按协议启动对应原生播放器 */
  private startPlayback(): void {
    if (!this.surfaceReady || this.base.length === 0) return;
    const sid: string = this.activeController.getXComponentSurfaceId();
    hilog.info(0x0000, TAG, 'startPlayback protocol=%{public}s sid=%{public}s', this.protocol, sid);
    const parts = this.parseHostPort(this.base);
    const tls: boolean = this.base.startsWith('https');
    this.loadErr = '';
    this.ready = true;
    /* 所有协议起播都要给反馈：首帧到达之前画面是黑屏/静止的，
       不提示用户就会以为应用卡死。各协议自己负责在首帧后清掉。 */
    this.buffering = true;
    this.armSlowTimer();

    if (this.protocol === 'http' && !NATIVE_HTTP) {
      this.fmp4Player.start(sid, this.base + '/stream.mp4', this.cookie,
        (w: number, h: number) => { this.applyVideoAspect(w, h); },
        (b: boolean) => { this.onFmp4Buffering(b); },
        () => {
          /* 旧服务端 moov 没有 mehd：AVPlayer 会播到「认知的 EOF」冻结。
             服务端主动暂停时位置本来就不动，不能误判成卡死。 */
          const st: CamState | null = this.curState;
          if (st !== null && (st.manualPaused || st.paused)) { return; }
          hilog.warn(0x0000, TAG, 'fMP4 位置冻结 4s（EOF 陷阱），重载播放链路');
          this.reloadVideo();
        })
        .catch(() => { this.clearBuffering(); this.loadErr = 'fMP4 播放启动失败'; });
    } else if (this.protocol === 'http') {
      /* native：自己解封装 /stream.mp4 的分片，按 tfdt/trun 累加时长喂硬解，
         与 RTSP/隧道共用同一条渲染管线（首帧、卡顿、帧率上报全部走 stats） */
      this.nativePlayer.startHttp(sid, parts.host, parts.port, tls, this.cookie,
        this.pwd, this.httpStreamPath());
    } else if (this.protocol === 'mjpeg') {
      this.nativePlayer.startMjpeg(sid, parts.host, parts.port, tls, this.cookie, this.pwd);
    } else if (this.protocol === 'rtsp') {
      // 直连 RTSP 为明文协议（公网中转一般只转发 8080/16607，8554 直连失败属预期）
      this.nativePlayer.startRtsp(sid, parts.host, parts.rtspPort, false, false, this.pwd, this.cookie);
    } else if (this.protocol === 'tunnel') {
      this.nativePlayer.startRtsp(sid, parts.host, parts.port, true, tls, this.pwd, this.cookie);
    } else if (this.protocol === 'webrtc') {
      this.webrtcPlayer.start(this.base, this.cookie, {
        onState: (state: WebRtcState, detail: string): void => {
          this.statusText = detail;
          if (state === 'failed') {
            this.clearBuffering();
            this.loadErr = detail;
            this.ready = false;
          } else if (state === 'connected' || state === 'playing') {
            this.ready = true;
            this.loadErr = '';
            /* 连上不等于出画面，但 WebRTC 没有逐帧回调；
               playing 才是真的在解码，connected 也先收起转圈更符合直觉 */
            this.bufSeenFrame = true;
            this.clearBuffering();
          } else if (state === 'closed') {
            this.clearBuffering();
          }
        },
        onVideoTrack: (track: webrtc.MediaStreamTrack): void => {
          /* 远端轨交给 VideoRenderController；它会自动套用镜像/缩放偏好。
             setVideoTrack 要在 surface 创建后才真正挂上，但控制器内部会缓存 track，
             onSurfaceCreated 时补挂，所以这里调用时机是安全的。 */
          this.webrtcController.setVideoTrack(track);
          this.webrtcController.setMirror(this.mirrorView);
          this.webrtcController.setScalingMode(
            this.fitMode ? ScalingMode.AspectFit : ScalingMode.AspectFill);
        }
      });
    }
    /* MJPEG / RTSP / 隧道：靠解码帧数探测首帧，到了就把 loading 收掉 */
    this.startFirstFrameProbe();
  }

  private applyVideoAspect(w: number, h: number): void {
    if (w <= 0 || h <= 0) { return; }
    this.videoW = w;
    this.videoH = h;
    const ar: number = w / h;
    /* 首次取真实比例；之后远端换分辨率（宽高比变化 >3%）也跟上，
       否则旧比例会把新画面拉变形 */
    const changed: boolean = this.videoAspect === 0 ||
      Math.abs(ar - this.videoAspect) / this.videoAspect > 0.03;
    if (changed) {
      this.videoAspect = ar;
      hilog.info(0x0000, TAG, 'videoAspect=%{public}f (%{public}dx%{public}d)', ar, w, h);
      if (this.surfaceReady) { this.syncSurfaceSize(); }
    }
  }

  /**
   * 计算画面显示尺寸（vp）。
   * XComponent(SURFACE) 的内容会被铺满它自己的尺寸，所以组件尺寸必须
   * 和视频宽高比一致，否则一定被拉伸（之前直接给 100%×100% 就是这样）。
   *   fitMode=true  → 适应（完整显示，留黑边）
   *   fitMode=false → 填充（铺满裁切）
   */
  private viewBox(): ViewBox {
    /* 尺寸来源用根 Stack 的实际布局 pageW/pageH：旋转后它一定跟窗口方向一致。
       以前用 stageW/stageH，但它会被 refreshStage() 拿 windowRect 覆盖——
       旋转瞬间 windowRect 会滞后一个方向（已经横屏了还返回竖屏宽高），
       于是按竖屏宽度算出「中间一个小窗口」，且因时序不定表现为偶发。
       pageW/pageH 只由根布局 onAreaChange 写，最贴近真实可见区。 */
    const cw: number = this.pageW > 0 ? this.pageW : (this.stageW > 0 ? this.stageW : 360);
    const ch: number = this.pageH > 0 ? this.pageH : (this.stageH > 0 ? this.stageH : 640);
    const ar: number = this.videoAspect > 0 ? this.videoAspect : (16 / 9);
    let w: number = cw;
    let h: number = cw / ar;
    if (this.fitMode) {
      if (h > ch) { h = ch; w = ch * ar; }
    } else {
      if (h < ch) { h = ch; w = ch * ar; }
    }
    return { w: Math.round(w), h: Math.round(h) };
  }

  /**
   * 同步 surface 尺寸。
   *
   * XComponent(SURFACE) 的缓冲一旦被 setXComponentSurfaceRect 钉住，
   * 组件尺寸再变也只按缓冲的物理像素显示 —— 所以横竖屏切换后必须
   * 按新的显示区尺寸重设一次，否则画面会卡在旧尺寸、只占组件中间一小块。
   *
   * 【重要】surface 缓冲必须始终等于「当前显示区的物理尺寸」，不能按视频
   * 原始分辨率去缩小。旧逻辑 k=min(1, disp/videoW, disp/videoH) 在低分辨率
   * 流（如 1280×720）下把 surface 钉成 1280×720；竖屏显示区恰好也是这个
   * 尺寸所以没事，一转横屏显示区变成 2230×1257，画面就只剩中间一小窗。
   * 视频分辨率只用于定宽高比（viewBox 里的 videoAspect），帧→缓冲的缩放
   * 交给解码器/GPU 完成。
   */
  private syncSurfaceSize(): void {
    /* WebRTC 的 VideoRenderController 自己按渲染缓冲区调整 surface 尺寸，
       这里再调 xcController.setXComponentSurfaceRect 会作用到没挂载的控制器，
       反而让 WebRTC 画面卡在旧尺寸。 */
    if (this.protocol === 'webrtc') { return; }
    const box: ViewBox = this.viewBox();
    /* surface 尺寸单位 px：显示区 vp × 密度，再留 20% 余量防止边缘欠采样。
       不再用 videoW/videoH 缩小 —— 那是「横屏小窗」的根因。 */
    const w: number = this.getUIContext().vp2px(box.w) * 1.2;
    const h: number = this.getUIContext().vp2px(box.h) * 1.2;
    try {
      // setXComponentSurfaceSize 自 API 12 起废弃，替代 setXComponentSurfaceRect（API 12+）
      this.xcController.setXComponentSurfaceRect({
        surfaceWidth: Math.max(16, Math.round(w)),
        surfaceHeight: Math.max(16, Math.round(h))
      });
    } catch (e) {
      hilog.warn(0x0000, TAG, '同步 surface 尺寸失败');
    }
  }

  /**
   * 从 base（http://host:port[/prefix]）拼出 /stream.mp4 的请求路径。
   * 不能直接 base + '/stream.mp4'：base 带尾斜杠时会拼出 //stream.mp4，
   * 有的服务端对重复斜杠会 404。
   */
  private httpStreamPath(): string {
    let rest: string = this.base;
    const scheme: number = rest.indexOf('://');
    if (scheme >= 0) { rest = rest.substring(scheme + 3); }
    const slash: number = rest.indexOf('/');
    let prefix: string = slash >= 0 ? rest.substring(slash) : '';
    if (prefix.endsWith('/')) { prefix = prefix.substring(0, prefix.length - 1); }
    return prefix + '/stream.mp4';
  }

  private parseHostPort(base: string): HostPortRtsp {
    let s: string = base;
    let port = 8080;
    const scheme: number = s.indexOf('://');
    if (scheme >= 0) s = s.substring(scheme + 3);
    const slash: number = s.indexOf('/');
    if (slash >= 0) s = s.substring(0, slash);
    if (s.startsWith('[')) { // IPv6 简略处理
      const e: number = s.indexOf(']');
      const rest: number = s.indexOf(':', e);
      if (rest > 0) port = Number.parseInt(s.substring(rest + 1));
      return { host: s.substring(1, e), port: port, rtspPort: 8554 };
    }
    const colon: number = s.lastIndexOf(':');
    let host = s;
    if (colon > 0) {
      const p: number = Number.parseInt(s.substring(colon + 1));
      if (!Number.isNaN(p)) { port = p; host = s.substring(0, colon); }
    }
    return { host: host, port: port, rtspPort: 8554 };
  }

  /** 每 2 秒拉 /api/state；每 5 次（10s）上报一次真实解码 fps（对齐安卓自适应码率） */
  private startPolling(): void {
    if (this.pollTimer >= 0) { clearInterval(this.pollTimer); }
    this.polling = false;
    this.lastDecodedFrames = 0;
    this.watchdogStall = 0;
    this.pollStreak = 0;
    this.pollTimer = setInterval(() => {
      /* 防重入：上一轮还没回来就直接跳过。否则 Wi-Fi 切换 / 半开连接时
         请求永不返回，每 2 秒再发一个，几十个连接挂着 → fd 耗尽、整页假死 */
      if (this.polling) { return; }
      this.polling = true;
      this.api.fetchState().then((st: CamState | null) => {
        this.polling = false;
        if (st !== null) {
          /* 重连计数只在连续成功一段时间后才清零：debug-specialist 发现
             「一次成功就清零」会让半开连接的失败永远累计不到阈值 →
             重连风暴打爆服务端。10 秒连续成功视为真正恢复。 */
          this.pollStreak++;
          if (this.pollStreak >= 5) { this.reconnectCount = 0; }
          this.curState = st;
          this.updateTexts(st);
          const st2 = this.nativePlayer.stats();
          if (st2.width > 0) { this.applyVideoAspect(st2.width, st2.height); }
          /* 静默看门狗：画面帧数连续 5 个周期（10s）零增长 → 解码链路
             半死（fd 半开/解码器卡住）。主动 reloadVideo 换一条新连接，
             而不是傻等服务端掐断。1fps 极端流下 10s 至少 1~2 帧，不误伤。 */
          const df: number = st2.decodedFrames;
          if (df > 0) {
            if (df === this.watchdogLastFrames && !this.isAvHttp()) {
              this.watchdogStall++;
              /* 帧数停涨 ≈ 链路断了或解码器卡住。连续两个周期（4s）没帧就亮 loading，
                 别让用户盯着冻住的画面等。服务端主动暂停（manualPaused/paused）不算故障，
                 那种情况顶栏已有「已暂停」文字，不能误报成缓冲。 */
              if (this.watchdogStall >= 2 && !this.buffering &&
                  !st.manualPaused && !st.paused && this.loadErr.length === 0) {
                this.buffering = true;
                this.armSlowTimer();
              }
              if (this.watchdogStall >= 5) {
                this.watchdogStall = 0;
                hilog.warn(0x0000, TAG, '看门狗：解码帧数 10s 零增长，主动重载播放链路');
                this.reloadVideo();
                return;
              }
            } else {
              this.watchdogStall = 0;
              /* 帧数恢复增长：收起卡顿浮层（AVPlayer 通路的缓冲由它自己的事件负责） */
              if (this.buffering && !this.isAvHttp()) {
                this.bufSeenFrame = true;
                this.clearBuffering();
              }
            }
            this.watchdogLastFrames = df;
          }
          this.feedbackTick++;
          if (this.feedbackTick >= 5) {
            this.feedbackTick = 0;
            this.reportDecodeFps();
          }
        } else {
          this.statusText = '离线 · 尝试重连';
          this.scheduleReconnect();
        }
      }).catch(() => {
        this.polling = false;
        this.statusText = '离线';
        this.scheduleReconnect();
      });
    }, 2000);
  }

  /**
   * 上报的必须是**本地实际解码帧率**。
   * 旧实现传的是 /api/state 里的 st.fps —— 那是服务端自己的编码 fps，
   * 等于把服务端的数字原样回传，服务端永远认为「客户端跟得上」，
   * 连续偏低就降码率的自适应逻辑一次都不会触发。
   */
  private reportDecodeFps(): void {
    if (this.isAvHttp()) { return; }  // 只有 AVPlayer 通路没有帧计数（native 解封装有）
    if (this.protocol === 'webrtc') {
      // WebRTC 不经过 native 解码器：从 RTCPeerConnection.getStats 取解码帧数
      this.webrtcPlayer.decodedFrames().then((now: number): void => {
        this.applyDecodeFps(now);
      }).catch(() => {});
      return;
    }
    this.applyDecodeFps(this.nativePlayer.stats().decodedFrames);
  }

  /** 把累计解码帧数换算成 fps 并上报（native / WebRTC 两条路径共用） */
  private applyDecodeFps(now: number): void {
    if (now <= 0) { this.lastDecodedFrames = 0; return; }
    if (now < this.lastDecodedFrames) {        // 解码器重建过，计数归零
      this.lastDecodedFrames = now;
      return;
    }
    const fps: number = (now - this.lastDecodedFrames) / 10;  // 2s × 5
    this.lastDecodedFrames = now;
    if (fps > 0) {
      this.api.reportDecodeFps(Math.min(120, fps)).catch(() => {});
    }
  }

  private scheduleReconnect(): void {
    if (this.reconnectCount >= this.MAX_RECONNECT) {
      this.statusText = '离线 · 点 ⟳ 或返回重连';
      return;
    }
    if (this.reconnectTimer >= 0) { return; }
    this.reconnectCount++;
    this.statusText = '重连中 ' + this.reconnectCount + '/' + this.MAX_RECONNECT;
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = -1;
      this.reloadVideo();
    }, 1200 * this.reconnectCount);
  }

  private reloadVideo(): void {
    this.loadErr = '';
    this.clearBuffering();
    this.stopFirstFrameProbe();
    this.nativePlayer.stop();
    this.fmp4Player.stop();
    this.webrtcPlayer.stop();
    this.surfaceReady = false;
    /* surface 尺寸必须跟着画面比例走：写死 1280×720 会让 4:3 的流被横向拉开 */
    this.syncSurfaceSize();
    this.startPlaybackAfterSurface();
  }

  /** 重建 surface 后再启动（下一帧 onLoad 或延迟触发） */
  private startPlaybackAfterSurface(): void {
    if (this.surfaceStartTimer >= 0) { clearTimeout(this.surfaceStartTimer); }
    this.surfaceStartTimer = setTimeout(() => {
      this.surfaceStartTimer = -1;
      this.surfaceReady = true;
      this.startPlayback();
    }, 100);
  }

  private updateTexts(st: CamState): void {
    const size: string = (st.encW > 0 && st.encH > 0)
      ? this.shortRes(st.encW, st.encH) : this.shortRes(st.resolutionW, st.resolutionH);
    const bitrate: string = st.bitrate >= 1000000
      ? (st.bitrate / 1000000).toFixed(1) + ' Mbps'
      : Math.round(st.bitrate / 1000) + ' kbps';
    this.infoText = '输出 ' + size + ' · ' + bitrate;
    let play: string = st.h264 ? 'H.264' : 'MJPEG';
    if (st.audioRunning) { play += ' · 有声'; }
    /* manualPaused 才是「用户手动暂停」；paused 在这里是服务端空闲停摄
       （没人看的时候它会关相机省电，有观看端连上才唤醒），显示「已暂停」
       会让用户以为是自己按了暂停。 */
    if (st.manualPaused) { play += ' · 已暂停'; }
    else if (st.paused) { play += ' · 待机'; }
    const protoName: string = this.protocol === 'rtsp' ? 'RTSP' :
      (this.protocol === 'tunnel' ? '隧道' :
        (this.protocol === 'mjpeg' ? 'MJPEG' :
          (this.protocol === 'webrtc' ? 'WebRTC' : 'HTTP')));
    /* WebRTC 的状态行由 PeerConnection 回调维护（连接中/已连接/ICE 失败），
       每 2 秒的状态轮询不能覆盖它，否则用户看不到真实连接状态。 */
    if (this.protocol !== 'webrtc') {
      this.statusText = protoName + ' · ' + play;
      /* 「N 人在看」只认 videoClients，绝不能回退到 clients：
         clients 是服务端 HTTP socket 连接数，隧道模式一条会话占两条
         （GET 收 RTSP 响应 + POST 发 RTSP 请求），1 个人看会被算成 2。
         远端服务端目前把隧道会话的 videoClients 报成 0，此时宁可不显示人数，
         也不要退回 clients 误导用户。 */
      if (st.videoClients > 1) { this.statusText += ' · ' + st.videoClients + ' 人在看'; }
    }
  }

  private shortRes(w: number, h: number): string {
    const max: number = Math.max(w, h);
    if (max >= 3840) { return '4K'; }
    if (max >= 2560) { return '2K'; }
    if (max >= 1920) { return '1080p'; }
    if (max >= 1280) { return '720p'; }
    return (w > 0 && h > 0) ? (w + '×' + h) : '--';
  }

  private deviceLabel(base: string): string {
    let s: string = base;
    const i: number = s.indexOf('://');
    if (i >= 0) { s = s.substring(i + 3); }
    const slash: number = s.indexOf('/');
    if (slash >= 0) { s = s.substring(0, slash); }
    return s;
  }

  /* ── 窗口：常亮 + 横屏自动全屏 + 系统栏避让 ── */
  private setupWindow(): void {
    const self = this;
    window.getLastWindow(this.getUIContext().getHostContext() as common.UIAbilityContext).then((win: window.Window) => {
      win.setWindowKeepScreenOn(true).catch(() => {});
      self.win = win;
      self.applyDarkBars(win);
      self.readInsets(win);
      if (self.winRegistered) { return; }
      self.winRegistered = true;
      /* 允许随设备旋转（系统旋转锁开着时仍以用户设置为准）：
         横屏时窗口尺寸变化 -> 自动进全屏 */
      self.setOrientation(win, window.Orientation.AUTO_ROTATION_RESTRICTED);
      const props: window.WindowProperties = win.getWindowProperties();
      const land: boolean = props.windowRect.width > props.windowRect.height;
      self.lastLandscape = land;
      if (land) { self.applyFullscreen(win, true); }

      /* 回调必须保存引用：aboutToDisappear 里要用同一个函数引用 off 掉 */
      self.sizeCb = (size: window.Size) => {
        const isLand: boolean = size.width > size.height;
        self.refreshStage(win);
        if (isLand === self.lastLandscape) { return; }
        self.lastLandscape = isLand;
        if (!isLand) {
          /* 回到竖屏：解除抑制，下次横屏还能自动全屏 */
          self.autoFullscreenSuppressed = false;
          self.applyFullscreen(win, false);
        } else if (!self.autoFullscreenSuppressed) {
          self.applyFullscreen(win, true);
        }
        self.readInsets(win);
        self.syncSurfaceSize();
      };
      self.avoidCb = () => { self.readInsets(win); };
      win.on('windowSizeChange', self.sizeCb);
      win.on('avoidAreaChange', self.avoidCb);
    }).catch(() => {});
  }

  /** 解绑窗口监听（页面销毁时调用，否则回调会随页面进出不断累积） */
  private detachWindow(): void {
    const win: window.Window | null = this.win;
    if (win === null) { return; }
    try {
      if (this.sizeCb !== null) { win.off('windowSizeChange', this.sizeCb); }
      if (this.avoidCb !== null) { win.off('avoidAreaChange', this.avoidCb); }
    } catch (e) {
      hilog.warn(0x0000, TAG, '解绑窗口监听失败');
    }
    this.sizeCb = null;
    this.avoidCb = null;
    this.win = null;
  }

  private setOrientation(win: window.Window, o: window.Orientation): void {
    win.setPreferredOrientation(o).catch(() => {
      hilog.warn(0x0000, TAG, '设置屏幕方向失败');
    });
  }

  /** 窗口尺寸（vp）变化时刷新画面可用区，viewBox 依赖它算显示尺寸 */
  private refreshStage(win: window.Window): void {
    try {
      const r = win.getWindowProperties().windowRect;
      const sw: number = this.getUIContext().px2vp(r.width);
      const sh: number = this.getUIContext().px2vp(r.height);
      if (sw > 0 && sh > 0) {
        this.stageW = sw;
        this.stageH = sh;
      }
    } catch (e) {}
  }

  /**
   * 读取避让区。
   * 注意：getWindowAvoidArea 返回的是 px，界面尺寸单位是 vp，
   * 必须换算，否则 3 倍密度屏上顶栏会被多顶出一大截（表现为「没贴住顶部」）。
   */
  private readInsets(win: window.Window): void {
    try {
      const ins = readWindowInsets(win);
      this.topInset = ins.top;
      this.bottomInset = ins.bottom;
      this.refreshStage(win);
    } catch (e) {
      hilog.warn(0x0000, TAG, '读取避让区失败: %{public}s', JSON.stringify(e));
    }
  }

  /**
   * 播放页的窗口永远是黑底：把系统栏设成「透明 + 白色图标」。
   * 只调 setWindowSystemBarEnable 重新显示系统栏时，系统会按应用色彩模式
   * 给状态栏铺一层浅色底，黑页面顶上就会出现一条白带、白图标直接看不见。
   */
  private applyDarkBars(win: window.Window): void {
    try {
      win.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        statusBarContentColor: '#FFFFFFFF',
        navigationBarColor: '#00000000',
        navigationBarContentColor: '#FFFFFFFF'
      }).then(() => {
        /* 设置系统栏属性会退出布局全屏，必须补回来 */
        win.setWindowLayoutFullScreen(true).catch(() => {});
      }).catch(() => {});
    } catch (e) {
      hilog.warn(0x0000, TAG, '设置系统栏失败');
    }
  }

  private applyFullscreen(win: window.Window, on: boolean): void {
    this.fullscreen = on;
    if (on) {
      win.setWindowSystemBarEnable([]).catch(() => {});
      this.topInset = 0;
      this.bottomInset = 0;
    } else {
      win.setWindowSystemBarEnable(['status', 'navigation']).catch(() => {});
      this.applyDarkBars(win);
      this.readInsets(win);
    }
  }

  /**
   * 全屏开关。
   *   进全屏：连带把窗口锁到横屏（「点全屏自动横屏」）
   *   退全屏：解锁回随设备旋转；若当时在横屏，则抑制一次自动全屏，
   *           等用户转回竖屏再说，否则会刚退出又自动进全屏
   */
  private toggleFullscreen(): void {
    const next: boolean = !this.fullscreen;
    window.getLastWindow(this.getUIContext().getHostContext() as common.UIAbilityContext).then((win: window.Window) => {
      if (next) {
        this.autoFullscreenSuppressed = false;
        this.applyFullscreen(win, true);
        this.setOrientation(win, window.Orientation.LANDSCAPE);
      } else {
        if (this.lastLandscape) { this.autoFullscreenSuppressed = true; }
        this.applyFullscreen(win, false);
        this.setOrientation(win, window.Orientation.AUTO_ROTATION_RESTRICTED);
      }
      this.armSurfaceSync(320);
    }).catch(() => {});
    this.getUIContext().getPromptAction().showToast({ message: next ? '全屏 · 点画面唤出菜单' : '已退出全屏' });
  }

  private armBarTimer(): void {
    if (this.barTimer >= 0) { clearTimeout(this.barTimer); }
    this.barTimer = setTimeout(() => {
      this.barTimer = -1;
      if (this.fullscreen && !this.showPanel) { this.showBar = false; }
    }, 3000);
  }

  /**
   * 点画面：控制层显 / 隐；双击进 / 退全屏。
   *
   * 单击要等 260ms 再执行 —— 否则双击的第一下会先把控制栏翻一遍，
   * 双击结束后状态是乱的。
   */
  private onAreaTapped(): void {
    const now: number = Date.now();
    if (this.lastTapMs > 0 && now - this.lastTapMs < 260) {
      this.lastTapMs = 0;
      if (this.tapTimer >= 0) {
        clearTimeout(this.tapTimer);
        this.tapTimer = -1;
      }
      this.toggleFullscreen();
      this.showBar = true;
      this.armBarTimer();
      return;
    }
    this.lastTapMs = now;
    if (this.tapTimer >= 0) { clearTimeout(this.tapTimer); }
    this.tapTimer = setTimeout(() => {
      this.tapTimer = -1;
      this.lastTapMs = 0;
      this.applySingleTap();
    }, 260);
  }

  private applySingleTap(): void {
    /* 面板开着时，点画面先把面板收掉，再点才是收控制栏 */
    if (this.showPanel) {
      this.showPanel = false;
      this.showBar = true;
      this.armBarTimer();
      return;
    }
    this.showBar = !this.showBar;
    if (this.showBar) {
      this.armBarTimer();
    } else if (this.barTimer >= 0) {
      clearTimeout(this.barTimer);
      this.barTimer = -1;
    }
  }

  private async takeSnapshot(): Promise<void> {
    const r = await saveSnapshot(this.getUIContext().getHostContext() as common.UIAbilityContext, this.api);
    this.getUIContext().getPromptAction().showToast({
      message: r.ok ? '截图已保存到相册' : ('截图失败：' + r.reason)
    });
    this.armBarTimer();
  }

  private async toggleRecording(): Promise<void> {
    if (this.recording) {
      /* 先恢复按钮：保存确认框可能要停留一会儿，别一直显示「停止录像」 */
      this.recording = false;
      const r = await this.recorder.stop();
      this.getUIContext().getPromptAction().showToast({ message: r.ok ? '录像已保存到相册' : ('录像未保存：' + r.reason) });
    } else {
      const r = await this.recorder.start(
        this.getUIContext().getHostContext() as common.UIAbilityContext, this.base, this.cookie);
      this.recording = r.ok;
      this.getUIContext().getPromptAction().showToast({
        message: r.ok ? '开始录像 · 再点停止' : ('录像失败：' + r.reason)
      });
    }
    this.armBarTimer();
  }

  private closePlayer(): void {
    this.clearBuffering();
    this.stopFirstFrameProbe();
    this.nativePlayer.stop();
    this.fmp4Player.stop();
    this.webrtcPlayer.stop();
    /* 正在录像时先收尾存相册：直接 destroy 会把缓存 mp4 删掉，用户以为录了其实没有 */
    if (this.recorder.isRecording()) {
      this.recording = false;
      this.recorder.stop().then((r: SaveResult) => {
        this.getUIContext().getPromptAction().showToast({
          message: r.ok ? '录像已保存到相册' : ('录像未保存：' + r.reason)
        });
      }).catch(() => {});
    } else if (!this.recorder.isSaving()) {
      this.recorder.destroy();
    }
    this.getUIContext().getRouter().back();
  }

  private resetZoom(): void {
    this.digitalZoom = 1;
    this.zoomTarget = 1;
    this.pinchBase = 1;
    const s: CamState | null = this.curState;
    if (s !== null) { this.api.setZoom(1).catch(() => {}); }
    this.getUIContext().getPromptAction().showToast({ message: '变焦已复位 1.0×' });
  }

  private goModeSelect(): void {
    this.closePlayer();
    this.getUIContext().getRouter().replaceUrl({ url: 'pages/ModeSelect' }).catch(() => {});
  }

  private statusColor(): string {
    if (this.loadErr.length > 0) { return ON_IMAGE.danger; }
    if (!this.ready) { return ON_IMAGE.warn; }
    return ON_IMAGE.success;
  }

  /* 播放页控制按钮：统一 56 高、22 图标、12 圆角，按下用 10% 白提亮 */
  @Builder
  glassBtn(icon: string, label: string, danger: boolean, onTap: () => void) {
    Column({ space: 3 }) {
      AppIcon({ name: icon, px: 22, color: danger ? ON_IMAGE.dangerSoft : ON_IMAGE.text })
      Text(label)
        .fontSize(FS.MICRO)
        .fontColor(danger ? ON_IMAGE.dangerSoft : ON_IMAGE.text3)
        .maxLines(1)
    }
    .layoutWeight(1)
    .height(56)
    .justifyContent(FlexAlign.Center)
    .borderRadius(RD.CTRL)
    .backgroundColor(Color.Transparent)
    /* Block：点按钮时不要再把事件透给下层的「唤出/收起」手势层 */
    .hitTestBehavior(HitTestMode.Block)
    .stateStyles({
      pressed: {
        .backgroundColor('rgba(255,255,255,0.10)')
      },
      normal: {
        .backgroundColor(Color.Transparent)
      }
    })
    .animation({ duration: MOTION.FAST, curve: Curve.EaseOut })
    .onClick(() => { onTap(); })
  }

  /** 右侧三个工具按钮（横屏时与状态胶囊同一行） */
  @Builder
  barIcons() {
    Row({ space: SP.S }) {
      IconButton({
        icon: 'switch', px: 40, iconSize: 20,
        bgOverride: ON_IMAGE.chipBg, colorOverride: ON_IMAGE.text,
        onTap: () => { this.goModeSelect(); }
      })
      IconButton({
        icon: 'reload', px: 40, iconSize: 20,
        bgOverride: ON_IMAGE.chipBg, colorOverride: ON_IMAGE.text,
        onTap: () => { this.reloadVideo(); }
      })
      IconButton({
        icon: this.fullscreen ? 'collapse' : 'expand', px: 40, iconSize: 20,
        bgOverride: ON_IMAGE.chipBg, colorOverride: ON_IMAGE.text,
        onTap: () => { this.toggleFullscreen(); }
      })
    }
  }

  /** 状态胶囊：竖屏横屏都显示完整信息（设备名 + 连接状态 + 输出分辨率与码率）。
   *  横屏时胶囊挤进顶栏按钮行，但屏幕更宽、胶囊 layoutWeight(1) 占据按钮间
   *  剩余空间，足以放下完整信息；此前横屏刻意丢掉 infoText 导致看不到
   *  「输出 4K · 码率」，属显示缺失，现已恢复。过长时仍以省略号截断。 */
  @Builder
  statusChip() {
    Row({ space: SP.S }) {
      Row().width(7).height(7).borderRadius(3.5).backgroundColor(this.statusColor())
      Column({ space: 1 }) {
        Text(this.labelText.length > 0 ? this.labelText : '正在连接…')
          .fontSize(FS.CAP).fontWeight(FontWeight.Medium).fontColor(ON_IMAGE.text)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.statusText + ' · ' + this.infoText)
          .fontSize(FS.MICRO).fontColor(ON_IMAGE.text2)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1).alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .constraintSize({ minHeight: 40 })
    .padding({ left: SP.M, right: SP.M, top: 7, bottom: 7 })
    .backgroundColor(ON_IMAGE.chipBg)
    .borderRadius(RD.CTRL)
    .border({ width: 0.5, color: ON_IMAGE.hairline })
    .backdropBlur(30)
  }

  @Builder
  topBar() {
    Column({ space: SP.S }) {
      Row({ space: SP.S }) {
        IconButton({
          icon: 'back', px: 40, iconSize: 20,
          bgOverride: ON_IMAGE.chipBg, colorOverride: ON_IMAGE.text,
          onTap: () => { this.getUIContext().getRouter().back(); }
        })
        if (this.fullscreen) {
          Row() {
            this.statusChip()
          }
          .layoutWeight(1)
        } else {
          Blank()
        }
        this.barIcons()
      }
      .width('100%')

      if (!this.fullscreen) {
        this.statusChip()
      }
    }
    .width('100%')
    .padding({ left: SP.M, right: SP.M, top: this.topInset + SP.S })
    /* 测量顶栏真实高度：弹出面板在横屏时要落到顶栏下方，
       写死数值一改按钮高度就不对了 */
    .onAreaChange((_old: Area, now: Area) => {
      const h: number = Number(now.height);
      if (h > 0 && Math.abs(h - this.topBarH) > 0.5) { this.topBarH = h; }
    })
    .linearGradient({
      angle: 180,
      colors: [[ON_IMAGE.scrimTop, 0], ['rgba(0,0,0,0.28)', 0.62], ['rgba(0,0,0,0)', 1]]
    })
  }

  /**
   * 录像按钮。
   * 不能复用 glassBtn：@Builder 按值传参时，参数变化不会触发重建，
   * 点了录像按钮文字会一直停在「录像」。这里直接读 @State。
   */
  @Builder
  recBtn() {
    Column({ space: 3 }) {
      AppIcon({
        name: this.recording ? 'stop' : 'record', px: 22,
        color: this.recording ? ON_IMAGE.dangerSoft : ON_IMAGE.text
      })
      Text(this.recording ? '停止' : '录像')
        .fontSize(FS.MICRO)
        .fontColor(this.recording ? ON_IMAGE.dangerSoft : ON_IMAGE.text3)
        .maxLines(1)
    }
    .layoutWeight(1)
    .height(56)
    .justifyContent(FlexAlign.Center)
    .borderRadius(RD.CTRL)
    .backgroundColor(this.recording ? ON_IMAGE.dangerSoftBg : Color.Transparent)
    .border({ width: 0.5, color: this.recording ? ON_IMAGE.dangerLine : Color.Transparent })
    .hitTestBehavior(HitTestMode.Block)
    .onClick(() => { this.toggleRecording(); })
  }

  /** 菜单按钮：同样要直接读 @State，否则「收起 / 菜单」文案不刷新 */
  @Builder
  menuBtn() {
    Column({ space: 3 }) {
      AppIcon({
        name: this.showPanel ? 'chevron' : 'menu', px: 22,
        color: this.showPanel ? ON_IMAGE.brand : ON_IMAGE.text
      })
      Text(this.showPanel ? '收起' : '菜单')
        .fontSize(FS.MICRO)
        .fontColor(this.showPanel ? ON_IMAGE.brand : ON_IMAGE.text3)
        .maxLines(1)
    }
    .layoutWeight(1)
    .height(56)
    .justifyContent(FlexAlign.Center)
    .borderRadius(RD.CTRL)
    .backgroundColor(this.showPanel ? ON_IMAGE.brandBg : Color.Transparent)
    .hitTestBehavior(HitTestMode.Block)
    .onClick(() => {
      this.showPanel = !this.showPanel;
      this.armBarTimer();
    })
  }

  @Builder
  bottomBar() {
    Row({ space: SP.S }) {
      this.glassBtn('snapshot', '截图', false, () => { this.takeSnapshot(); })
      this.recBtn()
      this.menuBtn()
      this.glassBtn('close', '断开', true, () => { this.closePlayer(); })
    }
    .width('100%')
    /* 横屏时按钮别拉成一整条，收在中间更像播放器 */
    .constraintSize({ maxWidth: this.fullscreen ? 560 : 10000 })
    .padding(SP.S)
    .backgroundColor(ON_IMAGE.chipBg)
    .backdropBlur(30)
    .borderRadius(RD.SHEET)
    .border({ width: 0.5, color: ON_IMAGE.hairline })
    /* 测量底栏真实高度：弹出面板要靠它让开位置。
       写死 72 曾经导致面板底部被玻璃条压住、最后一行点不到。 */
    .onAreaChange((_old: Area, now: Area) => {
      const h: number = Number(now.height);
      if (h > 0 && Math.abs(h - this.barH) > 0.5) { this.barH = h; }
    })
    /* 注意：这里不能加 HitTestMode.Block —— 它会连子节点一起排除出命中测试，
       四个按钮就全点不动了。按钮自己已经各自 Block。 */
  }

  /**
   * 横屏面板几何（播放器场景优化，2026-11-26）：
   * - 高度取可用高度的 ~74%（不低于 260vp），上方仍留一条点按收起的画面区。
   *   原来写死上限 200vp，扣掉拖拽柄/Tab 栏/状态行/内边距后 Scroll 视口只剩
   *   几十 vp，一屏只看得到一项滑块 —— 用户反馈「操作区域过小」的根因。
   * - 宽度放宽到 66% 屏宽（上限 600vp）：横屏参数区用双列排布，需要足够横向空间。
   * - 内容超出时面板内部滚动（ControlPanel 自带 Scroll）。
   */
  private landscapePanelH(): number {
    const avoid: number = this.bottomInset + SP.M + this.barH + SP.S;
    const avail: number = this.pageH - avoid;
    if (avail <= 0) { return 260; }
    return Math.max(260, Math.min(avail - 12, this.pageH * 0.74));
  }

  /** 横屏面板宽度：双列参数区需要更宽，取 66% 屏宽、上限 600vp */
  private landscapePanelW(): number {
    return Math.min(600, this.pageW * 0.66);
  }

  @Builder
  menuLayer() {
    Column() {
      /* 面板上方的空白区：点这里收起面板。
         不能像以前那样把整层设成 HitTestMode.Transparent —— 那样面板内的点击
         会同时传给下层手势层，表现就是「点面板里的任何地方面板都消失」。 */
      Column()
        .layoutWeight(1)
        .width('100%')
        .onClick(() => {
          this.showPanel = false;
          this.armBarTimer();
        })
      Row() {
        if (this.fullscreen) {
          /* 面板左侧的空白：点这里也要收起面板。
             以前这里没挂 onClick，点击穿透到底下手势层只会切换底栏显隐，
             菜单怎么点都关不掉。 */
          Blank()
            .onClick(() => {
              this.showPanel = false;
              this.armBarTimer();
            })
        }
        ControlPanel({
          tab: $panelTab,
          api: this.api,
          state: this.curState,
          pwd: this.pwd,
          fitMode: $fitMode,
          mirrorView: $mirrorView,
          compact: this.fullscreen,
          onNeedReload: () => { this.reloadVideo(); },
          onMirrorChanged: () => {
            /* WebRTC 的镜像在 NativeVideoRenderer 上，页面 scale 对它同样有效，
               但 renderer 自己也有一份，同步过去避免两处状态打架。 */
            this.webrtcController.setMirror(this.mirrorView);
          },
          onFitChanged: () => {
            /* WebRTC 的 FIT/ZOOM 由渲染控制器的缩放模式决定，
               不走 syncSurfaceSize（那个只服务 native 的 surface 尺寸）。 */
            if (this.protocol === 'webrtc') {
              this.webrtcController.setScalingMode(
                this.fitMode ? ScalingMode.AspectFit : ScalingMode.AspectFill);
            } else {
              this.syncSurfaceSize();
            }
          },
          onPwdChanged: (p: string) => { this.pwd = p; }
        })
          .width(this.fullscreen ? this.landscapePanelW() : '100%')
          .height(this.fullscreen ? this.landscapePanelH() : '56%')
      }
      .width('100%')
      /* 面板底部必须完整让开底栏：底栏包装层自带 bottomInset + SP.M 的外边距，
         玻璃条自身实测高 barH。以前写死 72 / 只留 SP.M，导致面板最下面一排
         （ISO 滑块、暂停推流）被玻璃条压住点不到。横屏底栏虽然收在中间，
         但和右侧 58% 宽的面板仍有水平重叠，所以两种朝向都要避让。 */
      .padding({
        left: SP.M, right: SP.M,
        bottom: this.bottomInset + SP.M + this.barH + SP.S
      })
    }
    .width('100%').height('100%')
    .transition(TransitionEffect.OPACITY.combine(
      TransitionEffect.translate({ y: 20 })).animation({ duration: MOTION.BASE, curve: Curve.FastOutSlowIn }))
  }

  /**
   * 缓冲提示浮层。
   * HTTP fMP4 走 AVPlayer：起播要预缓冲（2.5s 水位），播放中网络抖动也会欠载暂停，
   * 这段时间画面是黑的或静止的 —— 不给反馈用户就会当成卡死。
   * 只做一层居中的小胶囊，不加全屏遮罩：正常缓冲一般 1~2s，遮黑整个画面太重。
   */
  @Builder
  bufferingOverlay() {
    Column() {
      Column({ space: SP.M }) {
        LoadingProgress()
          .width(44).height(44)
          .color(ON_IMAGE.text)
        Text(this.bufTitle())
          .fontSize(FS.CAP).fontColor(ON_IMAGE.text)
        if (this.curState !== null) {
          Text(this.infoText)
            .fontSize(FS.MICRO).fontColor(ON_IMAGE.text4)
            .maxLines(1)
        }
        if (this.bufSlow) {
          Text('网络较慢，仍在加载，请稍候')
            .fontSize(FS.MICRO).fontColor(ON_IMAGE.warn)
            .maxLines(1)
        }
      }
      .padding({ left: SP.XL, right: SP.XL, top: SP.L, bottom: SP.L })
      .backgroundColor(ON_IMAGE.scrim)
      .backdropBlur(24)
      .borderRadius(RD.SHEET)
      .border({ width: 0.5, color: ON_IMAGE.hairline })
      .shadow({ radius: 24, color: 'rgba(0,0,0,0.45)', offsetX: 0, offsetY: 8 })
    }
    .width('100%').height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    /* 浮层不能吃掉手势：单击唤出控制栏、捏合变焦、双击全屏都要能穿过 */
    .hitTestBehavior(HitTestMode.None)
    .transition(TransitionEffect.OPACITY.animation({ duration: MOTION.BASE }))
  }

  @Builder
  errorPanel() {
    Column({ space: SP.M }) {
      Row({ space: SP.S }) {
        AppIcon({ name: 'info', px: 18, color: ON_IMAGE.dangerSoft })
        Text('播放失败').fontSize(FS.HEAD).fontWeight(FontWeight.Medium).fontColor(ON_IMAGE.dangerSoft)
      }
      .width('100%')

      Text(CamApi.friendlyPlayError(this.loadErr, this.protocol))
        .fontSize(FS.CAP).fontColor(ON_IMAGE.text3)
        .maxLines(8).textAlign(TextAlign.Start)
        .width('100%')

      Row({ space: SP.S }) {
        Row({ space: 6 }) {
          AppIcon({ name: 'reload', px: 15, color: ON_IMAGE.text })
          Text('重试').fontSize(FS.CAP).fontColor(ON_IMAGE.text)
        }
        .layoutWeight(1).height(46).justifyContent(FlexAlign.Center)
        .backgroundColor(ON_IMAGE.brandSolid).borderRadius(RD.FULL)
        .onClick(() => { this.reloadVideo(); })

        Row({ space: 6 }) {
          Text('返回').fontSize(FS.CAP).fontColor(ON_IMAGE.text2)
        }
        .layoutWeight(1).height(46).justifyContent(FlexAlign.Center)
        .backgroundColor(ON_IMAGE.chipBg).borderRadius(RD.FULL)
        .onClick(() => { this.closePlayer(); })
      }
      .width('100%')
    }
    .width('86%')
    .padding(SP.XL)
    .backgroundColor(ON_IMAGE.errPanelBg)
    .borderRadius(RD.SHEET)
    .border({ width: 1, color: ON_IMAGE.dangerLine })
    .shadow({ radius: 30, color: 'rgba(0,0,0,0.5)', offsetX: 0, offsetY: 12 })
    .position({ x: '7%', y: '32%' })
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      /* ── 画面渲染层 ── */
      /* ── 画面渲染层（按视频比例定尺寸，避免拉伸）── */
      if (this.base.length > 0) {
        Column() {
          XComponent({
            id: 'camSurface',
            type: XComponentType.SURFACE,
            controller: this.activeController
          })
            .width(this.viewBox().w)
            .height(this.viewBox().h)
            .onLoad(() => {
              this.surfaceReady = true;
              this.startPlayback();
            })
        }
        .width('100%').height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .clip(true)
        /* 镜像：本地把画面左右翻过来（不改远端推流，录像/快照不受影响）
           数码变焦：硬件倍率到顶后继续放大，靠这里的 scale 生效 */
        .scale({
          x: (this.mirrorView ? -1 : 1) * this.digitalZoom,
          y: this.digitalZoom,
          centerX: '50%', centerY: '50%'
        })
        .onAreaChange((_old: Area, now: Area) => {
          const w: number = Number(now.width);
          const h: number = Number(now.height);
          if (w > 0 && h > 0 && (Math.abs(w - this.stageW) > 1 || Math.abs(h - this.stageH) > 1)) {
            this.stageW = w;
            this.stageH = h;
          }
        })
      } else {
        Column({ space: SP.M }) {
          AppIcon({ name: 'wifi', px: 34, color: ON_IMAGE.text2 })
          Text('没有有效的服务器地址').fontSize(FS.CAP).fontColor(ON_IMAGE.text2)
          Button('返回重新连接').margin({ top: SP.S })
            .fontColor(ON_IMAGE.text).backgroundColor(ON_IMAGE.brandSolid)
            .borderRadius(RD.CHIP)
            .onClick(() => { this.getUIContext().getRouter().back(); })
        }
        .width('100%').height('100%').justifyContent(FlexAlign.Center).backgroundColor('#000000')
      }

      /* ── 手势层：单击唤出/收起控制层，双击全屏，长按复位变焦，捏合变焦 ── */
      Column()
        .width('100%').height('100%')
        .onClick(() => { this.onAreaTapped(); })
        .onTouch((event: TouchEvent) => {
          if (event.type === TouchType.Down) { this.armBarTimer(); }
        })
        .gesture(
          GestureGroup(GestureMode.Parallel,
            LongPressGesture({ repeat: false }).onAction(() => { this.resetZoom(); }),
            PinchGesture({ fingers: 2 })
              .onActionStart(() => {
                this.pinchBase = this.zoomTarget > 0 ? this.zoomTarget : 1;
              })
              .onActionUpdate((e: GestureEvent) => {
                const s: CamState | null = this.curState;
                /* maxZoom 未知（<=1）时按 0 处理：本地不做任何 scale，
                   否则服务端变焦 + 本地 scale 双重放大，画面会「越捏越大」。
                   只有硬件倍率明确已知且被超过时，才用本地放大接着放。 */
                const maxHardware: number = (s !== null && s.maxZoom > 1) ? s.maxZoom : 0;
                const target: number = Math.max(1, Math.min(4 * Math.max(maxHardware, 1),
                  this.pinchBase * e.scale));
                this.zoomTarget = target;
                const hw: number = maxHardware > 0 ? Math.min(target, maxHardware) : target;
                this.digitalZoom = maxHardware > 0
                  ? Math.min(4, Math.max(1, target / maxHardware)) : 1;
                /* 拖动中 120ms 节流一次，别把 /api/zoom 打成机关枪 */
                const now: number = Date.now();
                if (now - this.lastZoomSent >= 120) {
                  this.lastZoomSent = now;
                  this.api.setZoom(hw).catch(() => {});
                }
              })
              .onActionEnd(() => {
                const s: CamState | null = this.curState;
                /* 与 onActionUpdate 保持一致：maxZoom 未知时直接提交目标值，
                   不做 1 的钳制（钳了会把服务端已生效的变焦拉回去） */
                const maxHardware: number = (s !== null && s.maxZoom > 1) ? s.maxZoom : 0;
                /* 提交最后一次目标值；旧代码这里发的是轮询到的 s.zoom，
                   会把刚放大的画面又拉回去 */
                this.api.setZoom(maxHardware > 0
                  ? Math.min(this.zoomTarget, maxHardware) : this.zoomTarget).catch(() => {});
              })
          )
        )

      /* 缓冲提示放在控制层之下：底栏/顶栏仍可见可点，用户能中途断开 */
      if (this.buffering && this.loadErr.length === 0) {
        this.bufferingOverlay()
      }

      if (this.showBar) {
        this.topBar()
      }

      if (this.showPanel) {
        this.menuLayer()
      }

      if (this.showBar) {
        Column() {
          Blank()
          Column() {
            this.bottomBar()
          }
          .width('100%')
          .padding({ left: SP.M, right: SP.M, bottom: this.bottomInset + SP.M })
        }
        .width('100%').height('100%')
        .hitTestBehavior(HitTestMode.Transparent)
      }

      if (this.loadErr.length > 0) {
        this.errorPanel()
      }
    }
    .width('100%').height('100%')
    /* 测量整页可用高度（vp）：横屏面板高度要用它反推，写死百分比会
       在避让底栏后超出屏幕。放在根 Stack 上，页面加载即有值，
       不用等菜单打开后才量。 */
    .onAreaChange((_old: Area, now: Area) => {
      const h: number = Number(now.height);
      const w: number = Number(now.width);
      let changed: boolean = false;
      if (h > 0 && Math.abs(h - this.pageH) > 0.5) { this.pageH = h; changed = true; }
      if (w > 0 && Math.abs(w - this.pageW) > 0.5) { this.pageW = w; changed = true; }
      /* 画面尺寸变了就同步一次 surface 缓冲：旋转后若缓冲还被钉在旧方向，
         native 播放器会按旧缓冲区拉伸/缩小成中间小窗。WebRTC 不受影响。 */
      if (changed && this.surfaceReady) { this.syncSurfaceSize(); }
    })
    .backgroundColor('#000000')
  }
}
