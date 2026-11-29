export THEOS_PACKAGE_SCHEME = rootless
export TARGET = iphone:clang:16.5:15.0
export ARCHS = arm64 arm64e

INSTALL_TARGET_PROCESSES = SpringBoard carkitd bluetoothd iaptransportd

include $(THEOS)/makefiles/common.mk

SUBPROJECTS += tweak
SUBPROJECTS += controlcenter
SUBPROJECTS += settings

include $(THEOS_MAKE_PATH)/aggregate.mk
