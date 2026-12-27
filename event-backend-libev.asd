;;; Stub for reading this .asd before cffi-grovel is installed (#. = read-time).
#.(progn
    (unless (find-package "CFFI-GROVEL")
      (make-package "CFFI-GROVEL" :use '())
      (export (intern "GROVEL-FILE" "CFFI-GROVEL") "CFFI-GROVEL"))
    nil)

(defsystem "event-backend-libev"
  :version "0.3.0"
  :description "libev backend for event-protocol (Unix second backend; no Windows)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :defsystem-depends-on ("cffi-grovel" "asdf-native")
  :depends-on ("cffi" (:version "event-protocol" "0.9.0") "cl-stack-executors"
               (:version "concurrency-protocol" "0.1.0")
               (:version "atomic-protocol" "0.2.0"))
  :serial t
  :pathname "src"
  ;; Prefer overlay grovel-cache/ (no CC). Local-dev falls back to grovel-file.
  :components
  #.(let* ((asd (or *load-truename* *load-pathname*))
           (root (when asd (uiop:pathname-directory-pathname asd)))
           (cache (when root (probe-file (merge-pathnames "grovel-cache/grovel.cffi.lisp" root)))))
      `((:file "package"
               ;; #50: said before the grovel step fails on the missing ev.h.
         :perform (compile-op :before (o c)
                              (when (os-windows-p)
                                (error "event-backend-libev: libev does not run on Windows. Use event-backend-libuv."))))
        ;; $EVENT_PROTOCOL_NATIVE, native/ (overlay), lib/<os>-<arch>/
        ;; (checkout), then the system libev (CFFI's search, incl. Homebrew).
        (:native-library "ev" :versions ("4") :env "EVENT_PROTOCOL_NATIVE" :system t
         :if-feature (:not :windows))
        ,(if cache
             '(:file "grovel-cached" :pathname "../grovel-cache/grovel.cffi")
             '(cffi-grovel:grovel-file "grovel"))
        (:file "ffi")
        (:file "backend")
        (:file "submit")))
  :in-order-to ((test-op (test-op "event-backend-libev/tests")))
  ;; Native-library overlays: lib/<os>-<arch>/ per platform, derived from the
  ;; :native-library components. The grovel output folds into the same platform.
  :properties
  (:cl-repo
   (:provides ("event-backend-libev")
    :overlays
              ((:platform (:os "linux" :arch "amd64")
                :layers ((:role "cffi-grovel-output"
                          :files (("grovel/linux-amd64/grovel.cffi.lisp" . "grovel.cffi.lisp")))))
               (:platform (:os "linux" :arch "arm64")
                :layers ((:role "cffi-grovel-output"
                          :files (("grovel/linux-arm64/grovel.cffi.lisp" . "grovel.cffi.lisp")))))
               (:platform (:os "darwin" :arch "arm64")
                :layers ((:role "cffi-grovel-output"
                          :files (("grovel/darwin-arm64/grovel.cffi.lisp" . "grovel.cffi.lisp")))))))))

(defsystem "event-backend-libev/tests"
  :depends-on ("event-backend-libev" "event-protocol/conformance" (:version "rove" "0.15.1")
               (:version "rove-fixtures" "0.1.2"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "conformance")
               (:file "threads")
               ;; 0.2.4: DEFER runs in the order deferred (#31)
               (:file "defer-test")
               ;; 0.2.6: STOP before RUN is kept (#37)
               (:file "stop-test")
               ;; 0.3.0: closing a loop that is in RUN (#35)
               (:file "close-test")
               ;; 0.3.0: what a callback may do to its loop (#51, #52, #56)
               (:file "callback-test")
               (:file "submit-test"))
  :perform (test-op (o c)
                    (unless (symbol-call :event-backend-libev/tests :run-conformance)
                      (error "event-protocol/conformance failed against libev"))
                    (unless (symbol-call :rove :run-suite :event-backend-libev/tests)
                      (error "event-backend-libev/tests failed"))))
