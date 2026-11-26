/**
 * 把沙箱里的媒体文件存进系统相册。
 *
 * 为什么单独抽出来：截图和录像原来都走 PhotoAccessHelper.createAsset，
 * 而这个接口要求 ohos.permission.WRITE_IMAGEVIDEO —— 它是 system_basic
 * 级别的受限权限，普通应用根本申请不到。于是「下载成功、写相册失败」，
 * 用户看到的就是「截图失败 / 录像失败」。
 *
 * 现在的做法：showAssetsCreationDialog（API 12 起支持，**无需任何权限**），
 * 系统弹一次确认框，返回的 URI 自带写入授权，直接把文件拷进去即可。
 * 若机型上该接口不可用，再退回 createAsset（有权限时仍能走通）。
 */
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Log } from '../common/Log';

const TAG: string = 'GallerySaver';

/** 保存结果：ok=false 时 reason 是给用户看的一句话 */
export interface SaveResult {
  ok: boolean;
  reason: string;
}

/** 逐块拷贝（视频可能几百 MB，不能整块读进内存）。
 *  用异步 read/write：原来 128KB 同步循环会把主线程按块卡住，
 *  录 100MB 时界面明显掉帧。 */
async function copyInto(srcPath: string, dstUri: string): Promise<boolean> {
  let src: fileIo.File | null = null;
  let dst: fileIo.File | null = null;
  try {
    src = fileIo.openSync(srcPath, fileIo.OpenMode.READ_ONLY);
    dst = fileIo.openSync(dstUri, fileIo.OpenMode.WRITE_ONLY);
    const buf: ArrayBuffer = new ArrayBuffer(256 * 1024);
    let read: number = 0;
    do {
      read = await fileIo.read(src.fd, buf);
      if (read > 0) {
        await fileIo.write(dst.fd, buf.slice(0, read));
      }
    } while (read > 0);
    return true;
  } catch (e) {
    Log.warn(TAG, '拷贝到相册失败: ' + JSON.stringify(e));
    return false;
  } finally {
    if (dst !== null) {
      try { fileIo.closeSync(dst); } catch (e) {}
    }
    if (src !== null) {
      try { fileIo.closeSync(src); } catch (e) {}
    }
  }
}

/**
 * 保存一个沙箱文件到相册。
 * @param srcPath 沙箱内文件路径（如 ctx.cacheDir + '/a.jpg'，扩展名要和类型一致）
 * @param isVideo true=视频(mp4)，false=图片(jpg)
 */
export async function saveToGallery(ctx: common.Context, srcPath: string,
                                    isVideo: boolean): Promise<SaveResult> {
  const ext: string = isVideo ? 'mp4' : 'jpg';
  const type: photoAccessHelper.PhotoType = isVideo
    ? photoAccessHelper.PhotoType.VIDEO : photoAccessHelper.PhotoType.IMAGE;
  const title: string = 'CamStream_' + Date.now();

  let helper: photoAccessHelper.PhotoAccessHelper | null = null;
  try {
    helper = photoAccessHelper.getPhotoAccessHelper(ctx);
  } catch (e) {
    return { ok: false, reason: '拿不到相册访问入口' };
  }

  /* ① 无权限路径：系统确认框 */
  try {
    const srcUri: string = fileUri.getUriFromPath(srcPath);
    const cfg: photoAccessHelper.PhotoCreationConfig = {
      title: title,
      fileNameExtension: ext,
      photoType: type
    };
    const dests: string[] = await helper.showAssetsCreationDialog([srcUri], [cfg]);
    if (dests.length === 0) {
      return { ok: false, reason: '你取消了保存' };
    }
    return (await copyInto(srcPath, dests[0]))
      ? { ok: true, reason: '' }
      : { ok: false, reason: '写入相册失败' };
  } catch (e) {
    const be = e as BusinessError;
    Log.warn(TAG, '确认框保存失败 code=' + be?.code + ' ' + JSON.stringify(e));
  }

  /* ② 兜底：设备真给了 WRITE_IMAGEVIDEO 就直接建档 */
  try {
    const uri: string = await helper.createAsset(type, ext);
    return (await copyInto(srcPath, uri))
      ? { ok: true, reason: '' }
      : { ok: false, reason: '写入相册失败' };
  } catch (e) {
    const be = e as BusinessError;
    const code: number = be?.code ?? 0;
    if (code === 201 || code === 13900012) {
      return { ok: false, reason: '系统未授予相册写入权限' };
    }
    return { ok: false, reason: '保存失败（code=' + code + '）' };
  }
}

/** 删掉临时文件，失败忽略 */
export function removeTemp(path: string): void {
  if (path.length === 0) { return; }
  try {
    fileIo.unlinkSync(path);
  } catch (e) {}
}
