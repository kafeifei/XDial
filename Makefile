SHELL := /bin/bash
BUILD_DIR := build
GOBIN := $(shell go env GOPATH)/bin
SINGBOX_TAGS := with_gvisor,with_quic,with_wireguard,with_utls,with_tailscale,with_openconnect
MACOS_MIN_VERSION := 15.0
BUILD_NUMBER ?= $(shell date +%s)

.PHONY: all purity test test-go cli icons launcher \
	xcframework-macos xcframework-ios xcframework-tvos \
	build-macos build-macos-signed install-debug release-macos test-macos \
	build-ios build-ios-signed build-tvos clean

all: test cli build-macos

purity:
	@bash scripts/check-purity.sh

test-go: purity
	go vet -tags '$(SINGBOX_TAGS)' ./core/... ./cmd/...
	go test -race -tags '$(SINGBOX_TAGS)' ./core/... ./cmd/...

test: test-go test-macos

cli: purity
	@mkdir -p $(BUILD_DIR)
	MACOSX_DEPLOYMENT_TARGET=$(MACOS_MIN_VERSION) go build -tags '$(SINGBOX_TAGS)' -trimpath -o $(BUILD_DIR)/xdial ./cmd/xdial

icons:
	@mkdir -p $(BUILD_DIR)/module-cache
	xcrun swiftc -O -module-cache-path $(BUILD_DIR)/module-cache tools/gen_icons.swift apple/macos/Sources/BrandIcons.swift -o $(BUILD_DIR)/gen_icons
	./$(BUILD_DIR)/gen_icons "$(CURDIR)"

launcher:
	@mkdir -p $(BUILD_DIR)/module-cache
	xcrun swiftc -O -module-cache-path $(BUILD_DIR)/module-cache tools/launch_app.swift -o $(BUILD_DIR)/launch_app

GO_CORE_SOURCES := $(shell find core -name '*.go') go.mod go.sum

$(BUILD_DIR)/frameworks/macos/Libbox.xcframework/Info.plist: $(GO_CORE_SOURCES)
	@bash scripts/check-purity.sh
	@mkdir -p $(BUILD_DIR)/frameworks/macos
	rm -rf $(BUILD_DIR)/frameworks/macos/Libbox.xcframework
	PATH="$(PATH):$(GOBIN)" MACOSX_DEPLOYMENT_TARGET=$(MACOS_MIN_VERSION) gomobile bind \
		-tags '$(SINGBOX_TAGS)' \
		-target=macos \
		-o $(BUILD_DIR)/frameworks/macos/Libbox.xcframework \
		github.com/sagernet/sing-box/experimental/libbox ./core/xdialbox

$(BUILD_DIR)/frameworks/ios/Libbox.xcframework/Info.plist: $(GO_CORE_SOURCES)
	@bash scripts/check-purity.sh
	@mkdir -p $(BUILD_DIR)/frameworks/ios
	rm -rf $(BUILD_DIR)/frameworks/ios/Libbox.xcframework
	PATH="$(PATH):$(GOBIN)" gomobile bind \
		-tags '$(SINGBOX_TAGS)' \
		-target=ios \
		-o $(BUILD_DIR)/frameworks/ios/Libbox.xcframework \
		github.com/sagernet/sing-box/experimental/libbox ./core/xdialbox

$(BUILD_DIR)/frameworks/tvos/Libbox.xcframework/Info.plist: $(GO_CORE_SOURCES)
	@bash scripts/check-purity.sh
	@mkdir -p $(BUILD_DIR)/frameworks/tvos
	rm -rf $(BUILD_DIR)/frameworks/tvos/Libbox.xcframework
	PATH="$(PATH):$(GOBIN)" gomobile bind \
		-tags '$(SINGBOX_TAGS)' \
		-target=tvos \
		-o $(BUILD_DIR)/frameworks/tvos/Libbox.xcframework \
		github.com/sagernet/sing-box/experimental/libbox ./core/xdialbox

xcframework-macos: $(BUILD_DIR)/frameworks/macos/Libbox.xcframework/Info.plist
xcframework-ios: $(BUILD_DIR)/frameworks/ios/Libbox.xcframework/Info.plist
xcframework-tvos: $(BUILD_DIR)/frameworks/tvos/Libbox.xcframework/Info.plist

build-macos: xcframework-macos icons cli
	cd apple/macos && xcodegen generate
	xcodebuild -project apple/macos/XDialMac.xcodeproj -scheme XDialMac \
		-configuration Debug -destination 'platform=macOS,arch=arm64' \
		-derivedDataPath $(CURDIR)/$(BUILD_DIR)/derived-macos \
		CURRENT_PROJECT_VERSION=$(BUILD_NUMBER) CODE_SIGNING_ALLOWED=NO build

build-macos-signed: xcframework-macos icons cli
	cd apple/macos && xcodegen generate
	xcodebuild -project apple/macos/XDialMac.xcodeproj -scheme XDialMac \
		-configuration Debug -destination 'platform=macOS,arch=arm64' \
		-derivedDataPath $(CURDIR)/$(BUILD_DIR)/signed-macos-debug \
		CURRENT_PROJECT_VERSION=$(BUILD_NUMBER) -allowProvisioningUpdates build

install-debug: build-macos-signed launcher
	bash scripts/install-debug.sh

release-macos: xcframework-macos icons cli
	cd apple/macos && xcodegen generate
	xcodebuild -project apple/macos/XDialMac.xcodeproj -scheme XDialMac \
		-configuration Release -destination 'platform=macOS,arch=arm64' \
		-derivedDataPath $(CURDIR)/$(BUILD_DIR)/signed-macos-release \
		CURRENT_PROJECT_VERSION=$(BUILD_NUMBER) build

test-macos: xcframework-macos icons cli
	cd apple/macos && xcodegen generate
	xcodebuild -project apple/macos/XDialMac.xcodeproj -scheme XDialMacTests \
		-configuration Debug -destination 'platform=macOS,arch=arm64' \
		-derivedDataPath $(CURDIR)/$(BUILD_DIR)/derived-macos-tests \
		CODE_SIGNING_ALLOWED=NO test

build-ios: xcframework-ios icons
	cd apple/ios && xcodegen generate
	xcodebuild -project apple/ios/XDialIOS.xcodeproj -scheme XDialIOS \
		-sdk iphonesimulator -configuration Debug \
		-destination 'generic/platform=iOS Simulator' \
		-derivedDataPath $(CURDIR)/$(BUILD_DIR)/derived-ios \
		CURRENT_PROJECT_VERSION=$(BUILD_NUMBER) CODE_SIGNING_ALLOWED=NO build

build-ios-signed: xcframework-ios icons
	cd apple/ios && xcodegen generate
	xcodebuild -project apple/ios/XDialIOS.xcodeproj -scheme XDialIOS \
		-configuration Debug -destination 'generic/platform=iOS' \
		-derivedDataPath $(CURDIR)/$(BUILD_DIR)/signed-ios-debug \
		CURRENT_PROJECT_VERSION=$(BUILD_NUMBER) -allowProvisioningUpdates build

build-tvos: xcframework-tvos icons
	cd apple/tvos && xcodegen generate
	xcodebuild -project apple/tvos/XDialTV.xcodeproj -scheme XDialTV \
		-sdk appletvsimulator -configuration Debug \
		-destination 'generic/platform=tvOS Simulator' \
		-derivedDataPath $(CURDIR)/$(BUILD_DIR)/derived-tvos \
		CURRENT_PROJECT_VERSION=$(BUILD_NUMBER) CODE_SIGNING_ALLOWED=NO build

clean:
	rm -rf $(BUILD_DIR) apple/macos/*.xcodeproj apple/ios/*.xcodeproj apple/tvos/*.xcodeproj
