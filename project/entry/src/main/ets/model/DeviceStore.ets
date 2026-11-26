/**
 * 最近设备列表 + 密码加密存储。
 *
 * 对齐 Android ServerStore：多设备记录、密码不落明文。
 * 加密用 cryptoFramework 的 AES-GCM，密钥首次随机生成后 base64 存 preferences，
 * 之后 convertKey 还原（混淆级保护，防明文落盘；真 TEE 级需迁移 HUKS session API）。
 *
 * 三条约定（都是踩过的坑）：
 *   1. host 一律用 CamApi.normalizeHost 归一化（带 scheme + 端口），否则同一台设备
 *      会存成两条记录（一条有密码一条没有），卡片就会显示「未保存密码」。
 *   2. 密码为空表示「不改」，绝不能拿空串去覆盖已有密文。
 *   3. 解密失败要单独打日志，静默置空会让「密码存了但显示未保存」无从排查。
 */
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { Log } from '../common/Log';

const TAG: string = 'DeviceStore';
const PREF_NAME: string = 'camstream_devices';
const KEY_AES_B64: string = 'aes_key_b64';
const KEY_CHECK: string = 'key_check';
const KEY_LIST: string = 'device_list_json';
const TRANSFORM: string = 'AES256|GCM|NoPadding';
const CHECK_PLAIN: string = 'camstream-key-check';
const IV_LEN: number = 12;
const TAG_LEN: number = 16;

/** 一台最近连接的设备 */
export interface DeviceEntry {
  host: string;      // 归一化地址，同时作为唯一键
  pwd: string;       // 明文密码（内存态），落盘时加密；空串 = 没有保存密码
  name: string;      // 展示名，空串时界面回退到 host
  /** 保存时用的连接方式（auto/rtsp/tunnel/http/mjpeg），点卡片时按它恢复 */
  proto: string;
  lastUsed: number;
  /** 密文存在但解不开（换机/密钥失效）：与「本来就没设密码」区分开 */
  pwdDecryptFailed: boolean;
}

/** 落盘结构：只有密文 */
interface StoredDevice {
  host: string;
  encPwd: string;
  name?: string;
  proto?: string;
  lastUsed: number;
}

const encoder: util.TextEncoder = new util.TextEncoder();
const decoder: util.TextDecoder = new util.TextDecoder();
const b64: util.Base64Helper = new util.Base64Helper();

function bytesToB64(bytes: Uint8Array): string { return b64.encodeToStringSync(bytes); }
function b64ToBytes(s: string): Uint8Array { return b64.decodeSync(s); }
function strToBytes(s: string): Uint8Array { return encoder.encodeInto(s); }
function bytesToStr(b: Uint8Array): string { return decoder.decodeToString(b); }

function makeGcmParams(iv: Uint8Array, tag: Uint8Array): cryptoFramework.GcmParamsSpec {
  const params: cryptoFramework.GcmParamsSpec = {
    algName: 'GcmParamsSpec',
    iv: { data: iv },
    aad: { data: new Uint8Array(0) },
    authTag: { data: tag }
  };
  return params;
}

export class DeviceStore {
  private static prefs: preferences.Preferences | null = null;
  private static keyCache: cryptoFramework.SymKey | null = null;

  static async init(ctx: common.BaseContext): Promise<void> {
    if (DeviceStore.prefs !== null) { return; }
    DeviceStore.prefs = await preferences.getPreferences(ctx, PREF_NAME);
    await DeviceStore.ensureKey();
  }

  private static needPrefs(): preferences.Preferences {
    if (DeviceStore.prefs === null) {
      throw new Error('DeviceStore 未初始化');
    }
    return DeviceStore.prefs;
  }

  private static async getOrCreateKey(): Promise<cryptoFramework.SymKey> {
    if (DeviceStore.keyCache !== null) { return DeviceStore.keyCache; }
    const gen: cryptoFramework.SymKeyGenerator = cryptoFramework.createSymKeyGenerator('AES256');
    const raw: preferences.ValueType = await DeviceStore.needPrefs().get(KEY_AES_B64, '');
    let key: cryptoFramework.SymKey;
    if (typeof raw === 'string' && (raw as string).length > 0) {
      try {
        key = await gen.convertKey({ data: b64ToBytes(raw as string) });
        Log.info(TAG, '密钥已还原 fp=' + (raw as string).substring(0, 6));
      } catch (e) {
        /* 密钥串坏了：重建会让旧密文全部解不开，这里只报错，不覆盖原值 */
        Log.error(TAG, '密钥还原失败: ' + JSON.stringify(e));
        throw new Error('密钥不可用');
      }
    } else {
      key = await gen.generateSymKey();
      const enc: string = bytesToB64(key.getEncoded().data);
      await DeviceStore.needPrefs().put(KEY_AES_B64, enc);
      await DeviceStore.needPrefs().flush();
      Log.warn(TAG, '没有可用密钥，已新建 fp=' + enc.substring(0, 6));
    }
    DeviceStore.keyCache = key;
    return key;
  }

  /**
   * 初始化时校验「密钥 ↔ 已存密文」是否配对。
   * 之前出现过密钥没读回来、每次启动重新生成，结果历史密码全部解不开，
   * 界面上只表现为「未保存密码」。这里提前把结论打进日志。
   */
  private static async ensureKey(): Promise<void> {
    try {
      const key: cryptoFramework.SymKey = await DeviceStore.getOrCreateKey();
      /* 自检：同一把密钥加密再解密能不能回到原文。
         这一步能把「实现写错」和「密钥变了」区分开。 */
      let selfOk: boolean = false;
      try {
        const probe: string = await DeviceStore.encryptWith(key, CHECK_PLAIN);
        selfOk = (await DeviceStore.decryptWith(key, probe)) === CHECK_PLAIN;
      } catch (e) {
        Log.error(TAG, 'GCM 自检异常: ' + JSON.stringify(e));
      }
      if (!selfOk) {
        Log.error(TAG, 'GCM 自检失败：同密钥加解密不一致，密码将无法保存');
      }

      const check: preferences.ValueType = await DeviceStore.needPrefs().get(KEY_CHECK, '');
      let needWrite: boolean = false;
      if (typeof check === 'string' && (check as string).length > 0) {
        let ok: boolean = false;
        try {
          ok = (await DeviceStore.decryptWith(key, check as string)) === CHECK_PLAIN;
        } catch (e) {
          ok = false;
        }
        if (ok) {
          Log.info(TAG, '密钥校验通过');
        } else {
          Log.error(TAG, '密钥校验失败：历史密文解不开（密钥已变更），按当前密钥重写校验值');
          needWrite = true;
        }
      } else {
        needWrite = true;
      }
      if (needWrite && selfOk) {
        const enc: string = await DeviceStore.encryptWith(key, CHECK_PLAIN);
        await DeviceStore.needPrefs().put(KEY_CHECK, enc);
        await DeviceStore.needPrefs().flush();
      }
    } catch (e) {
      Log.error(TAG, '密钥初始化失败: ' + JSON.stringify(e));
    }
  }

  private static async encryptWith(key: cryptoFramework.SymKey, plain: string): Promise<string> {
    const iv: Uint8Array = cryptoFramework.createRandom().generateRandomSync(IV_LEN).data;
    const cipher: cryptoFramework.Cipher = cryptoFramework.createCipher(TRANSFORM);
    /* 加密时 authTag 要给满 16 字节的零缓冲，doFinal 才会把真实 tag 附在密文末尾；
       传 0 字节会让 tag 缺失，落盘的数据之后永远解不开。 */
    await cipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, key, makeGcmParams(iv, new Uint8Array(TAG_LEN)));
    const blob: cryptoFramework.DataBlob = await cipher.doFinal({ data: strToBytes(plain) });
    const out: Uint8Array = new Uint8Array(iv.length + blob.data.length);
    out.set(iv, 0);
    out.set(blob.data, iv.length);
    return bytesToB64(out);
  }

  private static async decryptWith(key: cryptoFramework.SymKey, cipherText: string): Promise<string> {
    const all: Uint8Array = b64ToBytes(cipherText);
    if (all.length <= IV_LEN + TAG_LEN) { return ''; }
    const iv: Uint8Array = all.slice(0, IV_LEN);
    const tag: Uint8Array = all.slice(all.length - TAG_LEN);
    const ct: Uint8Array = all.slice(IV_LEN, all.length - TAG_LEN);
    const cipher: cryptoFramework.Cipher = cryptoFramework.createCipher(TRANSFORM);
    await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, key, makeGcmParams(iv, tag));
    const plain: cryptoFramework.DataBlob = await cipher.doFinal({ data: ct });
    return bytesToStr(plain.data);
  }

  private static async encrypt(plain: string): Promise<string> {
    return DeviceStore.encryptWith(await DeviceStore.getOrCreateKey(), plain);
  }

  private static async decrypt(cipherText: string): Promise<string> {
    return DeviceStore.decryptWith(await DeviceStore.getOrCreateKey(), cipherText);
  }

  /** 读取设备列表（密码已解密；解密失败的设备 pwd 置空，并打日志说明是哪台） */
  static async list(): Promise<DeviceEntry[]> {
    const raw: preferences.ValueType = await DeviceStore.needPrefs().get(KEY_LIST, '[]');
    if (typeof raw !== 'string') { return []; }
    try {
      const stored: StoredDevice[] = JSON.parse(raw as string) as StoredDevice[];
      const result: DeviceEntry[] = [];
      for (const d of stored) {
        let pwd: string = '';
        let failed: boolean = false;
        if (d.encPwd !== undefined && d.encPwd.length > 0) {
          try {
            pwd = await DeviceStore.decrypt(d.encPwd);
          } catch (e) {
            pwd = '';
            failed = true;
            Log.error(TAG, '解密失败 host=' + d.host + ' err=' + JSON.stringify(e));
          }
        }
        const nm: string = typeof d.name === 'string' ? d.name as string : '';
        const proto: string = typeof d.proto === 'string' && d.proto.length > 0
          ? d.proto as string : 'auto';
        result.push({
          host: d.host, pwd: pwd, name: nm, proto: proto,
          lastUsed: d.lastUsed, pwdDecryptFailed: failed
        });
      }
      return result;
    } catch (e) {
      Log.warn(TAG, '设备列表解析失败: ' + JSON.stringify(e));
      return [];
    }
  }

  /** 读取原始存储（含密文，不解密） */
  private static async readStored(): Promise<StoredDevice[]> {
    const raw: preferences.ValueType = await DeviceStore.needPrefs().get(KEY_LIST, '[]');
    if (typeof raw !== 'string') { return []; }
    try {
      return JSON.parse(raw as string) as StoredDevice[];
    } catch (e) {
      return [];
    }
  }

  private static async writeStored(list: StoredDevice[]): Promise<void> {
    await DeviceStore.needPrefs().put(KEY_LIST, JSON.stringify(list));
    await DeviceStore.needPrefs().flush();
  }

  /**
   * 保存/更新一台设备（按 host 去重，最多 10 台）。
   * pwd 传空串表示「保持原有密码不变」——以前的实现会直接写空，
   * 于是用 RTSP 免密连一次同地址，卡片就变成「未保存密码」。
   */
  static async upsert(host: string, pwd: string, name: string = '', proto: string = 'auto'): Promise<void> {
    const stored: StoredDevice[] = await DeviceStore.readStored();
    let enc: string = '';
    if (pwd.length > 0) {
      try {
        enc = await DeviceStore.encrypt(pwd);
      } catch (e) {
        /* 加密失败不能把密码吞掉：抛出去让调用方提示，至少用户知道没存上 */
        Log.error(TAG, '加密失败: ' + JSON.stringify(e));
        throw new Error('密码保存失败');
      }
    }
    let found: boolean = false;
    for (const d of stored) {
      if (d.host === host) {
        if (enc.length > 0) { d.encPwd = enc; }
        if (name.length > 0) { d.name = name; }
        if (proto.length > 0) { d.proto = proto; }
        d.lastUsed = Date.now();
        found = true;
        break;
      }
    }
    if (!found) {
      const entry: StoredDevice = {
        host: host, encPwd: enc, name: name, proto: proto, lastUsed: Date.now()
      };
      stored.push(entry);
    }
    stored.sort((a, b) => b.lastUsed - a.lastUsed);
    await DeviceStore.writeStored(stored.slice(0, 10));
    Log.info(TAG, '保存设备 host=' + host + ' proto=' + proto + ' 本次带密码=' + (enc.length > 0));
  }

  /**
   * 编辑一台设备：可改地址、名称、密码。
   * pwd 传 null 表示不改密码，传空串表示清空密码。
   * 改成一个已存在的地址时合并到那条记录上，避免出现两条同地址。
   */
  static async update(oldHost: string, newHost: string, pwd: string | null, name: string,
    proto: string = ''): Promise<void> {
    const stored: StoredDevice[] = await DeviceStore.readStored();
    let target: StoredDevice | null = null;
    for (const d of stored) {
      if (d.host === oldHost) { target = d; break; }
    }
    if (target === null) {
      await DeviceStore.upsert(newHost, pwd !== null ? pwd : '', name, proto.length > 0 ? proto : 'auto');
      return;
    }
    const keepName: string = typeof target.name === 'string' ? target.name as string : '';
    const keepProto: string = typeof target.proto === 'string' ? target.proto as string : 'auto';
    let enc: string = target.encPwd;
    if (pwd !== null) {
      enc = pwd.length > 0 ? await DeviceStore.encrypt(pwd) : '';
    }
    const nm: string = name.length > 0 ? name : keepName;
    const useProto: string = proto.length > 0 ? proto : keepProto;
    const kept: StoredDevice[] = [];
    let merged: StoredDevice | null = null;
    for (const d of stored) {
      if (d.host === oldHost) { continue; }
      if (d.host === newHost) {
        merged = d;
        continue;
      }
      kept.push(d);
    }
    const out: StoredDevice = merged !== null ? merged : { host: newHost, encPwd: '', lastUsed: 0 };
    out.host = newHost;
    if (enc.length > 0) { out.encPwd = enc; }
    if (nm.length > 0) { out.name = nm; }
    out.proto = useProto;
    out.lastUsed = Date.now();
    kept.push(out);
    kept.sort((a, b) => b.lastUsed - a.lastUsed);
    await DeviceStore.writeStored(kept.slice(0, 10));
    Log.info(TAG, '编辑设备 ' + oldHost + ' -> ' + newHost + ' 有密码=' + (out.encPwd.length > 0));
  }

  /** 删除一台设备 */
  static async remove(host: string): Promise<void> {
    const stored: StoredDevice[] = await DeviceStore.readStored();
    const kept: StoredDevice[] = [];
    for (const d of stored) {
      if (d.host !== host) { kept.push(d); }
    }
    await DeviceStore.writeStored(kept);
  }
}
