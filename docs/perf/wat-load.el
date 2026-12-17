;;; wat-load.el --- Measure load, call and unload -*- lexical-binding: t; -*-
(require 'wasm-runtime)

(let ((file (pop command-line-args-left)))
  (dotimes (trial 7)
    (garbage-collect)
    (let ((start (float-time)))
      (dotimes (_ 50)
        (wasm-let ((core file))
          (wasm-call core "add" 42)
          (unless (= 42 (wasm-call core "get"))
            (error "Expected a new counter"))))
      (princ (format "%d,%.3f\n" trial (* 20000 (- (float-time) start)))))))
