;;; wasm-runtime.el --- Interpret WebAssembly core modules -*- lexical-binding: t -*-

;; Version: 0.1.0.0.20261216.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: languages

;;; Commentary:

;; Run trusted integer modules in pure Emacs Lisp.
;; See README.org for the supported instructions and byte-buffer ABI.

;;; Code:

(require 'cl-lib)
(require 'seq)

(defgroup wasm-runtime nil
  "Interpret WebAssembly core modules."
  :group 'lisp)

(defcustom wasm-runtime-timeout 5
  "Time limit in seconds for each load or call."
  :type 'number)

(define-error 'wasm-runtime-error "WebAssembly runtime error")
(define-error 'wasm-runtime-timeout "WebAssembly runtime timed out"
  'wasm-runtime-error)

(defconst wasm--module-limit (* 16 1024 1024))
(defconst wasm--page-size 65536)
(defconst wasm--memory-pages 256)
(defconst wasm--max-depth 64)
(defconst wasm--instruction-limit 10000000)

(cl-defstruct wasm--reader bytes (pos 0) end)
(cl-defstruct wasm--function type locals code)
(cl-defstruct wasm--global mutable value)
(cl-defstruct wasm--core functions globals memory exports loaded)
(cl-defstruct wasm--frame stack locals)

(defvar wasm--deadline)
(defvar wasm--fuel)
(defvar wasm--depth)

(defun wasm--fail (format-string &rest args)
  (signal 'wasm-runtime-error (list (apply #'format format-string args))))

(defmacro wasm--with-budget (&rest body)
  (declare (indent 0) (debug t))
  `(progn
     (unless (and (numberp wasm-runtime-timeout) (> wasm-runtime-timeout 0))
       (wasm--fail "Timeout must be positive"))
     (let ((wasm--deadline (+ (float-time) wasm-runtime-timeout))
           (wasm--fuel wasm--instruction-limit)
           (wasm--depth 0))
       (prog1 (progn ,@body)
         (wasm--check-deadline)))))

(defun wasm--check-deadline ()
  (when (>= (float-time) wasm--deadline)
    (signal 'wasm-runtime-timeout (list "WebAssembly deadline expired"))))

(defun wasm--tick ()
  ;; Check the clock every 256 steps.
  (cl-decf wasm--fuel)
  (when (<= wasm--fuel 0)
    (signal 'wasm-runtime-timeout (list "WebAssembly execution budget exhausted")))
  (when (zerop (logand wasm--fuel 255))
    (wasm--check-deadline)))

(defun wasm--byte (reader)
  (let ((position (wasm--reader-pos reader)))
    (when (>= position (wasm--reader-end reader))
      (wasm--fail "Unexpected end of WebAssembly binary"))
    (cl-incf (wasm--reader-pos reader))
    (aref (wasm--reader-bytes reader) position)))

(defun wasm--slice (reader size)
  (let* ((position (wasm--reader-pos reader))
         (end (+ position size)))
    (when (> end (wasm--reader-end reader))
      (wasm--fail "WebAssembly section exceeds the available bytes"))
    (setf (wasm--reader-pos reader) end)
    (make-wasm--reader :bytes (wasm--reader-bytes reader) :pos position :end end)))

(defun wasm--bytes (reader size)
  (let ((slice (wasm--slice reader size)))
    (substring (wasm--reader-bytes slice) (wasm--reader-pos slice)
               (wasm--reader-end slice))))

(defun wasm--end-p (reader)
  (= (wasm--reader-pos reader) (wasm--reader-end reader)))

(defun wasm--require-end (reader)
  (unless (wasm--end-p reader)
    (wasm--fail "Unexpected trailing bytes in WebAssembly section")))

(defun wasm--leb (reader bits &optional signed)
  (let ((value 0)
        (shift 0)
        byte)
    (while (progn
             (when (>= shift bits)
               (wasm--fail "WebAssembly integer exceeds %d bits" bits))
             (setq byte (wasm--byte reader)
                   value (logior value (ash (logand byte 127) shift))
                   shift (+ shift 7))
             (>= byte 128)))
    (when (and signed (>= byte 64))
      (setq value (- value (ash 1 shift))))
    (let ((limit (ash 1 (if signed (1- bits) bits))))
      (unless (and (< value limit) (>= value (if signed (- limit) 0)))
        (wasm--fail "WebAssembly integer exceeds %d bits" bits)))
    value))

(defun wasm--u32 (reader)
  (wasm--leb reader 32))

(defun wasm--name (reader)
  (decode-coding-string (wasm--bytes reader (wasm--u32 reader)) 'utf-8-unix))

(defun wasm--entries (reader read-one)
  (let ((count (wasm--u32 reader)))
    (when (> count (- (wasm--reader-end reader) (wasm--reader-pos reader)))
      (wasm--fail "Truncated WebAssembly vector"))
    (let ((entries (make-vector count nil)))
      (dotimes (index count)
        (wasm--tick)
        (aset entries index (funcall read-one reader)))
      entries)))

(defun wasm--value-type (reader)
  (pcase (wasm--byte reader)
    (#x7f 32)
    (#x7e 64)
    (type (wasm--fail "Unsupported value type 0x%02x" type))))

(defun wasm--read-type (reader)
  (unless (= (wasm--byte reader) #x60)
    (wasm--fail "Expected a function type"))
  (let ((params (wasm--entries reader #'wasm--value-type))
        (results (wasm--entries reader #'wasm--value-type)))
    (when (> (length results) 1)
      (wasm--fail "Multiple function results are unsupported"))
    (cons params (and (> (length results) 0) (aref results 0)))))

(defun wasm--read-memory (reader)
  (let* ((flags (wasm--byte reader))
         (minimum (wasm--u32 reader))
         (maximum (pcase flags
                    (0 nil)
                    (1 (wasm--u32 reader))
                    (_ (wasm--fail "Only unshared 32-bit memory is supported")))))
    (unless (and (<= minimum wasm--memory-pages)
                 (or (not maximum) (<= minimum maximum 65536)))
      (wasm--fail "Invalid or unsupported memory limits"))
    (make-string (* minimum wasm--page-size) 0)))

(defun wasm--constant (reader bits)
  (unless (= (wasm--byte reader) (if (= bits 32) #x41 #x42))
    (wasm--fail "Expected an i%d constant expression" bits))
  (prog1 (wasm--leb reader bits t)
    (unless (= (wasm--byte reader) #x0b)
      (wasm--fail "Expected the end of a constant expression"))))

(defun wasm--read-global (reader)
  (let ((type (wasm--value-type reader))
        (mutability (wasm--byte reader)))
    (unless (memq mutability '(0 1))
      (wasm--fail "Invalid global mutability"))
    (make-wasm--global :mutable (= mutability 1)
                       :value (wasm--constant reader type))))

(defun wasm--instructions (reader depth &optional allow-else)
  "Read one instruction sequence and return its terminator and instructions."
  (when (> depth wasm--max-depth)
    (wasm--fail "WebAssembly structure is nested too deeply"))
  (let (code)
    (catch 'wasm--end
      (while t
        (wasm--tick)
        (let ((opcode (wasm--byte reader)))
          (push
           (pcase opcode
             ((or #x0b #x05)
              (when (and (= opcode #x05) (not allow-else))
                (wasm--fail "Unexpected else instruction"))
              (throw 'wasm--end (cons opcode (nreverse code))))
             ((or #x02 #x03 #x04)
              (unless (= (wasm--byte reader) #x40)
                (wasm--fail "Only block types without parameters or results are supported"))
              (let* ((first (wasm--instructions reader (1+ depth) (= opcode #x04)))
                     (second (when (= (car first) #x05)
                               (cdr (wasm--instructions reader (1+ depth))))))
                (list opcode (cdr first) second)))
             ((or #x0c #x0d #x10 #x20 #x21 #x22 #x23 #x24)
              (list opcode (wasm--u32 reader)))
             ((or #x28 #x2d #x36 #x3a)
              (let ((alignment (wasm--u32 reader))
                    (offset (wasm--u32 reader)))
                (unless (<= alignment (if (memq opcode '(#x28 #x36)) 2 0))
                  (wasm--fail "Invalid memory instruction alignment"))
                (list opcode offset)))
             (#x3f
              (unless (zerop (wasm--byte reader))
                (wasm--fail "Only memory index zero is supported"))
              (list opcode))
             (#x41 (list opcode (wasm--leb reader 32 t)))
             (#x42 (list opcode (wasm--leb reader 64 t)))
             ((guard (or (memq opcode '(#x00 #x01 #x0f #x1a #x1b))
                         (<= #x45 opcode #x5a)
                         (<= #x67 opcode #x8a)
                         (memq opcode '(#xa7 #xac #xad))
                         (<= #xc0 opcode #xc4)))
              (list opcode))
             (_ (wasm--fail "Unsupported WebAssembly opcode 0x%02x" opcode)))
           code))))))

(defun wasm--read-code (reader)
  (let* ((body (wasm--slice reader (wasm--u32 reader)))
         (groups (wasm--entries body
                                (lambda (r)
                                  (let ((count (wasm--u32 r)))
                                    (wasm--value-type r)
                                    count))))
         (locals (cl-reduce #'+ groups :initial-value 0)))
    (when (> locals 65536)
      (wasm--fail "Too many WebAssembly locals"))
    (prog1 (make-wasm--function :locals locals
                               :code (cdr (wasm--instructions body 0)))
      (wasm--require-end body))))

(defun wasm--read-export (reader)
  (let ((name (wasm--name reader))
        (kind (wasm--byte reader))
        (index (wasm--u32 reader)))
    (unless (memq kind '(0 2 3))
      (wasm--fail "Unsupported export kind %d" kind))
    (list name kind index)))

(defun wasm--read-data (reader memory)
  (pcase (wasm--u32 reader)
    (0 nil)
    (2 (unless (zerop (wasm--u32 reader))
         (wasm--fail "Only memory index zero is supported")))
    (_ (wasm--fail "Only active data segments are supported")))
  (let* ((offset (wasm--unsigned (wasm--constant reader 32) 32))
         (size (wasm--u32 reader)))
    (unless (and memory (<= (+ offset size) (length memory)))
      (wasm--fail "Data segment is outside linear memory"))
    (store-substring memory offset (wasm--bytes reader size))))

(defun wasm--index (items index kind)
  (unless (< index (length items))
    (wasm--fail "Unknown %s index %d" kind index))
  (aref items index))

(defun wasm--parse (bytes)
  (let* ((reader (make-wasm--reader :bytes bytes :end (length bytes)))
         (core (make-wasm--core :exports (make-hash-table :test 'equal)))
         (last-section 0)
         types declarations)
    (unless (equal (wasm--bytes reader 8) (unibyte-string 0 97 115 109 1 0 0 0))
      (wasm--fail "Expected a WebAssembly core binary, version 1"))
    (while (not (wasm--end-p reader))
      (wasm--tick)
      (let* ((id (wasm--byte reader))
             (section (wasm--slice reader (wasm--u32 reader))))
        (unless (= id 0)
          (when (<= id last-section)
            (wasm--fail "Duplicate or out-of-order WebAssembly section %d" id))
          (setq last-section id)
          (pcase id
            (1 (setq types (wasm--entries section #'wasm--read-type)))
            (2 (unless (zerop (wasm--u32 section))
                 (wasm--fail "WebAssembly imports are unsupported")))
            (3 (setq declarations (wasm--entries section #'wasm--u32)))
            (4 (let ((count (wasm--u32 section)))
                 (cond
                  ((zerop count))
                  ((and (= count 1) (= (wasm--byte section) #x70))
                   ;; Allow one unused funcref table.
                   (let* ((flags (wasm--byte section))
                          (minimum (wasm--u32 section)))
                     (unless (or (= flags 0)
                                 (and (= flags 1) (<= minimum (wasm--u32 section))))
                       (wasm--fail "Invalid table limits"))))
                  (t (wasm--fail "Expected at most one funcref table")))))
            (5 (pcase (wasm--u32 section)
                 (0 nil)
                 (1 (setf (wasm--core-memory core) (wasm--read-memory section)))
                 (_ (wasm--fail "Multiple memories are unsupported"))))
            (6 (setf (wasm--core-globals core) (wasm--entries section #'wasm--read-global)))
            (7 (seq-doseq (export (wasm--entries section #'wasm--read-export))
                 (pcase-let ((`(,name ,kind ,index) export))
                   (when (gethash name (wasm--core-exports core))
                     (wasm--fail "Duplicate export %S" name))
                   (pcase kind
                     (0 (wasm--index declarations index "function"))
                     (2 (unless (and (zerop index) (wasm--core-memory core))
                          (wasm--fail "Unknown memory index %d" index)))
                     (3 (wasm--index (wasm--core-globals core) index "global")))
                   (puthash name (cons kind index) (wasm--core-exports core)))))
            (10 (setf (wasm--core-functions core) (wasm--entries section #'wasm--read-code)))
            (11 (let ((count (wasm--u32 section)))
                  (dotimes (_ count)
                    (wasm--tick)
                    (wasm--read-data section (wasm--core-memory core)))))
            (_ (wasm--fail "Unsupported WebAssembly section %d" id)))
          (wasm--require-end section))))
    (let ((functions (wasm--core-functions core)))
      (unless (= (length declarations) (length functions))
        (wasm--fail "Function and code section lengths differ"))
      (dotimes (index (length functions))
        (wasm--tick)
        (setf (wasm--function-type (aref functions index))
              (wasm--index types (aref declarations index) "type"))))
    (setf (wasm--core-loaded core) t)
    core))

(defun wasm--unsigned (value bits)
  (logand value (1- (ash 1 bits))))

(defun wasm--signed (value bits)
  (let ((low (wasm--unsigned value bits)))
    (if (>= low (ash 1 (1- bits))) (- low (ash 1 bits)) low)))

(defun wasm--pop (frame)
  (unless (wasm--frame-stack frame)
    (wasm--fail "WebAssembly operand stack underflow"))
  (pop (wasm--frame-stack frame)))

(defun wasm--bit-count (value bits leading)
  (let ((count 0))
    (while (and (< count bits)
                (zerop (logand value (ash 1 (if leading (- bits count 1) count)))))
      (cl-incf count))
    count))

(defun wasm--divide (left right bits opcode)
  (when (= right 0)
    (wasm--fail "Integer divide by zero"))
  (pcase opcode
    (#x6d (when (and (= left (- (ash 1 (1- bits)))) (= right -1))
            (wasm--fail "Integer division overflow"))
          (/ left right))
    (#x6e (/ (wasm--unsigned left bits) (wasm--unsigned right bits)))
    (#x6f (% left right))
    (#x70 (% (wasm--unsigned left bits) (wasm--unsigned right bits)))))

(defun wasm--compare (opcode bits frame)
  ;; Map i64 comparisons to their i32 opcodes.
  (when (= bits 64)
    (cl-decf opcode #x0b))
  (let ((right (wasm--pop frame)))
    (if (= opcode #x45)
        (if (zerop right) 1 0)
      (let ((left (wasm--pop frame)))
        (when (memq opcode '(#x49 #x4b #x4d #x4f))
          (setq left (wasm--unsigned left bits)
                right (wasm--unsigned right bits)))
        (if (pcase opcode
              (#x46 (= left right))
              (#x47 (/= left right))
              ((or #x48 #x49) (< left right))
              ((or #x4a #x4b) (> left right))
              ((or #x4c #x4d) (<= left right))
              ((or #x4e #x4f) (>= left right)))
            1 0)))))

(defun wasm--arithmetic (opcode bits frame)
  ;; Map i64 arithmetic to its i32 opcodes.
  (when (= bits 64)
    (cl-decf opcode #x12))
  (let ((right (wasm--pop frame)))
    (if (< opcode #x6a)
        (pcase opcode
          (#x67 (wasm--bit-count right bits t))
          (#x68 (wasm--bit-count right bits nil))
          (#x69 (logcount (wasm--unsigned right bits))))
      (let ((left (wasm--pop frame))
            (shift (logand right (1- bits))))
        (wasm--signed
         (pcase opcode
           (#x6a (+ left right))
           (#x6b (- left right))
           (#x6c (* left right))
           ((or #x6d #x6e #x6f #x70) (wasm--divide left right bits opcode))
           (#x71 (logand left right))
           (#x72 (logior left right))
           (#x73 (logxor left right))
           (#x74 (ash left shift))
           (#x75 (ash left (- shift)))
           (#x76 (ash (wasm--unsigned left bits) (- shift)))
           ((or #x77 #x78)
            (when (= opcode #x78)
              (setq shift (logand (- shift) (1- bits))))
            (let ((unsigned (wasm--unsigned left bits)))
              (logior (ash unsigned shift) (ash unsigned (- shift bits))))))
         bits)))))

(defun wasm--check-range (memory offset size)
  (unless (and memory (<= (+ offset size) (length memory)))
    (wasm--fail "Out-of-bounds WebAssembly memory access")))

(defun wasm--memory-access (opcode offset memory frame)
  (let* ((write (memq opcode '(#x36 #x3a)))
         (size (if (memq opcode '(#x28 #x36)) 4 1))
         (value (when write (wasm--pop frame)))
         (address (+ offset (wasm--unsigned (wasm--pop frame) 32))))
    (wasm--check-range memory address size)
    (if write
        (dotimes (index size)
          (aset memory (+ address index) (logand #xff (ash value (* -8 index)))))
      (let ((result 0))
        (dotimes (index size)
          (setq result (logior result (ash (aref memory (+ address index)) (* 8 index)))))
        (push (wasm--signed result 32) (wasm--frame-stack frame))))))

(defun wasm--block (core frame body loop-p)
  (let ((initial-stack (wasm--frame-stack frame))
        (wasm--depth (1+ wasm--depth)))
    (when (> wasm--depth wasm--max-depth)
      (wasm--fail "WebAssembly execution is nested too deeply"))
    (while
        (let ((branch (catch 'wasm--branch (wasm--execute core frame body) nil)))
          (when branch
            (unless (zerop branch)
              (throw 'wasm--branch (1- branch)))
            ;; Block labels take no results.
            (setf (wasm--frame-stack frame) initial-stack)
            loop-p)))))

(defun wasm--invoke (core function args)
  (let* ((type (wasm--function-type function))
         (locals (make-vector (+ (length (car type)) (wasm--function-locals function)) 0))
         (frame (make-wasm--frame :locals locals))
         (wasm--depth (1+ wasm--depth)))
    (when (> wasm--depth wasm--max-depth)
      (wasm--fail "WebAssembly execution is nested too deeply"))
    (cl-loop for value in args for index from 0 do (aset locals index value))
    (catch 'wasm--return
      (let ((branch (catch 'wasm--branch
                      (wasm--execute core frame (wasm--function-code function))
                      nil)))
        (when (and branch (/= branch 0))
          (wasm--fail "Unknown WebAssembly branch label"))))
    (when (cdr type)
      (wasm--pop frame))))

(defun wasm--execute (core frame code)
  (let ((locals (wasm--frame-locals frame))
        (memory (wasm--core-memory core)))
    (dolist (instruction code)
      (wasm--tick)
      (let ((opcode (car instruction))
            (arg (cadr instruction)))
        (pcase opcode
          (#x00 (wasm--fail "WebAssembly unreachable instruction trapped"))
          (#x01 nil)
          ((or #x02 #x03) (wasm--block core frame arg (= opcode #x03)))
          (#x04 (wasm--block core frame
                             (if (zerop (wasm--pop frame)) (nth 2 instruction) arg)
                             nil))
          (#x0c (throw 'wasm--branch arg))
          (#x0d (unless (zerop (wasm--pop frame)) (throw 'wasm--branch arg)))
          (#x0f (throw 'wasm--return nil))
          (#x10 (let* ((function (wasm--index (wasm--core-functions core) arg "function"))
                       (type (wasm--function-type function))
                       (args nil))
                  (dotimes (_ (length (car type)))
                    (push (wasm--pop frame) args))
                  (let ((result (wasm--invoke core function args)))
                    (when (cdr type)
                      (push result (wasm--frame-stack frame))))))
          (#x1a (wasm--pop frame))
          (#x1b (let* ((condition (wasm--pop frame))
                       (right (wasm--pop frame))
                       (left (wasm--pop frame)))
                  (push (if (zerop condition) right left) (wasm--frame-stack frame))))
          (#x20 (push (wasm--index locals arg "local") (wasm--frame-stack frame)))
          ((or #x21 #x22)
           (wasm--index locals arg "local")
           (let ((value (wasm--pop frame)))
             (aset locals arg value)
             (when (= opcode #x22) (push value (wasm--frame-stack frame)))))
          (#x23 (push (wasm--global-value (wasm--index (wasm--core-globals core) arg "global"))
                      (wasm--frame-stack frame)))
          (#x24 (let ((global (wasm--index (wasm--core-globals core) arg "global")))
                  (unless (wasm--global-mutable global)
                    (wasm--fail "Cannot write to immutable global"))
                  (setf (wasm--global-value global) (wasm--pop frame))))
          ((or #x28 #x2d #x36 #x3a) (wasm--memory-access opcode arg memory frame))
          (#x3f (unless memory (wasm--fail "The module has no memory"))
                (push (/ (length memory) wasm--page-size) (wasm--frame-stack frame)))
          ((or #x41 #x42) (push arg (wasm--frame-stack frame)))
          ((guard (<= #x45 opcode #x5a))
           (push (wasm--compare opcode (if (< opcode #x50) 32 64) frame)
                 (wasm--frame-stack frame)))
          ((guard (<= #x67 opcode #x8a))
           (push (wasm--arithmetic opcode (if (< opcode #x79) 32 64) frame)
                 (wasm--frame-stack frame)))
          ((or #xa7 #xac #xad #xc0 #xc1 #xc2 #xc3 #xc4)
           (let ((value (wasm--pop frame)))
             (push (pcase opcode
                     ((or #xa7 #xc4) (wasm--signed value 32))
                     (#xac value)
                     (#xad (wasm--unsigned value 32))
                     ((or #xc0 #xc2) (wasm--signed value 8))
                     ((or #xc1 #xc3) (wasm--signed value 16)))
                   (wasm--frame-stack frame)))))))))

(defun wasm--exported-function (core name)
  (let ((entry (gethash name (wasm--core-exports core))))
    (unless (eq (car entry) 0)
      (wasm--fail "No exported function named %S" name))
    (wasm--index (wasm--core-functions core) (cdr entry) "function")))

(defun wasm--check-arguments (name args params)
  (unless (= (length args) (length params))
    (wasm--fail "Wrong number of arguments for %S" name))
  (cl-loop for arg in args for bits across params for index from 1
           unless (and (integerp arg)
                       (let ((limit (ash 1 (1- bits))))
                         (and (>= arg (- limit)) (< arg limit))))
           do (wasm--fail "Argument %d must be a signed i%d integer" index bits)))

(defun wasm--byte-call (core target name bytes args)
  (let* ((memory-entry (gethash "memory" (wasm--core-exports core)))
         (memory (wasm--core-memory core))
         (size (length bytes))
         (params (car (wasm--function-type target))))
    (unless (eq (car memory-entry) 2)
      (wasm--fail "Byte arguments require a memory export named \"memory\""))
    (unless (and (>= (length params) 2) (= (aref params 0) 32) (= (aref params 1) 32))
      (wasm--fail "Byte arguments require two leading i32 parameters"))
    (wasm--check-arguments name args (seq-subseq params 2))
    (let ((alloc (wasm--exported-function core "og_alloc"))
          (free (wasm--exported-function core "og_free")))
      (unless (equal (wasm--function-type alloc) '([32] . 32))
        (wasm--fail "og_alloc must have signature (i32) -> i32"))
      (unless (equal (wasm--function-type free) '([32 32]))
        (wasm--fail "og_free must have signature (i32, i32) -> void"))
      (let* ((pointer (wasm--invoke core alloc (list size)))
             (offset (wasm--unsigned pointer 32))
             original-error)
        (unwind-protect
            (condition-case err
                (progn
                  (wasm--check-range memory offset size)
                  (store-substring memory offset bytes)
                  (wasm--invoke core target (cons pointer (cons size args))))
              (wasm-runtime-error
               (setq original-error err)
               (signal (car err) (cdr err))))
          ;; Skip guest cleanup after timeout.
          (unless (eq (car original-error) 'wasm-runtime-timeout)
            (condition-case err
                (wasm--invoke core free (list pointer size))
              (wasm-runtime-timeout (signal (car err) (cdr err)))
              (wasm-runtime-error
               (if original-error
                   (wasm--fail "%s. og_free also failed. %s"
                               (error-message-string original-error)
                               (error-message-string err))
                 (signal (car err) (cdr err)))))))))))

(defun wasm-load (file)
  "Load local WebAssembly FILE and return a stateful instance."
  (let ((path (expand-file-name file)))
    (when (or (file-remote-p path) (not (file-regular-p path)))
      (wasm--fail "Expected a local WebAssembly binary file"))
    (wasm--with-budget
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (condition-case err
            (insert-file-contents-literally path nil 0 (1+ wasm--module-limit))
          (file-error (wasm--fail "%s" (error-message-string err))))
        (when (> (buffer-size) wasm--module-limit)
          (wasm--fail "WebAssembly binary exceeds %d bytes" wasm--module-limit))
        (wasm--parse (buffer-string))))))

(defun wasm-call (core export &rest args)
  "Call EXPORT on CORE with ARGS.
Pass signed i32 and i64 values as Lisp integers.  A leading unibyte
string expands to an i32 pointer and length in the module's memory.
Return a signed integer or nil for a function with no result."
  (unless (and (wasm--core-p core) (wasm--core-loaded core))
    (wasm--fail "The core is unloaded"))
  (unless (stringp export)
    (wasm--fail "Expected an export name string"))
  (let ((function (wasm--exported-function core export)))
    (condition-case err
        (wasm--with-budget
          (let ((bytes (and (stringp (car args)) (pop args))))
            (if bytes
                (progn
                  (when (multibyte-string-p bytes)
                    (wasm--fail "Expected a unibyte string"))
                  (wasm--byte-call core function export bytes args))
              (wasm--check-arguments export args (car (wasm--function-type function)))
              (wasm--invoke core function args))))
      (wasm-runtime-timeout
       (wasm-unload core)
       (signal (car err) (cdr err))))))

(defun wasm-unload (core)
  "Release CORE.  Repeated calls are safe."
  (setf (wasm--core-loaded core) nil
        (wasm--core-functions core) nil
        (wasm--core-globals core) nil
        (wasm--core-memory core) nil
        (wasm--core-exports core) nil))

(cl-defmacro with-wasm-core ((var file) &rest body)
  "Load FILE as VAR, run BODY, and unload the core on exit."
  (declare (indent 1) (debug ((symbolp form) body)))
  (let ((core (make-symbol "core")))
    `(let* ((,core (wasm-load ,file))
            (,var ,core))
       (unwind-protect
           (progn ,@body)
         (wasm-unload ,core)))))

(provide 'wasm-runtime)
;;; wasm-runtime.el ends here
