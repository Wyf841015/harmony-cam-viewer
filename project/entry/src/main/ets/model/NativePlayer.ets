/**
 * 原生播放器封装（libcamstream_player.so）。
 * 四种协议中的三种（RTSP直连 / RTSP隧道 / MJPEG）走 native 收流+解码+XComponent 渲染；
 * HTTP fMP4 走 ArkTS AVPlayer（见 Fmp4Player.ets）。WebRTC 暂不支持。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import playerNative from 'libcamstream_player.so';

interface PlayerStats {
  decodedFrames: number;
  width: number;
  height: number;
}

interface NativePlayerModule {
  startRtsp(surfaceId: string, host: string, port: number, tunnel: number, tls: number,
            pwd: string, cookie: string): void;
  startMjpeg(surfaceId: string, host: string, port: number, tls: number, cookie: string,
             pwd: string): void;
  /** HTTP 完整流（fMP4）：native 自己解封装 moof/trun → AVCodec 硬解 */
  startHttp(surfaceId: string, host: string, port: number, tls: number, cookie: string,
            pwd: string, path: string): void;
  stop(): void;
  getStats(): PlayerStats;
}

const native = playerNative as NativePlayerModule;

const TAG: string = 'NativePlayer';

/** 播放协议：前三个走 native 收流，http 走 AVPlayer，webrtc 走 @ohos/webrtc */
export type PlayerProtocol = 'rtsp' | 'tunnel' | 'mjpeg' | 'http' | 'webrtc';

export class NativePlayerApi {
  /** 启动 RTSP 直连(8554) 或隧道(8080)；tls=true 走 HTTPS/TLS */
  startRtsp(surfaceId: string, host: string, port: number, tunnel: boolean, tls: boolean,
            pwd: string, cookie: string): void {
    try {
      native.startRtsp(surfaceId, host, port, tunnel ? 1 : 0, tls ? 1 : 0, pwd, cookie);
      hilog.info(0x0000, TAG, 'startRtsp ok: %{public}s:%{public}d tunnel=%{public}d tls=%{public}d',
        host, port, tunnel ? 1 : 0, tls ? 1 : 0);
    } catch (e) {
      hilog.error(0x0000, TAG, 'startRtsp failed: %{public}s', (e as Error).message);
    }
  }

  /** 启动 MJPEG 原生解码；tls=true 走 HTTPS/TLS。音频由并行的 RTSP 会话提供，需要 pwd */
  startMjpeg(surfaceId: string, host: string, port: number, tls: boolean, cookie: string,
             pwd: string): void {
    try {
      native.startMjpeg(surfaceId, host, port, tls ? 1 : 0, cookie, pwd);
      hilog.info(0x0000, TAG, 'startMjpeg ok: %{public}s:%{public}d tls=%{public}d pwd=%{public}d',
        host, port, tls ? 1 : 0, pwd.length > 0 ? 1 : 0);
    } catch (e) {
      hilog.error(0x0000, TAG, 'startMjpeg failed: %{public}s', (e as Error).message);
    }
  }

  /**
   * 启动 HTTP 完整流（fragmented MP4）。
   * 不再交给 AVPlayer：服务端 moov 的 mvhd.duration=0，AVPlayer 播到自算末尾
   * 就 completed 冻结；这里由 native 解封装分片、自己累计时长喂硬解。
   */
  startHttp(surfaceId: string, host: string, port: number, tls: boolean, cookie: string,
            pwd: string, path: string): void {
    try {
      native.startHttp(surfaceId, host, port, tls ? 1 : 0, cookie, pwd, path);
      hilog.info(0x0000, TAG, 'startHttp ok: %{public}s:%{public}d%s tls=%{public}d',
        host, port, path, tls ? 1 : 0);
    } catch (e) {
      hilog.error(0x0000, TAG, 'startHttp failed: %{public}s', (e as Error).message);
    }
  }

  stop(): void {
    try { native.stop(); } catch (e) { hilog.warn(0x0000, TAG, 'stop: %{public}s', (e as Error).message); }
  }

  stats(): PlayerStats {
    try { return native.getStats(); } catch (e) {
      return { decodedFrames: 0, width: 0, height: 0 };
    }
  }
}
