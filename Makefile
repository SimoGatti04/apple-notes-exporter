# Apple Notes Exporter (Notes to PDF) - Makefile

.PHONY: help build run clean rebuild test test-ui install

PROJECT = Apple Notes Exporter/Apple Notes Exporter.xcodeproj
SCHEME = Apple Notes Exporter
CONFIG = Debug
BUILD_DIR = Apple Notes Exporter/build
APP_NAME = Apple Notes Exporter.app

UNSIGNED = CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO

ifeq ($(shell xcode-select -p 2>/dev/null),/Library/Developer/CommandLineTools)
  export DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer
endif

help:
	@echo "Apple Notes Exporter - Make targets:"
	@echo ""
	@echo "  make build    - Build the macOS app (Debug, unsigned)"
	@echo "  make run      - Build and launch the app"
	@echo "  make test     - Run unit tests (unsigned Debug)"
	@echo "  make test-ui  - Run UI tests (requires a signed runner)"
	@echo "  make clean    - Remove build artifacts"
	@echo "  make rebuild  - Clean and build"
	@echo "  make install  - Build and install to /Applications"

build:
	@echo "Building $(SCHEME)..."
	@set -o pipefail && xcodebuild -project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration $(CONFIG) \
		-derivedDataPath "$(BUILD_DIR)" \
		$(UNSIGNED) \
		build 2>&1 | tee build.log | grep -E "error:|warning:|BUILD SUCCEEDED|BUILD FAILED|^/" || true
	@if grep -q "BUILD FAILED" build.log 2>/dev/null; then \
		echo "Build failed:"; \
		grep "error:" build.log | head -20; \
		exit 1; \
	elif grep -q "BUILD SUCCEEDED" build.log 2>/dev/null; then \
		echo "Build succeeded"; \
	fi

test:
	xcodebuild test \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration $(CONFIG) \
		-derivedDataPath "$(BUILD_DIR)" \
		-only-testing:"Apple Notes ExporterTests" \
		$(UNSIGNED)

test-ui:
	xcodebuild test \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration $(CONFIG) \
		-derivedDataPath "$(BUILD_DIR)" \
		-only-testing:"Apple Notes ExporterUITests"

run: build
	open "$(BUILD_DIR)/Build/Products/$(CONFIG)/$(APP_NAME)"

clean:
	rm -rf "$(BUILD_DIR)" build.log

rebuild: clean build

install: build
	cp -R "$(BUILD_DIR)/Build/Products/$(CONFIG)/$(APP_NAME)" /Applications/
