CC ?= clang
MIN_VER ?= 15.0
SUPPORT_DIR    ?= $(HOME)/Library/Application Support/notproton
PLUGIN_DIR     ?= $(SUPPORT_DIR)/plugins
PLUGIN_LIB_DIR ?= $(PLUGIN_DIR)/fpslimit

DYLIB_NAME := libfpslimit.dylib
OUT_DIR    := bin
TARGET     := $(OUT_DIR)/$(DYLIB_NAME)
CONF_NAME  := fpslimit.conf

FLAGS := -mmacosx-version-min=$(MIN_VER) -Werror=unguarded-availability-new \
         -dynamiclib -O2 -Wall -Wextra \
         -framework Metal -framework QuartzCore \
         -framework CoreFoundation -framework Foundation \
         -install_name @rpath/$(DYLIB_NAME)

all: $(TARGET)

$(TARGET): fpslimit.m
	@mkdir -p $(OUT_DIR)
	$(CC) -arch arm64 $(FLAGS) -o $(OUT_DIR)/libfpslimit.arm64.dylib $<
	$(CC) -arch x86_64 $(FLAGS) -o $(OUT_DIR)/libfpslimit.x86_64.dylib $<
	lipo -create $(OUT_DIR)/libfpslimit.arm64.dylib $(OUT_DIR)/libfpslimit.x86_64.dylib -output $@
	codesign -fs - $@
	@echo "==> Successfully built universal $(TARGET)"
	@lipo -info $@

install: $(TARGET)
	@mkdir -p "$(PLUGIN_DIR)" "$(PLUGIN_LIB_DIR)"
	cp -f $(TARGET) "$(PLUGIN_LIB_DIR)/$(DYLIB_NAME).new"
	mv -f "$(PLUGIN_LIB_DIR)/$(DYLIB_NAME).new" "$(PLUGIN_LIB_DIR)/$(DYLIB_NAME)"
	cp -f $(CONF_NAME) "$(PLUGIN_DIR)/$(CONF_NAME).new"
	mv -f "$(PLUGIN_DIR)/$(CONF_NAME).new" "$(PLUGIN_DIR)/$(CONF_NAME)"
	rm -f "$(SUPPORT_DIR)/$(DYLIB_NAME)"
	@echo "==> Installed $(DYLIB_NAME) -> $(PLUGIN_LIB_DIR)/"
	@echo "==> Installed $(CONF_NAME) -> $(PLUGIN_DIR)/"
	@echo "Restart Steam and turn on Enable FPS Limiter in your game's Compatibility tab!"

uninstall:
	rm -f "$(PLUGIN_LIB_DIR)/$(DYLIB_NAME)"
	rm -f "$(SUPPORT_DIR)/$(DYLIB_NAME)"
	rm -f "$(PLUGIN_DIR)/$(CONF_NAME)"
	rmdir "$(PLUGIN_LIB_DIR)" 2>/dev/null || true
	@echo "==> Uninstalled fpslimit plugin."

clean:
	rm -rf $(OUT_DIR)

.PHONY: all install uninstall clean

