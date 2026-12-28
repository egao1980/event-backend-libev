(in-package #:event-backend-libev)

;;; #27: watcher entries live on their LIBEV-LOOP (CALLBACKS table), never in
;;; a process-global table. A loop is driven by one thread at a time; RUN
;;; binds *EV-LOOP*, so a libev callback finds its loop's table in its own
;;; thread's binding. No lock, nothing shared between loops on different
;;; threads (as event-backend-libuv #31).

(defvar *ev-loop* nil
  "The LIBEV-LOOP whose ev_run is on this thread's stack (bound by %EV-RUN).")

(defun %addr (ptr) (pointer-address ptr))

(defun %register (loop ptr kind data)
  (setf (gethash (%addr ptr) (libev-loop-callbacks loop)) (cons kind data))
  ptr)

(defun %unregister (loop ptr)
  (remhash (%addr ptr) (libev-loop-callbacks loop)))

(defun %lookup (loop ptr)
  (and loop (gethash (%addr ptr) (libev-loop-callbacks loop))))

(defclass libev-backend (event-backend)
  ()
  (:default-initargs :name "libev"))

(defun make-libev-backend ()
  (make-instance 'libev-backend))

#-windows
(register-event-backend-maker #'make-libev-backend)

(defclass libev-loop (event-loop)
  ((ptr :initarg :ptr :reader libev-loop-ptr)
   (async :initarg :async :reader libev-loop-async)
   ;; #45: a default RUN holds an ev_ref while EVENT-LOOP-WORK-PENDING-P, and
   ;; must tell ev_run's return on STOP from one on idle. Loop thread only.
   (work-ref :initform nil :accessor libev-loop-work-ref-p)
   (stopped :initform nil :accessor libev-loop-stopped-p)
   (submit-pool :initform nil :accessor libev-loop-submit-pool)
   ;; #31: DEFER's FIFO, (handle . function) entries oldest first, drained by
   ;; one idle watcher per loop (DEFER-IDLE, made on first use). Loop thread only.
   (defer-queue :initform nil :accessor libev-loop-defer-queue)
   (defer-tail :initform nil :accessor libev-loop-defer-tail)
   (defer-idle :initform nil :accessor libev-loop-defer-idle)
   (callbacks :initform (make-hash-table :test #'eql) :reader libev-loop-callbacks
              :documentation "Watcher address → (KIND . PLIST), for this loop's
callbacks (#27).")))

(defclass libev-handle (event-handle)
  ((ptr :initarg :ptr :reader libev-handle-ptr)
   (kind :initarg :kind :reader libev-handle-kind)))

(defun %ensure-submit-pool (loop)
  "LOOP's submit pool, made on first use, and never once a close has begun (#53)."
  (with-open-event-loop (loop)
    (or (libev-loop-submit-pool loop)
        (setf (libev-loop-submit-pool loop)
              (make-thread-pool
               :name (format nil "event-submit-~A"
                             (backend-name (event-loop-backend loop))))))))

(defun %shutdown-submit-pool (loop)
  "Stop LOOP's submit pool without joining it (#54): a worker ends when its
thunk returns, and thunks not started never run."
  (let ((pool (shiftf (libev-loop-submit-pool loop) nil)))
    (when pool
      (executor-shutdown pool :wait nil))))

(defmethod break-event-loop ((backend libev-backend) (loop libev-loop))
  (setf (libev-loop-stopped-p loop) t)
  (ev-break (libev-loop-ptr loop) +evbreak-one+))

(defun %ev-run (loop)
  "ev_run LOOP with *EV-LOOP* bound, for the callbacks."
  (let ((*ev-loop* loop))
    (ev-run (libev-loop-ptr loop) 0)))

(defcallback %ev-timer-cb :void ((loop :pointer) (w :pointer) (revents :int))
  ;; #51: the watcher goes before the callback runs. Freed after it, W can be
  ;; the address of a watcher the callback has just started.
  (declare (ignore loop revents))
  (let* ((lp *ev-loop*)
         (entry (%lookup lp w)))
    (when entry
      (let ((fn (getf (cdr entry) :fn))
            (eh (getf (cdr entry) :event-handle)))
        (cancel (event-loop-backend lp) eh)
        (call-event-callback lp "timer" fn)))))

(defun %defer-enqueue (loop entry)
  (let ((cell (list entry)))
    (if (libev-loop-defer-tail loop)
        (setf (cdr (libev-loop-defer-tail loop)) cell)
        (setf (libev-loop-defer-queue loop) cell))
    (setf (libev-loop-defer-tail loop) cell)))

(defun %defer-take-all (loop)
  "LOOP's deferred entries, oldest first; the queue is left empty."
  (prog1 (libev-loop-defer-queue loop)
    (setf (libev-loop-defer-queue loop) nil
          (libev-loop-defer-tail loop) nil)))

(defun %defer-done (eh)
  ;; As before 0.2.4: a handle whose callback ran reads as canceled.
  (setf (event-handle-canceled-p eh) t))

(defcallback %ev-defer-cb :void ((loop :pointer) (w :pointer) (revents :int))
  ;; #31: one idle watcher per loop runs the entries queued when it fires, in
  ;; order; an entry deferred meanwhile runs on a later iteration (asyncio
  ;; call_soon).
  (declare (ignore loop revents))
  (let ((lp *ev-loop*))
    (loop for (eh . fn) in (%defer-take-all lp)
          until (event-loop-closed-p lp)
          unless (event-handle-canceled-p eh)
            do (%defer-done eh)
               (call-event-callback lp "defer" fn))
    ;; A close has freed the watcher.
    (unless (or (event-loop-closed-p lp) (libev-loop-defer-queue lp))
      (ev-idle-stop (libev-loop-ptr lp) w))))

(defun %drop-work-ref (loop)
  (when (libev-loop-work-ref-p loop)
    (setf (libev-loop-work-ref-p loop) nil)
    (ev-unref (libev-loop-ptr loop))))

(defcallback %ev-async-cb :void ((loop :pointer) (w :pointer) (revents :int))
  (declare (ignore loop w revents))
  (run-wake-calls *ev-loop*)
  (unless (event-loop-work-pending-p *ev-loop*)
    (%drop-work-ref *ev-loop*)))

(defcallback %ev-io-cb :void ((loop :pointer) (w :pointer) (revents :int))
  (declare (ignore loop))
  (let ((entry (%lookup *ev-loop* w)))
    (when entry
      (let* ((data (cdr entry))
             (fn (getf data :fn))
             (eh (getf data :event-handle))
             (status (if (logtest revents +ev-error+) :error :ok)))
        (when (and fn eh (not (event-handle-canceled-p eh)))
          (call-event-callback *ev-loop* "io" fn status))))))

(defmethod make-event-loop ((backend libev-backend) &key)
  (let* ((loop-ptr (ev-loop-new 0))
         (async-ptr (foreign-alloc :uint8
                                   :count (foreign-type-size '(:struct ev-async)))))
    (when (null-pointer-p loop-ptr)
      (error 'event-loop-error :message "ev_loop_new failed"))
    (let ((loop (make-instance 'libev-loop
                               :backend backend
                               :ptr loop-ptr
                               :async async-ptr)))
      (%ev-async-init async-ptr (callback %ev-async-cb))
      (ev-async-start loop-ptr async-ptr)
      ;; Don't keep the loop alive solely for the wake notifier.
      (ev-unref loop-ptr)
      (%register loop async-ptr :async (list :loop loop))
      loop)))


(defun %run-until-idle (loop)
  "The wake watcher is unref'd, so libev alone calls a loop with only queued wake
callbacks or submitted work idle (#45). Hold a ref while there are any; look
again after ev_run for one that raced its return."
  (let ((loop-ptr (libev-loop-ptr loop)))
    (loop
      (when (and (event-loop-work-pending-p loop)
                 (not (libev-loop-work-ref-p loop)))
        (setf (libev-loop-work-ref-p loop) t)
        (ev-ref loop-ptr))
      (%ev-run loop)
      (when (or (libev-loop-stopped-p loop)
                (not (event-loop-work-pending-p loop)))
        (return)))))

(defmethod run ((backend libev-backend) (loop libev-loop) &key (stop-when-idle t))
  (with-event-loop-run (backend loop)
    (let ((loop-ptr (libev-loop-ptr loop)))
      (unless stop-when-idle
        (ev-ref loop-ptr))
      (unwind-protect
           (if stop-when-idle
               (%run-until-idle loop)
               (%ev-run loop))
        (if stop-when-idle
            (%drop-work-ref loop)
            (ev-unref loop-ptr))
        (setf (libev-loop-stopped-p loop) nil)))))

(defun %ensure-defer-idle (loop)
  "LOOP's one DEFER idle watcher, made on first use."
  (or (libev-loop-defer-idle loop)
      (let ((ptr (foreign-alloc :uint8 :count (foreign-type-size '(:struct ev-idle)))))
        (%ev-idle-init ptr (callback %ev-defer-cb))
        (setf (libev-loop-defer-idle loop) ptr))))

(defmethod defer ((backend libev-backend) (loop libev-loop) function &key)
  "#31: FUNCTION runs after the functions deferred before it (FIFO)."
  (check-event-loop-open loop)
  (let ((idle (%ensure-defer-idle loop))
        (eh (make-instance 'libev-handle :loop loop :ptr (cffi:null-pointer) :kind :deferred)))
    (%defer-enqueue loop (cons eh function))
    (ev-idle-start (libev-loop-ptr loop) idle)
    eh))

(defmethod sleep* ((backend libev-backend) (loop libev-loop) seconds &key callback)
  (check-event-loop-open loop)
  (let* ((ptr (foreign-alloc :uint8 :count (foreign-type-size '(:struct ev-timer))))
         (eh (make-instance 'libev-handle :loop loop :ptr ptr :kind :timer))
         (fn (or callback (lambda ()))))
    (%ev-timer-init ptr (callback %ev-timer-cb) seconds 0d0)
    (%register loop ptr :timer (list :fn fn :event-handle eh :loop loop))
    ;; Relative timers start from libev's cached time, which can be stale
    ;; after an idle loop or a long callback.
    (ev-now-update (libev-loop-ptr loop))
    (ev-timer-start (libev-loop-ptr loop) ptr)
    eh))

(defmethod cancel ((backend libev-backend) (handle libev-handle))
  (call-next-method)
  (let ((ptr (libev-handle-ptr handle))
        (loop (event-handle-loop handle)))
    ;; Idempotent: callbacks free the watcher after fire.
    (when (and (pointerp ptr) (not (null-pointer-p ptr)) (%lookup loop ptr))
      (case (libev-handle-kind handle)
        (:timer (ignore-errors (ev-timer-stop (libev-loop-ptr loop) ptr)))
        (:io (ignore-errors (ev-io-stop (libev-loop-ptr loop) ptr))))
      (%unregister loop ptr)
      (ignore-errors (foreign-free ptr))
      (setf (slot-value handle 'ptr) (cffi:null-pointer))))
  handle)


(defun %ev-io-events (direction)
  (ecase direction
    (:none 0)
    (:read +ev-read+)
    (:write +ev-write+)
    (:read-write (logior +ev-read+ +ev-write+))))

(defmethod register-io ((backend libev-backend) (loop libev-loop) fd direction callback &key)
  (check-event-loop-open loop)
  (when (eq direction :none)
    (error 'event-io-error
           :message "register-io DIRECTION cannot be :none (use update-io)"))
  (unless (typep fd '(unsigned-byte 31))    ; a C int; libev aborts below 0 (#56)
    (error 'event-io-error
           :message (format nil "register-io: ~S is not a file descriptor" fd)))
  (let* ((ptr (foreign-alloc :uint8 :count (foreign-type-size '(:struct ev-io))))
         (eh (make-instance 'libev-handle :loop loop :ptr ptr :kind :io))
         (events (%ev-io-events direction)))
    (%ev-io-init ptr (callback %ev-io-cb) fd events)
    (%register loop ptr :io (list :fn callback :event-handle eh :loop loop))
    (ev-io-start (libev-loop-ptr loop) ptr)
    eh))

(defmethod update-io ((backend libev-backend) (handle libev-handle) direction
                      &key (callback nil callbackp))
  "Change ev_io interest in place (stop → set events → start)."
  (unless (eq (libev-handle-kind handle) :io)
    (error 'event-io-error :message "update-io requires an io handle"
           :handle handle))
  (when (event-handle-canceled-p handle)
    (error 'event-canceled :handle handle :message "update-io on canceled handle"))
  (let* ((ptr (libev-handle-ptr handle))
         (loop (event-handle-loop handle))
         (entry (%lookup loop ptr))
         (events (%ev-io-events direction)))
    (unless (and (pointerp ptr) (not (null-pointer-p ptr)) entry loop)
      (error 'event-io-error :message "update-io: io handle not registered"
             :handle handle))
    (when callbackp
      (setf (getf (cdr entry) :fn) callback))
    (ev-io-stop (libev-loop-ptr loop) ptr)
    (unless (zerop events)
      (setf (foreign-slot-value ptr '(:struct ev-io) 'events)
            (logior events +ev-iofdset+))
      (ev-io-start (libev-loop-ptr loop) ptr))
    handle))

(defmethod signal-event-loop ((backend libev-backend) (loop libev-loop))
  (ev-async-send (libev-loop-ptr loop) (libev-loop-async loop)))

(defmethod cancel-event-handles ((backend libev-backend) (loop libev-loop))
  (%shutdown-submit-pool loop)
  (dolist (handle (loop for (nil . data) being the hash-values of (libev-loop-callbacks loop)
                        when (getf data :event-handle) collect it))
    (cancel backend handle))
  (dolist (entry (%defer-take-all loop))
    (cancel backend (car entry)))
  (let ((idle (shiftf (libev-loop-defer-idle loop) nil)))
    (when idle
      (ev-idle-stop (libev-loop-ptr loop) idle)
      (foreign-free idle))))

(defmethod release-event-loop ((backend libev-backend) (loop libev-loop))
  (let ((async (libev-loop-async loop))
        (ptr (libev-loop-ptr loop)))
    (ev-async-stop ptr async)
    (%unregister loop async)
    (foreign-free async)
    (ev-loop-destroy ptr)))
