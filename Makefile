TARGET := iphone:clang:latest:14.0
INSTALL_TARGET_PROCESSES = SpringBoard

ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FontChanger

FontChanger_FILES = Tweak.x
FontChanger_CFLAGS = -fobjc-arc
FontChanger_FRAMEWORKS = UIKit CoreText Foundation

include $(THEOS)/makefiles/tweak.mk

SUBPROJECTS += fontchangerprefs
include $(THEOS)/makefiles/aggregate.mk