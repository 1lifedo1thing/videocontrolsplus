TARGET := iphone:clang:6.1:4.3
ARCHS = armv7

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = VideoControlsPlusHLS
VideoControlsPlusHLS_FILES = VideoControlsPlusHLS.c
VideoControlsPlusHLS_FRAMEWORKS = CoreFoundation
VideoControlsPlusHLS_LDFLAGS = -lsubstrate

include $(THEOS_MAKE_PATH)/tweak.mk
