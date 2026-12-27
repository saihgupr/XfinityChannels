ARCHS = arm64 arm64e
TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TOOL_NAME = xfch
xfch_FILES = main.c
xfch_CFLAGS = -Wall
xfch_FRAMEWORKS = CoreFoundation
xfch_CODESIGN_FLAGS = -S

include $(THEOS_MAKE_PATH)/tool.mk
