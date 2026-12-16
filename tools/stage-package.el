;;; stage-package.el --- Stage the wasm-runtime package -*- lexical-binding: t -*-

(require 'package)

(defun wasm-stage--sha256 (file)
  "Hash FILE byte for byte."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (secure-hash 'sha256 (current-buffer))))

(defconst wasm-stage--source-files
  '("Makefile" "src/wasm-runtime-native.c" "wasm-runtime.el" "tools/stage-package.el"))

(let* ((staging (pop command-line-args-left))
       (native-module (pop command-line-args-left))
       (native-license (pop command-line-args-left))
       (platform (pop command-line-args-left))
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
  (let ((coding-system-for-write 'utf-8-unix))
    (with-temp-file (expand-file-name "wasm-runtime-native.manifest" directory)
      (insert (format "platform %s\nsha256 %s\n" platform (wasm-stage--sha256 native-module))))
    (with-temp-file (expand-file-name "wasm-runtime-sources.sha256" directory)
      (dolist (file wasm-stage--source-files)
        (insert (format "%s *%s\n" (wasm-stage--sha256 file) file)))))
  (princ name))

;;; stage-package.el ends here
