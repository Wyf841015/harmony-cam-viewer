/**
 * 全局常量。纯观看客户端：只保留连接/播放/主题相关的偏好键。
 * （视觉 token 全部在 common/Theme.ets，这里的 Palette / Metrics 已无引用，删掉避免两套标准。）
 */
export class NetConst {
  static readonly HTTP_PORT: number = 8080;
  static readonly RTSP_PORT: number = 8554;
  /** MJPEG multipart 边界（与安卓 MjpegServer.kt:168 的 BOUNDARY 对齐） */
  static readonly BOUNDARY: string = 'camstreamframe';
  /** TCPSocket 单次 send 上限：MJPEG 帧分片发，避免大帧写入失败 */
  static readonly CHUNK: number = 60 * 1024;
}

export class PrefKey {
  static readonly PREF: string = 'camstream';
  static readonly LAST_HOST: string = 'last_host';
  static readonly LAST_PWD: string = 'last_pwd';
  static readonly REMEMBER: string = 'remember';
  static readonly DARK: string = 'dark';
  static readonly PROTOCOL: string = 'protocol';
  /** 最近连接（host|proto|name|time 的 JSON 数组），与「我的服务器」分开存 */
  static readonly RECENT: string = 'recent';
  /** TLS 信任设置：自定义 CA PEM、证书/SPKI SHA-256 pin、显式不安全降级开关 */
  static readonly TLS_CA_PEM: string = 'tls_ca_pem';
  static readonly TLS_CERT_PIN: string = 'tls_cert_pin';
  static readonly TLS_ALLOW_SELF_SIGNED: string = 'tls_allow_self_signed';
}

/**
 * 外部唤起参数的内存传递。
 * 不能用 AppStorage：它是 UI 线程状态，Ability.onCreate 阶段 set 的值会被
 * 随后 windowStage.loadContent 的 UI 初始化覆盖（真机实测：参数收到了，
 * 但 onWindowStageCreate 读到的 active 是 false，仍停在 ModeSelect）。
 * 纯静态字段跨 onCreate → onWindowStageCreate → 页面 aboutToAppear 全程可靠。
 */
export class DeeplinkCache {
  static params: string = '';
  static active: boolean = false;
}
