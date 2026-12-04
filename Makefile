ifeq ($(THEOS_PACKAGE_SCHEME),rootless)
	TARGET = iphone:clang:latest:15.0
else
	TARGET = iphone:clang:latest:15.0
endif
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = YouTube

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = PiPSubtitles
$(TWEAK_NAME)_FILES = PiPSubtitles.x PiPSubtitleSettings.x PiPSubtitlePreferences.m PiPCaptionClock.m PiPCaptionTimeline.m PiPCaptionPainter.m PiPVideoFeed.m
$(TWEAK_NAME)_CFLAGS = -fobjc-arc
$(TWEAK_NAME)_FRAMEWORKS = AVFoundation AVKit UIKit CoreGraphics CoreText CoreMedia CoreVideo VideoToolbox QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk
