;;; extended.el --- Measure extended native calls -*- lexical-binding: t; -*-
(require 'wasm-runtime)

(defun wasm-bench--time (repetitions function expected)
  "Check FUNCTION against EXPECTED and print mean microseconds per call."
  (garbage-collect)
  (let ((start (float-time)))
    (dotimes (_ repetitions)
      (unless (equal (funcall function) expected)
        (error "Unexpected result for %S" expected)))
    (princ (format ",%.3f" (* (/ 1e6 repetitions) (- (float-time) start))))))

(defun wasm-bench--import ()
  "Grow and import memory, then read the result after unloading its owners."
  (with-wasm-core (a "test/spec/memory_grow.5.wasm")
    (unless (= 1 (wasm-call a "grow")) (error "First growth failed"))
    (with-wasm-core (b "test/spec/memory_grow.6.wasm" (list (cons "grown-memory" a)))
      (wasm-unload a)
      (unless (= 2 (wasm-call b "grow")) (error "Second growth failed"))
      (with-wasm-core (c "test/spec/memory_grow.7.wasm"
                         (list (cons "grown-imported-memory" b)))
        (wasm-unload b)
        (wasm-call c "size")))))

(with-wasm-core (select "test/spec/select.0.wasm")
  (with-wasm-core (call "test/spec/call.0.wasm")
    (dotimes (trial 7)
      (princ trial)
      (wasm-bench--time 5000 (lambda () (wasm-call call "type-i32-i64")) '(306 356))
      (wasm-bench--time 5000 (lambda () (wasm-call select "select-f64" #x8000000000000000 0 1))
                        #x8000000000000000)
      (wasm-bench--time 5000 (lambda () (wasm-call select "select-externref" 1 2 0)) 2)
      (wasm-bench--time 30 #'wasm-bench--import 3)
      (terpri))))
