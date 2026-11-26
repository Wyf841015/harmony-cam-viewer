#ifndef CAM_RTP_DEPACKETIZER_H
#define CAM_RTP_DEPACKETIZER_H

#include <cstdint>
#include <functional>
#include <vector>
#include "sps_parser.h"

// 回调：一帧完整 NAL（裸 NAL，不含起始码）+ 是否关键帧 + pts(us)
typedef std::function<void(const uint8_t *nal, size_t len, bool key, int64_t ptsUs)> NalCallback;
// 回调：SDP/STAP-A 里拿到的 SPS/PPS
typedef std::function<void(const std::vector<uint8_t> &sps, const std::vector<uint8_t> &pps)> CodecConfigCallback;

class RtpDepacketizer {
public:
    void setCallbacks(NalCallback onNal, CodecConfigCallback onCodec) {
        onNal_ = onNal;
        onCodec_ = onCodec;
    }

    // 处理一个 RTP 包（指向 RTP 头起始），len 是整包长度（不含 $ 交织头）
    void feed(const uint8_t *pkt, size_t len, int audioPt);

private:
    void handleAudio(const uint8_t *payload, size_t len);

    NalCallback onNal_;
    CodecConfigCallback onCodec_;
    std::vector<uint8_t> fuBuffer_;
    std::vector<uint8_t> streamSps_;
    std::vector<uint8_t> streamPps_;
    /** FU-A 单帧重组上限。SPS 到齐后按宽高计算（4K I 帧可超 256KB）；
        未拿到 SPS 前保守用 2MB，避免合理大帧被静默截断成花屏。 */
    size_t maxFuSize_ = 2 * 1024 * 1024;
    /** 上一片 FU-A 的 RTP 序号，用于检测丢片；丢片时整帧丢弃而不是送残帧 */
    uint16_t lastFuSeq_ = 0;
    bool fuBroken_ = false;
};

#endif
