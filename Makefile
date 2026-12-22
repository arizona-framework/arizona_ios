# The arizona this client is built and tested against: the ref pinned in
# .arizona-version (an arizona release tag, or `main` between releases), cloned
# into _arizona by `make arizona`. Point ARIZONA_DIR at another checkout (e.g.
# ../arizona) to try a client change against other arizona code; CI always uses
# the pin.
ARIZONA_VERSION := $(shell cat .arizona-version)
ARIZONA_DIR ?= _arizona
# Any available iPhone simulator; CI resolves a concrete UDID instead.
DESTINATION ?= platform=iOS Simulator,name=iPhone 16

.PHONY: arizona test build check-wire server e2e

# AzWire logic tests. Run anywhere: on Linux the SwiftUI renderer (AzClientUI)
# compiles to an empty module (canImport(SwiftUI) is false).
test:
	swift test

# The sample app (macOS + Xcode + `brew install xcodegen`).
build:
	cd Sample && xcodegen generate && xcodebuild build -scheme Sample -destination '$(DESTINATION)'

# Op/effect codes in Wire.swift against the arizona headers. Needs a compiled
# checkout (`rebar3 compile` there, or a `make server` run).
check-wire:
	scripts/check_wire.escript $(ARIZONA_DIR)

# Clone the pinned arizona ref and install its JS deps (the e2e server
# builds the Vite bundle).
arizona:
	git clone --quiet --depth 1 --branch $(ARIZONA_VERSION) https://github.com/arizona-framework/arizona.git _arizona
	cd _arizona && npm ci

# Arizona's e2e test server on :4040, which serves the /native examples.
server:
	cd $(ARIZONA_DIR) && PORT=4040 ERLANG_EXTRA_ARGS=-noshell ./scripts/start_test_server.sh

# XCUITest e2e on the Simulator against `make server`.
e2e:
	cd Sample && xcodegen generate && xcodebuild test -scheme Sample -destination '$(DESTINATION)'
