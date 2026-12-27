ARCHS = arm64 arm64e
TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless
INSTALL_TARGET_PROCESSES = Xfinity Stream

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = XfinityChannels
XfinityChannels_FILES = Tweak.xm
XfinityChannels_CFLAGS = -fobjc-arc
XfinityChannels_FRAMEWORKS = UIKit MediaPlayer AVFoundation

SUBPROJECTS += xfch

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/aggregate.mk
