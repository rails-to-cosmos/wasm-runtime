;;; check.el --- Verify a reactor built with the standard Go compiler -*- lexical-binding: t; -*-

(require 'ert)
(require 'wasm-runtime)

(defun wasm-test-await (job &optional poll)
  (let ((until (time-add (current-time) 5))
        result)
    (while (and (not (setq result (funcall (or poll #'wasm-poll) job)))
                (time-less-p (current-time) until))
      (sleep-for 0.001))
    result))

(let* ((file (pop command-line-args-left))
       (core (wasm-load-reactor file)))
  (unwind-protect
      (progn
        (should (= 1 (wasm-call core "initialized")))
        (should (= 64 (wasm-call core "count_x" (make-string 64 ?x))))
        (should-error (wasm-call core "count_x" (make-string 65 ?x))
                      :type 'wasm-runtime-error)
        (should (= 2 (wasm-call core "count_x" (unibyte-string ?a ?x 0 ?x ?a))))
        (should (equal '(ok 2)
                       (wasm-test-await
                        (wasm-submit core "count_x" (unibyte-string ?x 0 ?x)))))
        (should (= 1 (wasm-call core "initialized"))))
    (wasm-unload core))
  (let ((pool (wasm-pool-create file 4)))
    (unwind-protect
        (let ((jobs (cl-loop for i below 4
                             collect (wasm-pool-submit pool i "count_x"
                                                       (make-string i ?x)))))
          (should (equal '((ok 0) (ok 1) (ok 2) (ok 3))
                         (mapcar #'wasm-test-await jobs))))
      (wasm-pool-close pool)))
  (let ((map (wasm-pool-map file 2 "count_x"
                           [("x") ("") ("axxx") ("x") ("a") ("xxx") ("xx")])))
    (unwind-protect
        (progn
          (should (equal (cl-loop repeat 7 collect (wasm-test-await map #'wasm-map-poll))
                         '((ok 1) (ok 0) (ok 3) (ok 1) (ok 0) (ok 3) (ok 2))))
          (should (eq (wasm-map-poll map) :done)))
      (wasm-map-cancel map))))
