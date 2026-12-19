;;; reactor-tests.el --- Restricted WASI Preview 1 reactor tests -*- lexical-binding: t; -*-

(defmacro wasm-test--with-reactor (core &rest body)
  (declare (indent 1))
  `(let ((,core (wasm-load-reactor (wasm-test--path "reactor.wasm"))))
     (unwind-protect (progn ,@body)
       (wasm-unload ,core))))

(ert-deftest wasm-test-reactor-opt-in ()
  (should-error (wasm-load (wasm-test--path "reactor.wasm"))
                :type 'wasm-runtime-error)
  (should-error (wasm-load-reactor (wasm-test--path "reactor.wat"))
                :type 'wasm-runtime-error))

(ert-deftest wasm-test-cache-applies-current-import-policy ()
  (wasm-test--with-empty-cache
    (wasm-test--with-reactor core
      (should-error (wasm-load (wasm-test--path "reactor.wasm"))
                    :type 'wasm-runtime-error :exclude-subtypes t)
      (wasm-test--with-reactor other
        (should (= 1 (wasm-call other "initialized")))
        (should (= 1 (wasm-call core "initialized"))))
      (should (equal '(2 1 1) (seq-take (wasm--native-cache-info) 3))))))

(ert-deftest wasm-test-reactor-state-and-unload ()
  (wasm--ensure-module)
  (let ((baseline (wasm--native-live-cores)))
    (wasm-test--with-reactor first
      (wasm-test--with-reactor second
        (should (= 1 (wasm-call first "initialized")))
        (should (= 1 (wasm-call second "initialized")))
        (should (= (+ baseline 2) (wasm--native-live-cores)))))
    (should (= baseline (wasm--native-live-cores)))))

(ert-deftest wasm-test-reactor-reserves-initializer ()
  (wasm-test--with-reactor core
    (dolist (export (list "_initialize" "init-alias" "init\0alias" "init-ref"))
      (let ((failure (should-error (wasm-call core export)
                                   :type 'wasm-runtime-error)))
        (should (string-match-p "initializer is reserved" (cadr failure)))))
    (should (= 1 (wasm-call core "initialized")))))

(ert-deftest wasm-test-reactor-memory-export-is-optional ()
  (let ((core (wasm-load-reactor (wasm-test--path "reactor-no-memory.wasm"))))
    (unwind-protect
        (progn
          (should (= 42 (wasm-call core "add" 20 22)))
          (let ((failure (should-error
                          (wasm-call core "add" (unibyte-string ?x))
                          :type 'wasm-runtime-error)))
            (should (string-match-p "exported 32-bit memory" (cadr failure)))))
      (wasm-unload core))))

(ert-deftest wasm-test-reactor-empty-configuration ()
  (wasm-test--with-reactor core
    (should (equal '(0 0 0 0 0 0 0) (wasm-call core "configuration")))))

(ert-deftest wasm-test-reactor-clock ()
  (wasm-test--with-reactor core
    (dolist (clock '(0 1))
      (pcase-let ((`(,status ,time) (wasm-call core "clock" clock)))
        (should (= 0 status))
        (should (> time 0))))
    (should (= 28 (car (wasm-call core "clock" 2))))
    (should (= 21 (wasm-call core "bad-clock-pointer")))))

(ert-deftest wasm-test-reactor-random-bounds ()
  (wasm-test--with-reactor core
    (should (= 0 (wasm-call core "random" 0 32)))
    (should (= 0 (wasm-call core "random" 0 65536)))
    (should (= 21 (wasm-call core "random" 65535 2)))
    (should (= 21 (wasm-call core "random" -1 1)))
    (should (= 28 (wasm-call core "random" 0 65537)))
    (should (= 28 (wasm-call core "random" 0 -1)))))

(ert-deftest wasm-test-reactor-charges-random-to-fuel ()
  (wasm-test--with-reactor core
    (should-error (wasm-call core "random-to-limit") :type 'wasm-runtime-timeout)
    (should-error (wasm-call core "initialized") :type 'wasm-runtime-error)))

(ert-deftest wasm-test-reactor-fills-random-blocks ()
  (wasm-test--with-reactor core
    (should (equal '(0 0 1) (wasm-call core "random-blocks")))))

(ert-deftest wasm-test-reactor-writes-without-a-stream ()
  (wasm-test--with-reactor core
    (should (= 8 (wasm-call core "write")))))

(ert-deftest wasm-test-reactor-rejects-blocking-poll ()
  (wasm-test--with-reactor core
    (should (= 52 (wasm-call core "poll")))))

(ert-deftest wasm-test-reactor-exit-traps ()
  (wasm-test--with-reactor core
    (let ((failure (should-error (wasm-call core "exit") :type 'wasm-runtime-error)))
      (should (string-match-p "proc_exit" (cadr failure))))
    (should (= 1 (wasm-call core "initialized")))))

(ert-deftest wasm-test-reactor-rejects-invalid-loads ()
  (wasm--ensure-module)
  (let ((baseline (wasm--native-live-cores)))
    (dolist (fixture '(("module" . "Unsupported WASI")
                       ("name" . "Unsupported WASI")
                       ("capability" . "Unsupported WASI")
                       ("import-type" . "import signature")
                       ("start" . "start section")
                       ("command" . "_start export")
                       ("missing" . "exported reactor _initialize")
                       ("initializer-type" . "no arguments or results")
                       ("memory-type" . "non-shared 32-bit reactor memory")
                       ("trap" . "unreachable")))
      (ert-info ((car fixture))
        (let* ((file (concat "reactor-invalid/" (car fixture) ".wasm"))
               (failure (should-error (wasm-load-reactor (wasm-test--path file))
                                      :type 'wasm-runtime-error)))
          (should (string-match-p (cdr fixture) (cadr failure)))))
      (should (= baseline (wasm--native-live-cores))))))

(ert-deftest wasm-test-reactor-limits ()
  (wasm--ensure-module)
  (let ((baseline (wasm--native-live-cores)))
    (should-error (wasm-load-reactor (wasm-test--path "reactor-invalid/fuel.wasm"))
                  :type 'wasm-runtime-timeout)
    (let ((wasm-runtime-timeout 0.000001))
      (should-error (wasm-load-reactor (wasm-test--path "reactor.wasm"))
                    :type 'wasm-runtime-timeout))
    (let ((wasm-runtime-memory-pages 0))
      (should-error (wasm-load-reactor (wasm-test--path "reactor.wasm"))
                    :type 'wasm-runtime-error))
    (should (= baseline (wasm--native-live-cores)))))
