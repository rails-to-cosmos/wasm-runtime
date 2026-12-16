EMACS ?= emacs
CLANG_FORMAT ?= clang-format
WASMTIME_DIR ?= $(CURDIR)/wasmtime
WASMTIME_LIBRARY ?= $(WASMTIME_DIR)/lib/libwasmtime.a
EMACS_INCLUDE_DIR ?= $(shell \
  executable=$$(command -v "$(EMACS)"); \
  test -n "$$executable" || exit; \
  resolved=$$(realpath "$$executable" 2>/dev/null) && executable=$$resolved; \
  bindir=$$(dirname "$$executable"); \
  for directory in "$$bindir/../include" "$$bindir/../Resources/include" \
      /Applications/Emacs.app/Contents/Resources/include /usr/local/include /usr/include; do \
    if test -r "$$directory/emacs-module.h"; then printf '%s\n' "$$directory"; break; fi; \
  done)
CFLAGS ?= -O3

ifeq ($(shell uname -s),Darwin)
MODULE_SUFFIX ?= .dylib
OS_CPPFLAGS := -D_DARWIN_C_SOURCE
MODULE_LINK := -bundle -framework Security -framework CoreFoundation -framework SystemConfiguration
else
MODULE_SUFFIX ?= .so
MODULE_LINK := -shared -ldl -lm
endif

NATIVE_SOURCE := src/wasm-runtime-native.c
NATIVE_MODULE := wasm-runtime-native$(MODULE_SUFFIX)
PACKAGE_OUTPUT ?= dist/packages

.PHONY: check test native check-format package $(NATIVE_MODULE)
check: native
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

native: $(NATIVE_MODULE)

$(NATIVE_MODULE):
	@test -n "$(EMACS_INCLUDE_DIR)" && test -r "$(EMACS_INCLUDE_DIR)/emacs-module.h" || { echo "Set EMACS_INCLUDE_DIR to the Emacs module headers"; exit 1; }
	@test -r "$(WASMTIME_DIR)/include/wasmtime.h" && test -r "$(WASMTIME_LIBRARY)" || { echo "Set WASMTIME_DIR to the extracted Wasmtime 51.0.0 C API"; exit 1; }
	$(CC) $(CPPFLAGS) $(OS_CPPFLAGS) $(CFLAGS) -std=c17 -fPIC -pthread -Wall -Wextra -Werror \
		-I"$(EMACS_INCLUDE_DIR)" -I"$(WASMTIME_DIR)/include" \
		$(NATIVE_SOURCE) "$(WASMTIME_LIBRARY)" $(MODULE_LINK) $(LDFLAGS) -o "$@"

check-format:
	$(CLANG_FORMAT) --dry-run --Werror $(NATIVE_SOURCE)

package: native
	@set -eu; \
		mkdir -p "$(PACKAGE_OUTPUT)"; \
		tmp=$$(mktemp -d "$(PACKAGE_OUTPUT)/.wasm-runtime.XXXXXX"); \
		trap 'rm -rf "$$tmp"' EXIT; \
		name=$$("$(EMACS)" -Q --script tools/stage-package.el "$$tmp" "$(NATIVE_MODULE)" "$(WASMTIME_DIR)/LICENSE"); \
		tar --format=ustar -cf "$$tmp/$$name.tar" -C "$$tmp" "$$name"; \
		mv "$$tmp/$$name.tar" "$(PACKAGE_OUTPUT)/$$name.tar"; \
		printf '%s\n' "$(PACKAGE_OUTPUT)/$$name.tar"

.PHONY: check-package
check-package:
	@set -eu; \
		tmp=$$(mktemp -d); \
		trap 'rm -rf "$$tmp"' EXIT; \
		$(MAKE) package PACKAGE_OUTPUT="$$tmp"; \
		HOME="$$tmp" "$(EMACS)" -Q --batch --module-assertions \
			-l test/install.el "$$tmp"/wasm-runtime-*.tar

.PHONY: major minor patch build rev
major minor patch build rev:
	@"$(EMACS)" -Q --script tools/bump-version.el $@
