#ifndef CAM_TLS_SUPPORT_H
#define CAM_TLS_SUPPORT_H

#include <cstdint>
#include <string>

// 统一网络连接封装：域名解析 + TCP 连接 + 可选 TLS(mbedTLS)
struct NetConn;

// TLS 证书校验策略（默认严格，禁止静默跳过）：
//   - 校验 X.509 证书链 + 主机名（mbedtls_ssl_set_hostname）
//   - 信任源：内置公共根 CA（rawfile/cacert.pem）+ 系统 CA 路径 + 用户导入 CA PEM
//   - 可选证书/SPKI SHA-256 pinning，作为证书链校验之上的额外身份约束；
//     自签内网设备请导入其根证书/自签证书 PEM（必要时再叠加 pin），不要关闭校验
//   - 仅显式 allowSelfSigned=true 时才允许无 CA/无 pin 的连接（不安全）
struct TlsPolicy {
    std::string caPem;            // 内置公共根 CA PEM（应用启动时从 rawfile 加载）
    std::string userCaPem;        // 用户导入的自定义 CA PEM（叠加，不覆盖内置 CA）
    std::string caFile;           // 可选：CA PEM 文件路径
    std::string pinSha256Hex;     // 可选：叶证书 DER 或 SPKI DER 的 SHA-256 hex（64 字符）
    bool allowSelfSigned = false; // 显式不安全开关
};

// 设置全局 TLS 策略（在建立连接前调用；线程安全）
void net_set_tls_policy(const TlsPolicy &policy);
// 读取当前 TLS 策略（线程安全）
TlsPolicy net_get_tls_policy();

// 建立连接。tls=true 时做 TLS 握手（SNI 用 host）。失败返回 nullptr。
NetConn *net_connect(const std::string &host, int port, bool tls, int connectTimeoutMs);

// 读数据。返回值语义：
//   >0  收到字节数
//    0  对端关闭
//   -1  致命错误
//   -2  超时/暂时无数据（对应 EAGAIN）
int net_read(NetConn *c, uint8_t *buf, size_t len);

// 写数据（阻塞写完整段）。失败返回 false。
bool net_write(NetConn *c, const uint8_t *buf, size_t len);

// 设置读超时
void net_set_timeout(NetConn *c, int seconds, int useconds);

// 取底层 socket fd（用于中断阻塞读）
int net_fd(NetConn *c);

// 只 shutdown（不释放），用于从其他线程打断阻塞读
void net_shutdown(NetConn *c);

// 关闭并释放连接
void net_close(NetConn *c);

#endif
