/**
 * 复制文本到系统剪贴板（对齐安卓「地址 Tab 点击复制」）。
 */
import { pasteboard } from '@kit.BasicServicesKit';
import { UIContext } from '@kit.ArkUI';

/** 复制文本到剪贴板并提示。传入页面 UIContext 以使用非废弃的 PromptAction（API 10+） */
export function copyText(text: string, hint: string, ui: UIContext): void {
  const toast = (msg: string): void => { ui.getPromptAction().showToast({ message: msg }); };
  try {
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    const board = pasteboard.getSystemPasteboard();
    board.setData(data, (err) => {
      if (err) {
        toast('复制失败');
      } else {
        toast(hint);
      }
    });
  } catch (e) {
    toast('复制失败');
  }
}

export interface StreamAddr {
  label: string;
  url: string;
}

/**
 * 用当前连接的地址拼出几条常用流地址（对齐安卓 renderAddrTab）。
 *
 * 返回有序数组而不是 Map：早先用中文 key 的 Map，调用方按 'rtsp'/'web' 去取，
 * 全部落空，地址页就变成空列表。
 */
export function buildAddrList(base: string, rtspPort: number): StreamAddr[] {
  const out: StreamAddr[] = [];
  if (base.length === 0) { return out; }
  // base 形如 http://192.168.1.5:8080 或 https://cam.example.com
  const schemeEnd: number = base.indexOf('://');
  let rest: string = base;
  if (schemeEnd >= 0) { rest = base.substring(schemeEnd + 3); }
  const slash: number = rest.indexOf('/');
  if (slash >= 0) { rest = rest.substring(0, slash); }
  // 去掉端口，得到纯 host（RTSP 端口固定 8554，与 http 端口不同）
  const colon: number = rest.lastIndexOf(':');
  const host: string = (colon > 0 && /^\d+$/.test(rest.substring(colon + 1)))
    ? rest.substring(0, colon) : rest;

  out.push({ label: '网页控制台', url: base + '/' });
  out.push({ label: 'MJPEG 流', url: base + '/video' });
  out.push({ label: 'H.264 + fMP4', url: base + '/stream.mp4' });
  out.push({ label: 'RTSP 流', url: 'rtsp://' + host + ':' + rtspPort + '/live' });
  out.push({ label: '快照', url: base + '/snapshot.jpg' });
  return out;
}
