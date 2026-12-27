(in-package #:event-backend-libev/tests)

;;; What a callback may do to its own loop.

;; #51: the cleanup after a timer's callback found the new watcher at the old
;; one's address and freed it while libev had it active.
#-windows
(deftest timer-that-cancels-itself-and-arms-another
  (let* ((eb (make-libev-backend))
         (el (make-event-loop eb))
         (rounds 200)
         (fired 0))
    (unwind-protect
         (progn
           (dotimes (i rounds)
             (let (h)
               (setf h (sleep* eb el 0
                               :callback (lambda ()
                                           (cancel eb h)
                                           (sleep* eb el 0 :callback (lambda () (incf fired))))))
               (run eb el)))
           (ok (= rounds fired) (format nil "~D of ~D second timers fired" fired rounds)))
      (close-event-loop eb el))))

;;; #52: an error in a callback is a warning and the loop goes on. Any other
;;; serious condition leaves RUN, after ev_run has returned.

(define-condition fatal-in-callback (serious-condition) ())

(defun %call-with-schedulers (function)
  "Call FUNCTION with a name and a function (backend loop callback) for each way
to get a callback on a loop."
  (cffi:with-foreign-object (fds :int 2)
    (assert (zerop (cffi:foreign-funcall "pipe" :pointer fds :int)))
    (let ((out (cffi:mem-aref fds :int 1)))
      (unwind-protect
           (progn
             (funcall function "sleep*"
                      (lambda (eb el callback) (sleep* eb el 0.001 :callback callback)))
             (funcall function "defer" #'defer)
             (funcall function "wake-call" #'wake-call)
             (funcall function "register-io"
                      (lambda (eb el callback)
                        (let (handle)
                          (setf handle
                                (register-io eb el out :write
                                             (lambda (&rest status)
                                               (declare (ignore status))
                                               (cancel eb handle)
                                               (funcall callback))))))))
        (dotimes (i 2)
          (cffi:foreign-funcall "close" :int (cffi:mem-aref fds :int i) :int))))))

#-windows
(deftest error-in-a-callback-warns-and-the-loop-goes-on
  (%call-with-schedulers
   (lambda (name schedule)
     (let* ((eb (make-libev-backend))
            (el (make-event-loop eb))
            (warnings 0)
            (later nil))
       (unwind-protect
            (progn
              (funcall schedule eb el (lambda () (error "boom")))
              (sleep* eb el 0.02 :callback (lambda () (setf later t)))
              (ok (handler-case
                      (handler-bind ((warning (lambda (w)
                                                (incf warnings)
                                                (muffle-warning w))))
                        (run eb el)
                        t)
                    (error () nil))
                  (format nil "~A: RUN returns normally" name))
              (ok (= 1 warnings) (format nil "~A: one warning" name))
              (ok later (format nil "~A: the next timer fires" name)))
         (close-event-loop eb el))))))

#-windows
(deftest serious-condition-in-a-callback-leaves-run
  (%call-with-schedulers
   (lambda (name schedule)
     (let* ((eb (make-libev-backend))
            (el (make-event-loop eb))
            (ran '()))
       (unwind-protect
            (progn
              (funcall schedule eb el (lambda () (signal 'fatal-in-callback) (error 'fatal-in-callback)))
              (funcall schedule eb el (lambda () (push :neighbour ran)))
              (sleep* eb el 0.05 :callback (lambda () (push :timer ran)))
              (ok (typep (handler-case (progn (run eb el) nil)
                           (serious-condition (c) c))
                         'fatal-in-callback)
                  (format nil "~A: the condition leaves RUN" name))
              (ok (not (member :timer ran)) (format nil "~A: at once" name))
              (run eb el)
              (ok (equal '(:timer :neighbour) ran)
                  (format nil "~A: the rest runs, once, by the next RUN" name)))
         (close-event-loop eb el))))))

#-windows
(deftest serious-condition-after-a-close-still-leaves-run
  (let* ((eb (make-libev-backend))
         (el (make-event-loop eb)))
    (defer eb el (lambda () (close-event-loop eb el) (error 'fatal-in-callback)))
    (ok (typep (handler-case (progn (run eb el) nil)
                 (serious-condition (c) c))
               'fatal-in-callback))
    (ok (%closed-p eb el))))

;; #56: ev_io_start aborts the process on a negative descriptor.
#-windows
(deftest register-io-refuses-what-is-no-descriptor
  (let* ((eb (make-libev-backend))
         (el (make-event-loop eb))
         (ran nil))
    (unwind-protect
         (progn
           (dolist (fd (list -1 nil (expt 2 31)))
             (ok (signals (register-io eb el fd :read #'list) 'event-io-error)
                 (format nil "~S" fd)))
           (sleep* eb el 0.001 :callback (lambda () (setf ran t)))
           (run eb el)
           (ok ran "the loop still runs"))
      (close-event-loop eb el))))
