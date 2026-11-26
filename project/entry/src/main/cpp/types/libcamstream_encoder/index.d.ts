/**
 * libcamstream_encoder.so 的 NAPI 类型声明。
 *
 * 由 CMake target camstream_encoder 编译产出（encoder_bridge.cpp 的 Init 注册）。
 * exposure 给 ArkTS 的默认导出对象；签名与 C++ 侧 napi_property_descriptor 一一对应。
 */

/** H.264 编码帧：Annex-B NALU + 时间戳 + 关键帧/配置帧标记 */
export interface H264Frame {
  data: ArrayBuffer;
  ptsMs: number;
  keyFrame: boolean;
  config: boolean;
}

/** AAC 编码帧 */
export interface AacFrame {
  data: ArrayBuffer;
  config: boolean;
}

interface EncoderNative {
  /** 启动视频编码器，返回输入 surfaceId（十进制字符串）；失败返回空串 */
  start(width: number, height: number, fps: number, bitrate: number, gopSec: number,
    cb: (frame: H264Frame) => void): string;
  /** 运行中改码率/GOP/帧率；false 表示不支持动态改 */
  setParameter(bitrate: number, gopSec: number, fps: number): boolean;
  /** 停止视频编码 */
  stop(): boolean;
  /** 编码器是否运行中 */
  isRunning(): boolean;
  /** 请求下一帧编码为 IDR 关键帧；未运行返回 false */
  forceIdr(): boolean;
  /** 启动 AAC 编码，回调输出 AAC 帧 */
  startAudio(sampleRate: number, channels: number, bitrate: number,
    cb: (frame: AacFrame) => void): boolean;
  /** 写入一帧 PCM（S16LE） */
  writePcm(buf: ArrayBuffer): boolean;
  /** 取 AAC 配置（AudioSpecificConfig） */
  getAsc(): ArrayBuffer;
  /** 停止 AAC 编码 */
  stopAudio(): boolean;
  /** AAC 编码器是否运行中 */
  isAudioRunning(): boolean;
}

declare const encoderNative: EncoderNative;
export default encoderNative;
