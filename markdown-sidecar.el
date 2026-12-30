;;; markdown-sidecar.el --- Live GitHub-style Markdown preview beside your buffer -*- lexical-binding: t -*-

;; Copyright (C) 2026 Shinsuke Kurata

;; Author: Shinsuke Kurata
;; URL: https://github.com/kuratas/markdown-sidecar
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1"))
;; Keywords: convenience, hypermedia, text
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; `M-x markdown-sidecar' shows the current Markdown buffer the way GitHub
;; renders it, updated as you type and scrolled together with the buffer.
;; It uses an xwidget side window when available, a web browser otherwise.
;;
;; Emacs itself is the server: it pushes the text and scroll position to the
;; page, and preview.js renders them.  There is one preview, which follows the
;; selected Markdown buffer.  No temporary files are written.
;;
;; Node.js (npm) is needed once, to fetch the rendering libraries.

;;; Code:

(require 'cl-lib)
(require 'mailcap)
(require 'project)
(require 'seq)
(require 'url-util)

(defgroup markdown-sidecar nil
  "Live GitHub-style Markdown preview."
  :group 'text
  :prefix "markdown-sidecar-")

(defcustom markdown-sidecar-port 6428
  "Port of the preview server on 127.0.0.1.
A fixed port lets browser tabs reconnect after Emacs restarts.  If the port is
taken, a free one is used instead."
  :type 'natnum)

(defcustom markdown-sidecar-window-function #'selected-window
  "Function returning the window in which links from the preview open files."
  :type 'function)

(defcustom markdown-sidecar-code-font nil
  "Font family for code in the preview, or nil for GitHub's default fonts."
  :type '(choice (const :tag "GitHub default" nil) string))

(defcustom markdown-sidecar-base-font-size 14
  "Pixel size of the default font at which the pane is shown at 100%.
The embedded page ignores display scaling, so it is zoomed by the ratio of the
actual font size to this.  Lower it to enlarge the pane; nil disables zooming."
  :type '(choice (const :tag "No zoom" nil) number))

(defconst markdown-sidecar--dir
  (file-name-directory (or load-file-name buffer-file-name)))

(defvar markdown-sidecar--server nil)
(defvar markdown-sidecar--clients nil "Connections to the open pages.")
(defvar markdown-sidecar--buffer nil "The buffer being previewed.")
(defvar markdown-sidecar--sent nil "Last sent state, see `markdown-sidecar--state'.")
(defvar markdown-sidecar--timer nil)
(defvar markdown-sidecar--view nil "Buffer holding the embedded page.")
(defvar markdown-sidecar--hidden nil
  "Previous width of the pane while it is hidden, otherwise nil.")

;;; Sending

(defun markdown-sidecar--doc ()
  "Return the name identifying the current buffer to the page."
  (or buffer-file-name (buffer-name)))

(defun markdown-sidecar--state ()
  "Return (BUFFER TICK TOP-LINE AT-BOTTOM) for the previewed buffer."
  (let ((window (get-buffer-window markdown-sidecar--buffer t)))
    (with-current-buffer markdown-sidecar--buffer
      (save-restriction
        (widen)
        (list markdown-sidecar--buffer (buffer-chars-modified-tick)
              (line-number-at-pos (if window (window-start window) (point)))
              (and window (>= (window-end window) (point-max))))))))

(defun markdown-sidecar--push (&optional client)
  "Send what changed to every page, or everything to CLIENT only."
  (when (and markdown-sidecar--clients (buffer-live-p markdown-sidecar--buffer))
    (let* ((state (markdown-sidecar--state))
           (text (or client (not (equal (take 2 state) (take 2 markdown-sidecar--sent))))))
      (when (or text (not (equal state markdown-sidecar--sent)))
        (setq markdown-sidecar--sent state)
        (let ((message
               (with-current-buffer markdown-sidecar--buffer
                 `((line . ,(nth 2 state)) (bottom . ,(if (nth 3 state) t :false))
                   ,@(when text
                       `((doc . ,(markdown-sidecar--doc))
                         (name . ,(buffer-name))
                         (font . ,(or markdown-sidecar-code-font ""))
                         (text . ,(save-restriction
                                    (widen)
                                    (buffer-substring-no-properties (point-min) (point-max))))))))))
          (dolist (process (if client (list client) markdown-sidecar--clients))
            (ignore-errors
              (process-send-string
               process (concat "data: " (json-serialize message) "\n\n")))))))))

(defun markdown-sidecar--markdown-p (buffer)
  "Return non-nil if BUFFER is in a Markdown mode."
  (provided-mode-derived-p (buffer-local-value 'major-mode buffer)
                           '(markdown-ts-mode markdown-mode)))

(defun markdown-sidecar--update ()
  "Follow the selected buffer and send its changes."
  (setq markdown-sidecar--timer nil)
  (let ((buffer (window-buffer (selected-window))))
    (when (markdown-sidecar--markdown-p buffer)
      (setq markdown-sidecar--buffer buffer)))
  (markdown-sidecar--follow-window)
  (markdown-sidecar--push))

(defun markdown-sidecar--follow-window ()
  "Hide the pane when no Markdown is on display, and bring it back after."
  ;; Buffers shown while choosing a candidate are only temporary
  (when (and (buffer-live-p markdown-sidecar--view)
             (not (active-minibuffer-window))
             (not (frame-parent)))
    (let ((window (get-buffer-window markdown-sidecar--view))
          (markdown (seq-some (lambda (w)
                                (and (not (window-parameter w 'window-side))
                                     (markdown-sidecar--markdown-p (window-buffer w))))
                              (window-list nil 'nomini))))
      (cond ((and window (not markdown))
             (setq markdown-sidecar--hidden (window-total-width window))
             (delete-window window))
            ((and markdown markdown-sidecar--hidden (not window))
             (markdown-sidecar--show markdown-sidecar--hidden))))))

(defun markdown-sidecar--soon ()
  "Schedule an update."
  (unless markdown-sidecar--timer
    (setq markdown-sidecar--timer (run-with-timer 0.05 nil #'markdown-sidecar--update))))

(defun markdown-sidecar--add-client (process)
  "Register PROCESS as an open page, watching for changes from the first one."
  (push process markdown-sidecar--clients)
  (dolist (hook '(post-command-hook window-state-change-hook after-revert-hook))
    (add-hook hook #'markdown-sidecar--soon)))

(defun markdown-sidecar--remove-client (process)
  "Forget PROCESS, and stop watching for changes when no page is left."
  (setq markdown-sidecar--clients (delq process markdown-sidecar--clients))
  (unless markdown-sidecar--clients
    (dolist (hook '(post-command-hook window-state-change-hook after-revert-hook))
      (remove-hook hook #'markdown-sidecar--soon))))

;;; Receiving

(defun markdown-sidecar--respond (process status type body)
  "Answer PROCESS with STATUS and BODY of content type TYPE, then hang up."
  (ignore-errors
    (process-send-string
     process
     (concat (format "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\n"
                     status type (length body))
             "Connection: close\r\nCache-Control: no-cache\r\nX-Content-Type-Options: nosniff\r\n"
             "Content-Security-Policy: default-src 'self'; script-src 'self'; "
             "style-src 'self' 'unsafe-inline'; img-src * data:; media-src *; font-src 'self' data:\r\n\r\n"
             body)))
  (delete-process process))

(defun markdown-sidecar--send-file (process file)
  "Send the contents of FILE to PROCESS, or 404 if FILE is nil or unreadable."
  (if (and file (file-regular-p file) (file-readable-p file))
      (markdown-sidecar--respond
       process "200 OK"
       (pcase (file-name-extension file)
         ((or "js" "mjs") "text/javascript; charset=utf-8")
         ("css" "text/css; charset=utf-8")
         ("html" "text/html; charset=utf-8")
         (ext (or (mailcap-extension-to-mime (or ext "")) "application/octet-stream")))
       (with-temp-buffer
         (set-buffer-multibyte nil)
         (insert-file-contents-literally file)
         (buffer-string)))
    (markdown-sidecar--respond process "404 Not Found" "text/plain" "")))

(defun markdown-sidecar--inside (path dir)
  "Expand PATH from DIR, or return nil if that is outside DIR."
  (let ((file (expand-file-name path dir)))
    (and (file-in-directory-p file dir) file)))

(defun markdown-sidecar--resolve (path)
  "Return the file that PATH in the document refers to.
A leading slash means the project root.  Return nil outside the project."
  (with-current-buffer markdown-sidecar--buffer
    (let ((root (if-let* ((project (project-current)))
                    (project-root project)
                  default-directory)))
      (markdown-sidecar--inside
       (if (string-prefix-p "/" path) (concat "." path) (expand-file-name path)) root))))

(defun markdown-sidecar--handle (process method path args)
  "Answer the request METHOD PATH from PROCESS with query ARGS."
  (pcase (cons method path)
    ('("GET" . "/")
     (markdown-sidecar--send-file process (expand-file-name "index.html" markdown-sidecar--dir)))
    ('("GET" . "/preview.js")
     (markdown-sidecar--send-file process (expand-file-name "preview.js" markdown-sidecar--dir)))
    ((and `("GET" . ,_) (guard (string-prefix-p "/lib/" path)))
     (markdown-sidecar--send-file
      process (markdown-sidecar--inside
               (substring path 5) (expand-file-name "node_modules" markdown-sidecar--dir))))
    ('("GET" . "/events")
     (process-send-string process (concat "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                                          "Cache-Control: no-cache\r\n\r\nretry: 1000\n\n"))
     (markdown-sidecar--add-client process)
     (markdown-sidecar--push process))
    ;; Ignore requests a page sent before it switched to the current document
    ((guard (not (and (buffer-live-p markdown-sidecar--buffer)
                      (equal (alist-get "doc" args nil nil #'equal)
                             (with-current-buffer markdown-sidecar--buffer
                               (markdown-sidecar--doc))))))
     (markdown-sidecar--respond process "409 Conflict" "text/plain" ""))
    ('("GET" . "/file")
     (let ((file (markdown-sidecar--resolve (alist-get "p" args "" nil #'equal))))
       ;; Hand out nothing but images and videos
       (markdown-sidecar--send-file
        process (and file
                     (string-match-p "\\`\\(image\\|video\\)/"
                                     (or (mailcap-extension-to-mime
                                          (or (file-name-extension file) ""))
                                         ""))
                     file))))
    (`("POST" . ,_)
     (markdown-sidecar--respond process "204 No Content" "text/plain" "")
     (let ((line (string-to-number (alist-get "line" args "1" nil #'equal)))
           (window (get-buffer-window markdown-sidecar--buffer t)))
       (pcase path
         ("/scroll" (when window (markdown-sidecar--scroll window line)))
         ("/jump" (when window
                    (select-window window)
                    (goto-char (point-min))
                    (forward-line (1- line))))
         ("/open" (when-let* ((file (markdown-sidecar--resolve
                                     (alist-get "p" args "" nil #'equal)))
                              ((file-exists-p file)))
                    (select-window (funcall markdown-sidecar-window-function))
                    (find-file file)
                    (markdown-sidecar--soon))))))
    (_ (markdown-sidecar--respond process "404 Not Found" "text/plain" ""))))

(defun markdown-sidecar--scroll (window line)
  "Scroll WINDOW so that LINE is at the top."
  (with-selected-window window
    (let ((start (save-excursion (goto-char (point-min)) (forward-line (1- line)) (point))))
      (set-window-start window start)
      (when (< (point) start) (goto-char start))
      (redisplay)
      (unless (pos-visible-in-window-p (point) window)
        (goto-char (window-start window)))))
  ;; Do not echo this movement back to the page
  (setq markdown-sidecar--sent (markdown-sidecar--state)))

(defun markdown-sidecar--filter (process chunk)
  "Collect CHUNK from PROCESS and handle the request once it is complete."
  (let ((request (concat (process-get process 'request) chunk)))
    (process-put process 'request request)
    (when-let* ((end (string-search "\r\n\r\n" request)))
      (process-put process 'request nil)
      (let* ((lines (split-string (substring request 0 end) "\r\n"))
             (words (split-string (car lines) " "))
             (header (lambda (name)
                       (seq-some (lambda (l) (and (string-prefix-p (concat name ": ") l t)
                                                  (substring l (+ 2 (length name)))))
                                 (cdr lines))))
             (host (format "127.0.0.1:%d" (process-contact markdown-sidecar--server :service)))
             (url (split-string (or (nth 1 words) "/") "?")))
        ;; Keep pages of other sites from reading the text or driving Emacs
        (if (and (equal (funcall header "Host") host)
                 (or (equal (car words) "GET")
                     (equal (funcall header "Origin") (concat "http://" host))))
            (markdown-sidecar--handle
             process (car words) (url-unhex-string (car url))
             (mapcar (lambda (pair)
                       (cons (car pair) (decode-coding-string (or (cadr pair) "") 'utf-8)))
                     (url-parse-query-string (string-replace "+" "%20" (or (cadr url) "")))))
          (markdown-sidecar--respond process "403 Forbidden" "text/plain" ""))))))

(defun markdown-sidecar--start ()
  "Start the server unless it is running."
  (unless (process-live-p markdown-sidecar--server)
    (cl-flet ((listen (port)
                (make-network-process
                 :name "markdown-sidecar" :server t :host "127.0.0.1" :service port :family 'ipv4
                 :coding 'binary :noquery t :filter #'markdown-sidecar--filter
                 :sentinel (lambda (process _)
                             (unless (process-live-p process)
                               (markdown-sidecar--remove-client process))))))
      (setq markdown-sidecar--server
            (condition-case nil (listen markdown-sidecar-port) (file-error (listen t)))))))

(defun markdown-sidecar--url ()
  "Return the address of the preview."
  (format "http://127.0.0.1:%d/" (process-contact markdown-sidecar--server :service)))

;;; Displaying

(declare-function xwidget-webkit-new-session "xwidget")
(declare-function set-xwidget-query-on-exit-flag "xwidget.c")
(declare-function xwidget-at "xwidget")
(declare-function xwidget-webkit-goto-uri "xwidget.c")
(declare-function xwidget-webkit-zoom "xwidget.c")

(defvar-keymap markdown-sidecar-view-mode-map
  :doc "Keymap of the preview pane."
  "q" #'markdown-sidecar)

(define-minor-mode markdown-sidecar-view-mode
  "Minor mode of the preview pane."
  :interactive nil
  (setq-local header-line-format nil mode-line-format nil tab-line-format nil
              cursor-type nil left-fringe-width 0 right-fringe-width 0
              left-margin-width 0 right-margin-width 0))

(defun markdown-sidecar--embed ()
  "Show the page in a side window."
  (require 'xwidget)
  (let ((window (selected-window)))
    (save-window-excursion
      (xwidget-webkit-new-session (concat (markdown-sidecar--url) "?pane"))
      (setq markdown-sidecar--view (current-buffer)))
    (with-current-buffer markdown-sidecar--view
      (let ((xwidget (xwidget-at (point-min))))
        (set-xwidget-query-on-exit-flag xwidget nil)
        (when markdown-sidecar-base-font-size
          (xwidget-webkit-zoom
           xwidget (- (/ (aref (font-info (face-font 'default)) 2)
                         (float markdown-sidecar-base-font-size))
                      1))))
      (markdown-sidecar-view-mode))
    (markdown-sidecar--show 0.5)
    (select-window window)))

(defun markdown-sidecar--show (width)
  "Show the pane with WIDTH."
  (setq markdown-sidecar--hidden nil)
  (display-buffer-in-side-window
   markdown-sidecar--view `((side . right) (window-width . ,width) (dedicated . t))))

(defun markdown-sidecar--close ()
  "Close the pane."
  (when-let* ((window (get-buffer-window markdown-sidecar--view t))) (delete-window window))
  ;; A page whose buffer is merely killed keeps running and reconnects
  (with-current-buffer markdown-sidecar--view
    (xwidget-webkit-goto-uri (xwidget-at (point-min)) "about:blank"))
  (kill-buffer markdown-sidecar--view)
  (setq markdown-sidecar--hidden nil)
  ;; Pages in a browser reconnect by themselves
  (dolist (process markdown-sidecar--clients)
    (delete-process process)
    (markdown-sidecar--remove-client process)))

(defun markdown-sidecar--installed-p ()
  "Return non-nil if the rendering libraries match package-lock.json."
  (not (file-newer-than-file-p
        (expand-file-name "package-lock.json" markdown-sidecar--dir)
        (expand-file-name "node_modules/.package-lock.json" markdown-sidecar--dir))))

(defun markdown-sidecar--install (callback)
  "Fetch the rendering libraries, then call CALLBACK."
  (when (process-live-p (get-process "markdown-sidecar-install"))
    (user-error "Still fetching the preview libraries"))
  (unless (executable-find "npm")
    (user-error "The first preview needs npm (Node.js) to fetch its libraries"))
  (message "Fetching the preview libraries...")
  (let ((default-directory markdown-sidecar--dir))
    (make-process
     :name "markdown-sidecar-install" :buffer "*markdown-sidecar-install*" :noquery t
     :command '("npm" "ci" "--ignore-scripts" "--no-fund" "--no-audit")
     :sentinel (lambda (process _)
                 (unless (process-live-p process)
                   (if (and (eq (process-status process) 'exit)
                            (zerop (process-exit-status process)))
                       (funcall callback)
                     (message "Fetching failed, see *markdown-sidecar-install*")))))))

(defun markdown-sidecar-active-p ()
  "Return non-nil if the preview pane is on display.
A preview in a web browser does not count."
  (and (buffer-live-p markdown-sidecar--view)
       (get-buffer-window markdown-sidecar--view t)
       t))

;;;###autoload
(defun markdown-sidecar (&optional browser)
  "Toggle the live preview of the current Markdown buffer.
The preview then follows your edits, scrolling, and buffer switches.  Without
xwidget support it opens in a web browser, once.  With prefix argument BROWSER,
always open it in a web browser."
  (interactive "P")
  (if (and (not browser) (markdown-sidecar-active-p))
      (markdown-sidecar--close)
    (let ((buffer (cond ((markdown-sidecar--markdown-p (current-buffer)) (current-buffer))
                        ((buffer-live-p markdown-sidecar--buffer) markdown-sidecar--buffer)
                        (t (user-error "Not a Markdown buffer")))))
      (if (markdown-sidecar--installed-p)
          (markdown-sidecar--open buffer browser)
        (markdown-sidecar--install
         (lambda () (when (buffer-live-p buffer) (markdown-sidecar--open buffer browser))))))))

(defun markdown-sidecar--open (buffer browser)
  "Preview BUFFER, in a web browser if BROWSER is non-nil."
  (markdown-sidecar--start)
  (setq markdown-sidecar--buffer buffer)
  (cond (browser (browse-url (markdown-sidecar--url)))
        ((and (display-graphic-p) (featurep 'xwidget-internal))
         (when (buffer-live-p markdown-sidecar--view) (markdown-sidecar--close))
         (markdown-sidecar--embed))
        (markdown-sidecar--clients
         (markdown-sidecar--push)
         (message "The preview is already open"))
        (t (browse-url (markdown-sidecar--url)))))

(provide 'markdown-sidecar)
;;; markdown-sidecar.el ends here
