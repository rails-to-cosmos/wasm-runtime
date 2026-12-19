;;; test-wasm-runtime.el --- Integration tests for wasm-runtime -*- lexical-binding: t; -*-

(require 'wasm-test-spec
         (expand-file-name "compatibility"
                           (file-name-directory
                            (or (bound-and-true-p byte-compile-current-file)
                                load-file-name buffer-file-name))))
(require 'wasm-test-poll (wasm-test--path "poll"))

(defconst wasm-test--file (wasm-test--path "core.wasm"))

(ert-deftest wasm-test-let-empty ()
  (should (= 42 (wasm-let () 41 42))))

(ert-deftest wasm-test-let-parallel ()
  (let ((first wasm-test--file))
    (should (= 0 (wasm-let ((first first) (second first))
                   (wasm-call first "add" 7)
                   (wasm-call second "get"))))))

(ert-deftest wasm-test-let-sequential-cleanup ()
  (let (saved)
    (should-error
     (wasm-let* ((first wasm-test--file)
                 (_second (progn (setq saved first) (wasm-test--path "missing.wasm"))))
       (ert-fail "Unexpected body"))
     :type 'wasm-runtime-error)
    (should saved)
    (should-error (wasm-call saved "get") :type 'wasm-runtime-error)))

(ert-deftest wasm-test-let-reassignment ()
  (let ((saved (wasm-let ((left wasm-test--file) (right wasm-test--file))
                 (prog1 (list left right)
                   (setq left right)))))
    (dolist (core saved)
      (should-error (wasm-call core "get") :type 'wasm-runtime-error))))

(ert-deftest wasm-test-let-partial-load ()
  (let (events)
    (cl-letf (((symbol-function 'wasm-load)
               (lambda (file &optional _imports)
                 (push file events)
                 (if (= file 3) (error "Load failed") file)))
              ((symbol-function 'wasm-unload) (lambda (core) (push (- core) events))))
      (should-error (wasm-let ((_a 1) (_b 2) (_c 3)) (ert-fail "Unexpected body")))
      (should (equal (reverse events) '(1 2 3 -2 -1))))))

(ert-deftest wasm-test-state-and-lifetime ()
  (let ((core (wasm-load wasm-test--file)))
    (unwind-protect
        (progn
          (should-not (wasm-call core "add" -2147483648))
          (wasm-let ((other wasm-test--file))
            (should (= 0 (wasm-call other "get"))))
          (should (= -2147483648 (wasm-call core "get"))))
      (wasm-unload core))
    (wasm-unload core)
    (should-error (wasm-call core "get") :type 'wasm-runtime-error)))

(ert-deftest wasm-test-integer-contract ()
  (wasm-let ((core wasm-test--file))
    (dolist (n '(-9223372036854775808 9223372036854775807))
      (should (= n (wasm-call core "wide" n))))
    (dolist (call '(("unknown") ("get" 1) ("add") ("add" 0.5)
                    ("add" -2147483649) ("add" 2147483648)
                    ("wide" -9223372036854775809) ("wide" 9223372036854775808)
                    ("byte" "λ" 0) ("byte" 1 "")))
      (should-error (apply #'wasm-call core call) :type 'wasm-runtime-error))
    (should (= 0 (wasm-call core "get")))))

(ert-deftest wasm-test-binary-memory-and-traps ()
  (wasm-let ((core wasm-test--file))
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
     (wasm-let ((core wasm-test--file))
       (setq saved core)
       (wasm-call core "missing"))
     :type 'wasm-runtime-error)
    (should saved)
    (should-error (wasm-call saved "get") :type 'wasm-runtime-error)))

(ert-deftest wasm-test-timeout ()
  (wasm-let ((core wasm-test--file))
    (let ((wasm-runtime-timeout 0.2))
      (should-error (wasm-call core "spin") :type 'wasm-runtime-timeout))
    (should-error (wasm-call core "get") :type 'wasm-runtime-error)))

(ert-deftest wasm-test-count-byte ()
  (wasm-let ((core wasm-test--file))
    (should (= 3 (wasm-call core "count_byte" 0 6 ?a)))
    (should (= 0 (wasm-call core "count_byte" (unibyte-string) 0)))
    (should (= 2 (wasm-call core "count_byte" (unibyte-string 255 0 255) 255)))
    (should (= 0 (wasm-call core "count_byte" (unibyte-string 255) 0)))))

(ert-deftest wasm-test-memory-bounds ()
  (wasm-let ((core wasm-test--file))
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
  (wasm-test--reject "(module)")
  (wasm-test--reject (unibyte-string 0 97 115 109 2 0 0 0))
  (wasm-test--reject (concat wasm-test--header (unibyte-string 1 4 1 96)))
  ;; (module (import "m" "g" (global i32)))
  (wasm-test--reject (concat wasm-test--header (unibyte-string 2 8 1 1 ?m 1 ?g 3 127 0))))

(ert-deftest wasm-test-native-start-trap ()
  ;; (module (func $start unreachable) (start $start))
  (wasm-test--reject
   (concat wasm-test--header (unibyte-string 1 4 1 96 0 0 3 2 1 0 8 1 0 10 5 1 3 0 0 11))))

(dolist (row wasm-test--suites)
  (let* ((suite (car row))
         (name (intern (concat "wasm-test-spec-" suite))))
    (ert-set-test name (make-ert-test :name name :body (lambda () (wasm-test--probe suite))))))

(ert-deftest wasm-test-mixed-results ()
  (wasm-let ((core (wasm-test--path "values.wasm")))
    ;; Negative zero, NaN payloads, and token zero must survive the round trip.
    (dolist (args '((#x80000000 #xfff8000000000123 0)
                    (#xffc01234 #x8000000000000000 nil)
                    (#xffffffff #xffffffffffffffff 17)))
      (should (equal args (apply #'wasm-call core "echo" args))))
    (dolist (args '((-1 0 nil) (0 -1 nil) (#x100000000 0 nil) (0 #x10000000000000000 nil)))
      (should-error (apply #'wasm-call core "echo" args) :type 'wasm-runtime-error))))

(ert-deftest wasm-test-externref-lifetime ()
  (wasm-let ((core (wasm-test--path "values.wasm")))
    (dolist (token '(-9223372036854775808 9223372036854775807 0 nil))
      (wasm-call core "save" token)
      (garbage-collect)
      (should (equal token (wasm-call core "get"))))))

(ert-deftest wasm-test-funcref-lifetime ()
  (let ((file (wasm-test--path "values.wasm")) ref)
    (wasm-let ((core file))
      (setq ref (wasm-call core "function"))
      (garbage-collect)
      (should (= 42 (wasm-call core "apply" ref)))
      (should-error (wasm-call core "apply" nil) :type 'wasm-runtime-error))
    (wasm-let ((other file))
      (should-error (wasm-call other "apply" ref) :type 'wasm-runtime-error))))

(ert-deftest wasm-test-memory-limit ()
  (should (= wasm-runtime-memory-pages 256))
  (wasm-let ((core (wasm-test--path "spec/memory_grow.0.wasm")))
    (should (= 0 (wasm-call core "grow" 256)))
    (should (= -1 (wasm-call core "grow" 1)))
    (should (= 256 (wasm-call core "size")))))

(ert-deftest wasm-test-memory-import-lifetime ()
  (wasm-let ((source (wasm-test--path "spec/memory_grow.5.wasm")))
    (let ((file (wasm-test--path "spec/memory_grow.6.wasm"))
          (imports (list (cons "grown-memory" source))))
      ;; The imported memory needs at least two pages.
      (should-error (wasm-load file imports) :type 'wasm-runtime-error)
      (should (= 1 (wasm-call source "grow")))
      (wasm-let ((middle file imports))
        (should (= 2 (wasm-call middle "grow")))
        (wasm-let ((leaf (wasm-test--path "spec/memory_grow.7.wasm")
                         (list (cons "grown-imported-memory" middle))))
          (should (= 3 (wasm-call source "grow")))
          (should (= 4 (wasm-call leaf "size")))
          (wasm-unload source)
          (should-error (wasm-load file imports) :type 'wasm-runtime-error)
          (should (= 4 (wasm-call middle "grow")))
          (wasm-unload middle)
          (garbage-collect)
          (should (= 5 (wasm-call leaf "size"))))))))

(ert-deftest wasm-test-import-timeout ()
  (wasm-let* ((source wasm-test--file)
              (child (wasm-test--path "import.wasm") (list (cons "source" source))))
    (should-error (wasm-call child "spin") :type 'wasm-runtime-timeout)
    (should-error (wasm-call child "spin") :type 'wasm-runtime-error :exclude-subtypes t)
    (should (= 99 (wasm-call source "byte" 0 1 0)))))

(ert-deftest wasm-test-pywasm-fibonacci ()
  (wasm-let ((core (wasm-test--path "pywasm/fibonacci.wasm")))
    (should (= 55 (wasm-call core "fibonacci" 10)))))

(ert-deftest wasm-test-function-label ()
  (wasm-let ((core (wasm-test--path "branch.wasm")))
    (should (= 42 (wasm-call core "go")))
    (should (= 42 (wasm-call core "maybe" 1)))
    (should (= 7 (wasm-call core "maybe" 0)))))

(declare-function wasm--native-live-cores "wasm-runtime-native" ())

(declare-function wasm--native-clear-cache "wasm-runtime-native" ())
(declare-function wasm--native-cache-info "wasm-runtime-native" ())

(defmacro wasm-test--with-empty-cache (&rest body)
  (declare (indent 0))
  `(progn
     (wasm--ensure-module)
     (wasm--native-clear-cache)
     (unwind-protect (progn ,@body)
       (wasm--native-clear-cache))))

(ert-deftest wasm-test-cache-path-replacement ()
  (wasm-test--with-empty-cache
    (let ((file (make-temp-file "cached " nil ".wat"
                                "(module (func (export \"value\") (result i32) i32.const 41))")))
      (unwind-protect
          (wasm-let ((first file) (second file))
            (should (equal '(1 1 1) (seq-take (wasm--native-cache-info) 3)))
            (with-temp-file file
              (insert "(module (func (export \"value\") (result i32) i32.const 42))"))
            (wasm-let ((edited file))
              (should (= 42 (wasm-call edited "value")))
              (should (= 41 (wasm-call first "value")))
              (should (equal '(1 2 2) (seq-take (wasm--native-cache-info) 3)))))
        (delete-file file)))))

(ert-deftest wasm-test-cache-evicts-least-recently-used ()
  (wasm-test--with-empty-cache
    (let ((file (make-temp-file "cached " nil ".wasm"))
          (coding-system-for-write 'no-conversion))
      (unwind-protect
          (cl-flet ((load-module (value)
                      (with-temp-file file
                        (insert wasm-test--header (unibyte-string 0 3 1 ?k value)))
                      (wasm-let ((core file)))))
            (wasm-let ((retained wasm-test--file))
              (dotimes (index 31)
                (load-module index))
              (wasm-let ((hit wasm-test--file)))
              (load-module 31)
              (should (equal '(1 33 32) (seq-take (wasm--native-cache-info) 3)))
              (wasm-let ((hit wasm-test--file)))
              (load-module 0)
              (should (equal '(2 34 32) (seq-take (wasm--native-cache-info) 3)))
              (wasm--native-clear-cache)
              (should (= 0 (wasm-call retained "get")))))
        (delete-file file)))))

(ert-deftest wasm-test-cache-accounts-for-input-bytes ()
  (wasm-test--with-empty-cache
    (let ((file (make-temp-file "cached " nil ".wasm"))
          (padding (* 11 1024 1024))
          (coding-system-for-write 'no-conversion))
      (unwind-protect
          (progn
            (dotimes (index 3)
              (with-temp-file file
                ;; Custom section with a one-byte name and 11 MiB of padding.
                (insert wasm-test--header (unibyte-string 0 130 128 192 5 1 (+ ?a index)))
                (insert-char 0 padding))
              (wasm-let ((core file))))
            (let* ((info (wasm--native-cache-info))
                   (retained (nth 3 info)))
              (should (equal '(0 3 2) (seq-take info 3)))
              (should (> retained (* 2 (+ padding 15))))
              (should (<= retained (* 32 1024 1024)))))
        (delete-file file)))))

(ert-deftest wasm-test-cache-applies-current-memory-limit ()
  (wasm-test--with-empty-cache
    (wasm-let ((core wasm-test--file))
      (let ((wasm-runtime-memory-pages 0))
        (should-error (wasm-load wasm-test--file)
                      :type 'wasm-runtime-error :exclude-subtypes t))
      (should (equal '(1 1 1) (seq-take (wasm--native-cache-info) 3)))
      (should (= 0 (wasm-call core "get"))))))

(ert-deftest wasm-test-cache-linked-memory-compiles-once ()
  (wasm-test--with-empty-cache
    (wasm-let* ((source wasm-test--file)
                (writer (wasm-test--path "import.wasm") (list (cons "source" source))))
      (should (equal '(0 2 2) (seq-take (wasm--native-cache-info) 3))))))

(load (wasm-test--path "reactor-tests.el") nil t)

(ert-deftest wasm-test-wat-import ()
  (let ((file (make-temp-file
               "linked " nil ".wat"
               "(module (import \"source\" \"memory\" (memory 1))
                  (func (export \"read\") (result i32) (i32.load8_u (i32.const 0))))"))
        (exec-path nil))
    (unwind-protect
        (wasm-let* ((source (wasm-test--path "core.wat"))
                    (reader file (list (cons "source" source))))
          (wasm-unload source)
          (should (= ?a (wasm-call reader "read"))))
      (delete-file file))))

(ert-deftest wasm-test-wat-limits ()
  (let ((file (wasm-test--path "core.wat")))
    (let ((wasm-runtime-memory-pages 0))
      (should-error (wasm-load file) :type 'wasm-runtime-error :exclude-subtypes t))
    ;; A positive timeout below one nanosecond gives an immediate deadline.
    (let ((wasm-runtime-timeout 1e-10))
      (should-error (wasm-load file) :type 'wasm-runtime-timeout))))

(ert-deftest wasm-test-wat-format ()
  (let ((file (make-temp-file "module " nil ".wat")))
    (unwind-protect
        (progn
          ;; A binary remains loadable regardless of its filename.
          (copy-file wasm-test--file file t)
          (wasm-let ((core file))
            (should (= 0 (wasm-call core "get")))
            (with-temp-file file (insert "(module (func"))
            (let ((before (wasm--native-live-cores))
                  (err (should-error (wasm-load file) :type 'wasm-runtime-error
                                     :exclude-subtypes t)))
              (should (string-match-p "1:14" (error-message-string err)))
              (should (= before (wasm--native-live-cores))))))
      (delete-file file))))

(defun wasm-test--abandon (baseline)
  "Leave an unclosed instance for collection."
  (let ((temporary (wasm-load wasm-test--file)))
    (unless (and (= (wasm--native-live-cores) (1+ baseline))
                 (= (wasm-call temporary "get") 0))
      (error "Expected a new live instance"))))

(ert-deftest wasm-test-native-lifetime ()
  (wasm-let ((retained wasm-test--file))
    (garbage-collect)
    (let ((baseline (wasm--native-live-cores)))
      (should (> baseline 0))
      (should-error (wasm-load (wasm-test--path "import.wasm")) :type 'wasm-runtime-error)
      (should (= baseline (wasm--native-live-cores)))
      (let ((other (wasm-load wasm-test--file)))
        (should (= (1+ baseline) (wasm--native-live-cores)))
        (wasm-unload other)
        (wasm-unload other)
        (should (= baseline (wasm--native-live-cores))))
      (wasm-test--abandon baseline)
      (garbage-collect)
      (should (= baseline (wasm--native-live-cores)))
      (should (= 0 (wasm-call retained "get"))))))

(ert-deftest wasm-test-oversized-buffer ()
  ;; The allocator grows memory to two pages on its first call.
  (let ((wasm-runtime-memory-pages 2))
    (wasm-let ((core (wasm-test--path "native.wasm")))
      (should-error (wasm-call core "read" (make-string 131073 0) 0)
                    :type 'wasm-runtime-error :exclude-subtypes t)
      (should-error (wasm-call core "read" 65536 1 0) :type 'wasm-runtime-error))))

(ert-deftest wasm-test-native-buffer ()
  (wasm-let ((core (wasm-test--path "native.wasm")))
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
  (wasm-let ((core (wasm-test--path "vector.wasm")))
    (should-error (wasm-call core "vector") :type 'wasm-runtime-error
                  :exclude-subtypes t)))

(ert-deftest wasm-test-job-result-and-reuse ()
  (wasm-let ((core wasm-test--file))
    (let ((job (wasm-submit core "add" 42)))
      (should (equal '(ok nil) (wasm-test--await-job job)))
      (should (equal '(ok 42)
                     (wasm-test--await-job (wasm-submit core "get"))))
      (should-not (wasm-cancel job))
      (wasm-unload core)
      (should (equal '(ok nil) (wasm-poll job))))))

(ert-deftest wasm-test-job-copies-byte-input ()
  (wasm-let ((core wasm-test--file))
    (let* ((bytes (unibyte-string ?a ?x 0 ?x ?a))
           (job (wasm-submit core "count_byte" bytes ?x)))
      (fillarray bytes ?x)
      (should (equal '(ok 2) (wasm-test--await-job job))))))

(ert-deftest wasm-test-job-validates-signature-and-limits ()
  (wasm-let ((core (wasm-test--path "job-limits.wat")))
    (let ((limit (* 1024 1024)))
      (should-error (wasm-submit core "pair") :type 'wasm-runtime-error)
      (should-error (wasm-submit core "length") :type 'wasm-runtime-error)
      (should-error (apply #'wasm-submit core "last" (make-list 17 0))
                    :type 'wasm-runtime-error)
      (should-error (wasm-submit core "length" (make-string (1+ limit) 0))
                    :type 'wasm-runtime-error)
      (should (equal (list 'ok limit)
                     (wasm-test--await-job
                      (wasm-submit core "length" (make-string limit 0))))))))

(ert-deftest wasm-test-job-timeout-before-execution ()
  (wasm-let ((core wasm-test--file))
    (let ((job (let ((wasm-runtime-timeout 1e-10))
                 (wasm-submit core "add" 42))))
      (should (eq 'timeout (car (wasm-test--await-job job))))
      (should (= 0 (wasm-call core "get"))))))

(ert-deftest wasm-test-job-unpolled-queue-capacity ()
  (let (cores jobs)
    (unwind-protect
        (progn
          (dotimes (_ 17) (push (wasm-load wasm-test--file) cores))
          (dotimes (i 16)
            (push (wasm-submit (nth i cores) "get") jobs))
          (should-error (wasm-submit (nth 16 cores) "get")
                        :type 'wasm-runtime-error)
          (should (equal '(ok 0) (wasm-test--await-job (car jobs))))
          (should (equal '(ok 0)
                         (wasm-test--await-job
                          (wasm-submit (nth 16 cores) "get")))))
      (wasm-shutdown)
      (mapc #'wasm-unload cores))))

(ert-deftest wasm-test-job-shutdown-and-restart ()
  (let ((gc-cons-threshold most-positive-fixnum)
        cores jobs)
    (unwind-protect
        (progn
          (dotimes (_ 17) (push (wasm-load wasm-test--file) cores))
          (dotimes (i 16)
            (push (wasm-submit (nth i cores) "get") jobs))
          (should-not (wasm-shutdown))
          ;; Submission must succeed even while all sixteen handles remain live.
          (should (equal '(ok 0)
                         (wasm-test--await-job
                          (wasm-submit (nth 16 cores) "get"))))
          (dolist (job jobs)
            (should (member (wasm-poll job) '((ok 0) (cancelled))))))
      (wasm-shutdown)
      (mapc #'wasm-unload cores))))

(ert-deftest wasm-test-job-cancel-on-linked-store ()
  (let ((gc-cons-threshold most-positive-fixnum))
    (garbage-collect)
    (should
     (catch 'accepted
       (dotimes (_ 10)
         (wasm-let* ((source wasm-test--file)
                     (child (wasm-test--path "import.wasm")
                            (list (cons "source" source))))
           (let ((job (wasm-submit child "spin")))
             (should-error (wasm-call source "get") :type 'wasm-runtime-error)
             (let* ((accepted (wasm-cancel job))
                    (result (wasm-test--await-job job)))
               (when accepted
                 (should (equal '(cancelled) result))
                 (should-not (wasm-cancel job))
                 (wasm-unload child)
                 (should (equal result (wasm-poll job)))
                 (throw 'accepted t))
               (should (eq 'timeout (car result)))))))))))

(ert-deftest wasm-test-job-trap-releases-buffer ()
  (wasm-let ((core wasm-test--file))
    (should (eq 'error
                (car (wasm-test--await-job (wasm-submit core "byte" "ax" 2)))))
    (should (= -1 (wasm-call core "size")))
    (should (equal (list 'ok ?x)
                   (wasm-test--await-job (wasm-submit core "byte" "ax" 1))))))

(ert-deftest wasm-test-job-finalizer-releases-slot ()
  (let ((gc-cons-threshold most-positive-fixnum)
        cores)
    (unwind-protect
        (progn
          (dotimes (_ 17) (push (wasm-load wasm-test--file) cores))
          (dotimes (i 16) (wasm-submit (nth i cores) "get"))
          (should-error (wasm-submit (nth 16 cores) "get")
                        :type 'wasm-runtime-error)
          (garbage-collect)
          (let ((until (time-add (current-time) 5))
                job)
            (while (and (not (setq job (ignore-errors
                                         (wasm-submit (nth 16 cores) "get"))))
                        (time-less-p (current-time) until))
              (sleep-for 0.001))
            (should job)
            (should (equal '(ok 0) (wasm-test--await-job job)))))
      (wasm-shutdown)
      (mapc #'wasm-unload cores))))

(ert-deftest wasm-test-pool-isolates-and-resets-worker-state ()
  (let* ((wasm-runtime-memory-pages 1)
         (file (make-temp-file "wasm-pool" nil ".wasm"))
         pool)
    (unwind-protect
        (progn
          (copy-file (wasm-test--path "pool.wasm") file t)
          (setq pool (wasm-pool-create file 2))
          (delete-file file)
          (wasm--native-clear-cache)
          (should (equal '(ok nil)
                         (wasm-test--await-job (wasm-pool-submit pool 0 "set" 42))))
          (let ((first (wasm-pool-submit pool 0 "get"))
                (second (wasm-pool-submit pool 1 "get")))
            (should (equal '(ok 42) (wasm-test--await-job first)))
            (should (equal '(ok 1) (wasm-test--await-job second))))
          (let ((wasm-runtime-memory-pages 2))
            (wasm-pool-reset pool 0))
          (should (equal '(ok -1)
                         (wasm-test--await-job (wasm-pool-submit pool 0 "grow" 1))))
          (should (equal '(ok 1)
                         (wasm-test--await-job (wasm-pool-submit pool 0 "get")))))
      (when pool (wasm-pool-close pool))
      (when (file-exists-p file) (delete-file file)))))

(ert-deftest wasm-test-pool-limits-workers-and-releases-capacity ()
  (let ((file (wasm-test--path "pool.wasm"))
        pool successor)
    (unwind-protect
        (progn
          (should-error (wasm-pool-create file 0) :type 'wasm-runtime-error)
          (should-error (wasm-pool-create file 9) :type 'wasm-runtime-error)
          (should-error (wasm-pool-create wasm-test--file 8)
                        :type 'wasm-runtime-error)
          (setq pool (wasm-pool-create file 8))
          (should-error (wasm-pool-create file 1) :type 'wasm-runtime-error)
          (should-error (wasm-pool-submit pool -1 "get") :type 'wasm-runtime-error)
          (should-error (wasm-pool-reset pool 8) :type 'wasm-runtime-error)
          (wasm-pool-close pool)
          (setq successor (wasm-pool-create file 8)))
      (when successor (wasm-pool-close successor))
      (when pool (wasm-pool-close pool)))))

(ert-deftest wasm-test-pool-close-keeps-terminal-handles ()
  (let ((pool (wasm-pool-create (wasm-test--path "pool.wasm") 2)))
    (unwind-protect
        (let ((done (wasm-pool-submit pool 0 "get"))
              (active (wasm-pool-submit pool 1 "spin")))
          (should (equal '(ok 1) (wasm-test--await-job done)))
          (wasm-shutdown)
          (should (equal '(ok 1) (wasm-poll done)))
          (should (memq (car (wasm-poll active)) '(cancelled timeout)))
          (should-error (wasm-pool-submit pool 0 "get") :type 'wasm-runtime-error))
      (wasm-pool-close pool))))

(ert-deftest wasm-test-pool-reset-retries-failed-initialization ()
  (let ((pool (wasm-pool-create (wasm-test--path "pool.wasm") 2)))
    (unwind-protect
        (progn
          (let ((wasm-runtime-timeout 1e-10))
            (should-error (wasm-pool-reset pool 0) :type 'wasm-runtime-timeout))
          (should-error (wasm-pool-submit pool 0 "get") :type 'wasm-runtime-error)
          (should (equal '(ok 1)
                         (wasm-test--await-job (wasm-pool-submit pool 1 "get"))))
          (wasm-pool-reset pool 0)
          (should (equal '(ok 1)
                         (wasm-test--await-job (wasm-pool-submit pool 0 "get")))))
      (wasm-pool-close pool))))

(ert-deftest wasm-test-pool-cancellation-keeps-running-peer ()
  (let ((pool (wasm-pool-create (wasm-test--path "pool.wasm") 2))
        (gc-cons-threshold most-positive-fixnum))
    (unwind-protect
        (should
         (catch 'observed
           (dotimes (_ 10)
             (let* ((first (wasm-pool-submit pool 0 "spin"))
                    (peer (wasm-pool-submit pool 1 "spin"))
                    (until (time-add (current-time) 0.1))
                    busy cancelled)
               (while (and (not (wasm--native-job-running-p peer))
                           (time-less-p (current-time) until))
                 (thread-yield))
               (when (wasm--native-job-running-p first)
                 (setq busy (condition-case nil
                                (progn (wasm-pool-reset pool 1) nil)
                              (wasm-runtime-error t))
                       cancelled (wasm-cancel first)))
               (let ((first-result (wasm-test--await-job first))
                     (peer-result (wasm-test--await-job peer)))
                 (should (eq 'timeout (car peer-result)))
                 (if cancelled
                     (progn
                       (should (equal '(cancelled) first-result))
                       (should-error (wasm-pool-submit pool 0 "get")
                                     :type 'wasm-runtime-error))
                   (should (eq 'timeout (car first-result)))))
               (wasm-pool-reset pool 0)
               (wasm-pool-reset pool 1)
               (when (and busy cancelled)
                 (throw 'observed t))))))
      (wasm-pool-close pool))))

(ert-deftest wasm-test-pool-close-releases-only-its-slots ()
  (let* ((file (wasm-test--path "pool.wasm"))
         (pool (wasm-pool-create file 1))
         spare jobs)
    (unwind-protect
        (progn
          (setq spare (wasm-pool-create file 1))
          (dotimes (_ 16)
            (let ((until (time-add (current-time) 5))
                  job)
              (while (and (not (setq job (ignore-errors
                                           (wasm-pool-submit pool 0 "get"))))
                          (time-less-p (current-time) until))
                (sleep-for 0.001))
              (should job)
              (push job jobs)))
          (wasm-pool-close spare)
          (setq spare (wasm-pool-create file 1))
          (should-error (wasm-pool-submit spare 0 "get") :type 'wasm-runtime-error)
          (wasm-pool-close pool)
          (should (equal '(ok 1)
                         (wasm-test--await-job (wasm-pool-submit spare 0 "get"))))
          (dolist (job jobs)
            (should (member (wasm-poll job) '((ok 1) (cancelled))))))
      (when spare (wasm-pool-close spare))
      (wasm-pool-close pool))))

(defun wasm-test--forget-pool ()
  (let ((pool (wasm-pool-create (wasm-test--path "pool.wasm") 2)))
    (wasm-pool-submit pool 0 "spin")
    nil))

(ert-deftest wasm-test-pool-finalizer-releases-stores ()
  (garbage-collect)
  (wasm--ensure-module)
  (let ((baseline (wasm--native-live-cores)))
    (wasm-test--forget-pool)
    (garbage-collect)
    (should (= baseline (wasm--native-live-cores)))))

(ert-deftest wasm-test-map-orders-skewed-results-and-bounds-its-window ()
  (let (submitted ready-first)
    (cl-letf (((symbol-function 'wasm-pool-create)
               (lambda (_file workers) (should (= workers 2)) 'pool))
              ((symbol-function 'wasm-pool-close) #'ignore)
              ((symbol-function 'wasm-pool-submit)
               (lambda (_pool slot _export arg)
                 (push (list slot arg) submitted)
                 arg))
              ((symbol-function 'wasm-poll)
               (lambda (job)
                 (when (or (/= job 7) ready-first) (list 'ok job)))))
      (let ((map (wasm-pool-map "pool.wasm" 2 "export" '((7) (4) (4) (9) (2)))))
        (should-not (wasm-map-poll map))
        (should-not (wasm-map-poll map))
        (should (equal (reverse submitted) '((0 7) (1 4))))
        (setq ready-first t)
        (should (equal (wasm-map-poll map) '(ok 7)))
        (should (equal (car submitted) '(0 4)))
        (should (equal (cl-loop repeat 4 collect (wasm-map-poll map))
                       '((ok 4) (ok 4) (ok 9) (ok 2))))
        (should (eq (wasm-map-poll map) :done))))))

(ert-deftest wasm-test-map-retains-submission-timeout ()
  (let ((wasm-runtime-timeout 2)
        timeouts)
    (cl-letf (((symbol-function 'wasm-pool-create) (lambda (_file _count) 'pool))
              ((symbol-function 'wasm-pool-close) #'ignore)
              ((symbol-function 'wasm-pool-submit)
               (lambda (&rest _)
                 (push wasm-runtime-timeout timeouts)
                 'job))
              ((symbol-function 'wasm-poll) (lambda (_job) '(ok 1))))
      (let ((map (wasm-pool-map "pool.wasm" 1 "get" '(nil nil))))
        (let ((wasm-runtime-timeout 3))
          (should (equal (wasm-map-poll map) '(ok 1))))
        (should (equal timeouts '(2.0 2.0)))
        (wasm-map-cancel map)))))

(ert-deftest wasm-test-map-rejects-improper-input-and-releases-failed-create ()
  (let* ((file (wasm-test--path "pool.wasm"))
         (cycle (list nil)))
    (setcdr cycle cycle)
    (should-error (wasm-pool-map file 2 "get" cycle) :type 'wasm-runtime-error)
    (should-error (wasm-pool-map file 8 "get" [nil malformed nil nil nil nil nil nil])
                  :type 'wasm-runtime-error)
    (wasm-pool-close (wasm-pool-create file 8))))

(ert-deftest wasm-test-map-returns-successes-before-refill-error ()
  (let ((submit (symbol-function 'wasm-pool-submit))
        (submitted 0))
    (cl-letf (((symbol-function 'wasm-pool-submit)
               (lambda (&rest args)
                 (cl-incf submitted)
                 (apply submit args))))
      (let ((map (wasm-pool-map (wasm-test--path "pool.wasm") 2
                               "get" [nil nil malformed nil])))
        (unwind-protect
            (progn
              (should (equal (wasm-test--await-job map #'wasm-map-poll) '(ok 1)))
              (should (equal (wasm-test--await-job map #'wasm-map-poll) '(ok 1)))
              (should (= submitted 2))
              (should-error (wasm-map-poll map) :type 'wasm-runtime-error)
              (should (eq (wasm-map-poll map) :done)))
          (wasm-map-cancel map))))))

(ert-deftest wasm-test-map-stops-after-guest-error ()
  (let ((map (wasm-pool-map (wasm-test--path "reactor.wasm") 2 "exit" [nil nil nil])))
    (unwind-protect
        (progn
          (should (eq (car (wasm-test--await-job map #'wasm-map-poll)) 'error))
          (should (eq (wasm-map-poll map) :done)))
      (wasm-map-cancel map))))

(ert-deftest wasm-test-map-returns-timeout-before-discarding-later-jobs ()
  (let* ((wasm-runtime-timeout 1.0)
         (map (wasm-pool-map (wasm-test--path "pool.wasm") 2
                            "spin" '(nil nil nil))))
    (unwind-protect
        (progn
          (should (eq (car (wasm-test--await-job map #'wasm-map-poll)) 'timeout))
          (should (eq (wasm-map-poll map) :done)))
      (wasm-map-cancel map))))

(ert-deftest wasm-test-map-cancel-releases-backpressured-pool ()
  (let* ((file (wasm-test--path "pool.wasm"))
         (map (wasm-pool-map file 8 "spin" (make-list 9 nil))))
    (unwind-protect
        (progn
          (wasm-map-cancel map)
          (should (eq (wasm-map-poll map) :done))
          (wasm-pool-close (wasm-pool-create file 8)))
      (wasm-map-cancel map))))

(ert-deftest wasm-test-map-quit-during-poll-releases-pool ()
  (let* ((file (wasm-test--path "pool.wasm"))
         (map (wasm-pool-map file 8 "get" (make-list 9 nil))))
    (unwind-protect
        (cl-letf (((symbol-function 'wasm-poll) (lambda (_job) (signal 'quit nil))))
          (let (interrupted)
            (condition-case nil (wasm-map-poll map) (quit (setq interrupted t)))
            (should interrupted))
          (should (eq (wasm-map-poll map) :done))
          (wasm-pool-close (wasm-pool-create file 8)))
      (wasm-map-cancel map))))

(ert-deftest wasm-test-map-empty-finishes-without-opening-pool ()
  (should (eq (wasm-map-poll (wasm-pool-map "missing.wasm" 2 "get" []))
              :done)))

;;; test-wasm-runtime.el ends here
