;;; install.el --- Check the packaged runtime in a fresh profile -*- lexical-binding: t; -*-

(require 'ert)
(require 'package)
(setq package-archives nil)
(package-initialize)

(defun wasm-test--sha256 (file)
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (secure-hash 'sha256 (current-buffer))))

(defun wasm-test--text (file)
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(defun wasm-test--platform ()
  (let ((os (pcase system-type
              ('darwin "darwin") ('gnu/linux "linux") ('windows-nt "windows")))
        (cpu (car (split-string system-configuration "-"))))
    (concat os "-" (pcase cpu ("aarch64" "arm64") ("amd64" "x86_64") (_ cpu)))))

(defun wasm-test--checksums (manifest files)
  (should (equal (split-string (wasm-test--text manifest) "\n" t)
                 (mapcar (lambda (file) (concat (wasm-test--sha256 file) " *" file))
                         files))))

(defconst wasm-test--archive (expand-file-name (pop command-line-args-left)))
(let ((default-directory (file-name-directory wasm-test--archive)))
  (should (equal (wasm-test--platform)
                 (file-name-nondirectory (directory-file-name default-directory))))
  (wasm-test--checksums (concat wasm-test--archive ".sha256")
                        (list (file-name-nondirectory wasm-test--archive))))

;; Emacs 29 can mistake a top-level .dylib for Lisp during autoload generation.
(add-hook 'emacs-lisp-mode-hook #'check-parens)
(package-install-file wasm-test--archive)
(require 'wasm-runtime)
(defconst wasm-test--installed (file-name-directory (locate-library "wasm-runtime")))
(should (file-in-directory-p wasm-test--installed package-user-dir))

(wasm-test--checksums
 (expand-file-name "wasm-runtime-sources.sha256" wasm-test--installed)
 '("Makefile" "src/wasm-runtime-native.c" "wasm-runtime.el" "tools/stage-package.el"))

(defun wasm-test--diagnostic (pattern)
  (let ((err (should-error (wasm-load "test/core.wasm") :type 'wasm-runtime-error)))
    (should (string-match-p pattern (downcase (error-message-string err))))))

(let* ((coding-system-for-write 'utf-8-unix)
       (temporary (make-temp-file "wasm upgrade " t))
       (copy (expand-file-name "wasm-runtime" temporary))
       (wrapper (expand-file-name "wasm-runtime.elc" copy))
       (module (expand-file-name (concat "native/wasm-runtime-native" module-file-suffix) copy))
       (manifest (expand-file-name "wasm-runtime-native.manifest" copy)))
  (unwind-protect
      (progn
        (copy-directory wasm-test--installed copy nil nil t)
        (let ((expected (format "platform %s\nsha256 %s\n"
                                (wasm-test--platform) (wasm-test--sha256 module))))
          (should (equal expected (wasm-test--text manifest)))
          ;; Damage only the copy, before loading a good module into this process.
          (load wrapper nil t)
          (delete-file manifest)
          (wasm-test--diagnostic "integrity")
          (with-temp-file manifest
            (insert (replace-regexp-in-string (wasm-test--platform) "wrong-cpu" expected)))
          (wasm-test--diagnostic "incompatible")
          ;; A foreign OS also has a different module suffix.
          (rename-file module (concat module ".other"))
          (wasm-test--diagnostic "incompatible")
          (rename-file (concat module ".other") module)
          (with-temp-file manifest (insert expected))
          (with-temp-file module (insert "broken"))
          (wasm-test--diagnostic "integrity")
          (with-temp-file manifest
            (insert (format "platform %s\nsha256 %s\n"
                            (wasm-test--platform) (wasm-test--sha256 module))))
          (wasm-test--diagnostic "incompatible")
          (delete-file module)
          (wasm-test--diagnostic "missing.*module"))
        (load (locate-library "wasm-runtime") nil t)
        (wasm-let ((core "test/spec/i32.0.wasm"))
          (should (= 42 (wasm-call core "add" 20 22))))
        (wasm-let ((core "test/core.wat"))
          (should (= 3 (wasm-call core "count_byte" 0 6 ?a))))
        (let ((core (wasm-load-reactor "test/reactor.wasm")))
          (unwind-protect
              (should (= 1 (wasm-call core "initialized")))
            (wasm-unload core)))
        (let ((pool (wasm-pool-create "test/pool.wasm" 1)))
          (unwind-protect
              (let ((job (wasm-pool-submit pool 0 "get"))
                    (until (time-add (current-time) 5))
                    result)
                (while (and (not (setq result (wasm-poll job)))
                            (time-less-p (current-time) until))
                  (sleep-for 0.001))
                (should (equal '(ok 1) result)))
            (wasm-pool-close pool)))
        (let ((map (wasm-pool-map "test/pool.wasm" 2 "get" [nil nil nil]))
              (until (time-add (current-time) 5)))
          (unwind-protect
              (dotimes (index 4)
                (let (result)
                  (while (and (not (setq result (wasm-map-poll map)))
                              (time-less-p (current-time) until))
                    (sleep-for 0.001))
                  (should (equal (if (= index 3) :done '(ok 1)) result))))
            (wasm-map-cancel map)))
        ;; An upgraded wrapper must never silently call the already loaded module.
        (let ((wasm--expected-module-abi (1+ wasm--expected-module-abi)))
          (wasm-test--diagnostic "restart"))
        (delete-directory copy t)
        (copy-directory wasm-test--installed copy nil nil t)
        (load wrapper nil t)
        (wasm-test--diagnostic "restart"))
    (delete-directory temporary t)))

;;; install.el ends here
