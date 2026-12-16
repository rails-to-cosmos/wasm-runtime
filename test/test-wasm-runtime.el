;;; test-wasm-runtime.el --- Integration tests for wasm-runtime -*- lexical-binding: t; -*-

(require 'wasm-test-spec
         (expand-file-name "compatibility"
                           (file-name-directory
                            (or (bound-and-true-p byte-compile-current-file)
                                load-file-name buffer-file-name))))

(defconst wasm-test--file (wasm-test--path "core.wasm"))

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

(defconst wasm-test--header (unibyte-string 0 97 115 109 1 0 0 0))

(defun wasm-test--reject (binary)
  "Check that loading BINARY fails without starting a process."
  (let ((file (make-temp-file "invalid " nil ".wasm"))
        (coding-system-for-write 'no-conversion)
        (before (process-list)))
    (unwind-protect
        (progn
          (with-temp-file file (insert binary))
          (should-error (wasm-load file) :type 'wasm-runtime-error :exclude-subtypes t)
          (dolist (process (process-list))
            (when (process-live-p process)
              (should (memq process before)))))
      (delete-file file))))

(ert-deftest wasm-test-invalid-module ()
  (wasm-test--reject "corrupt")
  (wasm-test--reject (unibyte-string 0 97 115 109 2 0 0 0))
  (wasm-test--reject (concat wasm-test--header (unibyte-string 1 4 1 96)))
  ;; (module (import "m" "g" (global i32)))
  (wasm-test--reject (concat wasm-test--header (unibyte-string 2 8 1 1 ?m 1 ?g 3 127 0))))

(ert-deftest wasm-test-native-start-trap ()
  ;; (module (func $start unreachable) (start $start))
  (wasm-test--reject
   (concat wasm-test--header (unibyte-string 1 4 1 96 0 0 3 2 1 0 8 1 0 10 5 1 3 0 0 11))))

(ert-deftest wasm-test-spec-i32 ()
  (wasm-test--probe "i32"))

(ert-deftest wasm-test-spec-i64 ()
  (wasm-test--probe "i64"))

(ert-deftest wasm-test-pywasm-fibonacci ()
  (with-wasm-core (core (wasm-test--path "pywasm/fibonacci.wasm"))
    (should (= 55 (wasm-call core "fibonacci" 10)))))

(ert-deftest wasm-test-function-label ()
  (with-wasm-core (core (wasm-test--path "branch.wasm"))
    (should (= 42 (wasm-call core "go")))
    (should (= 42 (wasm-call core "maybe" 1)))
    (should (= 7 (wasm-call core "maybe" 0)))))

(declare-function wasm--native-live-cores "wasm-runtime-native" ())

(defun wasm-test--abandon (baseline)
  "Leave an unclosed instance for collection."
  (let ((temporary (wasm-load wasm-test--file)))
    (unless (and (= (wasm--native-live-cores) (1+ baseline))
                 (= (wasm-call temporary "get") 0))
      (error "Expected a new live instance"))))

(ert-deftest wasm-test-native-lifetime ()
  (with-wasm-core (retained wasm-test--file)
    (garbage-collect)
    (let ((baseline (wasm--native-live-cores)))
      (should (> baseline 0))
      (let ((other (wasm-load wasm-test--file)))
        (should (= (1+ baseline) (wasm--native-live-cores)))
        (wasm-unload other)
        (wasm-unload other)
        (should (= baseline (wasm--native-live-cores))))
      (wasm-test--abandon baseline)
      (garbage-collect)
      (should (= baseline (wasm--native-live-cores)))
      (should (= 0 (wasm-call retained "get"))))))

(ert-deftest wasm-test-native-buffer ()
  (with-wasm-core (core (wasm-test--path "native.wasm"))
    (let ((bytes (apply #'unibyte-string (number-sequence 0 255))))
      ;; Latin-1 text must be rejected even when every character fits a byte.
      (should-error (wasm-call core "read" "é" 0) :type 'wasm-runtime-error)
      (dotimes (index 256)
        (should (= index (wasm-call core "read" bytes index))))
      (should-error (wasm-call core "read" (unibyte-string 0 1 2) 1)
                    :type 'wasm-runtime-error :exclude-subtypes t)
      (should (= -1 (wasm-call core "size")))
      (should-error (wasm-call core "bad-type" bytes) :type 'wasm-runtime-error)
      (should (= 255 (wasm-call core "read" bytes 255)))
      (should (= 17 (wasm-call core "λ"))))))

(ert-deftest wasm-test-native-vector-result ()
  (with-wasm-core (core (wasm-test--path "vector.wasm"))
    (should-error (wasm-call core "vector") :type 'wasm-runtime-error
                  :exclude-subtypes t)))

;;; test-wasm-runtime.el ends here
