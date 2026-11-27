/**
 * 把沙箱里的媒体文件存进系统相册。
 *
 * 保存走 showAssetsCreationDialog（API 12 起，**无需任何权限**）：
 * 系统弹一次确认框，返回的 URI 自带写入授权，直接把文件拷进去即可。
 * 不调用需要 WRITE_IMAGEVIDEO 的 createAsset，避免依赖受限权限。
 *
 * 注意：module.json5 仍保留 WRITE_IMAGEVIDEO 声明，并非本模块要用，
 * 而是 AGC 上该应用已审批通过的 ACL 无法从 Profile 移除，后续所有
 * Profile 都会带上它；若包内不声明，发布检测会因「Profile 与软件包
 * 权限未一一对应」被拦截。两边都声明，检测才通过。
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
  const title: string = '云眸_' + Date.now();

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

  /* createAsset 需要 WRITE_IMAGEVIDEO 受限权限，应用已不声明，故不再兜底。
     确认框接口失败时给用户明确提示，避免静默无响应。 */
  return { ok: false, reason: '系统保存接口不可用' };
}

/** 删掉临时文件，失败忽略 */
export function removeTemp(path: string): void {
  if (path.length === 0) { return; }
  try {
    fileIo.unlinkSync(path);
  } catch (e) {}
}
