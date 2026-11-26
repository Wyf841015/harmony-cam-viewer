#ifndef CAM_BASE64_H
#define CAM_BASE64_H

#include <string>
#include <vector>
#include <cstdint>

// 解码标准 base64（允许 / + = 并在末尾停止于非 base64 字符）
// 用于 SDP sprop-parameter-sets 里的 SPS/PPS
std::vector<uint8_t> base64_decode(const std::string &in);

// 把裸 NAL（不含起始码）前面加 4 字节 Annex-B 起始码 00 00 00 01
std::vector<uint8_t> annex_b_nals(const std::vector<std::vector<uint8_t> > &nals);

#endif
