;;; wasm-runtime.el --- Run WebAssembly in Wasmtime -*- lexical-binding: t -*-

;; Version: 0.2.0.0.20261216.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: languages

;;; Commentary:

;; Load trusted WebAssembly modules through a native Wasmtime backend.
;; See README.org for build requirements and the byte-buffer ABI.

;;; Code:

(require 'cl-lib)

(defgroup wasm-runtime nil
  "Run WebAssembly in Wasmtime."
  :group 'lisp)

(defcustom wasm-runtime-timeout 5
  "Time limit in seconds for each load or call."
  :type 'number)

(define-error 'wasm-runtime-error "WebAssembly runtime error")
(define-error 'wasm-runtime-timeout "WebAssembly runtime timed out"
  'wasm-runtime-error)

(declare-function wasm--native-load "wasm-runtime-native" (file timeout))
(declare-function wasm--native-call "wasm-runtime-native" (core export timeout bytes &rest args))
(declare-function wasm--native-unload "wasm-runtime-native" (core))

(defconst wasm--module-directory
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory containing the Wasmtime dynamic module.")

(defun wasm--ensure-module ()
  "Load the native backend alongside this Lisp file."
  (unless (fboundp 'wasm--native-load)
    (unless (and (fboundp 'module-load) (bound-and-true-p module-file-suffix))
      (signal 'wasm-runtime-error '("This Emacs lacks dynamic module support")))
    (condition-case err
        (module-load (expand-file-name (concat "wasm-runtime-native" module-file-suffix)
                                      wasm--module-directory))
      (error (signal 'wasm-runtime-error (list (error-message-string err)))))))

(defun wasm--timeout ()
  "Return the positive native timeout as a Lisp float."
  (unless (and (numberp wasm-runtime-timeout) (> wasm-runtime-timeout 0)
               (<= wasm-runtime-timeout 2147483647))
    (signal 'wasm-runtime-error '("Expected a positive, finite timeout")))
  (float wasm-runtime-timeout))

(defun wasm-load (file)
  "Load local WebAssembly FILE and return a stateful instance."
  (let ((path (expand-file-name file)))
    (when (or (file-remote-p path) (not (file-regular-p path)))
      (signal 'wasm-runtime-error '("Expected a local WebAssembly binary file")))
    (wasm--ensure-module)
    (wasm--native-load path (wasm--timeout))))

(defun wasm-call (core export &rest args)
  "Call EXPORT on CORE with ARGS.
Pass signed i32 and i64 values as Lisp integers.  A leading unibyte
string expands to an i32 pointer and length in the module's memory.
Return a signed integer or nil for a function with no result."
  (unless (stringp export)
    (signal 'wasm-runtime-error '("Expected an export name string")))
  (let* ((bytes (and (stringp (car args)) (pop args)))
         (encoded
          (when bytes
            (when (multibyte-string-p bytes)
              (signal 'wasm-runtime-error '("Expected a unibyte string")))
            ;; Dynamic modules copy Lisp strings through a UTF-8 API.
            (decode-coding-string bytes 'iso-latin-1-unix))))
    (wasm--ensure-module)
    (apply #'wasm--native-call core export (wasm--timeout) encoded args)))

(defun wasm-unload (core)
  "Release CORE.  Repeated calls are safe."
  (wasm--ensure-module)
  (wasm--native-unload core))

(cl-defmacro with-wasm-core ((var file) &rest body)
  "Load FILE as VAR, run BODY, and unload the core on exit."
  (declare (indent 1) (debug ((symbolp form) body)))
  (let ((core (make-symbol "core")))
    `(let* ((,core (wasm-load ,file))
            (,var ,core))
       (unwind-protect
           (progn ,@body)
         (wasm-unload ,core)))))

(provide 'wasm-runtime)
;;; wasm-runtime.el ends here
