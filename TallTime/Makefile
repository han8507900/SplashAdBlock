DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

# Share the SDK and deployment targets with the PreferenceBundle.
include TallTimeBuild.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = TallTime
TallTime_FILES = $(wildcard Hooks/*.xm Sources/*.m)
TallTime_CFLAGS = -fobjc-arc -I./Headers -I./Sources
TallTime_FRAMEWORKS = UIKit Foundation CoreFoundation CoreText
TallTime_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += TallTimePrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
