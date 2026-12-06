(in-package #:event-backend-libev/tests)

;;; #27: loops on different threads must not share callback state.

(defun %run-loop-on-thread (n)
  "A thread that makes a loop and runs N timers and N defers on it, re-armed
   from their callbacks. → the thread; its result is the count of callbacks
   that ran, or the condition that stopped it."
  (bt:make-thread
   (lambda ()
     (handler-case
         (let* ((eb (make-libev-backend))
                (el (make-event-loop eb))
                (fired 0))
           (unwind-protect
                (progn
                  (labels ((arm (left)
                             (when (plusp left)
                               (sleep* eb el 0d0 :callback
                                       (lambda () (incf fired) (arm (1- left))))
                               (defer eb el
                                 (lambda () (incf fired))))))
                    (dotimes (i 8) (arm (floor n 8))))
                  (run eb el)
                  fired)
             (close-event-loop eb el)))
       (serious-condition (c) c)))
   :name "libev-threads-test"))

(defun %join-within (thread seconds)
  "Join THREAD, or :TIMEOUT after SECONDS (a hang fails, never blocks)."
  (loop with end = (+ (get-internal-real-time)
                      (* seconds internal-time-units-per-second))
        while (and (bt:thread-alive-p thread)
                   (< (get-internal-real-time) end))
        do (sleep 0.01))
  (if (bt:thread-alive-p thread)
      :timeout
      (bt:join-thread thread)))

#-windows
(deftest loops-on-several-threads
  "4 loops on 4 threads register and fire watchers at once."
  (let* ((n 4000)
         (threads (loop repeat 4 collect (%run-loop-on-thread n)))
         (results (mapcar (lambda (th) (%join-within th 60)) threads)))
    (ok (every (lambda (r) (eql r (* 2 n))) results)
        (format nil "callbacks per loop: ~S" results))))
