import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG = 'CamApi';

/**
 * 服务端状态快照。字段名跟 Android 端 /api/state 一一对应，
 * 只挑观看端用得到的，其余不管。
 */
export interface CamState {
  ready: boolean;
  running: boolean;
  paused: boolean;
  manualPaused: boolean;
  idlePaused: boolean;

  lens: string;
  lensCode: number;
  hasFront: boolean;
  hasBack: boolean;
  hasTorch: boolean;

  resolution: string;
  resolutionW: number;
  resolutionH: number;
  encW: number;
  encH: number;
  codecHex: string;
  h264: boolean;
  h264Ready: boolean;

  bitrate: number;
  fps: number;
  fpsLimit: number;
  fixedFps: number;
  quality: number;
  gop: number;
  adaptive: boolean;

  exposure: number;
  minExposure: number;
  maxExposure: number;
  zoom: number;
  maxZoom: number;
  torch: boolean;
  mirror: boolean;
  night: boolean;
  /** 手动感光度（0 = 自动），部分推流端上报 */
  iso?: number;
  /** 手动快门（微秒，0 = 自动），部分推流端上报 */
  shutter?: number;

  audioEnabled: boolean;
  audioRunning: boolean;

  port: number;
  clients: number;
  videoClients: number;
  rtspEnabled: boolean;
  rtspPort: number;

  /** 分辨率切换失败时的说明（后端新增，切失败才有值） */
  resolutionFallback?: string;
  /**
   * 可选分辨率列表。服务端 /api/state 的 supported 是**对象数组**：
   *   "supported":[{"w":1920,"h":1080}, {"w":1280,"h":720}, ...]
   * 之前误当成字符串数组，界面里拿到的每一项都不是字符串，
   * 渲染出来就是空白 —— 分辨率选项「不显示」的根因。
   */
  supported?: ResOption[];
  /** 实际出图尺寸（MJPEG 原生回调真实宽高，比请求值更可信） */
  actualW?: number;
  actualH?: number;
}

export interface ResOption {
  w: number;
  h: number;
}

export interface CamAddress {
  ip: string;
  iface: string;
  v6: boolean;
  linkLocal: boolean;
}

export interface ProbeResult {
  ok: boolean;
  /** 成功时是 /api/state，失败时为 null */
  state: CamState | null;
  /** 失败原因，直接给用户看 */
  error: string;
}

/**
 * CamStream 服务端 HTTP 客户端。
 *
 * 服务端用的是 Cookie 认证（HttpOnly + SameSite=Lax），没有 CORS 头，
 * 所以：
 *   · 这个类自己维护 cookie 字符串；
 *   · 页面里的资源请求走 ArkWeb 的 onInterceptRequest 代发（见 Player.ets）。
 */
export class CamApi {
  /** 普通请求（状态轮询 / 遥控命令 / 快照）的读超时 */
  static readonly READ_TIMEOUT_MS: number = 6000;
  /**
   * 用户导入的自定义 CA PEM（来自连接页 TLS 设置）。
   * ArkTS @ohos.net.http 的 caData 只接受单张 ≤8000 字节的 PEM 证书；
   * native mbedTLS 侧则支持多张证书链。由 connect 页在应用设置时同步。
   */
  static customCaPem: string = '';
  private base: string = '';
  private cookie: string = '';
  private req: http.HttpRequest | null = null;
  /** 诊断用：state 原文只打印前几次 */
  private stateLogCount: number = 0;

  constructor() {
    this.req = http.createHttp();
  }

  /** 统一处理用户输入的地址：补 http://、去尾斜杠、去误粘的路径 */
  static normalizeHost(raw: string): string {
    let s = (raw || '').trim();
    if (s.length === 0) {
      return '';
    }
    if (!s.startsWith('http://') && !s.startsWith('https://')) {
      s = 'http://' + s;
    }
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  /** 取消息通道的 Cookie（ArkWeb 代发请求时要用） */
  getCookie(): string {
    return this.cookie;
  }

  getBase(): string {
    return this.base;
  }

  /**
   * 用现成的 base/cookie 初始化（不重新登录）。
   *
   * 播放页的 ArkWeb 已经在同源里登录过、把 Cookie 存进了 WebView 的 Cookie 库；
   * 原生侧这个 CamApi 只做状态轮询和遥控，直接复用连接页传来的 base/cookie
   * 即可，没必要再登录一次（重复登录会触发服务端 token 轮换、把 Web 踢下线）。
   */
  adopt(host: string, cookie: string): void {
    this.base = CamApi.normalizeHost(host);
    this.cookie = cookie;
  }

  /** 是否已具备发请求的条件（base + cookie 都有） */
  isReady(): boolean {
    return this.base.length > 0 && this.cookie.length > 0;
  }

  /**
   * 登录。密码走 POST body（application/x-www-form-urlencoded），不进 URL / 代理日志：
   *   POST /api/login  body: pwd=xxxx
   * 服务端同时兼容旧 Android 客户端的 ?pwd= 查询参数。成功后 Set-Cookie 下发 token。
   */
  async login(host: string, pwd: string): Promise<ProbeResult> {
    const base = CamApi.normalizeHost(host);
    if (base.length === 0) {
      return { ok: false, state: null, error: '请填写服务器地址' };
    }
    this.base = base;
    this.cookie = '';

    const url = base + '/api/login';
    try {
      const resp = await this.request(url, http.RequestMethod.POST,
        http.HttpDataType.STRING, CamApi.READ_TIMEOUT_MS,
        'pwd=' + encodeURIComponent(pwd));
      if (resp.responseCode !== 200) {
        const body = typeof resp.result === 'string' ? resp.result : '';
        return {
          ok: false, state: null,
          error: resp.responseCode === 401 ? '密码不对' :
            ('登录失败 HTTP ' + resp.responseCode + (body.length > 0 ? '：' + body.substring(0, 80) : ''))
        };
      }
      /* 从响应头里捞 Set-Cookie。服务端只下发一个 token，取到分号前的部分就够 */
      this.cookie = this.extractCookie(resp.header);
      if (this.cookie.length === 0) {
        return {
          ok: false, state: null,
          error: '登录成功了但响应里没有 Set-Cookie。' +
            '（诊断：' + this.describeHeader(resp.header) + '）'
        };
      }
      const st = await this.fetchState();
      if (st === null) {
        return { ok: false, state: null, error: '登录成功但读取状态失败' };
      }
      return { ok: true, state: st, error: '' };
    } catch (e) {
      return { ok: false, state: null, error: CamApi.describeError(e) };
    }
  }

  async logout(): Promise<void> {
    if (this.base.length === 0) {
      return;
    }
    try {
      await this.request(this.base + '/api/logout', http.RequestMethod.POST);
    } catch (e) {
      hilog.warn(0x0000, TAG, 'logout 失败: %{public}s', CamApi.describeError(e));
    }
    this.cookie = '';
  }

  /** GET /api/state；失败返回 null */
  async fetchState(): Promise<CamState | null> {
    if (this.base.length === 0 || this.cookie.length === 0) {
      return null;
    }
    try {
      const resp = await this.request(this.base + '/api/state', http.RequestMethod.GET);
      if (resp.responseCode !== 200) {
        return null;
      }
      const text = typeof resp.result === 'string' ? resp.result : '';
      if (text.length === 0) {
        return null;
      }
      /* 【诊断】打印 state 原文：核对 paused/manualPaused/idlePaused 与服务端真实情况。
         只在头几次打印，避免 2 秒一次的轮询把日志刷爆。 */
      const parsed = JSON.parse(text) as CamState;
      if (this.stateLogCount < 3) {
        this.stateLogCount++;
        const vc: number = parsed.videoClients === undefined ? -1 : parsed.videoClients;
        hilog.info(0x0000, TAG, 'viewers: clients=%{public}d videoClients=%{public}d',
          parsed.clients, vc);
        hilog.info(0x0000, TAG, 'state raw: %{public}s', text.substring(0, 420));
      }
      return parsed;
    } catch (e) {
      return null;
    }
  }

  /** 通用命令：POST /api/xxx?a=b；返回是否成功 */
  async command(path: string, query: string): Promise<boolean> {
    if (this.base.length === 0) {
      return false;
    }
    const url = this.base + path + (query.length > 0 ? '?' + query : '');
    try {
      const resp = await this.request(url, http.RequestMethod.POST);
      return resp.responseCode === 200;
    } catch (e) {
      hilog.warn(0x0000, TAG, '%{public}s 失败: %{public}s', path, CamApi.describeError(e));
      return false;
    }
  }

  // ── 语义化遥控命令（对齐 Android RemoteControl.kt）──
  // 注意参数名：Android 各端点参数不完全统一（有的用 v、有的用 r/i/b），
  // 这里按 MjpegServer.kt 的 dispatch() 实际读取的参数名来发。

  /** 切换前后摄像头 */
  async switchCamera(): Promise<boolean> { return this.command('/api/switch-camera', ''); }
  /** 轮换分辨率 */
  async cycleResolution(): Promise<boolean> { return this.command('/api/cycle-resolution', ''); }
  /** 指定分辨率 */
  async setResolution(w: number, h: number): Promise<boolean> {
    return this.command('/api/resolution', 'w=' + w + '&h=' + h);
  }
  /** 暂停/恢复推流：paused=true 发 on=0（语义见 Android RemoteControl.setPause） */
  async setPause(paused: boolean): Promise<boolean> {
    return this.command('/api/pause', 'on=' + (paused ? 0 : 1));
  }
  /** 手电筒 */
  async setTorch(on: boolean): Promise<boolean> {
    return this.command('/api/torch', 'on=' + (on ? 1 : 0));
  }
  /** 镜像 */
  async setMirror(on: boolean): Promise<boolean> {
    return this.command('/api/mirror', 'on=' + (on ? 1 : 0));
  }
  /** 麦克风 */
  async setAudio(on: boolean): Promise<boolean> {
    return this.command('/api/audio', 'on=' + (on ? 1 : 0));
  }
  /** 夜景 */
  async setNight(on: boolean): Promise<boolean> {
    return this.command('/api/night', 'on=' + (on ? 1 : 0));
  }
  /** 自适应码率 */
  async setAdaptive(on: boolean): Promise<boolean> {
    return this.command('/api/adaptive', 'on=' + (on ? 1 : 0));
  }
  /** 曝光补偿（档位） */
  async setExposure(v: number): Promise<boolean> {
    return this.command('/api/exposure', 'v=' + v);
  }
  /** 变焦（倍率 1.0~maxZoom） */
  async setZoom(v: number): Promise<boolean> {
    return this.command('/api/zoom', 'v=' + v.toFixed(2));
  }
  /** JPEG 质量 30~95 */
  async setQuality(v: number): Promise<boolean> {
    return this.command('/api/quality', 'v=' + v);
  }
  /** 帧率上限 0~30 */
  async setFpsLimit(v: number): Promise<boolean> {
    return this.command('/api/fps', 'v=' + v);
  }
  /** 锁定帧率 0~30 */
  async setFixedFps(v: number): Promise<boolean> {
    return this.command('/api/fixedfps', 'v=' + v);
  }
  /** 码率：入参 kbps，服务端要 bps（×1000） */
  async setBitrate(kbps: number): Promise<boolean> {
    return this.command('/api/bitrate', 'v=' + Math.round(kbps * 1000));
  }
  /** GOP（秒） */
  async setGop(v: number): Promise<boolean> {
    return this.command('/api/gop', 'v=' + v);
  }
  /** 白平衡 0~7 */
  async setAwb(v: number): Promise<boolean> {
    return this.command('/api/awb', 'v=' + v);
  }
  /** 对焦模式 */
  async setAf(v: string): Promise<boolean> {
    return this.command('/api/af', 'v=' + encodeURIComponent(v));
  }
  /** 手动 ISO + 快门 */
  async setManual(iso: number, shutterUs: number): Promise<boolean> {
    return this.command('/api/manual', 'iso=' + iso + '&shutter=' + shutterUs);
  }
  /** 点击对焦（归一化 0~1） */
  async focusAt(x: number, y: number): Promise<boolean> {
    return this.command('/api/focus', 'x=' + x.toFixed(3) + '&y=' + y.toFixed(3));
  }
  /** 上报解码 fps，服务端据此自适应降码率 */
  async reportDecodeFps(fps: number): Promise<boolean> {
    return this.command('/api/feedback', 'fps=' + Math.round(fps));
  }

  /** 修改对端访问密码（对齐 Android RemoteControl.changePassword） */
  async changePassword(oldPwd: string, newPwd: string): Promise<boolean> {
    return this.command('/api/password',
      'old=' + encodeURIComponent(oldPwd) + '&new=' + encodeURIComponent(newPwd));
  }

  /** 纯 HTTP GET（给 ArkWeb 代发请求用，返回原始字节） */
  async rawGet(pathWithQuery: string): Promise<http.HttpResponse | null> {
    if (this.base.length === 0) {
      return null;
    }
    try {
      return await this.request(this.base + pathWithQuery, http.RequestMethod.GET,
        http.HttpDataType.ARRAY_BUFFER);
    } catch (e) {
      return null;
    }
  }

  destroy(): void {
    if (this.req !== null) {
      this.req.destroy();
      this.req = null;
    }
  }

  // ── 内部 ──

  private async request(url: string, method: http.RequestMethod,
                        type: http.HttpDataType = http.HttpDataType.STRING,
                        readTimeoutMs: number = CamApi.READ_TIMEOUT_MS,
                        body: string = ''): Promise<http.HttpResponse> {
    if (this.req === null) {
      this.req = http.createHttp();
    }
    const header: Record<string, string> = {
      'Accept': '*/*'
    };
    if (this.cookie.length > 0) {
      header['Cookie'] = this.cookie;
    }
    if (body.length > 0) {
      header['Content-Type'] = 'application/x-www-form-urlencoded';
    }
    const options: http.HttpRequestOptions = {
      method: method,
      header: header,
      extraData: body.length > 0 ? body : undefined,
      expectDataType: type,
      connectTimeout: 8000,
      /* 必须给有限超时。原来为了视频流写成 0（不限），但这条通道同时服务
         /api/state、所有遥控命令和 /snapshot.jpg：Wi-Fi 切换或半开连接时
         请求永不返回，2 秒一次的轮询会无限堆积，最后 fd 耗尽整页假死。
         视频流由 Recorder 自己的 HttpRequest 负责，不受这里影响。 */
      readTimeout: readTimeoutMs,
      usingCache: false
    };
    /* HTTPS + 用户导入自定义 CA 时同步给 ArkTS HTTP 栈，否则登录/遥控请求
       只信系统预置 CA，与 native mbedTLS 的信任策略不一致。caData 限制单张
       PEM 且 ≤8000 字节（API 20+），不符合条件时保持默认预置 CA。 */
    if (url.startsWith('https://')) {
      const pem: string = CamApi.customCaPem.trim();
      const blocks: RegExpMatchArray | null = pem.match(/BEGIN CERTIFICATE/g);
      if (pem.length > 0 && pem.length <= 8000 && blocks !== null && blocks.length === 1) {
        options.caData = pem;
      }
    }
    return await this.req.request(url, options);
  }

  /**
   * 从响应头里提取 Cookie 的 name=value 部分（去掉 HttpOnly/SameSite 等属性）。
   *
   * 不能只查 'set-cookie' / 'Set-Cookie' 这两个精确 key —— 实测鸿蒙
   * @ohos.net.http 各版本返回的响应头大小写不统一（出现过 'Set-cookie'、
   * 'set-Cookie'），精确匹配会全部落空，表现就是「登录成功但没拿到 Cookie」，
   * 而服务端其实明明下发了 Set-Cookie。
   *
   * 另外值可能是 string，也可能是 string[]（多个同名头），两种都要接。
   * 所以这里遍历所有 key 做大小写不敏感匹配。
   */
  private extractCookie(header: Object): string {
    try {
      const h = header as Record<string, Object>;
      const keys = Object.keys(h);
      for (let i = 0; i < keys.length; i++) {
        const k = keys[i];
        if (k.toLowerCase() !== 'set-cookie') {
          continue;
        }
        const v = h[k];
        let raw = '';
        if (typeof v === 'string') {
          raw = v as string;
        } else if (Array.isArray(v) && v.length > 0) {
          // 多值时取第一条即可：服务端只下发一个 camstream_token
          raw = String((v as Object[])[0]);
        }
        if (raw.length > 0) {
          const semi = raw.indexOf(';');
          return semi > 0 ? raw.substring(0, semi) : raw;
        }
      }
    } catch (e) {
      // 忽略：交给调用方按「没拿到」处理
    }
    return '';
  }

  /**
   * 诊断用：把响应头的 key 列表和 Set-Cookie 的形态描述出来。
   *
   * 万一某些机型/版本的头结构又不一样，错误信息里带上这些线索，
   * 用户反馈时能直接定位，不用再猜。
   */
  private describeHeader(header: Object): string {
    try {
      const h = header as Record<string, Object>;
      const keys = Object.keys(h);
      const names: string[] = [];
      for (let i = 0; i < keys.length; i++) {
        names.push(keys[i]);
      }
      let shape = '无';
      for (let i = 0; i < keys.length; i++) {
        if (keys[i].toLowerCase() === 'set-cookie') {
          const v = h[keys[i]];
          shape = typeof v === 'string' ? 'string' :
            (Array.isArray(v) ? ('array[' + (v as Object[]).length + ']') : typeof v);
          break;
        }
      }
      return 'header keys=[' + names.join(', ') + '] set-cookie=' + shape;
    } catch (e) {
      return 'header 读取失败';
    }
  }

  /**
   * 把网络异常码翻成人话 + 下一步该干什么（对齐安卓 friendlyError）。
   * 直接甩错误码用户看不懂，也给不出排查方向。
   */
  static describeError(e: Object): string {
    const be = e as BusinessError;
    const code = be?.code;
    if (code === 2300007) {
      return '连不上设备。请确认：① 对方已启动推流 ② 两台设备在同一 Wi-Fi ③ 地址和端口没填错';
    }
    if (code === 2300006) {
      return '域名解析失败，检查地址拼写；IP 直连不受影响';
    }
    if (code === 2300028 || code === 2300023) {
      return '连接超时。对方可能没在推流，或 IP 变了';
    }
    if (code === 2300004) {
      return '连接被拒绝，对方防火墙可能拦了 8554/8080 端口';
    }
    if (code === 201 || code === 202) {
      return '缺少网络权限，请在系统设置里给本 App 开启联网';
    }
    const msg = be?.message ?? '';
    return msg.length > 0
      ? ('网络错误：' + msg + '（确认地址正确且网络可达）')
      : '未知网络错误，检查网络后重试';
  }

  /** 播放失败的友好文案：把底层给的错误串归类成可操作的提示 */
  static friendlyPlayError(raw: string, protocol: string): string {
    const s: string = (raw || '').toLowerCase();
    if (s.length === 0) {
      return '播放失败，点「重试」或换「智能」模式再试';
    }
    if (s.includes('timeout') || s.includes('timed out') || s.includes('超时')) {
      return '连接超时：对方可能停了推流或 IP 变了，点「重试」';
    }
    if (s.includes('refused') || s.includes('unreachable') || s.includes('econnrefused')) {
      return '连不上对方：确认已启动推流、同一 Wi-Fi、防火墙没拦 8554/8080 端口';
    }
    if (s.includes('401') || s.includes('403') || s.includes('unauthorized') || s.includes('密码')) {
      return '对方拒绝了连接，访问密码可能不对（HTTP / 隧道模式必须填对密码）';
    }
    if (s.includes('decoder') || s.includes('codec') || s.includes('解码')) {
      return '本机解码不了这个格式，换「智能」或「HTTP 完整流」模式再试';
    }
    if (s.includes('parse') || s.includes('container') || s.includes('格式')) {
      return protocol === 'http'
        ? '对方返回的不是视频流（可能是登录页），HTTP 模式需要正确的访问密码'
        : '视频流格式异常，对方可能刚重启还在初始化，请重试';
    }
    if (s.includes('disconnect') || s.includes('断开') || s.includes('eof')) {
      return '连接已断开，对方可能停止了推流';
    }
    return '播放失败（' + raw + '），点「重试」或换「智能」模式';
  }
}
