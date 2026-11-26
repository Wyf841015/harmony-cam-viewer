/**
 * @ohos/webrtc@1.0.2 的具名导出（手工重建）
 *
 * 为什么需要这个文件：该 ohpm 包的 `main` 是 **Index.ets**（ArkTS 源文件），
 * 其内容是：
 *     import webrtc from 'libohos_webrtc.so'
 *     export default webrtc;
 *     export { Logging, LoggingSeverity } from './src/main/ets/log/Logging'
 *     export { VideoRenderController, ScalingMode } from './src/main/ets/xcomponent/VideoRenderController'
 * 而包内 `.d.ts`（libohos_webrtc/webrtc.d.ts）只描述 NAPI 层（default 对象的成员），
 * **不包含**上述具名导出。所以仅凭 .d.ts 做类型检查会误报
 * "has no exported member 'VideoRenderController'"。
 *
 * 以下签名逐条抄自 1.0.2 包内源码：
 *   src/main/ets/xcomponent/VideoRenderController.ets
 *   src/main/ets/log/Logging.ets
 */
import * as W from './webrtc';

export enum ScalingMode {
  Fill = 0,
  AspectFill = 1,
  AspectFit = 2,
}

export class VideoRenderController extends XComponentController {
  constructor();
  setVideoTrack(track: W.MediaStreamTrack | null): void;
  setMirror(mirror: boolean): void;
  setMirrorVertically(mirrorVertically: boolean): void;
  setScalingMode(mode: ScalingMode): void;
  onSurfaceCreated(surfaceId: string): void;
  onSurfaceChanged(surfaceId: string, rect: any): void;
  onSurfaceDestroyed(surfaceId: string): void;
}

export enum LoggingSeverity {
  VERBOSE = 0,
  INFO = 1,
  WARNING = 2,
  ERROR = 3,
  NONE = 4,
}

export class Logging {
  static injectLoggable(injectedLoggable: W.Loggable, severity: LoggingSeverity): void;
  static deleteInjectedLoggable(): void;
  static enableLogThreads(): void;
  static enableLogTimeStamps(): void;
  static enableLogToDebugOutput(severity: LoggingSeverity): void;
  static log(severity: LoggingSeverity, tag: string, message: string): void;
  static d(tag: string, message: string): void;
  static i(tag: string, message: string): void;
  static w(tag: string, message: string): void;
  static e(tag: string, message: string): void;
}
