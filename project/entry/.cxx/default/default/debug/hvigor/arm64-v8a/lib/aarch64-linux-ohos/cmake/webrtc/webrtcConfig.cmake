if(NOT TARGET webrtc::ohos_webrtc)
    add_library(webrtc::ohos_webrtc SHARED IMPORTED)
    set_target_properties(webrtc::ohos_webrtc PROPERTIES
        IMPORTED_LOCATION "D:/HarmonyOS/Workspace/harmony-cam-server-handoff-20261125/project/oh_modules/.ohpm/@ohos+webrtc@1.0.2/oh_modules/@ohos/webrtc/libs/arm64-v8a/libohos_webrtc.so")
endif()
