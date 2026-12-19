;;; check.el --- Verify a reactor built with the standard Go compiler -*- lexical-binding: t; -*-

(require 'ert)
(require 'wasm-runtime)

(let ((core (wasm-load-reactor (pop command-line-args-left))))
  (unwind-protect
      (progn
        (should (= 1 (wasm-call core "initialized")))
        (should (= 64 (wasm-call core "count_x" (make-string 64 ?x))))
        (should-error (wasm-call core "count_x" (make-string 65 ?x))
                      :type 'wasm-runtime-error)
        (should (= 2 (wasm-call core "count_x" (unibyte-string ?a ?x 0 ?x ?a))))
        (let ((job (wasm-submit core "count_x" (unibyte-string ?x 0 ?x)))
              (until (time-add (current-time) 5))
              result)
          (while (and (not (setq result (wasm-poll job)))
                      (time-less-p (current-time) until))
            (sleep-for 0.001))
          (should (equal '(ok 2) result)))
        (should (= 1 (wasm-call core "initialized"))))
    (wasm-unload core)))
