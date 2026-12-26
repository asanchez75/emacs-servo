;;; servo.el --- Text browser with real CSS layout, using Servo -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Adam Sanchez
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: hypermedia, web

;;; Commentary:

;; `M-x servo' loads a page in a headless Servo (JavaScript included), lays it
;; out on a grid of character cells (servo-layout.el), and shows the result as
;; plain text with live links.  It works in terminal and graphical Emacs.
;;
;; Emacs talks to Servo over WebDriver on a loopback port.  Run install.sh once
;; to fetch Servo.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'url)
(require 'url-http)
(require 'servo-layout)

(defgroup servo nil
  "Text browser with real CSS layout, using Servo."
  :group 'hypermedia)

(defconst servo--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(defcustom servo-program
  (expand-file-name "vendor/servo/servoshell" servo--dir)
  "Path of the servoshell executable."
  :type 'file)

(defcustom servo-search-prefix "https://html.duckduckgo.com/html/?q="
  "Prefix used to search when the input does not look like a URL."
  :type 'string)

(defcustom servo-max-wait 6
  "Longest time, in seconds, to wait for page scripts to settle after loading."
  :type 'number)

(defcustom servo-timeout 45
  "Seconds to wait for one answer from Servo."
  :type 'number)

(defcustom servo-min-columns 40
  "Never lay out a page narrower than this many columns."
  :type 'integer)

(defcustom servo-chrome-sites '("landportal.org" "google.com")
  "Sites, with their subdomains, shown through Chrome instead of Servo.
See servo-chrome.el."
  :type '(repeat string))

(defcustom servo-chrome-stay t
  "Whether to keep using Chrome once a page is shown through it.
Then Emacs and the Chrome tab stay on the same page, whatever site it leads
to, until you press \\<servo-mode-map>\\[servo-use-chrome] again.  If nil, only `servo-chrome-sites' use Chrome."
  :type 'boolean)

(defcustom servo-hint-keys "sadfjklewcmpgh"
  "Letters used to label links by \\<servo-mode-map>\\[servo-hint-follow], best first."
  :type 'string)

(defcustom servo-frames 'page
  "Which boxes of a page are drawn with lines around them."
  :type '(choice (const :tag "Those the page gives a border" page)
                 (const :tag "Every box that holds several things" all)
                 (const :tag "None" none)))

(defface servo-frame '((t :inherit shadow))
  "Face for the lines around boxes.")

(defface servo-link '((t :inherit link :underline t))
  "Face for links.  Underlined whatever the theme does with `link'.")

(defface servo-heading '((t :inherit bold))
  "Face for page headings.  Not underlined, so as not to look like a link.")

(defface servo-field
  '((((class color) (min-colors 88) (background light)) :background "gray88")
    (((class color) (min-colors 88) (background dark)) :background "gray28"))
  "Face for form fields.")

(defface servo-button '((t :inherit (bold servo-field)))
  "Face for buttons.")

;;; Servo process and WebDriver

(defconst servo--cell-width 10)
(defvar servo--process nil)
(defvar servo--port nil)
(defvar servo--session nil "WebDriver session id, once ready.")
(defvar servo--generation 0
  "Incremented for each new operation; answers to older ones are ignored.")
(defvar servo--busy nil "Description of the running operation, or nil.")

(defun servo--free-port ()
  "Return a TCP port that is free on the loopback interface."
  (let ((p (make-network-process :name "servo-port" :server t :noquery t
                                 :host "127.0.0.1" :service t :family 'ipv4)))
    (unwind-protect (process-contact p :service)
      (delete-process p))))

(defun servo--listen-addresses (port)
  "Return the hex local addresses on which PORT is listening."
  (let ((suffix (format ":%04X" port)) found)
    (dolist (file '("/proc/net/tcp" "/proc/net/tcp6") found)
      (when (file-readable-p file)
        (with-temp-buffer
          (insert-file-contents file)
          (forward-line 1)
          (while (not (eobp))
            (let ((f (split-string (buffer-substring (point) (line-end-position)))))
              (when (and (string-suffix-p suffix (nth 1 f)) (equal (nth 3 f) "0A"))
                (push (string-remove-suffix suffix (nth 1 f)) found)))
            (forward-line 1)))))))

(defun servo--loopback-p (hex)
  "Non-nil if HEX, an address from /proc/net/tcp, is a loopback address."
  (member hex '("0100007F" "00000000000000000000000001000000")))

(defvar servo--chrome nil "Non-nil if the current page is shown through Chrome.")
(declare-function servo-chrome--open "servo-chrome")
(declare-function servo-chrome--script "servo-chrome")
(declare-function servo-chrome--close "servo-chrome")

(defvar servo--problem nil "Why the last operation failed, or nil.")

(defun servo--fail (format &rest arguments)
  "Note and show the problem that FORMAT and ARGUMENTS describe."
  (setq servo--problem (apply #'format format arguments))
  (message "%s" servo--problem))

(defun servo--through-chrome-p (url)
  "Non-nil if URL is to be shown through Chrome."
  (and (string-match-p "\\`https?:" url)
       (or (and servo--chrome servo-chrome-stay) (servo--chrome-site-p url))))

(defun servo--chrome-site-p (url)
  "Non-nil if URL belongs to one of `servo-chrome-sites'."
  (and (string-match-p "\\`https?:" url)
       (let ((host (downcase (or (url-host (url-generic-parse-url url)) ""))))
         (cl-some (lambda (site) (or (equal host site) (string-suffix-p (concat "." site) host)))
                  servo-chrome-sites))))

(defconst servo--robot-check-titles
  (concat "\\`\\(Just a moment\\|Un instant\\|Un momento\\|Um momento\\|"
          "Nur einen Moment\\|Einen Moment\\)\\(\\.\\.\\.\\|…\\)\\'")
  "Titles of Cloudflare's robot check, in several languages.")

(defun servo--robot-check-p (title url)
  "Non-nil if TITLE or URL shows that a page is a robot check."
  (or (string-match-p servo--robot-check-titles (string-trim (or title "")))
      (string-match-p "\\`https?://[^/]*\\.google\\.[^/]+/sorry/" (or url ""))))

(defun servo-kill ()
  "Stop the Servo process, and close the tab used in Chrome."
  (interactive)
  (cl-incf servo--generation)
  (when (featurep 'servo-chrome) (servo-chrome--close))
  (setq servo--chrome nil)
  (servo-layout-stop)
  (let ((process servo--process))
    ;; Forget the process first, so that its sentinel stays quiet.
    (setq servo--process nil servo--session nil)
    (when (process-live-p process) (delete-process process)))
  (servo--set-busy nil))

(defun servo--sentinel (process _event)
  "Report the unexpected end of PROCESS."
  (when (and (eq process servo--process) (not (process-live-p process)))
    (setq servo--process nil servo--session nil)
    (cl-incf servo--generation)
    (servo--set-busy nil)
    (message (if (= (process-exit-status process) 127) ; The dynamic loader gave up.
                 "Servo needs system libraries that are missing; see Install in README.md"
               "Servo stopped unexpectedly; press g to restart it and reload"))))

(defun servo--start ()
  "Start servoshell."
  (let ((shim (expand-file-name "vendor/localbind.so" servo--dir)))
    (unless (and (file-executable-p servo-program) (file-exists-p shim))
      (user-error "Servo is not installed; run %s"
                  (expand-file-name "install.sh" servo--dir)))
    (setq servo--port (servo--free-port)
          servo--session nil)
    (let ((process-environment (cons (concat "LD_PRELOAD=" shim) process-environment))
          (default-directory temporary-file-directory))
      (setq servo--process
            (make-process
             :name "servo" :buffer nil :noquery t :connection-type 'pipe
             :filter #'ignore :sentinel #'servo--sentinel
             :command (list servo-program "--headless" "--temporary-storage"
                            (format "--webdriver=%d" servo--port)
                            "--user-stylesheet" (expand-file-name "cell.css" servo--dir)
                            "--window-size=1000x1000" "about:blank"))))))

(defun servo--request (method path body callback &optional on-error)
  "Send BODY as JSON to WebDriver PATH using METHOD.
Call CALLBACK with the answer, unless a newer operation has started.
On failure call ON-ERROR with a message, or show the message."
  (let* ((generation servo--generation)
         (timer nil) (done nil) (connection nil)
         (fail (lambda (text)
                 (if on-error (funcall on-error text)
                   (servo--set-busy nil)
                   (servo--fail "Servo: %s" text))))
         (url-request-method method)
         (url-request-extra-headers '(("Content-Type" . "application/json")))
         (url-request-data (encode-coding-string (json-serialize body) 'utf-8))
         (url-proxy-services nil)
         ;; One connection serves all requests.
         (url-http-attempt-keepalives t)
         (url-mime-accept-string "application/json"))
    (setq timer
          (run-at-time
           servo-timeout nil
           (lambda ()
             (unless done
               (setq done t)
               (when (buffer-live-p connection)
                 (let ((p (get-buffer-process connection)))
                   (when p (set-process-sentinel p #'ignore) (delete-process p)))
                 (kill-buffer connection))
               (when (= generation servo--generation)
                 ;; A stuck Servo would also block the next request.
                 (servo-kill)
                 (servo--fail "Servo: no answer after %ss, stopped it (E: eww, &: browser)"
                          servo-timeout))))))
    (setq connection
          (url-retrieve
           (format "http://127.0.0.1:%d%s" servo--port path)
           (lambda (status)
             (let ((buffer (current-buffer)) answer)
               (cancel-timer timer)
               (setq answer
                     (condition-case err
                         (progn
                           (goto-char (point-min))
                           (unless (re-search-forward "\r?\n\r?\n" nil t)
                             (error "%S" (or (plist-get status :error) "empty answer")))
                           (gethash "value"
                                    (json-parse-string
                                     (decode-coding-string
                                      (buffer-substring-no-properties (point) (point-max)) 'utf-8)
                                     :null-object nil :false-object nil)))
                       (error (cons 'failed (error-message-string err)))))
               (kill-buffer buffer)
               (when (and (not done) (= generation servo--generation))
                 (setq done t)
                 (cond ((eq (car-safe answer) 'failed) (funcall fail (cdr answer)))
                       ((and (hash-table-p answer) (gethash "error" answer))
                        (funcall fail (format "%s: %s" (gethash "error" answer)
                                              (truncate-string-to-width
                                               (or (gethash "message" answer) "") 200))))
                       (t (funcall callback answer))))))
           nil t t))))

(defun servo--command (path body callback &optional on-error)
  "POST BODY to PATH in the current session; see `servo--request'."
  (servo--request "POST" (format "/session/%s%s" servo--session path)
                  body callback on-error))

(defun servo--script (script callback &rest args)
  "Run SCRIPT in the page with ARGS and call CALLBACK with its value."
  (servo--run script args callback))

(defun servo--run (script args callback &optional on-error)
  "Run SCRIPT in the page with the list ARGS and call CALLBACK with its value.
ON-ERROR is as for `servo--request'."
  (if servo--chrome (servo-chrome--script script args callback on-error)
    (servo--command "/execute/sync" `(:script ,script :args ,(vconcat args))
                    callback on-error)))

(defun servo--later (seconds function)
  "Call FUNCTION after SECONDS unless a newer operation has started."
  (let ((generation servo--generation))
    (run-at-time seconds nil
                 (lambda () (when (= generation servo--generation)
                              (funcall function))))))

(defun servo--with-session (callback)
  "Call CALLBACK once a Servo session is ready, starting Servo if needed."
  (if (and servo--session (process-live-p servo--process))
      (funcall callback)
    (when (process-live-p servo--process)
      ;; Startup was interrupted; begin again from a known state.
      (let ((old servo--process))
        (setq servo--process nil)
        (delete-process old)))
    (servo--start)
    (servo--await-port callback (+ (float-time) 15))))

(defun servo--await-port (callback deadline)
  "Wait until Servo listens, then open a session and call CALLBACK.
Give up at DEADLINE.  Refuse to go on if the port is not loopback-only."
  (let ((addresses (servo--listen-addresses servo--port)))
    (cond
     ((and addresses (not (cl-every #'servo--loopback-p addresses)))
      (servo-kill)
      (servo--fail "Servo: control port was reachable from the network, stopped it"))
     (addresses
      (servo--request
       "POST" "/session" `(:capabilities ,(make-hash-table))
       (lambda (answer)
         (setq servo--session (gethash "sessionId" answer))
         (funcall callback))))
     ((> (float-time) deadline)
      (servo-kill)
      (servo--fail "Servo: did not start"))
     (t (servo--later 0.05 (lambda () (servo--await-port callback deadline)))))))

;;; Page state

(defvar-local servo-url nil "Address of the page shown.")
(defvar-local servo--requested-url nil "Last address asked for, loaded or not.")
(defvar-local servo--title "")
(defvar-local servo--columns nil "Width used for the current layout.")
(defvar-local servo--links nil
  "Vector of what can be activated: an address, or a hash table for a control.")
(defvar-local servo--token nil "Identifies the document that was laid out.")
(defvar-local servo--origin nil
  "Entry (URL . ITEM) for the page a form or button was used on, or nil.
If the address changes afterwards, this goes into the history.")
(defvar-local servo--link-positions nil "Vector: link index -> first position.")
(defvar-local servo--item-positions nil "Vector: item index -> position.")
(defvar-local servo--anchors nil "Hash table: in-page address -> item index.")
(defvar-local servo--back nil "List of (URL . ITEM) behind this page.")
(defvar-local servo--forward nil "List of (URL . ITEM) ahead of this page.")
(defvar-local servo--resize-timer nil)

(defun servo--buffer ()
  "Return the browser buffer, creating it if needed."
  (with-current-buffer (get-buffer-create "*servo*")
    (unless (derived-mode-p 'servo-mode) (servo-mode))
    (current-buffer)))

(defun servo--set-busy (text)
  "Show TEXT as the current activity, or nothing if nil."
  (setq servo--busy text)
  (force-mode-line-update t))

(defun servo--wanted-columns ()
  "Return the layout width for the browser window."
  (let ((window (get-buffer-window (servo--buffer) t)))
    (max servo-min-columns
         (1- (if window (window-max-chars-per-line window) (frame-width))))))

(defun servo--item-at-point ()
  "Return the index of the item at or after point."
  (or (get-text-property (point) 'servo-item)
      (let ((next (next-single-property-change (point) 'servo-item)))
        (and next (get-text-property next 'servo-item)))
      0))

;;; Loading

(defconst servo--state-script
  "return document.readyState + ' ' + performance.timeOrigin + location.href + ' ' + document.getElementsByTagName('*').length + ' ' + (document.body ? document.body.textContent.length : 0)"
  "Script giving a cheap summary that changes when the page content does.")

(defvar servo-watch-delays '(0.6 1 2)
  "Pauses, in seconds, between checks for late changes to a loaded page.")

(defun servo--load (url &optional item)
  "Load URL, then move point to ITEM, or to the address fragment."
  (cl-incf servo--generation)
  (setq servo--problem nil)
  (with-current-buffer (servo--buffer)
    (setq servo--origin nil
          servo--requested-url url))
  (servo--set-busy (format "Loading %s" url))
  (let ((show (lambda (&rest _)
                (servo--refresh item servo-watch-delays))))
    (if (setq servo--chrome (servo--through-chrome-p url))
        (progn
          (require 'servo-chrome)
          (servo--resize (lambda () (servo-chrome--open url show))))
      (servo--with-session
       (lambda ()
         (servo--resize
          (lambda () (servo--command "/url" `(:url ,url) show))))))))

(defun servo--resize (callback)
  "Give the page the width of the Emacs window, then call CALLBACK."
  (let* ((columns (servo--wanted-columns))
         (done (lambda (_)
                 (with-current-buffer (servo--buffer)
                   (setq servo--columns columns))
                 (funcall callback))))
    ;; In Chrome the width is applied while measuring; see servo-chrome.el.
    (if servo--chrome (funcall done nil)
      (servo--command
       "/window/rect" `(:width ,(* columns servo--cell-width) :height 1000) done))))

(defun servo--settle (deadline previous callback)
  "Call CALLBACK with the state once the page stops changing, or at DEADLINE.
PREVIOUS is the last observed state."
  (servo--script
   servo--state-script
   (lambda (state)
     (if (or (and (equal state previous) (string-prefix-p "complete" state))
             (> (float-time) deadline))
         (funcall callback state)
       (servo--later
        0.3 (lambda () (servo--settle deadline state callback)))))))

(defvar servo--snapshot-script
  (with-temp-buffer
    (insert-file-contents (expand-file-name "snapshot.js" servo--dir))
    (buffer-string)))

(defun servo--watch (state delays)
  "Refresh the text if the page changes from STATE; check after each of DELAYS."
  (when delays
    (servo--later
     (car delays)
     (lambda ()
       (servo--run
        servo--state-script nil
        (lambda (new)
          (cond ((equal new state) (servo--watch state (cdr delays)))
                ((servo--occupied-p)
                 (servo--watch state (cdr delays)))
                (t (servo--extract
                    (servo--place)
                    (lambda () (servo--watch new (cdr delays)))))))
        #'ignore)))))

(defvar servo--hinting nil "Non-nil while links are labelled.")

(defun servo--occupied-p ()
  "Non-nil if redrawing the page now would disturb the user.
That is while something is selected, searched, typed or chosen by its label."
  (or servo--hinting
      (active-minibuffer-window)
      (with-current-buffer (servo--buffer)
        (or (region-active-p) isearch-mode))
      ;; A large text field being filled in.
      (cl-some (lambda (window)
                 (with-current-buffer (window-buffer window)
                   (bound-and-true-p string-edit-mode)))
               (window-list))))

(defun servo--refresh (place delays &optional then)
  "Show what the browser shows now, once it settles, with point at PLACE.
Call THEN, and check for later changes after each of DELAYS.  If the address
is new, the page of `servo--origin' goes to the history."
  (servo--settle
   (+ (float-time) servo-max-wait) nil
   (lambda (state)
     (servo--extract place (lambda ()
                             (when then (funcall then))
                             (servo--watch state delays))))))

(defun servo--place ()
  "Return the reading place: (ITEM . LINES-BELOW-WINDOW-START), or `top'."
  (with-current-buffer (servo--buffer)
    (let* ((window (get-buffer-window nil t))
           (start (if window (window-start window) (point-min)))
           (point (if window (window-point window) (point))))
      (if (and (= start (point-min)) (= point (point-min)))
          'top
        (save-excursion
          (goto-char point)
          (cons (servo--item-at-point)
                (if (< point start) 3 (count-lines start (line-beginning-position)))))))))

(defun servo--base-url (url)
  "Return URL without its fragment."
  (car (split-string url "#")))

(defun servo--extract (item &optional then)
  "Record the page in the browser, lay it out and show it, with point at ITEM.
ITEM is an index, a value of `servo--place', or nil for the place the
address asks for.  Finally call THEN."
  (servo--script
   servo--snapshot-script
   (lambda (snapshot) (servo--lay-out snapshot item then))))

(defun servo--lay-out (snapshot item &optional then)
  "Lay out SNAPSHOT, or the last one if nil, and show it.
ITEM and THEN are as for `servo--extract'."
  (let ((generation servo--generation))
    (servo-layout-request
     snapshot (with-current-buffer (servo--buffer) servo--columns) servo-frames
     (lambda (page)
       (when (= generation servo--generation)
         (servo--set-busy nil)
         (if (gethash "error" page)
             (servo--fail "Servo: %s" (gethash "error" page))
           (servo--show page item)
           (when then (funcall then))))))))

(defun servo--show (page item)
  "Show PAGE, an answer of the layout program, with point at ITEM."
  (with-current-buffer (servo--buffer)
    (when (and servo--origin
               (not (equal (servo--base-url (gethash "url" page))
                           (servo--base-url (car servo--origin)))))
      (push servo--origin servo--back)
      (setq servo--forward nil servo--origin nil item nil))
    (servo--render page)
    (let* ((target (gethash "target" page))
           (item (or item (and (>= target 0) target) 'top)))
      (servo--goto-item (if (consp item) (car item) item)
                        (if (consp item) (cdr item) 3))))
  (when (servo--robot-check-p (gethash "title" page) (gethash "url" page))
    (servo--fail "This site wants a robot check that Servo cannot pass.  Press C to use Chrome")))

(defun servo--goto-item (item &optional lines)
  "Move to ITEM, an index or `top', in every window showing the page.
Leave LINES lines (default 3) visible above it."
  (let* ((n (length servo--item-positions))
         (top (or (eq item 'top) (zerop n)))
         (pos (or (and (not top) (aref servo--item-positions (min item (1- n))))
                  (point-min)))
         (start (save-excursion
                  (goto-char pos)
                  (forward-line (if top 0 (- (or lines 3))))
                  (point))))
    (goto-char pos)
    (dolist (w (get-buffer-window-list nil nil t))
      (set-window-point w pos)
      (set-window-hscroll w 0)
      (set-window-start w start))))

;;; Rendering

(defvar-keymap servo-link-map
  :doc "Keys active on links."
  "RET" #'servo-follow
  "<mouse-2>" #'servo-follow-mouse
  "<follow-link>" 'mouse-face)

(defun servo--link-properties (index)
  "Return the text properties for link INDEX."
  `(servo-link ,index mouse-face highlight keymap ,servo-link-map
               help-echo ,(servo--describe (aref servo--links index))))

(defun servo--describe (target)
  "Return a one-line description of TARGET, an address or a form control."
  (if (stringp target) target
    (format "%s: %s"
            (pcase (gethash "kind" target)
              ("button" "Button") ((or "check" "radio") "Tick") ("select" "Choose")
              ("file" "File upload") (_ "Type in"))
            (servo--clean (gethash "label" target)))))

(defun servo--face-properties (face)
  "Return text properties that show FACE.
Font Lock erases `face' in buffers where the user has added keywords, but
then honours `font-lock-face'; without Font Lock only `face' works."
  (list 'face face 'font-lock-face face))

(defun servo--face (link flags)
  "Return the faces for text with FLAGS, of link number LINK or -1.
layout/src/paint.rs defines the flags."
  (let ((on (lambda (flag) (/= 0 (logand flags flag)))))
    (delq nil (list (and (funcall on 16) 'shadow)
                    (cond ((funcall on 8) 'servo-field)
                          ((funcall on 32) 'servo-button)
                          ((>= link 0) 'servo-link))
                    (cond ((funcall on 2) 'servo-heading)
                          ((funcall on 1) 'bold))))))

(defun servo--insert-item (item index)
  "Insert the text of ITEM, number INDEX, with its properties."
  (pcase-let* ((`[,_ ,_ ,text ,link ,flags] item)
               (start (point))
               (face (servo--face link flags)))
    (insert text)
    (add-text-properties start (point) (list 'servo-item index))
    (when face (add-text-properties start (point) (servo--face-properties face)))
    (when (/= 0 (logand flags 2)) (put-text-property start (point) 'servo-heading t))
    (aset servo--item-positions index start)
    (when (>= link 0)
      (add-text-properties start (point) (servo--link-properties link))
      (let ((old (aref servo--link-positions link)))
        (when (or (null old) (< start old))
          (aset servo--link-positions link start))))))

(defun servo--render (page)
  "Replace the buffer with PAGE, an answer of the layout program."
  (let* ((inhibit-read-only t)
         (items (gethash "items" page))
         ;; Everything to insert: [ROW COLUMN TEXT LINK FLAGS] and an index,
         ;; or [ROW COLUMN TEXT] and nil for a piece of a frame.
         (parts (nconc (seq-map-indexed #'cons items)
                       (mapcar #'list (gethash "frames" page))))
         (row 0) (column 0) (last-link -1))
    (setq servo--links (gethash "links" page)
          servo--anchors (gethash "anchors" page)
          servo--title (replace-regexp-in-string "[[:cntrl:]]+" " " (gethash "title" page))
          servo-url (gethash "url" page)
          servo--token (gethash "token" page)
          servo--item-positions (make-vector (length items) nil)
          servo--link-positions (make-vector (length servo--links) nil))
    (setq parts (sort parts (lambda (a b)
                              (let ((x (car a)) (y (car b)))
                                (or (< (aref x 0) (aref y 0))
                                    (and (= (aref x 0) (aref y 0))
                                         (< (aref x 1) (aref y 1))))))))
    (erase-buffer)
    (remove-overlays)
    (pcase-dolist (`(,part . ,index) parts)
      (let ((link (if index (aref part 3) -1)))
        (when (> (aref part 0) row)
          (insert-char ?\n (- (aref part 0) row))
          (setq row (aref part 0) column 0 last-link -1))
        (let ((gap (max 0 (- (aref part 1) column)))
              (start (point)))
          (insert-char ?\s gap)
          (when (and (= gap 1) (>= link 0) (= link last-link))
            (add-text-properties start (point)
                                 (append (servo--face-properties (servo--face link (aref part 4)))
                                         (servo--link-properties link))))
          (setq start (point))
          (if index (servo--insert-item part index)
            (insert (aref part 2))
            (add-text-properties start (point)
                                 (append '(servo-frame t) (servo--face-properties 'servo-frame))))
          (setq column (+ column gap (string-width (aref part 2))) last-link link))))
    (if (zerop (length items))
        (insert "(No text on this page.  E: try eww, &: open in your browser)")
      (insert "\n"))
    (goto-char (point-min))
    (set-buffer-modified-p nil)))

(defun servo--copied-text (beg end &optional delete)
  "Return the text from BEG to END without the lines drawn around it.
DELETE is as for `filter-buffer-substring-function'."
  (let ((text (buffer-substring--filter beg end delete)))
    (dotimes (i (length text))
      (when (get-text-property i 'servo-frame text)
        (aset text i ?\s)))
    (replace-regexp-in-string "[ \t]+$" "" text)))

;;; Commands

(defun servo--normalize (input)
  "Turn user INPUT into a URL, or into a web search."
  (setq input (string-trim input))
  (cond ((string-empty-p input) (user-error "No address given"))
        ((string-match-p "\\`\\(https?\\|file\\):" input) input)
        ((string-match-p "\\`[~/]" input)
         (concat "file://" (url-encode-url (expand-file-name input))))
        ((string-match-p "\\`localhost\\(:[0-9]+\\)?\\(/\\|\\'\\)" input) (concat "http://" input))
        ((string-match-p "\\`[^[:space:]/?#]+\\.[^[:space:]/?#.]+\\([/?#:][^[:space:]]*\\)?\\'" input)
         (concat "https://" input))
        (t (concat servo-search-prefix (url-hexify-string input)))))

;;;###autoload
(defun servo (url)
  "Show URL as text, laid out by Servo.  Search the web if it is not a URL.
This returns before the page has loaded.  Lisp programs and AI agents should
use `servo-agent-open' and its relatives instead, which wait and return the
text of the page; `servo-agent-help' explains them."
  (interactive
   (list (read-string "URL or search: " nil nil
                      (or (thing-at-point 'url)
                          (and (derived-mode-p 'eww-mode)
                               (plist-get (bound-and-true-p eww-data) :url))))))
  (let ((url (servo--normalize url)))
    (pop-to-buffer-same-window (servo--buffer))
    (servo--visit url)
    ;; For whoever called this from Lisp.
    "Loading in the background.  To wait and get the text, see (servo-agent-help)"))

;;;###autoload
(defun servo-browse-url (url &rest _)
  "Open URL; suitable for `browse-url-browser-function'."
  (servo url))

(defun servo--visit (url)
  "Go to URL and remember the current page."
  (when servo-url
    (push (cons servo-url (servo--item-at-point)) servo--back)
    (setq servo--forward nil))
  (servo--load url))

(defun servo--target-at-point ()
  "Return the address or form control at point, or nil."
  (when-let ((i (get-text-property (point) 'servo-link)))
    (aref servo--links i)))

(defun servo--link-at-point ()
  "Return the address of the link at point, or nil."
  (let ((target (servo--target-at-point)))
    (and (stringp target) target)))

(defun servo-follow ()
  "Follow the link, press the button or fill in the field at point."
  (interactive nil servo-mode)
  (let ((target (or (servo--target-at-point) (user-error "No link or field here"))))
    (if (stringp target) (servo--follow-url target)
      (servo--use-control target))))

(defun servo--follow-url (url)
  "Follow a link to URL."
  (let* ((item (gethash url servo--anchors)))
    (cond ((and item (>= item 0))
           (push (cons servo-url (servo--item-at-point)) servo--back)
           (setq servo--forward nil servo-url url)
           (servo--goto-item item))
          ((or (string-match-p "\\`https?:" url)
               ;; Only local pages may lead to other local files.
               (and (string-prefix-p "file:" url) (string-prefix-p "file:" servo-url)))
           (servo--visit url))
          ((string-prefix-p "mailto:" url) (browse-url-mail url))
          (t (user-error "Not following this kind of link: %s"
                         (truncate-string-to-width url 60))))))

(defun servo-follow-mouse (event)
  "Follow the link clicked in EVENT."
  (interactive "e")
  (mouse-set-point event)
  (servo-follow))

(defun servo-reload ()
  "Load the current page again, or retry the first one if it never appeared."
  (interactive nil servo-mode)
  (servo--load (or servo-url servo--requested-url
                   (user-error "No page to reload"))
               (servo--item-at-point)))

(defun servo-cycle-frames ()
  "Switch between the page's own borders, lines around every box, and none."
  (interactive nil servo-mode)
  (unless servo-url (user-error "No page"))
  (when servo--busy (user-error "Wait until the page is ready"))
  (setq servo-frames (pcase servo-frames ('page 'all) ('all 'none) (_ 'page)))
  (servo--set-busy "Drawing")
  (servo--lay-out nil (servo--place)
                  (lambda ()
                    (message "Lines: %s" (pcase servo-frames
                                           ('page "the page's own borders")
                                           ('all "every box") (_ "none"))))))

(defun servo-use-chrome ()
  "Show this page through Chrome, and its site from now on in this session.
If it is shown through Chrome already, go back to Servo."
  (interactive nil servo-mode)
  (if servo--chrome (servo--leave-chrome)
    (servo--enter-chrome)))

(defun servo--leave-chrome ()
  "Show this page, and its site from now on, through Servo."
  (setq servo-chrome-sites
        (cl-remove-if (lambda (site) (let ((servo-chrome-sites (list site))) (servo--chrome-site-p servo-url)))
                      servo-chrome-sites)
        servo--chrome nil)
  (servo-reload))

(defun servo--enter-chrome ()
  "Show this page, and its site from now on, through Chrome."
  (unless (string-match-p "\\`https?:" (or servo-url ""))
    (user-error "Only web pages can be shown through Chrome"))
  (unless (servo--chrome-site-p servo-url)
    (push (downcase (url-host (url-generic-parse-url servo-url))) servo-chrome-sites))
  (servo-reload))

(defun servo-back ()
  "Go back one page."
  (interactive nil servo-mode)
  (let ((entry (or (pop servo--back) (user-error "No previous page"))))
    (push (cons servo-url (servo--item-at-point)) servo--forward)
    (servo--go entry)))

(defun servo-forward ()
  "Go forward one page."
  (interactive nil servo-mode)
  (let ((entry (or (pop servo--forward) (user-error "No next page"))))
    (push (cons servo-url (servo--item-at-point)) servo--back)
    (servo--go entry)))

(defun servo--go (entry)
  "Show the history ENTRY, a cons (URL . ITEM)."
  (if (equal (servo--base-url (car entry))
             (servo--base-url servo-url))
      (progn (setq servo-url (car entry))
             (servo--goto-item (cdr entry)))
    (servo--load (car entry) (cdr entry))))

(defun servo--move-link (step)
  "Move to the link STEP places away, in page order."
  (let* ((positions servo--link-positions)
         (n (length positions))
         (here (get-text-property (point) 'servo-link))
         (i (if here (+ here step)
              ;; Not on a link: take the nearest one in the wanted direction.
              (let (best)
                (dotimes (k n)
                  (let ((p (aref positions k)))
                    (when (and p (if (> step 0) (> p (point)) (< p (point)))
                               (or (null best)
                                   (if (> step 0) (< p (aref positions best))
                                     (> p (aref positions best)))))
                      (setq best k))))
                best))))
    (while (and i (< -1 i n) (null (aref positions i)))
      (setq i (+ i step)))
    (if (and i (< -1 i n))
        (progn (goto-char (aref positions i))
               (message "%s" (servo--describe (aref servo--links i))))
      (user-error "No more links"))))

(defun servo-next-link ()
  "Move to the next link."
  (interactive nil servo-mode)
  (servo--move-link 1))

(defun servo-previous-link ()
  "Move to the previous link."
  (interactive nil servo-mode)
  (servo--move-link -1))

;; The package avy labels the links and reads the choice.
(declare-function avy-process "ext:avy")
(defvar avy-action)
(defvar avy-all-windows)
(defvar avy-background)
(defvar avy-command)
(defvar avy-dispatch-alist)
(defvar avy-handler-function)
(defvar avy-keys)
(defvar avy-single-candidate-jump)
(defvar avy-style)

(defun servo--visible-links ()
  "Return where each link or field that the window shows begins in it."
  (let ((end (window-end nil t)) (left (window-hscroll)) (seen nil) (found nil))
    (save-excursion
      (goto-char (window-start))
      (while (< (point) end)
        (let ((link (get-text-property (point) 'servo-link)))
          (when (and link (not (memq link seen))
                     (< -1 (- (current-column) left) (window-body-width)))
            (push link seen)
            (let ((target (aref servo--links link)))
              (unless (and (hash-table-p target) (gethash "disabled" target))
                (push (point) found)))))
        (goto-char (next-single-property-change (point) 'servo-link nil end))))
    (nreverse found)))

(defun servo--hint-other-key (char)
  "Handle CHAR, which is no label: DEL starts again, and what quits, quits."
  (cond ((memq char '(?\d ?\b backspace)) (throw 'done 'restart))
        ((memq char '(?\e ?\C-g escape)) (throw 'done 'abort))
        (t (message "No such label; DEL starts again, ESC quits"))))

(defun servo--hint ()
  "Label the visible links, let the user choose one, and go there.
Return nil if the user quits."
  (unless (require 'avy nil t)
    (user-error "Labels need the package avy: M-x package-install RET avy"))
  (let* ((links (or (servo--visible-links) (user-error "No links in this window")))
         (tick (buffer-chars-modified-tick))
         (servo--hinting t)
         (avy-action #'ignore) (avy-all-windows nil) (avy-background nil) (avy-command nil)
         (avy-dispatch-alist nil) (avy-handler-function #'servo--hint-other-key)
         (avy-keys (append servo-hint-keys nil))
         (avy-single-candidate-jump nil) (avy-style 'at-full)
         (chosen (avy-process links)))
    (when (integerp chosen)
      ;; A page that was still loading may have arrived.
      (unless (= tick (buffer-chars-modified-tick))
        (user-error "The page changed meanwhile; choose again"))
      (goto-char chosen))))

(defun servo-hint-follow ()
  "Label the visible links, and follow the one whose label is typed.
Buttons are pressed and fields filled in, as by `servo-follow'."
  (interactive nil servo-mode)
  (when (servo--hint) (servo-follow)))

(defun servo-hint-move ()
  "Label the visible links, and move to the one whose label is typed."
  (interactive nil servo-mode)
  (when (servo--hint)
    (message "%s" (servo--describe (servo--target-at-point)))))

(defun servo-open-externally ()
  "Open the link at point, or this page, in the desktop's default browser."
  (interactive nil servo-mode)
  (let ((url (or (servo--link-at-point) servo-url (user-error "No page"))))
    (unless (string-match-p "\\`\\(https?\\|file\\):" url)
      (user-error "Not opening this kind of link"))
    (browse-url-xdg-open url)))

(defun servo-eww ()
  "Show this page in eww."
  (interactive nil servo-mode)
  (eww (or servo-url (user-error "No page"))))

(defun servo-copy-url ()
  "Copy the address of the link at point, or of this page."
  (interactive nil servo-mode)
  (let ((url (or (servo--link-at-point) servo-url (user-error "No page"))))
    (kill-new url)
    (message "Copied %s" url)))

(defun servo--size-changed (window)
  "Lay the page out again when WINDOW has a new width."
  (with-current-buffer (window-buffer window)
    (when servo--resize-timer (cancel-timer servo--resize-timer))
    (setq servo--resize-timer
          (run-at-time 0.4 nil #'servo--relayout (current-buffer)))))

(defun servo--relayout (buffer)
  "Lay out the page in BUFFER again if its window width changed."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and servo-url (or servo--chrome servo--session) (get-buffer-window buffer t)
                 (/= (servo--wanted-columns) (or servo--columns 0)))
        (if servo--busy
            ;; Try again once the running operation is over.
            (setq servo--resize-timer
                  (run-at-time 0.4 nil #'servo--relayout buffer))
          (let ((place (servo--place)))
            (cl-incf servo--generation)
            (servo--set-busy "Resizing")
            (servo--resize (lambda () (servo--extract place)))))))))

(defun servo--header ()
  "Return the header line."
  (replace-regexp-in-string
   "%" "%%"
   (concat " " (if servo--chrome "[Chrome] " "")
           (if servo--busy (concat "[" servo--busy "…] ") "")
           (propertize (or servo--title "") 'face 'bold)
           (if servo-url (concat "  " (servo--clean servo-url)) ""))
   t t))

(defun servo--clean (url)
  "Return URL without line breaks, for display."
  (replace-regexp-in-string "[[:cntrl:]]" "" url))

(defvar-keymap servo-mode-map
  :doc "Keymap of `servo-mode'."
  :parent special-mode-map
  "RET" #'servo-follow
  "TAB" #'servo-next-link
  "<backtab>" #'servo-previous-link
  "f" #'servo-hint-follow
  "F" #'servo-hint-move
  "i" #'servo-edit-field
  "s" #'servo-submit
  "G" #'servo
  "g" #'servo-reload
  "l" #'servo-back
  "r" #'servo-forward
  "w" #'servo-copy-url
  "E" #'servo-eww
  "C" #'servo-use-chrome
  "D" #'servo-cycle-frames
  "&" #'servo-open-externally
  "K" #'servo-kill)

;; Evil's normal state hides the keys above.  Follow the conventions Evil users
;; know from other browsers, and leave the movement commands alone.
(declare-function evil-define-key* "ext:evil-core")
(declare-function evil-set-initial-state "ext:evil-core")
(with-eval-after-load 'evil
  (evil-set-initial-state 'servo-mode 'normal)
  (evil-define-key* 'normal servo-mode-map
                    (kbd "RET") #'servo-follow
                    (kbd "TAB") #'servo-next-link
                    (kbd "<backtab>") #'servo-previous-link
                    "f" #'servo-hint-follow
                    "F" #'servo-hint-move
                    "i" #'servo-edit-field
    "s" #'servo-submit
    "H" #'servo-back
                    "L" #'servo-forward
                    "o" #'servo
                    "gr" #'servo-reload
                    "yu" #'servo-copy-url
                    "E" #'servo-eww
                    "C" #'servo-use-chrome
                    "D" #'servo-cycle-frames
                    "&" #'servo-open-externally
                    "q" #'quit-window
                    "K" #'servo-kill))

(declare-function evil-normal-state "ext:evil-states")

(defun servo--leave-insert-state ()
  "Return to Evil's normal state, where the page's keys are.
Commands such as `evil-append' enter insert state even in a read-only buffer."
  (when (memq (bound-and-true-p evil-state) '(insert replace))
    (evil-normal-state)
    (message "Pages cannot be edited; press i to type in a field")))

(defun servo--no-line-numbers ()
  "Turn off line numbers, which take width away from the page."
  (when (bound-and-true-p display-line-numbers-mode)
    (display-line-numbers-mode -1)))

(define-derived-mode servo-mode special-mode "Servo"
  "Browse pages laid out by Servo.

\\{servo-mode-map}"
  (setq truncate-lines t
        bidi-paragraph-direction 'left-to-right
        filter-buffer-substring-function #'servo--copied-text
        header-line-format '(:eval (servo--header)))
  (buffer-disable-undo)
  ;; Runs after `global-display-line-numbers-mode' has turned itself on here.
  (add-hook 'after-change-major-mode-hook #'servo--no-line-numbers 90 t)
  (add-hook 'post-command-hook #'servo--leave-insert-state nil t)
  (add-hook 'window-size-change-functions #'servo--size-changed nil t)
  (add-hook 'kill-buffer-hook #'servo-kill nil t))

;;; Forms

(defvar servo--act-script
  (with-temp-buffer
    (insert-file-contents (expand-file-name "act.js" servo--dir))
    (buffer-string)))

(defvar servo-action-watch-delays '(0.4 0.6 1 1.5 2 3)
  "Like `servo-watch-delays', after using a form control.")

(defun servo--act (control action &optional value then)
  "Do ACTION with VALUE on CONTROL, then refresh the page.
If THEN is non-nil, call it on success instead of refreshing."
  (with-current-buffer (servo--buffer)
    (let ((place (servo--place)))
      (cl-incf servo--generation)
      (setq servo--problem nil)
      (servo--set-busy "Working")
      (setq servo--origin (cons servo-url (servo--item-at-point)))
      (servo--script
       servo--act-script
       (lambda (result)
         (cond
          ((equal result "stale")
           (servo--refresh place servo-watch-delays
                           (lambda () (servo--fail "The page had changed; it is up to date now, try again"))))
          ((not (equal result "ok"))
           (servo--set-busy nil)
           (servo--fail "Servo: %s" (servo--clean (or result "no answer"))))
          (then (funcall then))
          (t (servo--refresh place servo-action-watch-delays))))
       servo--token (gethash "id" control) action value))))

(defun servo--set-field (control value)
  "Type VALUE into CONTROL; submit if it is the only text field of its form."
  (if (and (string-empty-p value) (equal (or (gethash "value" control) "") ""))
      ;; Some pages search as soon as they are told that a field changed.
      (message "Nothing typed")
    (servo--act control "set" value
                (and (gethash "single" control)
                     (not (equal (gethash "kind" control) "area"))
                     (not (string-empty-p value))
                     (lambda () (servo--act control "enter"))))))

(defun servo--read-options (control)
  "Ask for options of the menu CONTROL and return their indexes as a vector."
  (let* ((options (append (gethash "options" control) nil))
         (selected (append (gethash "selected" control) nil))
         (prompt (format "%s: " (servo--clean (gethash "label" control))))
         (n -1)
         ;; Numbers tell apart options with the same text.
         (table (mapcar (lambda (o)
                          (cl-incf n)
                          (cons (if (or (string-empty-p o) (> (cl-count o options :test #'equal) 1))
                                    (format "%s <%d>" o (1+ n)) o)
                                n))
                        options))
         (collection (lambda (string predicate action)
                       (if (eq action 'metadata) '(metadata (display-sort-function . identity))
                         (complete-with-action action table string predicate)))))
    (if (gethash "multiple" control)
        (vconcat (mapcar (lambda (c) (cdr (assoc c table)))
                         (completing-read-multiple prompt table nil t)))
      (let ((choice (completing-read prompt collection nil t nil t
                                     (car (nth (or (car selected) 0) table)))))
        (vector (or (cdr (assoc choice table)) (user-error "Nothing chosen")))))))

(defun servo--use-control (control)
  "Fill in, tick or press CONTROL."
  (when (gethash "disabled" control) (user-error "This control is disabled"))
  (let ((prompt (format "%s: " (servo--clean (gethash "label" control)))))
    (pcase (gethash "kind" control)
      ;; History t: what is typed in forms is never recorded.
      ("text" (servo--set-field control (read-string prompt (gethash "value" control) t)))
      ;; browser-gt writes the code it runs to Chrome's console.
      ((and "password" (guard servo--chrome))
       (user-error "Type passwords in the Chrome window itself"))
      ("password" (servo--set-field control (read-passwd prompt)))
      ("area" (string-edit prompt (gethash "value" control)
                           (lambda (text) (servo--set-field control text))
                           :abort-callback #'ignore))
      ("select" (servo--act control "select" (servo--read-options control)))
      ("file" (user-error "File uploads are not supported; press & to use your browser"))
      (_ (servo--act control "click")))))

(defun servo--typing-p (target)
  "Non-nil if TARGET is a control that takes text."
  (and (hash-table-p target)
       (member (gethash "kind" target) '("text" "password" "area"))
       (not (gethash "disabled" target))))

(defun servo-edit-field ()
  "Type in the field at point, or else in the next one on the page."
  (interactive nil servo-mode)
  (unless (servo--typing-p (servo--target-at-point))
    (let (fields)
      (dotimes (i (length servo--links))
        (let ((pos (aref servo--link-positions i)))
          (when (and pos (servo--typing-p (aref servo--links i))) (push pos fields))))
      (setq fields (sort fields #'<))
      (goto-char (or (seq-find (lambda (p) (> p (point))) fields) (car fields)
                     (user-error "No text field on this page")))))
  (servo--use-control (servo--target-at-point)))

(defun servo-submit ()
  "Submit the form of the field at point, or press the button at point."
  (interactive nil servo-mode)
  (let ((target (servo--target-at-point)))
    (cond ((not (hash-table-p target)) (user-error "No field or button here"))
          ((equal (gethash "kind" target) "button") (servo--act target "click"))
          (t (servo--act target "enter")))))

;;; Help (C-h m)

(declare-function evil-get-auxiliary-keymap "ext:evil-core")

(defconst servo--help-topics
  '(("Links" (servo-next-link servo-previous-link) "next / previous link")
    (nil (servo-follow) "follow link, press button, fill in field")
    (nil (servo-hint-follow servo-hint-move) "label links: type one to follow / go to it")
    (nil (servo-copy-url) "copy address of link or page")
    ("Forms" (servo-edit-field) "type in this field, or the next one")
    (nil (servo-submit) "submit form")
    ("Pages" (servo) "open an address or search")
    (nil (servo-back servo-forward) "back / forward")
    (nil (servo-reload) "reload")
    (nil (servo-cycle-frames) "lines: page's own borders / every box / none")
    ("Elsewhere" (servo-use-chrome) "show this site through Chrome, or stop that")
    (nil (servo-eww) "open page in eww")
    (nil (servo-open-externally) "open link or page in your desktop browser")
    ("Quit" (quit-window) "hide this page")
    (nil (servo-kill) "stop Servo and free its memory"))
  "Lines of the mode help: (GROUP COMMANDS DESCRIPTION).")

(defun servo--help-keymap ()
  "Return the keymap whose keys apply to pages: Evil's, or the plain one."
  (or (and (bound-and-true-p evil-mode)
           (not (eq 'emacs (buffer-local-value
                            'evil-state (or (get-buffer "*servo*") (current-buffer)))))
           (evil-get-auxiliary-keymap servo-mode-map 'normal))
      servo-mode-map))

(defun servo--help-key (command keymap)
  "Return a short name for the key that runs COMMAND in KEYMAP."
  (let ((key (where-is-internal command (list keymap) t)))
    (cond ((null key) (format "M-x %s" command))
          ;; Vim users write "gr", not "g r".
          ((and (not (eq keymap servo-mode-map))
                (string-match-p "\\`[[:graph:]]\\( [[:graph:]]\\)+\\'" (key-description key)))
           (string-replace " " "" (key-description key)))
          ((equal (key-description key) "<backtab>") "S-TAB")
          (t (key-description key)))))

(defun servo--help ()
  "Return the text shown for `servo-mode' by \\[describe-mode]."
  (let ((keymap (servo--help-keymap)))
    (concat
     "Read web pages as text.\n\n"
     (mapconcat
      (pcase-lambda (`(,group ,commands ,description))
        (format "%-10s %-13s %s" (or group "")
                (mapconcat (lambda (c) (propertize (servo--help-key c keymap)
                                                   'face 'help-key-binding))
                           commands " / ")
                description))
      servo--help-topics "\n")
     "\n\nMore: \\[describe-key] then a key explains that key."
     "\nLisp programs and AI agents: see `servo-agent-help'.")))

;; Evaluated each time help is shown, so it always matches the current keys.
(put 'servo-mode 'function-documentation '(servo--help))

(dolist (function '(servo-agent-help servo-agent-open servo-agent-read servo-agent-find
                    servo-agent-links servo-agent-outline servo-agent-click servo-agent-fill
                    servo-agent-select servo-agent-submit servo-agent-back servo-agent-forward
                    servo-agent-reload servo-agent-wait-for))
  (autoload function "servo-agent" "Control servo.el from Lisp; see `servo-agent-help'."))

(provide 'servo)
;;; servo.el ends here
