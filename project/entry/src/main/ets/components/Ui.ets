/**
 * 通用界面组件（HarmonyOS 7 规范）。
 *
 * 统一约定：
 * - 卡片 16 圆角、按钮/输入 12 圆角、胶囊 999；分割线 0.5vp 细线
 * - 列表行不小于 56vp，触控热区不小于 44vp
 * - 按压有轻微回弹（scale 0.97 + 透明度），时长 150ms
 * - 所有组件读 AppStorage 的 dark 自动适配深浅色
 */
import { AppTheme, themeOf, SP, RD, FS, TAP_MIN, MOTION } from '../common/Theme';
import { GlassLevel, blurStyle, TOGGLE_GLASS, SLIDER_GLASS } from '../common/Glass';
import { AppIcon } from './Icon';

export type Tone = 'plain' | 'brand' | 'success' | 'warn' | 'danger';

export function toneColor(t: AppTheme, tone: Tone): string {
  if (tone === 'brand') { return t.brand; }
  if (tone === 'success') { return t.success; }
  if (tone === 'warn') { return t.warn; }
  if (tone === 'danger') { return t.danger; }
  return t.text2;
}

export function toneBg(t: AppTheme, tone: Tone): string {
  if (tone === 'brand') { return t.brandSoft; }
  if (tone === 'success') { return t.successSoft; }
  if (tone === 'warn') { return t.warnSoft; }
  if (tone === 'danger') { return t.dangerSoft; }
  return t.fill;
}

/**
 * 实心语义色块上的文字/图标色。
 *
 * 实心色在浅色主题里是深色（#0A59F7、#1B7A3D…）配白字够亮；
 * 在深色主题里是亮色（#4D8DFF、#5FD75F…），配白字只有 1.6~3.3:1，
 * 必须改配近黑才达 4.5:1。
 */
export function onTone(t: AppTheme, tone: Tone): string {
  if (tone === 'plain') { return t.text1; }
  return t.dark ? '#0A0A0A' : '#FFFFFF';
}

/* ───────────────── 小节标题 ───────────────── */
@Component
export struct SectionLabel {
  @Prop text: string = '';
  @Prop note: string = '';
  @StorageProp('dark') dark: boolean = false;

  build() {
    Row({ space: SP.S }) {
      /* 品牌色细竖条：给每个设置分组一个视觉锚点，避免整页都是同权重小标题 */
      Row()
        .width(3).height(14).borderRadius(2)
        .backgroundColor(themeOf(this.dark).brand)
      Text(this.text)
        .fontSize(FS.CAP).fontWeight(FontWeight.Bold)
        .fontColor(themeOf(this.dark).text1).letterSpacing(0.4)
      Blank()
      if (this.note.length > 0) {
        Text(this.note).fontSize(FS.MICRO).fontColor(themeOf(this.dark).text3)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
    }
    .width('100%')
    .padding({ left: 2, right: 2, bottom: SP.M })
  }
}

/* ───────────────── 材质卡 ───────────────── */
@Component
export struct SurfaceCard {
  @Prop pad: number = SP.L;
  @Prop radius: number = 20;
  @BuilderParam content: () => void = this.empty;
  @StorageProp('dark') dark: boolean = false;

  @Builder
  empty() {
  }

  build() {
    /* 液态玻璃卡：半透明填充让页面底色的环境光透上来，薄模糊做折射，
       0.5vp 描边 + 柔和投影表达玻璃厚度。不再叠「顶部 0.5vp 高光线」——
       真机上那条渐变会被渲染成一条明显横线，而身份卡是手写的没有这条线，
       同一页两种卡视觉不一致（用户反馈的「记住我的选择」卡上那条横线）。 */
    Column() {
      this.content()
    }
    .width('100%')
    .padding(this.pad)
    .borderRadius(this.radius)
    .backgroundColor(themeOf(this.dark).glassFill)
    .backgroundBlurStyle(blurStyle(GlassLevel.THIN))
    .border({ width: 0.5, color: themeOf(this.dark).hairline })
    .shadow({ radius: 24, color: themeOf(this.dark).glassShadow, offsetX: 0, offsetY: 8 })
  }
}

/* ───────────────── 顶部拖拽条（半模态弹层） ───────────────── */
@Component
export struct DragHandle {
  @StorageProp('dark') dark: boolean = false;

  build() {
    Row()
      .width(36).height(4)
      .borderRadius(RD.FULL)
      .backgroundColor(this.dark ? 'rgba(255,255,255,0.30)' : 'rgba(0,0,0,0.20)')
      .margin({ bottom: SP.S })
  }
}

/* ───────────────── 状态胶囊 ───────────────── */
@Component
export struct Pill {
  @Prop text: string = '';
  @Prop tone: Tone = 'plain';
  @Prop small: boolean = false;
  @StorageProp('dark') dark: boolean = false;

  build() {
    Text(this.text)
      .fontSize(this.small ? FS.MICRO : FS.CAP)
      .fontWeight(FontWeight.Medium)
      .fontColor(toneColor(themeOf(this.dark), this.tone))
      .padding({
        left: this.small ? 8 : 10, right: this.small ? 8 : 10,
        top: this.small ? 2 : 3, bottom: this.small ? 2 : 3
      })
      .backgroundColor(this.tone === 'plain'
        ? themeOf(this.dark).glassFillStrong : toneBg(themeOf(this.dark), this.tone))
      .border({ width: 0.5, color: themeOf(this.dark).hairline })
      .borderRadius(RD.FULL)
  }
}

/* ───────────────── 圆形 / 方形图标按钮 ───────────────── */
@Component
export struct IconButton {
  @Prop icon: string = 'more';
  @Prop px: number = TAP_MIN;
  @Prop iconSize: number = 22;
  @Prop tone: Tone = 'plain';
  @Prop variant: string = 'plain'; // plain | glass | soft
  @Prop bgOverride: string = '';
  @Prop colorOverride: string = '';
  onTap: () => void = () => {};

  @StorageProp('dark') dark: boolean = false;

  build() {
    Stack() {
      AppIcon({
        name: this.icon,
        px: this.iconSize,
        color: this.colorOverride.length > 0
          ? this.colorOverride : toneColor(themeOf(this.dark), this.tone)
      })
    }
    .width(this.px).height(this.px)
    .borderRadius(RD.FULL)
    .backgroundColor(this.bgOverride.length > 0 ? this.bgOverride
      : (this.variant === 'glass' ? themeOf(this.dark).glassFillStrong
        : (this.variant === 'soft' ? themeOf(this.dark).glassFill : Color.Transparent)))
    .border({
      width: (this.variant === 'soft' || this.variant === 'glass') && this.bgOverride.length === 0 ? 0.5 : 0,
      color: themeOf(this.dark).hairline
    })
    /* 按钮自己吃掉点击，不要透给下层的手势层（播放页会因此误收/误开控制栏） */
    .hitTestBehavior(HitTestMode.Block)
    .stateStyles({
      pressed: {
        .scale({ x: 0.92, y: 0.92 })
          .opacity(0.72)
      },
      normal: {
        .scale({ x: 1, y: 1 })
          .opacity(1)
      }
    })
    .animation({ duration: MOTION.FAST, curve: Curve.EaseOut })
    .onClick(() => { this.onTap(); })
  }
}

/* ───────────────── 主按钮（胶囊） ───────────────── */
@Component
export struct PrimaryButton {
  @Prop text: string = '';
  @Prop icon: string = '';
  @Prop tone: Tone = 'brand';
  @Prop active: boolean = true;
  @Prop busy: boolean = false;
  @Prop bh: number = 48;
  onTap: () => void = () => {};

  @StorageProp('dark') dark: boolean = false;

  build() {
    /* 品牌实底上的文字必须用 onBrand（深色模式品牌蓝很亮，配白字只有 3.25:1）；
       危险态是淡底 + 语义色文字，用文字专用阶而不是实色。 */
    Row({ space: SP.S }) {
      if (this.icon.length > 0) {
        AppIcon({
          name: this.icon, px: 20,
          color: this.tone === 'danger' ? themeOf(this.dark).dangerText : themeOf(this.dark).onBrand
        })
      }
      if (this.busy) {
        LoadingProgress().width(18).height(18)
          .color(this.tone === 'danger' ? themeOf(this.dark).dangerText : themeOf(this.dark).onBrand)
      }
      Text(this.text)
        .fontSize(FS.BODY).fontWeight(FontWeight.Medium)
        .fontColor(this.tone === 'danger' ? themeOf(this.dark).dangerText : themeOf(this.dark).onBrand)
    }
    .width('100%').height(this.bh)
    .justifyContent(FlexAlign.Center)
    /* 主操作用带方向感的品牌渐变，按钮不再是一块死实色；
       危险态保留淡底 + 语义描边，避免误触又不显得像一张色块贴纸。 */
    .linearGradient({
      angle: 120,
      colors: this.tone === 'danger'
        ? [[themeOf(this.dark).dangerSoft, 0], [themeOf(this.dark).dangerSoft, 1]]
        : [[themeOf(this.dark).brandGradientEnd, 0], [themeOf(this.dark).brand, 1]]
    })
    .border({
      width: this.tone === 'danger' ? 1 : 0,
      color: themeOf(this.dark).dangerText
    })
    .borderRadius(RD.FULL)
    .shadow({
      radius: 16,
      color: this.tone === 'danger' ? 'rgba(0,0,0,0)' : themeOf(this.dark).brandLine,
      offsetX: 0, offsetY: 5
    })
    .opacity(this.active ? 1 : 0.40)
    .enabled(this.active && !this.busy)
    .stateStyles({
      pressed: {
        .scale({ x: 0.97, y: 0.97 })
          .opacity(0.92)
      },
      normal: {
        .scale({ x: 1, y: 1 })
          .opacity(1)
      }
    })
    .animation({ duration: MOTION.FAST, curve: Curve.EaseOut })
    .onClick(() => { this.onTap(); })
  }
}

/* ───────────────── 设置行（图标 + 标题 + 说明 + 尾部） ───────────────── */
@Component
export struct SettingRow {
  @Prop icon: string = '';
  @Prop title: string = '';
  @Prop desc: string = '';
  @Prop trailing: string = '';
  @Prop tone: Tone = 'plain';
  @Prop showArrow: boolean = false;
  @Prop last: boolean = false;
  @Prop active: boolean = true;
  onTap: () => void = () => {};

  @StorageProp('dark') dark: boolean = false;

  build() {
    Column() {
      Row({ space: SP.M }) {
        if (this.icon.length > 0) {
          Stack() {
            AppIcon({ name: this.icon, px: 20, color: themeOf(this.dark).text2 })
          }
          .width(40).height(40)
          .borderRadius(RD.CTRL)
          .backgroundColor(themeOf(this.dark).glassFill)
          .border({ width: 0.5, color: themeOf(this.dark).hairline })
        }
        Column({ space: 2 }) {
          Text(this.title)
            .fontSize(FS.BODY).fontColor(themeOf(this.dark).text1)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.desc.length > 0) {
            Text(this.desc)
              .fontSize(FS.MICRO).fontColor(themeOf(this.dark).text3)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .layoutWeight(1).alignItems(HorizontalAlign.Start)

        if (this.trailing.length > 0) {
          Text(this.trailing)
            .fontSize(FS.CAP).fontWeight(FontWeight.Medium)
            .fontColor(toneColor(themeOf(this.dark), this.tone))
            .padding({ left: 8, right: 8, top: 3, bottom: 3 })
            .backgroundColor(toneBg(themeOf(this.dark), this.tone))
            .borderRadius(RD.FULL)
        }
        if (this.showArrow) {
          AppIcon({ name: 'chevron', px: 16, color: themeOf(this.dark).text3 })
        }
      }
      .width('100%')
      .constraintSize({ minHeight: 56 })
      .padding({ top: 6, bottom: 6 })
      .opacity(this.active ? 1 : 0.45)

      if (!this.last) {
        Divider().strokeWidth(0.5).color(themeOf(this.dark).divider).margin({ left: 52 })
      }
    }
    .width('100%')
    .onClick(() => { if (this.active) { this.onTap(); } })
  }
}

/* ───────────────── 开关行 ───────────────── */
@Component
export struct ToggleRow {
  @Prop icon: string = '';
  @Prop title: string = '';
  @Prop desc: string = '';
  @Prop @Watch('syncOn') isOn: boolean = false;
  @Prop last: boolean = false;
  /** 横屏双列时传 48%，默认 100% 不改变竖屏行为 */
  @Prop itemWidth: string = '100%';
  onToggle: (on: boolean) => void = () => {};

  /* 乐观更新：点了先本地翻转，别等 2 秒轮询回来才动（那中间会「弹回」）。
     命令失败时上层会把 isOn 改回来，@Watch 再同步。 */
  @State on: boolean = false;
  @StorageProp('dark') dark: boolean = false;

  aboutToAppear(): void {
    this.on = this.isOn;
  }

  private syncOn(): void {
    this.on = this.isOn;
  }

  build() {
    Column() {
      Row({ space: SP.M }) {
        if (this.icon.length > 0) {
          Stack() {
            AppIcon({
              name: this.icon, px: 20,
              color: this.on ? themeOf(this.dark).brand : themeOf(this.dark).text2
            })
          }
          .width(40).height(40).borderRadius(RD.CTRL)
          .backgroundColor(this.on ? themeOf(this.dark).brandSoft : themeOf(this.dark).glassFill)
          .border({ width: 0.5, color: themeOf(this.dark).hairline })
        }
        Column({ space: 2 }) {
          Text(this.title).fontSize(FS.BODY).fontColor(themeOf(this.dark).text1)
          if (this.desc.length > 0) {
            Text(this.desc).fontSize(FS.MICRO).fontColor(themeOf(this.dark).text3)
          }
        }
        .layoutWeight(1).alignItems(HorizontalAlign.Start)

        Toggle({ type: ToggleType.Switch, isOn: this.on })
          .selectedColor(themeOf(this.dark).brand)
          /* API26 系统材质：Toggle 属于生效范围内，厚度用 THIN 保持轻透；
             通过 AttributeModifier 做版本守卫，低版本保持原来的实色开关。 */
          .attributeModifier(TOGGLE_GLASS)
          .onChange((v: boolean) => {
            this.on = v;          // 立刻反映到 UI
            this.onToggle(v);
          })
      }
      .width('100%')
      .constraintSize({ minHeight: 56 })
      .padding({ top: 6, bottom: 6 })

      if (!this.last) {
        Divider().strokeWidth(0.5).color(themeOf(this.dark).divider).margin({ left: 52 })
      }
    }
    .width(this.itemWidth)
  }
}

/* ───────────────── 滑杆行（松手才提交） ───────────────── */
@Component
export struct SliderRow {
  @Prop icon: string = '';
  @Prop label: string = '';
  @Prop @Watch('onValueChanged') value: number = 0;
  @Prop min: number = 0;
  @Prop max: number = 100;
  @Prop step: number = 1;
  /** 数值 → 展示文案（例如 0 → 不限） */
  @Prop valueText: string = '';
  @Prop last: boolean = false;
  /** 横屏双列时传 48%，默认 100% 不改变竖屏行为 */
  @Prop itemWidth: string = '100%';
  onCommit: (v: number) => void = () => {};
  onLive: (v: number) => void = () => {};

  @State local: number = 0;
  @State dragging: boolean = false;
  @StorageProp('dark') dark: boolean = false;

  aboutToAppear(): void {
    this.local = this.value;
  }

  /**
   * 外部值变化（2 秒轮询刷新、双指捏合改焦）时同步滑块位置。
   * 拖动过程中不跟，否则手指还没松就被拉走。
   */
  private onValueChanged(): void {
    if (this.dragging) { return; }
    let v: number = this.value;
    if (v < this.min) { v = this.min; }
    if (v > this.max) { v = this.max; }
    this.local = v;
  }

  build() {
    Column({ space: SP.S }) {
      Row({ space: SP.S }) {
        if (this.icon.length > 0) {
          AppIcon({ name: this.icon, px: 18, color: themeOf(this.dark).text2 })
        }
        Text(this.label).fontSize(FS.BODY).fontColor(themeOf(this.dark).text1)
        Blank()
        Text(this.valueText.length > 0 ? this.valueText : this.local.toFixed(0))
          .fontSize(FS.CAP).fontWeight(FontWeight.Bold)
          .fontColor(themeOf(this.dark).brand)
          .padding({ left: 10, right: 10, top: 3, bottom: 3 })
          .backgroundColor(themeOf(this.dark).brandSoft)
          .borderRadius(RD.FULL)
      }
      .width('100%')

      Slider({
        value: this.local,
        min: this.min,
        max: this.max,
        step: this.step,
        style: SliderStyle.OutSet
      })
        .width('100%')
        .trackThickness(6)
        .selectedColor(themeOf(this.dark).brand)
        /* 轨道必须用比卡片更深的颜色，否则白卡上看不见整条轨道 */
        .trackColor(themeOf(this.dark).track)
        .blockColor(themeOf(this.dark).card)
        .blockBorderWidth(2)
        .blockBorderColor(themeOf(this.dark).brand)
        /* 滑杆同属 API26 系统材质生效范围；ULTRA_THIN 不会把轨道糊成一团 */
        .attributeModifier(SLIDER_GLASS)
        .onChange((v: number, mode: SliderChangeMode) => {
          this.local = v;
          this.dragging = mode !== SliderChangeMode.End && mode !== SliderChangeMode.Click;
          this.onLive(v);
          if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
            this.onCommit(v);
          }
        })

      if (!this.last) {
        Divider().strokeWidth(0.5).color(themeOf(this.dark).divider).margin({ top: 2 })
      }
    }
    .width(this.itemWidth)
    .padding({ top: this.itemWidth === '100%' ? 10 : 8, bottom: this.itemWidth === '100%' ? 10 : 8 })
  }
}

/* ───────────────── 单选行 ───────────────── */
@Component
export struct ChoiceRow {
  @Prop title: string = '';
  @Prop desc: string = '';
  @Prop selected: boolean = false;
  @Prop tone: Tone = 'brand';
  @Prop last: boolean = false;
  onPick: () => void = () => {};

  @StorageProp('dark') dark: boolean = false;

  build() {
    Column() {
      Row({ space: SP.M }) {
        Stack() {
          if (this.selected) {
            Row().width(22).height(22).borderRadius(11)
              .backgroundColor(toneColor(themeOf(this.dark), this.tone))
            AppIcon({ name: 'check', px: 14, color: onTone(themeOf(this.dark), this.tone) })
          } else {
            // 用 Row+border 替代 Circle.fill/stroke：后者是 SDK 26+ API，
            // compatible=12 的老设备不渲染；border/backgroundColor 全版本支持。
            Row().width(22).height(22).borderRadius(11)
              .border({ width: 1.5, color: themeOf(this.dark).text3 })
          }
        }
        .width(22).height(22)

        Column({ space: 2 }) {
          Text(this.title)
            .fontSize(FS.BODY)
            .fontColor(themeOf(this.dark).text1)
            .fontWeight(this.selected ? FontWeight.Medium : FontWeight.Normal)
          if (this.desc.length > 0) {
            Text(this.desc).fontSize(FS.MICRO).fontColor(themeOf(this.dark).text3)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .layoutWeight(1).alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .constraintSize({ minHeight: 56 })
      .padding({ top: 8, bottom: 8 })

      if (!this.last) {
        Divider().strokeWidth(0.5).color(themeOf(this.dark).divider).margin({ left: 34 })
      }
    }
    .width('100%')
    .padding({ left: 8, right: 8 })
    .borderRadius(RD.CTRL)
    /* 选中行整行着色，列表不再只有一个小圆点能区分 */
    .backgroundColor(this.selected ? toneBg(themeOf(this.dark), this.tone) : Color.Transparent)
    .onClick(() => { this.onPick(); })
  }
}

/* ───────────────── 提示条 ───────────────── */
@Component
export struct InfoBanner {
  @Prop text: string = '';
  @Prop tone: Tone = 'brand';
  @StorageProp('dark') dark: boolean = false;

  build() {
    Row({ space: SP.S }) {
      AppIcon({
        name: this.tone === 'danger' ? 'warning' : 'info',
        px: 18, color: toneColor(themeOf(this.dark), this.tone)
      })
      Text(this.text)
        .fontSize(FS.CAP)
        .fontColor(toneColor(themeOf(this.dark), this.tone))
        .layoutWeight(1)
        .lineHeight(20)
    }
    .width('100%')
    .padding({ left: SP.M, right: SP.M, top: 10, bottom: 10 })
    .backgroundColor(toneBg(themeOf(this.dark), this.tone))
    .border({ width: 0.5, color: themeOf(this.dark).hairline })
    .borderRadius(RD.CTRL)
  }
}

/* ───────────────── 空态 ───────────────── */
@Component
export struct EmptyHint {
  @Prop icon: string = 'info';
  @Prop text: string = '';
  @StorageProp('dark') dark: boolean = false;

  build() {
    Column({ space: SP.M }) {
      Stack() {
        AppIcon({ name: this.icon, px: 24, color: themeOf(this.dark).text3 })
      }
      .width(56).height(56).borderRadius(RD.TILE)
      .backgroundColor(themeOf(this.dark).glassFill)
      .border({ width: 0.5, color: themeOf(this.dark).hairline })

      Text(this.text)
        .fontSize(FS.CAP).fontColor(themeOf(this.dark).text3)
        .textAlign(TextAlign.Center).maxLines(3).lineHeight(20)
    }
    .width('100%')
    .padding({ top: 24, bottom: 24 })
    .justifyContent(FlexAlign.Center)
  }
}

/* ───────────────── 页面头 ───────────────── */
@Component
export struct PageHeader {
  @Prop title: string = '';
  @Prop subtitle: string = '';
  @Prop showBack: boolean = false;
  @Prop trailingIcon: string = '';
  onBack: () => void = () => {};
  onTrailing: () => void = () => {};

  @StorageProp('dark') dark: boolean = false;

  build() {
    Row({ space: SP.M }) {
      if (this.showBack) {
        IconButton({
          icon: 'back', px: 40, iconSize: 20, variant: 'soft', tone: 'plain',
          colorOverride: themeOf(this.dark).text1,
          onTap: () => { this.onBack(); }
        })
      }
      Column({ space: 2 }) {
        Text(this.title)
          .fontSize(FS.TITLE).fontWeight(FontWeight.Bold)
          .fontColor(themeOf(this.dark).text1)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.subtitle.length > 0) {
          Text(this.subtitle)
            .fontSize(FS.MICRO).fontColor(themeOf(this.dark).text3)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .layoutWeight(1).alignItems(HorizontalAlign.Start)

      if (this.trailingIcon.length > 0) {
        IconButton({
          icon: this.trailingIcon, px: 40, iconSize: 20, variant: 'soft', tone: 'plain',
          colorOverride: themeOf(this.dark).text2,
          onTap: () => { this.onTrailing(); }
        })
      }
    }
    .width('100%')
    .padding({ top: SP.S, bottom: SP.L })
  }
}
