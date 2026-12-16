;;; bindings.el --- Measure two independent cores -*- lexical-binding: t; -*-
(require 'wasm-runtime)

(defmacro wasm-bench--pair (file &rest body)
  "Use the binding syntax supported by the runtime under test."
  (declare (indent 1))
  (if (macrop 'wasm-let)
      `(wasm-let ((left ,file) (right ,file)) ,@body)
    `(with-wasm-core (left ,file)
       (with-wasm-core (right ,file) ,@body))))

(dotimes (trial 7)
  (garbage-collect)
  (let ((start (float-time)))
    (dotimes (_ 50)
      (wasm-bench--pair "test/spec/i32.0.wasm"
        (unless (= 42 (wasm-call left "add" 20 22) (wasm-call right "add" 40 2))
          (error "Pair failed"))))
    (princ (format "%.3f\n" (* 20000 (- (float-time) start))))))
