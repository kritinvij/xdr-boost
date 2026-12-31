PREFIX ?= /usr/local
BINARY = xdr-boost
BUILD_DIR = .build
APP_NAME = XDR Boost
APP_DIR = $(BUILD_DIR)/$(APP_NAME).app
APPLICATIONS ?= /Applications
INSTALLED_APP = $(APPLICATIONS)/$(APP_NAME).app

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
app: build
	@mkdir -p "$(APP_DIR)/Contents/MacOS"
	cp $(BUILD_DIR)/$(BINARY) "$(APP_DIR)/Contents/MacOS/$(BINARY)"
	cp Info.plist "$(APP_DIR)/Contents/Info.plist"
	codesign --force -s - "$(APP_DIR)"

# Quits any running copy by exact process name, copies the bundle over the installed one, and opens
# it. macOS 27 hides menu bar icons of apps outside /Applications.
install-app: app
	-pkill -x $(BINARY)
	@sleep 1
	ditto "$(APP_DIR)" "$(INSTALLED_APP)"
	codesign --verify "$(INSTALLED_APP)"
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
