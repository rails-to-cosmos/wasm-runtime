EMACS ?= emacs
CLANG_FORMAT ?= clang-format
GO ?= go
WASMTIME_DIR ?= $(CURDIR)/wasmtime
WASMTIME_LIBRARY ?= $(WASMTIME_DIR)/lib/libwasmtime.a
EMACS_INCLUDE_DIR ?= $(shell \
  executable=$$(command -v "$(EMACS)"); \
  test -n "$$executable" || exit; \
  resolved=$$(realpath "$$executable" 2>/dev/null) && executable=$$resolved; \
  bindir=$$(dirname "$$executable"); \
  for directory in "$$bindir/../include" "$$bindir/../Resources/include" \
      /Applications/Emacs.app/Contents/Resources/include /ucrt64/include /mingw64/include \
      /usr/local/include /usr/include; do \
    if test -r "$$directory/emacs-module.h"; then printf '%s\n' "$$directory"; break; fi; \
  done)
CFLAGS ?= -O3

HOST_OS := $(shell uname -s | tr '[:upper:]' '[:lower:]')
HOST_ARCH := $(shell uname -m)
TARGET_OS ?= $(if $(filter mingw% msys% cygwin%,$(HOST_OS)),windows,$(HOST_OS))
TARGET_ARCH ?= $(if $(filter arm64 aarch64,$(HOST_ARCH)),arm64,$(HOST_ARCH))

ifeq ($(TARGET_OS),windows)
MODULE_SUFFIX ?= .dll
MODULE_LINK := -shared -static -lws2_32 -ladvapi32 -luserenv -lbcrypt -lntdll \
  -lkernel32 -lole32 -lshell32 -lwinmm -lpsapi -lsecur32 -lcrypt32 -ldbghelp
else ifeq ($(TARGET_OS),darwin)
MODULE_SUFFIX ?= .dylib
OS_CPPFLAGS := -D_DARWIN_C_SOURCE
OS_CFLAGS := -fPIC -pthread
MODULE_LINK := -bundle -framework Security -framework CoreFoundation -framework SystemConfiguration
else
MODULE_SUFFIX ?= .so
OS_CFLAGS := -fPIC -pthread
MODULE_LINK := -shared -ldl -lm
endif

NATIVE_SOURCE := src/wasm-runtime-native.c
NATIVE_MODULE := wasm-runtime-native$(MODULE_SUFFIX)
NATIVE_FLAGS = $(CPPFLAGS) $(OS_CPPFLAGS) $(CFLAGS) $(OS_CFLAGS) -std=c17 -Wall -Wextra -Werror \
  -I"$(EMACS_INCLUDE_DIR)" -I"$(WASMTIME_DIR)/include"
PACKAGE_OUTPUT ?= dist/packages
PACKAGE_PLATFORM := $(TARGET_OS)-$(TARGET_ARCH)
PACKAGE_DIR := $(PACKAGE_OUTPUT)/$(PACKAGE_PLATFORM)
PACKAGE_VERSION := $(shell sed -n 's/^;; Version: //p' wasm-runtime.el)
PACKAGE_TARBALL := $(PACKAGE_DIR)/wasm-runtime-$(PACKAGE_VERSION).tar
SHA256 ?= $(if $(shell command -v sha256sum),sha256sum,shasum -a 256)

.PHONY: check check-go check-epochs test native check-format package check-package dist $(NATIVE_MODULE)
check: check-epochs
	@set -eu; \
		tmp=$$(mktemp -d); \
		trap 'rm -rf "$$tmp"' EXIT; \
		cp wasm-runtime.el "$(NATIVE_MODULE)" "$$tmp"; \
		if ! LC_ALL=C "$(EMACS)" -Q --batch -L "$$tmp" \
			-f batch-byte-compile "$$tmp/wasm-runtime.el" >"$$tmp/compile.log" 2>&1 || \
			grep -Eq '(^|[[:space:]])(Warning|Error):' "$$tmp/compile.log"; then \
			cat "$$tmp/compile.log" >&2; exit 1; \
		fi; \
		"$(EMACS)" -Q --batch -L "$$tmp" -l test/test-wasm-runtime.el \
			-f ert-run-tests-batch-and-exit

test: check

check-epochs: native
	@set -eu; \
		tmp=$$(mktemp -d ./.wasm-build.XXXXXX); \
		trap 'rm -rf "$$tmp"' EXIT; \
		$(CC) $(NATIVE_FLAGS) test/epoch-isolation.c "$(WASMTIME_LIBRARY)" \
			$(filter-out -bundle -shared,$(MODULE_LINK)) $(LDFLAGS) -o "$$tmp/epoch-isolation.exe"; \
		"$$tmp/epoch-isolation.exe"

check-go: native
	@set -eu; \
		tmp=$$(mktemp -d); \
		trap 'rm -rf "$$tmp"' EXIT; \
		GOOS=wasip1 GOARCH=wasm "$(GO)" build -buildmode=c-shared -ldflags='-s -w' \
			-o "$$tmp/go-reactor.wasm" test/go-reactor/main.go; \
		"$(EMACS)" -Q --batch -L . -l test/go-reactor/check.el "$$tmp/go-reactor.wasm"

native: $(NATIVE_MODULE)
# ELPA source packages build the module in the installed directory.
ifneq ($(wildcard wasm-runtime-pkg.el),)
	@set -eu; \
		hash=$$($(SHA256) -b "$(NATIVE_MODULE)"); \
		printf 'platform %s\nsha256 %s\n' "$(PACKAGE_PLATFORM)" "$${hash%% *}" > wasm-runtime-native.manifest
endif

$(NATIVE_MODULE):
	@test -n "$(EMACS_INCLUDE_DIR)" && test -r "$(EMACS_INCLUDE_DIR)/emacs-module.h" || { echo "Set EMACS_INCLUDE_DIR to the Emacs module headers"; exit 1; }
	@test -r "$(WASMTIME_DIR)/include/wasmtime.h" && test -r "$(WASMTIME_LIBRARY)" || { echo "Set WASMTIME_DIR to the extracted Wasmtime 51.0.0 C API"; exit 1; }
	@set -eu; \
		tmp=$$(mktemp -d ./.wasm-build.XXXXXX); \
		trap 'rm -rf "$$tmp"' EXIT; \
		$(CC) $(NATIVE_FLAGS) $(NATIVE_SOURCE) "$(WASMTIME_LIBRARY)" $(MODULE_LINK) $(LDFLAGS) -o "$$tmp/$@"; \
		mv "$$tmp/$@" "$@"

check-format:
	$(CLANG_FORMAT) --dry-run --Werror $(NATIVE_SOURCE) test/epoch-isolation.c

package: native
	@set -eu; \
		mkdir -p "$(PACKAGE_DIR)"; \
		tmp=$$(mktemp -d "$(PACKAGE_DIR)/.wasm-runtime.XXXXXX"); \
		trap 'rm -rf "$$tmp"' EXIT; \
		name=$$("$(EMACS)" -Q --script tools/stage-package.el "$$tmp" "$(NATIVE_MODULE)" \
			"$(WASMTIME_DIR)/LICENSE" "$(PACKAGE_PLATFORM)"); \
		(cd "$$tmp" && tar --format=ustar -cf "$$name.tar" "$$name" && $(SHA256) -b "$$name.tar" >"$$name.tar.sha256"); \
		mv "$$tmp/$$name.tar" "$$tmp/$$name.tar.sha256" "$(PACKAGE_DIR)/"; \
		printf '%s\n' "$(PACKAGE_DIR)/$$name.tar"

check-package:
	@set -eu; \
		tmp=$$(mktemp -d); \
		trap 'rm -rf "$$tmp"' EXIT; \
		$(MAKE) dist PACKAGE_OUTPUT="$$tmp"

dist: package
	@set -eu; \
		tmp=$$(mktemp -d); \
		trap 'rm -rf "$$tmp"' EXIT; \
		HOME="$$tmp" "$(EMACS)" -Q --batch --module-assertions \
			-l test/install.el "$(PACKAGE_TARBALL)"

.PHONY: major minor patch build rev
major minor patch build rev:
	@"$(EMACS)" -Q --script tools/bump-version.el $@
