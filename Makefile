.PHONY: build run debug test install bootstrap
JOBS ?= 5
export JOBS
export SDKROOT := $(shell xcrun --sdk macosx --show-sdk-path)

build:
	./Scripts/package.sh release

run: build
	open ".build/SuperGem Desktop.app"

debug:
	./Scripts/package.sh debug
	open ".build/SuperGem Desktop Debug.app"

bootstrap:
	./Scripts/bootstrap.sh

test: bootstrap
	swift test -j "$(JOBS)"

install: build
	./Scripts/install.sh
