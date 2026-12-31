PREFIX ?= /usr/local
BINARY = xdr-boost
BUILD_DIR = .build
APP_NAME = XDR Boost
APP_DIR = $(BUILD_DIR)/$(APP_NAME).app
APPLICATIONS ?= /Applications
INSTALLED_APP = $(APPLICATIONS)/$(APP_NAME).app
ICON = $(BUILD_DIR)/AppIcon.icns
LSREGISTER = /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

.PHONY: build install uninstall clean launch-agent remove-agent app install-app uninstall-app

build:
	@mkdir -p $(BUILD_DIR)
	swiftc -O -o $(BUILD_DIR)/$(BINARY) Sources/main.swift \
		-framework Cocoa -framework MetalKit -framework Metal

install: build
	install -d $(PREFIX)/bin
	install -m 755 $(BUILD_DIR)/$(BINARY) $(PREFIX)/bin/$(BINARY)

uninstall: remove-agent
	rm -f $(PREFIX)/bin/$(BINARY)

# Wraps the binary in an app bundle with an ad-hoc signature. Menu bar managers
# such as Hidden Bar need a bundle ID to keep the icon visible, and privacy
# permissions such as Input Monitoring attach to the app.
app: build $(ICON)
	@mkdir -p "$(APP_DIR)/Contents/MacOS" "$(APP_DIR)/Contents/Resources"
	cp $(BUILD_DIR)/$(BINARY) "$(APP_DIR)/Contents/MacOS/$(BINARY)"
	cp Info.plist "$(APP_DIR)/Contents/Info.plist"
	cp $(ICON) "$(APP_DIR)/Contents/Resources/AppIcon.icns"
	codesign --force -s - "$(APP_DIR)"

# The icon is drawn from code, so the repo carries no binary image to conflict
# on during upstream merges. It rebuilds only when the drawing code changes.
$(ICON): tools/make-icon.swift
	@mkdir -p $(BUILD_DIR)
	swiftc -O -o $(BUILD_DIR)/make-icon tools/make-icon.swift
	$(BUILD_DIR)/make-icon $(BUILD_DIR)/AppIcon.iconset
	iconutil -c icns -o $@ $(BUILD_DIR)/AppIcon.iconset

# Quits any running copy by exact process name, copies the bundle over the installed one, and opens
# it. macOS 27 hides menu bar icons of apps outside /Applications.
install-app: app
	-pkill -x $(BINARY)
	@sleep 1
	ditto "$(APP_DIR)" "$(INSTALLED_APP)"
	codesign --verify "$(INSTALLED_APP)"
	@# ditto keeps the bundle's old date, so launchers such as Raycast can keep
	@# showing a cached icon. A new date and a re-register prompt a refresh.
	touch "$(INSTALLED_APP)"
	-$(LSREGISTER) -f "$(INSTALLED_APP)"
	@# Spotlight can skip a freshly replaced bundle for minutes, which hides it
	@# from Spotlight and Raycast app search
	-mdimport "$(INSTALLED_APP)"
	open "$(INSTALLED_APP)"

uninstall-app:
	-pkill -x $(BINARY)
	rm -rf "$(INSTALLED_APP)"

# Install LaunchAgent to start on login
launch-agent: install
	@mkdir -p ~/Library/LaunchAgents
	@sed "s|__BINARY__|$(PREFIX)/bin/$(BINARY)|g" \
		com.xdr-boost.agent.plist > ~/Library/LaunchAgents/com.xdr-boost.agent.plist
	launchctl load ~/Library/LaunchAgents/com.xdr-boost.agent.plist
	@echo "xdr-boost will now start on login"

remove-agent:
	-launchctl unload ~/Library/LaunchAgents/com.xdr-boost.agent.plist 2>/dev/null
	rm -f ~/Library/LaunchAgents/com.xdr-boost.agent.plist

clean:
	rm -rf $(BUILD_DIR)
