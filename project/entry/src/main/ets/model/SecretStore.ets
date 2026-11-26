/**
 * 敏感短串（推流端访问密码）的加密存取。
 *
 * 原本推流端把密码以明文写在 preferences 的 pwd_plain 上，而观看端已经用
 * AES-GCM 加密落盘 —— 同一个应用里两套标准。这里统一到加密存储，
 * 并顺手把历史遗留的 pwd_plain 迁移过来清掉。
 *
 * 说明：密钥同样存 preferences（首次随机生成），属于“防明文落盘”的混淆级保护；
 * 真正防提取要用 HUKS，本阶段不做。
 */
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { Log } from '../common/Log';

const TAG: string = 'SecretStore';
const PREF_NAME: string = 'camstream_secrets';
const KEY_AES_B64: string = 'aes_key_b64';
const TRANSFORM: string = 'AES256|GCM|NoPadding';
const IV_LEN: number = 12;
const TAG_LEN: number = 16;
/** 明文时代的旧键，读到就迁移并删除 */
const LEGACY_PREF: string = 'camstream';
const LEGACY_KEY: string = 'pwd_plain';

const encoder: util.TextEncoder = new util.TextEncoder();
const decoder: util.TextDecoder = new util.TextDecoder();
const b64: util.Base64Helper = new util.Base64Helper();

function bytesToB64(bytes: Uint8Array): string { return b64.encodeToStringSync(bytes); }
function b64ToBytes(s: string): Uint8Array { return b64.decodeSync(s); }
function strToBytes(s: string): Uint8Array { return encoder.encodeInto(s); }
function bytesToStr(b: Uint8Array): string { return decoder.decodeToString(b); }

function gcmParams(iv: Uint8Array, tag: Uint8Array): cryptoFramework.GcmParamsSpec {
  const p: cryptoFramework.GcmParamsSpec = {
    algName: 'GcmParamsSpec',
    iv: { data: iv },
    aad: { data: new Uint8Array(0) },
    authTag: { data: tag }
  };
  return p;
}

export class SecretStore {
  private static prefs: preferences.Preferences | null = null;
  private static key: cryptoFramework.SymKey | null = null;

  private static async ready(ctx: common.BaseContext): Promise<void> {
    if (SecretStore.prefs === null) {
      SecretStore.prefs = await preferences.getPreferences(ctx, PREF_NAME);
    }
    if (SecretStore.key !== null) { return; }
    const gen: cryptoFramework.SymKeyGenerator = cryptoFramework.createSymKeyGenerator('AES256');
    const raw = await SecretStore.prefs.get(KEY_AES_B64, '');
    if (typeof raw === 'string' && (raw as string).length > 0) {
      SecretStore.key = await gen.convertKey({ data: b64ToBytes(raw as string) });
    } else {
      const k: cryptoFramework.SymKey = await gen.generateSymKey();
      await SecretStore.prefs.put(KEY_AES_B64, bytesToB64(k.getEncoded().data));
      await SecretStore.prefs.flush();
      SecretStore.key = k;
    }
  }

  private static async encrypt(plain: string): Promise<string> {
    const k = SecretStore.key;
    if (k === null) { return ''; }
    const iv: Uint8Array = cryptoFramework.createRandom().generateRandomSync(IV_LEN).data;
    const cipher: cryptoFramework.Cipher = cryptoFramework.createCipher(TRANSFORM);
    await cipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, k, gcmParams(iv, new Uint8Array(0)));
    const ct: cryptoFramework.DataBlob = await cipher.update({ data: strToBytes(plain) });
    const tag: cryptoFramework.DataBlob = await cipher.doFinal(null);
    const out: Uint8Array = new Uint8Array(iv.length + ct.data.length + tag.data.length);
    out.set(iv, 0);
    out.set(ct.data, iv.length);
    out.set(tag.data, iv.length + ct.data.length);
    return bytesToB64(out);
  }

  private static async decrypt(text: string): Promise<string> {
    const k = SecretStore.key;
    if (k === null || text.length === 0) { return ''; }
    const all: Uint8Array = b64ToBytes(text);
    if (all.length < IV_LEN + TAG_LEN) { return ''; }
    const iv: Uint8Array = all.slice(0, IV_LEN);
    const tag: Uint8Array = all.slice(all.length - TAG_LEN);
    const ct: Uint8Array = all.slice(IV_LEN, all.length - TAG_LEN);
    const cipher: cryptoFramework.Cipher = cryptoFramework.createCipher(TRANSFORM);
    await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, k, gcmParams(iv, tag));
    const plain: cryptoFramework.DataBlob = await cipher.update({ data: ct });
    const tail: cryptoFramework.DataBlob = await cipher.doFinal(null);
    const total: Uint8Array = new Uint8Array(plain.data.length + tail.data.length);
    total.set(plain.data, 0);
    total.set(tail.data, plain.data.length);
    return bytesToStr(total);
  }

  /** 读一个加密值；没有则返回 ''（并尝试从旧明文键迁移） */
  static async load(ctx: common.BaseContext, key: string): Promise<string> {
    try {
      await SecretStore.ready(ctx);
      const prefs = SecretStore.prefs;
      if (prefs === null) { return ''; }
      const enc = await prefs.get(key, '');
      if (typeof enc === 'string' && (enc as string).length > 0) {
        try {
          return await SecretStore.decrypt(enc as string);
        } catch (e) {
          Log.warn(TAG, '解密失败（密钥可能已失效），按空值处理');
          return '';
        }
      }
      // 迁移旧明文
      if (key === 'pwd') {
        try {
          const legacy = preferences.getPreferencesSync(ctx, { name: LEGACY_PREF });
          const plain = legacy.getSync(LEGACY_KEY, '') as string;
          if (plain.length > 0) {
            await SecretStore.save(ctx, key, plain);
            legacy.deleteSync(LEGACY_KEY);
            legacy.flush();
            Log.info(TAG, '已把明文密码迁移到加密存储');
            return plain;
          }
        } catch (e) {
          // 旧键不存在或读不到，忽略
        }
      }
      return '';
    } catch (e) {
      Log.warn(TAG, '读取失败: ' + JSON.stringify(e));
      return '';
    }
  }

  /** 写入加密值 */
  static async save(ctx: common.BaseContext, key: string, value: string): Promise<void> {
    try {
      await SecretStore.ready(ctx);
      const prefs = SecretStore.prefs;
      if (prefs === null) { return; }
      const enc: string = await SecretStore.encrypt(value);
      if (enc.length === 0) { return; }
      await prefs.put(key, enc);
      await prefs.flush();
    } catch (e) {
      Log.warn(TAG, '保存失败: ' + JSON.stringify(e));
    }
  }
}
