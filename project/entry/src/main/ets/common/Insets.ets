/**
 * 窗口避让区（状态栏 / 导航条）读取工具。
 *
 * 页面用 setWindowLayoutFullScreen(true) 铺满全屏后，内容会顶到状态栏下面，
 * 各页面必须自己按真实避让高度留白。getWindowAvoidArea 返回的是 px，
 * 而 ArkUI 的尺寸默认单位是 vp，所以这里统一换成 vp 再交给页面使用。
 */
import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';

export interface Insets {
  top: number;    // 状态栏高度（vp）
  bottom: number; // 底部导航条高度（vp）
}

export const ZERO_INSETS: Insets = { top: 0, bottom: 0 };

/** 读取当前窗口的避让区；失败时返回 0，页面按 0 处理不会崩，只是可能贴边 */
export function readInsets(win: window.Window): Insets {
  const out: Insets = { top: 0, bottom: 0 };
  try {
    // px2vp 全局函数自 API 18 起废弃；用当前窗口关联的 UIContext.px2vp（API 12+）
    const ui = win.getUIContext();
    const sys: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
    if (sys.visible) { out.top = ui.px2vp(sys.topRect.height); }
    const nav: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
    if (nav.visible) { out.bottom = ui.px2vp(nav.bottomRect.height); }
  } catch (e) {
    // 读不到就用 0，不阻塞渲染
  }
  return out;
}

/** 取当前页面所在窗口（拿不到返回 null） */
export async function currentWindow(ctx: common.UIAbilityContext): Promise<window.Window | null> {
  try {
    const win: window.Window = await window.getLastWindow(ctx);
    return win;
  } catch (e) {
    return null;
  }
}
