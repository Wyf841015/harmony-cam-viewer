#include "base64.h"

static int b64val(unsigned char c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

std::vector<uint8_t> base64_decode(const std::string &in) {
    std::vector<uint8_t> out;
    int buf = 0, bits = 0;
    for (size_t i = 0; i < in.size(); ++i) {
        unsigned char c = static_cast<unsigned char>(in[i]);
        if (c == '=') break;
        int v = b64val(c);
        if (v < 0) continue; // 跳过 \r\n 等非 base64 字符
        buf = (buf << 6) | v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out.push_back(static_cast<uint8_t>((buf >> bits) & 0xFF));
        }
    }
    return out;
}

std::vector<uint8_t> annex_b_nals(const std::vector<std::vector<uint8_t> > &nals) {
    size_t total = 0;
    for (size_t i = 0; i < nals.size(); ++i) total += nals[i].size() + 4;
    std::vector<uint8_t> out;
    out.reserve(total);
    for (size_t i = 0; i < nals.size(); ++i) {
        out.push_back(0); out.push_back(0); out.push_back(0); out.push_back(1);
        out.insert(out.end(), nals[i].begin(), nals[i].end());
    }
    return out;
}
