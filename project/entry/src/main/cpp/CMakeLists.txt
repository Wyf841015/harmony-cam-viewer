cmake_minimum_required(VERSION 3.5.1)
project(camstream_player)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} -fexceptions -frtti")
# 显式保证优化级别：未指定构建类型时（hvigor 直调 cmake 的场景）编译器
# 默认 -O0，4K 下的 RTP 解包/PCM 淡出等热路径会明显吃亏。
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()
set(CMAKE_CXX_FLAGS_RELEASE "${CMAKE_CXX_FLAGS_RELEASE} -O2")

add_library(camstream_player SHARED
    napi_bridge.cpp
    native_player.cpp
    video_decoder.cpp
    audio_player.cpp
    rtsp_client.cpp
    rtp_depacketizer.cpp
    mp4_demuxer.cpp
    sps_parser.cpp
    base64.cpp
    tls_support.cpp
)

target_include_directories(camstream_player PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/mbedtls/include
)

target_link_libraries(camstream_player PUBLIC
    libace_napi.z.so
    libhilog_ndk.z.so
    libnative_media_codecbase.so
    libnative_media_core.so
    libnative_media_vdec.so
    libnative_media_acodec.so
    libohaudio.so
    libnative_window.so
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/mbedtls/lib/libmbedtls.a
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/mbedtls/lib/libmbedx509.a
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/mbedtls/lib/libmbedcrypto.a
)

# ── 推流端：H.264 硬编引擎（Surface 输入，输出 Annex-B）──────────────────
# 与播放器 so 分开：模块名 camstream_encoder，ArkTS 侧 NativeEncoder.ets 加载。
# 历史资产 h264_encoder.cpp 用 API12 的 OH_NativeWindow_GetSurfaceId。
add_library(camstream_encoder SHARED
    encoder_bridge.cpp
    h264_encoder.cpp
    audio_encoder.cpp
)

target_include_directories(camstream_encoder PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}
)

target_link_libraries(camstream_encoder PUBLIC
    libace_napi.z.so
    libhilog_ndk.z.so
    libnative_media_codecbase.so
    libnative_media_core.so
    libnative_media_venc.so
    libnative_media_acodec.so
    libnative_window.so
)
