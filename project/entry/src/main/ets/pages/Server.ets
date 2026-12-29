/**
 * 推流端（当摄像头）——对齐安卓 MainActivity。
 * 本轮：相机预览 + 画面参数 + 本地状态与服务地址展示；
 * 编码/推流服务（RTSP / HTTP / WebRTC）在下一阶段接入，界面与状态位已预留。
 */
import { router, window } from '@kit.ArkUI';
import { common, abilityAccessCtrl, Permissions } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { pasteboard } from '@kit.BasicServicesKit';
import { promptAction } from '@kit.ArkUI';
import { connection, mdns } from '@kit.NetworkKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { AppTheme, themeOf, ThemeStore, SP, RD, FS, TAP_MIN, MOTION, ON_IMAGE } from '../common/Theme';
import { GlassLevel, blurStyle } from '../common/Glass';
import { AppIcon } from '../components/Icon';
import {
  SurfaceCard, SectionLabel, SettingRow, ToggleRow, SliderRow, ChoiceRow,
  Pill, PrimaryButton, IconButton, InfoBanner, EmptyHint
} from '../components/Ui';
import { CameraSvc, ProfileItem, LensInfo } from '../model/CameraSvc';
import { NativeEncoder, H264Frame } from '../model/NativeEncoder';
import { SupportedRes, ConnEntry } from '../model/CamState';
import { NetConst } from '../common/Constants';
import { Fmp4Muxer } from '../model/Fmp4Muxer';
import { MjpegServer } from '../model/MjpegServer';
import { RtspServer, RtspStats } from '../model/RtspServer';
import { AudioSvc, AacFrame } from '../model/AudioSvc';
import { SecretStore } from '../model/SecretStore';
import { Log } from '../common/Log';
import { readInsets, currentWindow, Insets } from '../common/Insets';

const TAG: string = 'Server';

interface TabItem {
  key: string;
  label: string;
  icon: string;
}

interface SizeItem {
  w: number;
  h: number;
}

interface ConnItem {
  kind: string;
  ip: string;
  via: string;
  dur: string;
}

interface IpItem {
  v6: boolean;
  addr: string;
}

const TABS: TabItem[] = [
  { key: 'device', label: '设备', icon: 'camera' },
  { key: 'picture', label: '画面', icon: 'image' },
  { key: 'account', label: '账户', icon: 'shield' },
  { key: 'service', label: '服务', icon: 'server' },
  { key: 'connect', label: '连接', icon: 'list' }
];

const AWB_NAMES: string[] = ['自动', '白炽灯', '日光', '阴天', '阴影', '荧光灯', '暖光荧光', '冷光荧光'];

@Entry
@Component
struct Server {
  @StorageProp('dark') dark: boolean = false;

  /* 运行态 */
  @State running: boolean = false;
  @State paused: boolean = false;
  @State previewVisible: boolean = true;
  @State previewExpanded: boolean = false;
  @State starting: boolean = false;

  /* 设备 */
  @State lens: string = 'back';
  @State lensInfo: LensInfo = { hasFront: false, hasBack: true };
  @State resW: number = 1280;
  @State resH: number = 720;
  @State sizes: SizeItem[] = [];
  @State camInfo: string = '';

  /* 开关 */
  @State torchOn: boolean = false;
  @State mirrorOn: boolean = false;
  @State micOn: boolean = false;
  @State nightOn: boolean = false;
  @State rtspOn: boolean = true;
  @State tunnelOn: boolean = true;
  @State webrtcOn: boolean = false;
  @State autoStart: boolean = false;

  /* 画面参数 */
  @State exposure: number = 0;
  @State zoom: number = 1;
  @State zoomMax: number = 6;
  @State quality: number = 70;
  @State fpsLimit: number = 0;
  @State fixedFps: number = 0;
  @State bitrate: number = 2000;
  @State gop: number = 2;
  @State iso: number = 0;
  @State awbIdx: number = 0;

  /* 账户与服务 */
  @State pwd: string = '';
  @State pwdInput: string = '';
  @State ips: IpItem[] = [];
  @State tab: string = 'device';

  /* 连接 */
  @State conns: ConnItem[] = [];
  @State history: ConnItem[] = [];

  /* 弹层 */
  @State sheet: string = '';
  @State topInset: number = 0;
  @State bottomInset: number = 0;
  @State toastMsg: string = '';

  private xc: XComponentController = new XComponentController();
  private cam: CameraSvc = new CameraSvc();
  /* 推流栈：相机 → H.264 硬编 → fMP4 封装 → HTTP 服务端（8080） */
  private encoder: NativeEncoder = new NativeEncoder();
  private muxer: Fmp4Muxer | null = null;
  /** muxer 参数指纹：SPS/PPS/ASC/分辨率/帧率没变就不重建 */
  private muxerKey: string = '';
  /** 时间轴锚点：首帧编码器 pts（ms）与对应墙钟，用于把两轨归一到同一 0 起点 */
  private videoPtsBase: number = -1;
  private videoWallBase: number = 0;
  private server: MjpegServer = new MjpegServer();
  private rtsp: RtspServer = new RtspServer();
  private audio: AudioSvc = new AudioSvc();
  private idleTimer: number = -1;
  private idleSinceMs: number = 0;
  private encodingPausedForIdle: boolean = false;
  private mdnsInfo: mdns.LocalServiceInfo | null = null;
  private connTimer: number = -1;
  /* SPS/PPS 与 ASC 到齐后才建 muxer，避免 init segment 中途变更破坏 MSE 会话 */
  private currentSps: ArrayBuffer | null = null;
  private currentPps: ArrayBuffer | null = null;
  private currentAsc: ArrayBuffer | null = null;
  private streamStartMs: number = 0;
  private pref: preferences.Preferences | null = null;
  private surfaceId: string = '';
  private win: window.Window | null = null;
  private avoidCb: (() => void) | null = null;

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    ThemeStore.init(ctx);
    currentWindow(ctx).then((win: window.Window | null) => {
      if (win === null) { return; }
      this.win = win;
      const ins: Insets = readInsets(win);
      this.topInset = ins.top;
      this.bottomInset = ins.bottom;
      try {
        this.avoidCb = () => {
          const n: Insets = readInsets(win);
          this.topInset = n.top;
          this.bottomInset = n.bottom;
        };
        win.on('avoidAreaChange', this.avoidCb);
      } catch (e) {
        Log.warn(TAG, '监听避让区失败');
      }
    });
    try {
      this.pref = preferences.getPreferencesSync(ctx, { name: 'camstream' });
      this.autoStart = this.pref.getSync('auto_start', false) as boolean;
      this.mirrorOn = this.pref.getSync('mirror', false) as boolean;
      this.micOn = this.pref.getSync('mic', false) as boolean;
    } catch (e) {
      // 偏好读取失败不影响启动，密码走下面的加密存储
    }
    /* 密码不再明文落盘：由 SecretStore 做 AES-GCM，首次自动生成。
       load 是异步的：必须在结果落地后同步 configure 服务端，否则 UI 显示的密码
       与 HTTP/RTSP 实际鉴权密码会不一致（真机 2026-12-27 复现）。 */
    const applyPwd = (p: string): void => {
      this.pwd = p;
      this.server.configure(p);
      this.rtsp.configure(p);
    };
    SecretStore.load(ctx, 'pwd').then((p: string) => {
      if (p.length === 0) {
        const np: string = this.randomPwd();
        applyPwd(np);
        SecretStore.save(ctx, 'pwd', np).catch(() => {});
      } else {
        applyPwd(p);
      }
    }).catch(() => {
      const np: string = this.randomPwd();
      applyPwd(np);
      SecretStore.save(ctx, 'pwd', np).catch(() => {});
    });
    this.lensInfo = this.cam.probeLens(ctx);
    this.refreshSizes();
    this.refreshIps();

    /* 服务端密码：启动时配置，改密后重新 configure（下次启动推流生效） */
    this.server.configure(this.pwd.length > 0 ? this.pwd : '123456');
    this.rtsp.configure(this.pwd.length > 0 ? this.pwd : '123456');
    /* RTSP 在线数并入 /api/state，让对端控制台看到全通道连接数 */
    this.server.rtspStats = (): RtspStats => { return this.rtsp.stats(); };
    /* RTSP PLAY 时立即请求 IDR，新客户端接入无需等下一个 GOP */
    this.rtsp.onForceIdr = (): void => { this.encoder.forceIdr(); };
    /* 本机网卡 IP 供 Host 头校验：用户用局域网 IP 打开控制台时 Host 是这些地址，
       不能被当成 DNS rebinding 拦掉（对齐 Android isAllowedHost） */
    /* POST /api/adaptive 后立即把新码率作用到运行中的编码器 */
    this.server.onAdaptiveChanged = (): void => { this.applyEncoderParams(); };
    this.server.localIps = (): string[] => {
      const out: string[] = [];
      for (const it of this.ips) { out.push(it.addr); }
      return out;
    };
    /* 编码器帧 → fMP4 → HTTP，同时 → RTSP RTP */
    this.encoder.onFrame = (frame: H264Frame): void => { this.onH264Frame(frame); };
    /* T7：第二路预览的 JPEG 帧 → MJPEG /video 与 /snapshot.jpg（独立帧源，不碰编码统计） */
    this.cam.onJpegFrame = (buf: ArrayBuffer, _w: number, _h: number): void => {
      this.server.pushJpegFrame(buf);
    };
    /* AAC 帧 → RTSP track1 */
    this.audio.onFrame = (frame: AacFrame): void => {
      if (frame.config) {
        this.currentAsc = frame.data;
        this.rtsp.setAudio(frame.data, this.audio.sampleRate, this.audio.channels);
        this.tryBuildMuxer();
      } else {
        this.rtsp.pushAac(frame.data, false);
        if (this.muxer !== null && this.muxer.hasAudio()) {
          try {
            /* 与视频同一锚点（首帧墙钟），否则音轨会比画面早/晚几秒 */
            const baseMs: number = this.videoWallBase > 0 ? this.videoWallBase : this.streamStartMs;
            const audioPts: number = Math.max(0, Date.now() - baseMs);
            const seg: ArrayBuffer = this.muxer.buildAudioSegment(frame.data, audioPts);
            if (seg.byteLength > 0) { this.server.pushMp4Segment(seg, false); }
          } catch (e) {
            Log.warn(TAG, 'fMP4 音频分片失败: ' + JSON.stringify(e));
          }
        }
      }
    };
    /* 把相机控制能力注入 HTTP 层，让对端控制台能遥控本机摄像头 */
    this.server.control = {
      switchCamera: (): boolean => { this.switchLens(); return true; },
      setZoom: (v: number): boolean => { this.cam.setZoom(v); this.zoom = v; return true; },
      setTorch: (on: boolean): boolean => {
        const ok: boolean = this.cam.setTorch(on);
        if (ok) { this.torchOn = on; }
        return ok;
      },
      setFocus: (_mode: string): boolean => { return false; },
      setNight: (on: boolean): boolean => { this.nightOn = on; return true; },
      setExposure: (v: number): boolean => { this.cam.setExposureBias(v); this.exposure = v; return true; },
      setBitrate: (v: number): boolean => {
        this.bitrate = Math.floor(v);
        this.applyEncoderParams();
        return true;
      },
      setGop: (v: number): boolean => {
        this.gop = Math.floor(v);
        this.applyEncoderParams();
        return true;
      },
      setFps: (v: number, fixed: boolean): boolean => {
        if (fixed) { this.fixedFps = Math.floor(v); }
        else { this.fpsLimit = Math.floor(v); }
        this.applyEncoderParams();
        return true;
      },
      setResolution: (w: number, h: number): boolean => {
        this.applyResolution(Math.floor(w), Math.floor(h));
        return true;
      },
      setMirror: (on: boolean): boolean => {
        this.mirrorOn = on;
        try { this.pref?.putSync('mirror', on); this.pref?.flush(); } catch (e) {}
        return true;
      },
      setAudio: (on: boolean): boolean => {
        if (!this.running) { this.micOn = on; return true; }
        const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
        if (on) {
          this.audio.start(ctx).then((ok: boolean) => {
            if (ok) {
              const asc: ArrayBuffer = this.audio.asc();
              if (asc.byteLength > 0) {
                this.currentAsc = asc;
                this.rtsp.setAudio(asc, this.audio.sampleRate, this.audio.channels);
                this.tryBuildMuxer();
              }
            }
          });
        } else {
          this.audio.stop().then(() => {
            this.rtsp.clearAudio();
            this.currentAsc = null;
            this.tryBuildMuxer();
          });
        }
        return true;
      },
      setRtsp: (on: boolean): boolean => {
        this.rtspOn = on;
        if (!this.running) { return true; }
        if (on) {
          this.rtsp.configure(this.pwd);
          this.rtsp.start();
        } else {
          this.rtsp.stop();
        }
        return true;
      },
      setPassword: (pwd: string): boolean => {
        this.pwd = pwd;
        this.server.configure(pwd);
        this.rtsp.configure(pwd);
        const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
        SecretStore.save(ctx, 'pwd', pwd).catch(() => {});
        return true;
      },
      forceIdr: (): boolean => this.encoder.forceIdr(),
      setPaused: (on: boolean): boolean => {
        this.paused = on;
        this.cam.setEncodingEnabled(!on);
        this.encodingPausedForIdle = false;
        this.idleSinceMs = 0;
        return true;
      },
      setJpegQuality: (v: number): boolean => { this.cam.jpegQuality = v; return true; },
      getJpegQuality: (): number => this.cam.jpegQuality,
      snapshot: (): Record<string, Object> => {
        const zr: number[] = this.cam.zoomRange();
        const res: SupportedRes[] = [];
        for (const s of this.sizes) { res.push({ w: s.w, h: s.h } as SupportedRes); }
        if (res.length === 0) { res.push({ w: this.resW, h: this.resH } as SupportedRes); }
        const addrs: string[] = [];
        for (const ip of this.ips) { addrs.push(ip.addr); }
        const snap: Record<string, Object> = {
          'zoom': zr[1] > 1 ? this.zoom : 1, 'maxZoom': zr[1],
          'exposure': this.exposure, 'minExposure': -4, 'maxExposure': 4,
          'torch': this.torchOn, 'hasTorch': this.cam.torchSupported(),
          'focus': 'continuous', 'night': this.nightOn,
          'bitrate': this.bitrate, 'gop': this.gop,
          'fpsLimit': this.fpsLimit, 'fixedFps': this.fixedFps,
          'quality': this.quality, 'mirror': this.mirrorOn,
          'rtspEnabled': this.rtspOn,
          'audioEnabled': this.micOn, 'audioRunning': this.audio.isRunning(),
          'audioSampleRate': this.audio.sampleRate,
          'idlePaused': this.encodingPausedForIdle,
          'manualPaused': this.paused,
          'jpegFrameSource': this.cam.isJpegSourceReady(),
          'codecHex': this.muxer !== null ? this.muxer.codecHex() : '',
          'addresses': addrs, 'supported': res
        };
        return snap;
      }
    };
  }

  /**
   * H.264 编码输出（NAPI threadsafe function 已切回主线程）。
   * config 帧里提 SPS/PPS 建 muxer；媒体帧切 NALU 后封装成 moof/mdat 推给观看者。
   */
  private onH264Frame(frame: H264Frame): void {
    const nalus: ArrayBuffer[] = Fmp4Muxer.splitAnnexB(frame.data);
    if (frame.config) {
      let sps: ArrayBuffer | null = null;
      let pps: ArrayBuffer | null = null;
      for (const n of nalus) {
        const u: Uint8Array = new Uint8Array(n);
        if (u.length === 0) { continue; }
        const type: number = u[0] & 0x1F;
        if (type === 7) { sps = n; }
        else if (type === 8) { pps = n; }
      }
      if (sps !== null && pps !== null) {
        this.currentSps = sps;
        this.currentPps = pps;
        this.tryBuildMuxer();
      }
      return;
    }
    /* 刷新 HTTP 状态统计：帧序号/分辨率/fps，让 /api/state 如实反映硬编推流 */
    this.server.noteEncodedFrame(this.resW, this.resH, frame.data.byteLength);
    /* 编码器给的 pts 是系统开机时长（ns→ms），直接当 tfdt 会得到几十万秒，
       和音频（推流相对时间）差出几天，播放器两条轨对不上就整段解析失败。
       这里统一归一到"首帧 = 0"的相对时间轴，音频也用同一锚点。 */
    if (this.videoPtsBase < 0) {
      this.videoPtsBase = frame.ptsMs;
      this.videoWallBase = Date.now();
    }
    const relPts: number = Math.max(0, frame.ptsMs - this.videoPtsBase);
    /* 三个通道共用这帧：任一通道失败不影响另外两个 */
    this.rtsp.pushH264(frame);
    /* 裸 H.264（/h264、/stream.h264）：AnnexB 原样转发，不做容器封装 */
    this.server.pushH264AnnexB(frame.data, frame.keyFrame);
    if (this.muxer === null) { return; }
    try {
      const seg: ArrayBuffer = this.muxer.buildMediaSegment(nalus, frame.keyFrame, relPts);
      this.server.pushMp4Segment(seg, frame.keyFrame);
    } catch (e) {
      Log.warn(TAG, 'fMP4 分片失败: ' + JSON.stringify(e));
    }
  }

  /** SPS/PPS 与（开麦时的）ASC 都到齐后再建 muxer，避免 init segment 变更 */
  private tryBuildMuxer(): void {
    if (this.currentSps === null || this.currentPps === null) { return; }
    if (this.micOn && this.currentAsc === null) { return; }
    const fps: number = this.fpsLimit > 0 ? this.fpsLimit : 30;
    /* 编码器每个 IDR 都会重发 SPS/PPS。参数没变就不能重建 muxer ——
       否则 tfhd 序号归零、分片时间轴错乱，播放器会中途断流。 */
    const key: string = this.resW + 'x' + this.resH + '@' + fps +
      '|' + this.bytesKey(this.currentSps) + '|' + this.bytesKey(this.currentPps) +
      '|' + (this.currentAsc !== null ? this.bytesKey(this.currentAsc) : 'none');
    if (this.muxer !== null && key === this.muxerKey) { return; }
    try {
      this.rtsp.setSpsPps([this.currentSps, this.currentPps], this.resW, this.resH, fps);
      const muxer: Fmp4Muxer = new Fmp4Muxer(this.resW, this.resH, fps,
        this.currentSps, this.currentPps);
      if (this.currentAsc !== null) {
        muxer.setAudio(this.currentAsc, this.audio.sampleRate, this.audio.channels);
      }
      const init: ArrayBuffer = muxer.buildInitSegment();
      if (init.byteLength === 0) { return; }
      this.muxer = muxer;
      this.muxerKey = key;
      this.server.setMp4Init(init);
      /* 裸 H.264 通道需要 AnnexB 原始 SPS/PPS（不是 avcC 里的长度前缀形式） */
      if (this.currentSps !== null && this.currentPps !== null) {
        this.server.setH264Params(this.currentSps, this.currentPps);
      }
      Log.info(TAG, 'fMP4 初始化完成 codec=' + muxer.codecHex() +
        (muxer.hasAudio() ? ' +AAC' : ''));
    } catch (e) {
      Log.warn(TAG, 'fMP4 初始化失败: ' + JSON.stringify(e));
    }
  }

  private bytesKey(buf: ArrayBuffer): string {
    const v: Uint8Array = new Uint8Array(buf);
    let s: string = '';
    for (let i = 0; i < v.length && i < 64; i++) {
      s += v[i].toString(16);
    }
    return s;
  }

  /** 码率/GOP/帧率滑杆提交后立刻作用到运行中的编码器 */
  private applyEncoderParams(): void {
    if (!this.running) { return; }
    /* 自适应码率开启时，按当观看人数下调 —— 人越多越要降，
       否则上行先满、所有人一起卡（安卓侧同策略） */
    const baseKbps: number = this.bitrate > 0 ? this.bitrate : 2000;
    this.server.setBaseBitrate(baseKbps);
    const effectiveKbps: number = this.server.suggestedBitrateKbps(baseKbps);
    if (this.server.isAdaptive() && effectiveKbps !== baseKbps) {
      Log.info(TAG, '自适应码率生效 ' + baseKbps + ' → ' + effectiveKbps + ' kbps');
    }
    const bitrateBps: number = effectiveKbps * 1000;
    const fps: number = this.fpsLimit > 0 ? this.fpsLimit : 30;
    if (!this.encoder.setParameter(bitrateBps, this.gop, fps)) {
      this.toast('该机型不支持热改编码参数，下次启动推流生效');
    }
  }

  private async registerMdns(ctx: common.UIAbilityContext): Promise<void> {
    if (this.mdnsInfo !== null) { return; }
    try {
      const info: mdns.LocalServiceInfo = {
        serviceType: '_camstream._tcp',
        serviceName: 'CamStream-' + this.resW + 'x' + this.resH,
        port: NetConst.HTTP_PORT
      };
      this.mdnsInfo = await mdns.addLocalService(ctx, info);
      Log.info(TAG, 'mDNS 已广播 _camstream._tcp');
    } catch (e) {
      Log.warn(TAG, 'mDNS 广播失败（不影响直连）: ' + JSON.stringify(e));
    }
  }

  private async unregisterMdns(ctx: common.UIAbilityContext): Promise<void> {
    if (this.mdnsInfo === null) { return; }
    try { await mdns.removeLocalService(ctx, this.mdnsInfo); } catch (e) {}
    this.mdnsInfo = null;
  }

  /** 连接在线/历史：数据来自 HTTP 与 RTSP 的真实会话表 */
  private refreshConns(): void {
    const entries: ConnEntry[] = this.server.connections();
    const nowMs: number = Date.now();
    const live: ConnItem[] = [];
    for (const e of entries) {
      const sec: number = Math.max(0, Math.floor((nowMs - e.startMs) / 1000));
      live.push({ kind: e.kind, ip: e.ip, via: e.ua, dur: sec + 's' });
    }
    this.conns = live;
    // 见过的连接进入历史，保留最近 20 条
    for (const l of live) {
      if (!this.containsConn(l)) { this.history.push(l); }
    }
    if (this.history.length > 20) {
      this.history = this.history.slice(this.history.length - 20);
    }
  }

  private containsConn(item: ConnItem): boolean {
    for (const h of this.history) {
      if (h.ip === item.ip && h.kind === item.kind) { return true; }
    }
    return false;
  }

  /** 无人观看超过 10s 时停相机编码输出（保留本地预览），有人接入自动恢复 */
  private refreshIdlePower(): void {
    if (!this.running || this.paused) { return; }
    const httpClients: number = this.server.clientCount();
    const rtspClients: number = this.rtsp.stats().clients;
    if (httpClients + rtspClients > 0) {
      this.idleSinceMs = 0;
      if (this.encodingPausedForIdle) {
        this.cam.setEncodingEnabled(true);
        this.encodingPausedForIdle = false;
        Log.info(TAG, '有观看者接入，恢复编码输出');
      }
      return;
    }
    if (this.idleSinceMs === 0) { this.idleSinceMs = Date.now(); return; }
    if (!this.encodingPausedForIdle && Date.now() - this.idleSinceMs > 10000) {
      this.cam.setEncodingEnabled(false);
      this.encodingPausedForIdle = true;
      Log.info(TAG, '10 秒无人观看，暂停编码输出省电');
    }
  }

  aboutToDisappear(): void {
    /* 窗口监听解绑，避免页面进出累积回调 */
    const win: window.Window | null = this.win;
    if (win !== null && this.avoidCb !== null) {
      try { win.off('avoidAreaChange', this.avoidCb); } catch (e) {}
    }
    this.avoidCb = null;
    this.win = null;
    /* 推流栈逆序释放，避免离开页面后 8080/8554 仍在监听 */
    if (this.idleTimer >= 0) { clearInterval(this.idleTimer); this.idleTimer = -1; }
    if (this.connTimer >= 0) { clearInterval(this.connTimer); this.connTimer = -1; }
    this.unregisterMdns(this.getUIContext().getHostContext() as common.UIAbilityContext);
    this.server.setRunning(false);
    this.server.stop();
    this.rtsp.stop();
    this.audio.stop();
    this.encoder.stop();
    this.muxer = null;
    this.muxerKey = '';
    this.videoPtsBase = -1;
    this.videoWallBase = 0;
    this.cam.close();
  }

  private t(): AppTheme {
    return themeOf(this.dark);
  }

  private randomPwd(): string {
    const rand: cryptoFramework.Random = cryptoFramework.createRandom();
    let s: string = '';
    while (s.length < 6) {
      const b: Uint8Array = rand.generateRandomSync(8).data;
      for (let i = 0; i < b.length && s.length < 6; i++) {
        // 拒绝模偏差：丢弃 >= 250 的字节，保证 0~9 均匀
        if (b[i] < 250) { s += (b[i] % 10).toString(); }
      }
    }
    return s;
  }

  private refreshSizes(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const list: ProfileItem[] = this.cam.supportedSizes(ctx, this.lens);
    const out: SizeItem[] = [];
    for (const p of list) {
      out.push({ w: p.width, h: p.height });
    }
    this.sizes = out;
    if (out.length > 0) {
      // 只在当前尺寸不在支持列表（或首次探测）时才回落默认 720p。
      // 原来无条件重置 —— 推流重启（applyResolution→stopStream→startStream）
      // 结尾会调到这里，把用户刚选的分辨率覆盖回 720p：相机实际已切档，
      // 但 muxer/SDP/状态全按 720p 记录（真机 2026-11-25 复现）。
      const hasCur: boolean = out.some((s: SizeItem) => s.w === this.resW && s.h === this.resH);
      if (this.resW <= 0 || !hasCur) {
        let pick: SizeItem = out[0];
        for (const s of out) {
          if (s.w === 1280 && s.h === 720) { pick = s; break; }
          if (s.w * s.h <= 1280 * 720 && s.w * s.h > pick.w * pick.h) { pick = s; }
        }
        this.resW = pick.w;
        this.resH = pick.h;
      }
    }
  }

  private refreshIps(): void {
    const out: IpItem[] = [];
    try {
      const nets = connection.getAllNetsSync();
      for (const n of nets) {
        try {
          const p = connection.getConnectionPropertiesSync(n);
          for (const la of p.linkAddresses) {
            const addr: string = la.address.address;
            if (addr.length > 0 && addr !== '127.0.0.1' && addr !== '::1') {
              const v6: boolean = addr.indexOf(':') >= 0;
              let dup = false;
              for (const o of out) {
                if (o.addr === addr) { dup = true; }
              }
              if (!dup) { out.push({ v6: v6, addr: addr }); }
            }
          }
        } catch (e) {
        }
      }
    } catch (e) {
      Log.warn(TAG, '读取本机地址失败');
    }
    this.ips = out;
  }

  private primaryIp(): string {
    for (const it of this.ips) {
      if (!it.v6 && !it.addr.startsWith('169.254')) { return it.addr; }
    }
    return this.ips.length > 0 ? this.ips[0].addr : '';
  }

  private streamUrls(): string[] {
    const ip: string = this.primaryIp();
    if (ip.length === 0) { return []; }
    const host: string = ip.indexOf(':') >= 0 ? '[' + ip + ']' : ip;
    return [
      'http://' + host + ':8080/video',
      'http://' + host + ':8080/stream.mp4',
      'http://' + host + ':8080/snapshot.jpg',
      'rtsp://' + host + ':8554/live'
    ];
  }

  private urlLabels(): string[] {
    return ['MJPEG', 'H.264', '快照', 'RTSP'];
  }

  /* ───────── 相机 ───────── */
  private async requestCamera(): Promise<boolean> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const perm: Permissions = 'ohos.permission.CAMERA';
      const at = abilityAccessCtrl.createAtManager();
      const res = await at.requestPermissionsFromUser(ctx, [perm]);
      return res.authResults.length > 0 && res.authResults[0] === 0;
    } catch (e) {
      return false;
    }
  }

  private async startStream(): Promise<void> {
    if (this.starting) { return; }
    this.starting = true;
    this.streamStartMs = Date.now();
    this.currentSps = null;
    this.currentPps = null;
    this.currentAsc = null;
    this.videoPtsBase = -1;
    this.videoWallBase = 0;
    const ok: boolean = await this.requestCamera();
    if (!ok) {
      this.starting = false;
      this.toast('请先授予摄像头权限');
      return;
    }
    if (this.surfaceId.length === 0) {
      this.starting = false;
      this.toast('预览尚未就绪，请稍后再试');
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;

    /* 1) 先启动 H.264 编码器，拿到它的输入 surfaceId（必须早于相机 open） */
    const fps: number = this.fpsLimit > 0 ? this.fpsLimit : 30;
    const bitrateBps: number = this.bitrate > 0 ? this.bitrate * 1000 : 2000000;
    const encoderSurfaceId: string | null =
      this.encoder.start(this.resW, this.resH, fps, bitrateBps, this.gop);
    if (encoderSurfaceId === null) {
      this.starting = false;
      this.toast('H.264 编码器启动失败，无法推流');
      return;
    }

    /* 2) 相机同时写预览 surface 和编码器 surface */
    const opened: boolean = await this.cam.open(ctx, this.surfaceId, this.lens,
      this.resW, this.resH, encoderSurfaceId);
    if (!opened) {
      this.encoder.stop();
      this.starting = false;
      this.toast('打开相机失败，请检查是否被其他应用占用');
      return;
    }

    /* 3) HTTP 服务端最后启动：确保连上就能拿到 init 段 */
    this.server.configure(this.pwd.length > 0 ? this.pwd : '123456');
    this.server.setFrontCamera(this.lens === 'front');
    const served: boolean = await this.server.start();
    if (!served) {
      this.encoder.stop();
      await this.cam.close();
      this.starting = false;
      this.toast('HTTP 服务启动失败（8080 端口被占用？）');
      return;
    }
    this.server.setRunning(true);

    /* 4) RTSP 服务端（8554）：失败只影响该通道，HTTP 继续可用 */
    if (this.rtspOn) {
      this.rtsp.configure(this.pwd.length > 0 ? this.pwd : '123456');
      const rtspOk: boolean = await this.rtsp.start();
      if (!rtspOk) { this.toast('RTSP 8554 启动失败，HTTP 通道仍可用'); }
    }

    /* 5) 麦克风 + AAC：拿不到 ASC 时 SDP 自动只报视频轨 */
    if (this.micOn) {
      const audioOk: boolean = await this.audio.start(ctx);
      if (audioOk) {
        const asc: ArrayBuffer = this.audio.asc();
        if (asc.byteLength > 0) {
          this.currentAsc = asc;
          this.rtsp.setAudio(asc, this.audio.sampleRate, this.audio.channels);
          // 音频帧回调的 config 分支在部分机型不触发，这里主动建带音轨的 muxer
          this.tryBuildMuxer();
          Log.info(TAG, 'AAC ASC 已注入 SDP + fMP4，len=' + asc.byteLength);
        }
      } else {
        this.toast('麦克风启动失败，视频推流不受影响');
      }
    } else {
      this.rtsp.clearAudio();
    }

    /* 6) 前台推流期间保持屏幕常亮：鸿蒙不允许熄屏后继续采集 */
    try { this.win?.setWindowKeepScreenOn(true); } catch (e) {}

    /* 7) 空闲省电巡检：2s 一次，10s 无人看则停编码输出 */
    this.idleSinceMs = 0;
    this.encodingPausedForIdle = false;
    if (this.idleTimer >= 0) { clearInterval(this.idleTimer); }
    this.idleTimer = setInterval(() => { this.refreshIdlePower(); }, 2000);
    if (this.connTimer >= 0) { clearInterval(this.connTimer); }
    this.connTimer = setInterval(() => { this.refreshConns(); }, 2000);
    this.registerMdns(ctx);

    this.starting = false;
    this.running = true;
    this.paused = false;
    this.resW = this.cam.previewW;
    this.resH = this.cam.previewH;
    const zr: number[] = this.cam.zoomRange();
    this.zoomMax = zr[1];
    this.camInfo = (this.lens === 'front' ? '前置 ' : '后置 ') + this.resW + '×' + this.resH;
    this.refreshSizes();
    this.refreshIps();
    this.toast('推流已启动 · HTTP :8080 /stream.mp4');
  }

  private async stopStream(): Promise<void> {
    /* 逆序释放：先停所有对外通道让观看者收到断开，再停编码器、麦克风、相机 */
    if (this.idleTimer >= 0) { clearInterval(this.idleTimer); this.idleTimer = -1; }
    if (this.connTimer >= 0) { clearInterval(this.connTimer); this.connTimer = -1; }
    this.unregisterMdns(this.getUIContext().getHostContext() as common.UIAbilityContext);
    this.idleSinceMs = 0;
    if (this.encodingPausedForIdle) {
      this.cam.setEncodingEnabled(true);
      this.encodingPausedForIdle = false;
    }
    this.server.setRunning(false);
    await this.server.stop();
    await this.rtsp.stop();
    await this.audio.stop();
    this.encoder.stop();
    this.muxer = null;
    this.muxerKey = '';
    this.videoPtsBase = -1;
    this.videoWallBase = 0;
    this.currentSps = null;
    this.currentPps = null;
    this.currentAsc = null;
    await this.cam.close();
    try { this.win?.setWindowKeepScreenOn(false); } catch (e) {}
    this.running = false;
    this.paused = false;
    this.torchOn = false;
    this.camInfo = '';
    this.toast('推流已停止，摄像头已释放');
  }

  private async switchLens(): Promise<void> {
    if (!this.lensInfo.hasFront || !this.lensInfo.hasBack) {
      this.toast('本机没有可切换的前后摄像头');
      return;
    }
    this.lens = this.lens === 'back' ? 'front' : 'back';
    if (this.running) {
      /* 必须整条链路重建：只重开相机会丢掉 encoderSurfaceId，
         编码器再也收不到帧（旧实现的「切镜头后黑屏」）。 */
      await this.stopStream();
      await this.startStream();
      this.toast('已切到' + (this.lens === 'front' ? '前置' : '后置') + '，推流已恢复');
    } else {
      this.toast('已切到' + (this.lens === 'front' ? '前置' : '后置'));
    }
    this.refreshSizes();
  }

  private toast(msg: string): void {
    this.getUIContext().getPromptAction().showToast({ message: msg, duration: 1800 });
  }

  private copy(text: string, label: string): void {
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      this.toast('已复制 ' + label + '：' + text);
    }).catch(() => {
      this.toast('复制失败');
    });
  }

  private goModeSelect(): void {
    try {
      this.pref?.putSync('remember_mode', false);
      this.pref?.flush();
    } catch (e) {
    }
    this.getUIContext().getRouter().replaceUrl({ url: 'pages/ModeSelect' }).catch(() => {});
  }

  /* ───────── 头部 ───────── */
  @Builder
  headerCard() {
    Row({ space: SP.M }) {
      /* 品牌徽标：让头部从「一条信息栏」变成有焦点的品牌卡 */
      Stack() {
        AppIcon({ name: 'camera', px: 22, color: this.t().onBrand })
      }
      .width(44).height(44).borderRadius(14)
      .linearGradient({
        angle: 145,
        colors: [[this.t().brand, 0], [this.t().brandGradientEnd, 1]]
      })
      .border({ width: 0.5, color: this.t().rimLight })

      Column({ space: 3 }) {
        Row({ space: SP.S }) {
          Text('云眸')
            .fontSize(FS.HEAD).fontWeight(FontWeight.Bold)
            .fontColor(this.t().text1)
          if (this.running) {
            Pill({ text: 'LIVE', tone: 'danger', small: true })
          }
        }
        Text(this.running
          ? ((this.lens === 'front' ? '前置  ' : '后置  ') + this.resW + '×' + this.resH
            + (this.fixedFps > 0 ? ('  ·  固定 ' + this.fixedFps + 'fps') : (this.fpsLimit > 0 ? ('  ·  上限 ' + this.fpsLimit + 'fps') : '  ·  自动帧率'))
            + (this.micOn ? '  ·  录音中' : ''))
          : '前台推流 · IP 摄像头')
          .fontSize(FS.MICRO).fontColor(this.t().text3)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1).alignItems(HorizontalAlign.Start)

      IconButton({
        icon: this.dark ? 'sun' : 'moon', px: 36, iconSize: 17, variant: 'glass',
        onTap: () => { ThemeStore.toggle(); }
      })
      IconButton({
        icon: 'switch', px: 36, iconSize: 17, variant: 'glass',
        onTap: () => { this.goModeSelect(); }
      })
    }
    .width('100%')
    .padding({ left: SP.L, right: SP.S, top: SP.L, bottom: SP.L })
    .backgroundColor(this.t().glassFill)
    .backgroundBlurStyle(blurStyle(GlassLevel.THIN))
    .border({ width: 0.5, color: this.t().hairline })
    .borderRadius(20)
    .shadow({ radius: 22, color: this.t().glassShadow, offsetX: 0, offsetY: 8 })
  }

  /* ───────── 预览卡 ───────── */
  @Builder
  previewCard() {
    Column() {
      Stack({ alignContent: Alignment.TopStart }) {
        if (this.previewVisible) {
          XComponent({ id: 'camPreview', type: XComponentType.SURFACE, controller: this.xc })
            .width('100%').height('100%')
            .scale({ x: this.mirrorOn ? -1 : 1 })
            .onLoad(() => {
              this.surfaceId = this.xc.getXComponentSurfaceId();
              Log.info(TAG, '预览 surface 就绪');
              // 首次自动启动，或从「隐藏预览」切回时重建预览输出
              if ((this.autoStart || this.running) && !this.cam.isOpen()) {
                this.startStream();
              }
            })
        } else {
          Column({ space: SP.S }) {
            AppIcon({ name: 'camera', px: 30, color: this.t().text3 })
            Text('预览已关闭 · 省电模式')
              .fontSize(FS.CAP).fontColor(this.t().text3)
            Text(this.running ? '推流服务继续运行，其他设备仍可观看' : '推流服务未启动')
              .fontSize(FS.MICRO).fontColor(this.t().text3)
          }
          .width('100%').height('100%').justifyContent(FlexAlign.Center)
        }

        /* 电影感渐变罩：上/下略压暗，让状态胶囊与角标始终清楚，也避免纯黑矩形显得空 */
        Row()
          .width('100%').height('100%')
          .linearGradient({
            angle: 180,
            colors: [
              ['rgba(0,0,0,0.42)', 0],
              ['rgba(0,0,0,0)', 0.35],
              ['rgba(0,0,0,0)', 0.68],
              ['rgba(0,0,0,0.34)', 1]
            ]
          })
          .hitTestBehavior(HitTestMode.None)

        /* 左上：状态胶囊 */
        Row({ space: SP.S }) {
          if (!this.running) {
            Row({ space: 5 }) {
              Row().width(6).height(6).borderRadius(3).backgroundColor(ON_IMAGE.danger)
              Text('未推流').fontSize(FS.MICRO).fontColor(ON_IMAGE.danger)
            }
            .padding({ left: 9, right: 9, top: 5, bottom: 5 })
            .backgroundColor(ON_IMAGE.scrim)
            .borderRadius(RD.CHIP)
          } else if (this.paused) {
            Row({ space: 5 }) {
              AppIcon({ name: 'pause', px: 11, color: ON_IMAGE.warn })
              Text('已暂停').fontSize(FS.MICRO).fontColor(ON_IMAGE.warn)
            }
            .padding({ left: 9, right: 9, top: 5, bottom: 5 })
            .backgroundColor(ON_IMAGE.scrim)
            .borderRadius(RD.CHIP)
          } else {
            Row({ space: 5 }) {
              Row().width(6).height(6).borderRadius(3).backgroundColor(ON_IMAGE.success)
              Text('推流中').fontSize(FS.MICRO).fontColor(ON_IMAGE.success)
            }
            .padding({ left: 9, right: 9, top: 5, bottom: 5 })
            .backgroundColor(ON_IMAGE.scrim)
            .borderRadius(RD.CHIP)
          }
          Blank()
          IconButton({
            icon: this.previewVisible ? 'image' : 'camera',
            px: 30, iconSize: 15, variant: 'plain', tone: 'plain',
            colorOverride: ON_IMAGE.text, bgOverride: ON_IMAGE.scrimSoft,
            onTap: () => {
              this.previewVisible = !this.previewVisible;
              // 隐藏预览时停掉相机输出，避免往已销毁的 surface 送帧
              if (!this.previewVisible && this.running) { this.cam.close(); }
            }
          })
        }
        .width('100%').padding({ left: 10, right: 10, top: 10 })

        /* 右下：fps / 尺寸角标 */
        Row() {
          Blank()
          Row({ space: 6 }) {
            Text(this.running ? '预览中' : '就绪').fontSize(FS.MICRO).fontColor(ON_IMAGE.text)
            Text(this.resW + '×' + this.resH).fontSize(FS.MICRO).fontColor(ON_IMAGE.text2)
            Text('H.264').fontSize(FS.MICRO).fontColor(ON_IMAGE.text2)
          }
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .backgroundColor(ON_IMAGE.scrimSoft)
          .borderRadius(8)
        }
        .width('100%').height('100%')
        .alignItems(VerticalAlign.Bottom)
        .padding({ right: 10, bottom: 10 })
        .hitTestBehavior(HitTestMode.Transparent)

        /* 中央提示 */
        if (!this.running) {
          Column({ space: 6 }) {
            Text('等待画面')
              .fontSize(FS.CAP).fontColor(ON_IMAGE.text2)
            Text('点下面「启动推流」后这里会显示实时预览')
              .fontSize(FS.MICRO).fontColor(ON_IMAGE.text4)
          }
          .width('100%').height('100%')
          .justifyContent(FlexAlign.Center)
          .hitTestBehavior(HitTestMode.Transparent)
        }
      }
      .width('100%')
      .height(this.previewExpanded ? 380 : 210)
      .backgroundColor(this.t().stage)
      .borderRadius(20)
      .border({ width: 0.5, color: ON_IMAGE.hairline })
      .shadow({ radius: 20, color: this.t().glassShadow, offsetX: 0, offsetY: 8 })
      .clip(true)
      .onClick(() => {
        if (!this.running) {
          this.toast('还没有画面，先点「启动推流」');
          return;
        }
        this.previewExpanded = !this.previewExpanded;
      })
    }
    .width('100%')
  }

  /* ───────── 启停按钮 ───────── */
  @Builder
  startButton() {
    if (!this.running) {
      PrimaryButton({
        text: this.starting ? '正在启动…' : '启动推流',
        icon: 'play', tone: 'brand', busy: this.starting,
        onTap: () => { this.startStream(); }
      })
    } else {
      /* 破坏性操作改成「描边幽灵按钮」：警示足够，但不再是一整块刺眼粉色 */
      Row({ space: SP.S }) {
        AppIcon({ name: 'stop', px: 18, color: this.t().dangerText })
        Text('停止推流')
          .fontSize(FS.BODY).fontWeight(FontWeight.Medium)
          .fontColor(this.t().dangerText)
      }
      .width('100%').height(48)
      .justifyContent(FlexAlign.Center)
      .backgroundColor(this.t().dangerSoft)
      .border({ width: 1, color: this.t().dangerText })
      .borderRadius(RD.FULL)
      .stateStyles({
        pressed: { .scale({ x: 0.97, y: 0.97 }).opacity(0.9) },
        normal: { .scale({ x: 1, y: 1 }).opacity(1) }
      })
      .animation({ duration: MOTION.FAST, curve: Curve.EaseOut })
      .onClick(() => { this.sheet = 'stop'; })
    }
  }

  /* ───────── 分段 Tab（与播放页控制面板同一套形态） ───────── */
  @Builder
  tabBar() {
    Row({ space: 2 }) {
      ForEach(TABS, (it: TabItem) => {
        Column({ space: 3 }) {
          AppIcon({
            name: it.icon, px: 20,
            color: this.tab === it.key ? this.t().brand : this.t().text3
          })
          Text(it.label)
            .fontSize(FS.MICRO)
            .fontWeight(this.tab === it.key ? FontWeight.Bold : FontWeight.Normal)
            .fontColor(this.tab === it.key ? this.t().brand : this.t().text3)
          if (this.tab === it.key) {
            Row()
              .width(18).height(3).borderRadius(2)
              .backgroundColor(this.t().brand)
          }
        }
        .layoutWeight(1)
        .height(52)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.tab === it.key ? this.t().glassFillStrong : Color.Transparent)
        .borderRadius(RD.CTRL)
        .shadow({
          radius: this.tab === it.key ? 6 : 0,
          color: this.tab === it.key ? this.t().shadow : Color.Transparent,
          offsetX: 0, offsetY: 1
        })
        .onClick(() => { this.tab = it.key; })
      }, (it: TabItem) => it.key)
    }
    .width('100%')
    .padding(4)
    .backgroundColor(this.t().fillChip)
    .borderRadius(RD.TILE)
  }

  /* ───────── 设备 Tab ───────── */
  @Builder
  tabDevice() {
    Column({ space: SP.M }) {
      SurfaceCard({ pad: SP.L }) {
        Column() {
          SectionLabel({ text: '摄像头' })

          Row({ space: SP.S }) {
            Row({ space: 6 }) {
              AppIcon({ name: 'switch', px: 16, color: this.t().text1 })
              Text(this.lens === 'front' ? '前置' : '后置')
                .fontSize(FS.BODY).fontColor(this.t().text1).maxLines(1)
            }
            .layoutWeight(1).height(48).justifyContent(FlexAlign.Center)
            .backgroundColor(this.t().glassFill).border({ width: 0.5, color: this.t().hairline }).borderRadius(RD.CTRL)
            .onClick(() => { this.switchLens(); })

            Row({ space: 6 }) {
              AppIcon({ name: 'image', px: 16, color: this.t().text1 })
              Text(this.resW + '×' + this.resH)
                .fontSize(FS.BODY).fontColor(this.t().text1).maxLines(1)
            }
            .layoutWeight(1.6).height(48).justifyContent(FlexAlign.Center)
            .backgroundColor(this.t().glassFill).border({ width: 0.5, color: this.t().hairline }).borderRadius(RD.CTRL)
            .onClick(() => {
              if (this.sizes.length === 0) {
                this.toast('分辨率列表尚未就绪，请先启动推流');
                return;
              }
              this.sheet = 'res';
            })

            IconButton({
              icon: 'reload', px: TAP_MIN, iconSize: 17, variant: 'soft',
              onTap: () => {
                if (this.sizes.length === 0) {
                  this.toast('请先点击「启动推流」');
                  return;
                }
                const i: number = this.sizes.length > 0 ? (this.curSizeIndex() + 1) % this.sizes.length : 0;
                this.applyResolution(this.sizes[i].w, this.sizes[i].h);
                this.toast('已切到 ' + this.resW + '×' + this.resH);
              }
            })
          }
          .width('100%')
          .margin({ bottom: SP.S })

          Text(this.sizes.length > 0
            ? ('采集尺寸 · 共 ' + this.sizes.length + ' 种可选，当前 ' + this.resW + '×' + this.resH)
            : '启动推流后自动探测可用分辨率')
            .fontSize(FS.MICRO).fontColor(this.t().text3)
            .width('100%')
            .margin({ bottom: SP.S })

          Divider().strokeWidth(1).color(this.t().divider).margin({ top: 2, bottom: SP.S })

          SectionLabel({ text: '采集与输出' })
          ToggleRow({
            icon: 'bolt', title: '补光', desc: '光线不足时开启手电筒',
            isOn: this.torchOn,
            onToggle: (on: boolean) => {
              if (!this.running) { this.toast('请先启动推流'); return; }
              if (!this.cam.torchSupported()) { this.toast('本机不支持补光'); return; }
              const ok: boolean = this.cam.setTorch(on);
              this.torchOn = ok ? on : this.torchOn;
              if (!ok) { this.toast('当前相机不支持补光（可能被占用）'); }
            }
          })
          ToggleRow({
            icon: 'switch', title: '镜像', desc: '画面左右翻转',
            isOn: this.mirrorOn,
            onToggle: (on: boolean) => {
              this.mirrorOn = on;
              try { this.pref?.putSync('mirror', on); this.pref?.flush(); } catch (e) {}
            }
          })
          ToggleRow({
            icon: this.micOn ? 'mic' : 'mic_off', title: '麦克风',
            desc: '把环境声音编进视频流', isOn: this.micOn, last: true,
            onToggle: (on: boolean) => {
              this.micOn = on;
              try { this.pref?.putSync('mic', on); this.pref?.flush(); } catch (e) {}
              if (!this.running) {
                this.toast(on ? '麦克风已开启，下次启动推流生效' : '麦克风已关闭');
                return;
              }
              const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
              if (on) {
                this.audio.start(ctx).then((ok: boolean) => {
                  if (!ok) { this.micOn = false; this.toast('麦克风启动失败'); return; }
                  const asc: ArrayBuffer = this.audio.asc();
                  if (asc.byteLength > 0) {
                    this.currentAsc = asc;
                    this.rtsp.setAudio(asc, this.audio.sampleRate, this.audio.channels);
                    this.tryBuildMuxer();
                  }
                  this.toast('麦克风已开启，RTSP + fMP4 音轨已加入');
                });
              } else {
                this.audio.stop().then(() => {
                  this.rtsp.clearAudio();
                  this.currentAsc = null;
                  this.tryBuildMuxer();
                  this.toast('麦克风已关闭');
                });
              }
            }
          })
        }
      }
    }
    .width('100%')
  }

  /** 分辨率必须重建相机会话与编码器才能生效，推流中自动重启链路 */
  private applyResolution(w: number, h: number): void {
    if (w === this.resW && h === this.resH) { return; }
    this.resW = w;
    this.resH = h;
    if (this.running) {
      this.stopStream().then(() => { this.startStream(); });
    }
  }

  private curSizeIndex(): number {
    for (let i = 0; i < this.sizes.length; i++) {
      if (this.sizes[i].w === this.resW && this.sizes[i].h === this.resH) { return i; }
    }
    return 0;
  }

  /* ───────── 画面 Tab ───────── */
  @Builder
  tabPicture() {
    Column({ space: SP.M }) {
      SurfaceCard({ pad: SP.L }) {
        Column() {
          SectionLabel({ text: '基础' })
          SliderRow({
            icon: 'sun', label: '亮度',
            value: this.exposure, min: -12, max: 12, step: 1,
            valueText: (this.exposure > 0 ? '+' : '') + this.exposure + '档',
            onLive: () => {},
            onCommit: (v: number) => {
              this.exposure = v;
              this.cam.setExposureBias(v / 3);
            }
          })
          SliderRow({
            icon: 'image', label: '缩放',
            value: this.zoom, min: 1, max: this.zoomMax, step: 0.1,
            valueText: this.zoom.toFixed(1) + 'x',
            onLive: () => {},
            onCommit: (v: number) => {
              this.zoom = v;
              this.cam.setZoom(v);
            }
          })
          SliderRow({
            icon: 'bolt', label: '画质',
            value: this.quality, min: 30, max: 95, step: 5,
            valueText: this.quality + '%',
            onCommit: (v: number) => { this.quality = v; this.cam.jpegQuality = v; },
            last: true
          })

          Divider().strokeWidth(1).color(this.t().divider).margin({ top: SP.S, bottom: SP.S })
          SectionLabel({ text: '编码与帧率' })
          SliderRow({
            icon: 'clock', label: '帧率上限',
            value: this.fpsLimit, min: 0, max: 30, step: 5,
            valueText: this.fpsLimit === 0 ? '不限' : (this.fpsLimit + 'fps'),
            onCommit: (v: number) => { this.fpsLimit = v; this.applyEncoderParams(); }
          })
          SliderRow({
            icon: 'clock', label: '锁定帧率',
            value: this.fixedFps, min: 0, max: 30, step: 5,
            valueText: this.fixedFps === 0 ? '自动' : (this.fixedFps + 'fps'),
            onCommit: (v: number) => { this.fixedFps = v; this.applyEncoderParams(); }
          })
          SliderRow({
            icon: 'wifi', label: 'H.264 码率',
            value: this.bitrate, min: 300, max: 8000, step: 100,
            valueText: this.bitrate >= 1000
              ? (this.bitrate / 1000).toFixed(1) + ' Mbps'
              : (this.bitrate + ' kbps'),
            onCommit: (v: number) => { this.bitrate = v; this.applyEncoderParams(); }
          })
          SliderRow({
            icon: 'list', label: '关键帧间隔',
            value: this.gop, min: 1, max: 10, step: 1,
            valueText: this.gop + '秒',
            onCommit: (v: number) => { this.gop = v; this.applyEncoderParams(); },
            last: true
          })

          Divider().strokeWidth(1).color(this.t().divider).margin({ top: SP.S, bottom: SP.S })
          SectionLabel({ text: '传感器' })
          SliderRow({
            icon: 'sun', label: 'ISO',
            value: this.iso, min: 0, max: 3200, step: 50,
            valueText: this.iso === 0 ? '自动' : this.iso.toString(),
            onCommit: (v: number) => { this.iso = v; },
            last: true
          })
          SettingRow({
            icon: 'sun', title: '白平衡', desc: '按环境光选择色温',
            trailing: AWB_NAMES[this.awbIdx], tone: 'brand', showArrow: true,
            onTap: () => { this.sheet = 'awb'; }
          })
          ToggleRow({
            icon: 'moon', title: '夜景模式',
            desc: '高 ISO + 长曝光 + 补光，画面更亮但帧率下降',
            isOn: this.nightOn, last: true,
            onToggle: (on: boolean) => { this.nightOn = on; }
          })
        }
      }
    }
    .width('100%')
  }

  /* ───────── 账户 Tab ───────── */
  @Builder
  tabAccount() {
    SurfaceCard({ pad: SP.L }) {
      Column() {
        SectionLabel({ text: '访问密码（网页登录用）' })
        Text(this.pwd)
          .fontSize(34).fontWeight(FontWeight.Bold)
          .fontColor(this.t().brand).letterSpacing(6)
          .width('100%').textAlign(TextAlign.Center)
          .margin({ top: SP.S, bottom: SP.L })

        TextInput({ text: this.pwdInput, placeholder: '新密码（至少 4 位）' })
          .type(InputType.Number)
          .height(48)
          .backgroundColor(this.t().glassFill)
          .border({ width: 0.5, color: this.t().hairline })
          .borderRadius(RD.CTRL)
          .fontSize(FS.BODY)
          .onChange((v: string) => { this.pwdInput = v; })

        Row({ space: SP.S }) {
          Button('修改密码')
            .layoutWeight(1).height(48)
            .fontSize(FS.BODY).fontColor(Color.White)
            .backgroundColor(this.t().brand).borderRadius(RD.FULL)
            .onClick(() => {
              if (this.pwdInput.length < 4) { this.toast('密码至少 4 位'); return; }
              this.pwd = this.pwdInput;
              this.pwdInput = '';
              const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
              SecretStore.save(ctx, 'pwd', this.pwd).catch(() => {});
              this.toast('密码已修改，网页端需用新密码重新登录');
            })
          Button('随机重置')
            .layoutWeight(1).height(48)
            .fontSize(FS.BODY).fontColor(this.t().warnText)
            .backgroundColor(this.t().warnSoft).borderRadius(RD.FULL)
            .onClick(() => {
              this.pwd = this.randomPwd();
              const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
              SecretStore.save(ctx, 'pwd', this.pwd).catch(() => {});
              this.toast('新密码：' + this.pwd);
            })
        }
        .width('100%').margin({ top: SP.M })
      }
    }
  }

  /* ───────── 服务 Tab ───────── */
  @Builder
  channelBtn(label: string, sub: string, isOn: boolean, chKey: string) {
    Column({ space: 3 }) {
      Text(label).fontSize(FS.CAP).fontWeight(FontWeight.Medium)
        .fontColor(isOn ? this.t().successText : this.t().text3)
      Text(sub).fontSize(FS.MICRO).fontColor(this.t().text3)
    }
    .layoutWeight(1).height(58).justifyContent(FlexAlign.Center)
    .backgroundColor(isOn ? this.t().successSoft : this.t().fill)
    .borderRadius(RD.CTRL)
    .border({ width: isOn ? 1 : 0, color: this.t().success })
    .onClick(() => {
      if (chKey === 'rtsp') {
        this.rtspOn = !this.rtspOn;
        if (!this.running) {
          this.toast(this.rtspOn ? 'RTSP 已开启，启动推流后监听 8554' : 'RTSP 已关闭');
        } else if (this.rtspOn) {
          this.rtsp.configure(this.pwd);
          this.rtsp.start().then((ok: boolean) => { this.toast(ok ? 'RTSP 8554 已开启' : 'RTSP 启动失败'); });
        } else {
          this.rtsp.stop().then(() => { this.toast('RTSP 已关闭'); });
        }
        return;
      }
      if (chKey === 'tunnel') {
        this.tunnelOn = !this.tunnelOn;
        this.toast(this.tunnelOn ? '隧道设置已保存（需 HTTP 通道运行）' : '隧道已关闭');
        return;
      }
      if (chKey === 'webrtc') {
        this.webrtcOn = !this.webrtcOn;
        this.toast('鸿蒙端暂无 WebRTC 发布栈，建议使用 fMP4 或 RTSP');
      }
    })
  }

  @Builder
  tabService() {
    Column({ space: SP.M }) {
      SurfaceCard({ pad: SP.L }) {
        Column() {
          SectionLabel({ text: '服务通道' })
          Row({ space: SP.S }) {
            this.channelBtn('RTSP 直连', this.rtspOn ? '8554 已开' : '已关闭', this.rtspOn, 'rtsp')
            this.channelBtn('RTSP 隧道', this.tunnelOn ? '8080 已开' : '已关闭', this.tunnelOn, 'tunnel')
            this.channelBtn('WebRTC', this.webrtcOn ? '已开' : '已关闭', this.webrtcOn, 'webrtc')
          }
          .width('100%').margin({ bottom: SP.S })

          Text('直连 端口8554 · 隧道 端口8080 · WebRTC ' + (this.webrtcOn ? '已开' : '已关'))
            .fontSize(FS.MICRO).fontColor(this.t().text3)
            .width('100%').margin({ bottom: SP.S })

          Divider().strokeWidth(1).color(this.t().divider).margin({ bottom: SP.S })
          SectionLabel({ text: '启动行为' })
          ToggleRow({
            icon: 'play', title: '进入本页自动推流',
            desc: '打开推流页且预览就绪后自动启动（非开机自启）',
            isOn: this.autoStart,
            onToggle: (on: boolean) => {
              this.autoStart = on;
              try { this.pref?.putSync('auto_start', on); this.pref?.flush(); } catch (e) {}
              this.toast(on ? '下次进入本页将自动启动推流' : '已关闭自动推流');
            }
          })
        }
      }

      SurfaceCard({ pad: SP.L }) {
        Column() {
          SectionLabel({ text: '流地址（点击复制）' })
          if (this.streamUrls().length === 0) {
            EmptyHint({ icon: 'wifi', text: '未连接到网络\n连接网络后这里会显示可访问地址' })
          } else {
            ForEach(this.streamUrls(), (u: string, i: number) => {
              Row({ space: SP.M }) {
                Text(this.urlLabels()[i])
                  .fontSize(FS.MICRO).fontColor(this.t().text3).width(54)
                Text(u)
                  .fontSize(FS.MICRO).fontColor(this.t().text1)
                  .layoutWeight(1).maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                AppIcon({ name: 'copy', px: 14, color: this.t().brand })
              }
              .width('100%').height(42)
              .onClick(() => { this.copy(u, this.urlLabels()[i]); })
            }, (u: string) => u)
          }

          Divider().strokeWidth(1).color(this.t().divider).margin({ top: SP.S, bottom: SP.S })
          SectionLabel({ text: '本机访问地址' })
          if (this.ips.length === 0) {
            Text('未检测到网络地址').fontSize(FS.MICRO).fontColor(this.t().text3)
          } else {
            ForEach(this.ips, (it: IpItem, i: number) => {
              Row({ space: SP.S }) {
                Pill({ text: it.v6 ? 'IPv6' : 'IPv4', tone: 'plain', small: true })
                Text(it.addr).fontSize(FS.MICRO).fontColor(this.t().text1)
                  .layoutWeight(1).maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text('复制').fontSize(FS.MICRO).fontColor(this.t().brand)
              }
              .width('100%').height(40)
              .onClick(() => { this.copy(it.addr, '地址'); })
            }, (it: IpItem) => it.addr)
          }
        }
      }
    }
    .width('100%')
  }

  /* ───────── 连接 Tab ───────── */
  @Builder
  tabConnect() {
    Column({ space: SP.M }) {
      SurfaceCard({ pad: SP.L }) {
        Column() {
          SectionLabel({ text: '当前连接' })
          if (this.conns.length === 0) {
            EmptyHint({ icon: 'wifi', text: '暂无设备连接\n对方连上后会显示在这里' })
          } else {
            ForEach(this.conns, (c: ConnItem) => {
              Row({ space: SP.S }) {
                Pill({ text: c.kind, tone: 'brand', small: true })
                Text(c.ip + '  ·  ' + c.via)
                  .fontSize(FS.CAP).fontColor(this.t().text1).layoutWeight(1)
                Text(c.dur).fontSize(FS.MICRO).fontColor(this.t().text3)
              }
              .width('100%').height(44)
            }, (c: ConnItem, i: number) => c.ip + i)
          }

          Divider().strokeWidth(1).color(this.t().divider).margin({ top: SP.S, bottom: SP.S })
          SectionLabel({ text: '连接历史' })
          if (this.history.length === 0) {
            Text('暂无记录').fontSize(FS.MICRO).fontColor(this.t().text3)
              .width('100%').padding({ top: 6, bottom: 6 })
          } else {
            ForEach(this.history, (c: ConnItem, i: number) => {
              Row({ space: SP.S }) {
                Text(c.ip + '  ·  ' + c.kind)
                  .fontSize(FS.MICRO).fontColor(this.t().text2).layoutWeight(1)
                Text(c.dur).fontSize(FS.MICRO).fontColor(this.t().text3)
              }
              .width('100%').height(36).opacity(0.8)
            }, (c: ConnItem, i: number) => 'h' + i)
          }
        }
      }
    }
    .width('100%')
  }

  /* ───────── 弹层 ───────── */
  @Builder
  sheetRes() {
    Column() {
      Text('选择分辨率').fontSize(FS.HEAD).fontWeight(FontWeight.Bold)
        .fontColor(this.t().text1).width('100%').margin({ bottom: SP.M })
      Scroll() {
        Column() {
          ChoiceRow({
            title: '默认（720p 优先）', desc: '自动选择 1280×720 或最接近的尺寸',
            selected: this.resW === 1280 && this.resH === 720,
            onPick: () => {
              let pick: SizeItem | null = null;
              for (const s of this.sizes) {
                if (s.w === 1280 && s.h === 720) { pick = s; break; }
              }
              if (pick !== null) { this.applyResolution(pick.w, pick.h); }
              this.sheet = '';
            }
          })
          ForEach(this.sizes, (s: SizeItem, i: number) => {
            ChoiceRow({
              title: s.w + ' × ' + s.h,
              desc: i === 0 ? '最高分辨率' : '',
              selected: this.resW === s.w && this.resH === s.h,
              last: i === this.sizes.length - 1,
              onPick: () => {
                this.applyResolution(s.w, s.h);
                this.sheet = '';
                this.toast('已切到 ' + s.w + '×' + s.h);
              }
            })
          }, (s: SizeItem) => s.w + 'x' + s.h)
        }
        .width('100%')
      }
      .height(320).width('100%')
    }
    .width('100%').padding(SP.XL)
    .backgroundColor(this.t().glassFillStrong).borderRadius(RD.SHEET)
    .backgroundBlurStyle(blurStyle(GlassLevel.REGULAR))
    .border({ width: 0.5, color: this.t().rimLight })
  }

  @Builder
  sheetAwb() {
    Column() {
      Text('白平衡').fontSize(FS.HEAD).fontWeight(FontWeight.Bold)
        .fontColor(this.t().text1).width('100%').margin({ bottom: SP.M })
      Scroll() {
        Column() {
          ForEach(AWB_NAMES, (n: string, i: number) => {
            ChoiceRow({
              title: n, selected: this.awbIdx === i,
              last: i === AWB_NAMES.length - 1,
              onPick: () => { this.awbIdx = i; this.sheet = ''; }
            })
          }, (n: string) => n)
        }
        .width('100%')
      }
      .height(300).width('100%')
    }
    .width('100%').padding(SP.XL)
    .backgroundColor(this.t().glassFillStrong).borderRadius(RD.SHEET)
    .backgroundBlurStyle(blurStyle(GlassLevel.REGULAR))
    .border({ width: 0.5, color: this.t().rimLight })
  }

  @Builder
  sheetStop() {
    Column({ space: SP.M }) {
      Text('停止推流？').fontSize(FS.HEAD).fontWeight(FontWeight.Bold)
        .fontColor(this.t().text1).width('100%')
      Text('正在观看的设备会立即断开，摄像头也会释放。')
        .fontSize(FS.CAP).fontColor(this.t().text3).width('100%')
      Row({ space: SP.S }) {
        Button('继续推流')
          .layoutWeight(1).height(48).fontSize(FS.BODY)
          .fontColor(this.t().text1).backgroundColor(this.t().glassFill)
          .border({ width: 0.5, color: this.t().hairline })
          .borderRadius(RD.FULL)
          .onClick(() => { this.sheet = ''; })
        Button('停止')
          .layoutWeight(1).height(48).fontSize(FS.BODY)
          .fontColor(Color.White).backgroundColor(this.t().danger)
          .borderRadius(RD.FULL)
          .onClick(() => { this.sheet = ''; this.stopStream(); })
      }
      .width('100%').margin({ top: SP.S })
    }
    .width('100%').padding(SP.XL)
    .backgroundColor(this.t().glassFillStrong).borderRadius(RD.SHEET)
    .backgroundBlurStyle(blurStyle(GlassLevel.REGULAR))
    .border({ width: 0.5, color: this.t().rimLight })
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      /* 品牌渐变底 + 两团可见的环境光：玻璃卡有了真正的折射底色 */
      Column()
        .width('100%').height('100%')
        .linearGradient({
          angle: 165,
          colors: this.dark
            ? [[this.t().bgGradTop, 0], [this.t().bgGradMid, 0.55], [this.t().bgGradBottom, 1]]
            : [[this.t().bgGradTop, 0], [this.t().bgGradMid, 0.5], [this.t().bgGradBottom, 1]]
        })
      Column()
        .width('100%').height('100%')
        .linearGradient({
          angle: 145,
          colors: [[this.t().glowBrand, 0], ['rgba(0,0,0,0)', 0.55]]
        })
        .hitTestBehavior(HitTestMode.None)
      Column()
        .width('100%').height('100%')
        .linearGradient({
          angle: 325,
          colors: [[this.t().glowCool, 0], ['rgba(0,0,0,0)', 0.5]]
        })
        .hitTestBehavior(HitTestMode.None)

      Column() {
        Scroll() {
          Column({ space: SP.M }) {
            this.headerCard()
            this.previewCard()
            this.startButton()
            this.tabBar()

            if (this.tab === 'device') { this.tabDevice(); }
            if (this.tab === 'picture') { this.tabPicture(); }
            if (this.tab === 'account') { this.tabAccount(); }
            if (this.tab === 'service') { this.tabService(); }
            if (this.tab === 'connect') { this.tabConnect(); }

            Column({ space: 4 }) {
              Text('· 推流期间保持前台与屏幕常亮，鸿蒙不支持熄屏后继续采集')
                .fontSize(FS.MICRO).fontColor(this.t().text3)
              Text('· 切换摄像头 / 分辨率会短暂中断约 1 秒')
                .fontSize(FS.MICRO).fontColor(this.t().text3)
              Text('· 通道：HTTP :8080（MJPEG / fMP4 / 快照） · RTSP :8554')
                .fontSize(FS.MICRO).fontColor(this.t().text3)
            }
            .width('100%').alignItems(HorizontalAlign.Start)
            .margin({ top: SP.L, bottom: SP.XXL })
          }
          .width('100%')
          .padding({ left: SP.PAGE, right: SP.PAGE, top: this.topInset + SP.M, bottom: this.bottomInset })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
      }
      .width('100%').height('100%')

      if (this.sheet.length > 0) {
        Column() {
          Column() {
            if (this.sheet === 'res') { this.sheetRes(); }
            if (this.sheet === 'awb') { this.sheetAwb(); }
            if (this.sheet === 'stop') { this.sheetStop(); }
          }
          .width('calc(100% - 32vp)')
          .margin({ bottom: 40 })
        }
        .width('100%').height('100%')
        .justifyContent(FlexAlign.End)
        .backgroundColor(this.t().scrim)
        .onClick(() => { this.sheet = ''; })
        .transition(TransitionEffect.OPACITY.animation({ duration: 180 }))
      }
    }
    .width('100%').height('100%')
  }
}
