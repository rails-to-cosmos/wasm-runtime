;;; poll.el --- Poll asynchronous results in tests -*- lexical-binding: t; -*-

(require 'ert)

(declare-function wasm-poll "wasm-runtime" (job))

(defun wasm-test--await-job (job &optional poll deadline)
  "Poll JOB until it returns a result or DEADLINE passes.
POLL defaults to `wasm-poll'.  DEADLINE defaults to five seconds
from now.  Assert that polling produced a result before returning."
  (let ((until (or deadline (time-add (current-time) 5)))
        result)
    (while (and (not (setq result (funcall (or poll #'wasm-poll) job)))
                (time-less-p (current-time) until))
      (sleep-for 0.001))
    (should result)
    result))

(provide 'wasm-test-poll)

;;; poll.el ends here
