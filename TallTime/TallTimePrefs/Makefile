include ../TallTimeBuild.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = TallTimePrefs
TallTimePrefs_FILES = $(wildcard *.m)
TallTimePrefs_CFLAGS = -fobjc-arc -I../Sources
TallTimePrefs_FRAMEWORKS = UIKit Foundation CoreFoundation
TallTimePrefs_PRIVATE_FRAMEWORKS = Preferences
TallTimePrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
