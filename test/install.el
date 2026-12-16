;;; install.el --- Check the packaged runtime in a fresh profile -*- lexical-binding: t; -*-

(require 'package)
(setq package-archives nil)
(package-initialize)

;; Reproduce Paredit's syntax check during autoload generation without
;; requiring Paredit.  Emacs 29 can mistake a top-level .dylib for Lisp.
(add-hook 'emacs-lisp-mode-hook #'check-parens)
(package-install-file (expand-file-name (pop command-line-args-left)))
(require 'wasm-runtime)
(unless (file-in-directory-p (locate-library "wasm-runtime") package-user-dir)
  (error "Expected the installed wasm-runtime"))
(with-wasm-core (core "test/spec/i32.0.wasm")
  (unless (= 42 (wasm-call core "add" 20 22))
    (error "Installed module failed addition")))

;;; install.el ends here
