TARGET := iphone:clang:latest:10.0
ARCHS := arm64
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = swiftlet
swiftlet_FILES = Tweak.xm
swiftlet_FRAMEWORKS = UIKit Foundation
swiftlet_LDFLAGS = -lsubstrate

include $(THEOS_MAKE_PATH)/tweak.mk
