/**
 * 观看端连接页（对齐安卓 ClientActivity 连接态 + 鸿蒙 7 材质规范）。
 * 逻辑沿用：auto 探测 8554 → 登录拿 Cookie → 带 base/pwd/cookie 进播放页。
 */
import { router, window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { socket } from '@kit.NetworkKit';
import { picker, fileIo } from '@kit.CoreFileKit';
import { promptAction } from '@kit.ArkUI';
import { emitter } from '@kit.BasicServicesKit';
import { CamApi, ProbeResult } from '../model/CamApi';
import { ClientStore, RecentEntry } from '../model/ClientStore';
import { DeviceStore, DeviceEntry } from '../model/DeviceStore';
import { NativePlayerApi, PlayerProtocol } from '../model/NativePlayer';
import { TlsSettings } from '../model/TlsSettings';
import { AppTheme, themeOf, ThemeStore, SP, RD, FS, TAP_MIN, MOTION } from '../common/Theme';
import { GlassLevel, blurStyle, TOGGLE_GLASS } from '../common/Glass';
import { AppIcon } from '../components/Icon';
import {
  SurfaceCard, SectionLabel, ChoiceRow, PrimaryButton,
  InfoBanner, PageHeader, DragHandle
} from '../components/Ui';
import { Log } from '../common/Log';
import { DeeplinkCache } from '../common/Constants';
import { readInsets, currentWindow, Insets } from '../common/Insets';

const TAG: string = 'Connect';

type ConnMode = 'auto' | 'rtsp' | 'tunnel' | 'http' | 'webrtc' | 'mjpeg';

interface ProtoOption {
  key: ConnMode;
  title: string;
  desc: string;
  tone: string;
  /** false = 功能还没接入，不能选（避免「选了 WebRTC 其实走 HTTP」的静默降级） */
  enabled: boolean;
}

interface HostPortInfo {
  host: string;
  httpPort: number;
}

@Entry
@Component
struct Connect {
  @StorageProp('dark') dark: boolean = false;

  @State host: string = '';
  @State pwd: string = '';
  @State remember: boolean = true;
  @State busy: boolean = false;
  @State errMsg: string = '';
  @State errTone: string = 'warn';
  @State devices: DeviceEntry[] = [];
  @State recent: RecentEntry[] = [];
  @State showPwd: boolean = false;
  @State mode: ConnMode = 'auto';
  @State sheet: string = '';
  @State topInset: number = 0;
  @State bottomInset: number = 0;
  @State pendingDelete: string = '';
  @State newName: string = '';
  /* 左滑删除：记录当前左滑露出的那一行 host，空串表示没有 */
  @State swipedHost: string = '';
  /* 编辑已存服务器 */
  @State editOld: string = '';
  @State editName: string = '';
  @State editAddr: string = '';
  @State editPwd: string = '';
  @State editProto: ConnMode = 'auto';
  /* TLS 证书校验设置：内置公共根 CA 始终启用；以下为用户自定义信任锚 */
  @State tlsCaPem: string = '';
  @State tlsCaLabel: string = '未导入';
  @State tlsPinDraft: string = '';
  @State tlsAllowSelfSigned: boolean = false;
  private win: window.Window | null = null;
  private avoidCb: (() => void) | null = null;
  /** 前台外部唤起监听（eventId 与 EntryAbility 约定一致） */
  private deeplinkCb: (data: emitter.EventData) => void = (() => {});
  private readonly DEEPLINK_EVENT: string = 'cam_deeplink_event';
  /** deeplink 已填过输入框：异步读偏好回填时要跳过，否则会把外部地址覆盖掉 */
  private deeplinkApplied: boolean = false;

  private readonly OPTIONS: ProtoOption[] = [
    { key: 'auto', title: '智能（推荐）', desc: '先试直连，不行自动换隧道 / HTTP', tone: 'brand', enabled: true },
    /* 协议只是「分类」，不是状态：RTSP 用 success、隧道用 warn 会让用户
       误读成「RTSP 是成功态、隧道是警告态」。统一用 brand/plain。 */
    { key: 'rtsp', title: 'RTSP 直连', desc: '延迟最低（<200ms）· 需要能连通 8554', tone: 'brand', enabled: true },
    { key: 'tunnel', title: '隧道（只走 8080）', desc: '反代只开了单端口时用这个', tone: 'plain', enabled: true },
    { key: 'mjpeg', title: 'MJPEG 流', desc: '兼容性最好 · 带宽大、延迟略高', tone: 'brand', enabled: true },
    { key: 'http', title: 'HTTP 完整流', desc: '有声音 · 延迟 1-2 秒', tone: 'brand', enabled: true },
    { key: 'webrtc', title: 'WebRTC 实时', desc: '带音频 · 延迟最低 · 需要服务端开启 WebRTC 通道', tone: 'brand', enabled: true }
  ];

  /** 从播放页返回时页面实例不会重建，系统栏得在这里按主题补一次 */
  onPageShow(): void {
    ThemeStore.syncBar();
  }

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    ThemeStore.init(ctx);
    /* 启动即注入内置公共根 CA 并恢复用户 TLS 设置（幂等） */
    TlsSettings.init(ctx).catch(() => {});
    currentWindow(ctx).then((win: window.Window | null) => {
      if (win === null) { return; }
      this.win = win;
      ThemeStore.attachWindow(win);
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
    /* 外部唤起先同步消费：必须在 st.init() 的异步回填之前把 deeplinkApplied 置位，
       否则 getLastHost/getLastPwd 稍后完成时会把外部地址/密码覆盖掉（真机实测踩到） */
    this.consumeDeeplink();
    const st = ClientStore.getInstance();
    st.init(ctx).then(() => {
      if (!this.deeplinkApplied) {
        st.getLastHost().then((h: string) => { if (!this.deeplinkApplied) { this.host = h; } });
      }
      st.getRemember().then((r: boolean) => {
        this.remember = r;
        if (r && !this.deeplinkApplied) {
          st.getLastPwd().then((p: string) => { if (!this.deeplinkApplied) { this.pwd = p; } });
        }
      });
      if (!this.deeplinkApplied) {
        st.getProtocol().then((p: string) => {
          /* 只恢复已知模式：历史存过已废弃协议（如 webrtc 早期占位）时回落到 auto */
          if (p === 'auto' || p === 'rtsp' || p === 'tunnel' || p === 'http' ||
            p === 'mjpeg' || p === 'webrtc') {
            if (!this.deeplinkApplied) { this.mode = p as ConnMode; }
          }
        });
      }
      st.getRecent().then((list: RecentEntry[]) => { this.recent = list; });
      /* 恢复用户导入的 CA / pin / 不安全降级开关到 native 策略 */
      Promise.all([st.getTlsCaPem(), st.getTlsCertPin(), st.getTlsAllowSelfSigned()])
        .then((vals: [string, string, boolean]) => {
          this.tlsCaPem = vals[0];
          this.tlsCaLabel = vals[0].length > 0 ? '已导入自定义 CA' : '未导入';
          this.tlsPinDraft = vals[1];
          this.tlsAllowSelfSigned = vals[2];
          TlsSettings.apply(vals[0], vals[1], vals[2]);
        });
    });
    DeviceStore.init(ctx).then(() => { return DeviceStore.list(); })
      .then((list: DeviceEntry[]) => { this.devices = list; })
      .catch((e: Object) => { Log.warn(TAG, '读取设备列表失败: ' + JSON.stringify(e)); });
    /* 前台再拉起由 emitter 事件通知 */
    this.deeplinkCb = () => { this.consumeDeeplink(); };
    try {
      emitter.on(this.DEEPLINK_EVENT, this.deeplinkCb);
    } catch (e) {
      Log.warn(TAG, '注册外部唤起监听失败');
    }
  }

  /**
   * 把 AppStorage 里的外部唤起参数填入输入框，不自动连接。
   * 第三方 App 借本 App 访问摄像头必须用户亲眼点「连接」确认一次。
   */
  private consumeDeeplink(): void {
    const deep: string = DeeplinkCache.params;
    if (deep.length === 0) { return; }
    DeeplinkCache.params = ''; // 一次性消费
    try {
      const o = JSON.parse(deep) as Record<string, string>;
      if (typeof o['url'] === 'string' && (o['url'] as string).length > 0) {
        this.deeplinkApplied = true;
        this.host = o['url'] as string;
        if (typeof o['pwd'] === 'string' && (o['pwd'] as string).length > 0) {
          this.pwd = o['pwd'] as string;
        }
        const p: string = typeof o['proto'] === 'string' ? o['proto'] as string : '';
        if (p === 'auto' || p === 'rtsp' || p === 'tunnel' || p === 'http' ||
          p === 'mjpeg' || p === 'webrtc') {
          this.mode = p as ConnMode;
        }
        this.errMsg = '已从外部填入地址，确认无误后点「连接并观看」';
        this.errTone = 'brand';
      }
    } catch (e) {
      Log.warn(TAG, '外部唤起参数解析失败: ' + JSON.stringify(e));
    }
  }

  private t(): AppTheme {
    return themeOf(this.dark);
  }

  aboutToDisappear(): void {
    /* 窗口监听要解绑：页面进出多次后回调会累积，旧实例被窗口一直持着 */
    const win: window.Window | null = this.win;
    if (win !== null && this.avoidCb !== null) {
      try { win.off('avoidAreaChange', this.avoidCb); } catch (e) {}
    }
    this.avoidCb = null;
    this.win = null;
    try { emitter.off(this.DEEPLINK_EVENT, this.deeplinkCb); } catch (e) {}
  }

  private toast(msg: string): void {
    this.getUIContext().getPromptAction().showToast({ message: msg, duration: 1800 });
  }

  /** 把当前 TLS 设置同步到 native 与 ArkTS HTTP 两条栈（必须在连接前生效） */
  private applyTlsSettings(): void {
    TlsSettings.apply(this.tlsCaPem, this.tlsPinDraft.trim(), this.tlsAllowSelfSigned);
  }

  /** 从系统文件选择器导入 CA 根证书 PEM（.pem / .crt / .cer） */
  private importCaFile(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const opts = new picker.DocumentSelectOptions();
    opts.fileSuffixFilters = ['.pem', '.crt', '.cer'];
    opts.maxSelectNumber = 1;
    new picker.DocumentViewPicker(ctx).select(opts).then((uris: Array<string>) => {
      if (uris.length === 0) { return; }
      return fileIo.readText(uris[0]).then((text: string) => {
        const blocks: RegExpMatchArray | null = text.match(/BEGIN CERTIFICATE/g);
        if (blocks === null || blocks.length === 0) {
          this.toast('文件里没有找到 PEM 证书块');
          return;
        }
        this.tlsCaPem = text;
        this.tlsCaLabel = uris[0].split('/').pop() || '已导入自定义 CA';
        /* ArkTS @ohos.net.http 的 caData 仅支持单张 <=8000 字节 PEM；
           native mbedTLS 支持多证书 bundle，两者能力不同，导入时必须提示清楚。 */
        if (blocks.length > 1 || text.length > 8000) {
          this.toast('已导入（' + blocks.length + ' 张）：原生视频流可用，但 HTTPS 登录需单张 <=8000 字节 PEM');
        } else {
          this.toast('已导入 CA，点「保存设置」生效');
        }
      });
    }).catch((e: Object) => {
      Log.warn(TAG, '导入 CA 失败: ' + JSON.stringify(e));
      this.toast('读取证书失败');
    });
  }

  /** 保存 TLS 设置到偏好并立即应用到 native */
  private saveTlsSettings(): void {
    const pin: string = this.tlsPinDraft.trim().toLowerCase();
    if (pin.length > 0 && !/^[0-9a-f]{64}$/.test(pin)) {
      this.toast('证书 pin 必须是 64 位十六进制 SHA-256');
      return;
    }
    this.tlsPinDraft = pin;
    this.applyTlsSettings();
    const st = ClientStore.getInstance();
    Promise.all([
      st.setTlsCaPem(this.tlsCaPem),
      st.setTlsCertPin(pin),
      st.setTlsAllowSelfSigned(this.tlsAllowSelfSigned)
    ]).then(() => {
      this.sheet = '';
      if (this.tlsAllowSelfSigned) {
        this.toast('已保存：不安全降级已开启，仅限可信局域网');
      } else {
        this.toast('TLS 证书校验设置已保存');
      }
    }).catch(() => { this.toast('保存 TLS 设置失败'); });
  }

  private probeRtsp(host: string): Promise<boolean> {
    return new Promise<boolean>((resolve) => {
      const tcp: socket.TCPSocket = socket.constructTCPSocketInstance();
      let done = false;
      /* 兜底定时器必须能取消：之前 finish() 里不清，连点几次就留一串空 timer */
      let guard: number = -1;
      const finish = (v: boolean) => {
        if (done) { return; }
        done = true;
        if (guard >= 0) { clearTimeout(guard); guard = -1; }
        try { tcp.close(); } catch (e) {}
        resolve(v);
      };
      const parts = this.parseHostPort(host);
      tcp.on('connect', () => { finish(true); });
      tcp.on('error', () => { finish(false); });
      try {
        tcp.connect({
          address: { address: parts.host, port: 8554 } as socket.NetAddress,
          timeout: 1500
        }).catch(() => { finish(false); });
      } catch (e) { finish(false); }
      guard = setTimeout(() => { finish(false); }, 2000);
    });
  }

  private parseHostPort(raw: string): HostPortInfo {
    let s = raw.trim();
    if (s.startsWith('rtsp://') || s.startsWith('rtsps://')) s = s.substring(s.indexOf('://') + 3);
    if (s.startsWith('http://') || s.startsWith('https://')) s = s.substring(s.indexOf('://') + 3);
    const slash = s.indexOf('/');
    if (slash >= 0) s = s.substring(0, slash);
    let host = s;
    let httpPort = 8080;
    if (s.startsWith('[')) {
      const e = s.indexOf(']');
      host = s.substring(1, e);
      const c = s.indexOf(':', e);
      if (c > 0) httpPort = Number.parseInt(s.substring(c + 1)) || 8080;
      return { host: host, httpPort: httpPort };
    }
    const colon = s.lastIndexOf(':');
    if (colon > 0) {
      const p = Number.parseInt(s.substring(colon + 1));
      if (!Number.isNaN(p)) { host = s.substring(0, colon); httpPort = p; }
    }
    return { host: host, httpPort: httpPort };
  }

  private async connect(hostIn: string, pwdIn: string): Promise<void> {
    if (this.busy) { return; }
    const host: string = (hostIn.length > 0 ? hostIn : this.host).trim();
    const pwd: string = pwdIn.length > 0 ? pwdIn : this.pwd;
    if (host.length === 0) { this.errMsg = '请先填写服务器地址'; this.errTone = 'warn'; return; }
    if (this.mode !== 'rtsp' && pwd.length === 0) {
      this.errMsg = 'HTTP / 隧道模式需要访问密码（对方「账户」页可见）';
      this.errTone = 'warn';
      return;
    }
    this.busy = true;
    this.errMsg = '';

    let mode: ConnMode = this.mode;
    if (mode === 'auto') {
      this.errMsg = '正在探测可用通道…';
      this.errTone = 'brand';
      const direct = await this.probeRtsp(host);
      mode = direct ? 'rtsp' : 'tunnel';
      this.errMsg = direct ? '8554 可达，使用 RTSP 直连' : '8554 不可达，改用隧道（8080）';
      this.errTone = 'brand';
    }

    const api = new CamApi();
    const res: ProbeResult = await api.login(host, pwd);
    const stateStr: string = res.state !== null ? JSON.stringify(res.state) : '';
    const cookie: string = api.getCookie();
    api.destroy();

    this.busy = false;
    if (!res.ok) {
      this.errMsg = res.error;
      this.errTone = 'danger';
      return;
    }

    const base: string = CamApi.normalizeHost(host);
    const st = ClientStore.getInstance();
    await st.setLastHost(host);
    await st.setRemember(this.remember);
    /* 记住协议：下次打开 / 点已存服务器时按这个模式连接 */
    await st.setProtocol(this.mode);
    /* 关掉「记住地址和密码」时不落盘密码：ClientStore 不存 lastPwd，
       DeviceStore 这轮也不把密码写进去（传空串 = 保留原密文，不新增）。 */
    if (this.remember) { await st.setLastPwd(pwd); }
    await DeviceStore.upsert(base, this.remember ? pwd : '', '', this.mode);
    await st.addRecent(base, this.mode, '');
    this.devices = await DeviceStore.list();
    this.recent = await st.getRecent();

    let proto: PlayerProtocol = 'http';
    if (mode === 'rtsp' || mode === 'tunnel' || mode === 'mjpeg' || mode === 'webrtc') {
      proto = mode;
    }
    this.getUIContext().getRouter().pushUrl({
      url: 'pages/Watch',
      params: { base: base, pwd: pwd, cookie: cookie, state: stateStr, protocol: proto }
    }).catch((e: Object) => { Log.error(TAG, '跳转失败: ' + JSON.stringify(e)); });
  }

  /** 展示用：去掉 scheme 的「主机:端口」 */
  private shortHost(h: string): string {
    let s: string = h.trim();
    if (s.startsWith('https://')) { s = s.substring(8); }
    else if (s.startsWith('http://')) { s = s.substring(7); }
    if (s.endsWith('/')) { s = s.substring(0, s.length - 1); }
    return s;
  }

  /** 列表里显示的名称：优先用户起的名字，否则退回主机名 */
  private displayName(d: DeviceEntry): string {
    if (d.name.length > 0) { return d.name; }
    return this.parseHostPort(d.host).host;
  }

  private openEdit(d: DeviceEntry): void {
    this.editOld = d.host;
    this.editName = d.name;
    /* 预填完整地址：只填短地址的话保存时会被补成 http://，
       把原来的 https 改坏 */
    this.editAddr = d.host;
    this.editPwd = '';
    this.editProto = (d.proto === 'rtsp' || d.proto === 'tunnel' || d.proto === 'http'
      || d.proto === 'mjpeg' || d.proto === 'webrtc') ? d.proto as ConnMode : 'auto';
    this.sheet = 'edit';
  }

  private saveEdit(): void {
    const addr: string = this.editAddr.trim();
    if (addr.length === 0) { this.toast('地址不能为空'); return; }
    if (addr.indexOf(' ') >= 0) { this.toast('地址里不能有空格'); return; }
    const base: string = CamApi.normalizeHost(addr);
    /* 留空表示不改密码；要清空密码得在编辑框里显式删掉再存（见下方说明） */
    const pwdArg: string | null = this.editPwd.length > 0 ? this.editPwd : null;
    const nm: string = this.editName.trim();
    DeviceStore.update(this.editOld, base, pwdArg, nm, this.editProto)
      .then(() => { return DeviceStore.list(); })
      .then((list: DeviceEntry[]) => {
        this.devices = list;
        this.sheet = '';
        this.toast('已更新「' + (nm.length > 0 ? nm : this.shortHost(base)) + '」');
      })
      .catch((e: Object) => {
        this.toast('保存失败，请重试');
        Log.warn(TAG, '编辑设备失败: ' + JSON.stringify(e));
      });
  }

  private backToSelect(): void {
    this.getUIContext().getRouter().replaceUrl({ url: 'pages/ModeSelect' }).catch(() => { this.getUIContext().getRouter().back(); });
  }

  /* ───────── 我的服务器 ───────── */
  @Builder
  savedServers() {
    if (this.devices.length > 0) {
      SurfaceCard({ pad: SP.L }) {
        Column() {
          Row() {
            /* 不用 SectionLabel：它自带 width('100%')，放进 Row 会把右侧胶囊挤出卡片 */
            Text('我的服务器')
              .fontSize(FS.CAP).fontWeight(FontWeight.Medium)
              .fontColor(this.t().text3).letterSpacing(0.3)
            Blank()
            Row({ space: 3 }) {
              AppIcon({ name: 'plus', px: 13, color: this.t().brand })
              Text('保存').fontSize(FS.CAP).fontColor(this.t().brand)
            }
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .backgroundColor(this.t().brandSoft)
            .borderRadius(RD.FULL)
            .onClick(() => {
              if (this.host.trim().length === 0) { this.toast('请先填写服务器地址'); return; }
              this.newName = this.parseHostPort(this.host).host;
              this.sheet = 'save';
            })
          }
          .width('100%')

          ForEach(this.devices, (d: DeviceEntry, i: number) => {
            /* 左滑删除：底层红色按钮 + 前景行平移，跟手露出「删除」。
               点前景任意处先把左滑态收回去，不会误连。 */
            Stack({ alignContent: Alignment.End }) {
              Row({ space: 4 }) {
                AppIcon({ name: 'delete', px: 15, color: this.t().onDanger })
                Text('删除').fontSize(FS.CAP).fontColor(this.t().onDanger)
              }
              .width(80).height('100%')
              .justifyContent(FlexAlign.Center)
              .backgroundColor(this.t().danger)
              .borderRadius(RD.CTRL)
              .onClick(() => {
                this.pendingDelete = d.host;
                this.sheet = 'del';
              })

              Row({ space: SP.S }) {
                Stack() {
                  AppIcon({ name: 'server', px: 17, color: this.t().brand })
                }
                .width(36).height(36).borderRadius(12).backgroundColor(this.t().brandSoft)

                Column({ space: 3 }) {
                  Text(this.displayName(d))
                    .fontSize(FS.BODY).fontWeight(FontWeight.Medium).fontColor(this.t().text1)
                    .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  Row({ space: 6 }) {
                    Text(this.shortHost(d.host))
                      .fontSize(FS.MICRO).fontColor(this.t().text3)
                      .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                      .constraintSize({ maxWidth: '54%' })
                    Row().width(3).height(3).borderRadius(1.5).backgroundColor(this.t().text3)
                    Text(d.pwdDecryptFailed ? '密码失效·请重输'
                      : (d.pwd.length > 0 ? '已保存密码' : '未保存密码'))
                      .fontSize(FS.MICRO)
                      .fontColor(d.pwdDecryptFailed ? this.t().dangerText
                        : (d.pwd.length > 0 ? this.t().successText : this.t().warnText))
                  }
                }
                .layoutWeight(1).alignItems(HorizontalAlign.Start)

                Text('连接').fontSize(FS.CAP).fontColor(this.t().brand)

                /* 次要操作放图标入口：只靠长按太隐蔽，用户会以为没有编辑功能 */
                Stack() {
                  AppIcon({ name: 'more', px: 16, color: this.t().text3 })
                }
                .width(32).height(32).borderRadius(RD.FULL)
                .backgroundColor(this.t().glassFill)
                .onClick(() => { this.openEdit(d); })
              }
              .width('100%').height('100%')
              .padding({ top: 10, bottom: 10, left: 2, right: 2 })
              .backgroundColor(this.t().card)
              .borderRadius(RD.CTRL)
              .translate({ x: this.swipedHost === d.host ? -80 : 0 })
              .animation({ duration: 200, curve: Curve.EaseOut })
              .onClick(() => {
                if (this.swipedHost === d.host) { this.swipedHost = ''; return; }
                this.host = d.host;
                if (d.pwd.length > 0) { this.pwd = d.pwd; }
                /* 记住协议：按保存时的连接方式连，而不是停留在页面当前选项 */
                if (d.proto === 'rtsp' || d.proto === 'tunnel' || d.proto === 'http' || d.proto === 'mjpeg' || d.proto === 'webrtc') {
                  this.mode = d.proto as ConnMode;
                } else {
                  this.mode = 'auto';
                }
                if (d.pwdDecryptFailed) {
                  this.toast('本机密码已失效，请在连接页重新输入');
                } else {
                  this.toast('正在连接「' + this.displayName(d) + '」…');
                }
                this.connect(d.host, d.pwd);
              })
              .gesture(
                GestureGroup(GestureMode.Exclusive,
                  LongPressGesture({ repeat: false }).onAction(() => { this.openEdit(d); }),
                  PanGesture({ direction: PanDirection.Horizontal, distance: 24 })
                    .onActionEnd((e: GestureEvent) => {
                      this.swipedHost = e.offsetX < -24 ? d.host : '';
                    })
                )
              )
            }
            .width('100%').height(64)
            .clip(true)
            .onClick(() => { this.swipedHost = ''; })

            if (i < this.devices.length - 1) {
              Divider().strokeWidth(1).color(this.t().divider).margin({ left: 48 })
            }
            /* 键必须带上所有会影响渲染的字段：
               ArkUI 的 ForEach 按键做 diff，键不变就直接复用旧子组件、不重新执行
               生成函数。之前键里只有 host + 密码长度，改完名称键没变，
               文本一直停在旧值，要重启（整页重建）才更新。 */
          }, (d: DeviceEntry) => d.host + '|' + d.name + '|' + d.pwd.length
            + '|' + d.proto + '|' + (d.pwdDecryptFailed ? 1 : 0))
        }
      }
    }
  }

  /* ───────── 地址与密码 ───────── */
  @Builder
  addressCard() {
    SurfaceCard({ pad: SP.L }) {
      Column({ space: SP.S }) {
        SectionLabel({ text: '服务器地址' })

        TextInput({ text: this.host, placeholder: '192.168.1.24 或 https://cam.example.com:16607' })
          .height(48)
          .padding({ left: SP.M, right: SP.M })
          .backgroundColor(this.t().glassFill)
          .borderRadius(RD.CTRL)
          .fontSize(FS.BODY)
          .fontColor(this.t().text1)
          .placeholderColor(this.t().text3)
          .onChange((v: string) => { this.host = v; this.errMsg = ''; })
          .onSubmit(() => { this.connect('', ''); })

        Text('只填 IP 或域名即可；带端口的反代地址原样粘贴')
          .fontSize(FS.MICRO).fontColor(this.t().text3)
          .width('100%')

        Row() {
          Text('访问密码').fontSize(FS.BODY).fontColor(this.t().text1)
          Blank()
        }
        .width('100%').margin({ top: SP.S })

        TextInput({ text: this.pwd, placeholder: '4-6 位数字' })
          .type(this.showPwd ? InputType.Normal : InputType.Password)
          .height(48)
          .padding({ left: SP.M, right: SP.M })
          .backgroundColor(this.t().glassFill)
          .borderRadius(RD.CTRL)
          .fontSize(FS.BODY)
          .fontColor(this.t().text1)
          .placeholderColor(this.t().text3)
          .onChange((v: string) => { this.pwd = v; this.errMsg = ''; })
          .onSubmit(() => { this.connect('', ''); })

        Text('RTSP 直连可留空（对方未开认证时）；HTTP / 隧道必须填')
          .fontSize(FS.MICRO).fontColor(this.t().text3)
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
    }
  }

  /* ───────── TLS 证书校验状态 ───────── */
  @Builder
  tlsCard() {
    SurfaceCard({ pad: SP.L }) {
      Column({ space: SP.S }) {
        SectionLabel({ text: 'TLS 证书校验', note: 'HTTPS 连接默认严格校验' })
        Text('内置公共根 CA · 校验证书链与主机名')
          .fontSize(FS.MICRO).fontColor(this.t().text3).width('100%')
        if (this.tlsCaPem.length > 0 || this.tlsPinDraft.length > 0 || this.tlsAllowSelfSigned) {
          Column({ space: 2 }) {
            if (this.tlsCaPem.length > 0) {
              Text('自定义 CA：' + this.tlsCaLabel)
                .fontSize(FS.MICRO).fontColor(this.t().text2).width('100%')
            }
            if (this.tlsPinDraft.length > 0) {
              Text('证书 Pin：已设置 SHA-256')
                .fontSize(FS.MICRO).fontColor(this.t().text2).width('100%')
            }
            if (this.tlsAllowSelfSigned) {
              Text('⚠ 已开启「允许自签」不安全降级（仅原生流），仅限可信局域网')
                .fontSize(FS.MICRO).fontColor(this.t().danger).width('100%')
            }
          }
          .width('100%')
        }
        Button('导入 CA / 设置证书 Pin')
          .height(40)
          .padding({ left: SP.M, right: SP.M })
          .fontSize(FS.CAP)
          .fontColor(this.t().text1)
          .backgroundColor(this.t().glassFill)
          .borderRadius(RD.CTRL)
          .onClick(() => { this.sheet = 'tls'; })
      }
      .alignItems(HorizontalAlign.Start)
    }
  }

  /* ───────── 连接方式 ───────── */
  @Builder
  modeCard() {
    SurfaceCard({ pad: SP.L }) {
      Column() {
        SectionLabel({ text: '连接方式', note: '不确定就保持「智能」' })
        ForEach(this.OPTIONS, (opt: ProtoOption, i: number) => {
          ChoiceRow({
            title: opt.title,
            desc: opt.desc,
            selected: this.mode === opt.key,
            tone: opt.tone as 'brand' | 'success' | 'warn' | 'plain' | 'danger',
            last: i === this.OPTIONS.length - 1,
            onPick: () => {
              if (!opt.enabled) {
                this.toast('该协议暂不可用');
                return;
              }
              this.mode = opt.key;
            }
          })
        }, (opt: ProtoOption) => opt.key)
      }
      .alignItems(HorizontalAlign.Start)
    }
  }

  /* ───────── 最近连接（对齐安卓 ConnectionTracker：只记地址+协议，不记密码） ───────── */
  @Builder
  recentCard() {
    if (this.recent.length > 0) {
      SurfaceCard({ pad: SP.L }) {
        Column() {
          SectionLabel({ text: '最近连接', note: '点一下按上次的协议连' })
          ForEach(this.recent, (r: RecentEntry, i: number) => {
            Row({ space: SP.S }) {
              Stack() {
                AppIcon({ name: 'clock', px: 16, color: this.t().text2 })
              }
              .width(30).height(30).borderRadius(10).backgroundColor(this.t().glassFill)

              Column({ space: 2 }) {
                Text(r.name.length > 0 ? r.name : this.shortHost(r.host))
                  .fontSize(FS.CAP).fontColor(this.t().text1)
                  .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(this.shortHost(r.host))
                  .fontSize(FS.MICRO).fontColor(this.t().text3)
                  .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .layoutWeight(1).alignItems(HorizontalAlign.Start)

              Text(r.proto === 'auto' ? '智能' : r.proto.toUpperCase())
                .fontSize(FS.MICRO).fontColor(this.t().brand)
            }
            .width('100%')
            .constraintSize({ minHeight: 44 })
            .onClick(() => {
              /* 密码从「我的服务器」加密记录里回查，最近连接本身不存密码 */
              let saved: DeviceEntry | null = null;
              for (const d of this.devices) {
                if (d.host === r.host) { saved = d; break; }
              }
              const p: string = saved !== null ? (saved as DeviceEntry).pwd : '';
              this.host = r.host;
              this.pwd = p;
              if (r.proto === 'rtsp' || r.proto === 'tunnel' || r.proto === 'http' || r.proto === 'mjpeg' || r.proto === 'webrtc') {
                this.mode = r.proto as ConnMode;
              } else {
                this.mode = 'auto';
              }
              this.connect(r.host, p);
            })
            if (i < this.recent.length - 1) {
              Divider().strokeWidth(0.5).color(this.t().divider).margin({ left: 38 })
            }
          }, (r: RecentEntry) => r.host + '|' + r.proto)
        }
        .alignItems(HorizontalAlign.Start)
      }
    }
  }

  /* ───────── 底部说明 ───────── */
  @Builder
  deviceTip() {
    Row({ space: SP.S }) {
      AppIcon({ name: 'info', px: 16, color: this.t().text3 })
      Text('连上后在播放页点「菜单」，可调分辨率、码率、镜像与画面比例')
        .fontSize(FS.MICRO).fontColor(this.t().text3)
        .layoutWeight(1).lineHeight(18)
    }
    .width('100%')
    .padding({ left: 2, right: 2, top: SP.S })
  }

  /* ───────── 弹层 ───────── */
  @Builder
  sheetSave() {
    Column({ space: SP.M }) {
      DragHandle()
      Text('保存服务器').fontSize(FS.HEAD).fontWeight(FontWeight.Bold)
        .fontColor(this.t().text1).width('100%')
      Text('地址：' + this.parseHostPort(this.host).host
        + '    协议：' + this.mode + '    密码：' + (this.pwd.length > 0 ? '已填' : '未填'))
        .fontSize(FS.MICRO).fontColor(this.t().text3).width('100%')
      TextInput({ text: this.newName, placeholder: '名称' })
        .height(48).backgroundColor(this.t().glassFill).borderRadius(RD.CTRL)
        .fontSize(FS.BODY).fontColor(this.t().text1)
        .onChange((v: string) => { this.newName = v; })
      Row({ space: SP.S }) {
        Button('取消').layoutWeight(1).height(TAP_MIN)
          .fontColor(this.t().text1).backgroundColor(this.t().glassFill).borderRadius(RD.FULL)
          .onClick(() => { this.sheet = ''; })
        Button('保存').layoutWeight(1).height(TAP_MIN)
          .fontColor(this.t().onBrand).backgroundColor(this.t().brand).borderRadius(RD.FULL)
          .onClick(() => {
            /* 必须和 connect() 用同一个归一化结果，否则「保存」按钮存的 key
               与自动保存的 key 不一致，同一台设备会出现两条记录 */
            const base: string = CamApi.normalizeHost(this.host);
            DeviceStore.upsert(base, this.pwd, this.newName, this.mode).then(() => {
              return DeviceStore.list();
            }).then((list: DeviceEntry[]) => {
              this.devices = list;
              this.sheet = '';
              this.toast('已保存「' + (this.newName.length > 0 ? this.newName : this.shortHost(base)) + '」');
            }).catch(() => { this.toast('保存失败'); });
          })
      }
      .width('100%')
    }
    .width('100%').padding(SP.XL)
    .backgroundColor(this.t().glassFillStrong).borderRadius(RD.SHEET)
    .backgroundBlurStyle(blurStyle(GlassLevel.REGULAR))
    .border({ width: 0.5, color: this.t().rimLight })
  }

  @Builder
  sheetTls() {
    Scroll() {
      Column({ space: SP.M }) {
        DragHandle()
        Text('TLS 证书校验设置').fontSize(FS.HEAD).fontWeight(FontWeight.Bold)
          .fontColor(this.t().text1).width('100%')
        Text('默认信任内置公共根 CA，严格校验证书链与主机名。连接自签或内网反代 HTTPS 时，导入其根证书或自签证书 PEM；证书 Pin 作为额外身份约束。')
          .fontSize(FS.MICRO).fontColor(this.t().text3).width('100%').lineHeight(18)

        Column({ space: SP.S }) {
          Row({ space: SP.S }) {
            Column({ space: 2 }) {
              Text('自定义根 CA').fontSize(FS.BODY).fontColor(this.t().text1)
              Text(this.tlsCaLabel).fontSize(FS.MICRO).fontColor(this.t().text3)
            }
            .layoutWeight(1).alignItems(HorizontalAlign.Start)
            Button('导入 PEM').height(36).padding({ left: SP.M, right: SP.M })
              .fontSize(FS.CAP).fontColor(this.t().onBrand).backgroundColor(this.t().brand)
              .borderRadius(RD.CTRL)
              .onClick(() => { this.importCaFile(); })
            if (this.tlsCaPem.length > 0) {
              Button('清除').height(36).padding({ left: SP.M, right: SP.M })
                .fontSize(FS.CAP).fontColor(this.t().text1).backgroundColor(this.t().glassFill)
                .borderRadius(RD.CTRL)
                .onClick(() => { this.tlsCaPem = ''; this.tlsCaLabel = '未导入'; })
            }
          }
          .width('100%')

          Text('HTTPS 登录/控制仅支持单张 <=8000 字节 PEM；原生视频流支持多证书 bundle')
            .fontSize(FS.MICRO).fontColor(this.t().text3).width('100%').lineHeight(16)

          Text('证书 Pin（SHA-256 hex，64 位；留空表示不固定）')
            .fontSize(FS.CAP).fontColor(this.t().text2).width('100%')
          TextInput({ text: this.tlsPinDraft, placeholder: '证书 DER 或 SPKI DER 的 SHA-256' })
            .height(44).padding({ left: SP.M, right: SP.M })
            .backgroundColor(this.t().glassFill).borderRadius(RD.CTRL)
            .fontSize(FS.MICRO).fontColor(this.t().text1)
            .placeholderColor(this.t().text3)
            .onChange((v: string) => { this.tlsPinDraft = v; })

          Row({ space: SP.M }) {
            Toggle({ type: ToggleType.Switch, isOn: this.tlsAllowSelfSigned })
              .selectedColor(this.t().danger)
              .attributeModifier(TOGGLE_GLASS)
              .onChange((v: boolean) => { this.tlsAllowSelfSigned = v; })
            Column({ space: 2 }) {
              Text('允许自签 / 不校验证书链（仅原生视频流）').fontSize(FS.BODY).fontColor(this.t().text1)
              Text('不安全降级：HTTPS 登录仍需导入 CA；原生流跳过校验有中间人风险')
                .fontSize(FS.MICRO).fontColor(this.t().danger)
            }
            .layoutWeight(1).alignItems(HorizontalAlign.Start)
          }
          .width('100%')

          Row({ space: SP.S }) {
            Button('取消').layoutWeight(1).height(TAP_MIN)
              .fontColor(this.t().text1).backgroundColor(this.t().glassFill).borderRadius(RD.FULL)
              .onClick(() => { this.sheet = ''; })
            Button('保存设置').layoutWeight(1).height(TAP_MIN)
              .fontColor(this.t().onBrand).backgroundColor(this.t().brand).borderRadius(RD.FULL)
              .onClick(() => { this.saveTlsSettings(); })
          }
          .width('100%')
        }
        .width('100%')
      }
      .width('100%').padding(SP.XL)
      .backgroundColor(this.t().glassFillStrong).borderRadius(RD.SHEET)
      .backgroundBlurStyle(blurStyle(GlassLevel.REGULAR))
      .border({ width: 0.5, color: this.t().rimLight })
    }
    .width('100%').constraintSize({ maxHeight: '78%' })
    .scrollBar(BarState.Off)
  }

  @Builder
  sheetDelete() {
    Column({ space: SP.M }) {
      DragHandle()
      Text('删除「' + this.pendingDelete + '」？').fontSize(FS.HEAD).fontWeight(FontWeight.Bold)
        .fontColor(this.t().text1).width('100%')
      Text('只删除本机记录的地址和密码，不影响对方设备。')
        .fontSize(FS.CAP).fontColor(this.t().text3).width('100%')
      Row({ space: SP.S }) {
        Button('取消').layoutWeight(1).height(TAP_MIN)
          .fontColor(this.t().text1).backgroundColor(this.t().glassFill).borderRadius(RD.FULL)
          .onClick(() => { this.sheet = ''; })
        Button('删除').layoutWeight(1).height(TAP_MIN)
          .fontColor(this.t().onDanger).backgroundColor(this.t().danger).borderRadius(RD.FULL)
          .onClick(() => {
            DeviceStore.remove(this.pendingDelete).then(() => { return DeviceStore.list(); })
              .then((list: DeviceEntry[]) => { this.devices = list; this.sheet = ''; });
          })
      }
      .width('100%').margin({ top: SP.S })
    }
    .width('100%').padding(SP.XL)
    .backgroundColor(this.t().glassFillStrong).borderRadius(RD.SHEET)
    .backgroundBlurStyle(blurStyle(GlassLevel.REGULAR))
    .border({ width: 0.5, color: this.t().rimLight })
  }

  /* ───────── 编辑已存服务器 ───────── */
  @Builder
  sheetEdit() {
    Column({ space: SP.M }) {
      DragHandle()
      Text('编辑服务器')
        .fontSize(FS.HEAD).fontWeight(FontWeight.Bold)
        .fontColor(this.t().text1).width('100%')
      Text('名称只在本机显示；密码留空表示不修改')
        .fontSize(FS.MICRO).fontColor(this.t().text3).width('100%')

      TextInput({ text: this.editName, placeholder: '名称（可留空，默认用主机名）' })
        .height(48)
        .padding({ left: SP.M, right: SP.M })
        .backgroundColor(this.t().glassFill).borderRadius(RD.CTRL)
        .fontSize(FS.BODY).fontColor(this.t().text1).placeholderColor(this.t().text3)
        .onChange((v: string) => { this.editName = v; })

      TextInput({ text: this.editAddr, placeholder: '地址，如 https://192.168.1.24:16607' })
        .height(48)
        .padding({ left: SP.M, right: SP.M })
        .backgroundColor(this.t().glassFill).borderRadius(RD.CTRL)
        .fontSize(FS.BODY).fontColor(this.t().text1).placeholderColor(this.t().text3)
        .onChange((v: string) => { this.editAddr = v; })

      TextInput({ text: this.editPwd, placeholder: '新密码（留空不修改）' })
        .type(InputType.Password)
        .height(48)
        .padding({ left: SP.M, right: SP.M })
        .backgroundColor(this.t().glassFill).borderRadius(RD.CTRL)
        .fontSize(FS.BODY).fontColor(this.t().text1).placeholderColor(this.t().text3)
        .onChange((v: string) => { this.editPwd = v; })

      /* 连接方式：编辑时也能改，保存后点卡片按新协议连 */
      Text('连接方式').fontSize(FS.CAP).fontColor(this.t().text2).width('100%')
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(this.OPTIONS, (opt: ProtoOption) => {
          if (opt.enabled) {
            Text(opt.key === 'auto' ? '智能' : opt.key.toUpperCase())
              .fontSize(FS.MICRO).fontWeight(FontWeight.Medium)
              .fontColor(this.editProto === opt.key ? this.t().onBrand : this.t().text2)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .margin({ right: 6, bottom: 6 })
              .backgroundColor(this.editProto === opt.key ? this.t().brand : this.t().fill)
              .borderRadius(RD.FULL)
              .onClick(() => { this.editProto = opt.key; })
          }
        }, (opt: ProtoOption) => opt.key)
      }
      .width('100%')

      Row({ space: SP.S }) {
        Button('取消').layoutWeight(1).height(TAP_MIN)
          .fontColor(this.t().text1).backgroundColor(this.t().glassFill).borderRadius(RD.FULL)
          .onClick(() => { this.sheet = ''; })
        Button('保存').layoutWeight(1).height(TAP_MIN)
          .fontColor(this.t().onBrand).backgroundColor(this.t().brand).borderRadius(RD.FULL)
          .onClick(() => { this.saveEdit(); })
      }
      .width('100%').margin({ top: SP.S })

      Row({ space: 6 }) {
        AppIcon({ name: 'delete', px: 15, color: this.t().danger })
        Text('删除这台服务器').fontSize(FS.CAP).fontColor(this.t().danger)
      }
      .width('100%').height(44)
      .justifyContent(FlexAlign.Center)
      .onClick(() => {
        this.pendingDelete = this.editOld;
        this.sheet = 'del';
      })
    }
    .width('100%').padding(SP.XL)
    .backgroundColor(this.t().glassFillStrong).borderRadius(RD.SHEET)
    .backgroundBlurStyle(blurStyle(GlassLevel.REGULAR))
    .border({ width: 0.5, color: this.t().rimLight })
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      /* 与启动页、推流页一致的品牌渐变底 + 环境光，三页视觉语言统一 */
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
        /* 顶部 */
        Column() {
          PageHeader({
            title: '连接设备',
            subtitle: '观看另一台设备的摄像头',
            showBack: true,
            trailingIcon: this.dark ? 'sun' : 'moon',
            onBack: () => { this.backToSelect(); },
            onTrailing: () => { ThemeStore.toggle(); }
          })
        }
        .width('100%').padding({ left: SP.PAGE, right: SP.PAGE, top: this.topInset })

        Scroll() {
          Column({ space: SP.M }) {
            this.savedServers()
            this.addressCard()
            this.tlsCard()
            this.modeCard()

            Row({ space: SP.M }) {
              Toggle({ type: ToggleType.Switch, isOn: this.remember })
                .selectedColor(this.t().brand)
                .attributeModifier(TOGGLE_GLASS)
                .onChange((v: boolean) => { this.remember = v; })
              Column({ space: 2 }) {
                Text('记住地址和密码').fontSize(FS.BODY).fontColor(this.t().text1)
                Text('下次打开自动填入，不用重复输入')
                  .fontSize(FS.MICRO).fontColor(this.t().text3)
              }
              .layoutWeight(1).alignItems(HorizontalAlign.Start)
            }
            .width('100%')
            .padding({ left: 4, right: 4, top: SP.S, bottom: SP.S })

            if (this.errMsg.length > 0) {
              InfoBanner({
                text: this.errMsg,
                tone: this.errTone as 'brand' | 'warn' | 'danger'
              })
            }

            this.deviceTip()
            /* 最近连接放在页面最下方：主操作区（地址/协议/开关）优先，
               历史记录属于次要信息，滑到底再看，避免干扰首次连接。 */
            this.recentCard()
          }
          .width('100%')
          .padding({ left: SP.PAGE, right: SP.PAGE, top: SP.S, bottom: SP.XXL + 104 + this.bottomInset })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)

        /* 底部固定条 */
        Column({ space: SP.S }) {
          PrimaryButton({
            text: this.busy ? '连接中…' : '连接并观看',
            icon: 'play', busy: this.busy,
            onTap: () => { this.connect('', ''); }
          })
        }
        .width('100%')
        .padding({ left: SP.PAGE, right: SP.PAGE, top: SP.M, bottom: SP.L + this.bottomInset })
        .backgroundColor(this.t().glassFillStrong)
        .backdropBlur(30)
        .borderWidth({ top: 0.5 })
        .borderColor(this.t().rimLight)
      }
      .width('100%').height('100%')

      if (this.sheet.length > 0) {
        Column() {
          Column() {
            if (this.sheet === 'save') { this.sheetSave(); }
            if (this.sheet === 'edit') { this.sheetEdit(); }
            if (this.sheet === 'del') { this.sheetDelete(); }
            if (this.sheet === 'tls') { this.sheetTls(); }
          }
          .width('calc(100% - 32vp)')
          .margin({ bottom: 40 })
        }
        .width('100%').height('100%')
        .justifyContent(FlexAlign.End)
        .backgroundColor(this.t().scrim)
        .transition(TransitionEffect.OPACITY.combine(
          TransitionEffect.translate({ y: 120 })).animation({ duration: MOTION.BASE, curve: Curve.FastOutSlowIn }))
        .onClick(() => { this.sheet = ''; })
      }
    }
    .width('100%').height('100%')
  }
}
