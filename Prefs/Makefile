THEOS_PACKAGE_SCHEME ?= rootless
TARGET := iphone:clang:16.5:15.0
ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = VRMCamPrefs

VRMCamPrefs_FILES = \
	VRMCamRootListController.m \
	VRMCamPrefs.m

VRMCamPrefs_FRAMEWORKS = UIKit Foundation PhotosUI UniformTypeIdentifiers
VRMCamPrefs_PRIVATE_FRAMEWORKS = Preferences
VRMCamPrefs_INSTALL_PATH = /Library/PreferenceBundles
VRMCamPrefs_CFLAGS = -fobjc-arc -I$(CURDIR)

PTRAUTH_FLAG := $(shell clang --target=arm64e-apple-ios15.0 -fno-ptrauth-objc-class-ro -x objective-c -c /dev/null -o /dev/null 2>/dev/null && echo -fno-ptrauth-objc-class-ro)
VRMCamPrefs_CFLAGS += $(PTRAUTH_FLAG)

include $(THEOS_MAKE_PATH)/bundle.mk

internal-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)$(THEOS_PACKAGE_INSTALL_PREFIX)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp entry.plist $(THEOS_STAGING_DIR)$(THEOS_PACKAGE_INSTALL_PREFIX)/Library/PreferenceLoader/Preferences/VRMCamPrefs.plist$(ECHO_END)
