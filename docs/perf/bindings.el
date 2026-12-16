;;; bindings.el --- Measure two independent cores -*- lexical-binding: t; -*-
(require 'wasm-runtime)

(dotimes (trial 7)
  (garbage-collect)
  (let ((start (float-time)))
    (dotimes (_ 50)
      (wasm-let ((left "test/spec/i32.0.wasm")
                 (right "test/spec/i32.0.wasm"))
        (unless (= 42 (wasm-call left "add" 20 22) (wasm-call right "add" 40 2))
          (error "Pair failed"))))
    (princ (format "%.3f\n" (* 20000 (- (float-time) start))))))
