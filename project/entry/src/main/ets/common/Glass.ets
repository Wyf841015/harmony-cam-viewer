/**
 * HarmonyOS 7 / API26 液态玻璃材质入口。
 *
 * 两条路径：
 * 1. 系统控件（Toggle / Slider / Select / 菜单 / Toast）：module.json5 已开启
 *    ohos.arkui.UIMaterial.state = enable，这里再按组件语义挂 ImmersiveMaterial。
 * 2. 自绘容器（卡片 / 浮层 / 控制条）：systemMaterial 在内容区不生效，
 *    统一用半透明填充 + backgroundBlurStyle + 高光描边模拟折射层次。
 *
 * compatibleSdkVersion 仍是 5.0.0(12)：所有 API26 调用都必须先过 sdkApiVersion 守卫，
 * 低版本返回 undefined 让组件退回原来的纯色/模糊方案，不能 crashed。
 */
import { uiMaterial } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

/** 材质厚度档位，与 uiMaterial.ImmersiveStyle 的数值一一对应 */
export class GlassLevel {
  static readonly ULTRA_THIN: number = 0;
  static readonly THIN: number = 1;
  static readonly REGULAR: number = 2;
  static readonly THICK: number = 3;
  static readonly ULTRA_THICK: number = 4;
}

let probed: boolean = false;
let supported: boolean = false;
const cache: Map<number, uiMaterial.Material> = new Map<number, uiMaterial.Material>();

/** 当前设备是否真正支持沉浸光感（API26 + 算力档允许） */
export function immersiveSupported(): boolean {
  if (deviceInfo.sdkApiVersion < 26) { return false; }
  if (!probed) {
    probed = true;
    try {
      supported = uiMaterial.isImmersiveMaterialSupported();
    } catch (e) {
      hilog.warn(0x0000, 'Glass', 'probe failed: %{public}s', JSON.stringify(e));
      supported = false;
    }
  }
  return supported;
}

/**
 * 给系统控件用的材质对象。材质对象只创建一次复用，
 * build 里反复 new 会触发系统重算模糊。
 */
export function systemMaterial(level: number): uiMaterial.Material | undefined {
  if (!immersiveSupported()) { return undefined; }
  const hit: uiMaterial.Material | undefined = cache.get(level);
  if (hit !== undefined) { return hit; }
  /* 双层守卫：外层 sdkApiVersion 保 API12 设备运行时安全（apiAvailable 自身也是 API26），
     内层字面量 apiAvailable 让编译器认可版本隔离，消除兼容告警。 */
  if (deviceInfo.sdkApiVersion >= 26) {
    if (deviceInfo.apiAvailable('26.0.0')) {
      let style: uiMaterial.ImmersiveStyle = uiMaterial.ImmersiveStyle.REGULAR;
      if (level === GlassLevel.ULTRA_THIN) {
        style = uiMaterial.ImmersiveStyle.ULTRA_THIN;
      } else if (level === GlassLevel.THIN) {
        style = uiMaterial.ImmersiveStyle.THIN;
      } else if (level === GlassLevel.THICK) {
        style = uiMaterial.ImmersiveStyle.THICK;
      } else if (level === GlassLevel.ULTRA_THICK) {
        style = uiMaterial.ImmersiveStyle.ULTRA_THICK;
      }
      try {
        const m: uiMaterial.Material = new uiMaterial.ImmersiveMaterial({
          style: style,
          materialColor: Color.Transparent,
          colorInvert: false,
          /* 阴影交给组件自己的 .shadow()，避免与玻璃高光描边叠成两层重投影 */
          applyShadow: false,
          interactive: false
        });
        cache.set(level, m);
        return m;
      } catch (e) {
        hilog.warn(0x0000, 'Glass', 'material failed: %{public}s', JSON.stringify(e));
        return undefined;
      }
    }
  }
  return undefined;
}

/**
 * 组件属性类新 API 不能挂在组件链上：API12 设备构建组件时会找不到方法而崩溃。
 * 收敛到 AttributeModifier 里，让调用发生在守卫作用域内。
 */
class ToggleGlassModifier implements AttributeModifier<ToggleAttribute> {
  applyNormalAttribute(instance: ToggleAttribute): void {
    if (deviceInfo.sdkApiVersion >= 26) {
      if (deviceInfo.apiAvailable('26.0.0')) {
        instance.systemMaterial(systemMaterial(GlassLevel.THIN));
      }
    }
  }
}

class SliderGlassModifier implements AttributeModifier<SliderAttribute> {
  applyNormalAttribute(instance: SliderAttribute): void {
    if (deviceInfo.sdkApiVersion >= 26) {
      if (deviceInfo.apiAvailable('26.0.0')) {
        instance.systemMaterial(systemMaterial(GlassLevel.ULTRA_THIN));
      }
    }
  }
}

/** 系统开关 / 滑杆的 API26 沉浸光感入口，调用方只需 .attributeModifier(...) */
export const TOGGLE_GLASS: AttributeModifier<ToggleAttribute> = new ToggleGlassModifier();
export const SLIDER_GLASS: AttributeModifier<SliderAttribute> = new SliderGlassModifier();

/** 自绘玻璃层的模糊档位：面积越小材质越薄，避免小 chip 糊成一团 */
export function blurStyle(level: number): BlurStyle {
  if (level >= GlassLevel.ULTRA_THICK) { return BlurStyle.Thick; }
  if (level >= GlassLevel.THICK) { return BlurStyle.Thick; }
  if (level >= GlassLevel.REGULAR) { return BlurStyle.Regular; }
  return BlurStyle.Thin;
}
