/**
 * 播放页浮层菜单（对齐安卓 menuPanel）：设备 / 画面 / 地址 / 账户 四个 Tab。
 * 本组件只呈现与转发命令，HTTP 由 Watch 传入的 api 执行。
 */
import { CamApi, CamState, ResOption } from '../model/CamApi';
import { buildAddrList, StreamAddr, copyText } from '../model/ClipboardUtil';
import { AppTheme, themeOf, SP, RD, FS, ON_IMAGE } from '../common/Theme';
import { GlassLevel, blurStyle } from '../common/Glass';
import { AppIcon } from './Icon';
import {
  SectionLabel, ToggleRow, SliderRow, ChoiceRow, EmptyHint, DragHandle, IconButton
} from './Ui';

export type CtrlTab = 'device' | 'adjust' | 'addr' | 'account';

interface TabDef {
  key: CtrlTab;
  label: string;
  icon: string;
}

const TABS: TabDef[] = [
  { key: 'device', label: '设备', icon: 'camera' },
  { key: 'adjust', label: '画面', icon: 'image' },
  { key: 'addr', label: '地址', icon: 'copy' },
  { key: 'account', label: '账户', icon: 'shield' }
];

@Component
export struct ControlPanel {
  @Link tab: CtrlTab;
  @Link fitMode: boolean;
  /** 镜像：本地翻转画面（远端 Camera2 引擎不支持镜像，只能自己翻） */
  @Link mirrorView: boolean;
  /** 横屏全屏态：压缩拖拽柄/Tab 栏/状态行，参数区改双列，一屏看到更多项 */
  @Prop compact: boolean = false;
  api: CamApi | null = null;
  state: CamState | null = null;
  pwd: string = '';
  newPwd: string = '';
  onNeedReload: () => void = () => {};
  onMirrorChanged: () => void = () => {};
  /** FIT/ZOOM 切换回调：宿主需要按新比例同步 surface 尺寸 */
  onFitChanged: () => void = () => {};
  /** 改密成功后通知宿主保存新密码（面板重建后不能又用回旧密码） */
  onPwdChanged: (p: string) => void = () => {};

  @State toastText: string = '';
  @State sheet: string = '';
  @StorageProp('dark') dark: boolean = false;

  private timer: number = -1;
  /** resolutions() 的缓存（见该方法注释） */
  private resCache: ResOption[] = [];
  private resCacheSrc: CamState | null = null;

  private t(): AppTheme {
    return themeOf(this.dark);
  }

  /** 参数项宽度：横屏双列各占 48%（留 4% 间隙），竖屏单列铺满 */
  private gw(): string {
    return this.compact ? '48%' : '100%';
  }

  private flash(msg: string): void {
    this.toastText = msg;
    if (this.timer >= 0) { clearTimeout(this.timer); }
    this.timer = setTimeout(() => { this.toastText = ''; }, 1700);
  }

  private async run(p: Promise<boolean>, name: string, reload: boolean = false): Promise<void> {
    const ok: boolean = await p;
    this.flash(ok ? (name + ' 已发送') : (name + ' 失败'));
    if (ok && reload) {
      setTimeout(() => { this.onNeedReload(); }, 1200);
    }
  }

  private statusLine(): string {
    const s: CamState | null = this.state;
    if (s === null) { return '正在获取远端状态…'; }
    const parts: string[] = [];
    /* 服务端 lens 字段是「前置 / 后置」中文，不是 front/back */
    parts.push(s.lens.indexOf('前') >= 0 ? '前置' : '后置');
    parts.push(this.resLabel());
    parts.push(s.zoom.toFixed(1) + 'x');
    if (s.audioEnabled) { parts.push('麦克风'); }
    if (s.manualPaused) { parts.push('已暂停'); }
    return '远端：' + parts.join(' · ');
  }

  /** 当前分辨率文案（服务端可能报「默认 720p」） */
  private resLabel(): string {
    const s: CamState | null = this.state;
    if (s === null) { return '分辨率'; }
    if (s.resolutionW > 0 && s.resolutionH > 0) {
      return s.resolutionW + '×' + s.resolutionH;
    }
    if (s.resolution !== undefined && s.resolution.length > 0) { return s.resolution; }
    const aw: number = s.actualW !== undefined ? s.actualW : 0;
    const ah: number = s.actualH !== undefined ? s.actualH : 0;
    if (aw > 0 && ah > 0) { return aw + '×' + ah; }
    return '分辨率';
  }

  /** 可选分辨率列表（服务端给对象数组，这里做防御性转换）。
   *  结果按 state 引用缓存：ForEach 里每行都会调一次（算 last），
   *  不缓存的话每次渲染都要重建整个数组。 */
  private resolutions(): ResOption[] {
    const s: CamState | null = this.state;
    if (s === null) { return []; }
    if (s === this.resCacheSrc) { return this.resCache; }
    const raw: ResOption[] | undefined = s.supported;
    const out: ResOption[] = [];
    if (raw !== undefined && Array.isArray(raw)) {
      for (let i = 0; i < raw.length; i++) {
        const it: ResOption = raw[i];
        if (it !== undefined && it !== null && it.w > 0 && it.h > 0) {
          out.push({ w: it.w, h: it.h });
        }
      }
    }
    this.resCache = out;
    this.resCacheSrc = s;
    return out;
  }

  private isCurrentRes(it: ResOption): boolean {
    const s: CamState | null = this.state;
    if (s === null) { return false; }
    const w: number = s.resolutionW > 0 ? s.resolutionW
      : (s.actualW !== undefined ? s.actualW : 0);
    const h: number = s.resolutionH > 0 ? s.resolutionH
      : (s.actualH !== undefined ? s.actualH : 0);
    return it.w === w && it.h === h;
  }

  /** 分段控件（鸿蒙 Segmented Control 形态）：底槽 + 白色浮起选中片 */
  @Builder
  tabRow() {
    Row({ space: 2 }) {
      ForEach(TABS, (it: TabDef) => {
        Column({ space: this.compact ? 1 : 3 }) {
          AppIcon({
            name: it.icon, px: this.compact ? 17 : 20,
            color: this.tab === it.key ? this.t().brand : this.t().text3
          })
          Text(it.label)
            .fontSize(FS.MICRO)
            .fontWeight(this.tab === it.key ? FontWeight.Medium : FontWeight.Normal)
            .fontColor(this.tab === it.key ? this.t().text1 : this.t().text3)
        }
        .layoutWeight(1)
        .height(this.compact ? 38 : 52)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.tab === it.key ? this.t().glassFillStrong : Color.Transparent)
        .border({
          width: this.tab === it.key ? 0.5 : 0,
          color: this.t().rimLight
        })
        .borderRadius(RD.CTRL)
        .shadow({
          radius: this.tab === it.key ? 6 : 0,
          color: this.tab === it.key ? this.t().shadow : Color.Transparent,
          offsetX: 0, offsetY: 1
        })
        .onClick(() => { this.tab = it.key; })
      }, (it: TabDef) => it.key)
    }
    .width('100%')
    .padding(4)
    .backgroundColor(this.t().glassFill)
    .border({ width: 0.5, color: this.t().hairline })
    .borderRadius(RD.TILE)
  }

  @Builder
  tabDevice() {
    /* 横屏双列；竖屏自然单列（子项 100% 宽）。SectionLabel 始终占满整行。 */
    Flex({ wrap: FlexWrap.Wrap, direction: FlexDirection.Row, alignContent: FlexAlign.Start,
      justifyContent: FlexAlign.SpaceBetween }) {
      SectionLabel({ text: '画面' })
      Row({ space: SP.S }) {
        Row({ space: 6 }) {
          AppIcon({ name: 'switch', px: 15, color: this.t().text1 })
          Text('切镜头').fontSize(FS.CAP).fontColor(this.t().text1)
        }
        .layoutWeight(1).height(48).justifyContent(FlexAlign.Center)
        .backgroundColor(this.t().glassFill).border({ width: 0.5, color: this.t().hairline }).borderRadius(RD.CTRL)
        .onClick(() => {
          if (this.api === null) { this.flash('控制不可用（未登录远端）'); return; }
          this.run(this.api.switchCamera(), '切镜头', true);
        })

        Row({ space: 6 }) {
          AppIcon({ name: 'image', px: 15, color: this.t().text1 })
          Text(this.resLabel())
            .fontSize(FS.CAP).fontColor(this.t().text1)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          AppIcon({ name: 'chevron', px: 12, color: this.t().text3 })
        }
        .layoutWeight(1.4).height(48).justifyContent(FlexAlign.Center)
        .backgroundColor(this.t().glassFill).border({ width: 0.5, color: this.t().hairline }).borderRadius(RD.CTRL)
        .onClick(() => {
          if (this.resolutions().length === 0) {
            this.flash(this.state === null ? '还没拿到远端状态' : '远端未上报分辨率列表');
            return;
          }
          this.sheet = 'res';
        })
      }
      .width('100%')

      ToggleRow({
        itemWidth: this.gw(),
        icon: 'bolt', title: '补光', desc: '开启手电筒',
        isOn: this.state !== null ? this.state.torch : false,
        onToggle: (on: boolean) => {
          if (this.api === null) { this.flash('控制不可用'); return; }
          this.run(this.api.setTorch(on), on ? '开补光' : '关补光');
        }
      })
      ToggleRow({
        itemWidth: this.gw(),
        icon: 'switch', title: '镜像', desc: '本地左右翻转画面', last: true,
        isOn: this.mirrorView,
        onToggle: (on: boolean) => {
          this.mirrorView = on;
          this.onMirrorChanged();
          this.flash(on ? '镜像已开（只翻本地画面）' : '镜像已关');
        }
      })

      SectionLabel({ text: '音频与推流' }).margin({ top: SP.S })
      ToggleRow({
        itemWidth: this.gw(),
        icon: 'mic', title: '麦克风', desc: '把对方环境声音编进流',
        isOn: this.state !== null ? this.state.audioEnabled : false,
        onToggle: (on: boolean) => {
          if (this.api === null) { this.flash('控制不可用'); return; }
          this.run(this.api.setAudio(on), on ? '开麦克风' : '关麦克风');
        }
      })
      Row({ space: 6 }) {
        AppIcon({
          name: this.state !== null && this.state.manualPaused ? 'play' : 'pause',
          px: 15, color: this.t().warnText
        })
        Text(this.state !== null && this.state.manualPaused ? '恢复推流' : '暂停推流')
          .fontSize(FS.CAP).fontColor(this.t().warnText)
      }
      .width('100%').height(48).justifyContent(FlexAlign.Center)
      .backgroundColor(this.t().warnSoft).borderRadius(RD.CTRL)
      .onClick(() => {
        if (this.api === null) { this.flash('控制不可用'); return; }
        const paused: boolean = this.state !== null ? this.state.manualPaused : false;
        this.run(this.api.setPause(!paused), paused ? '恢复推流' : '暂停推流');
      })
    }
    .width('100%')
  }

  @Builder
  tabAdjust() {
    /* 横屏用 Flex 换行实现双列：8 个滑块两列排，一屏能看到 4~6 项。
       竖屏仍是单列 Column 行为（每项 100% 宽，Flex 自然每项独占一行）。 */
    Flex({ wrap: FlexWrap.Wrap, direction: FlexDirection.Row, alignItems: ItemAlign.Start,
      justifyContent: FlexAlign.SpaceBetween }) {
      Row({ space: 6 }) {
        AppIcon({ name: this.fitMode ? 'expand' : 'image', px: 15, color: this.t().brand })
        Text(this.fitMode ? '画面比例：适应 FIT · 点击切换' : '画面比例：填充 ZOOM · 点击切换')
          .fontSize(FS.CAP).fontColor(this.t().brand)
      }
      .width('100%').height(48).justifyContent(FlexAlign.Center)
      .backgroundColor(this.t().brandSoft).borderRadius(RD.CTRL)
      .onClick(() => {
        this.fitMode = !this.fitMode;
        this.onFitChanged();
        this.flash(this.fitMode ? '适应 FIT · 完整显示留黑边' : '填充 ZOOM · 画面铺满裁切');
      })

      SliderRow({
        itemWidth: this.gw(),
        icon: 'image', label: '变焦',
        value: this.state !== null ? this.state.zoom : 1,
        min: 1,
        max: this.state !== null && this.state.maxZoom > 1 ? this.state.maxZoom : 6,
        step: 0.1,
        valueText: (this.state !== null ? this.state.zoom : 1).toFixed(1) + 'x',
        onCommit: (v: number) => {
          if (this.api === null) { this.flash('控制不可用'); return; }
          this.api.setZoom(v);
        }
      })
      SliderRow({
        itemWidth: this.gw(),
        icon: 'wifi', label: '码率',
        value: this.state !== null ? Math.round(this.state.bitrate / 1000) : 2000,
        min: 300, max: 20000, step: 100,
        valueText: this.state !== null
          ? (this.state.bitrate >= 1000000
            ? (this.state.bitrate / 1000000).toFixed(1) + ' Mbps'
            : Math.round(this.state.bitrate / 1000) + ' kbps')
          : '--',
        onCommit: (v: number) => {
          if (this.api === null) { this.flash('控制不可用'); return; }
          this.api.setBitrate(v);
        }
      })
      SliderRow({
        itemWidth: this.gw(),
        icon: 'bolt', label: '画质',
        value: this.state !== null ? this.state.quality : 70,
        min: 30, max: 95, step: 5,
        valueText: (this.state !== null ? this.state.quality : 70) + '%',
        onCommit: (v: number) => {
          if (this.api === null) { this.flash('控制不可用'); return; }
          this.api.setQuality(v);
        }
      })
      SliderRow({
        itemWidth: this.gw(),
        icon: 'sun', label: '曝光',
        value: this.state !== null ? this.state.exposure : 0,
        min: this.state !== null ? this.state.minExposure : -12,
        max: this.state !== null ? this.state.maxExposure : 12, step: 1,
        valueText: (this.state !== null && this.state.exposure > 0 ? '+' : '')
          + (this.state !== null ? this.state.exposure : 0),
        onCommit: (v: number) => {
          if (this.api === null) { this.flash('控制不可用'); return; }
          this.api.setExposure(v);
        }
      })
      SliderRow({
        itemWidth: this.gw(),
        icon: 'clock', label: '帧率上限',
        value: this.state !== null ? this.state.fpsLimit : 0,
        min: 0, max: 30, step: 1,
        valueText: this.state !== null && this.state.fpsLimit > 0 ? (this.state.fpsLimit + ' fps') : '不限',
        onCommit: (v: number) => {
          if (this.api === null) { this.flash('控制不可用'); return; }
          this.api.setFpsLimit(v);
        }
      })
      SliderRow({
        itemWidth: this.gw(),
        icon: 'clock', label: '固定帧率',
        value: this.state !== null ? this.state.fixedFps : 0,
        min: 0, max: 30, step: 5,
        valueText: this.state !== null && this.state.fixedFps > 0 ? (this.state.fixedFps + ' fps') : '不限',
        onCommit: (v: number) => {
          if (this.api === null) { this.flash('控制不可用'); return; }
          this.api.setFixedFps(v);
        }
      })
      SliderRow({
        itemWidth: this.gw(),
        icon: 'list', label: '关键帧 GOP',
        value: this.state !== null ? this.state.gop : 2,
        min: 1, max: 10, step: 1,
        valueText: (this.state !== null ? this.state.gop : 2) + 's',
        onCommit: (v: number) => {
          if (this.api === null) { this.flash('控制不可用'); return; }
          this.api.setGop(v);
        }
      })
      SliderRow({
        itemWidth: this.gw(),
        icon: 'sun', label: 'ISO',
        value: this.state !== null && this.state.iso !== undefined ? this.state.iso : 0,
        min: 0, max: 3200, step: 50,
        valueText: this.state !== null && this.state.iso !== undefined && this.state.iso > 0
          ? this.state.iso.toString() : '自动',
        last: true,
        onCommit: (v: number) => {
          if (this.api === null) { this.flash('控制不可用'); return; }
          this.api.setManual(v, 0);
        }
      })
    }
    .width('100%')
  }

  private addrs(): StreamAddr[] {
    const base: string = this.api !== null ? this.api.getBase() : '';
    return buildAddrList(base, 8554);
  }

  /** 单条地址：标签一行、完整 URL 另起一行。
   *  以前把长 URL 塞进 Row + layoutWeight(1) + maxLines(1) 省略号，
   *  真机上只显示「https://…」——等于地址看不到。这里让 URL 独占整行并允许折行。 */
  @Builder
  addrRow(a: StreamAddr) {
    Column({ space: 4 }) {
      Row() {
        Text(a.label).fontSize(FS.MICRO).fontColor(this.t().text3).layoutWeight(1)
        AppIcon({ name: 'copy', px: 14, color: this.t().brand })
      }
      .width('100%')
      Text(a.url)
        .fontSize(FS.MICRO).fontColor(this.t().text1)
        .width('100%')
        .wordBreak(WordBreak.BREAK_ALL)
        .maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .padding({ left: SP.S, right: SP.S, top: 10, bottom: 10 })
    .backgroundColor(this.t().fill)
    .borderRadius(RD.CTRL)
    .margin({ bottom: 6 })
    .onClick(() => { copyText(a.url, '已复制 ' + a.label, this.getUIContext()); })
  }

  @Builder
  tabAddr() {
    Column({ space: SP.S }) {
      if (this.addrs().length === 0) {
        EmptyHint({ icon: 'public', text: '还没有服务器地址\n连上远端后这里会列出它的所有流地址' })
      } else {
        /* 当前连接地址单独置顶，用户点进「地址」页第一眼就能看到完整地址 */
        Column({ space: 4 }) {
          Text('当前连接地址（点击复制）')
            .fontSize(FS.MICRO).fontColor(this.t().text3).width('100%')
          Text(this.api !== null ? this.api.getBase() : '')
            .fontSize(FS.CAP).fontColor(this.t().brand)
            .width('100%')
            .wordBreak(WordBreak.BREAK_ALL)
            .maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .padding({ left: SP.S, right: SP.S, top: 10, bottom: 10 })
        .backgroundColor(this.t().brandSoft)
        .borderRadius(RD.CTRL)
        .onClick(() => {
          const base: string = this.api !== null ? this.api.getBase() : '';
          if (base.length > 0) { copyText(base, '已复制当前连接地址', this.getUIContext()); }
        })

        Text('对方设备的流地址（点击复制）')
          .fontSize(FS.MICRO).fontColor(this.t().text3)
          .width('100%')
        ForEach(this.addrs(), (a: StreamAddr) => {
          this.addrRow(a)
        }, (a: StreamAddr) => a.label)
      }
    }
    .width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  tabAccount() {
    Column({ space: SP.S }) {
      Text('修改对方设备的访问密码')
        .fontSize(FS.MICRO).fontColor(this.t().text3)
        .width('100%')
      TextInput({ text: this.newPwd, placeholder: '新密码（4-6 位数字）' })
        .type(InputType.Number)
        .height(48)
        .backgroundColor(this.t().glassFill)
        .border({ width: 0.5, color: this.t().hairline })
        .borderRadius(RD.CTRL)
        .fontSize(FS.BODY)
        .fontColor(this.t().text1)
        .placeholderColor(this.t().text3)
        .onChange((v: string) => { this.newPwd = v; })
      Button('修改密码')
        .width('100%').height(48)
        .fontSize(FS.BODY).fontColor(this.t().onBrand)
        .backgroundColor(this.t().brand).borderRadius(RD.FULL)
        .onClick(() => {
          if (this.api === null) { this.flash('控制不可用'); return; }
          if (this.newPwd.length < 4 || this.newPwd.length > 6) {
            this.flash('密码须为 4-6 位数字');
            return;
          }
          this.api.changePassword(this.pwd, this.newPwd).then((ok: boolean) => {
            if (ok) {
              /* 必须更新本地旧密码：否则同一会话里第二次改密码
                 还会拿最初的旧密码去校验，必然失败 */
              const np: string = this.newPwd;
              this.pwd = np;
              this.newPwd = '';
              this.onPwdChanged(np);
              this.flash('密码已修改，其他设备需重新登录');
            } else {
              this.flash('修改失败（旧密码可能已变）');
            }
          });
        })
    }
    .width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  resSheet() {
    Column({ space: SP.S }) {
      Row() {
        Column({ space: 2 }) {
          Text('选择分辨率')
            .fontSize(FS.HEAD).fontWeight(FontWeight.Bold).fontColor(this.t().text1)
          Text('当前 ' + this.resLabel() + ' · 切换后画面会重连')
            .fontSize(FS.MICRO).fontColor(this.t().text3)
        }
        .alignItems(HorizontalAlign.Start).layoutWeight(1)

        IconButton({
          icon: 'close', px: 44, iconSize: 18, variant: 'soft', tone: 'plain',
          colorOverride: this.t().text2,
          onTap: () => { this.sheet = ''; }
        })
      }
      .width('100%')

      Scroll() {
        Column() {
          ForEach(this.resolutions(), (it: ResOption, i: number) => {
            ChoiceRow({
              title: it.w + '×' + it.h,
              desc: this.ratioText(it.w, it.h) + ' · ' + this.megaText(it.w, it.h),
              selected: this.isCurrentRes(it),
              last: i === this.resolutions().length - 1,
              onPick: () => {
                if (this.api === null) { this.flash('控制不可用'); return; }
                this.api.setResolution(it.w, it.h).then((ok: boolean) => {
                  this.flash(ok ? ('已切到 ' + it.w + '×' + it.h) : '切换失败');
                  if (ok) {
                    this.sheet = '';
                    setTimeout(() => { this.onNeedReload(); }, 1200);
                  }
                });
              }
            })
          }, (it: ResOption) => it.w + 'x' + it.h)
        }
        .width('100%')
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%').height('100%')
    .padding(SP.L)
    .backgroundColor(this.t().glassFillStrong).borderRadius(RD.SHEET)
    .backgroundBlurStyle(blurStyle(GlassLevel.REGULAR))
    .border({ width: 0.5, color: this.t().rimLight })
    .shadow({ radius: 24, color: this.t().glassShadow, offsetX: 0, offsetY: 10 })
  }

  /** 16:9 这类比例文案；约不出来的就用小数比，别甩出 204:115 这种读不懂的整数比 */
  private ratioText(w: number, h: number): string {
    if (w <= 0 || h <= 0) { return '--'; }
    const r: number = w / h;
    const known: number[] = [1, 4 / 3, 3 / 2, 16 / 10, 16 / 9, 21 / 9];
    const names: string[] = ['1:1', '4:3', '3:2', '16:10', '16:9', '21:9'];
    for (let i = 0; i < known.length; i++) {
      if (Math.abs(r - known[i]) < 0.02) { return names[i]; }
    }
    const g: number = this.gcd(w, h);
    if (g > 0 && w / g <= 40 && h / g <= 40) {
      return (w / g) + ':' + (h / g);
    }
    return r.toFixed(2) + ':1';
  }

  private gcd(a: number, b: number): number {
    let x: number = a;
    let y: number = b;
    while (y > 0) {
      const t: number = x % y;
      x = y;
      y = t;
    }
    return x;
  }

  private megaText(w: number, h: number): string {
    const mp: number = (w * h) / 1000000;
    return mp >= 1 ? (mp.toFixed(1) + 'MP') : (Math.round(mp * 10) / 10 + 'MP');
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      Column({ space: this.compact ? SP.XS : SP.M }) {
        /* 横屏不放拖拽柄：它不是可拖动的半模态，只是视觉装饰，白占高度 */
        if (!this.compact) { DragHandle() }
        this.tabRow()

        /* 横屏状态行与顶栏胶囊重复，隐藏省出 ~20vp 给参数 */
        if (!this.compact) {
          Row() {
            Text(this.statusLine())
              .fontSize(FS.MICRO).fontColor(this.t().text3)
              .layoutWeight(1).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')
        }

        Scroll() {
          Column() {
            if (this.tab === 'device') { this.tabDevice(); }
            if (this.tab === 'adjust') { this.tabAdjust(); }
            if (this.tab === 'addr') { this.tabAddr(); }
            if (this.tab === 'account') { this.tabAccount(); }
          }
          .width('100%')
          /* Scroll 会把比视口矮的内容垂直居中，这里撑满视口让它始终顶到上方 */
          .constraintSize({ minHeight: '100%' })
          .justifyContent(FlexAlign.Start)
          .alignItems(HorizontalAlign.Start)
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)

        if (this.toastText.length > 0) {
          Row() {
            Text(this.toastText).fontSize(FS.MICRO).fontColor(ON_IMAGE.text)
          }
          .padding({ left: 12, right: 12, top: 7, bottom: 7 })
          .backgroundColor(ON_IMAGE.chipBg)
          .borderRadius(RD.FULL)
        }
      }
      .width('100%').height('100%')
      .padding(this.compact ? SP.M : SP.L)

      if (this.sheet === 'res') {
        Column() {
          this.resSheet()
        }
        .width('100%').height('100%')
        .padding(SP.S)
        .backgroundColor(this.t().scrim)
        .borderRadius(RD.SHEET)
      }

      /* 玻璃上沿高光：让浮层看起来是「有厚度的一片玻璃」而不是半透明色块 */
      Row()
        .width('100%').height(0.5)
        .linearGradient({
          angle: 0,
          colors: [
            [this.t().hairline, 0],
            [this.t().rimLight, 0.5],
            [this.t().hairline, 1]
          ]
        })
        .hitTestBehavior(HitTestMode.None)
    }
    .width('100%').height('100%')
    .backgroundColor(this.t().glassFillStrong)
    .backdropBlur(30)
    .borderRadius(RD.SHEET)
    .border({ width: 0.5, color: this.t().hairline })
    .shadow({ radius: 28, color: this.t().glassShadow, offsetX: 0, offsetY: 12 })
  }
}
