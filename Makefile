ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = rootless
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

SUBPROJECTS += DJPrefs

TWEAK_NAME = DJPro
DJPro_FILES = Tweak.xm Src/DJP.mm Src/DJPFXView.mm Src/DJPHooks.mm Src/DJPKeepAlive.mm
DJPro_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable -Wno-unused-function
DJPro_FRAMEWORKS = UIKit Foundation QuartzCore CoreGraphics ImageIO AVFoundation
DJPro_LDFLAGS = -undefined dynamic_lookup
DJPro_PRIVATE_FRAMEWORKS =

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/aggregate.mk
