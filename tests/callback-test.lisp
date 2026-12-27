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
