(in-package #:event-backend-libev)

;;; Default hop-off runner: per-loop cl-stack-executors thread pool.

(defun %unless-loop-closed (loop task)
  "Run TASK, a thunk and its hop back to LOOP. CLOSE-LOOP does not wait for it
(#54): once LOOP is closed the hop fails, and that error and the warning that
follows it are dropped, as there is nobody to tell."
  (handler-bind ((warning (lambda (w)
                            (when (%loop-shut-p loop)
                              (muffle-warning w)))))
    (handler-case (funcall task)
      (error (e)
        (unless (%loop-shut-p loop)
          (error e))))))

(defmethod submit ((backend libev-backend) (loop libev-loop) thunk
                   &key callback error-callback executor)
  "Signals EVENT-LOOP-ERROR once LOOP is closing or closed, before a pool is made
or EXECUTOR is called (#53)."
  (%ensure-loop-open loop)
  (let ((run (or executor (executor-runner (%ensure-submit-pool loop)))))
    (call-next-method backend loop thunk
                      :callback callback
                      :error-callback error-callback
                      :executor (lambda (task)
                                  (funcall run (lambda () (%unless-loop-closed loop task)))))))
