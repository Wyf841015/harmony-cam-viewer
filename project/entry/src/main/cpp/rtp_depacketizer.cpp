#include "rtp_depacketizer.h"
#include <algorithm>
#include <hilog/log.h>

#undef LOG_TAG
#define LOG_TAG "cam_rtp"
#define LOGI(...) OH_LOG_INFO(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)

void RtpDepacketizer::handleAudio(const uint8_t * /*p*/, size_t /*len*/) {
    // 音频暂不解码（WebRTC 与音频播放均暂不做）。保留接口以便后续 AAC 播放。
}

void RtpDepacketizer::feed(const uint8_t *pkt, size_t len, int audioPt) {
    if (len < 12) return;
    int b0 = pkt[0] & 0xFF;
    // RTP version 固定为 2（高 2 位 = 10）。解析器失步自愈丢弃字节后，
    // 错位垃圾可能形成"伪 RTP 包"，version 校验能在入口直接拦掉，
    // 防止垃圾 NAL/AU 蒙混进解码器（4K 拥堵时表现为音频噪音/视频花屏）。
    if ((b0 >> 6) != 2) return;
    bool padding = (b0 & 0x20) != 0;
    bool extension = (b0 & 0x10) != 0;
    int csrcCount = b0 & 0x0F;
    size_t headerLen = 12 + static_cast<size_t>(csrcCount) * 4;
    if (extension) {
        if (len < headerLen + 4) return;
        int extLen = ((pkt[headerLen + 2] & 0xFF) << 8) | (pkt[headerLen + 3] & 0xFF);
        headerLen += 4 + static_cast<size_t>(extLen) * 4;
    }
    size_t payloadLen = len - headerLen;
    if (padding) {
        // 末字节是 padding 长度。必须是 1..payloadLen 才有效：
        // 旧写法直接 payloadLen -= pkt[len-1]，payloadLen 是 size_t，
        // 末字节大于载荷长度时会回绕成天文数字，后面的 0 判断失效 → 越界读。
        if (payloadLen < 1) return;
        size_t pad = pkt[len - 1];
        if (pad == 0 || pad > payloadLen) return;
        payloadLen -= pad;
    }
    if (payloadLen == 0 || headerLen >= len) return;

    int pt = pkt[1] & 0x7F;
    if (pt == audioPt) {
        handleAudio(pkt + headerLen, payloadLen);
        return;
    }

    uint16_t seq = static_cast<uint16_t>((static_cast<uint16_t>(pkt[2]) << 8) | pkt[3]);
    uint32_t ts = (static_cast<uint32_t>(pkt[4]) << 24) |
                  (static_cast<uint32_t>(pkt[5]) << 16) |
                  (static_cast<uint32_t>(pkt[6]) << 8) |
                  static_cast<uint32_t>(pkt[7]);
    int64_t ptsUs = static_cast<int64_t>(ts) * 1000000LL / 90000LL;

    const uint8_t *p = pkt + headerLen;
    int id = p[0] & 0xFF;
    int nalType = id & 0x1F;

    if (nalType >= 1 && nalType <= 23) {
        // 单 NAL
        if (onNal_) onNal_(p, payloadLen, nalType == 5, ptsUs);
    } else if (nalType == 24) {
        // STAP-A 聚合：多个 [2B长度][NAL]
        size_t off = 1;
        size_t end = payloadLen;
        while (off + 2 <= end) {
            size_t sz = (static_cast<size_t>(p[off]) << 8) | p[off + 1];
            off += 2;
            if (sz == 0 || off + sz > end) break;
            int t = p[off] & 0x1F;
            if (t == 7) {
                streamSps_.assign(p + off, p + off + sz);
                /* 4K 的 I 帧远大于 256KB：按 SPS 里的宽高重算 FU-A 重组上限。
                   YUV420 一帧原始 w*h*1.5，压缩帧不会超过它；再留 2 倍余量，
                   封顶 16MB 防止恶意 SPS 把内存打爆。 */
                SpsSize ss = parse_sps_size(streamSps_);
                if (ss.width > 0 && ss.height > 0) {
                    size_t need = static_cast<size_t>(ss.width) * static_cast<size_t>(ss.height) * 3 / 2;
                    maxFuSize_ = std::min<size_t>(std::max<size_t>(need * 2, 2 * 1024 * 1024),
                                                  16 * 1024 * 1024);
                }
                if (!streamPps_.empty() && onCodec_) onCodec_(streamSps_, streamPps_);
            } else if (t == 8) {
                streamPps_.assign(p + off, p + off + sz);
                if (!streamSps_.empty() && onCodec_) onCodec_(streamSps_, streamPps_);
            } else if (onNal_) {
                onNal_(p + off, sz, t == 5, ptsUs);
            }
            off += sz;
        }
    } else if (nalType == 28) {
        // FU-A 分片
        if (payloadLen < 2) return;
        int fuHeader = p[1] & 0xFF;
        bool start = (fuHeader & 0x80) != 0;
        bool end = (fuHeader & 0x40) != 0;
        int realType = fuHeader & 0x1F;
        const uint8_t *frag = p + 2;
        size_t fragLen = payloadLen - 2;

        if (start) {
            fuBuffer_.clear();
            fuBroken_ = false;
            // 先小量 reserve，后续按实际增长；避免一上来就占 16MB
            fuBuffer_.reserve(std::min<size_t>(maxFuSize_, 512 * 1024));
            fuBuffer_.push_back(static_cast<uint8_t>((id & 0xE0) | realType)); // 重建 NAL 头
            lastFuSeq_ = seq;
        } else if (!fuBuffer_.empty()) {
            // RTP 序号连续性：断片时记录诊断日志，但不再丢弃整帧。
            // 真机对照结论：安卓客户端（同服务端同码率 4K 流畅）的 FU-A 重组
            // 完全不校验 seq，缺片照样喂解码器——服务端发送队列在 IDR 突发时
            // 本来就会丢 1~12 片，严格校验会让每个 GOP 的 IDR 整帧被丢，
            // 解码器饿到下一个 GOP 才有输出（正是"鸿蒙卡、安卓流畅"的主因）。
            // 缺片帧喂给硬解只会短暂花屏，比冻结 1 秒好得多。
            uint16_t expect = static_cast<uint16_t>(lastFuSeq_ + 1);
            if (seq != expect) {
                static int gapCnt = 0;
                if (gapCnt++ < 8 || gapCnt % 30 == 0) {
                    int gap = (int)seq - (int)expect;
                    if (gap < 0) gap += 65536;
                    LOGI("FU seq gap: expect %{public}d got %{public}d (missing %{public}d), feed anyway",
                         (int)expect, (int)seq, gap);
                }
            }
            lastFuSeq_ = seq;
        } else {
            return; // 没收到 start 就来了中间/结束片，丢弃
        }
        if (!fuBroken_ && fragLen > 0 && fuBuffer_.size() + fragLen <= maxFuSize_) {
            fuBuffer_.insert(fuBuffer_.end(), frag, frag + fragLen);
        } else if (!fuBroken_) {
            fuBroken_ = true; // 超限：标记损坏，等 end 一起丢
        }
        if (end) {
            // 对齐安卓：无论是否缺片，重组结果照喂解码器（短暂花屏优于冻结）
            if (!fuBuffer_.empty() && onNal_) {
                onNal_(fuBuffer_.data(), fuBuffer_.size(),
                       (fuBuffer_[0] & 0x1F) == 5, ptsUs);
            }
            fuBuffer_.clear();
            fuBroken_ = false;
        }
    }
    // nalType 29(FU-B)/其它忽略
}
