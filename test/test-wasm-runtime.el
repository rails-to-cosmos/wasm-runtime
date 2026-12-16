;;; test-wasm-runtime.el --- Integration tests for wasm-runtime -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'json)
(require 'wasm-runtime)

(defconst wasm-test--file
  (expand-file-name "core.wasm" (file-name-directory (or load-file-name buffer-file-name)))
  "Test binary compiled from core.wat.")

(ert-deftest wasm-test-state-and-lifetime ()
  (let ((core (wasm-load wasm-test--file)))
    (unwind-protect
        (progn
          (should-not (wasm-call core "add" -2147483648))
          (with-wasm-core (other wasm-test--file)
            (should (= 0 (wasm-call other "get"))))
          (should (= -2147483648 (wasm-call core "get"))))
      (wasm-unload core))
    (wasm-unload core)
    (should-error (wasm-call core "get") :type 'wasm-runtime-error)))

(ert-deftest wasm-test-integer-contract ()
  (with-wasm-core (core wasm-test--file)
    (dolist (n '(-9223372036854775808 9223372036854775807))
      (should (= n (wasm-call core "wide" n))))
    (dolist (call '(("unknown") ("get" 1) ("add") ("add" 0.5)
                    ("add" -2147483649) ("add" 2147483648)
                    ("wide" -9223372036854775809) ("wide" 9223372036854775808)
                    ("byte" "λ" 0) ("byte" 1 "")))
      (should-error (apply #'wasm-call core call) :type 'wasm-runtime-error))
    (should (= 0 (wasm-call core "get")))))

(ert-deftest wasm-test-binary-memory-and-traps ()
  (with-wasm-core (core wasm-test--file)
    (let ((bytes (unibyte-string 0 10 128 255)))
      (dotimes (index (length bytes))
        (should (= (aref bytes index) (wasm-call core "byte" bytes index)))
        (should (= -1 (wasm-call core "size"))))
      (should-error (wasm-call core "byte" bytes 4) :type 'wasm-runtime-error)
      (should (= -1 (wasm-call core "size")))
      (should (= 255 (wasm-call core "byte" bytes 3))))))

(ert-deftest wasm-test-unwind ()
  (let (saved)
    (should-error
     (with-wasm-core (core wasm-test--file)
       (setq saved core)
       (wasm-call core "missing"))
     :type 'wasm-runtime-error)
    (should saved)
    (should-error (wasm-call saved "get") :type 'wasm-runtime-error)))

(ert-deftest wasm-test-timeout ()
  (with-wasm-core (core wasm-test--file)
    (let ((wasm-runtime-timeout 0.2))
      (should-error (wasm-call core "spin") :type 'wasm-runtime-timeout))
    (should-error (wasm-call core "get") :type 'wasm-runtime-error)))

(ert-deftest wasm-test-count-byte ()
  (with-wasm-core (core wasm-test--file)
    (should (= 3 (wasm-call core "count_byte" 0 6 ?a)))
    (should (= 0 (wasm-call core "count_byte" (unibyte-string) 0)))
    (should (= 2 (wasm-call core "count_byte" (unibyte-string 255 0 255) 255)))
    (should (= 0 (wasm-call core "count_byte" (unibyte-string 255) 0)))))

(ert-deftest wasm-test-memory-bounds ()
  (with-wasm-core (core wasm-test--file)
    (should (= 0 (wasm-call core "byte" 65535 1 0)))
    (dolist (addr '(-1 65536))
      (should-error (wasm-call core "byte" addr 1 0) :type 'wasm-runtime-error))
    (should-error (wasm-call core "byte" (make-string 65520 0) 0)
                  :type 'wasm-runtime-error)
    (should (= -1 (wasm-call core "size")))
    (should (= ?a (wasm-call core "byte" 0 1 0)))))

(ert-deftest wasm-test-invalid-module ()
  (let ((file (make-temp-file "invalid" nil ".wasm"))
        (before (process-list))
        (header (unibyte-string 0 97 115 109 1 0 0 0)))
    (unwind-protect
        (dolist (binary
                 (list "corrupt"
                       (unibyte-string 0 97 115 109 2 0 0 0)
                       (concat header (unibyte-string 1 4 1 96))
                       ;; (module (import "m" "g" (global i32)))
                       (concat header (unibyte-string 2 8 1 1 ?m 1 ?g 3 127 0))))
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file file (insert binary)))
          (should-error (wasm-load file) :type 'wasm-runtime-error)
          (dolist (process (process-list))
            (when (process-live-p process)
              (should (memq process before)))))
      (delete-file file))))

(defun wasm-test--signed (value)
  "Interpret a WABT integer VALUE as a signed Lisp integer."
  (let* ((bits (pcase (alist-get 'type value)
                 ("i32" 32)
                 ("i64" 64)
                 (_ (ert-fail value))))
         (n (string-to-number (alist-get 'value value))))
    (if (>= n (ash 1 (1- bits))) (- n (ash 1 bits)) n)))

(defun wasm-test--spec (suite expected-returns expected-invalid)
  "Run SUITE and check its command counts."
  (let* ((dir (expand-file-name "spec/" (file-name-directory wasm-test--file)))
         (commands
          (with-temp-buffer
            (insert-file-contents (expand-file-name (concat suite ".json") dir))
            (alist-get 'commands (json-parse-buffer :object-type 'alist
                                                    :array-type 'list))))
         (module (pop commands))
         (returns 0) (traps 0) (invalid 0) (malformed 0))
    (should (equal "module" (alist-get 'type module)))
    (with-wasm-core (core (expand-file-name (alist-get 'filename module) dir))
      (dolist (command commands)
        (ert-info ((format "%s.wast line %d" suite (alist-get 'line command)))
          (pcase (alist-get 'type command)
            ("assert_invalid" (cl-incf invalid))
            ("assert_malformed" (cl-incf malformed))
            ((or "assert_return" "assert_trap")
             (let* ((action (alist-get 'action command))
                    (name (alist-get 'field action))
                    (args (mapcar #'wasm-test--signed (alist-get 'args action)))
                    (expected (alist-get 'expected command)))
               (should (equal "invoke" (alist-get 'type action)))
               (if (equal "assert_trap" (alist-get 'type command))
                   (progn
                     (should-error (apply #'wasm-call core name args)
                                   :type 'wasm-runtime-error :exclude-subtypes t)
                     (cl-incf traps))
                 (should (= 1 (length expected)))
                 (should (= (wasm-test--signed (car expected))
                            (apply #'wasm-call core name args)))
                 (cl-incf returns))))
            (_ (ert-fail command))))))
    (should (= returns expected-returns))
    (should (= traps 10))
    (should (= invalid expected-invalid))
    (should (= malformed 2))))

(ert-deftest wasm-test-spec-i32 ()
  (wasm-test--spec "i32" 364 83))

(ert-deftest wasm-test-spec-i64 ()
  (wasm-test--spec "i64" 374 29))

(ert-deftest wasm-test-pywasm-fibonacci ()
  (with-wasm-core (core (expand-file-name "pywasm/fibonacci.wasm"
                                          (file-name-directory wasm-test--file)))
    (should (= 55 (wasm-call core "fibonacci" 10)))))

(ert-deftest wasm-test-function-label ()
  (with-wasm-core (core (expand-file-name "branch.wasm"
                                          (file-name-directory wasm-test--file)))
    (should (= 42 (wasm-call core "go")))
    (should (= 42 (wasm-call core "maybe" 1)))
    (should (= 7 (wasm-call core "maybe" 0)))))

;;; test-wasm-runtime.el ends here
