(in-package #:event-backend-libev/tests)

;;; #35: CLOSE-EVENT-LOOP on a loop that is still in RUN.

(defun %flag-within (box seconds)
  "True once (CAR BOX) is set; NIL after SECONDS."
  (loop repeat (ceiling seconds 0.01)
        thereis (car box)
        do (sleep 0.01)))

(defun %closed-p (backend loop)
  (handler-case (progn (wake backend loop) nil)
    (event-loop-error () t)))

(defun %in-thread (name function)
  (stack-concurrency:make-thread function :name name))

;; The STOP ends ev_run before the wake watcher fires, so a close that was only
;; queued on the loop never ran and the closing thread span for ever.
#-windows
(deftest close-from-another-thread-while-the-loop-stops
  (let* ((eb (make-libev-backend))
         (el (make-event-loop eb))
         (inside (list nil))
         (release (list nil)))
    (sleep* eb el 0.001 :callback (lambda ()
                                    (setf (car inside) t)
                                    (%flag-within release 5)
                                    (stop eb el)))
    (let ((runner (%in-thread "runner" (lambda () (run eb el :stop-when-idle nil) :returned))))
      (ok (%flag-within inside 5) "the loop is in a callback")
      (let ((closer (%in-thread "closer" (lambda () (close-event-loop eb el) :closed))))
        (sleep 0.1)
        (setf (car release) t)
        (ok (eq :returned (%join-within runner 5)) "RUN returns")
        (ok (eq :closed (%join-within closer 5)) "the close returns")
        (ok (%closed-p eb el))))))

#-windows
(deftest close-from-another-thread-ends-a-blocked-run
  (let* ((eb (make-libev-backend))
         (el (make-event-loop eb))
         (inside (list nil))
         (late nil))
    (sleep* eb el 0.3 :callback (lambda () (setf late t)))
    (wake-call eb el (lambda () (setf (car inside) t)))
    (let ((runner (%in-thread "runner" (lambda () (run eb el :stop-when-idle nil) :returned))))
      (ok (%flag-within inside 5))
      (close-event-loop eb el)
      (ok (%closed-p eb el) "closed when CLOSE-EVENT-LOOP returns")
      (ok (eq :returned (%join-within runner 5)) "RUN returns")
      (ok (not late) "the pending timer did not fire"))))

#-windows
(deftest close-from-several-threads-at-once
  (let ((results
          (loop repeat 30
                collect
                (let* ((eb (make-libev-backend))
                       (el (make-event-loop eb))
                       (inside (list nil)))
                  (wake-call eb el (lambda () (setf (car inside) t)))
                  (let ((threads
                          (cons (%in-thread "runner" (lambda () (run eb el :stop-when-idle nil) t))
                                (loop repeat 3
                                      collect (%in-thread "closer"
                                                          (lambda ()
                                                            (%flag-within inside 5)
                                                            (close-event-loop eb el)
                                                            (%closed-p eb el)))))))
                    (mapcar (lambda (th) (%join-within th 5)) threads))))))
    (ok (every (lambda (r) (equal r '(t t t t))) results)
        (format nil "~D of ~D rounds closed"
                (count '(t t t t) results :test #'equal) (length results)))))

;; A close on the loop's own thread: nothing scheduled runs after it.
#-windows
(deftest close-in-a-callback-drops-the-rest
  (dolist (schedule (list #'defer #'wake-call))
    (let* ((eb (make-libev-backend))
           (el (make-event-loop eb))
           (ran '()))
      (funcall schedule eb el (lambda () (push :first ran) (close-event-loop eb el)))
      (funcall schedule eb el (lambda () (push :second ran)))
      (run eb el)
      (ok (equal '(:first) ran))
      (ok (%closed-p eb el)))))

;; The outer loop is in RUN on this thread too, below the inner one: waiting for
;; it here would wait for ever.
#-windows
(deftest close-an-outer-loop-from-an-inner-one
  (let ((thread
          (%in-thread
           "nested"
           (lambda ()
             (let* ((eb (make-libev-backend))
                    (outer (make-event-loop eb))
                    (inner (make-event-loop eb)))
               (defer eb outer
                 (lambda ()
                   (defer eb inner (lambda () (close-event-loop eb outer)))
                   (run eb inner)
                   (close-event-loop eb inner)))
               (run eb outer :stop-when-idle nil)
               (%closed-p eb outer))))))
    (ok (eq t (%join-within thread 5)))))
