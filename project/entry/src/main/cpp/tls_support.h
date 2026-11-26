#ifndef CAM_TLS_SUPPORT_H
#define CAM_TLS_SUPPORT_H

#include <cstdint>
#include <string>

// 统一网络连接封装：域名解析 + TCP 连接 + 可选 TLS(mbedTLS, 不校验证书链)
struct NetConn;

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
