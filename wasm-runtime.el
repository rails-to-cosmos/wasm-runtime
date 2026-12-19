;;; wasm-runtime.el --- Run WebAssembly in Wasmtime -*- lexical-binding: t -*-

;; Version: 0.11.0.0.20261219.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: languages

;;; Commentary:

;; Load trusted WebAssembly modules through a native Wasmtime backend.
;; See README.org for build requirements and the byte-buffer ABI.

;;; Code:

(require 'cl-lib)
(require 'rx)

(defgroup wasm-runtime nil
  "Run WebAssembly in Wasmtime."
  :group 'lisp)

(defcustom wasm-runtime-timeout 5
  "Time limit in seconds for each load or call."
  :type 'number)

(defcustom wasm-runtime-memory-pages 256
  "Maximum pages in a new store's memory, from 0 to 1024.
A linked instance inherits its provider's store limit."
  :type 'integer)

(define-error 'wasm-runtime-error "WebAssembly runtime error")
(define-error 'wasm-runtime-timeout "WebAssembly runtime timed out"
  'wasm-runtime-error)

(declare-function wasm--native-load "wasm-runtime-native" (file timeout pages imports))
(declare-function wasm--native-load-reactor "wasm-runtime-native" (file timeout pages))
(declare-function wasm--native-call "wasm-runtime-native" (core export timeout bytes &rest args))
(declare-function wasm--native-unload "wasm-runtime-native" (core))

(declare-function wasm--native-submit "wasm-runtime-native" (core export timeout bytes &rest args))
(declare-function wasm--native-pool-create "wasm-runtime-native" (file timeout pages workers))
(declare-function wasm--native-pool-submit "wasm-runtime-native" (pool index export timeout bytes &rest args))
(declare-function wasm--native-pool-reset "wasm-runtime-native" (pool index timeout))
(declare-function wasm--native-pool-close "wasm-runtime-native" (pool))
(declare-function wasm--native-poll "wasm-runtime-native" (job))
(declare-function wasm--native-cancel "wasm-runtime-native" (job))
(declare-function wasm--native-shutdown "wasm-runtime-native" ())

(declare-function wasm--native-abi "wasm-runtime-native" ())

(defconst wasm--runtime-directory
  (file-truename (file-name-directory (or load-file-name buffer-file-name)))
  "Directory containing the Lisp interface.")

(defconst wasm--module-directory
  (let ((native (expand-file-name "native" wasm--runtime-directory)))
    (if (file-directory-p native) native wasm--runtime-directory))
  "Directory containing the Wasmtime dynamic module.")

(defconst wasm--expected-module-abi 3
  "Native module ABI required by this Lisp interface.")

(defvar wasm--loaded-native-directory nil
  "Directory of the native module already loaded into this Emacs.")

(defvar wasm--loaded-native-abi nil
  "ABI of the native module already loaded into this Emacs.")

(defun wasm--platform ()
  "Return the native package platform identifier."
  (let ((cpu (car (split-string system-configuration "-"))))
    (concat (pcase system-type
              ('gnu/linux "linux")
              ('windows-nt "windows")
              (_ (symbol-name system-type)))
            "-"
            (pcase cpu
              ((or "arm64" "aarch64") "arm64")
              ((or "x86_64" "amd64") "x86_64")
              (_ cpu)))))

(defun wasm--manifest-checksum ()
  "Verify the installed package's platform and return its module digest."
  (let ((manifest (expand-file-name "wasm-runtime-native.manifest"
                                   wasm--runtime-directory))
        (package (expand-file-name "wasm-runtime-pkg.el" wasm--runtime-directory)))
    (when (or (file-exists-p manifest) (file-exists-p package))
      (unless (file-readable-p manifest)
        (signal 'wasm-runtime-error
                '("Missing native module integrity manifest. Reinstall wasm-runtime.")))
      (pcase-let ((`(,platform . ,digest)
                   (with-temp-buffer
                     (insert-file-contents manifest)
                     (goto-char (point-min))
                     (unless (looking-at
                              (rx "platform " (group (+ (any "a-z0-9_-"))) "\n"
                                  "sha256 " (group (= 64 (any "0-9a-f"))) "\n" eos))
                       (signal 'wasm-runtime-error
                               '("Invalid native module integrity manifest. Reinstall wasm-runtime.")))
                     (cons (match-string 1) (match-string 2)))))
        (unless (equal platform (wasm--platform))
          (signal 'wasm-runtime-error
                  (list (format "Incompatible native module for %s. Install a package for %s."
                                platform (wasm--platform)))))
        digest))))

(defun wasm--verify-native (module digest)
  "Check MODULE against DIGEST when it came from an installed package."
  (when (and digest
             (not (equal digest
                         (with-temp-buffer
                           (set-buffer-multibyte nil)
                           (insert-file-contents-literally module)
                           (secure-hash 'sha256 (current-buffer))))))
    (signal 'wasm-runtime-error
            '("Native module integrity check failed. Reinstall wasm-runtime."))))

(defun wasm--ensure-module ()
  "Load the native backend from the package or source checkout."
  (unless (and (equal wasm--loaded-native-directory wasm--module-directory)
               (eql wasm--loaded-native-abi wasm--expected-module-abi))
    (when (or wasm--loaded-native-directory (fboundp 'wasm--native-load))
      (signal 'wasm-runtime-error
              '("Restart Emacs to use the upgraded wasm-runtime native module.")))
    (unless (and (fboundp 'module-load) (bound-and-true-p module-file-suffix))
      (signal 'wasm-runtime-error '("This Emacs lacks dynamic module support")))
    (let ((digest (wasm--manifest-checksum))
          (module (expand-file-name (concat "wasm-runtime-native" module-file-suffix)
                                    wasm--module-directory)))
      (unless (file-readable-p module)
        (signal 'wasm-runtime-error
                '("Missing wasm-runtime native module. Reinstall the package or run make native.")))
      (wasm--verify-native module digest)
      (condition-case err
          (module-load module)
        (error (signal 'wasm-runtime-error
                       (list (format "Incompatible wasm-runtime native module. Reinstall the package. %s"
                                     (error-message-string err))))))
      (unless (and (fboundp 'wasm--native-abi)
                   (eql (wasm--native-abi) wasm--expected-module-abi))
        (signal 'wasm-runtime-error
                '("Incompatible wasm-runtime native module ABI. Reinstall the package and restart Emacs.")))
      (setq wasm--loaded-native-directory wasm--module-directory
            wasm--loaded-native-abi wasm--expected-module-abi))))

(defun wasm--timeout ()
  "Return the positive native timeout as a Lisp float."
  (unless (and (numberp wasm-runtime-timeout) (> wasm-runtime-timeout 0)
               (<= wasm-runtime-timeout 2147483647))
    (signal 'wasm-runtime-error '("Expected a positive, finite timeout")))
  (float wasm-runtime-timeout))

(defun wasm--check-memory-limit ()
  "Validate the configured memory limit for a new store."
  (unless (and (integerp wasm-runtime-memory-pages)
               (<= 0 wasm-runtime-memory-pages 1024))
    (signal 'wasm-runtime-error '("Expected a memory limit from 0 to 1024 pages"))))

(defun wasm--local-module-path (file)
  "Return the expanded path to the local module FILE."
  (let ((path (expand-file-name file)))
    (when (or (file-remote-p path) (not (file-regular-p path)))
      (signal 'wasm-runtime-error '("Expected a local WebAssembly file")))
    path))

(defun wasm-load (file &optional imports)
  "Load local WebAssembly FILE and return a stateful instance.
FILE can be a binary module or a .wat text module assembled in memory.
IMPORTS is an alist mapping module name strings to live core handles.
The module can import one named memory export from a supplied core."
  (wasm--check-memory-limit)
  (unless (and (proper-list-p imports)
               (cl-every (lambda (entry) (and (consp entry) (stringp (car entry))))
                         imports))
    (signal 'wasm-runtime-error '("Expected an alist of module names and cores")))
  (let ((path (wasm--local-module-path file))
        (bindings (vconcat (cl-loop for (name . core) in imports
                                    append (list name core)))))
    (wasm--ensure-module)
    (wasm--native-load path (wasm--timeout) wasm-runtime-memory-pages bindings)))

(defun wasm-load-reactor (file)
  "Load and initialize a restricted WASI Preview 1 reactor binary FILE.
Run its _initialize export once under the configured store limits.
The reactor receives empty arguments and environment and no inherited
files, streams or network.  Use `wasm-call' and `wasm-unload' on the
returned instance."
  (wasm--check-memory-limit)
  (let ((path (wasm--local-module-path file)))
    (wasm--ensure-module)
    (unless (fboundp 'wasm--native-load-reactor)
      (signal 'wasm-runtime-error
              '("Native module lacks reactor support. Reinstall the package and restart Emacs.")))
    (wasm--native-load-reactor path (wasm--timeout) wasm-runtime-memory-pages)))

(defmacro wasm--invoke (invoke core export args &rest prefix)
  "Marshal ARGS for native function INVOKE on CORE and EXPORT.
Insert PREFIX arguments between CORE and EXPORT."
  (let ((bytes (make-symbol "bytes"))
        (encoded (make-symbol "encoded")))
    `(progn
       (unless (stringp ,export)
         (signal 'wasm-runtime-error '("Expected an export name string")))
       (let* ((,bytes (and (stringp (car ,args)) (pop ,args)))
              (,encoded
               (when ,bytes
                 (when (multibyte-string-p ,bytes)
                   (signal 'wasm-runtime-error '("Expected a unibyte string")))
                 ;; Dynamic modules copy Lisp strings through a UTF-8 API.
                 (decode-coding-string ,bytes 'iso-latin-1-unix))))
         (wasm--ensure-module)
         (apply ,invoke ,core ,@prefix ,export (wasm--timeout) ,encoded ,args)))))

(defun wasm-call (core export &rest args)
  "Call EXPORT on CORE with ARGS.
Pass signed i32 and i64 values as Lisp integers.  A leading unibyte
string expands to an i32 pointer and length in the module's memory.
Pass f32 and f64 values as unsigned integers holding their IEEE 754 bits.
Use nil for null references and signed i64 integer tokens for externref.
A non-null funcref is an opaque handle restricted to its original core.
Return nil for void, a value for one result, or a list in result order."
  (wasm--invoke #'wasm--native-call core export args))

(defun wasm-submit (core export &rest args)
  "Queue an asynchronous call of EXPORT on CORE and return a job.
Use up to 16 numeric ARGS and an optional leading unibyte string of at
most 1 MiB.  EXPORT can return one numeric value or void.  Numeric
values use the same representation as in `wasm-call'.
A single native worker executes jobs in submission order.  Submission
signals an error when the store is busy or 16 jobs remain outstanding.
The time limit starts at submission.  Use `wasm-poll' to read the result."
  (wasm--check-job-bytes args)
  (wasm--invoke #'wasm--native-submit core export args))

(defun wasm--check-job-bytes (args)
  "Check the size limit of an optional leading buffer in ARGS."
  (when (and (stringp (car args)) (> (length (car args)) (* 1024 1024)))
    (signal 'wasm-runtime-error '("Job byte buffer exceeds 1 MiB"))))

(defun wasm-pool-create (file workers)
  "Load a restricted reactor FILE into a pool of WORKERS.
Each worker owns a fresh instance.  Up to eight pool workers can
exist across all pools.  Creation is synchronous."
  (wasm--check-memory-limit)
  (let ((path (wasm--local-module-path file)))
    (wasm--ensure-module)
    (wasm--native-pool-create path (wasm--timeout)
                              wasm-runtime-memory-pages workers)))

(defun wasm-pool-submit (pool index export &rest args)
  "Submit EXPORT with ARGS to worker INDEX in POOL.
INDEX counts from zero.  Argument and result conventions match
`wasm-submit'.  A busy worker rejects submission.  Choose independent
work for different workers and use `wasm-poll' to read each result."
  (wasm--check-job-bytes args)
  (wasm--invoke #'wasm--native-pool-submit pool export args index))

(defun wasm-pool-reset (pool index)
  "Replace POOL's idle worker instance at INDEX with fresh state.
Reinitialize the reactor from the retained compiled module.  Reset
is synchronous and required after a running job is interrupted."
  (wasm--ensure-module)
  (wasm--native-pool-reset pool index (wasm--timeout)))

(defun wasm-pool-close (pool)
  "Cancel POOL's jobs, join its workers and release their stores.
Repeated calls are safe.  Retained job handles keep their results."
  (wasm--ensure-module)
  (wasm--native-pool-close pool))

(defun wasm-poll (job)
  "Return JOB's result, or nil while it is queued or running.
The terminal result is (ok VALUE), (error MESSAGE), (timeout MESSAGE)
or (cancelled).  Polling a terminal job frees its queue slot and
continues to return the same result."
  (wasm--ensure-module)
  (wasm--native-poll job))

(defun wasm-cancel (job)
  "Request cancellation of JOB and return t if accepted.
Poll for acknowledgement.  If cancellation interrupts execution,
reload the affected cores or reset the pool worker before making more calls."
  (wasm--ensure-module)
  (wasm--native-cancel job))

(cl-defstruct (wasm--map (:constructor wasm--make-map))
  pool export timeout requests length jobs (head 0))

(defun wasm--map-submit (map position slot)
  "Submit MAP's request at POSITION to worker SLOT."
  (let* ((requests (wasm--map-requests map))
         (args (if (vectorp requests) (aref requests position) (car requests)))
         (wasm-runtime-timeout (wasm--map-timeout map)))
    (unless (proper-list-p args)
      (signal 'wasm-runtime-error '("Expected a proper list of job arguments")))
    (aset (wasm--map-jobs map) slot
          (apply #'wasm-pool-submit (wasm--map-pool map) slot
                 (wasm--map-export map) args))
    (when (consp requests)
      (setf (wasm--map-requests map) (cdr requests)))))

(defun wasm-pool-map (file workers export requests)
  "Run EXPORT on REQUESTS in a private reactor pool and return a map.
Each request is a proper list of arguments for `wasm-pool-submit'.
REQUESTS can be a proper list or vector.  Keep it and its arguments
unchanged until the map finishes.  Exports must produce their results
independently of worker identity and previous requests.
Open up to WORKERS fresh instances of FILE, with at most eight
workers.  Empty requests return a finished map without loading FILE.
Pool creation and initial submission are synchronous.  Later
submissions use the timeout configured here.  Use `wasm-map-poll' to
read ordered results and `wasm-map-cancel' to abandon the map."
  (let ((length (if (vectorp requests) (length requests) (proper-list-p requests))))
    (unless length
      (signal 'wasm-runtime-error '("Expected a proper list or vector of requests")))
    (unless (and (integerp workers) (<= 1 workers 8))
      (signal 'wasm-runtime-error '("Expected one to eight workers")))
    (unless (stringp export)
      (signal 'wasm-runtime-error '("Expected an export name string")))
    (if (zerop length)
        (wasm--make-map)
      (let* ((count (min length workers))
             (map (wasm--make-map :export (copy-sequence export)
                                  :timeout (wasm--timeout)
                                  :requests requests :length length
                                  :jobs (make-vector count nil)))
             ready)
        (unwind-protect
            (progn
              ;; Record ownership even when a quit arrives during pool creation.
              (let ((inhibit-quit t))
                (setf (wasm--map-pool map) (wasm-pool-create file count)))
              (dotimes (slot count) (wasm--map-submit map slot slot))
              (setq ready t)
              map)
          (unless ready (wasm-map-cancel map)))))))

(defun wasm-map-poll (map)
  "Read the next result from MAP in input order.
Return nil while the next result is pending or :done when MAP has
finished.  Otherwise return a terminal result in `wasm-poll' format.
After an unsuccessful result, close the pool and discard later work.
A refill submission error is signalled at its input position after
earlier results.  A nonlocal exit closes the pool.
Each consumed success makes room for one more request.  At most one
unread job is retained per worker.  Polling does not wait for a result,
but may submit a job or join workers during cleanup."
  (if (not (wasm--map-pool map))
      :done
    (let (returned)
      (unwind-protect
          (prog1
              (let* ((head (wasm--map-head map))
                     (jobs (wasm--map-jobs map))
                     (slot (% head (length jobs)))
                     (refill (+ head (length jobs)))
                     (job (aref jobs slot))
                     (result (if (consp job) (signal (car job) (cdr job))
                               (wasm-poll job))))
                (when result
                  (aset jobs slot nil)
                  (cl-incf (wasm--map-head map))
                  (cond
                   ((or (not (eq (car result) 'ok))
                        (= (wasm--map-head map) (wasm--map-length map)))
                    (wasm-map-cancel map))
                   ((< refill (wasm--map-length map))
                    (condition-case problem
                        (wasm--map-submit map refill slot)
                      (error
                       ;; Deliver earlier results before raising this error.
                       (aset jobs slot problem)
                       (setf (wasm--map-length map) (1+ refill)
                             (wasm--map-requests map) nil))))))
                result)
            (setq returned t))
        (unless returned (wasm-map-cancel map))))))

(defun wasm-map-cancel (map)
  "Close MAP and discard unread results and pending requests.
After cancellation `wasm-map-poll' returns :done.  This operation
joins all of MAP's workers and is safe to repeat."
  (let ((pool (wasm--map-pool map))
        (inhibit-quit t))
    (when pool
      (wasm-pool-close pool)
      (setf (wasm--map-pool map) nil
            (wasm--map-requests map) nil
            (wasm--map-jobs map) nil)))
  nil)

(defun wasm-shutdown ()
  "Cancel outstanding jobs, close pools and release all queue slots.
Existing job handles keep their terminal results.  A later submission
starts a new worker."
  (when (eql wasm--loaded-native-abi wasm--expected-module-abi)
    (wasm--native-shutdown)))

(add-hook 'kill-emacs-hook #'wasm-shutdown)

(defun wasm-unload (core)
  "Release CORE and cancel its outstanding job.  Repeated calls are safe."
  (wasm--ensure-module)
  (wasm--native-unload core))

(defun wasm--expand-let (operator bindings body)
  "Expand BINDINGS and BODY using OPERATOR, either `let' or `let*'."
  (let* ((cores (make-symbol "cores"))
         (loads (mapcar
                 (lambda (binding)
                   (cl-destructuring-bind (var file &optional imports) binding
                     `(,var (car (push (wasm-load ,file ,imports) ,cores)))))
                 bindings)))
    `(let (,cores)
       (unwind-protect
           (,operator ,loads ,@body)
         (mapc #'wasm-unload ,cores)))))

(defmacro wasm-let (bindings &rest body)
  "Load WebAssembly cores according to BINDINGS and return the value of BODY.
Each binding is (VAR FILE [IMPORTS]).  As in `let', evaluate the
initializers from left to right before binding any variables.
Unload all loaded cores in reverse order on exit, even if a load fails."
  (declare (indent 1) (debug ((&rest (symbolp form &optional form)) body)))
  (wasm--expand-let 'let bindings body))

(defmacro wasm-let* (bindings &rest body)
  "Load WebAssembly cores sequentially and return the value of BODY.
Each entry in BINDINGS is (VAR FILE [IMPORTS]).  As in `let*', later
bindings can refer to earlier ones.  Unload cores in reverse order
on exit, even if a load fails."
  (declare (indent 1) (debug ((&rest (symbolp form &optional form)) body)))
  (wasm--expand-let 'let* bindings body))

(provide 'wasm-runtime)
;;; wasm-runtime.el ends here
