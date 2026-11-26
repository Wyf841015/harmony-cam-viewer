#include "rtsp_client.h"
#include "base64.h"
#include "sps_parser.h"

#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <errno.h>
#include <hilog/log.h>

#include <thread>
#include <cstring>
#include <ctime>
#include <chrono>
#include <sstream>
#include <regex>
#include <mutex>
#include <unordered_map>
#include <algorithm>

#undef LOG_TAG
#define LOG_TAG "cam_rtsp"
#define LOGI(...) OH_LOG_INFO(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)

static const int CONNECT_TIMEOUT_MS = 12000;
static const int READ_TIMEOUT_MS = 15000;
static const size_t MAX_RESPONSE = 64 * 1024;

static void sleep_ms(int ms) {
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)(ms % 1000) * 1000000L;
    nanosleep(&ts, nullptr);
}

// 注意：OHOS 的 libc++ 不支持 (?i) 内联修饰符（那是 GNU 扩展），
// 构造 std::regex("(?i)...") 会抛 std::regex_error；异常从工作线程抛出
// 且无人捕获 → std::terminate → abort() → 应用直接退出（SIGABRT）。
// 统一走这里：用 std::regex::icase 标志，并 try/catch 兜底。
//
// 握手期间会调用几十次 reSearch；原来每次都现场编译一遍正则（单次数百微秒），
// 现在按 pattern 缓存编译结果，只编译一次。
static const std::regex &cachedRegex(const std::string &pat) {
    static std::mutex mtx;
    static std::unordered_map<std::string, std::regex> cache;
    std::lock_guard<std::mutex> lk(mtx);
    auto it = cache.find(pat);
    if (it != cache.end()) return it->second;
    // 编译失败会抛异常，交由 reSearch 捕获
    auto res = cache.emplace(pat, std::regex(pat, std::regex::icase));
    return res.first->second;
}

static bool reSearch(const std::string &text, const char *pat, size_t group, std::string &out) {
    try {
        const std::regex &re = cachedRegex(pat);
        std::smatch m;
        if (std::regex_search(text, m, re) && m.size() > group) {
            out = m[group].str();
            return true;
        }
    } catch (const std::exception &e) {
        LOGE("regex error: %{public}s", e.what());
    }
    return false;
}

RtspClient::RtspClient()
    : port_(8554), tunnel_(false), tls_(false), cseq_(0), audioPt_(97),
      chunked_(false), chunkRemaining_(0), running_(false) {}

RtspClient::~RtspClient() { stop(); }

std::string RtspClient::basicAuth() const {
    // 用户名服务端不校验，固定 camstream
    std::string raw = "camstream:" + password_;
    static const char *T = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string out;
    for (size_t i = 0; i < raw.size(); i += 3) {
        int a = (unsigned char)raw[i];
        int b = (i + 1 < raw.size()) ? (unsigned char)raw[i + 1] : 0;
        int c = (i + 2 < raw.size()) ? (unsigned char)raw[i + 2] : 0;
        out += T[a >> 2];
        out += T[((a & 3) << 4) | (b >> 4)];
        out += (i + 1 < raw.size()) ? T[((b & 15) << 2) | (c >> 6)] : '=';
        out += (i + 2 < raw.size()) ? T[c & 63] : '=';
    }
    return "Basic " + out;
}

void RtspClient::start(const std::string &host, int port, bool tunnel, bool tls,
                       const std::string &password, const std::string &cookie,
                       NalCallback onNal, CodecConfigCallback onCodec,
                       RtspStatusCallback onStatus, StreamInfoCallback onStreamInfo) {
    host_ = host; port_ = port; tunnel_ = tunnel; tls_ = tls;
    password_ = password; cookie_ = cookie;
    cseq_ = 0; session_.clear(); sid_.clear();
    hasAudio_ = false; audioChannel_ = 2; audioAsc_.clear(); audioControl_.clear();
    audioStarted_ = false;
    onStatus_ = onStatus;
    onStreamInfo_ = onStreamInfo;
    depacketizer_.setCallbacks(onNal, onCodec);
    // 新会话清掉上一轮遗留的流数据（属于旧连接，不能再混进新流）
    pendingStream_.clear();
    /* 必须先收旧线程再置 running_=true：旧顺序先置 true 再 join，
       旧线程的 while(running_) 看到 true 永不退出 → join 永久阻塞（重连卡死）。 */
    stop();
    running_ = true;
    thread_ = std::thread(&RtspClient::runLoop, this);
}

void RtspClient::stop() {
    running_ = false;
    // 只 shutdown 不 close：直接释放会让正在 net_read 的线程用已释放内存。
    // atomic::load 拿到快照后判断，工作线程 close 时会 exchange(nullptr)。
    NetConn *c = nullptr;
    {
        std::lock_guard<std::mutex> lk(connMtx_);
        c = conn_;
        if (c != nullptr) net_shutdown(c);
    }
    if (thread_.joinable()) thread_.join(); // 等线程退出后由它自己 closeSockets
    closeSockets();
}

int RtspClient::readTunnelData(uint8_t *buf, size_t len) {
    if (conn_ == nullptr) return -1;
    if (!chunked_) return net_read(conn_, buf, len);

    if (chunkRemaining_ == 0) {
        /* 读 chunk 长度行（十六进制，可能带 ; 扩展）。
           逐字节读且跨调用续读：TCP 段边界落在行中间时，-2 超时返回前
           已消费的字符必须存进 chunkLineBuf_，否则下次重读会把这些数字
           丢掉 —— 解出来的长度错位，整个 chunked 流从此失步。 */
        if (chunkLineLen_ < 0) chunkLineLen_ = 0;
        bool lineDone = false;
        while (!lineDone) {
            char ch;
            int r = net_read(conn_, (uint8_t *)&ch, 1);
            if (r <= 0) return (r == -2) ? -2 : -1; // 行未完成，缓存保留续读
            if (ch == '\n') {
                lineDone = true;
            } else if (ch != '\r' && chunkLineLen_ < 15) {
                chunkLineBuf_[chunkLineLen_++] = ch;
            }
        }
        chunkLineBuf_[chunkLineLen_] = 0;
        chunkLineLen_ = -1;
        chunkRemaining_ = strtoul(chunkLineBuf_, nullptr, 16);
        if (chunkRemaining_ == 0) {
            // 结束块，吃掉尾部 \r\n
            char tail[8]; net_read(conn_, (uint8_t *)tail, 8);
            return 0;
        }
    }
    size_t want = std::min(len, chunkRemaining_);
    int got = net_read(conn_, buf, want);
    if (got > 0) {
        chunkRemaining_ -= got;
        if (chunkRemaining_ == 0) {
            /* chunk 末尾的 CRLF 必须读满 2 字节。
               旧写法忽略返回值：TCP 段边界恰好落在 CRLF 处时只读到 1 字节
               甚至超时 0 字节，残留的 '\r'/'\n' 会被下一次当成 chunk 长度行，
               解析出 0 后走"结束块"分支再吞 8 字节真实数据 —— 解析器整体
               失步，表现为日志里 other 计数增长（每次跳过 4~64KB 码流），
               GOP 中段整段丢失，解码输出断崖下跌到 0~2fps。 */
            char crlf[2]; size_t crlfGot = 0; int crlfWait = 0;
            while (crlfGot < 2) {
                int r = net_read(conn_, (uint8_t *)crlf + crlfGot, 2 - crlfGot);
                if (r > 0) { crlfGot += (size_t)r; crlfWait = 0; continue; }
                if (r == -2 && ++crlfWait < 30) continue; // 超时重等，最多 30 次
                return -1;                                // 连接错误或长时间无数据
            }
        }
    }
    return got;
}

bool RtspClient::openSockets() {
    conn_ = net_connect(host_, port_, tls_, CONNECT_TIMEOUT_MS);
    if (conn_ == nullptr) return false;

    if (tunnel_) {
        // HTTP GET 握手：服务端分配 x-sessioncookie（Lucky 等反代收到自定义
        // x-sessioncookie 会直接 502，所以这里不能自己带，只能读响应）
        std::string head;
        for (int attempt = 0; attempt < 3; ++attempt) {
            if (attempt > 0) {
                net_close(conn_);
                conn_ = net_connect(host_, port_, tls_, CONNECT_TIMEOUT_MS);
                if (conn_ == nullptr) return false;
            }
            char get[1024];
            int n = snprintf(get, sizeof(get),
                "GET /rtsp HTTP/1.1\r\n"
                "Host: %s:%d\r\n"
                "%s"
                "Accept: application/x-rtsp-tunneled, */*\r\n"
                "%s"
                "User-Agent: CamStream-Harmony/1.0\r\n"
                "Pragma: no-cache\r\n\r\n",
                host_.c_str(), port_,
                cookie_.empty() ? "" : ("Cookie: " + cookie_ + "\r\n").c_str(),
                password_.empty() ? "" : ("Authorization: " + basicAuth() + "\r\n").c_str());
            if (!net_write(conn_, (const uint8_t *)get, (size_t)n)) {
                LOGE("send GET failed"); return false;
            }
            head.clear(); char ch;
            while (head.size() < 8192) {
                int r = net_read(conn_, (uint8_t *)&ch, 1);
                if (r <= 0) break;
                head += ch;
                if (head.size() >= 4 && head.compare(head.size() - 4, 4, "\r\n\r\n") == 0) break;
            }
            if (head.find(" 200") != std::string::npos) break;
            LOGE("tunnel GET not 200 (try %{public}d): %{public}s", attempt,
                 head.substr(0, 80).c_str());
            if (attempt == 2) { closeSockets(); return false; }
            // 服务端隧道槽位要用完才回收，重试必须间隔开，否则只是继续堆泄漏
            sleep_ms(1500 * (attempt + 1));
        }
        chunked_ = head.find("chunked") != std::string::npos;
        std::string sidVal;
        if (reSearch(head, "x-sessioncookie:\\s*([A-Za-z0-9_-]{1,64})", 1, sidVal)) sid_ = sidVal;
        if (sid_.empty()) sid_ = "camharmony0000001";
        LOGI("tunnel ready sid=%{public}s chunked=%{public}d", sid_.c_str(), (int)chunked_);
    }
    return true;
}

void RtspClient::closeSockets() {
    // 与 stop() 的 shutdown 共用 connMtx_：先摘空再关，
    // 保证 shutdown 不会拿到已被释放的指针，也不会重复关同一个 fd。
    NetConn *c = nullptr;
    {
        std::lock_guard<std::mutex> lk(connMtx_);
        c = conn_;
        conn_ = nullptr;
    }
    if (c != nullptr) net_close(c);
}

std::string RtspClient::buildRequest(const std::string &method, const std::string &url,
                                     const std::string &extraHeaders, const std::string &session) {
    std::string req = method + " " + url + " RTSP/1.0\r\n";
    req += "CSeq: " + std::to_string(cseq_) + "\r\n";
    req += "User-Agent: CamStream-Harmony/1.0\r\n";
    if (!password_.empty()) req += "Authorization: " + basicAuth() + "\r\n";
    if (!session.empty()) req += "Session: " + session + "\r\n";
    if (!extraHeaders.empty()) req += extraHeaders + "\r\n";
    req += "\r\n";
    return req;
}

bool RtspClient::sendRtspBytes(const std::string &req) {
    if (tunnel_) {
        // 每条请求新建 POST 连接，真实 Content-Length，写完即关（安卓踩坑）
        NetConn *ps = net_connect(host_, port_, tls_, CONNECT_TIMEOUT_MS);
        if (ps == nullptr) return false;
        std::string head = "POST /rtsp HTTP/1.1\r\nHost: " + host_ + ":" + std::to_string(port_) + "\r\n"
            + "x-sessioncookie: " + sid_ + "\r\n"
            + (cookie_.empty() ? "" : ("Cookie: " + cookie_ + "\r\n"))
            + "Content-Type: application/x-rtsp-tunnelled\r\n"
            + (password_.empty() ? "" : ("Authorization: " + basicAuth() + "\r\n"))
            + "Content-Length: " + std::to_string(req.size()) + "\r\n"
            + "Pragma: no-cache\r\n\r\n";
        std::string full = head + req;
        bool ok = net_write(ps, (const uint8_t *)full.data(), full.size());
        // 等服务端消费请求（防过早关闭截断 POST 体）。
        // 原来等 1 秒，握手 4 条请求就白等 4 秒（启动慢的主因）；
        // 服务端同机会立刻回，200ms 足够，慢链路才走到超时。
        if (ok) {
            uint8_t drop[512];
            net_set_timeout(ps, 0, 200);
            net_read(ps, drop, sizeof(drop));
        }
        net_close(ps);
        return ok;
    }
    return net_write(conn_, (const uint8_t *)req.data(), req.size());
}

bool RtspClient::sendRequest(const std::string &method, const std::string &url,
                             const std::string &extraHeaders, const std::string &session,
                             std::string &responseOut) {
    cseq_++;
    std::string req = buildRequest(method, url, extraHeaders, session);
    if (!sendRtspBytes(req)) return false;
    return readResponse(cseq_, responseOut);
}

bool RtspClient::sendRequestStreaming(const std::string &method, const std::string &url,
                                      const std::string &extraHeaders, const std::string &session,
                                      std::string &responseOut) {
    cseq_++;
    std::string req = buildRequest(method, url, extraHeaders, session);
    if (!sendRtspBytes(req)) return false;
    return readResponseStreaming(cseq_, responseOut, 6000);
}

bool RtspClient::readResponse(int expectCSeq, std::string &responseOut) {
    std::vector<char> resp(MAX_RESPONSE);
    size_t len = 0;
    net_set_timeout(conn_, READ_TIMEOUT_MS / 1000, 0);

    while (running_ && len < MAX_RESPONSE) {
        // 先剥掉可能夹在响应前面的 interleaved 帧（RTP/RTCP，$ 开头），
        // 否则二进制数据会被当成 RTSP 头解析
        while (len >= 4 && (uint8_t)resp[0] == 0x24) {
            size_t flen = ((size_t)(uint8_t)resp[2] << 8) | (uint8_t)resp[3];
            if (len < 4 + flen) break;
            memmove(resp.data(), resp.data() + 4 + flen, len - 4 - flen);
            len -= 4 + flen;
        }

        std::string text(resp.data(), len);
        size_t end = text.find("\r\n\r\n");
        if (end != std::string::npos && (uint8_t)resp[0] != 0x24) {
            std::string head = text.substr(0, end);
            std::string cseqVal;
            bool cseqOk = !reSearch(head, "CSeq:\\s*(\\d+)", 1, cseqVal)
                          || std::atoi(cseqVal.c_str()) == expectCSeq;
            if (cseqOk) {
                size_t bodyLen = 0;
                std::string clVal;
                if (reSearch(head, "Content-Length:\\s*(\\d+)", 1, clVal)) {
                    bodyLen = (size_t)strtoul(clVal.c_str(), nullptr, 10);
                }
                size_t need = end + 4 + bodyLen;
                if (len >= need) {
                    responseOut.assign(resp.data(), need);
                    /* 响应后的残余字节（服务端回 PLAY 响应时已经开始推 RTP，
                       二者常在同一 TCP 段里到达）必须移交主循环——直接丢弃
                       会造成初始失步，随后每个 GOP 的 IDR 都被判 broken。 */
                    if (len > need) {
                        pendingStream_.assign(resp.data() + need, resp.data() + len);
                    }
                    return true;
                }
            } else if (end > 0) {
                // CSeq 不匹配：整段丢掉，继续等自己的响应
                memmove(resp.data(), resp.data() + end + 4, len - end - 4);
                len -= end + 4;
                continue;
            }
        }
        uint8_t buf[4096];
        int got = readTunnelData(buf, sizeof(buf));
        if (got < 0) {
            if (got == -2) continue;      // 超时/暂无数据
            break;
        }
        if (got == 0) continue;
        // 必须夹住剩余空间：循环条件只保证进入时 len < MAX_RESPONSE，
        // 这里最多会写 4096 字节，响应接近 64KB 时会写爆 vector（堆破坏 → SIGABRT）。
        size_t room = MAX_RESPONSE - len;
        if (room == 0) break;
        size_t take = std::min<size_t>((size_t)got, room);
        memcpy(resp.data() + len, buf, take);
        len += take;
    }
    return false;
}

bool RtspClient::readResponseStreaming(int expectCSeq, std::string &responseOut, int timeoutMs) {
    std::vector<uint8_t> acc;
    acc.reserve(128 * 1024);
    // 接手上一阶段（readResponse/前一次流式读）留下的未消费字节，保证流无缝
    if (!pendingStream_.empty()) {
        acc.insert(acc.end(), pendingStream_.begin(), pendingStream_.end());
        pendingStream_.clear();
    }
    uint8_t buf[32 * 1024];
    auto t0 = std::chrono::steady_clock::now();

    while (running_) {
        // ── 从已收数据里找响应，其它字节按交错帧派发 ──
        size_t off = 0;
        bool got = false;
        while (off < acc.size()) {
            size_t avail = acc.size() - off;
            if (acc[off] == 0x24 && avail >= 4) {
                int ch = acc[off + 1];
                size_t flen = ((size_t)acc[off + 2] << 8) | acc[off + 3];
                if (flen > 8192) { ++off; continue; } // 假帧头（失步垃圾），向前扫
                if (avail < 4 + flen) break;
                dispatchInterleaved(acc.data() + off + 4, flen, ch);
                off += 4 + flen;
                continue;
            }
            if (avail >= 8 && memcmp(acc.data() + off, "RTSP/1.0", 8) == 0) {
                size_t e = std::string::npos;
                for (size_t i = off; i + 3 < acc.size(); ++i) {
                    if (acc[i] == '\r' && acc[i + 1] == '\n' && acc[i + 2] == '\r' && acc[i + 3] == '\n') {
                        e = i;
                        break;
                    }
                }
                if (e == std::string::npos) break;
                std::string head((const char *)acc.data() + off, e - off);
                size_t bodyLen = 0;
                std::string clVal;
                if (reSearch(head, "Content-Length:\\s*(\\d+)", 1, clVal)) {
                    bodyLen = (size_t)strtoul(clVal.c_str(), nullptr, 10);
                }
                size_t need = (e - off) + 4 + bodyLen;
                if (avail < need) break;
                std::string resp((const char *)acc.data() + off, need);
                off += need;
                std::string cseqVal;
                bool match = !reSearch(resp, "CSeq:\\s*(\\d+)", 1, cseqVal)
                             || expectCSeq < 0
                             || std::atoi(cseqVal.c_str()) == expectCSeq;
                if (match) {
                    responseOut = resp;
                    got = true;
                    break;
                }
                continue;
            }
            ++off; // 未知字节（乱码/残包）跳过
        }
        if (got) {
            // 响应拿到了，但 acc 里 off 之后还压着已读入的流数据（多为 RTP），
            // 必须移交主循环，不能丢弃（丢字节 = seq 断档 = IDR 被判 broken）
            pendingStream_.assign(acc.begin() + off, acc.end());
            return true;
        }
        if (off > 0) acc.erase(acc.begin(), acc.begin() + off);
        if (acc.size() > 512 * 1024) acc.clear();

        long long spent = std::chrono::duration_cast<std::chrono::milliseconds>(
                              std::chrono::steady_clock::now() - t0).count();
        if (spent >= timeoutMs) {
            pendingStream_.assign(acc.begin(), acc.end());
            return false;
        }

        net_set_timeout(conn_, 1, 0);
        int n = readTunnelData(buf, sizeof(buf));
        if (n > 0) {
            acc.insert(acc.end(), buf, buf + n);
        } else if (n != -2) {
            pendingStream_.assign(acc.begin(), acc.end());
            return false; // 连接断了
        }
    }
    pendingStream_.assign(acc.begin(), acc.end());
    return false;
}

void RtspClient::dispatchInterleaved(const uint8_t *pkt, size_t len, int channel) {
    if (channel == videoChannel_) {
        depacketizer_.feed(pkt, len, -1);
    } else if (channel == audioChannel_) {
        handleAudioRtp(pkt, len);
    }
}

bool RtspClient::parseAudioSdp(const std::string &sdp) {
    size_t ap = sdp.find("m=audio");
    if (ap == std::string::npos) return false;
    std::string asec = sdp.substr(ap);
    size_t nm = asec.find("\nm=");
    if (nm != std::string::npos) asec = asec.substr(0, nm);
    std::string v;
    if (reSearch(asec, "rtpmap:(\\d+)\\s+MPEG4-GENERIC", 1, v)) audioPt_ = atoi(v.c_str());
    if (reSearch(asec, "MPEG4-GENERIC/(\\d+)", 1, v)) audioRate_ = atoi(v.c_str());
    if (reSearch(asec, "MPEG4-GENERIC/\\d+/(\\d+)", 1, v)) audioCh_ = atoi(v.c_str());
    audioAsc_.clear();
    if (reSearch(asec, "config=([0-9A-Fa-f]{2,32})", 1, v)) {
        for (size_t i = 0; i + 1 < v.size(); i += 2) {
            audioAsc_.push_back((uint8_t)strtol(v.substr(i, 2).c_str(), nullptr, 16));
        }
    }
    audioControl_.clear();
    if (reSearch(asec, "a=control:([^\\r\\n]+)", 1, v)) audioControl_ = v;
    LOGI("SDP audio: pt=%{public}d rate=%{public}d ch=%{public}d asc=%{public}zuB ctrl=%{public}s",
         audioPt_, audioRate_, audioCh_, audioAsc_.size(), audioControl_.c_str());
    return !audioAsc_.empty();
}

bool RtspClient::setupAudioTrack(const std::string &baseUrl, bool useStreaming) {
    std::string aurl;
    if (audioControl_.empty()) {
        aurl = baseUrl + "/track1";
    } else if (audioControl_.rfind("rtsp://", 0) == 0) {
        aurl = audioControl_;
    } else if (audioControl_[0] == '/') {
        aurl = "rtsp://" + host_ + ":" + std::to_string(port_) + audioControl_;
    } else {
        aurl = baseUrl + "/" + audioControl_;
    }
    const std::string transport =
        "Transport: RTP/AVP/TCP;unicast;interleaved=2-3\r\nBlocksize: 65535";
    std::string asetup;
    bool sent = useStreaming
        ? sendRequestStreaming("SETUP", aurl, transport, session_, asetup)
        : sendRequest("SETUP", aurl, transport, "", asetup);
    if (!sent || asetup.find(" 200") == std::string::npos) return false;
    std::string av;
    if (reSearch(asetup, "Session:\\s*([^;\\r\\n]+)", 1, av)) audioSession_ = av;
    std::string chv;
    if (reSearch(asetup, "interleaved=(\\d+)", 1, chv)) audioChannel_ = atoi(chv.c_str());
    LOGI("audio SETUP ok %{public}s channel=%{public}d", aurl.c_str(), audioChannel_);
    return true;
}

void RtspClient::startAudioOnce() {
    if (audioStarted_ || audioAsc_.empty()) return;
    audioStarted_ = true;
    if (onAudioCfg_) onAudioCfg_(audioAsc_, audioRate_, audioCh_);
}

void RtspClient::upgradeAudio() {
    const std::string baseUrl = "rtsp://" + host_ + ":" + std::to_string(port_) + "/live";
    // 服务端音频参数固定（AAC-LC / 16kHz / 单声道 / PT97 / track1 / config=1408）。
    // 先用缺省值把管线武装好，DESCRIBE 只当可选校准，不再挡在启动前面——
    // 隧道下这个响应时好时坏，旧逻辑为它多等了几秒甚至十几秒。
    if (audioAsc_.empty()) {
        audioAsc_ = {0x14, 0x08};
        audioRate_ = 16000;
        audioCh_ = 1;
        audioPt_ = 97;
        audioControl_ = "track1";
        LOGE("使用缺省 ASC 14 08 / 16kHz / mono / track1");
    }
    hasAudio_ = true;
    audioChannel_ = 2;

    // ① 先发 SETUP：服务端收到 track1 才会建轨/唤醒麦克风并开始推 RTP。
    //    旧顺序是「先等 2s → 补 DESCRIBE → 建管线 → 最后才 SETUP」，把音频流
    //    硬生生推迟 3 秒以上（实测 MJPEG 出声 3.4s）。SETUP 提前后只剩一个往返。
    audioRtpCnt_ = 0;
    bool setupOk = setupAudioTrack(baseUrl, true);
    LOGI("音频 SETUP 先发 → %{public}s channel=%{public}d",
         setupOk ? "OK" : "无响应(继续按 channel 2 收)", audioChannel_);

    // ② 不等任何响应，立刻建解码器 + 渲染器，音频包一到就开始解码出声
    startAudioOnce();
    LOGI("音频管线已启动 asc=%{public}zuB %{public}dHz %{public}dch",
         audioAsc_.size(), audioRate_, audioCh_);

    // ③ 等 1.5s 让服务端推出首包（期间照常渲染视频）。
    //    这段时间音频已经在并行解码，所以不额外增加出声延迟。
    std::string dummy;
    readResponseStreaming(-1, dummy, 1500);

    // ④ 兜底：1.5s 内没收到音频 RTP，说明 SETUP 可能被拒（麦克风还没被唤醒），
    //    补一次；仍无响应也继续按 channel 2 收，收到包会自愈启动。
    if (audioRtpCnt_ == 0) {
        LOGE("1.5s 内未收到音频 RTP，补发 SETUP");
        if (!setupAudioTrack(baseUrl, true)) {
            LOGE("补发 SETUP 无响应，继续按 channel 2 收音频");
        }
    } else {
        LOGI("音频 RTP 已到 %{public}d 包，无需补发", audioRtpCnt_);
    }
}

bool RtspClient::doHandshake(std::string &spsOut, std::string &ppsOut, int &w, int &h) {
    std::string url = "rtsp://" + host_ + ":" + std::to_string(port_) + "/live";
    std::string describe;
    if (!sendRequest("DESCRIBE", url, "Accept: application/sdp", "", describe)) {
        if (onStatus_) onStatus_(-1, "DESCRIBE 无响应");
        return false;
    }
    if (describe.find(" 200") == std::string::npos) {
        if (onStatus_) onStatus_(-2, describe.find("401") != std::string::npos ? "密码不对" : "DESCRIBE 失败");
        return false;
    }
    size_t sep = describe.find("\r\n\r\n");
    std::string sdp = sep != std::string::npos ? describe.substr(sep + 4) : "";

    // 解析 SDP：sprop-parameter-sets / a=control / 宽高
    std::string control = "";
    std::string psVal;
    if (reSearch(sdp, "sprop-parameter-sets=([^;\\r\\n]+)", 1, psVal)) {
        std::string ps = psVal;
        size_t comma = ps.find(',');
        std::string spsB64 = ps.substr(0, comma);
        std::string ppsB64 = comma != std::string::npos ? ps.substr(comma + 1) : "";
        std::vector<uint8_t> sps = base64_decode(spsB64);
        std::vector<uint8_t> pps = base64_decode(ppsB64);
        spsOut.assign(sps.begin(), sps.end());
        ppsOut.assign(pps.begin(), pps.end());
        SpsSize sz = parse_sps_size(sps);
        w = sz.width; h = sz.height;
        LOGI("SDP SPS/PPS: sps=%{public}zu pps=%{public}zu size=%{public}dx%{public}d",
             sps.size(), pps.size(), w, h);
    }
    std::string ctrlVal;
    if (reSearch(sdp, "a=control:([^\\r\\n]+)", 1, ctrlVal)) {
        control = ctrlVal;
    }

    // ── 音频轨（m=audio / MPEG4-GENERIC AAC）──
    bool hasAudio = parseAudioSdp(sdp);
    hasAudio_ = hasAudio;
    std::string controlUrl = control.empty() ? url :
        (control.rfind("rtsp://", 0) == 0 ? control :
         (!control.empty() && control[0] == '/' ? "rtsp://" + host_ + ":" + std::to_string(port_) + control : url + "/" + control));
    if (controlUrl.find("track") == std::string::npos && !control.empty()) {
        controlUrl = url + "/track0";
    }

    // SETUP：统一走 TCP interleaved 0-1（服务端 RtspServer 支持，隧道天然需要）
    std::string setup;
    if (!sendRequest("SETUP", controlUrl,
                     "Transport: RTP/AVP/TCP;unicast;interleaved=0-1\r\nBlocksize: 65535",
                     "", setup)) {
        if (onStatus_) onStatus_(-3, "SETUP 无响应");
        return false;
    }
    if (setup.find(" 200") == std::string::npos) {
        if (onStatus_) onStatus_(-4, "SETUP 失败");
        return false;
    }
    std::string sessVal;
    if (reSearch(setup, "Session:\\s*([^;\\r\\n]+)", 1, sessVal)) {
        session_ = sessVal;
    }

    // 音频轨 SETUP（interleaved=2-3，通道 2 收音频 RTP）
    if (hasAudio) {
        if (!setupAudioTrack(url)) {
            LOGE("audio SETUP failed (continue video only)");
            hasAudio = false;
        }
        hasAudio_ = hasAudio;
    }

    std::string play;
    if (!sendRequest("PLAY", url, "Range: npt=0.000-", session_, play)) {
        if (onStatus_) onStatus_(-5, "PLAY 无响应");
        return false;
    }
    if (play.find(" 200") == std::string::npos) {
        if (onStatus_) onStatus_(-6, "PLAY 失败");
        return false;
    }
    LOGI("handshake OK, session=%{public}s size=%{public}dx%{public}d audio=%{public}d",
         session_.c_str(), w, h, (int)hasAudio);
    // 通知上层用 SDP 的 SPS/PPS 配置解码器（在 RTP 数据到来之前）
    if (onStreamInfo_) {
        std::vector<uint8_t> s(spsOut.begin(), spsOut.end());
        std::vector<uint8_t> p(ppsOut.begin(), ppsOut.end());
        onStreamInfo_(s, p, w, h);
    }
    if (hasAudio && onAudioCfg_) {
        startAudioOnce();
    }
    if (onStatus_) onStatus_(0, "connected");
    return true;
}

void RtspClient::handleAudioRtp(const uint8_t *pkt, size_t len) {
    ++audioRtpCnt_;
    if (onAudioFrame_ == nullptr) {
        if (audioBadCnt_++ < 3) LOGE("audio rtp: no onAudioFrame callback");
        return;
    }
    // 兜底：已经收到音频 RTP 但渲染管线还没起（SETUP 响应丢失等异常路径）
    if (!audioStarted_ && !audioAsc_.empty()) {
        LOGI("收到音频 RTP 但管线未启动 → 兜底启动");
        startAudioOnce();
    }
    if (len < 16) return;
    int b0 = pkt[0];
    // RTP version 校验：解析器失步自愈后错位垃圾可能被路由到音频通道，
    // version!=2 的直接丢弃，防止垃圾数据伪装成 AU 喂给 AAC 解码器（噪音根源）
    if ((b0 >> 6) != 2) {
        if (audioBadCnt_++ < 5 || audioBadCnt_ % 50 == 0)
            LOGI("audio rtp: bad version b0=%{public}x (misaligned?)", b0);
        return;
    }
    // 音频 seq 连续性追踪：4K 突发把音频挤出隧道时量化丢包规模
    if (len >= 4) {
        uint16_t aseq = static_cast<uint16_t>((pkt[2] << 8) | pkt[3]);
        if (audioLastSeq_ >= 0) {
            uint16_t expect = static_cast<uint16_t>(audioLastSeq_ + 1);
            if (aseq != expect) {
                int miss = (int)aseq - (int)expect;
                if (miss < 0) miss += 65536;
                if (audioGapCnt_++ < 8 || audioGapCnt_ % 50 == 0)
                    LOGI("audio seq gap: missing %{public}d (burst/stall)", miss);
            }
        }
        audioLastSeq_ = aseq;
    }
    int csrcCount = b0 & 0x0F;
    bool ext = (b0 & 0x10) != 0;
    size_t hdr = 12 + (size_t)csrcCount * 4;
    if (ext) {
        if (len < hdr + 4) return;
        size_t extWords = ((size_t)pkt[hdr + 2] << 8) | pkt[hdr + 3];
        hdr += 4 + extWords * 4;
    }
    if (len < hdr + 6) return;
    const uint8_t *p = pkt + hdr;
    size_t avail = len - hdr;
    // AU-headers-length（单位 bit），每个 AU-header 16 bit（13 位长度 + 3 位索引）
    int bits = ((int)p[0] << 8) | p[1];
    if (bits < 16 || (bits % 16) != 0) return;
    const size_t auCount = static_cast<size_t>(bits / 16);
    const size_t hdrBytes = static_cast<size_t>(bits / 8);
    if (avail < 2 + hdrBytes) return;
    // RTP timestamp 换算成微秒，作为真实音频 pts（原来恒传 0）
    uint32_t ts = (static_cast<uint32_t>(pkt[4]) << 24) |
                  (static_cast<uint32_t>(pkt[5]) << 16) |
                  (static_cast<uint32_t>(pkt[6]) << 8) |
                  static_cast<uint32_t>(pkt[7]);
    int64_t ptsUs = static_cast<int64_t>(ts) * 1000000LL / (audioRate_ > 0 ? audioRate_ : 16000);

    // 逐个 AU 解析（服务端当前一包一 AU，但一包多 AU 时也正确）。
    // 全部校验通过后再投递，避免前面 AU 已送出、后面发现越界导致半包音频。
    struct AuSlice { const uint8_t *data; size_t len; };
    AuSlice slices[16];
    if (auCount > 16) return;
    size_t dataPos = 2 + hdrBytes;
    for (size_t i = 0; i < auCount; ++i) {
        uint32_t v = (static_cast<uint32_t>(p[2 + i * 2]) << 8) | p[3 + i * 2];
        size_t auSize = v >> 3;
        if (auSize == 0 || dataPos + auSize > avail) return;
        slices[i] = { p + dataPos, auSize };
        dataPos += auSize;
    }
    for (size_t i = 0; i < auCount; ++i) {
        if (++audioOkCnt_ <= 3 || audioOkCnt_ % 200 == 0) {
            LOGI("audio au #%{public}d count=%{public}zu size=%{public}zu pts=%{public}lld",
                 audioOkCnt_.load(), auCount, slices[i].len, (long long)ptsUs);
        }
        onAudioFrame_(slices[i].data, slices[i].len, ptsUs);
    }
}

void RtspClient::runLoop() {
    // 线程入口禁止让异常逃逸：std::terminate → abort() 会直接杀掉整个 App
    try {
        runLoopImpl();
    } catch (const std::exception &e) {
        LOGE("rtsp thread exception: %{public}s", e.what());
        if (onStatus_) onStatus_(-99, "拉流线程异常");
    } catch (...) {
        LOGE("rtsp thread unknown exception");
        if (onStatus_) onStatus_(-99, "拉流线程异常");
    }
    running_ = false;
    closeSockets();
}

void RtspClient::runLoopImpl() {
    if (!openSockets()) {
        if (onStatus_) onStatus_(-10, tls_ ? "TLS/连接失败：检查地址与网络" : "连接失败：检查地址/端口/网络");
        running_ = false;
        closeSockets();
        return;
    }
    std::string sps, pps; int w = 0, h = 0;
    if (!doHandshake(sps, pps, w, h)) {
        running_ = false;
        closeSockets();   // 必须关：否则服务端隧道槽位和 RTSP 会话都会被占死
        return;
    }

    // 恢复读超时为短等待，开始收 RTP
    net_set_timeout(conn_, 2, 0);

    // SDP 没带音频轨（相机端空闲时麦克风未启动）→ 播几秒唤醒后补加
    if (!hasAudio_) upgradeAudio();

    std::vector<uint8_t> acc;
    acc.reserve(256 * 1024);
    int cntPhantom = 0;
    // 接管握手/音频 SETUP 阶段读流时未消费的字节（含 RTP），防止字节缺口
    if (!pendingStream_.empty()) {
        acc.insert(acc.end(), pendingStream_.begin(), pendingStream_.end());
        pendingStream_.clear();
        LOGI("resume %zu pending bytes from setup phase", acc.size());
    }
    /* 游标式消费：原来每轮都 acc.erase(begin, begin+off) 把剩余数据整体前移，
       4K 高码率下每秒几百次、每次搬几十 KB。改为只推进游标，攒到一定量
       再做一次 memmove，把 O(包数×缓冲) 降到 O(整理次数×缓冲)。 */
    size_t cursor = 0;
    uint8_t buf[64 * 1024];
    int cntVideo = 0, cntAudio = 0, cntOther = 0;
    while (running_) {
        int n = readTunnelData(buf, sizeof(buf));
        if (n < 0) { if (n == -2) continue; break; }
        if (n == 0) continue;
        acc.insert(acc.end(), buf, buf + n);

        size_t offBefore = cursor;
        size_t off = cursor;
        while (running_ && off < acc.size()) {
            size_t avail = acc.size() - off;
            uint8_t b = acc[off];
            if (b == 0x24 && avail >= 4) { // $ 交织帧
                int channel = acc[off + 1];
                size_t len = (static_cast<size_t>(acc[off + 2]) << 8) | acc[off + 3];
                /* 假帧头识别：真实 RTP 包 ≤ ~1.5KB（MTU 分片，音频 272B），
                   大 len 只会出现在失步后的垃圾数据里。旧逻辑傻等 4+len 字节
                   （len 可达 60KB），等不满就一直 break，acc 涨到 256KB 被清空
                   ——一次吞掉约 450 个包，解析器永远无法重新对齐（真机实测
                   acc overflow 每 1.8s 一次、解码掉到 0~2fps 的元凶）。
                   跳过这个 0x24 继续向前扫，毫秒级重新对齐真包边界。 */
                if (len > 8192) {
                    if (++cntPhantom <= 3 || cntPhantom % 50 == 0) {
                        LOGI("phantom $ header ch=%{public}d len=%{public}zu skipped (n=%{public}d)",
                             channel, len, cntPhantom);
                    }
                    ++off;
                    continue;
                }
                if (avail < 4 + len) break;
                if (channel == videoChannel_) {
                    // 派发层 seq 追踪：RTP 头 seq 在 $头(4B) 后第 2~3 字节
                    if (len >= 14) {
                        uint16_t sq = (uint16_t)((acc[off + 6] << 8) | acc[off + 7]);
                        uint32_t ts = ((uint32_t)acc[off + 8] << 24) | ((uint32_t)acc[off + 9] << 16) |
                                      ((uint32_t)acc[off + 10] << 8) | acc[off + 11];
                        /* 按 RTP 时间戳统计服务端出帧率（ts 变化 = 新帧）：
                           彻底分清"服务端发得少"还是"客户端解得慢" */
                        if (ts != lastDispatchTs_) {
                            ++serverFrameCnt_;
                            lastDispatchTs_ = ts;
                        }
                        ++serverPktCnt_;
                        int64_t nowNs = std::chrono::duration_cast<std::chrono::nanoseconds>(
                            std::chrono::steady_clock::now().time_since_epoch()).count();
                        if (lastRateNs_ == 0) lastRateNs_ = nowNs;
                        if (nowNs - lastRateNs_ > 2000000000LL) {
                            LOGI("server fps=%{public}d pkt/s=%{public}d",
                                 serverFrameCnt_ * 1000 / (int)((nowNs - lastRateNs_) / 1000000LL),
                                 serverPktCnt_ * 1000 / (int)((nowNs - lastRateNs_) / 1000000LL));
                            serverFrameCnt_ = 0;
                            serverPktCnt_ = 0;
                            lastRateNs_ = nowNs;
                        }
                        if (lastDispatchSeq_ >= 0) {
                            uint16_t expect = (uint16_t)(lastDispatchSeq_ + 1);
                            if (sq != expect) {
                                static int dGap = 0;
                                if (dGap++ < 10 || dGap % 50 == 0) {
                                    int miss = (int)sq - (int)expect;
                                    if (miss < 0) miss += 65536;
                                    LOGI("dispatch seq gap: expect %{public}d got %{public}d missing %{public}d (len=%{public}zu)",
                                         (int)expect, (int)sq, miss, len);
                                }
                            }
                        }
                        lastDispatchSeq_ = sq;
                    }
                    depacketizer_.feed(acc.data() + off + 4, len, -1);
                    if (++cntVideo % 200 == 1) {
                        LOGI("interleaved: video=%{public}d audio=%{public}d other=%{public}d",
                             cntVideo, cntAudio, cntOther);
                    }
                } else if (channel == audioChannel_) {
                    ++cntAudio;
                    if (cntAudio <= 3 || cntAudio % 200 == 0) {
                        LOGI("audio rtp #%{public}d len=%{public}zu", cntAudio, len);
                    }
                    handleAudioRtp(acc.data() + off + 4, len);
                } else {
                    ++cntOther;
                    if (cntOther <= 5) {
                        LOGI("interleaved other channel=%{public}d len=%{public}zu", channel, len);
                    }
                }
                off += 4 + len;
            } else if (b == 'R') {
                // RTSP 响应（心跳等）：找到 \r\n\r\n 跳过
                size_t e = std::string::npos;
                for (size_t i = off; i + 3 < acc.size(); ++i) {
                    if (acc[i] == '\r' && acc[i+1] == '\n' && acc[i+2] == '\r' && acc[i+3] == '\n') { e = i + 4; break; }
                }
                if (e == std::string::npos) break;
                off = e;
            } else {
                ++off; // 未知字节丢弃，防死循环
            }
        }
        cursor = off;
        // 卡死自愈 + 诊断：本轮游标零推进且缓冲很大，说明游标停在失步垃圾上
        // （如 payload 里偶然的 'R'/假帧头），旧逻辑在这里傻等 2 秒直到
        // acc 涨满 256KB 被清空（一次丢约 450 个包）。改为丢 1 字节保推进。
        static int stuckLog = 0;
        if (off == offBefore && acc.size() > 128 * 1024) {
            if (stuckLog++ < 6 || stuckLog % 200 == 0) {
                char hex[52]; size_t show = std::min<size_t>(16, acc.size() - off);
                for (size_t i = 0; i < show; ++i) {
                    snprintf(hex + i * 3, 4, "%02x ", acc[off + i]);
                }
                hex[show * 3] = 0;
                char prev[40] = "(none)"; // 13 字节 × 3 + 1 = 40，别踩栈
                size_t p0 = off > 13 ? off - 13 : 0;
                for (size_t i = p0; i < off; ++i) {
                    snprintf(prev + (i - p0) * 3, 4, "%02x ", acc[i]);
                }
                prev[(off - p0) * 3] = 0;
                LOGI("parser stuck off=%{public}zu prev: %{public}s | at: %{public}s",
                     off, prev, hex);
            }
            acc.erase(acc.begin(), acc.begin() + off + 1);
            cursor = 0;
        } else if (cursor >= 64 * 1024 || cursor * 2 >= acc.size()) {
            // 只在游标推进超过 64KB 或超过半瓶时才真正搬移，摊薄拷贝成本
            if (cursor > 0) acc.erase(acc.begin(), acc.begin() + cursor);
            cursor = 0;
        }
        if (acc.size() > 256 * 1024) {
            LOGI("acc overflow %zu, clear (parser too slow or stuck)", acc.size());
            acc.clear(); cursor = 0;
        }
    }
    LOGI("rtsp loop ended");
}
