(in-package #:event-backend-libev/tests)

(defun run-conformance ()
  "Set backend maker and run shared event-protocol/conformance suite."
  #+windows
  (handler-case
      (progn (make-libev-backend) nil)
    (unsupported-operation () t))
  #-windows
  (progn
    (assert (typep (funcall event-protocol:*default-event-backend-maker*)
                   'event-protocol:event-backend))
    (setf event-protocol/conformance:*test-backend-maker*
          #'make-libev-backend)
    (rove:run (asdf:find-system "event-protocol/conformance"))))

#-windows
(deftest timer-starts-at-registration
  (dolist (in-callback '(nil t))
    (let* ((backend (make-libev-backend))
           (loop (make-event-loop backend))
           (elapsed nil))
      (unwind-protect
           (flet ((schedule ()
                    ;; Let the loop's cached timestamp age past the full delay.
                    (sleep 0.2)
                    (let ((start (get-internal-real-time)))
                      (sleep* backend loop 0.1
                              :callback
                              (lambda ()
                                (setf elapsed
                                      (/ (- (get-internal-real-time) start)
                                         internal-time-units-per-second)))))))
             (if in-callback
                 (sleep* backend loop 0.01 :callback #'schedule)
                 (schedule))
             (run backend loop :stop-when-idle t)
             (ok (and elapsed (>= elapsed 0.08))
                 (if in-callback
                     "timer gets its delay after a slow callback"
                     "timer gets its delay after an idle loop")))
        (close-event-loop backend loop)))))
