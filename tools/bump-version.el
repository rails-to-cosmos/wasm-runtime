;;; bump-version.el --- Update package and changelog versions -*- lexical-binding: t; -*-

(require 'cl-lib)

(defun wasm-release-next (current bump today)
  "Return the version after applying BUMP to CURRENT on TODAY."
  (unless (string-match-p
           (rx bos (= 4 (+ digit) ".") (= 8 digit) "." (+ digit) eos) current)
    (error "Invalid package version %s" current))
  (let* ((parts (vconcat (mapcar #'string-to-number (split-string current "[.]"))))
         (index (cl-position bump '("major" "minor" "patch" "build") :test #'equal)))
    (cond
     (index
      (cl-incf (aref parts index))
      (cl-loop for i from (1+ index) to 3 do (aset parts i 0)))
     ((not (equal bump "rev")) (error "Unknown version target %s" bump)))
    (aset parts 5 (if (and (not index) (= today (aref parts 4)))
                      (1+ (aref parts 5)) 0))
    (aset parts 4 today)
    (mapconcat #'number-to-string parts ".")))

(let* ((source "wasm-runtime.el")
       (log-file "CHANGELOG.org")
       (bump (pop command-line-args-left))
       (today (string-to-number (format-time-string "%Y%m%d")))
       current next)
  (with-temp-buffer
    (insert-file-contents source)
    (unless (re-search-forward "^;; Version: \\(.+\\)$" nil t)
      (error "Missing package version"))
    (setq current (match-string 1)
          next (save-match-data (wasm-release-next current bump today)))
    (replace-match next t t nil 1)
    (with-temp-buffer
      (insert-file-contents log-file)
      (unless (re-search-forward "^\\* Unreleased$" nil t)
        (error "Missing Unreleased heading"))
      (let ((start (point)))
        (unless (and (re-search-forward "^\\* \\(.+\\)$" nil t)
                     (equal current (match-string 1)))
          (error "Changelog and package version differ"))
        (goto-char start)
        (insert "\n\n* " next))
      (write-region nil nil log-file nil 'silent))
    (write-region nil nil source nil 'silent))
  (message "wasm-runtime %s -> %s" current next))

;;; bump-version.el ends here
