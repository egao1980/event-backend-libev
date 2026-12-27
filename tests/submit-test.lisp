(in-package #:event-backend-libev/tests)

;;; SUBMIT and CLOSE-EVENT-LOOP.

(defun %submit-threads ()
  (count-if (lambda (thread)
              (search "event-submit" (princ-to-string (stack-concurrency:thread-name thread))))
            (stack-concurrency:all-threads)))

;; #53: SUBMIT ran the thunk and made a pool that nothing shut down.
#-windows
(deftest submit-on-a-closed-loop-is-refused
  (let* ((eb (make-libev-backend))
         (el (make-event-loop eb))
         (ran (list nil))
         (before (%submit-threads)))
    (close-event-loop eb el)
    (flet ((thunk () (setf (car ran) t)))
      (ok (signals (submit eb el #'thunk) 'event-loop-error) "the default pool")
      (ok (signals (submit eb el #'thunk :executor #'funcall) 'event-loop-error)
          "an executor"))
    (ok (not (%flag-within ran 0.3)) "the thunk did not run")
    (ok (<= (%submit-threads) before) "no pool was made")))

#-windows
(deftest first-submits-from-several-threads-share-one-pool
  (let* ((eb (make-libev-backend))
         (el (make-event-loop eb))
         (go (list nil))
         (ran 0)                        ; loop thread only
         (threads
           (loop repeat 8
                 collect (%in-thread "submitter"
                                     (lambda ()
                                       (loop until (car go))
                                       (submit eb el (lambda () (sleep 0.02))
                                               :callback (lambda (value)
                                                           (declare (ignore value))
                                                           (incf ran))))))))
    (setf (car go) t)
    (dolist (thread threads) (%join-within thread 5))
    (run eb el)
    (ok (= 8 ran) "every thunk ran")
    (close-event-loop eb el)
    (ok (loop repeat 100
              thereis (zerop (%submit-threads))
              do (sleep 0.01))
        "the close ends every worker")))

;; #54, as event-backend-libuv 0.2.4.
#-windows
(deftest close-does-not-wait-for-a-running-submit
  (let* ((eb (make-libev-backend))
         (el (make-event-loop eb))
         (release (list nil))
         (started (list nil))
         (finished (list nil))
         (delivered nil))
    (unwind-protect
         (progn
           (submit eb el
                   (lambda ()
                     (setf (car started) t)
                     (%flag-within release 5)
                     (setf (car finished) t)
                     :late)
                   :callback (lambda (value) (setf delivered (list :value value)))
                   :error-callback (lambda (e) (setf delivered (list :error e))))
           (ok (%flag-within started 5) "the thunk runs")
           (let ((start (get-internal-real-time)))
             (close-event-loop eb el)
             (ok (< (/ (- (get-internal-real-time) start) internal-time-units-per-second) 1)
                 "the close returns while it runs"))
           (setf (car release) t)
           (ok (%flag-within finished 5) "the thunk still finishes")
           (ok (loop repeat 100
                     thereis (zerop (%submit-threads))
                     do (sleep 0.01))
               "its worker ends")
           (ok (null delivered) "its result is dropped"))
      (setf (car release) t))))

;; The late hop back fails on the closed loop. An executor of the caller's own
;; sees neither that error nor a warning.
#-windows
(deftest late-submit-on-a-closed-loop-is-silent
  (dolist (thunk (list (lambda () :late) (lambda () (error "late"))))
    (let* ((eb (make-libev-backend))
           (el (make-event-loop eb))
           (task nil))
      (submit eb el thunk :callback #'identity
                          :executor (lambda (function) (setf task function)))
      (close-event-loop eb el)
      (ok (null (handler-case (progn (funcall task) nil)
                  (condition (c) c)))))))
