;;; wasm-runtime.el --- Run WebAssembly in Wasmtime -*- lexical-binding: t -*-

;; Version: 0.3.0.1.20261216.0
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

(defcustom wasm-runtime-memory-pages 256
  "Maximum pages in a new store's memory, from 0 to 1024.
A linked instance inherits its provider's store limit."
  :type 'integer)

(define-error 'wasm-runtime-error "WebAssembly runtime error")
(define-error 'wasm-runtime-timeout "WebAssembly runtime timed out"
  'wasm-runtime-error)

(declare-function wasm--native-load "wasm-runtime-native" (file timeout pages imports))
(declare-function wasm--native-call "wasm-runtime-native" (core export timeout bytes &rest args))
(declare-function wasm--native-unload "wasm-runtime-native" (core))

(defconst wasm--module-directory
  (let* ((root (file-name-directory (or load-file-name buffer-file-name)))
         (native (expand-file-name "native" root)))
    (if (file-directory-p native) native root))
  "Directory containing the Wasmtime dynamic module.")

(defun wasm--ensure-module ()
  "Load the native backend from the package or source checkout."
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

(defun wasm-load (file &optional imports)
  "Load local WebAssembly FILE and return a stateful instance.
IMPORTS is an alist mapping module name strings to live core handles.
The module can import one named memory export from a supplied core."
  (unless (and (integerp wasm-runtime-memory-pages)
               (<= 0 wasm-runtime-memory-pages 1024))
    (signal 'wasm-runtime-error '("Expected a memory limit from 0 to 1024 pages")))
  (unless (and (proper-list-p imports)
               (cl-every (lambda (entry) (and (consp entry) (stringp (car entry))))
                         imports))
    (signal 'wasm-runtime-error '("Expected an alist of module names and cores")))
  (let ((path (expand-file-name file))
        (bindings (vconcat (cl-loop for (name . core) in imports
                                    append (list name core)))))
    (when (or (file-remote-p path) (not (file-regular-p path)))
      (signal 'wasm-runtime-error '("Expected a local WebAssembly binary file")))
    (wasm--ensure-module)
    (wasm--native-load path (wasm--timeout) wasm-runtime-memory-pages bindings)))

(defun wasm-call (core export &rest args)
  "Call EXPORT on CORE with ARGS.
Pass signed i32 and i64 values as Lisp integers.  A leading unibyte
string expands to an i32 pointer and length in the module's memory.
Pass f32 and f64 values as unsigned integers holding their IEEE 754 bits.
Use nil for null references and signed i64 integer tokens for externref.
A non-null funcref is an opaque handle restricted to its original core.
Return nil for void, a value for one result, or a list in result order."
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

(cl-defmacro with-wasm-core ((var file &optional imports) &rest body)
  "Load FILE with IMPORTS as VAR, run BODY, and unload the core on exit."
  (declare (indent 1) (debug ((symbolp form &optional form) body)))
  (let ((core (make-symbol "core")))
    `(let* ((,core (wasm-load ,file ,imports))
            (,var ,core))
       (unwind-protect
           (progn ,@body)
         (wasm-unload ,core)))))

(provide 'wasm-runtime)
;;; wasm-runtime.el ends here
