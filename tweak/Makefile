TARGET := iphone:clang:latest:16.0
ARCHS := arm64
FINALPACKAGE := 1
# Logos's .x.m output is kept: an .x object depends on it, and Theos otherwise deletes it after compiling,
# so every .x file would compile again on every build.
KEEP_LOGOS_INTERMEDIATES := 1

# version.txt at the repo root is the one version, bumped by Release Please's release PR. Theos
# stamps PACKAGE_VERSION into the .deb (control has no Version line) and reads it while common.mk
# loads, so it is set above the include.
SG_VERSION := $(or $(shell cat ../version.txt 2>/dev/null),0.0.0)
# A pre-release's hyphen becomes a tilde in the .deb, so dpkg sorts 1.0.0~beta.1 before 1.0.0.
PACKAGE_VERSION := $(subst -,~,$(SG_VERSION))

include $(THEOS)/makefiles/common.mk

# The What's new sheet's text, this version's section of CHANGELOG.md, as a gitignored header that
# App/Onboarding/WhatsNew.m reads. A copy of tweak/ without the scripts beside it builds without it.
ifneq ($(wildcard ../scripts/whats-new.sh),)
$(shell ../scripts/whats-new.sh $(SG_VERSION) ../CHANGELOG.md Sources/App/Onboarding/SGWhatsNewNotes.h)
endif

TWEAK_NAME := spotifyglass

# Every source under Sources/, so a new feature needs no Makefile edit. Shared/Flags/SGFlagList.m
# is generated from the IPA by scripts/extract-flags.py.
spotifyglass_FILES := $(shell find Sources -name '*.m' -o -name '*.x' -o -name '*.swift' | sort)
# The short and full Git IDs are baked into the dylib so Settings can identify the exact installed commit.
SG_BUILD_COMMIT := $(or $(shell git -C .. rev-parse --short=12 HEAD 2>/dev/null),unknown)
SG_BUILD_COMMIT_FULL := $(or $(shell git -C .. rev-parse HEAD 2>/dev/null),unknown)
spotifyglass_CFLAGS := -fobjc-arc -ISources -DSG_VERSION=\"$(SG_VERSION)\" -DSG_BUILD_COMMIT=\"$(SG_BUILD_COMMIT)\" -DSG_BUILD_COMMIT_FULL=\"$(SG_BUILD_COMMIT_FULL)\"
# The phone driver (Diagnostics/Driver.m) goes only into builds that carry FLEX: scripts/pipeline.sh sets
# SG_DRIVER=1 for those, and every other build (make release, the release workflow's .deb) leaves it out.
SG_DRIVER ?= 0
spotifyglass_CFLAGS += -DSG_DRIVER=$(SG_DRIVER)
spotifyglass_FRAMEWORKS := UIKit QuartzCore UniformTypeIdentifiers MediaPlayer CoreImage AudioToolbox AVFoundation AuthenticationServices CoreHaptics Accelerate CoreMotion CoreML CoreText OSLog
# zlib unpacks KuGou's KRC lyrics (Shared/LyricsSources/KuGou.m).
spotifyglass_LIBRARIES := z
# Runtime swizzling instead of Substrate so the dylib has no extra dependency inside the IPA.
spotifyglass_LOGOS_DEFAULT_GENERATOR := internal

# The audio effects' third-party C (vendor/audio: libbs2b, WDL's EEL2) is built by its own Makefile into a
# static library with its own flags, out of this one's -Werror and with its symbols hidden, into
# vendor/audio/build/ios/, which `clean` leaves alone and later builds only update. Listed as an object file
# it is a prerequisite of the link and linked in; only the two files using it see its headers.
SG_AUDIO := ../vendor/audio
SG_SPOTIFLAC_ROOT := ../vendor/spotiflac-engine/rust_backend
SG_SPOTIFLAC_TARGET := $(SG_SPOTIFLAC_ROOT)/target
SG_SPOTIFLAC_LIBRARY := $(SG_SPOTIFLAC_TARGET)/aarch64-apple-ios/release/libspotiflac_mobile.a
SG_SPOTIFLAC_SWIFT := $(SG_SPOTIFLAC_TARGET)/ios/SpotiFLACBackend.swift
SG_SPOTIFLAC_HEADERS := $(SG_SPOTIFLAC_TARGET)/ios/headers
spotifyglass_OBJ_FILES := $(SG_AUDIO)/build/ios/libsgaudio.a
spotifyglass_OBJ_FILES += $(SG_SPOTIFLAC_LIBRARY)
spotifyglass_FILES += $(SG_SPOTIFLAC_SWIFT)
spotifyglass_CFLAGS += -I$(SG_SPOTIFLAC_HEADERS)
ADDITIONAL_SWIFTFLAGS += -I$(SG_SPOTIFLAC_HEADERS)
spotifyglass_FRAMEWORKS += Security CoreFoundation
ADDITIONAL_LDFLAGS += -lc++
Sources/Shared/AudioEffects/SGDSPCrossfeed.m_CFLAGS := -isystem $(SG_AUDIO)/libbs2b
Sources/Shared/AudioEffects/SGDSPLiveprog.m_CFLAGS := -isystem $(SG_AUDIO)/wdl/eel2

include $(THEOS_MAKE_PATH)/tweak.mk

# The library is brought up to date before the tweak's instance builds, so the link finds it current.
spotifyglass.all.tweak.variables: sg-audio sg-spotiflac
.PHONY: sg-audio sg-spotiflac
sg-audio:
	@$(MAKE) --no-print-directory -C $(SG_AUDIO) PLATFORM=ios

sg-spotiflac:
	@if [ "$(SG_SPOTIFLAC_PREBUILT)" = "1" ]; then \
		test -s "$(SG_SPOTIFLAC_LIBRARY)" || { echo "Missing prebuilt SpotiFLAC iOS library." >&2; exit 1; }; \
		test -s "$(SG_SPOTIFLAC_SWIFT)" || { echo "Missing generated SpotiFLAC Swift bindings." >&2; exit 1; }; \
		test -s "$(SG_SPOTIFLAC_HEADERS)/SpotiFLACBackendFFI.h" || { echo "Missing generated SpotiFLAC FFI header." >&2; exit 1; }; \
		echo "Using prebuilt SpotiFLAC engine from CI cache/build step."; \
	else \
		../scripts/build-downloader-engine.sh; \
	fi

# The layers of Sources/ stay apart (scripts/check-layers.sh): an import across them fails the build.
# A copy of tweak/ made without the scripts beside it builds unchecked.
before-all::
	@if [ -x ../scripts/check-layers.sh ]; then ../scripts/check-layers.sh Sources; fi
