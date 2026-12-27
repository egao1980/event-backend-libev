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
