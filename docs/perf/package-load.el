;;; package-load.el --- Measure first use in a fresh Emacs -*- lexical-binding: t; -*-
(require 'wasm-runtime)
(garbage-collect)
(let ((start (float-time)))
  (with-wasm-core (core "test/spec/i32.0.wasm")
    (unless (= 42 (wasm-call core "add" 20 22))
      (error "Packaged module failed addition")))
  (princ (format "%.3f\n" (* 1e3 (- (float-time) start)))))
