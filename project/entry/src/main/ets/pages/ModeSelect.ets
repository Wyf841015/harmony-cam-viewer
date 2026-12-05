/**
 * 启动页：先选身份（对齐安卓 ModeSelectActivity）。
 * 视觉：大留白 + 淡渐变底 + 双色调身份卡，符合鸿蒙 7 的空间层次与轻材质取向。
 */
import { router, window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { pasteboard } from '@kit.BasicServicesKit';
import { promptAction } from '@kit.ArkUI';
import { AppTheme, themeOf, ThemeStore, SP, RD, FS, MOTION } from '../common/Theme';
import { GlassLevel, blurStyle, TOGGLE_GLASS } from '../common/Glass';
import { AppIcon } from '../components/Icon';
import { SurfaceCard, Pill, PrimaryButton, IconButton, DragHandle, Tone, toneColor, toneBg } from '../components/Ui';
import { readInsets, currentWindow, Insets } from '../common/Insets';

const QQ_GROUP: string = '745565752';
const MAIL: string = 'wyf1015@qq.com';

@Entry
@Component
struct ModeSelect {
  @StorageProp('dark') dark: boolean = false;
  @State topInset: number = 0;
  @State bottomInset: number = 0;
  @State remember: boolean = false;
  @State sheet: string = '';
  @State sponsorTab: number = 0;

  private pref: preferences.Preferences | null = null;

  /** 从播放页返回时页面实例不会重建，系统栏得在这里按主题补一次 */
  onPageShow(): void {
    ThemeStore.syncBar();
  }

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    ThemeStore.init(ctx);
    currentWindow(ctx).then((win: window.Window | null) => {
      if (win === null) { return; }
      ThemeStore.attachWindow(win);
      const ins: Insets = readInsets(win);
      this.topInset = ins.top;
      this.bottomInset = ins.bottom;
    });
    try {
      this.pref = preferences.getPreferencesSync(ctx, { name: 'camstream' });
      this.remember = this.pref.getSync('remember_mode', false) as boolean;
    } catch (e) {
      this.remember = false;
    }
  }

  private t(): AppTheme {
    return themeOf(this.dark);
  }

  private go(mode: string): void {
    try {
      this.pref?.putSync('last_mode', mode);
      this.pref?.putSync('remember_mode', this.remember);
      this.pref?.flush();
    } catch (e) {
      // 记忆失败不阻塞进入
    }
    this.getUIContext().getRouter().pushUrl({ url: mode === 'server' ? 'pages/Server' : 'pages/Connect' })
      .catch(() => {});
  }

  private copy(text: string, tip: string): void {
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      this.getUIContext().getPromptAction().showToast({ message: tip, duration: 1600 });
    }).catch(() => {
      this.getUIContext().getPromptAction().showToast({ message: '复制失败', duration: 1600 });
    });
  }

  /* ───────── 身份卡 ───────── */
  @Builder
  identityCard(mode: string, icon: string, title: string, desc: string,
    tag1: string, tag2: string, tone: Tone) {
    Row({ space: SP.M }) {
      Row()
        .width(3).height(56).borderRadius(2)
        .backgroundColor(toneColor(this.t(), tone))
      Stack() {
        AppIcon({ name: icon, px: 30, color: toneColor(this.t(), tone) })
      }
      .width(60).height(60)
      .borderRadius(18)
      .backgroundColor(toneBg(this.t(), tone))
      .border({ width: 0.5, color: this.t().hairline })

      Column({ space: 5 }) {
        Text(title)
          .fontSize(FS.HEAD).fontWeight(FontWeight.Bold)
          .fontColor(this.t().text1)
        Text(desc)
          .fontSize(FS.CAP).fontColor(this.t().text3)
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Row({ space: 6 }) {
          Pill({ text: tag1, tone: tone, small: true })
          Pill({ text: tag2, tone: 'plain', small: true })
        }
        .margin({ top: 4 })
      }
      .layoutWeight(1).alignItems(HorizontalAlign.Start)

      AppIcon({ name: 'chevron', px: 18, color: this.t().text3 })
    }
    .width('100%')
    .padding(SP.L)
    .backgroundColor(this.t().glassFill)
    .backgroundBlurStyle(blurStyle(GlassLevel.THIN))
    .borderRadius(20)
    .border({ width: 0.5, color: this.t().hairline })
    .shadow({ radius: 22, color: this.t().glassShadow, offsetX: 0, offsetY: 8 })
    .stateStyles({
      pressed: {
        .scale({ x: 0.98, y: 0.98 })
          .opacity(0.92)
      },
      normal: {
        .scale({ x: 1, y: 1 })
          .opacity(1)
      }
    })
    .animation({ duration: 90, curve: Curve.EaseOut })
    .onClick(() => { this.go(mode); })
  }

  /* ───────── 页脚按钮 ───────── */
  @Builder
  footBtn(icon: string, label: string, key: string) {
    Row({ space: 5 }) {
      AppIcon({ name: icon, px: 14, color: this.t().text2 })
      Text(label).fontSize(FS.MICRO).fontColor(this.t().text2).maxLines(1)
    }
    .layoutWeight(1)
    .height(44)
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.t().glassFill)
    .borderRadius(RD.CTRL)
    .border({ width: 0.5, color: this.t().hairline })
    .stateStyles({
      pressed: {
        .opacity(0.6)
      },
      normal: {
        .opacity(1)
      }
    })
    .animation({ duration: MOTION.FAST, curve: Curve.EaseOut })
    .onClick(() => { this.sheet = key; })
  }

  /* ───────── 弹层 ───────── */
  @Builder
  sheetShell(title: string) {
    Column() {
      DragHandle()

      Row() {
        Text(title).fontSize(FS.HEAD).fontWeight(FontWeight.Bold)
          .fontColor(this.t().text1)
        Blank()
        IconButton({
          icon: 'close', px: 44, iconSize: 18, variant: 'soft', tone: 'plain',
          colorOverride: this.t().text2,
          onTap: () => { this.sheet = ''; }
        })
      }
      .width('100%').margin({ bottom: SP.M })

      if (this.sheet === 'sponsor') {
        Row({ space: SP.S }) {
          this.sponsorTabBtn('支付宝', 0)
          this.sponsorTabBtn('微信', 1)
        }
        .width('100%').margin({ bottom: SP.L })

        Column({ space: SP.M }) {
          /* 真实收款码：支付宝 / 微信 Tab 切换。白底垫一层，深色模式下二维码才扫得出 */
          Column() {
            Image(this.sponsorTab === 0
              ? $r('app.media.sponsor_alipay') : $r('app.media.sponsor_wechat'))
              .width(240).height(240)
              .objectFit(ImageFit.Contain)
              .alt('赞助二维码')
          }
          .width('100%').padding(SP.M)
          /* 二维码底必须恒为白：扫码器依赖白底黑码，深色模式下也不能改成深底 */
          .backgroundColor('#FFFFFF')
          .borderRadius(RD.CARD)

          Text(this.sponsorTab === 0 ? '支付宝扫一扫 · 长按图片可保存' : '微信扫一扫 · 长按图片可保存')
            .fontSize(FS.CAP).fontColor(this.t().text2)
          Row({ space: SP.S }) {
            Pill({ text: MAIL, tone: 'brand', small: false })
            Text('复制邮箱').fontSize(FS.CAP).fontColor(this.t().brand)
              .onClick(() => { this.copy(MAIL, '已复制邮箱'); })
          }
          .margin({ top: 2 })
        }
        .width('100%').padding({ top: SP.L, bottom: SP.L })
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.t().fill)
        .borderRadius(RD.CARD)
      }

      if (this.sheet === 'feedback') {
        Text('遇到问题或者有想法，用下面任一种方式都行：')
          .fontSize(FS.CAP).fontColor(this.t().text3)
          .width('100%').margin({ bottom: SP.M })

        this.feedbackRow('QQ 群', QQ_GROUP)
        this.feedbackRow('邮箱', MAIL)

        Text('点任意一行即可复制。反馈时带上机型和版本（v1.0）会更快定位。')
          .fontSize(FS.MICRO).fontColor(this.t().text3)
          .width('100%').margin({ top: SP.M })
      }

      if (this.sheet === 'license') {
        Scroll() {
          Text('云眸 使用以下开源组件：\n\n' +
            '· AndroidX / Jetpack（Apache License 2.0）\n' +
            '· Media3 ExoPlayer（Apache License 2.0）\n' +
            '· CameraX（Apache License 2.0）\n' +
            '· WebRTC（BSD 3-Clause）\n' +
            '· mbedTLS（Apache License 2.0）\n' +
            '· OpenHarmony ArkUI / AVCodec（Apache License 2.0）\n\n' +
            '完整许可文本随安装包附于 assets/licenses 目录。')
            .fontSize(FS.CAP).fontColor(this.t().text2)
            .lineHeight(21).width('100%')
        }
        .height(240)
        .width('100%')
      }
    }
    .width('100%')
    .padding(SP.XL)
    .backgroundColor(this.t().glassFillStrong)
    .backgroundBlurStyle(blurStyle(GlassLevel.REGULAR))
    .borderRadius(RD.SHEET)
    .border({ width: 0.5, color: this.t().rimLight })
    .shadow({ radius: 28, color: this.t().glassShadow, offsetX: 0, offsetY: 12 })
  }

  @Builder
  sponsorTabBtn(label: string, idx: number) {
    Text(label)
      .fontSize(FS.CAP).fontWeight(FontWeight.Medium)
      .fontColor(this.sponsorTab === idx ? this.t().onBrand : this.t().text2)
      .layoutWeight(1).height(38)
      .textAlign(TextAlign.Center)
      .backgroundColor(this.sponsorTab === idx ? this.t().brand : this.t().fill)
      .borderRadius(RD.CHIP)
      .onClick(() => { this.sponsorTab = idx; })
  }

  @Builder
  feedbackRow(label: string, value: string) {
    Row({ space: SP.M }) {
      Column({ space: 2 }) {
        Text(label).fontSize(FS.MICRO).fontColor(this.t().text3)
        Text(value).fontSize(FS.BODY).fontColor(this.t().text1)
      }
      .layoutWeight(1).alignItems(HorizontalAlign.Start)
      Row({ space: 5 }) {
        AppIcon({ name: 'copy', px: 13, color: this.t().brand })
        Text('复制').fontSize(FS.CAP).fontColor(this.t().brand)
      }
    }
    .width('100%')
    .padding(SP.M)
    .backgroundColor(this.t().fill)
    .borderRadius(RD.CHIP)
    .margin({ bottom: SP.S })
    .onClick(() => { this.copy(value, '已复制' + label); })
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      /* 背景：竖向柔和渐变（顶冷蓝 → 中近白 → 底浅灰），
         下面再叠两团大半径柔光，给玻璃卡提供可折射的环境色。 */
      Column()
        .width('100%').height('100%')
        .linearGradient({
          angle: 165,
          colors: this.dark
            ? [[this.t().bgGradTop, 0], [this.t().bgGradMid, 0.55], [this.t().bgGradBottom, 1]]
            : [[this.t().bgGradTop, 0], [this.t().bgGradMid, 0.5], [this.t().bgGradBottom, 1]]
        })

      /* 液态玻璃需要「可折射的底色」：两团静态柔光垫在内容下方。
         半径够大 + 70vp 模糊，避免早期小圆光斑在 3x 屏露出方形接缝。 */
      /* 对角线环境光：用整屏渐变代替圆形光斑，没有可见边界，玻璃折射更自然 */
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

      /* 内容 */
      Column() {
        /* 顶部：主题切换 */
        Row() {
          Blank()
          IconButton({
            icon: this.dark ? 'sun' : 'moon', px: 44, iconSize: 20,
            variant: 'soft', tone: 'plain',
            colorOverride: this.t().text2,
            onTap: () => { ThemeStore.toggle(); }
          })
        }
        .width('100%')
        .padding({ left: SP.PAGE, right: SP.PAGE })

        Scroll() {
          Column() {
            /* 品牌区：徽标 + 眉标 + 主标题 + 一条品牌渐变短线，建立清晰视觉焦点 */
            Column({ space: SP.S }) {
              Pill({ text: 'IP CAMERA · 远程', tone: 'brand', small: true })

              Stack() {
                AppIcon({ name: 'camera', px: 38, color: this.t().onBrand })
              }
              .width(88).height(88)
              .borderRadius(26)
              .linearGradient({
                angle: 145,
                colors: [[this.t().brand, 0], [this.t().brandGradientEnd, 1]]
              })
              .border({ width: 0.5, color: this.t().rimLight })
              .shadow({ radius: 26, color: this.t().brandLine, offsetX: 0, offsetY: 10 })
              .margin({ top: SP.S })

              Text('云眸')
                .fontSize(FS.DISPLAY).fontWeight(FontWeight.Bold)
                .fontColor(this.t().text1).letterSpacing(0.4)
              Text('远程手机摄像头')
                .fontSize(FS.CAP).fontColor(this.t().text3).letterSpacing(2)

              Row()
                .width(64).height(3).borderRadius(2)
                .linearGradient({
                  angle: 0,
                  colors: [[this.t().brand, 0], [this.t().brandGradientEnd, 1]]
                })
                .margin({ top: SP.S })
            }
            .width('100%')
            .margin({ top: SP.XL, bottom: SP.XL })

            /* 选择提示 */
            Row({ space: SP.S }) {
              Row()
                .width(3).height(14).borderRadius(2)
                .backgroundColor(this.t().brand)
              Text('这次要做什么？')
                .fontSize(FS.CAP).fontWeight(FontWeight.Bold)
                .fontColor(this.t().text1).letterSpacing(0.4)
              Blank()
            }
            .width('100%').padding({ left: 2, bottom: SP.S })

            /* 两张身份卡 */
            Column({ space: SP.M }) {
              this.identityCard('server', 'camera', '当摄像头',
                '把这台手机变成摄像头，别的设备连进来', '前台推流', '多端观看',
                'success')
              this.identityCard('client', 'monitor', '看别的设备',
                '连另一台手机的摄像头，看画面还能控', '低延迟', '远程遥控',
                'brand')
            }
            .width('100%')

            /* 记住选择 */
            Column() {
              SurfaceCard({ pad: SP.L }) {
              Row({ space: SP.M }) {
                Column({ space: 2 }) {
                  Text('记住我的选择').fontSize(FS.BODY).fontColor(this.t().text1)
                  Text('下次打开直接进入上次用的界面')
                    .fontSize(FS.MICRO).fontColor(this.t().text3)
                }
                .layoutWeight(1).alignItems(HorizontalAlign.Start)

                Toggle({ type: ToggleType.Switch, isOn: this.remember })
                  .selectedColor(this.t().brand)
                  .attributeModifier(TOGGLE_GLASS)
                  .onChange((v: boolean) => {
                    this.remember = v;
                    try {
                      this.pref?.putSync('remember_mode', v);
                      this.pref?.flush();
                    } catch (e) {
                    }
                  })
              }
                .width('100%')
                .constraintSize({ minHeight: 44 })
              }
            }
            .width('100%')
            .margin({ top: SP.S })

            /* 页脚三按钮 */
            Row({ space: SP.S }) {
              this.footBtn('bolt', '赞助作者', 'sponsor')
              this.footBtn('info', '意见反馈', 'feedback')
              this.footBtn('list', '开源许可', 'license')
            }
            .width('100%')
            .margin({ top: SP.XL })

            /* 版权 */
            Column({ space: 4 }) {
              Text('© 2026 Wyf841015')
                .fontSize(FS.MICRO).fontColor(this.t().text3)
              Text('云眸 v1.0 · 仅供个人使用')
                .fontSize(FS.MICRO).fontColor(this.t().text3)
            }
            .width('100%').margin({ top: SP.XXL, bottom: SP.XXL })
          }
          .width('100%')
          .padding({ left: SP.PAGE, right: SP.PAGE, bottom: this.bottomInset })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
      }
      .width('100%').height('100%')
      .padding({ top: this.topInset + SP.S })

      /* 弹层 */
      if (this.sheet.length > 0) {
        Column() {
          Column() {
            this.sheetShell(this.sheet === 'sponsor' ? '赞助作者'
              : (this.sheet === 'feedback' ? '意见反馈' : '开源许可'))
          }
          .width('calc(100% - 32vp)')
          .margin({ bottom: this.bottomInset + SP.L })
        }
        .width('100%').height('100%')
        .justifyContent(FlexAlign.End)
        .backgroundColor(this.t().scrim)
        .transition(TransitionEffect.OPACITY.combine(
          TransitionEffect.translate({ y: 120 })).animation({ duration: 220, curve: Curve.FastOutSlowIn }))
        .onClick(() => { this.sheet = ''; })
      }
    }
    .width('100%').height('100%')
    .backgroundColor(this.t().bg)
  }
}
