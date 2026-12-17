;;; replay-guest-test.el --- Check the experimental replay reducer -*- lexical-binding: t; -*-
(require 'ert)
(require 'wasm-replay-guest)

(defvar wasm-replay-guest-test--file)

(defun wasm-replay-guest-test--write (file records &optional tail)
  "Write RECORDS with newline separators to FILE, then append raw TAIL."
  (let ((coding-system-for-write 'utf-8-unix))
    (with-temp-file file
      (dolist (record records)
        (insert (json-serialize record) "\n"))
      (when tail (insert tail)))))

(defun wasm-replay-guest-test--with-graph (sealed open check &optional sealed-tail open-tail)
  "Call CHECK with a graph containing SEALED and OPEN records and optional tails."
  (let* ((directory (make-temp-file "wasm-replay-test-" t))
         (meta (expand-file-name ".org-glance/meta" directory))
         (segment "seg-0000000001.jsonl"))
    (unwind-protect
        (progn
          (make-directory meta t)
          (wasm-replay-guest-test--write
           (expand-file-name "MANIFEST" meta)
           (list (list :version 2 :segments (if (or sealed sealed-tail) (vector segment) []))))
          (when (or sealed sealed-tail)
            (wasm-replay-guest-test--write (expand-file-name segment meta) sealed sealed-tail))
          (wasm-replay-guest-test--write (expand-file-name "headlines.jsonl" meta) open open-tail)
          (funcall check (make-org-glance-graph :directory directory)))
      (delete-directory directory t))))

(ert-deftest wasm-replay-guest-empty ()
  (wasm-replay-guest-test--with-graph
   nil nil
   (lambda (graph)
     (should (equal (wasm-replay-guest-cold graph wasm-replay-guest-test--file 64)
                    '(:records nil :total 0 :max-seq 0))))))

(defun wasm-replay-guest-test--check-batches (graph expected)
  "Compare replay of GRAPH against EXPECTED at each supported test batch size."
  (wasm-let ((core wasm-replay-guest-test--file))
    (dolist (batch '(1 64 1024))
      (should (equal expected (wasm-replay-guest-state graph core batch))))))

(ert-deftest wasm-replay-guest-order-and-overwritten-max ()
  (let ((sealed '((:id "A" :seq 99) (:id "B" :seq 3)))
        (open '((:id "A" :tombstone t :seq 12) (:id "C" :seq 4)
                (:id "B" :tombstone t :seq 2) (:id "A" :title "re-added"))))
    (wasm-replay-guest-test--with-graph
     sealed open
     (lambda (graph)
       (let ((expected (list :records (mapcar (lambda (position) (nth position open)) '(3 2 1))
                             :total 6 :max-seq 99)))
         (should (equal expected (org-glance-graph--read-state graph)))
         (wasm-replay-guest-test--check-batches graph expected))))))

(ert-deftest wasm-replay-guest-segment-batch-and-page-boundaries ()
  (let ((records (cl-loop for i from 0 to 1024
                          collect (list :id (format "éλ\0%d" (% i 65)) :seq (- 1024 i)))))
    (wasm-replay-guest-test--with-graph
     (seq-take records 63) (nthcdr 63 records)
     (lambda (graph)
       (wasm-replay-guest-test--check-batches graph (org-glance-graph--read-state graph))))))

(ert-deftest wasm-replay-guest-torn-open-tail ()
  (wasm-replay-guest-test--with-graph
   '((:id "A")) '((:id "B"))
   (lambda (graph)
     (should (equal (org-glance-graph--read-state graph)
                    (wasm-replay-guest-cold graph wasm-replay-guest-test--file 1))))
   nil "{"))

(defun wasm-replay-guest-test--should-release (replay error-type)
  "Assert REPLAY signals ERROR-TYPE and releases its guest instance."
  (let ((load (symbol-function 'wasm-load))
        (core nil))
    (cl-letf (((symbol-function 'wasm-load)
               (lambda (&rest args) (setq core (apply load args)))))
      (should-error (funcall replay) :type error-type))
    (should core)
    (should-error (wasm-call core "replay_page" 0) :type 'wasm-runtime-error)))

(ert-deftest wasm-replay-guest-malformed-records-error-and-release ()
  (dolist (tails '(("{" nil) (nil "{\n") (nil "{\n{\"id\":\"after\"}\n")))
    (wasm-replay-guest-test--with-graph
     '((:id "A")) '((:id "B"))
     (lambda (graph)
       (wasm-replay-guest-test--should-release
        (lambda () (wasm-replay-guest-cold graph wasm-replay-guest-test--file 1))
        'json-error))
     (car tails) (cadr tails))))

(ert-deftest wasm-replay-guest-reject-bad-results ()
  (wasm-replay-guest-test--with-graph
   '((:id "A")) '((:id "A") (:id "B") (:id "C"))
   (lambda (graph)
     (let ((call (symbol-function 'wasm-call)))
       (dolist (fault '((2 (1 2 -1) 13) (3 (1 2 0) 13) (3 (1 2 4) 13)
                        (3 (-1 2 3) 13) (3 (1 2 3) 12) (3 (1 2 3 0) 12)))
         (pcase-let ((`(,count ,positions ,padding) fault))
           (cl-letf (((symbol-function 'wasm-call)
                      (lambda (core export &rest args)
                        (pcase export
                          ("replay_finish" (apply call core export args) count)
                          ("replay_page" (append positions (make-list padding -1)))
                          (_ (apply call core export args))))))
             (should-error (wasm-replay-guest-cold graph wasm-replay-guest-test--file 2)
                           :type 'wasm-replay-guest-invalid))))))))

(ert-deftest wasm-replay-guest-trap-releases-buffer-and-instance ()
  (wasm-let ((core wasm-replay-guest-test--file))
    (should-error (wasm-call core "replay_batch" (unibyte-string 2 ?x) 0)
                  :type 'wasm-runtime-error)
    (wasm-call core "replay_reset")
    (wasm-call core "replay_batch" (unibyte-string 1 ?x) 0)
    (should (= 1 (wasm-call core "replay_finish" 1))))
  (wasm-replay-guest-test--with-graph
   nil '((:id "A"))
   (lambda (graph)
     (let ((call (symbol-function 'wasm-call)))
       (cl-letf (((symbol-function 'wasm-call)
                  (lambda (handle export &rest args)
                    (if (equal export "replay_batch")
                        (funcall call handle export (unibyte-string 2 ?x) 0)
                      (apply call handle export args)))))
         (wasm-replay-guest-test--should-release
          (lambda () (wasm-replay-guest-cold graph wasm-replay-guest-test--file 1))
          'wasm-runtime-error))))))

(defun wasm-replay-guest-test-run ()
  "Run the focused guest ERT cases against the binary argument."
  (let ((wasm-replay-guest-test--file (pop command-line-args-left)))
    (ert-run-tests-batch-and-exit "^wasm-replay-guest-")))

(defun wasm-replay-guest-test-fixture ()
  "Compare the benchmark fixture with Lisp outside performance sampling."
  (pcase-let* ((`(,file ,directory) command-line-args-left)
               (graph (make-org-glance-graph :directory directory))
               (expected (org-glance-graph--read-state graph)))
    (setq command-line-args-left nil)
    (wasm-let ((core file))
      (dotimes (_ 2)
        (unless (equal expected (wasm-replay-guest-state graph core 1024))
          (error "Guest replay differs from Lisp for %s" directory))))
    (message "Replay parity passed for %s" (file-name-nondirectory directory))))
