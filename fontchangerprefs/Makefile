TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e

# roothide needs <roothide.h>; rootful/rootless use THEOS_PACKAGE_INSTALL_PREFIX from Theos (see Tweak.x)
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
FC_SCHEME_FLAGS = -DFC_ROOTHIDE=1
else
FC_SCHEME_FLAGS =
endif

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = FontChangerPrefs

FontChangerPrefs_FILES = FCPrefsRootController.m
FontChangerPrefs_FRAMEWORKS = UIKit CoreText UniformTypeIdentifiers
FontChangerPrefs_PRIVATE_FRAMEWORKS = Preferences
FontChangerPrefs_CFLAGS = -fobjc-arc $(FC_SCHEME_FLAGS)
FontChangerPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS)/makefiles/bundle.mk

internal-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp entry.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/FontChangerPrefs.plist$(ECHO_END)
