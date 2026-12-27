(in-package #:event-backend-libev)

;;; #27: watcher entries live on their LIBEV-LOOP (CALLBACKS table), never in
;;; a process-global table. A loop is driven by one thread at a time; RUN
;;; binds *EV-LOOP*, so a libev callback finds its loop's table in its own
;;; thread's binding. No lock, nothing shared between loops on different
;;; threads (as event-backend-libuv #31).

(defvar *ev-loop* nil
  "The LIBEV-LOOP whose ev_run is on this thread's stack (bound by RUN).")

(defun %addr (ptr) (pointer-address ptr))

(defun %register (loop ptr kind data)
  (setf (gethash (%addr ptr) (libev-loop-callbacks loop)) (cons kind data))
  ptr)

(defun %unregister (loop ptr)
  (remhash (%addr ptr) (libev-loop-callbacks loop)))

(defun %lookup (loop ptr)
  (and loop (gethash (%addr ptr) (libev-loop-callbacks loop))))

(defun %loop-shut-p (loop)
  "True once CLOSE-LOOP has started on LOOP (closing) or finished (closed)."
  (or (libev-loop-closing-p loop) (libev-loop-closed-p loop)))

(defun %ensure-loop-open (loop)
  (when (%loop-shut-p loop)
    (error 'event-loop-error :message "event loop is closed"))
  loop)

;;; The wake queue: an atomic-protocol stack, pushed from any thread, emptied
;;; by the loop thread. Until 0.2.5 it was a plain PUSH / SHIFTF off SBCL: a
;;; push between the loop's read and clear was lost (as event-backend-libuv,
;;; python-backend-cffi#48).
(defun %steal-wake-queue (loop)
  "Atomically take and clear LOOP's wake-queue (newest-first)."
  (stack-atomic:atomic-pop-all (%wake-queue loop)))

(defun %push-wake-queue (loop function)
  "Atomically push FUNCTION onto LOOP's wake-queue."
  (stack-atomic:atomic-push function (%wake-queue loop))
  function)

(defun %work-pending-p (loop)
  "True while a SUBMIT task of LOOP is not finished or a WAKE-CALL is queued.
In this order: a task queues its callback, then stops counting."
  (or (submitted-work-p loop)
      (not (null (stack-atomic:atomic-reference-value (%wake-queue loop))))))

(defclass libev-backend (event-backend)
  ()
  (:default-initargs :name "libev"))

(defun make-libev-backend ()
  #+windows (error 'unsupported-operation
                   :message "libev backend is Unix-only (no Windows)")
  (make-instance 'libev-backend))

#-windows
(register-event-backend-maker #'make-libev-backend)

(defclass libev-loop (event-loop)
  ((ptr :initarg :ptr :reader libev-loop-ptr)
   (async :initarg :async :reader libev-loop-async)
   (wake-queue :initform (stack-atomic:make-atomic-reference :value '()) :reader %wake-queue)
   ;; #35: STATE-LOCK guards RUNNER, CLOSING, CLOSED and each send to ASYNC.
   ;; Whoever finds CLOSING set and RUNNER gone under it frees the loop: RUN
   ;; when it leaves, else CLOSE-LOOP. The others wait for CLOSED-CV.
   (state-lock :initform (stack-concurrency:make-lock :name "libev-loop state")
               :reader %state-lock)
   (closed-cv :initform (stack-concurrency:make-condition-variable :name "libev-loop closed")
              :reader %closed-cv)
   (runner :initform nil :accessor libev-loop-runner
           :documentation "The thread inside RUN, or NIL.")
   (closing :initform nil :accessor libev-loop-closing-p)
   (closed :initform nil :accessor libev-loop-closed-p)
   ;; #45: a default RUN holds an ev_ref while %WORK-PENDING-P, and must tell
   ;; ev_run's return on STOP from one on idle. Loop thread only.
   (work-ref :initform nil :accessor libev-loop-work-ref-p)
   (stopped :initform nil :accessor libev-loop-stopped-p)
   (escaped :initform nil :accessor libev-loop-escaped)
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
  "LOOP's submit pool, made on first use. Under STATE-LOCK: two threads share
one, and none is made once CLOSE-LOOP has begun (#53)."
  (stack-concurrency:with-lock ((%state-lock loop))
    (%ensure-loop-open loop)
    (or (libev-loop-submit-pool loop)
        (setf (libev-loop-submit-pool loop)
              (make-thread-pool
               :name (format nil "event-submit-~A"
                             (backend-name (event-loop-backend loop))))))))

(defun %shutdown-submit-pool (loop)
  "Stop LOOP's submit pool without joining it (#54): a worker ends when its
thunk returns, and thunks not started never run."
  (let ((pool (stack-concurrency:with-lock ((%state-lock loop))
                (shiftf (libev-loop-submit-pool loop) nil))))
    (when pool
      (executor-shutdown pool :wait nil))))

(defun %on-loop-thread-p (loop)
  "True inside a callback of LOOP. *EVENT-LOOP* does not tell: any thread can
bind it (#55)."
  (eq (libev-loop-runner loop) (stack-concurrency:current-thread)))

(defun %break-loop (loop &optional (how +evbreak-one+))
  "End the ev_run of LOOP that is on this thread's stack."
  (setf (libev-loop-stopped-p loop) t)
  (ev-break (libev-loop-ptr loop) how))

(defun %call-back (kind function &rest arguments)
  "Call FUNCTION from a callback of *EV-LOOP*. Its conditions do not unwind
through libev's C frames (#52): an ERROR is a warning; any other
SERIOUS-CONDITION ends the run, and %EV-RUN signals it."
  (handler-case
      (handler-case (apply function arguments)
        (error (e) (warn "~A callback error: ~A" kind e)))
    (serious-condition (c)
      (unless (libev-loop-escaped *ev-loop*)
        (setf (libev-loop-escaped *ev-loop*) c))
      (%break-loop *ev-loop*))))

(defun %ev-run (loop)
  "ev_run LOOP, then signal the condition a callback left (%CALL-BACK)."
  (ev-run (libev-loop-ptr loop) 0)
  (let ((escaped (shiftf (libev-loop-escaped loop) nil)))
    (when escaped
      (error escaped))))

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
        (%call-back "timer" fn)))))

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
  ;; call_soon). A non-local exit or a close puts the entries not run back.
  (declare (ignore loop revents))
  (let* ((lp *ev-loop*)
         (batch (and lp (%defer-take-all lp))))
    (unwind-protect
         (loop while (and batch (not (libev-loop-closing-p lp)))
               do (destructuring-bind (eh . fn) (pop batch)
                    (unless (event-handle-canceled-p eh)
                      (%defer-done eh)
                      (%call-back "defer" fn))))
      (when lp
        (when batch
          (setf (cdr (last batch)) (libev-loop-defer-queue lp)
                (libev-loop-defer-queue lp) batch)
          (unless (libev-loop-defer-tail lp)
            (setf (libev-loop-defer-tail lp) (last batch))))
        (when (and (null (libev-loop-defer-queue lp))
                   (libev-loop-defer-idle lp)
                   (pointer-eq w (libev-loop-defer-idle lp)))
          (ev-idle-stop (libev-loop-ptr lp) w))))))

(defun %drop-work-ref (loop)
  (when (libev-loop-work-ref-p loop)
    (setf (libev-loop-work-ref-p loop) nil)
    (ev-unref (libev-loop-ptr loop))))

(defcallback %ev-async-cb :void ((loop :pointer) (w :pointer) (revents :int))
  (declare (ignore loop revents))
  (let ((entry (%lookup *ev-loop* w)))
    (when entry
      (let ((ev-loop (getf (cdr entry) :loop)))
        (loop for fn in (nreverse (%steal-wake-queue ev-loop))
              until (libev-loop-closing-p ev-loop)
              do (%call-back "wake" fn))
        (if (libev-loop-closing-p ev-loop)
            (%end-run-to-close ev-loop)
            (unless (%work-pending-p ev-loop)
              (%drop-work-ref ev-loop)))))))

(defcallback %ev-io-cb :void ((loop :pointer) (w :pointer) (revents :int))
  (declare (ignore loop))
  (let ((entry (%lookup *ev-loop* w)))
    (when entry
      (let* ((data (cdr entry))
             (fn (getf data :fn))
             (eh (getf data :event-handle))
             (status (if (logtest revents +ev-error+) :error :ok)))
        (when (and fn eh (not (event-handle-canceled-p eh)))
          (%call-back "io" fn status))))))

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
      (when (and (%work-pending-p loop)
                 (not (libev-loop-work-ref-p loop)))
        (setf (libev-loop-work-ref-p loop) t)
        (ev-ref loop-ptr))
      (%ev-run loop)
      (when (or (libev-loop-stopped-p loop)
                (not (%work-pending-p loop)))
        (return)))))

(defmethod run ((backend libev-backend) (loop libev-loop) &key (stop-when-idle t))
  (with-event-loop-var (loop)
    (let ((loop-ptr (libev-loop-ptr loop))
          (*ev-loop* loop)
          (outer nil))                  ; set by a RUN inside a callback of LOOP
      (stack-concurrency:with-lock ((%state-lock loop))
        (%ensure-loop-open loop)
        (setf outer (libev-loop-runner loop)
              (libev-loop-runner loop) (stack-concurrency:current-thread)))
      (setf (libev-loop-stopped-p loop) nil)
      (unless stop-when-idle
        (ev-ref loop-ptr))
      (unwind-protect
           (if stop-when-idle
               (%run-until-idle loop)
               (%ev-run loop))
        ;; Before RUNNER goes and LOOP may be destroyed (#35).
        (if stop-when-idle
            (%drop-work-ref loop)
            (ev-unref loop-ptr))
        (when (stack-concurrency:with-lock ((%state-lock loop))
                (setf (libev-loop-runner loop) outer)
                (and (libev-loop-closing-p loop) (null outer)))
          (%finish-close loop)))))
  loop)

(defmethod stop ((backend libev-backend) (loop libev-loop))
  "Stop LOOP. Safe from any thread: ev_break is only valid inside ev_run
callbacks, so other calls are routed through the async wake watcher. On a loop
that is not running the routed stop waits in the wake queue, so the next RUN
returns at once and uses it up (event-protocol STOP; #37). A loop that is
closing stops anyway."
  (cond ((and (libev-loop-closing-p loop) (not (libev-loop-closed-p loop))))
        ((%on-loop-thread-p loop)
         (%break-loop loop))
        (t (wake-call backend loop (lambda () (%break-loop loop)))))
  loop)

(defun %ensure-defer-idle (loop)
  "LOOP's one DEFER idle watcher, made on first use."
  (or (libev-loop-defer-idle loop)
      (let ((ptr (foreign-alloc :uint8 :count (foreign-type-size '(:struct ev-idle)))))
        (%ev-idle-init ptr (callback %ev-defer-cb))
        (setf (libev-loop-defer-idle loop) ptr))))

(defmethod defer ((backend libev-backend) (loop libev-loop) function &key)
  "#31: FUNCTION runs after the functions deferred before it (FIFO)."
  (%ensure-loop-open loop)
  (let ((idle (%ensure-defer-idle loop))
        (eh (make-instance 'libev-handle :loop loop :ptr (cffi:null-pointer) :kind :deferred)))
    (%defer-enqueue loop (cons eh function))
    (ev-idle-start (libev-loop-ptr loop) idle)
    eh))

(defmethod sleep* ((backend libev-backend) (loop libev-loop) seconds &key callback)
  (%ensure-loop-open loop)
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
        (:idle (ignore-errors (ev-idle-stop (libev-loop-ptr loop) ptr)))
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
  (%ensure-loop-open loop)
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

(defun %send-wake (loop &optional (function nil queue-p))
  ;; The loop may run FUNCTION as soon as it is queued. Check only before
  ;; publishing it, and keep the native watcher alive through the send.
  (stack-concurrency:with-lock ((%state-lock loop))
    (%ensure-loop-open loop)
    (when queue-p
      (%push-wake-queue loop function))
    (ev-async-send (libev-loop-ptr loop) (libev-loop-async loop)))
  loop)

(defmethod wake ((backend libev-backend) (loop libev-loop))
  (%send-wake loop))

(defmethod wake-call ((backend libev-backend) (loop libev-loop) function)
  (%send-wake loop function))

(defun %cancel-all (loop)
  "Cancel everything scheduled on LOOP. On its thread, or once no RUN is left."
  (let ((backend (event-loop-backend loop))
        (idle (libev-loop-defer-idle loop)))
    (dolist (handle (loop for (nil . data) being the hash-values of (libev-loop-callbacks loop)
                          when (getf data :event-handle) collect it))
      (cancel backend handle))
    (dolist (entry (%defer-take-all loop))
      (cancel backend (car entry)))
    (when idle
      (ev-idle-stop (libev-loop-ptr loop) idle)
      (foreign-free idle)
      (setf (libev-loop-defer-idle loop) nil))))

(defun %end-run-to-close (loop)
  "In a callback of LOOP, which is closing: nothing more runs, and RUN returns
and frees it."
  (%cancel-all loop)
  (%break-loop loop +evbreak-all+))

(defun %finish-close (loop)
  "Free LOOP. RUNNER is NIL and CLOSING set, so one thread gets here."
  (%cancel-all loop)
  (stack-concurrency:with-lock ((%state-lock loop))
    (let ((async (libev-loop-async loop))
          (ptr (libev-loop-ptr loop)))
      (ev-async-stop ptr async)
      (%unregister loop async)
      (foreign-free async)
      (ev-loop-destroy ptr)
      (setf (libev-loop-closed-p loop) t)))
  (stack-concurrency:condition-broadcast (%closed-cv loop)))

(defun close-loop (loop)
  "Close LOOP from any thread. While it is in RUN, that RUN ends and frees it:
this waits for that, except on the loop's own thread, where it returns at once."
  (let ((next (stack-concurrency:with-lock ((%state-lock loop))
                (let ((first (not (libev-loop-closing-p loop))))
                  (setf (libev-loop-closing-p loop) t)
                  (cond ((libev-loop-closed-p loop) :done)
                        ((%on-loop-thread-p loop) :end-run)
                        ((and first (null (libev-loop-runner loop))) :finish)
                        (t (when first
                             (ev-async-send (libev-loop-ptr loop) (libev-loop-async loop)))
                           :wait))))))
    (%shutdown-submit-pool loop)
    (ecase next
      (:done)
      (:end-run (%end-run-to-close loop))
      (:finish (%finish-close loop))
      (:wait (stack-concurrency:with-lock ((%state-lock loop))
               (loop until (libev-loop-closed-p loop)
                     do (stack-concurrency:condition-wait (%closed-cv loop)
                                                          (%state-lock loop)))))))
  loop)

(defmethod close-event-loop ((backend libev-backend) (loop libev-loop))
  (close-loop loop))
