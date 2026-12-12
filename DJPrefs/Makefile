include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = DJPrefs

DJPrefs_FILES = DJPrefs.mm
DJPrefs_INSTALL_PATH = /Library/PreferenceBundles
DJPrefs_FRAMEWORKS = UIKit Foundation
DJPrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
DJPrefs_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/bundle.mk
