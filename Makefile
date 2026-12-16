EMACS ?= emacs

.PHONY: check
check:
	@tmp=$$(mktemp -d) && trap 'rm -rf "$$tmp"' EXIT && \
		cp wasm-runtime.el "$$tmp" && \
		$(EMACS) -Q --batch -L "$$tmp" \
			--eval '(setq byte-compile-error-on-warn t)' \
			-f batch-byte-compile "$$tmp/wasm-runtime.el" && \
		$(EMACS) -Q --batch -L "$$tmp" -l test/test-wasm-runtime.el \
			-f ert-run-tests-batch-and-exit

ELPA_TOOLS ?= $(abspath ../elpa)
-include $(ELPA_TOOLS)/package.mk

.PHONY: major minor patch build rev
major minor patch build rev:
	@$(EMACS) -Q --script tools/bump-version.el $@
