;;; compatibility.el --- Shared WebAssembly specification runner -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'json)
(require 'wasm-runtime)

(defconst wasm-test--dir (file-name-directory (or load-file-name buffer-file-name)))

(defun wasm-test--path (name)
  (expand-file-name name wasm-test--dir))

(defconst wasm-test--suites
  ;; Module, register, action, return, trap, exhaustion, invalid, malformed.
  '(("i32"               1 0  0  364  10 0  83  2)
    ("i64"               1 0  0  374  10 0  29  2)
    ("block"             1 0  0   52   0 0 155 15)
    ("br"                1 0  0   76   0 0  20  0)
    ("br_if"             1 0  0   88   0 0  29  0)
    ("br_table"          1 0  0  149   0 0  24  0)
    ("call"              1 0  0   69   1 2  18  0)
    ("if"                1 0  0  123   1 0  92 24)
    ("load"              1 0  0   37   0 0  46 13)
    ("loop"              1 0  0   77   0 0  27 15)
    ("memory"           11 0  0   53   0 0  18  6)
    ("memory_copy"      33 0 15 4320  18 0  64  0)
    ("memory_fill"      11 0  5   14   6 0  64  0)
    ("memory_grow"       8 2  0   80   7 0   7  0)
    ("memory_init"      24 0  9  126  14 0  67  0)
    ("memory_redundancy" 1 0  3    4   0 0   0  0)
    ("memory_size"       4 0  0   36   0 0   2  0)
    ("memory_trap"       2 0  0   10 170 0   0  0)
    ("return"            1 0  0   63   0 0  20  0)
    ("select"            2 0  0  116   2 0  28  0)
    ("store"             1 0  0    9   0 0  51  7)))

(defun wasm-test--value (value)
  "Convert WABT VALUE, preserving raw float bits and reference identity."
  (let ((text (alist-get 'value value)))
    (pcase (alist-get 'type value)
      ((or "i32" "i64")
       (let ((bits (if (equal (alist-get 'type value) "i32") 32 64))
             (n (string-to-number text)))
         (if (>= n (ash 1 (1- bits))) (- n (ash 1 bits)) n)))
      ((or "f32" "f64") (string-to-number text))
      ((or "externref" "funcref")
       (unless (equal text "null") (string-to-number text)))
      (_ (error "Unknown value %S" value)))))

(defun wasm-test--invoke (core command)
  "Check one invocation on CORE against the expected result in COMMAND."
  (unless core (error "Module failed to load"))
  (let* ((action (alist-get 'action command))
         (name (alist-get 'field action))
         (args (mapcar #'wasm-test--value (alist-get 'args action)))
         (kind (alist-get 'type command)))
    (unless (equal "invoke" (alist-get 'type action))
      (error "Unknown action %S" action))
    (pcase kind
      ((or "assert_return" "action")
       (let* ((values (mapcar #'wasm-test--value (alist-get 'expected command)))
              (expected (if (cdr values) values (car values)))
              (actual (apply #'wasm-call core name args)))
         (unless (equal expected actual)
           (error "%s %S expected %S, got %S" name args expected actual))))
      ((or "assert_trap" "assert_exhaustion")
       (let ((failure (condition-case err
                          (progn (apply #'wasm-call core name args) nil)
                        (wasm-runtime-error err))))
         (unless (and (eq (car failure) 'wasm-runtime-error)
                      (string-match-p
                       (pcase (alist-get 'text command)
                         ("call stack exhausted" "stack")
                         ("integer divide by zero" "divide by zero")
                         ("integer overflow" "overflow")
                         ("out of bounds memory access" "bounds")
                         ("undefined element"
                          (rx (or "element" "table out of bounds" "out of bounds table"))))
                       (downcase (error-message-string failure))))
           (error "%s %S expected %s, got %S"
                  name args (alist-get 'text command) failure))))
      (_ (error "Unknown command %S" command)))))

(defun wasm-test--probe (suite &optional report)
  "Check SUITE in source order.  Fail fast unless logging outcomes to REPORT."
  (let* ((dir (wasm-test--path "spec/"))
         (commands
          (with-temp-buffer
            (insert-file-contents (expand-file-name (concat suite ".json") dir))
            (alist-get 'commands (json-parse-buffer :object-type 'alist
                                                    :array-type 'list))))
         (kinds '("module" "register" "action" "assert_return" "assert_trap"
                  "assert_exhaustion" "assert_invalid" "assert_malformed"))
         (counts (make-vector (length kinds) 0))
         (modules (make-hash-table :test 'equal))
         (wasm-runtime-memory-pages
          (if (member suite '("call" "memory_grow")) 1024 256))
         (failures 0)
         imports)
    (should (equal "module" (alist-get 'type (car commands))))
    (unwind-protect
        (dolist (command commands)
          (let* ((kind (alist-get 'type command))
                 (line (alist-get 'line command))
                 (name (alist-get 'name command))
                 (status "PASS") (detail "-"))
            (cl-incf (aref counts (cl-position kind kinds :test #'equal)))
            (condition-case err
                (pcase kind
                  ((or "assert_invalid" "assert_malformed")
                   (setq status "EXCLUDED" detail (alist-get 'text command)))
                  ("module"
                   (when (and (null name) (gethash nil modules))
                     (wasm-unload (gethash nil modules))
                     (remhash nil modules))
                   (let ((file (expand-file-name (alist-get 'filename command) dir)))
                     (puthash name (wasm-load file imports) modules)))
                  ("register"
                   (push (cons (alist-get 'as command)
                               (or (gethash name modules) (error "Missing module %s" name)))
                         imports))
                  (_ (when (and (member suite '("i32" "i64")) (equal kind "assert_return"))
                       (unless (= 1 (length (alist-get 'expected command)))
                         (error "Expected one integer result")))
                     (wasm-test--invoke
                      (gethash (alist-get 'module (alist-get 'action command)) modules)
                      command)))
              (error
               (unless report
                 (ert-fail (format "%s.wast:%d %s" suite line (error-message-string err))))
               (cl-incf failures)
               (setq status "FAIL" detail (error-message-string err))))
            (when report
              (with-current-buffer report
                (insert (format "%s.wast\t%d\t%s\t%s\t%s\n"
                                suite line kind status
                                (replace-regexp-in-string "[\t\r\n]+" " " detail)))))))
      (maphash (lambda (_ core) (wasm-unload core)) modules))
    (should (equal (append counts nil) (cdr (assoc suite wasm-test--suites))))
    failures))

(defun wasm-test-report (file)
  "Write all suite outcomes to FILE as TSV, then signal on any failure."
  (let ((failures 0) (wasm-runtime-timeout 5))
    (with-temp-file file
      (insert "suite\tline\tcommand\tstatus\tdetail\n")
      (dolist (suite wasm-test--suites)
        (cl-incf failures (wasm-test--probe (car suite) (current-buffer)))))
    (unless (zerop failures) (error "%s failed commands" failures))))

(provide 'wasm-test-spec)
;;; compatibility.el ends here
