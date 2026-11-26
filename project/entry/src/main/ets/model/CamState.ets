/** 服务端运行状态快照，供 /api/state 返回给对端客户端 */
export interface CamState {
  running: boolean;        // 摄像头是否在采集
  frontCamera: boolean;    // 是否前置
  width: number;
  height: number;
  fps: number;
  clients: number;         // 当前 MJPEG 观看者数量
  frameBytes: number;      // 最新帧大小
  uptimeSec: number;
}

export function makeCamState(): CamState {
  return {
    running: false,
    frontCamera: false,
    width: 0,
    height: 0,
    fps: 0,
    clients: 0,
    frameBytes: 0,
    uptimeSec: 0
  };
}

/** 支持的分辨率项（/api/state 的 supported 数组元素，ArkTS 不允许裸字面量） */
export interface SupportedRes {
  w: number;
  h: number;
}

/** HTTP 请求解析结果 */
export interface HttpRequest {
  method: string;
  path: string;
  query: string;
  headers: Record<string, string>;
  cookies: string;
}

/** 连接追踪条目 */
export interface ConnEntry {
  ip: string;
  ua: string;
  kind: string;
  startMs: number;
}
