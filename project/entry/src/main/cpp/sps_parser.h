#ifndef CAM_SPS_PARSER_H
#define CAM_SPS_PARSER_H

#include <cstdint>
#include <vector>

struct SpsSize {
    int width;
    int height;
};

// 解析 H264 SPS（裸 NAL，含 1 字节 header）得到宽高。失败返回 {0,0}。
SpsSize parse_sps_size(const std::vector<uint8_t> &sps);

#endif
