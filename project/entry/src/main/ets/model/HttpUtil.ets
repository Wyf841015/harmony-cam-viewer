import { util } from '@kit.ArkTS';
import { HttpRequest } from './CamState';

/**
 * HTTP 纯函数工具层 —— 不依赖 @ohos.net.socket，可单独在 Node 里验证。
 * 请求解析 / 响应构造都是字符串与字节操作，移植自 Android 端 MjpegServer。
 */

/** ArrayBuffer → UTF-8 字符串 */
export function bufToStr(buf: ArrayBuffer): string {
  if (buf.byteLength === 0) { return ''; }
  const dec: util.TextDecoder = util.TextDecoder.create('utf-8');
  // decodeWithStream 自 API 9 起废弃，替代 decodeToString（API 11+，compatible=12 可用）
  return dec.decodeToString(new Uint8Array(buf));
}

/** 字符串 → UTF-8 ArrayBuffer */
export function strToBuf(s: string): ArrayBuffer {
  // 真机 API 26 上 TextEncoder.encodeInto('') 返回 undefined，空 body 会抛
  // "Cannot read property buffer of undefined"，导致 RTSP 401/OPTIONS 无响应
  if (s.length === 0) { return new ArrayBuffer(0); }
  const enc: util.TextEncoder = new util.TextEncoder();
  return enc.encodeInto(s).buffer as ArrayBuffer;
}

/** UTF-8 ArrayBuffer 的字节长度（中文按多字节算，直接 buffer.byteLength 最准） */
export function utf8Bytes(s: string): number {
  return (strToBuf(s) as ArrayBuffer).byteLength;
}

/** 解析原始 HTTP 请求（请求行 + 头 + Cookie） */
export function parseRequest(raw: string): HttpRequest {
  const headers: Record<string, string> = {};
  let cookies: string = '';
  const lines: string[] = raw.split('\r\n');
  let method: string = '';
  let target: string = '';

  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    if (i === 0) {
      const parts: string[] = line.split(' ');
      if (parts.length >= 2) {
        method = parts[0].toUpperCase();
        target = parts[1];
      }
      continue;
    }
    const colon: number = line.indexOf(':');
    if (colon <= 0) { continue; }
    const key: string = line.substring(0, colon).trim().toLowerCase();
    const val: string = line.substring(colon + 1).trim();
    headers[key] = val;
    if (key === 'cookie') { cookies = val; }
  }

  const qMark: number = target.indexOf('?');
  const path: string = qMark >= 0 ? target.substring(0, qMark) : target;
  const query: string = qMark >= 0 ? target.substring(qMark + 1) : '';

  return { method, path, query, headers, cookies };
}

/** 从 query 串里取参数值（URL 解码） */
export function queryParam(query: string, key: string): string {
  const pairs: string[] = query.split('&');
  for (let i = 0; i < pairs.length; i++) {
    const eq: number = pairs[i].indexOf('=');
    if (eq <= 0) { continue; }
    if (pairs[i].substring(0, eq) === key) {
      let v: string = pairs[i].substring(eq + 1);
      try { v = decodeURIComponent(v); } catch (e) { }
      return v;
    }
  }
  return '';
}

/** query 串里是否显式带了某个键（区别于值为空） */
export function hasQueryParam(query: string, key: string): boolean {
  const pairs: string[] = query.split('&');
  for (let i = 0; i < pairs.length; i++) {
    const eq: number = pairs[i].indexOf('=');
    if (eq > 0 && pairs[i].substring(0, eq) === key) { return true; }
  }
  return false;
}

/** 从 Cookie 头里取指定键值 */
export function cookieValue(cookies: string, key: string): string {
  const parts: string[] = cookies.split(';');
  for (let i = 0; i < parts.length; i++) {
    const eq: number = parts[i].indexOf('=');
    if (eq <= 0) { continue; }
    if (parts[i].substring(0, eq).trim() === key) {
      return parts[i].substring(eq + 1).trim();
    }
  }
  return '';
}

/** 构造完整 HTTP 响应（字符串 body） */
export function buildResponse(status: number, reason: string, contentType: string,
                              body: string, extraHeaders: string): ArrayBuffer {
  const head: string =
    'HTTP/1.1 ' + status + ' ' + reason + '\r\n' +
    'Content-Type: ' + contentType + '\r\n' +
    'Content-Length: ' + utf8Bytes(body) + '\r\n' +
    'Cache-Control: no-store\r\n' +
    extraHeaders +
    'Connection: close\r\n' +
    '\r\n';
  return strToBuf(head + body);
}

/** 构造只带头的 MJPEG multipart 前缀（后面直接追加 JPEG 字节） */
export function mjpegBoundaryStart(boundary: string, width: number, height: number): ArrayBuffer {
  const s: string =
    '--' + boundary + '\r\n' +
    'Content-Type: image/jpeg\r\n' +
    'Content-Length: ' + 'PLACEHOLDER' + '\r\n' +
    '\r\n';
  // 注意：这里 Content-Length 由调用方按帧长填，见 buildMjpegPart
  return strToBuf(s);
}

/**
 * 构造一帧 MJPEG part：边界头 + JPEG 字节 + 结尾 CRLF。
 * 用 ArrayBuffer 拼接，避免字符串中转导致二进制失真。
 */
export function buildMjpegPart(boundary: string, jpeg: ArrayBuffer): ArrayBuffer {
  const head: string =
    '\r\n--' + boundary + '\r\n' +
    'Content-Type: image/jpeg\r\n' +
    'Content-Length: ' + jpeg.byteLength + '\r\n' +
    '\r\n';
  const headBuf: ArrayBuffer = strToBuf(head);
  const tailBuf: ArrayBuffer = strToBuf('\r\n');
  const out: Uint8Array = new Uint8Array(headBuf.byteLength + jpeg.byteLength + tailBuf.byteLength);
  out.set(new Uint8Array(headBuf), 0);
  out.set(new Uint8Array(jpeg), headBuf.byteLength);
  out.set(new Uint8Array(tailBuf), headBuf.byteLength + jpeg.byteLength);
  return out.buffer as ArrayBuffer;
}

/** 构造 JSON 响应 */
export function jsonResponse(status: number, reason: string, json: string, cookie?: string): ArrayBuffer {
  let extra: string = '';
  if (cookie !== undefined && cookie.length > 0) {
    extra = 'Set-Cookie: ' + cookie + '\r\n';
  }
  return buildResponse(status, reason, 'application/json; charset=utf-8', json, extra);
}

/** 401 未授权响应 */
export function unauthorizedResponse(): ArrayBuffer {
  return jsonResponse(401, 'Unauthorized', '{"error":"unauthorized","login":"/login"}');
}
