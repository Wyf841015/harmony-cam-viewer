/**
 * 快照：从推流端 /snapshot.jpg 取单帧，存进系统相册。
 *
 * 观看端画面是原生的（解码直出 Surface），ArkTS 拿不到像素，
 * 所以快照仍然走服务端的 /snapshot.jpg 端点（Android / 鸿蒙推流端都有）。
 * 但「取到图」和「存进相册」原来一步失败就整句报「截图失败」，
 * 现在分开报，用户能看出是对方没给图还是相册写不进去。
 */
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { http } from '@kit.NetworkKit';
import { CamApi } from './CamApi';
import { saveToGallery, removeTemp, SaveResult } from './GallerySaver';
import { Log } from '../common/Log';

const TAG: string = 'SnapshotUtil';

interface JpegFetch {
  data: ArrayBuffer | null;
  reason: string;
}

/** 判断是不是 JPEG（FF D8 开头） */
function isJpeg(buf: ArrayBuffer): boolean {
  if (buf.byteLength < 4) { return false; }
  const u: Uint8Array = new Uint8Array(buf);
  return u[0] === 0xFF && u[1] === 0xD8;
}

/** 依次试几个快照路径，返回第一个有效的 JPEG */
async function fetchJpeg(api: CamApi): Promise<JpegFetch> {
  const paths: string[] = ['/snapshot.jpg', '/snapshot'];
  let last: string = '对端没有响应';
  for (let i = 0; i < paths.length; i++) {
    const resp: http.HttpResponse | null = await api.rawGet(paths[i]);
    if (resp === null) {
      last = '请求对端失败（网络或地址不可用）';
      continue;
    }
    if (resp.responseCode === 404) {
      last = '对端没有快照接口';
      continue;
    }
    if (resp.responseCode === 503) {
      last = '对端当前没有画面帧（H.264 模式下需推流端开启快照）';
      continue;
    }
    if (resp.responseCode !== 200) {
      last = '对端返回 HTTP ' + resp.responseCode;
      continue;
    }
    const raw = resp.result;
    const data: ArrayBuffer | null = (raw instanceof ArrayBuffer) ? (raw as ArrayBuffer) : null;
    if (data === null) {
      last = '对端返回的不是图片数据';
      continue;
    }
    if (data.byteLength < 512) {
      last = '对端返回的图片数据过小（' + data.byteLength + ' 字节）';
      continue;
    }
    if (!isJpeg(data)) {
      last = '对端返回的内容不是 JPEG';
      continue;
    }
    return { data: data, reason: '' };
  }
  return { data: null, reason: last };
}

/**
 * 拍一张快照存相册。
 * @param ctx 应用上下文（写缓存目录、访问相册）
 * @param api 已登录的 CamApi
 */
export async function saveSnapshot(ctx: common.Context, api: CamApi): Promise<SaveResult> {
  const got: JpegFetch = await fetchJpeg(api);
  const data: ArrayBuffer | null = got.data;
  if (data === null) {
    Log.warn(TAG, '取快照失败: ' + got.reason);
    return { ok: false, reason: got.reason };
  }

  const path: string = ctx.cacheDir + '/camstream_snap_' + Date.now() + '.jpg';
  try {
    const file: fileIo.File = fileIo.openSync(path,
      fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(file.fd, data);
    } finally {
      fileIo.closeSync(file);
    }
  } catch (e) {
    Log.warn(TAG, '写临时快照失败: ' + JSON.stringify(e));
    return { ok: false, reason: '本地缓存写入失败' };
  }

  const saved: SaveResult = await saveToGallery(ctx, path, false);
  removeTemp(path);
  if (saved.ok) {
    Log.info(TAG, '快照已保存到相册');
  } else {
    Log.warn(TAG, '快照保存失败: ' + saved.reason);
  }
  return saved;
}
