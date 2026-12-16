;;; stage-package.el --- Stage the wasm-runtime package -*- lexical-binding: t -*-

(require 'package)

(let* ((staging (pop command-line-args-left))
       (native-module (pop command-line-args-left))
       (native-license (pop command-line-args-left))
       (description (with-temp-buffer
                      (insert-file-contents "wasm-runtime.el")
                      (package-buffer-info)))
       (name (package-desc-full-name description))
       (directory (expand-file-name name staging))
       (native-dir (expand-file-name "native" directory)))
  ;; Emacs 29 scans top-level .dylib files during autoload generation.
  (make-directory native-dir t)
  (copy-file "wasm-runtime.el" (expand-file-name "wasm-runtime.el" directory))
  (copy-file native-module (expand-file-name (file-name-nondirectory native-module)
                                             native-dir))
  (copy-file native-license (expand-file-name "wasm-runtime-native.LICENSE" directory))
  (package-generate-description-file description
                                     (expand-file-name "wasm-runtime-pkg.el" directory))
  (princ name))

;;; stage-package.el ends here
