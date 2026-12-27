(in-package #:event-backend-libev/tests)

;;; #37: a STOP before RUN is kept: the next RUN returns at once (libuv's
;;; uv_stop), also with the loop bound as *EVENT-LOOP* (inside RUN-PROMISE).

#-windows
(deftest stop-before-run-with-loop-bound
  (let* ((eb (make-libev-backend))
         (el (make-event-loop eb))
         (seen '()))
    (unwind-protect
         (with-event-loop-var (el)
           (sleep* eb el 1.0 :callback (lambda () (push :timer seen) (stop eb el)))
           (stop eb el)
           (let ((t0 (get-internal-real-time)))
             (run eb el :stop-when-idle nil)
             (ok (< (/ (- (get-internal-real-time) t0) internal-time-units-per-second) 0.5)
                 "RUN returned at once"))
           (ok (null seen) "the timer has not fired")
           (run eb el :stop-when-idle t)
           (ok (equal '(:timer) seen) "the stop was used up"))
      (close-loop el))))

;; #55: *EVENT-LOOP* bound by hand does not make this the loop's thread.
#-windows
(deftest stop-from-another-thread-with-loop-bound
  (let* ((eb (make-libev-backend))
         (el (make-event-loop eb))
         (inside (stack-concurrency:make-semaphore)))
    (wake-call eb el (lambda () (stack-concurrency:signal-semaphore inside)))
    (let ((runner (stack-concurrency:make-thread
                   (lambda () (run eb el :stop-when-idle nil) :returned))))
      (unwind-protect
           (progn
             (stack-concurrency:wait-on-semaphore inside :timeout 5)
             (sleep 0.05)               ; let it block again
             (with-event-loop-var (el)
               (stop eb el))
             (ok (eq :returned (%join-within runner 3)) "RUN returns"))
        (close-event-loop eb el)))))
