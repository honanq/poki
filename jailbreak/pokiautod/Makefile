THEOS ?= $(CURDIR)/../../theos
ARCHS = arm64e
TARGET = iphone:clang:16.5:15.0
INSTALL_TARGET_PROCESSES = pokiautod

include $(THEOS)/makefiles/common.mk

TOOL_NAME = pokiautod
pokiautod_FILES = main.m PKHTTPServer.m PKIcli.m PKRoutes.m PKInput.m PKTranslate.m
pokiautod_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
pokiautod_FRAMEWORKS = Foundation
pokiautod_INSTALL_PATH = /usr/libexec
pokiautod_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/tool.mk

after-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/var/mobile/Documents/wiki.qaq.poki$(ECHO_END)
# Build timestamp: Tue Dec  1 17:28:56 LCL 2026
