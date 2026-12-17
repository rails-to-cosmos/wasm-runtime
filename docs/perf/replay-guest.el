;;; replay-guest.el --- Experimental bounded Org Glance WAL reducer -*- lexical-binding: t; -*-
(require 'org-glance-graph)
(require 'wasm-runtime)

(defconst wasm-replay-guest--max-records 8192)
(defconst wasm-replay-guest--max-batch 1024)
(defconst wasm-replay-guest--max-id-bytes 255)
(defconst wasm-replay-guest--page-size 16)

(define-error 'wasm-replay-guest-invalid "Invalid replay guest data")

(defun wasm-replay-guest--results (core retained total ids)
  "Validate CORE's positions within TOTAL, consuming IDS during reconstruction."
  (let ((distinct (wasm-call core "replay_finish" total))
        (records nil))
    (unless (eql distinct (hash-table-count ids))
      (signal 'wasm-replay-guest-invalid '("Invalid result count")))
    (cl-loop for offset from 0 below distinct by wasm-replay-guest--page-size
             for page = (wasm-call core "replay_page" offset)
             do (unless (eql (proper-list-p page) wasm-replay-guest--page-size)
                  (signal 'wasm-replay-guest-invalid '("Invalid result page length")))
             (cl-loop for position in page
                      for ordinal from offset
                      do (if (>= ordinal distinct)
                             (unless (eql position -1)
                               (signal 'wasm-replay-guest-invalid '("Invalid padding")))
                           (unless (and (integerp position) (<= 0 position) (< position total))
                             (signal 'wasm-replay-guest-invalid '("Invalid record position")))
                           (let* ((record (aref retained position))
                                  (id (plist-get record :id)))
                             (unless (gethash id ids)
                               (signal 'wasm-replay-guest-invalid '("Duplicate result ID")))
                             (remhash id ids)
                             (push record records)))))
    (nreverse records)))

(defun wasm-replay-guest-state (graph core batch-size)
  "Replay GRAPH through loaded CORE, transferring at most BATCH-SIZE IDs at once."
  (unless (and (integerp batch-size) (<= 1 batch-size wasm-replay-guest--max-batch))
    (signal 'wasm-replay-guest-invalid '("Invalid batch size")))
  (wasm-call core "replay_reset")
  (let ((retained (make-vector wasm-replay-guest--max-records nil))
        (ids (make-hash-table :test 'equal))
        (chunk nil)
        (base 0)
        (total 0)
        (max-seq 0))
    (cl-labels ((flush ()
                  (wasm-call core "replay_batch" (apply #'concat (nreverse chunk)) base)
                  (setq chunk nil
                        base total)))
      (org-glance-graph--scan-forward
       graph
       (lambda (record)
         (let* ((id (plist-get record :id))
                (bytes (and (stringp id) (encode-coding-string id 'utf-8-unix))))
           (unless (and bytes (<= (length bytes) wasm-replay-guest--max-id-bytes)
                        (< total wasm-replay-guest--max-records))
             (signal 'wasm-replay-guest-invalid '("Record exceeds guest limits")))
           (push (unibyte-string (length bytes)) chunk)
           (push bytes chunk)
           (puthash id t ids)
           (aset retained total record)
           (cl-incf total)
           (when-let* ((seq (plist-get record :seq)))
             (setq max-seq (max max-seq seq)))
           (when (= (- total base) batch-size)
             (flush)))))
      (when chunk
        (flush)))
    (list :records (wasm-replay-guest--results core retained total ids)
          :total total
          :max-seq max-seq)))

(defun wasm-replay-guest-cold (graph file batch-size)
  "Replay GRAPH with a fresh guest from FILE and unload it."
  (wasm-let ((core file))
    (wasm-replay-guest-state graph core batch-size)))

(defun wasm-replay-guest-warm (graph warm-graph file batch-size measure)
  "Replay WARM-GRAPH before calling MEASURE with a replay of GRAPH."
  (wasm-let ((core file))
    (wasm-replay-guest-state warm-graph core batch-size)
    (funcall measure (lambda () (wasm-replay-guest-state graph core batch-size)))))

(provide 'wasm-replay-guest)
