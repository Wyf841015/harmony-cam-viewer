/**
 * `@ohos/webrtc` 的类型入口（paths 映射指向本文件）
 *
 * 复刻包内 Index.ets 的导出形状：
 *   default = NAPI 层对象（成员见 ./webrtc.d.ts 的具名导出）
 *   具名    = ./webrtc-ets.d.ts 里从 ArkTS 源码重建的类/枚举
 */
import * as W from './webrtc';

declare const webrtcDefault: typeof W;

export default webrtcDefault;
export * from './webrtc';
export * from './webrtc-ets';
