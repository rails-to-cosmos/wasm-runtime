;;; stage-package.el --- Stage the wasm-runtime package -*- lexical-binding: t -*-

(require 'package)

(let* ((staging (pop command-line-args-left))
       (native-module (pop command-line-args-left))
       (native-license (pop command-line-args-left))
       (description (with-temp-buffer
                      (insert-file-contents "wasm-runtime.el")
                      (package-buffer-info)))
       (name (package-desc-full-name description))
       (directory (expand-file-name name staging)))
  (make-directory directory)
  (copy-file "wasm-runtime.el" (expand-file-name "wasm-runtime.el" directory))
  (copy-file native-module (expand-file-name (file-name-nondirectory native-module)
                                             directory))
  (copy-file native-license (expand-file-name "wasm-runtime-native.LICENSE" directory))
  (package-generate-description-file description
                                     (expand-file-name "wasm-runtime-pkg.el" directory))
  (princ name))

;;; stage-package.el ends here
