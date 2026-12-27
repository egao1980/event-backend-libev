(in-package #:event-backend-libev)

;;; Default hop-off runner: per-loop cl-stack-executors thread pool.

(defmethod submit ((backend libev-backend) (loop libev-loop) thunk
                   &key callback error-callback executor)
  "Signals EVENT-LOOP-ERROR once LOOP is closing or closed, before a pool is made
or EXECUTOR is called (#53)."
  (%ensure-loop-open loop)
  (call-next-method backend loop thunk
                    :callback callback
                    :error-callback error-callback
                    :executor (or executor
                                  (executor-runner (%ensure-submit-pool loop)))))
