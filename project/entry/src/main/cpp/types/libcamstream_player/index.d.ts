/**
 * libcamstream_player.so 的 NAPI 类型声明。
 *
 * 由 CMake target camstream_player 编译产出（napi_bridge.cpp 的 Init 注册）。
 * 四种协议中的三种（RTSP直连 / RTSP隧道 / MJPEG / HTTP fMP4）走 native 收流+解码+XComponent 渲染。
 */

/** 解码统计 */
interface PlayerStats {
  decodedFrames: number;
  width: number;
  height: number;
}

interface PlayerNative {
  /** 启动 RTSP 直连或隧道；tunnel/tls 为 1/0 */
  startRtsp(surfaceId: string, host: string, port: number, tunnel: number, tls: number,
    pwd: string, cookie: string): void;
  /** 启动 MJPEG 流 */
  startMjpeg(surfaceId: string, host: string, port: number, tls: number, cookie: string,
    pwd: string): void;
  /** 启动 HTTP fMP4 流：native 解封装 moof/trun → AVCodec 硬解 */
  startHttp(surfaceId: string, host: string, port: number, tls: number, cookie: string,
    pwd: string, path: string): void;
  /** 停止播放 */
  stop(): void;
  /** 读取解码统计 */
  getStats(): PlayerStats;
}

declare const playerNative: PlayerNative;
export default playerNative;
