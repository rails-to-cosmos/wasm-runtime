;;; ordered-map.el --- Measure ordered Go results -*- lexical-binding: t; -*-
(require 'wasm-runtime)

(let* ((file (pop command-line-args-left))
       (data (make-string 32768 ?a))
       (requests (make-list 384 (list data 4))))
  (dotimes (i 32768)
    (aset data i (+ ?a (% (+ (* 17 i) (/ i 29)) 26))))
  (dotimes (trial 7)
    (dolist (width (if (zerop (% trial 2)) '(1 4) '(4 1)))
      (garbage-collect)
      (let* ((start (current-time))
             (map (wasm-pool-map file width "run" requests))
             (count 0)
             result)
        (unwind-protect
            (while (not (eq (setq result (wasm-map-poll map)) :done))
              (when result
                (unless (equal result '(ok 606021241))
                  (error "Request %d returned %S" count result))
                (cl-incf count))
              (when (> (float-time (time-since start)) 20)
                (error "Map stalled")))
          (wasm-map-cancel map))
        (unless (= count 384) (error "Received %d results" count))
        (princ (format "%d,%d,%.3f\n" trial width
                       (* 1000 (float-time (time-since start)))))))))
