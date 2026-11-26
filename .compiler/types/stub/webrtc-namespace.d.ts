/**
 * 让 `webrtc.Xxx` 能在**类型位置**使用。
 *
 * 背景：包内 Index.ets 是 `import webrtc from 'libohos_webrtc.so'; export default webrtc;`，
 * 项目据此写 `import webrtc from '@ohos/webrtc'` 并把 `webrtc` 同时当命名空间用
 * （`let c: webrtc.RTCConfiguration`）。ArkTS 允许这么写，TS 不允许 ——
 * default 导入只带来"值含义"，类型位置会报 TS2503 "Cannot find namespace 'webrtc'"。
 *
 * 办法：在全局作用域补一个同名 namespace，只提供类型别名。局部（import 进来的）
 * 只有值含义，TS 找命名空间含义时会向上解析到这份全局声明，两边互不冲突。
 */
import * as W from '../third/webrtc/webrtc';

declare global {
  namespace webrtc {
    type MediaStreamTrack = W.MediaStreamTrack;
    type PeerConnectionFactory = W.PeerConnectionFactory;
    type RTCConfiguration = W.RTCConfiguration;
    type RTCIceCandidate = W.RTCIceCandidate;
    type RTCPeerConnection = W.RTCPeerConnection;
    type RTCPeerConnectionIceEvent = W.RTCPeerConnectionIceEvent;
    type RTCSessionDescriptionInit = W.RTCSessionDescriptionInit;
    type RTCStats = W.RTCStats;
    type RTCStatsReport = W.RTCStatsReport;
    type RTCTrackEvent = W.RTCTrackEvent;
  }
}
