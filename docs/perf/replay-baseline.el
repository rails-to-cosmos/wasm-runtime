;;; replay-baseline.el --- Measure a synthetic Org Glance WAL scan -*- lexical-binding: t; -*-
(require 'org-glance-graph)

(declare-function wasm-replay-guest-cold "replay-guest" (graph file batch-size))
(declare-function wasm-replay-guest-warm "replay-guest" (graph warm-graph file batch-size measure))

(defun wasm-replay-baseline--decode-count (graph)
  "Return the number of records decoded from GRAPH."
  (let ((count 0))
    (org-glance-graph--scan-forward graph (lambda (_record) (cl-incf count)))
    count))

(defun wasm-replay-baseline--sample (scan)
  "Measure SCAN after an initial collection and return elapsed time and state."
  (garbage-collect)
  (let* ((start (current-time))
         (state (funcall scan))
         (elapsed (* 1000 (float-time (time-subtract (current-time) start)))))
    (cons elapsed state)))

(defun wasm-replay-baseline-run ()
  "Scan the fixture once, verify the result and print elapsed milliseconds."
  (pcase-let* ((`(,directory ,mode ,size ,cardinality . ,guest) command-line-args-left)
               (total (string-to-number size))
               (distinct (string-to-number cardinality))
               (graph (make-org-glance-graph :directory directory))
               (file (car guest)))
    (setq command-line-args-left nil)
    (pcase-let ((`(,elapsed . ,state)
                 (pcase mode
                   ("full"
                    (wasm-replay-baseline--sample
                     (lambda () (org-glance-graph--read-state graph))))
                   ("decode"
                    (wasm-replay-baseline--sample
                     (lambda () (wasm-replay-baseline--decode-count graph))))
                   ("cold"
                    (wasm-replay-baseline--sample
                     (lambda () (wasm-replay-guest-cold graph file 1024))))
                   ("reused"
                    (wasm-replay-guest-warm
                     graph (make-org-glance-graph :directory (cadr guest))
                     file 1024 #'wasm-replay-baseline--sample))
                   (_ (error "Unknown replay mode %s" mode)))))
      (if (string= mode "decode")
          (unless (= total state)
            (error "Unexpected decode count"))
        (unless (and (= total (plist-get state :total))
                     (= total (plist-get state :max-seq))
                     (= distinct (length (plist-get state :records))))
          (error "Unexpected replay state")))
      (princ (format "%.6f\n" elapsed)))))
