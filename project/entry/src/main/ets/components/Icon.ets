/**
 * 图标组件：与安卓端**同一个字体文件**（Material Icons, Apache-2.0）。
 *
 * 为什么改字体方案：
 * 1. 之前用 ArkUI 的 Path 手绘 24×24 路径，Path 的命令按 px 解释、组件尺寸按 vp，
 *    在 3 倍密度屏上会被缩成一个点；改成 Shape+viewPort 后又导致页面白屏。
 * 2. 字体方案与设备密度无关，字形由 ttf 决定，安卓端/网页端/鸿蒙端三处完全一致。
 * 3. 颜色跟随 fontColor，深浅主题切换即时生效。
 *
 * 码位取自 MaterialIcons-Regular.codepoints，与安卓 IconFont 使用的 PUA 段一致。
 */
import { font, UIContext } from '@kit.ArkUI';
import { themeOf } from '../common/Theme';

export const ICON_FAMILY: string = 'material-icons';

let registered: boolean = false;

/**
 * 注册图标字体；幂等。
 * 必须传页面的 UIContext：全局 font.registerFont 在 UIAbility.onCreate 阶段
 * 注册的字体不会进入页面渲染引擎，图标会整页空白。
 */
export function registerIconFont(ctx?: UIContext): void {
  if (registered) { return; }
  try {
    const opt: font.FontOptions = {
      familyName: ICON_FAMILY,
      familySrc: $rawfile('material_icons.ttf')
    };
    if (ctx !== undefined) {
      ctx.getFont().registerFont(opt);
    } else {
      font.registerFont(opt);
    }
    registered = true;
  } catch (e) {
    // 注册失败时回退到系统字体，图标显示为空白，但不影响其它功能
  }
}

const GLYPHS: Map<string, number> = new Map<string, number>();

function def(name: string, cp: number): void {
  GLYPHS.set(name, cp);
}

/* ── 身份与导航 ── */
def('camera', 0xe412);      // photo_camera
def('monitor', 0xe333);     // tv
def('back', 0xe5c4);        // arrow_back
def('chevron', 0xe5cc);     // chevron_right
def('switch', 0xe8d4);      // swap_horiz
def('close', 0xe5cd);       // close
def('check', 0xe5ca);       // check
def('plus', 0xe145);        // add
def('menu', 0xe5d2);        // menu
def('more', 0xe5d3);        // more_horiz
def('person', 0xe7fd);      // person
def('server', 0xe875);      // dns
def('shield', 0xe32a);      // security
def('wifi', 0xe63e);        // wifi
def('gear', 0xe8b8);        // settings
def('list', 0xe896);        // list
def('clock', 0xe8b5);       // schedule
def('info', 0xe88e);        // info

/* ── 播放控制 ── */
def('play', 0xe037);        // play_arrow
def('pause', 0xe034);       // pause
def('stop', 0xe047);        // stop
def('record', 0xe061);      // fiber_manual_record
def('snapshot', 0xe412);    // photo_camera
def('reload', 0xe5d5);      // refresh
def('expand', 0xe5d0);      // fullscreen
def('collapse', 0xe5d1);    // fullscreen_exit
def('sync', 0xe627);        // sync

/* ── 画面参数 ── */
def('image', 0xe3f4);       // image
def('copy', 0xe14d);        // content_copy
def('tune', 0xe429);        // tune
def('timer', 0xe425);       // timer
def('compress', 0xe94d);    // compress
def('thermostat', 0xf076);  // thermostat
def('flip', 0xe3e8);        // flip
def('search', 0xe8b6);      // search
def('visibility', 0xe8f4);  // visibility
def('visibility_off', 0xe8f5);

/* ── 声音与服务 ── */
def('mic', 0xe029);         // mic
def('mic_off', 0xe02b);
def('volume', 0xe050);      // volume_up
def('volume_off', 0xe04f);
def('videocam', 0xe04b);    // videocam
def('public', 0xe80b);      // public
def('lock', 0xe897);        // lock
def('logout', 0xe9ba);      // logout
def('key', 0xe0da);         // vpn_key
def('network', 0xe640);     // network_check
def('flash', 0xf00b);       // flashlight_on
def('bolt', 0xea0b);        // bolt
def('rocket', 0xeb9b);      // rocket_launch
def('auto', 0xe65f);        // auto_awesome
def('shuffle', 0xe043);     // shuffle
def('warning', 0xe002);     // warning
def('bedtime', 0xef44);     // bedtime
def('delete', 0xe872);      // delete

/* ── 主题 ── */
def('sun', 0xe518);         // light_mode
def('moon', 0xe51c);        // dark_mode

/* ── 兜底 ── */
def('dot', 0xe061);
def('circle', 0xe836);      // radio_button_unchecked

/** 取图标字形（返回单字符，交给图标字体渲染） */
export function iconGlyph(name: string): string {
  const cp: number = GLYPHS.get(name) ?? 0xe836;
  return String.fromCharCode(cp);
}

@Component
export struct AppIcon {
  @Prop name: string = 'dot';
  @Prop px: number = 22;
  /** 图标色；留空则跟随主题正文色（避免深色模式下漏传 color 变成隐形黑图标） */
  @Prop color: string = '';
  /** 兼容旧调用点，字体方案下不再使用（字形粗细由字体决定） */
  @Prop weight: number = 1.7;
  @StorageProp('dark') dark: boolean = false;

  aboutToAppear(): void {
    // 用当前页面的 UIContext 注册，确保文字引擎能拿到这个字体
    registerIconFont(this.getUIContext());
  }

  build() {
    Text(iconGlyph(this.name))
      .fontFamily(ICON_FAMILY)
      .fontSize(this.px)
      .fontColor(this.color.length > 0 ? this.color : themeOf(this.dark).text1)
      .textAlign(TextAlign.Center)
      .width(this.px)
      .height(this.px)
  }
}
