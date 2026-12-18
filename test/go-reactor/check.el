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
        (should (= 1 (wasm-call core "initialized"))))
    (wasm-unload core)))
