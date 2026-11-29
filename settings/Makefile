include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = CarPausePrefs

CarPausePrefs_FILES = CPRootListController.m
CarPausePrefs_FRAMEWORKS = UIKit
CarPausePrefs_PRIVATE_FRAMEWORKS = Preferences
CarPausePrefs_INSTALL_PATH = /Library/PreferenceBundles
CarPausePrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk

internal-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp entry.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/CarPause.plist$(ECHO_END)
