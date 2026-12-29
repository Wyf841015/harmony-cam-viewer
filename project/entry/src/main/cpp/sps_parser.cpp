#include "sps_parser.h"

namespace {

class BitReader {
public:
    BitReader(const std::vector<uint8_t> &d, size_t off) : data_(d), pos_(off * 8) {}

    int bit() {
        if (pos_ >= data_.size() * 8) return 0;
        int b = (data_[pos_ / 8] >> (7 - (pos_ % 8))) & 1;
        ++pos_;
        return b;
    }
    uint32_t bits(int n) {
        uint32_t v = 0;
        for (int i = 0; i < n; ++i) v = (v << 1) | bit();
        return v;
    }
    uint32_t ue() {
        int zeros = 0;
        while (bit() == 0 && zeros < 31) ++zeros;
        // 1u << 32 是未定义行为；zeros >= 31 时饱和处理，避免畸形 SPS 触发 UB
        uint32_t v = (zeros >= 31) ? 0xFFFFFFFFu : ((1u << zeros) - 1);
        if (zeros > 0 && zeros < 31) v += bits(zeros);
        return v;
    }
    int se() {
        uint32_t k = ue();
        return (k & 1) ? static_cast<int>((k + 1) / 2) : -static_cast<int>(k / 2);
    }
    bool eof() const { return pos_ >= data_.size() * 8; }

private:
    const std::vector<uint8_t> &data_;
    size_t pos_;
};

bool is_high_profile(int p) {
    switch (p) {
        case 100: case 110: case 122: case 244: case 44:
        case 83: case 86: case 118: case 128: case 138:
        case 139: case 134: case 135:
            return true;
        default:
            return false;
    }
}

} // namespace

SpsSize parse_sps_size(const std::vector<uint8_t> &sps) {
    SpsSize sz{0, 0};
    if (sps.size() < 4) return sz;
    BitReader br(sps, 1); // 跳过 NAL header
    uint32_t profile = br.bits(8);
    br.bits(8);           // constraint flags + reserved
    br.bits(8);           // level_idc
    br.ue();              // seq_parameter_set_id

    int chromaFormatIdc = 1; // 默认 4:2:0
    if (is_high_profile(static_cast<int>(profile))) {
        chromaFormatIdc = static_cast<int>(br.ue());
        br.ue(); // pic_order_cnt_type? no: bit_depth_luma_minus8
        br.ue(); // bit_depth_chroma_minus8
        br.bit(); // qpprime_y_zero_transform_bypass_flag
        if (br.bit()) { // seq_scaling_matrix_present_flag
            int n = (chromaFormatIdc != 3) ? 8 : 12;
            for (int i = 0; i < n; ++i) {
                if (br.bit()) { // scaling_list_present_flag
                    int last = 8, next = 8;
                    for (int j = 0; j < 16 && next != 0; ++j) {
                        next = (br.se() + last + 256) % 256;
                        last = (next == 0) ? last : next;
                    }
                }
            }
        }
    }

    br.ue(); // log2_max_frame_num_minus4
    uint32_t picOrderCntType = br.ue();
    if (picOrderCntType == 0) {
        br.ue(); // log2_max_pic_order_cnt_lsb_minus4
    } else if (picOrderCntType == 1) {
        br.bit(); // delta_pic_order_always_zero_flag
        br.se();  // offset_for_non_ref_pic
        br.se();  // offset_for_top_to_bottom_field
        uint32_t n = br.ue();
        for (uint32_t i = 0; i < n && i < 256; ++i) br.se();
    }
    br.ue(); // max_num_ref_frames
    br.bit(); // gaps_in_frame_num_value_allowed_flag
    uint32_t widthMbs = br.ue() + 1;
    uint32_t heightMapUnits = br.ue() + 1;
    uint32_t frameMbsOnly = br.bit();

    // frame_cropping
    uint32_t cropL = 0, cropR = 0, cropT = 0, cropB = 0;
    if (br.bit()) {
        cropL = br.ue(); cropR = br.ue(); cropT = br.ue(); cropB = br.ue();
    }

    int subWidthC = 1, subHeightC = 1;
    if (chromaFormatIdc == 1) { subWidthC = 2; subHeightC = 2; }
    else if (chromaFormatIdc == 2) { subWidthC = 2; subHeightC = 1; }
    else if (chromaFormatIdc == 3) { subWidthC = 1; subHeightC = 1; }

    int w = static_cast<int>(widthMbs * 16);
    int h = static_cast<int>(heightMapUnits * 16 * (2 - frameMbsOnly));
    int cropUnitX = subWidthC;
    int cropUnitY = subHeightC * static_cast<int>(2 - frameMbsOnly);
    w -= static_cast<int>(cropL + cropR) * cropUnitX;
    h -= static_cast<int>(cropT + cropB) * cropUnitY;
    if (w > 0 && h > 0) sz.width = w, sz.height = h;
    return sz;
}
