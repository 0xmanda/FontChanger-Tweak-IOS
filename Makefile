TARGET := iphone:clang:latest:14.0
INSTALL_TARGET_PROCESSES = SpringBoard

ARCHS = arm64 arm64e

# Package scheme: (empty) = rootful, rootless, roothide  ->  set with THEOS_PACKAGE_SCHEME=<scheme>
# roothide needs <roothide.h> + jbroot(); rootless/rootful use THEOS_PACKAGE_INSTALL_PREFIX from Theos.
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
FC_SCHEME_FLAGS = -DFC_ROOTHIDE=1
else
FC_SCHEME_FLAGS =
endif
export FC_SCHEME_FLAGS

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FontChanger

FontChanger_FILES = Tweak.x
FontChanger_CFLAGS = -fobjc-arc $(FC_SCHEME_FLAGS)
FontChanger_FRAMEWORKS = UIKit CoreText Foundation

include $(THEOS)/makefiles/tweak.mk

SUBPROJECTS += fontchangerprefs
include $(THEOS)/makefiles/aggregate.mk