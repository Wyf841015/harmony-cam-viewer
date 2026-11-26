import { hilog } from '@kit.PerformanceAnalysisKit';
import encoderNative from 'libcamstream_encoder.so';

/**
 * Native H.264 编码器封装（libcamstream_encoder.so）。
 *
 * C++ 层用 OH_VideoEncoder（Surface 模式）把相机画面编码成 H.264，
 * 通过 threadsafe function 把每帧码流回调到 ArkTS。
 * 这里收帧后交给 Fmp4Muxer 封装，再由 MjpegServer 对外提供 /stream.mp4。
 */
export interface H264Frame {
  data: ArrayBuffer;   // H.264 NALU（Annex-B）
  ptsMs: number;
  keyFrame: boolean;
  config: boolean;     // SPS/PPS
}

interface NativeEncoderModule {
  // 返回编码器输入 surface 的 surfaceId（十进制字符串），交给相机 createVideoOutput
  start(width: number, height: number, fps: number, bitrate: number, gopSec: number,
    cb: (frame: H264Frame) => void): string;
  // 运行中改码率/GOP/帧率；false 表示编码器不支持动态改，需重建
  setParameter(bitrate: number, gopSec: number, fps: number): boolean;
  // 请求下一帧编码为 IDR 关键帧；未运行返回 false
  forceIdr(): boolean;
  stop(): boolean;
  isRunning(): boolean;
}

const native: NativeEncoderModule = encoderNative as NativeEncoderModule;

export class NativeEncoder {
  private running: boolean = false;

  /** 拿到帧回调：上层用它提取 SPS/PPS + 喂 fMP4 muxer */
  onFrame: ((frame: H264Frame) => void) | null = null;

  /**
   * 启动编码，返回编码器输入 surface 的 surfaceId 字符串。
   * 这个 surfaceId 交给 CameraCapture.start() 创建 videoOutput —— 相机直接把
   * 画面写进编码器 surface，不用再走 JPEG 绕一圈。
   */
  start(width: number, height: number, fps: number, bitrate: number, gopSec: number): string | null {
    if (this.running) { return null; }
    try {
      const self = this;
      const surfaceId: string = native.start(width, height, fps, bitrate, gopSec,
        (frame: H264Frame) => {
          if (self.onFrame !== null) { self.onFrame(frame); }
        });
      if (surfaceId.length === 0) { return null; }
      this.running = true;
      hilog.info(0x0000, 'CamStream', 'NativeEncoder started, surfaceId=%{public}s', surfaceId);
      return surfaceId;
    } catch (e) {
      hilog.error(0x0000, 'CamStream', 'NativeEncoder start failed: %{public}s', JSON.stringify(e));
      return null;
    }
  }

  /** 运行中改编码参数；返回 false 表示需要重启编码器才能生效 */
  setParameter(bitrate: number, gopSec: number, fps: number): boolean {
    if (!this.running) { return false; }
    try { return native.setParameter(bitrate, gopSec, fps); } catch (e) { return false; }
  }

  /** 请求下一帧编码为 IDR 关键帧；未运行返回 false */
  forceIdr(): boolean {
    if (!this.running) { return false; }
    try { return native.forceIdr(); } catch (e) { return false; }
  }

  stop(): void {
    if (!this.running) { return; }
    try { native.stop(); } catch (e) { }
    this.running = false;
  }

  get isRunning(): boolean { return this.running; }
}
