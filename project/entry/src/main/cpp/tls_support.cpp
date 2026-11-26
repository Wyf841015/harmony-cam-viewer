#include "tls_support.h"
#include <hilog/log.h>

#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <unistd.h>
#include <errno.h>
#include <cstring>

#include <mbedtls/ssl.h>
#include <mbedtls/entropy.h>
#include <mbedtls/ctr_drbg.h>
#include <mbedtls/net_sockets.h>
#include <mbedtls/debug.h>

#undef LOG_TAG
#define LOG_TAG "cam_tls"
#define LOGI(...) OH_LOG_INFO(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)

struct NetConn {
    int fd = -1;
    bool tls = false;
    mbedtls_ssl_context ssl;
    mbedtls_ssl_config conf;
    mbedtls_entropy_context entropy;
    mbedtls_ctr_drbg_context drbg;
    mbedtls_net_context netBio;
};

// ---- mbedtls bio 回调（直接用 fd）----
static int bio_send(void *ctx, const unsigned char *buf, size_t len) {
    int fd = *static_cast<int *>(ctx);
    int n = static_cast<int>(send(fd, buf, len, 0));
    if (n < 0) {
        return (errno == EAGAIN || errno == EWOULDBLOCK) ? MBEDTLS_ERR_SSL_WANT_WRITE
                                                         : MBEDTLS_ERR_NET_SEND_FAILED;
    }
    return n;
}

static int bio_recv(void *ctx, unsigned char *buf, size_t len) {
    int fd = *static_cast<int *>(ctx);
    int n = static_cast<int>(recv(fd, buf, len, 0));
    if (n < 0) {
        return (errno == EAGAIN || errno == EWOULDBLOCK) ? MBEDTLS_ERR_SSL_WANT_READ
                                                         : MBEDTLS_ERR_NET_RECV_FAILED;
    }
    return n;
}

NetConn *net_connect(const std::string &host, int port, bool tls, int connectTimeoutMs) {
    // 1) 域名解析：AF_UNSPEC，兼容只有 AAAA(IPv6) 记录的中转域名
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = 0;
    struct addrinfo *res = nullptr;
    int rc = getaddrinfo(host.c_str(), std::to_string(port).c_str(), &hints, &res);
    if (rc != 0 || res == nullptr) {
        LOGE("getaddrinfo failed %{public}s rc=%{public}d", host.c_str(), rc);
        return nullptr;
    }

    // 2) TCP 连接：逐个候选地址尝试（IPv6 优先）
    int fd = -1;
    int lastErrno = 0;
    struct timeval ctv;
    ctv.tv_sec = connectTimeoutMs / 1000;
    ctv.tv_usec = (connectTimeoutMs % 1000) * 1000;
    for (struct addrinfo *ai = res; ai != nullptr; ai = ai->ai_next) {
        int s = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (s < 0) { lastErrno = errno; continue; }
        int flag = 1;
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &flag, sizeof(flag));
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &ctv, sizeof(ctv));
        if (connect(s, ai->ai_addr, ai->ai_addrlen) == 0) {
            fd = s;
            LOGI("connect ok %{public}s:%{public}d family=%{public}d",
                 host.c_str(), port, (int)ai->ai_family);
            break;
        }
        lastErrno = errno;
        LOGE("connect try family=%{public}d failed errno=%{public}d",
             (int)ai->ai_family, errno);
        close(s);
    }
    freeaddrinfo(res);
    if (fd < 0) {
        LOGE("connect %{public}s:%{public}d all addrs failed errno=%{public}d",
             host.c_str(), port, lastErrno);
        return nullptr;
    }
    LOGI("tcp connected %{public}s:%{public}d tls=%{public}d", host.c_str(), port, (int)tls);

    NetConn *c = new NetConn();
    c->fd = fd;
    c->tls = tls;
    if (!tls) return c;

    // 3) TLS 握手（不校验证书链：中转/自签证书场景）
    mbedtls_ssl_init(&c->ssl);
    mbedtls_ssl_config_init(&c->conf);
    mbedtls_entropy_init(&c->entropy);
    mbedtls_ctr_drbg_init(&c->drbg);
    if (mbedtls_ctr_drbg_seed(&c->drbg, mbedtls_entropy_func, &c->entropy,
                              (const unsigned char *)"camstream", 9) != 0) {
        LOGE("ctr_drbg_seed failed");
        net_close(c); return nullptr;
    }
    if (mbedtls_ssl_config_defaults(&c->conf, MBEDTLS_SSL_IS_CLIENT,
                                    MBEDTLS_SSL_TRANSPORT_STREAM,
                                    MBEDTLS_SSL_PRESET_DEFAULT) != 0) {
        LOGE("ssl_config_defaults failed");
        net_close(c); return nullptr;
    }
    mbedtls_ssl_conf_authmode(&c->conf, MBEDTLS_SSL_VERIFY_NONE);
    mbedtls_ssl_conf_rng(&c->conf, mbedtls_ctr_drbg_random, &c->drbg);
    mbedtls_ssl_conf_min_tls_version(&c->conf, MBEDTLS_SSL_VERSION_TLS1_2);
    if (mbedtls_ssl_setup(&c->ssl, &c->conf) != 0) {
        LOGE("ssl_setup failed");
        net_close(c); return nullptr;
    }
    if (mbedtls_ssl_set_hostname(&c->ssl, host.c_str()) != 0) {
        LOGE("ssl_set_hostname failed");
        net_close(c); return nullptr;
    }
    c->netBio.fd = fd;
    mbedtls_ssl_set_bio(&c->ssl, &c->netBio, bio_send, bio_recv, nullptr);

    while (true) {
        rc = mbedtls_ssl_handshake(&c->ssl);
        if (rc == 0) break;
        if (rc == MBEDTLS_ERR_SSL_WANT_READ || rc == MBEDTLS_ERR_SSL_WANT_WRITE) continue;
        LOGE("ssl handshake failed -0x%{public}x", -rc);
        net_close(c); return nullptr;
    }
    LOGI("tls handshake ok, cipher=%{public}s", mbedtls_ssl_get_ciphersuite(&c->ssl));
    return c;
}

int net_read(NetConn *c, uint8_t *buf, size_t len) {
    if (c == nullptr) return -1;
    if (!c->tls) {
        int n = static_cast<int>(recv(c->fd, buf, len, 0));
        if (n > 0) return n;
        if (n == 0) return 0; // EOF
        return (errno == EAGAIN || errno == EWOULDBLOCK) ? -2 : -1;
    }
    int ret = mbedtls_ssl_read(&c->ssl, buf, len);
    if (ret > 0) return ret;
    if (ret == 0) return -1;
    if (ret == MBEDTLS_ERR_SSL_WANT_READ || ret == MBEDTLS_ERR_SSL_WANT_WRITE) return -2;
    if (ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY ||
        ret == MBEDTLS_ERR_NET_CONN_RESET) return 0;
    return -1;
}

bool net_write(NetConn *c, const uint8_t *buf, size_t len) {
    if (c == nullptr) return false;
    if (!c->tls) {
        size_t off = 0;
        while (off < len) {
            ssize_t n = send(c->fd, buf + off, len - off, MSG_NOSIGNAL);
            if (n <= 0) {
                if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) continue;
                return false;
            }
            off += static_cast<size_t>(n);
        }
        return true;
    }
    size_t off = 0;
    while (off < len) {
        int n = mbedtls_ssl_write(&c->ssl, buf + off, len - off);
        if (n > 0) { off += static_cast<size_t>(n); continue; }
        if (n == MBEDTLS_ERR_SSL_WANT_READ || n == MBEDTLS_ERR_SSL_WANT_WRITE) continue;
        return false;
    }
    return true;
}

void net_set_timeout(NetConn *c, int seconds, int useconds) {
    if (c == nullptr) return;
    struct timeval tv;
    tv.tv_sec = seconds;
    tv.tv_usec = useconds;
    setsockopt(c->fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(c->fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
}

int net_fd(NetConn *c) {
    return (c == nullptr) ? -1 : c->fd;
}

// 只 shutdown 不释放：用于从别的线程打断阻塞读。
// 直接 net_close 会让正在 net_read 的线程用已释放的 mbedtls 上下文 → 崩溃
void net_shutdown(NetConn *c) {
    if (c == nullptr || c->fd < 0) return;
    ::shutdown(c->fd, SHUT_RDWR);
}

void net_close(NetConn *c) {
    if (c == nullptr) return;
    if (c->tls) {
        mbedtls_ssl_close_notify(&c->ssl);
        mbedtls_ssl_free(&c->ssl);
        mbedtls_ssl_config_free(&c->conf);
        mbedtls_ctr_drbg_free(&c->drbg);
        mbedtls_entropy_free(&c->entropy);
    }
    if (c->fd >= 0) { close(c->fd); c->fd = -1; }
    delete c;
}
