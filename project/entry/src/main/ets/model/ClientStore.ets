/**
 * 观看端本地偏好（轻量单例）。
 * 只保存：上次地址 / 是否记住 / 记住的密码 / 主题。
 * 密码只是「记住我」场景的便利存储；最近设备列表的密码另有 AES-GCM 加密（见 DeviceStore）。
 */
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { PrefKey } from '../common/Constants';

/** 一条最近连接：只记地址和协议，不记密码（密码在 DeviceStore 里） */
export interface RecentEntry {
  host: string;
  proto: string;
  name: string;
  lastUsed: number;
}

export class ClientStore {
  private static instance: ClientStore | null = null;
  private prefs: preferences.Preferences | null = null;

  static getInstance(): ClientStore {
    if (ClientStore.instance === null) {
      ClientStore.instance = new ClientStore();
    }
    return ClientStore.instance;
  }

  async init(context: common.BaseContext): Promise<void> {
    if (this.prefs !== null) { return; }
    this.prefs = await preferences.getPreferences(context, { name: PrefKey.PREF });
  }

  private async get(key: string, def: string): Promise<string> {
    if (this.prefs === null) { return def; }
    try {
      return await this.prefs.get(key, def) as string;
    } catch (e) {
      return def;
    }
  }

  private async put(key: string, value: string): Promise<void> {
    if (this.prefs === null) { return; }
    await this.prefs.put(key, value);
    await this.prefs.flush();
  }

  async getLastHost(): Promise<string> { return this.get(PrefKey.LAST_HOST, ''); }
  async setLastHost(v: string): Promise<void> { await this.put(PrefKey.LAST_HOST, v); }
  async getLastPwd(): Promise<string> { return this.get(PrefKey.LAST_PWD, ''); }
  async setLastPwd(v: string): Promise<void> { await this.put(PrefKey.LAST_PWD, v); }
  async getRemember(): Promise<boolean> {
    return (await this.get(PrefKey.REMEMBER, '0')) === '1';
  }
  async setRemember(v: boolean): Promise<void> { await this.put(PrefKey.REMEMBER, v ? '1' : '0'); }
  async getDark(): Promise<boolean> { return (await this.get(PrefKey.DARK, '0')) === '1'; }
  async setDark(v: boolean): Promise<void> { await this.put(PrefKey.DARK, v ? '1' : '0'); }
  async getProtocol(): Promise<string> { return this.get(PrefKey.PROTOCOL, 'auto'); }
  async setProtocol(v: string): Promise<void> { await this.put(PrefKey.PROTOCOL, v); }

  /* TLS 信任锚设置。CA PEM 与 pin 是公开信任信息，可与其它偏好一起存放；
     不存密码，也不存任何私钥。 */
  async getTlsCaPem(): Promise<string> { return this.get(PrefKey.TLS_CA_PEM, ''); }
  async setTlsCaPem(v: string): Promise<void> { await this.put(PrefKey.TLS_CA_PEM, v); }
  async getTlsCertPin(): Promise<string> { return this.get(PrefKey.TLS_CERT_PIN, ''); }
  async setTlsCertPin(v: string): Promise<void> { await this.put(PrefKey.TLS_CERT_PIN, v); }
  async getTlsAllowSelfSigned(): Promise<boolean> {
    return (await this.get(PrefKey.TLS_ALLOW_SELF_SIGNED, '0')) === '1';
  }
  async setTlsAllowSelfSigned(v: boolean): Promise<void> {
    await this.put(PrefKey.TLS_ALLOW_SELF_SIGNED, v ? '1' : '0');
  }

  /**
   * 最近连接：按地址去重，新的排前面，最多 8 条。
   * 只存 host/proto/name，绝不写密码；密码仍在 DeviceStore 的加密记录里，
   * 点最近连接时凭 host 回查 DeviceStore 拿密码。
   */
  async getRecent(): Promise<RecentEntry[]> {
    const raw: string = await this.get(PrefKey.RECENT, '[]');
    try {
      const arr: RecentEntry[] = JSON.parse(raw) as RecentEntry[];
      if (!Array.isArray(arr)) { return []; }
      const out: RecentEntry[] = [];
      for (const o of arr) {
        if (o !== null && typeof o.host === 'string' && o.host.length > 0) {
          out.push({
            host: o.host,
            proto: typeof o.proto === 'string' ? o.proto : 'auto',
            name: typeof o.name === 'string' ? o.name : '',
            lastUsed: typeof o.lastUsed === 'number' ? o.lastUsed : 0
          });
        }
      }
      return out;
    } catch (e) {
      return [];
    }
  }

  async addRecent(host: string, proto: string, name: string): Promise<void> {
    const list: RecentEntry[] = await this.getRecent();
    const kept: RecentEntry[] = [];
    for (const r of list) {
      if (r.host !== host) { kept.push(r); }
    }
    kept.unshift({ host: host, proto: proto, name: name, lastUsed: Date.now() });
    await this.put(PrefKey.RECENT, JSON.stringify(kept.slice(0, 8)));
  }

  async removeRecent(host: string): Promise<void> {
    const list: RecentEntry[] = await this.getRecent();
    const kept: RecentEntry[] = [];
    for (const r of list) {
      if (r.host !== host) { kept.push(r); }
    }
    await this.put(PrefKey.RECENT, JSON.stringify(kept));
  }
}
