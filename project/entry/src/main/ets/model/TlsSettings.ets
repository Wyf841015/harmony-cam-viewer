/**
 * TLS 信任策略统一入口。
 * 在 Ability 启动时加载内置公共根 CA 与用户导入的 CA / pin / 不安全开关，
 * 同步到 native mbedTLS 与 ArkTS HTTP 两条栈，避免二者信任策略不一致。
 */
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ClientStore } from './ClientStore';
import { NativePlayerApi } from './NativePlayer';
import { CamApi } from './CamApi';

const TAG: string = 'TlsSettings';

export class TlsSettings {
  private static initialized: boolean = false;

  static async init(context: common.Context): Promise<void> {
    if (TlsSettings.initialized) { return; }
    TlsSettings.initialized = true;
    /* 必须在任何 native TLS 连接之前注入内置公共根 CA */
    NativePlayerApi.initTlsTrust(context);
    try {
      const st = ClientStore.getInstance();
      await st.init(context);
      const caPem: string = await st.getTlsCaPem();
      const pin: string = await st.getTlsCertPin();
      const allow: boolean = await st.getTlsAllowSelfSigned();
      TlsSettings.apply(caPem, pin, allow);
    } catch (e) {
      hilog.error(0x0000, TAG, 'load TLS preferences failed: %{public}s', (e as Error).message);
    }
  }

  /** 将当前 TLS 设置同时应用到 native 与 ArkTS HTTP */
  static apply(caPem: string, pin: string, allowSelfSigned: boolean): void {
    NativePlayerApi.setTlsUserCaPem(caPem);
    NativePlayerApi.setTlsCertPin(pin);
    NativePlayerApi.setTlsAllowSelfSigned(allowSelfSigned);
    CamApi.customCaPem = caPem;
  }
}
