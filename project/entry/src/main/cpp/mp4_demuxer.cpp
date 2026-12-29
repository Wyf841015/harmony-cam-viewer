#include "mp4_demuxer.h"
#include "sps_parser.h"

#include <hilog/log.h>
#include <algorithm>
#include <cstring>

#undef LOG_TAG
#define LOG_TAG "cam_mp4"
#define LOGI(...) OH_LOG_INFO(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, "[" LOG_TAG "] " __VA_ARGS__)

namespace {

constexpr uint32_t T4(char a, char b, char c, char d) {
    return ((uint32_t)(uint8_t)a << 24) | ((uint32_t)(uint8_t)b << 16) |
           ((uint32_t)(uint8_t)c << 8) | (uint32_t)(uint8_t)d;
}

inline uint32_t rd32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}
inline uint64_t rd64(const uint8_t *p) {
    return ((uint64_t)rd32(p) << 32) | rd32(p + 4);
}

/** ISO-BMFF 里我们认识、可以直接跳过的 box（不认识的一律 resync） */
bool knownBox(uint32_t t) {
    switch (t) {
        case T4('f', 't', 'y', 'p'): case T4('s', 't', 'y', 'p'): case T4('m', 'o', 'o', 'v'):
        case T4('m', 'o', 'o', 'f'): case T4('m', 'd', 'a', 't'): case T4('s', 'i', 'd', 'x'):
        case T4('f', 'r', 'e', 'e'): case T4('s', 'k', 'i', 'p'): case T4('m', 'f', 'r', 'a'):
        case T4('e', 'm', 's', 'g'): case T4('u', 'u', 'i', 'd'): case T4('p', 'r', 'f', 't'):
            return true;
        default:
            return false;
    }
}

/** ES_Descriptor 的变长长度字段（每字节 7 位，最高位表示还有后续字节） */
size_t descLen(const uint8_t *p, size_t max, size_t &hdrBytes) {
    hdrBytes = 0;
    size_t len = 0;
    while (hdrBytes < 4 && hdrBytes < max) {
        uint8_t b = p[hdrBytes++];
        len = (len << 7) | (b & 0x7F);
        if ((b & 0x80) == 0) break;
    }
    return len;
}

/** 在 esds 的 descriptor 树里找 DecoderSpecificInfo(0x05)，内容即 AudioSpecificConfig */
bool findAsc(const uint8_t *p, size_t n, std::vector<uint8_t> &asc, int depth) {
    if (depth > 4) return false;
    size_t i = 0;
    while (i + 2 <= n) {
        uint8_t tag = p[i++];
        size_t hdr = 0;
        size_t len = descLen(p + i, n - i, hdr);
        i += hdr;
        if (len > n - i) return false;      // 长度越界，多半是解析跑飞
        const uint8_t *body = p + i;
        if (tag == 0x05) {
            asc.assign(body, body + len);
            return !asc.empty();
        }
        if (tag == 0x03) {                   // ES_Descriptor
            if (len > 3) {
                size_t skip = 3;             // ES_ID(2) + flags(1)
                uint8_t flags = body[2];
                if (flags & 0x80) skip += 2; // dependsOn_ES_ID
                if ((flags & 0x40) && skip < len) skip += 1 + body[skip];  // URLstring
                if (flags & 0x20) skip += 2; // OCR_ES_Id
                if (skip < len && findAsc(body + skip, len - skip, asc, depth + 1)) return true;
            }
        } else if (tag == 0x04) {            // DecoderConfigDescriptor
            if (len > 13 && findAsc(body + 13, len - 13, asc, depth + 1)) return true;
        }
        i += len;
    }
    return false;
}

/** 遍历一层子 box（只认 32 位 size；本场景不会出现 64 位超长子 box） */
template <typename F>
void forEachChild(const uint8_t *p, size_t n, F &&f) {
    size_t i = 0;
    while (i + 8 <= n) {
        uint32_t sz = rd32(p + i);
        uint32_t type = rd32(p + i + 4);
        size_t hdr = 8;
        if (sz == 1) {
            if (i + 16 > n) return;
            uint64_t big = rd64(p + i + 8);
            if (big > n) return;
            sz = (uint32_t)big;
            hdr = 16;
        } else if (sz == 0) {
            sz = (uint32_t)(n - i);
        }
        if (sz < hdr || i + sz > n) return;
        f(type, p + i + hdr, sz - hdr);
        i += sz;
    }
}

} // namespace

void Mp4Demuxer::setCallbacks(InitCb onInit, SampleCb onSample,
                              AudioInitCb onAudioInit, AudioSampleCb onAudioSample) {
    onInit_ = std::move(onInit);
    onSample_ = std::move(onSample);
    onAudioInit_ = std::move(onAudioInit);
    onAudioSample_ = std::move(onAudioSample);
}

void Mp4Demuxer::reset() {
    buf_.clear();
    bufAbs_ = 0;
    parsePos_ = 0;
    dataPos_ = 0;
    pending_.clear();
    mdatActive_ = false;
    inited_ = false;
    hasAudio_ = false;
    videoTrackId_ = 0;
    timescale_ = 90000;
    lengthSize_ = 4;
    sps_.clear();
    pps_.clear();
    width_ = 0;
    height_ = 0;
    audioTrackId_ = 0;
    audioTimescale_ = 44100;
    audioAsc_.clear();
    audioRate_ = 0;
    audioChannels_ = 0;
    for (auto &t : trex_) { t = Trex(); }
    dtsTicks_ = 0;
    audioDtsTicks_ = 0;
    lastDur_ = 0;
    samples_ = 0;
    badStream_ = false;
}

void Mp4Demuxer::feed(const uint8_t *data, size_t len) {
    if (data == nullptr || len == 0 || badStream_) return;
    buf_.insert(buf_.end(), data, data + len);
    /* 单个 box 超过 64MB 只可能是解析跑飞了（真流一段 mdat 也就几百 KB~几 MB），
       与其无限吃内存，不如报错让上层重连 */
    if (buf_.size() > (64u << 20)) {
        LOGE("buffer overflow %{public}zu, reset", buf_.size());
        badStream_ = true;
        return;
    }
    pump();
}

void Mp4Demuxer::compact() {
    uint64_t keep = mdatActive_ ? dataPos_ : parsePos_;
    if (keep <= bufAbs_) return;
    size_t off = (size_t)(keep - bufAbs_);
    if (off >= buf_.size()) {
        buf_.clear();
        bufAbs_ = keep;
        return;
    }
    /* 逐 sample 消费时 dataPos_ 每帧前进一点，每帧都 erase 会反复 memmove
       整段缓冲（4K 一帧几百 KB，白烧 CPU）。攒够 256KB 再一次性清。 */
    if (off < (256u << 10)) return;
    buf_.erase(buf_.begin(), buf_.begin() + (long)off);
    bufAbs_ = keep;
}

void Mp4Demuxer::resync() {
    size_t start = (size_t)(parsePos_ - bufAbs_);
    if (start + 8 > buf_.size()) {
        uint64_t end = bufAbs_ + buf_.size();
        buf_.clear();
        parsePos_ = end;
        bufAbs_ = end;
        return;
    }
    for (size_t i = start + 1; i + 8 <= buf_.size(); ++i) {
        uint32_t t = rd32(buf_.data() + i + 4);
        if (!knownBox(t)) continue;
        uint32_t s = rd32(buf_.data() + i);
        if (s < 8 || s > (64u << 20)) continue;
        LOGI("resync: 跳过 %{public}zu 字节，命中 %c%c%c%c", i - start,
             (char)(t >> 24), (char)(t >> 16), (char)(t >> 8), (char)t);
        parsePos_ = bufAbs_ + i;
        return;
    }
    uint64_t end = bufAbs_ + buf_.size();
    buf_.clear();
    bufAbs_ = end;
    parsePos_ = end;
}

void Mp4Demuxer::pump() {
    for (;;) {
        if (badStream_) return;

        /* ① mdat 数据期：按 sample 逐个切片投递，够一帧发一帧（不等整段） */
        if (mdatActive_) {
            consumeSamples();
            if (!pending_.empty()) { compact(); return; }
            parsePos_ = dataPos_;   // mdat 消费完，下一个 box 紧接其后
            mdatActive_ = false;
            compact();
            continue;
        }

        /* ② 解析 box 头 */
        uint64_t avail = bufAbs_ + buf_.size();
        if (avail < parsePos_ + 8) { compact(); return; }
        size_t off = (size_t)(parsePos_ - bufAbs_);
        uint32_t sz = rd32(buf_.data() + off);
        uint32_t type = rd32(buf_.data() + off + 4);
        uint64_t headerLen = 8;
        uint64_t boxSize = sz;
        if (sz == 1) {
            if (avail < parsePos_ + 16) { compact(); return; }
            boxSize = rd64(buf_.data() + off + 8);
            headerLen = 16;
        }
        if (boxSize < headerLen || boxSize > (64ull << 20) || !knownBox(type)) {
            resync();
            continue;
        }

        /* ③ moov/moof 必须完整到齐才能解析（都很小）；其余 box 只看头就能跳 */
        if (type == T4('m', 'o', 'o', 'v') || type == T4('m', 'o', 'o', 'f')) {
            if (avail < parsePos_ + boxSize) { compact(); return; }
            handleBox(type, parsePos_, headerLen, buf_.data() + off + headerLen,
                      (size_t)(boxSize - headerLen));
        } else if (type == T4('m', 'd', 'a', 't') && !pending_.empty()) {
            /* 有的 muxer 不给 trun.data_offset，sample 数据就紧跟在 moof 后。
               这里以 mdat payload 起点作为数据游标，parsePos_ 先不动。 */
            dataPos_ = parsePos_ + headerLen;
            mdatActive_ = true;
            continue;
        }

        parsePos_ += boxSize;
        if (parsePos_ > bufAbs_ + buf_.size()) {
            /* 跳过了一个还没收全的 box（大 mdat 无待发 sample），直接放弃这段缓冲 */
            buf_.clear();
            bufAbs_ = parsePos_;
            return;
        }
        compact();
    }
}

void Mp4Demuxer::consumeSamples() {
    while (!pending_.empty()) {
        SampleSpec &s = pending_.front();
        if (s.size == 0) { pending_.pop_front(); continue; }
        if (dataPos_ < bufAbs_) {           // 不该发生：说明游标被 compact 带偏了
            LOGE("cursor behind buffer, reset");
            badStream_ = true;
            return;
        }
        uint64_t end = dataPos_ + s.size;
        if (end > bufAbs_ + buf_.size()) return;   // 数据还没收全，等下一轮 feed

        if (s.trackId == videoTrackId_) {
            emitSample(buf_.data() + (size_t)(dataPos_ - bufAbs_), s);
        } else if (s.trackId == audioTrackId_) {
            emitAudio(buf_.data() + (size_t)(dataPos_ - bufAbs_), s);
        }
        /* 其他轨（未知/字幕）只占位不解析：mdat 里各轨是交织的，
           不推进游标会让后续 sample 全部错位成噪声 */
        dataPos_ = end;
        pending_.pop_front();
    }
}

void Mp4Demuxer::emitSample(const uint8_t *data, const SampleSpec &s) {
    if (onSample_) {
        Mp4Sample smp;
        smp.data = data;
        smp.size = s.size;
        smp.ptsUs = s.ptsUs;
        smp.key = s.key;
        onSample_(smp);
    }
    ++samples_;
}

void Mp4Demuxer::emitAudio(const uint8_t *data, const SampleSpec &s) {
    if (onAudioSample_) { onAudioSample_(data, s.size, s.ptsUs); }
}

void Mp4Demuxer::handleBox(uint32_t type, uint64_t absStart, uint64_t headerLen,
                           const uint8_t *payload, size_t len) {
    (void)headerLen;
    if (type == T4('m', 'o', 'o', 'v')) {
        parseMoov(payload, len);
    } else if (type == T4('m', 'o', 'o', 'f')) {
        parseMoof(absStart, payload, len);
    }
}

// ── moov ─────────────────────────────────────────────────────
void Mp4Demuxer::parseMoov(const uint8_t *p, size_t n) {
    forEachChild(p, n, [&](uint32_t type, const uint8_t *c, size_t cn) {
        if (type == T4('m', 'v', 'e', 'x')) {
            parseMvex(c, cn);
        } else if (type == T4('t', 'r', 'a', 'k')) {
            parseTrak(c, cn);
        }
    });

    if (!inited_ && videoTrackId_ != 0) {
        inited_ = true;
        Mp4InitInfo info;
        info.sps = sps_;
        info.pps = pps_;
        info.width = width_ > 0 ? width_ : 1280;
        info.height = height_ > 0 ? height_ : 720;
        info.timescale = timescale_ > 0 ? timescale_ : 90000;
        info.lengthSize = lengthSize_;
        LOGI("moov: track=%{public}u %{public}dx%{public}d ts=%{public}u lenSize=%{public}d "
             "sps=%{public}zu pps=%{public}zu audio=%{public}d",
             videoTrackId_, info.width, info.height, info.timescale, info.lengthSize,
             sps_.size(), pps_.size(), (int)hasAudio_);
        if (onInit_) onInit_(info);
    }
    /* 音频参数集在另一个 trak 里，必须等整棵 moov 遍历完才能回调 */
    if (audioTrackId_ != 0 && !audioAsc_.empty() && onAudioInit_) {
        onAudioInit_(audioAsc_, audioRate_, audioChannels_);
    }
}

void Mp4Demuxer::parseMvex(const uint8_t *p, size_t n) {
    forEachChild(p, n, [&](uint32_t type, const uint8_t *c, size_t cn) {
        if (type != T4('t', 'r', 'e', 'x') || cn < 24) return;
        uint32_t tid = rd32(c + 4);
        if (tid == 0 || tid >= 8) return;
        trex_[tid].dur = rd32(c + 12);
        trex_[tid].size = rd32(c + 16);
        trex_[tid].flags = rd32(c + 20);
        LOGI("trex track=%{public}u dur=%{public}u size=%{public}u",
             tid, trex_[tid].dur, trex_[tid].size);
    });
}

void Mp4Demuxer::parseTrak(const uint8_t *p, size_t n) {
    uint32_t trackId = 0;
    int tkhdW = 0, tkhdH = 0;
    uint32_t mdhdTs = 0;
    uint32_t handler = 0;
    int boxW = 0, boxH = 0;
    const uint8_t *avcC = nullptr;
    size_t avcCLen = 0;
    bool unsupportedCodec = false;
    int boxCh = 0, boxRate = 0;
    const uint8_t *esds = nullptr;
    size_t esdsLen = 0;

    forEachChild(p, n, [&](uint32_t type, const uint8_t *c, size_t cn) {
        if (type == T4('t', 'k', 'h', 'd')) {
            if (cn < 16) return;
            trackId = rd32(c + 12);
            /* version0 末尾 8 字节是 width/height(16.16)：84..91；version1 是 96..103 */
            size_t wh = (c[0] == 1) ? 88 : 76;
            if (cn >= wh + 8) {
                tkhdW = (int)(rd32(c + wh) >> 16);
                tkhdH = (int)(rd32(c + wh + 4) >> 16);
            }
            return;
        }
        if (type != T4('m', 'd', 'i', 'a')) return;
        forEachChild(c, cn, [&](uint32_t t2, const uint8_t *c2, size_t cn2) {
            if (t2 == T4('m', 'd', 'h', 'd')) {
                if (cn2 >= 20 && c2[0] == 1) mdhdTs = rd32(c2 + 20);
                else if (cn2 >= 16) mdhdTs = rd32(c2 + 12);
                return;
            }
            if (t2 == T4('h', 'd', 'l', 'r')) {
                if (cn2 >= 12) handler = rd32(c2 + 8);
                return;
            }
            if (t2 != T4('m', 'i', 'n', 'f')) return;
            forEachChild(c2, cn2, [&](uint32_t t3, const uint8_t *c3, size_t cn3) {
                if (t3 != T4('s', 't', 'b', 'l')) return;
                forEachChild(c3, cn3, [&](uint32_t t4, const uint8_t *c4, size_t cn4) {
                    if (t4 != T4('s', 't', 's', 'd') || cn4 < 16) return;
                    uint32_t esz = rd32(c4 + 8);
                    if (esz < 8 || 8 + (uint64_t)esz > cn4) return;
                    const uint8_t *e = c4 + 8;
                    uint32_t etype = rd32(e + 4);
                    if (etype == T4('a','v','c','1') || etype == T4('a','v','c','3')) {
                        /* VisualSampleEntry：宽高在 entry+32/34（16 位整数） */
                        if (esz >= 36) {
                            boxW = ((int)e[32] << 8) | e[33];
                            boxH = ((int)e[34] << 8) | e[35];
                        }
                        /* 固定头 86 字节，之后才是 avcC/hvcC 等子 box */
                        if (esz > 86) {
                            forEachChild(e + 86, esz - 86, [&](uint32_t t5, const uint8_t *c5,
                                                               size_t cn5) {
                                if (t5 == T4('a','v','c','C')) { avcC = c5; avcCLen = cn5; }
                            });
                        }
                    } else if (etype == T4('h','v','c','1') || etype == T4('h','e','v','1')) {
                        unsupportedCodec = true;
                    } else if (etype == T4('m','p','4','a')) {
                        /* AudioSampleEntry：声道数在 24，采样率在 32（16.16 定点） */
                        if (esz >= 36) {
                            boxCh = ((int)e[24] << 8) | e[25];
                            int sr = (int)(rd32(e + 32) >> 16);
                            if (sr > 0) boxRate = sr;
                        }
                        if (esz > 36) {
                            forEachChild(e + 36, esz - 36, [&](uint32_t t5, const uint8_t *c5,
                                                               size_t cn5) {
                                if (t5 == T4('e','s','d','s')) { esds = c5; esdsLen = cn5; }
                            });
                        }
                    }
                });
            });
        });
    });

    if (handler == T4('s', 'o', 'u', 'n')) {
        hasAudio_ = true;
        if (audioTrackId_ == 0 && trackId != 0) {
            audioTrackId_ = trackId;
            if (mdhdTs > 0) audioTimescale_ = mdhdTs;
            audioRate_ = boxRate;
            audioChannels_ = boxCh;
            if (esds != nullptr && esdsLen > 4) {
                findAsc(esds + 4, esdsLen - 4, audioAsc_, 0);   // 跳过 version+flags
            }
            LOGI("audio trak=%{public}u %{public}dHz %{public}dch ts=%{public}u asc=%{public}zu",
                 audioTrackId_, audioRate_, audioChannels_, audioTimescale_, audioAsc_.size());
        }
        return;
    }
    if (handler != T4('v', 'i', 'd', 'e')) return;
    if (unsupportedCodec) {
        LOGE("HEVC fMP4 暂不支持（只有 H.264 解封装）");
    }
    if (videoTrackId_ != 0) return;   // 只认第一条视频轨

    videoTrackId_ = trackId;
    if (mdhdTs > 0) timescale_ = mdhdTs;

    /* 参数集：avcC 里的 SPS/PPS */
    if (avcC != nullptr && avcCLen >= 7) {
        lengthSize_ = (avcC[4] & 0x03) + 1;
        int numSps = avcC[5] & 0x1F;
        size_t pos = 6;
        for (int i = 0; i < numSps && pos + 2 <= avcCLen; ++i) {
            size_t l = ((size_t)avcC[pos] << 8) | avcC[pos + 1];
            pos += 2;
            if (pos + l > avcCLen) break;
            if (sps_.empty()) sps_.assign(avcC + pos, avcC + pos + l);
            pos += l;
        }
        if (pos < avcCLen) {
            int numPps = avcC[pos++];
            for (int i = 0; i < numPps && pos + 2 <= avcCLen; ++i) {
                size_t l = ((size_t)avcC[pos] << 8) | avcC[pos + 1];
                pos += 2;
                if (pos + l > avcCLen) break;
                if (pps_.empty()) pps_.assign(avcC + pos, avcC + pos + l);
                pos += l;
            }
        }
    }

    /* 尺寸优先级：stsd 里的 avc1 → tkhd → SPS 里解出来的 */
    width_ = boxW > 0 ? boxW : tkhdW;
    height_ = boxH > 0 ? boxH : tkhdH;
    if ((width_ <= 0 || height_ <= 0) && sps_.size() > 4) {
        SpsSize ss = parse_sps_size(sps_);
        if (ss.width > 0) { width_ = ss.width; height_ = ss.height; }
    }
}

// ── moof ─────────────────────────────────────────────────────
void Mp4Demuxer::parseMoof(uint64_t absStart, const uint8_t *p, size_t n) {
    if (videoTrackId_ == 0) return;   // moov 还没来，没法判断哪条轨

    bool firstTraf = true;
    forEachChild(p, n, [&](uint32_t type, const uint8_t *c, size_t cn) {
        if (type != T4('t', 'r', 'a', 'f')) return;

        uint32_t trackId = 0;
        uint32_t defDur = 0, defSize = 0, defFlags = 0;
        bool hasTfdt = false;
        int64_t tfdt = 0;
        const uint8_t *trun = nullptr;
        size_t trunLen = 0;

        forEachChild(c, cn, [&](uint32_t t2, const uint8_t *c2, size_t cn2) {
            if (t2 == T4('t', 'f', 'h', 'd')) {
                if (cn2 < 8) return;
                uint32_t flags = ((uint32_t)c2[1] << 16) | ((uint32_t)c2[2] << 8) | c2[3];
                trackId = rd32(c2 + 4);
                size_t pos = 8;
                if (flags & 0x01) pos += 8;               // base-data-offset
                if (flags & 0x02) pos += 4;               // sample-description-index
                if ((flags & 0x08) && pos + 4 <= cn2) { defDur = rd32(c2 + pos); pos += 4; }
                if ((flags & 0x10) && pos + 4 <= cn2) { defSize = rd32(c2 + pos); pos += 4; }
                if ((flags & 0x20) && pos + 4 <= cn2) { defFlags = rd32(c2 + pos); }
                return;
            }
            if (t2 == T4('t', 'f', 'd', 't')) {
                if (cn2 >= 12 && c2[0] == 1) { tfdt = (int64_t)rd64(c2 + 4); hasTfdt = true; }
                else if (cn2 >= 8) { tfdt = (int64_t)rd32(c2 + 4); hasTfdt = true; }
                return;
            }
            if (t2 == T4('t', 'r', 'u', 'n')) {
                trun = c2;
                trunLen = cn2;
            }
        });

        // 读 trun[0..7] 前必须先校验长度：远端畸形短 trun box 会造成越界读崩溃
        if (trun == nullptr || trunLen < 8 || trackId == 0) return;

        uint8_t ver = trun[0];
        uint32_t flags = ((uint32_t)trun[1] << 16) | ((uint32_t)trun[2] << 8) | trun[3];
        uint32_t cnt = rd32(trun + 4);
        size_t pos = 8;
        bool hasDataOffset = false;
        if (flags & 0x000001) {
            if (pos + 4 > trunLen) return;
            if (firstTraf) {
                int32_t dOff = (int32_t)rd32(trun + pos);
                dataPos_ = absStart + (uint64_t)(int64_t)dOff;
                hasDataOffset = true;
            }
            pos += 4;
        }
        bool hasFirstFlags = false;
        uint32_t firstFlags = 0;
        if (flags & 0x000004) {
            if (pos + 4 > trunLen) return;
            firstFlags = rd32(trun + pos);
            hasFirstFlags = true;
            pos += 4;
        }
        if (!defDur && trackId < 8) defDur = trex_[trackId].dur;
        if (!defSize && trackId < 8) defSize = trex_[trackId].size;
        if (!defFlags && trackId < 8) defFlags = trex_[trackId].flags;

        bool isVideo = (trackId == videoTrackId_);
        bool isAudio = (trackId == audioTrackId_);
        if (isVideo && hasTfdt) {
            /* tfdt 是媒体时间轴上的绝对 DTS，用它重置可以避免重连/丢片后越漂越远 */
            dtsTicks_ = tfdt;
        }
        if (isAudio && hasTfdt) {
            audioDtsTicks_ = tfdt;
        }

        for (uint32_t i = 0; i < cnt; ++i) {
            uint32_t dur = defDur, ssz = defSize, fl = defFlags;
            if (flags & 0x000100) { if (pos + 4 > trunLen) return; dur = rd32(trun + pos); pos += 4; }
            if (flags & 0x000200) { if (pos + 4 > trunLen) return; ssz = rd32(trun + pos); pos += 4; }
            if (flags & 0x000400) { if (pos + 4 > trunLen) return; fl = rd32(trun + pos); pos += 4; }
            int32_t cts = 0;
            if (flags & 0x000800) {
                if (pos + 4 > trunLen) return;
                cts = ver == 0 ? (int32_t)(rd32(trun + pos) & 0x7FFFFFFF) : (int32_t)rd32(trun + pos);
                pos += 4;
            }
            if (i == 0 && hasFirstFlags) fl = firstFlags;

            SampleSpec s;
            s.trackId = trackId;
            s.size = ssz;
            s.key = (fl & 0x00010000u) == 0;   // sample_is_non_sync_sample 为 0 → 同步样本
            if (isVideo) {
                int64_t ptsTicks = dtsTicks_ + cts;
                uint32_t ts = timescale_ > 0 ? timescale_ : 90000;
                s.ptsUs = ptsTicks * 1000000 / (int64_t)ts;
                uint32_t step = dur > 0 ? dur : (lastDur_ > 0 ? lastDur_ : 1);
                lastDur_ = step;
                dtsTicks_ += step;
            } else if (isAudio) {
                int64_t ptsTicks = audioDtsTicks_ + cts;
                uint32_t ts = audioTimescale_ > 0 ? audioTimescale_ : 44100;
                s.ptsUs = ptsTicks * 1000000 / (int64_t)ts;
                uint32_t step = dur > 0 ? dur : 1024;   // 1024 samples ≈ AAC 一帧
                audioDtsTicks_ += step;
            } else {
                s.ptsUs = 0;
            }
            pending_.push_back(s);
        }

        if (firstTraf) {
            firstTraf = false;
            if (hasDataOffset) {
                mdatActive_ = true;   // 数据位置已定，不必等 mdat 头
            }
        }
    });
}
