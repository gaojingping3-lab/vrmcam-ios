THEOS_PACKAGE_SCHEME ?= rootless
TARGET := iphone:clang:16.5:15.0
ARCHS := arm64 arm64e
INSTALL_TARGET_PROCESSES = Aweme Preferences

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = VRMCam

VRMCam_FILES = \
	Shared/VRMCamPrefs.m \
	Engine/VRMModel.mm \
	Engine/VRMFaceTracker.m \
	Engine/VRMMetalRenderer.mm \
	Tweak/VRMCamHook.m

VRMCam_CFLAGS = -fobjc-arc -I$(CURDIR)/Shared -I$(CURDIR)/Engine
VRMCam_CCFLAGS = -std=c++17 -fobjc-arc -I$(CURDIR)/Shared -I$(CURDIR)/Engine

PTRAUTH_FLAG := $(shell clang --target=arm64e-apple-ios15.0 -fno-ptrauth-objc-class-ro -x objective-c -c /dev/null -o /dev/null 2>/dev/null && echo -fno-ptrauth-objc-class-ro)
VRMCam_CFLAGS += $(PTRAUTH_FLAG)
VRMCam_CCFLAGS += $(PTRAUTH_FLAG)

VRMCam_FRAMEWORKS = UIKit Foundation AVFoundation CoreMedia CoreVideo CoreImage CoreGraphics Metal MetalKit Vision Accelerate QuartzCore ImageIO
VRMCam_LIBRARIES = c++

SUBPROJECTS += Prefs

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/aggregate.mk
