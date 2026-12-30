;;; markdown-sidecar-test.el --- Tests -*- lexical-binding: t -*-

;; Run: emacs --batch -L . -l test/markdown-sidecar-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'markdown-sidecar)

(defvar sidecar-test-port nil)

(defun sidecar-test-connect (method path headers)
  "Send a request and return the process; the reply collects in its buffer."
  (let ((process (make-network-process
                  :name "client" :buffer (generate-new-buffer " *client*")
                  :host "127.0.0.1" :service sidecar-test-port
                  :coding 'binary :noquery t :sentinel #'ignore)))
    (process-send-string
     process (concat method " " path " HTTP/1.1\r\n"
                     (mapconcat (lambda (h) (concat h "\r\n")) headers) "\r\n"))
    process))

(defun sidecar-test-wait (predicate)
  (with-timeout (5 (ert-fail "Timed out"))
    (while (not (funcall predicate)) (accept-process-output nil 0.02))))

(defun sidecar-test-reply (process)
  (with-current-buffer (process-buffer process) (buffer-string)))

(defun sidecar-test-status (method path &rest headers)
  (let ((process (sidecar-test-connect method path headers)))
    (sidecar-test-wait (lambda () (not (process-live-p process))))
    (substring (sidecar-test-reply process) 9 12)))

(defmacro sidecar-test-with-server (&rest body)
  "Run BODY with `host', `origin', `root' and `doc' bound, previewing root/a.md."
  `(let* ((top (file-truename (make-temp-file "sidecar" t)))
          (root (file-name-as-directory (expand-file-name "project" top)))
          (project-find-functions (list (lambda (_) (cons 'transient root))))
          (markdown-sidecar-port t)
          (markdown-sidecar--server nil)
          (markdown-sidecar--clients nil)
          (buffer nil))
     (unwind-protect
         (progn
           (make-directory root)
           (dolist (file '("project/a.md" "project/in.png" "project/note.txt" "out.png"))
             (write-region "x" nil (expand-file-name file top) nil 'quiet))
           (make-symbolic-link (expand-file-name "out.png" top) (expand-file-name "link.png" root))
           (setq buffer (find-file-noselect (expand-file-name "a.md" root)))
           (setq markdown-sidecar--buffer buffer)
           (markdown-sidecar--start)
           (setq sidecar-test-port (process-contact markdown-sidecar--server :service))
           (let* ((host (format "Host: 127.0.0.1:%d" sidecar-test-port))
                  (origin (format "Origin: http://127.0.0.1:%d" sidecar-test-port))
                  (doc (url-hexify-string (buffer-file-name buffer))))
             (ignore host origin doc)
             ,@body))
       (mapc #'delete-process markdown-sidecar--clients)
       (delete-process markdown-sidecar--server)
       (when buffer (kill-buffer buffer))
       (delete-directory top t))))

(ert-deftest sidecar-test-foreign-requests ()
  (sidecar-test-with-server
   (should (equal "200" (sidecar-test-status "GET" "/" host)))
   (should (equal "403" (sidecar-test-status "GET" "/" "Host: evil.example")))
   (should (equal "403" (sidecar-test-status "GET" "/")))
   (let ((path (format "/jump?doc=%s&line=1" doc)))
     (should (equal "204" (sidecar-test-status "POST" path host origin)))
     (should (equal "403" (sidecar-test-status "POST" path host)))
     (should (equal "403" (sidecar-test-status "POST" path host "Origin: http://evil.example"))))))

(ert-deftest sidecar-test-files ()
  (sidecar-test-with-server
   (cl-flet ((file (p) (sidecar-test-status "GET" (format "/file?doc=%s&p=%s" doc p) host)))
     (should (equal "200" (file "in.png")))
     (should (equal "200" (file "/in.png")))
     (should (equal "404" (file "note.txt")))
     (should (equal "404" (file "../out.png")))
     (should (equal "404" (file "%2e%2e%2fout.png")))
     (should (equal "404" (file "link.png"))))
   (should (equal "409" (sidecar-test-status "GET" "/file?doc=other&p=in.png" host)))
   (should (equal "404" (sidecar-test-status "GET" "/lib/../markdown-sidecar.el" host)))
   (should (equal "404" (sidecar-test-status "GET" "/lib/%2e%2e/markdown-sidecar.el" host)))))

(ert-deftest sidecar-test-hooks-last-only-while-a-page-is-open ()
  (sidecar-test-with-server
   (should-not (memq #'markdown-sidecar--soon (default-value 'post-command-hook)))
   (let ((page (sidecar-test-connect "GET" "/events" (list host))))
     (sidecar-test-wait (lambda () (string-search "\"text\":\"x\"" (sidecar-test-reply page))))
     (should (memq #'markdown-sidecar--soon (default-value 'post-command-hook)))
     (delete-process page)
     (sidecar-test-wait (lambda () (null markdown-sidecar--clients)))
     (should-not (memq #'markdown-sidecar--soon (default-value 'post-command-hook))))))

;;; markdown-sidecar-test.el ends here
