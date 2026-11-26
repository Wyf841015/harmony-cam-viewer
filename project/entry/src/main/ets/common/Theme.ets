/**
 * HarmonyOS 7 设计 token（对齐 HarmonyOS Design 视觉规范）。
 *
 * 规范落地要点：
 * - 栅格：8vp 基线，间距只用 4/8/12/16/24/32，页面左右边距 16vp
 * - 字阶：32 / 24 / 20 / 16 / 14 / 12，正文 16fp，说明 14fp，标注 12fp
 * - 文本层级：一级 90% / 二级 60% / 三级 40% 透明度，不写死灰阶
 * - 圆角：8（小控件）/ 12（按钮输入）/ 16（卡片）/ 24（弹层）/ 999（胶囊）
 * - 色彩：品牌蓝 #0A59F7 只用于主操作与选中态；成功/警示/危险各自「实色 + 淡底」
 * - 深色：页面底纯黑 #000000（OLED 省电、符合深色规范），卡片抬到 #1C1C1E
 * - 材质：液态玻璃靠「半透明填充 + 细高光描边 + 柔和投影」，API26 系统控件再叠系统材质；
 *   层级靠明度差，不在同一子树堆多层模糊（功耗）
 * - 触控：热区不小于 44vp（规范下限 40vp，推荐 46vp）
 */
import { preferences } from '@kit.ArkData';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';

export interface AppTheme {
  dark: boolean;
  /** 页面底色 */
  bg: string;
  /** 底色上的次级区块 */
  bgSoft: string;
  /** 卡片 / 面板 */
  card: string;
  /** 卡内次级填充（输入框、胶囊底） */
  fill: string;
  border: string;
  divider: string;
  /** 极细描边（玻璃层、分段控件外框） */
  hairline: string;
  text1: string;
  text2: string;
  text3: string;
  /** 禁用态文字/图形（原 text3 的 40% 语义独立出来） */
  disabled: string;
  brand: string;
  brandSoft: string;
  brandLine: string;
  /** 品牌渐变第二色标 */
  brandGradientEnd: string;
  /** 实心品牌底上的文字色（浅色=白，深色=近黑：#4D8DFF 配白字只有 3.25:1） */
  onBrand: string;
  success: string;
  successSoft: string;
  /** 语义色作文字用的专用阶（浅色下实色对比度不足，必须换这一档） */
  successText: string;
  warn: string;
  warnSoft: string;
  warnText: string;
  danger: string;
  dangerSoft: string;
  dangerText: string;
  /** 实心危险底上的文字色（同 onBrand 的道理） */
  onDanger: string;
  /** 播放页遮罩与玻璃条 */
  scrim: string;
  glass: string;
  glassStrong: string;
  /** 液态玻璃：卡片半透明填充（薄 / 厚两档），与背景模糊叠加出通透层次 */
  glassFill: string;
  glassFillStrong: string;
  /** 玻璃上沿镜面高光（0.5vp 细线渐变用） */
  rimLight: string;
  /** 背景环境光斑：品牌蓝与冷青，只在页面底层出现，不参与控件填充 */
  glowBrand: string;
  glowCool: string;
  /** 玻璃层阴影：比普通卡片更柔、更沉，避免玻璃看起来像贴纸 */
  glassShadow: string;
  /** 分段控件底槽 */
  fillChip: string;
  /** 阴影颜色 */
  shadow: string;
  /** 滑块轨道等次级填充色 */
  track: string;
  /** 画面区底色 */
  stage: string;
  /** 页面背景渐变三档（顶 / 中 / 底） */
  bgGradTop: string;
  bgGradMid: string;
  bgGradBottom: string;
}

export const LIGHT_THEME: AppTheme = {
  dark: false,
  bg: '#F1F3F5',
  bgSoft: '#E9ECF0',
  card: '#FFFFFF',
  fill: '#F2F4F7',
  border: 'rgba(0,0,0,0.06)',
  divider: 'rgba(0,0,0,0.05)',
  hairline: 'rgba(0,0,0,0.08)',
  text1: '#E5000000',
  text2: '#99000000',
  /* 说明文字必须达4.5:1：40% 透明度只有 2.8:1，批量用在 12~14fp 说明文字上
     全部不达标。原 40% 的语义已独立成 disabled token。 */
  text3: 'rgba(0,0,0,0.62)',
  disabled: 'rgba(0,0,0,0.40)',
  brand: '#0A59F7',
  brandSoft: 'rgba(10,89,247,0.08)',
  brandLine: 'rgba(10,89,247,0.24)',
  brandGradientEnd: '#3B7BFF',
  onBrand: '#FFFFFF',
  /* 浅色下语义色实色作文字只有 2.4~2.5:1，图形也过不了 3:1，
     必须换成更深的文字专用阶。 */
  success: '#1B7A3D',
  successSoft: 'rgba(27,122,61,0.10)',
  successText: '#1B7A3D',
  warn: '#9A5B00',
  warnSoft: 'rgba(154,91,0,0.10)',
  warnText: '#9A5B00',
  danger: '#D32D25',
  dangerSoft: 'rgba(211,45,37,0.06)',
  dangerText: '#D32D25',
  onDanger: '#FFFFFF',
  scrim: 'rgba(0,0,0,0.40)',
  glass: 'rgba(255,255,255,0.72)',
  glassStrong: 'rgba(255,255,255,0.92)',
  glassFill: 'rgba(255,255,255,0.74)',
  glassFillStrong: 'rgba(255,255,255,0.92)',
  rimLight: 'rgba(255,255,255,0.98)',
  glowBrand: 'rgba(10,89,247,0.18)',
  glowCool: 'rgba(64,186,255,0.16)',
  glassShadow: 'rgba(24,48,96,0.18)',
  fillChip: 'rgba(0,0,0,0.04)',
  shadow: 'rgba(0,0,0,0.08)',
  track: 'rgba(0,0,0,0.10)',
  stage: '#000000',
  /* 页面背景渐变：浅色以冷调蓝白为顶、近白为底，给玻璃层留出可折射的底色；
     深色以纯黑为中段（OLED），顶微蓝、底微灰。 */
  bgGradTop: '#DCE9FF',
  bgGradMid: '#F1F5FC',
  bgGradBottom: '#FAFBFF'
};

export const DARK_THEME: AppTheme = {
  dark: true,
  bg: '#000000',
  bgSoft: '#0D0D0F',
  card: '#1C1C1E',
  fill: '#2A2A2C',
  border: 'rgba(255,255,255,0.08)',
  divider: 'rgba(255,255,255,0.06)',
  hairline: 'rgba(255,255,255,0.10)',
  text1: '#E5FFFFFF',
  text2: '#99FFFFFF',
  /* 深色下 40% 只有 3.66:1，同样达不到 4.5:1，说明文字统一提到 62% */
  text3: 'rgba(255,255,255,0.62)',
  disabled: 'rgba(255,255,255,0.40)',
  brand: '#4D8DFF',
  brandSoft: 'rgba(77,141,255,0.14)',
  brandLine: 'rgba(77,141,255,0.32)',
  brandGradientEnd: '#4D8DFF',
  /* 深色品牌蓝本身很亮，配白字只有 3.25:1（正文要 4.5:1），改配近黑 */
  onBrand: '#0A0A0A',
  success: '#5FD75F',
  successSoft: 'rgba(95,215,95,0.14)',
  successText: '#6FE08A',
  warn: '#FFA033',
  warnSoft: 'rgba(255,160,51,0.14)',
  warnText: '#FFB84D',
  danger: '#FF5C5C',
  dangerSoft: 'rgba(255,92,92,0.14)',
  dangerText: '#FF7A6B',
  /* 深色危险红 #FF5C5C 配白字只有 3.03:1，改配近黑 */
  onDanger: '#0A0A0A',
  scrim: 'rgba(0,0,0,0.62)',
  glass: 'rgba(28,28,30,0.72)',
  glassStrong: 'rgba(28,28,30,0.92)',
  glassFill: 'rgba(38,43,56,0.70)',
  glassFillStrong: 'rgba(30,34,45,0.92)',
  rimLight: 'rgba(255,255,255,0.32)',
  glowBrand: 'rgba(77,141,255,0.24)',
  glowCool: 'rgba(80,190,220,0.15)',
  glassShadow: 'rgba(0,0,0,0.66)',
  fillChip: 'rgba(255,255,255,0.06)',
  shadow: 'rgba(0,0,0,0.50)',
  track: 'rgba(255,255,255,0.14)',
  stage: '#000000',
  bgGradTop: '#111C33',
  bgGradMid: '#04060C',
  bgGradBottom: '#0B1120'
};

/**
 * on-image 叠加层色板（画在视频画面上的 UI）。
 *
 * 这类 UI 不跟随深浅色模式：视频画面的亮度不可控，只有恒定暗底 +
 * 恒定文字色才能保证在任何画面上都清晰可读。因此这里是独立常量，
 * 而不是 AppTheme 的字段 —— 它天然与主题无关。
 */
export interface OnImagePalette {
  /** 玻璃条/胶囊底 */
  chipBg: string;
  /** 描边 */
  hairline: string;
  /** 主文字 */
  text: string;
  /** 次文字 */
  text2: string;
  /** 按钮标签 */
  text3: string;
  /** 三级说明文字（黑底上 ≈4.5:1，够小字用） */
  text4: string;
  /** 顶部遮罩 */
  scrimTop: string;
  /** 画面上的胶囊/角标遮罩 */
  scrim: string;
  /** 画面上的轻遮罩（小图标按钮、角标底） */
  scrimSoft: string;
  /** 状态点·正常 */
  success: string;
  /** 状态点·连接中 */
  warn: string;
  /** 状态点·断线 */
  danger: string;
  /** 暗底上的危险按钮/图标 */
  dangerSoft: string;
  /** 危险态淡底（录像中） */
  dangerSoftBg: string;
  /** 危险态描边 */
  dangerLine: string;
  /** 暗底上的品牌激活态（前景用） */
  brand: string;
  /** 品牌实底按钮（配白字用：#0A59F7 + 白字 = 5.6:1，#7FB2FF 只有 2.2:1） */
  brandSolid: string;
  /** 品牌激活态淡底 */
  brandBg: string;
  /** 错误面板底 */
  errPanelBg: string;
}

export const ON_IMAGE: OnImagePalette = {
  /** 玻璃条/胶囊底 */
  chipBg: 'rgba(18,22,30,0.48)',
  /** 描边：玻璃上沿高光要看得见，提到 18% */
  hairline: 'rgba(255,255,255,0.18)',
  /** 主文字 */
  text: '#FFFFFF',
  /** 次文字 */
  text2: 'rgba(255,255,255,0.62)',
  /** 按钮标签 */
  text3: 'rgba(255,255,255,0.78)',
  /** 三级说明文字（黑底上 ≈4.5:1，够小字用） */
  text4: 'rgba(255,255,255,0.55)',
  /** 顶部遮罩 */
  scrimTop: 'rgba(0,0,0,0.72)',
  /** 画面上的胶囊/角标遮罩 */
  scrim: 'rgba(0,0,0,0.55)',
  /** 画面上的轻遮罩（小图标按钮、角标底） */
  scrimSoft: 'rgba(0,0,0,0.45)',
  /** 状态点·正常 */
  success: '#3FD08A',
  /** 状态点·连接中 */
  warn: '#F0A93B',
  /** 状态点·断线 */
  danger: '#FF6B52',
  /** 暗底上的危险按钮/图标 */
  dangerSoft: '#FF8B75',
  /** 危险态淡底（录像中） */
  dangerSoftBg: 'rgba(255,107,82,0.16)',
  /** 危险态描边 */
  dangerLine: 'rgba(255,107,82,0.45)',
  /** 暗底上的品牌激活态（前景用） */
  brand: '#7FB2FF',
  /** 品牌实底按钮（配白字用：#0A59F7 + 白字 = 5.6:1，#7FB2FF 只有 2.2:1） */
  brandSolid: '#0A59F7',
  /** 品牌激活态淡底 */
  brandBg: 'rgba(77,141,255,0.18)',
  /** 错误面板底 */
  errPanelBg: 'rgba(30,18,16,0.92)'
};

/** 间距（8vp 基线网格） */
export class SP {
  static readonly XS: number = 4;
  static readonly S: number = 8;
  static readonly M: number = 12;
  static readonly L: number = 16;
  static readonly XL: number = 24;
  static readonly XXL: number = 32;
  /** 页面左右安全边距 */
  static readonly PAGE: number = 16;
}

/** 圆角（鸿蒙三档 + 胶囊） */
export class RD {
  /** 小控件 / 标签 / 输入框内芯 */
  static readonly CHIP: number = 8;
  /** 按钮 / 输入框 */
  static readonly CTRL: number = 12;
  /** 图标底板 */
  static readonly TILE: number = 16;
  /** 卡片 */
  static readonly CARD: number = 16;
  /** 浮层 / 半模态 */
  static readonly SHEET: number = 24;
  /** 胶囊 */
  static readonly FULL: number = 999;
}

/** 字阶（fp） */
export class FS {
  /** 大标题 / 品牌名 */
  static readonly DISPLAY: number = 32;
  /** 页面标题 */
  static readonly TITLE: number = 24;
  /** 卡片标题 / 弹层标题 */
  static readonly HEAD: number = 20;
  /** 正文 / 列表标题 / 按钮 */
  static readonly BODY: number = 16;
  /** 说明 / 次要信息 */
  static readonly CAP: number = 14;
  /** 标注 / 角标 */
  static readonly MICRO: number = 12;
}

/** 动效（毫秒） */
export class MOTION {
  static readonly FAST: number = 150;
  static readonly BASE: number = 240;
  static readonly SLOW: number = 320;
}

/** 触控热区下限（规范 40vp，鸿蒙推荐 46vp，这里取 44 兼顾密度） */
export const TAP_MIN: number = 44;

export function themeOf(dark: boolean): AppTheme {
  return dark ? DARK_THEME : LIGHT_THEME;
}

/** 主题状态：AppStorage 驱动界面刷新，Preferences 负责持久化 */
export class ThemeStore {
  static readonly KEY: string = 'dark';
  private static pref: preferences.Preferences | null = null;
  private static win: window.Window | null = null;
  private static appCtx: common.ApplicationContext | null = null;

  static init(ctx: common.UIAbilityContext): void {
    try {
      ThemeStore.appCtx = ctx.getApplicationContext();
    } catch (e) {}
    try {
      ThemeStore.pref = preferences.getPreferencesSync(ctx, { name: 'camstream' });
      const v: boolean = ThemeStore.pref.getSync(ThemeStore.KEY, false) as boolean;
      AppStorage.setOrCreate(ThemeStore.KEY, v);
      ThemeStore.applyColorMode(v);
    } catch (e) {
      AppStorage.setOrCreate(ThemeStore.KEY, false);
    }
  }

  /**
   * 同步应用级深浅色。
   * 系统栏图标明暗跟随「应用色彩模式」，只改自绘主题不改这个的话，
   * 浅色页面会配上白色状态栏图标，等于看不见。
   */
  private static applyColorMode(dark: boolean): void {
    const ctx: common.ApplicationContext | null = ThemeStore.appCtx;
    if (ctx === null) { return; }
    try {
      ctx.setColorMode(dark
        ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
        : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
    } catch (e) {
      // 设置失败时退回系统模式
    }
  }

  static isDark(): boolean {
    const v: boolean | undefined = AppStorage.get<boolean>(ThemeStore.KEY);
    return v === true;
  }

  /**
   * 绑定当前窗口：用于同步状态栏图标明暗。
   * 沉浸式下应用主题与系统深色模式未必一致，不主动设置会出现
   * 「浅色页面 + 白色状态栏图标」看不见的情况。
   */
  static attachWindow(win: window.Window): void {
    ThemeStore.win = win;
    ThemeStore.applyBar(ThemeStore.isDark());
  }

  /**
   * 按当前主题重新套一遍系统栏。
   * 播放页为了沉浸会把系统栏改成「透明 + 白色图标」，返回列表页时必须重新套，
   * 否则浅色页面上会残留白色图标（几乎看不清）。
   * 页面栈里的实例返回时只触发 onPageShow、不走 aboutToAppear，
   * 所以各页要在 onPageShow 里调用本方法。
   */
  static syncBar(): void {
    ThemeStore.applyBar(ThemeStore.isDark());
  }

  private static applyBar(dark: boolean): void {
    const w: window.Window | null = ThemeStore.win;
    if (w === null) { return; }
    try {
      w.setWindowSystemBarProperties({
        statusBarContentColor: dark ? '#FFFFFFFF' : '#FF000000',
        navigationBarContentColor: dark ? '#FFFFFFFF' : '#FF000000'
      }).then(() => {
        /* 设置系统栏属性会把窗口踢出「布局全屏」，必须补回来，否则页面顶部会多出一条状态栏色带 */
        w.setWindowLayoutFullScreen(true).catch(() => {});
      }).catch((e: Object) => {
        hilog.warn(0x0000, 'ThemeStore', 'bar failed: %{public}s', JSON.stringify(e));
      });
    } catch (e) {
    }
  }

  static setDark(on: boolean): void {
    AppStorage.setOrCreate(ThemeStore.KEY, on);
    ThemeStore.applyColorMode(on);
    ThemeStore.applyBar(on);
    try {
      ThemeStore.pref?.putSync(ThemeStore.KEY, on);
      ThemeStore.pref?.flush();
    } catch (e) {
      // 持久化失败不影响当前会话
    }
  }

  static toggle(): void {
    ThemeStore.setDark(!ThemeStore.isDark());
  }
}
