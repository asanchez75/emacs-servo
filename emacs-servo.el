;;; emacs-servo.el --- Text browser with real CSS layout, using Servo -*- lexical-binding: t; -*-

;; Version: 0.1
;; Package-Requires: ((emacs "29.1"))
;; Keywords: hypermedia, web

;;; Commentary:

;; `M-x emacs-servo' loads a page in a headless Servo (JavaScript included),
;; lets Servo lay it out on a grid of character cells, and shows the result as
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

(defgroup emacs-servo nil
  "Text browser with real CSS layout, using Servo."
  :group 'hypermedia)

(defconst emacs-servo--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(defcustom emacs-servo-program
  (expand-file-name "vendor/servo/servoshell" emacs-servo--dir)
  "Path of the servoshell executable."
  :type 'file)

(defcustom emacs-servo-search-prefix "https://html.duckduckgo.com/html/?q="
  "Prefix used to search when the input does not look like a URL."
  :type 'string)

(defcustom emacs-servo-max-wait 6
  "Longest time, in seconds, to wait for page scripts to settle after loading."
  :type 'number)

(defcustom emacs-servo-timeout 45
  "Seconds to wait for one answer from Servo."
  :type 'number)

(defcustom emacs-servo-min-columns 40
  "Never lay out a page narrower than this many columns."
  :type 'integer)

(defface emacs-servo-heading '((t :inherit bold :underline t))
  "Face for page headings.")

;;; Servo process and WebDriver

(defconst emacs-servo--cell-width 10)
(defvar emacs-servo--process nil)
(defvar emacs-servo--port nil)
(defvar emacs-servo--session nil "WebDriver session id, once ready.")
(defvar emacs-servo--generation 0
  "Incremented for each new operation; answers to older ones are ignored.")
(defvar emacs-servo--busy nil "Description of the running operation, or nil.")

(defun emacs-servo--free-port ()
  "Return a TCP port that is free on the loopback interface."
  (let ((p (make-network-process :name "emacs-servo-port" :server t :noquery t
                                 :host "127.0.0.1" :service t :family 'ipv4)))
    (unwind-protect (process-contact p :service)
      (delete-process p))))

(defun emacs-servo--listen-addresses (port)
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

(defun emacs-servo--loopback-p (hex)
  "Non-nil if HEX, an address from /proc/net/tcp, is a loopback address."
  (member hex '("0100007F" "00000000000000000000000001000000")))

(defun emacs-servo-kill ()
  "Stop the Servo process."
  (interactive)
  (cl-incf emacs-servo--generation)
  (let ((process emacs-servo--process))
    ;; Forget the process first, so that its sentinel stays quiet.
    (setq emacs-servo--process nil emacs-servo--session nil)
    (when (process-live-p process) (delete-process process)))
  (emacs-servo--set-busy nil))

(defun emacs-servo--sentinel (process _event)
  "Report the unexpected end of PROCESS."
  (when (and (eq process emacs-servo--process) (not (process-live-p process)))
    (setq emacs-servo--process nil emacs-servo--session nil)
    (cl-incf emacs-servo--generation)
    (emacs-servo--set-busy nil)
    (message "Servo stopped unexpectedly; press g to restart it and reload")))

(defun emacs-servo--start ()
  "Start servoshell."
  (let ((shim (expand-file-name "vendor/localbind.so" emacs-servo--dir)))
    (unless (and (file-executable-p emacs-servo-program) (file-exists-p shim))
      (user-error "Servo is not installed; run %s"
                  (expand-file-name "install.sh" emacs-servo--dir)))
    (setq emacs-servo--port (emacs-servo--free-port)
          emacs-servo--session nil)
    (let ((process-environment (cons (concat "LD_PRELOAD=" shim) process-environment))
          (default-directory temporary-file-directory))
      (setq emacs-servo--process
            (make-process
             :name "emacs-servo" :buffer nil :noquery t :connection-type 'pipe
             :filter #'ignore :sentinel #'emacs-servo--sentinel
             :command (list emacs-servo-program "--headless" "--temporary-storage"
                            (format "--webdriver=%d" emacs-servo--port)
                            "--user-stylesheet" (expand-file-name "cell.css" emacs-servo--dir)
                            "--window-size=1000x1000" "about:blank"))))))

(defun emacs-servo--request (method path body callback &optional on-error)
  "Send BODY as JSON to WebDriver PATH using METHOD.
Call CALLBACK with the answer, unless a newer operation has started.
On failure call ON-ERROR with a message, or show the message."
  (let* ((generation emacs-servo--generation)
         (timer nil) (done nil) (connection nil)
         (fail (lambda (text)
                 (if on-error (funcall on-error text)
                   (emacs-servo--set-busy nil)
                   (message "Servo: %s" text))))
         (url-request-method method)
         (url-request-extra-headers '(("Content-Type" . "application/json")))
         (url-request-data (encode-coding-string (json-serialize body) 'utf-8))
         (url-proxy-services nil)
         (url-http-attempt-keepalives nil)
         (url-mime-accept-string "application/json"))
    (setq timer
          (run-at-time
           emacs-servo-timeout nil
           (lambda ()
             (unless done
               (setq done t)
               (when (buffer-live-p connection)
                 (let ((p (get-buffer-process connection)))
                   (when p (set-process-sentinel p #'ignore) (delete-process p)))
                 (kill-buffer connection))
               (when (= generation emacs-servo--generation)
                 ;; A stuck Servo would also block the next request.
                 (emacs-servo-kill)
                 (message "Servo: no answer after %ss, stopped it (E: eww, &: browser)"
                          emacs-servo-timeout))))))
    (setq connection
          (url-retrieve
           (format "http://127.0.0.1:%d%s" emacs-servo--port path)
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
               (when (and (not done) (= generation emacs-servo--generation))
                 (setq done t)
                 (cond ((eq (car-safe answer) 'failed) (funcall fail (cdr answer)))
                       ((and (hash-table-p answer) (gethash "error" answer))
                        (funcall fail (format "%s: %s" (gethash "error" answer)
                                              (truncate-string-to-width
                                               (or (gethash "message" answer) "") 200))))
                       (t (funcall callback answer))))))
           nil t t))))

(defun emacs-servo--command (path body callback &optional on-error)
  "POST BODY to PATH in the current session; see `emacs-servo--request'."
  (emacs-servo--request "POST" (format "/session/%s%s" emacs-servo--session path)
                        body callback on-error))

(defun emacs-servo--script (script callback)
  "Run SCRIPT in the page and call CALLBACK with its value."
  (emacs-servo--command "/execute/sync" `(:script ,script :args []) callback))

(defun emacs-servo--later (seconds function)
  "Call FUNCTION after SECONDS unless a newer operation has started."
  (let ((generation emacs-servo--generation))
    (run-at-time seconds nil
                 (lambda () (when (= generation emacs-servo--generation)
                              (funcall function))))))

(defun emacs-servo--with-session (callback)
  "Call CALLBACK once a Servo session is ready, starting Servo if needed."
  (if (and emacs-servo--session (process-live-p emacs-servo--process))
      (funcall callback)
    (when (process-live-p emacs-servo--process)
      ;; Startup was interrupted; begin again from a known state.
      (let ((old emacs-servo--process))
        (setq emacs-servo--process nil)
        (delete-process old)))
    (emacs-servo--start)
    (emacs-servo--await-port callback (+ (float-time) 15))))

(defun emacs-servo--await-port (callback deadline)
  "Wait until Servo listens, then open a session and call CALLBACK.
Give up at DEADLINE.  Refuse to go on if the port is not loopback-only."
  (let ((addresses (emacs-servo--listen-addresses emacs-servo--port)))
    (cond
     ((and addresses (not (cl-every #'emacs-servo--loopback-p addresses)))
      (emacs-servo-kill)
      (message "Servo: control port was reachable from the network, stopped it"))
     (addresses
      (emacs-servo--request
       "POST" "/session" `(:capabilities ,(make-hash-table))
       (lambda (answer)
         (setq emacs-servo--session (gethash "sessionId" answer))
         (funcall callback))))
     ((> (float-time) deadline)
      (emacs-servo-kill)
      (message "Servo: did not start"))
     (t (emacs-servo--later 0.05 (lambda () (emacs-servo--await-port callback deadline)))))))

;;; Page state

(defvar-local emacs-servo-url nil "Address of the page shown.")
(defvar-local emacs-servo--title "")
(defvar-local emacs-servo--columns nil "Width used for the current layout.")
(defvar-local emacs-servo--links nil "Vector of link addresses.")
(defvar-local emacs-servo--link-positions nil "Vector: link index -> first position.")
(defvar-local emacs-servo--item-positions nil "Vector: item index -> position.")
(defvar-local emacs-servo--anchors nil "Hash table: in-page address -> item index.")
(defvar-local emacs-servo--back nil "List of (URL . ITEM) behind this page.")
(defvar-local emacs-servo--forward nil "List of (URL . ITEM) ahead of this page.")
(defvar-local emacs-servo--resize-timer nil)

(defun emacs-servo--buffer ()
  "Return the browser buffer, creating it if needed."
  (with-current-buffer (get-buffer-create "*servo*")
    (unless (derived-mode-p 'emacs-servo-mode) (emacs-servo-mode))
    (current-buffer)))

(defun emacs-servo--set-busy (text)
  "Show TEXT as the current activity, or nothing if nil."
  (setq emacs-servo--busy text)
  (force-mode-line-update t))

(defun emacs-servo--wanted-columns ()
  "Return the layout width for the browser window."
  (let ((window (get-buffer-window (emacs-servo--buffer) t)))
    (max emacs-servo-min-columns
         (1- (if window (window-max-chars-per-line window) (frame-width))))))

(defun emacs-servo--item-at-point ()
  "Return the index of the item at or after point."
  (or (get-text-property (point) 'emacs-servo-item)
      (let ((next (next-single-property-change (point) 'emacs-servo-item)))
        (and next (get-text-property next 'emacs-servo-item)))
      0))

;;; Loading

(defconst emacs-servo--state-script
  "return document.readyState + ' ' + document.getElementsByTagName('*').length + ' ' + (document.body ? document.body.textContent.length : 0)"
  "Script giving a cheap summary that changes when the page content does.")

(defvar emacs-servo-watch-delays '(0.6 1 2)
  "Pauses, in seconds, between checks for late changes to a loaded page.")

(defun emacs-servo--load (url &optional item)
  "Load URL, then move point to ITEM, or to the address fragment."
  (cl-incf emacs-servo--generation)
  (emacs-servo--set-busy (format "Loading %s" url))
  (emacs-servo--with-session
   (lambda ()
     (emacs-servo--resize
      (lambda ()
        (emacs-servo--command
         "/url" `(:url ,url)
         (lambda (_)
           (emacs-servo--settle (+ (float-time) emacs-servo-max-wait) nil
                                (lambda (state)
                                  (emacs-servo--extract
                                   item
                                   (lambda ()
                                     (emacs-servo--watch
                                      state emacs-servo-watch-delays))))))))))))

(defun emacs-servo--resize (callback)
  "Give Servo's window the width of the Emacs window, then call CALLBACK."
  (let ((columns (emacs-servo--wanted-columns)))
    (emacs-servo--command
     "/window/rect" `(:width ,(* columns emacs-servo--cell-width) :height 1000)
     (lambda (_)
       (with-current-buffer (emacs-servo--buffer)
         (setq emacs-servo--columns columns))
       (funcall callback)))))

(defun emacs-servo--settle (deadline previous callback)
  "Call CALLBACK with the state once the page stops changing, or at DEADLINE.
PREVIOUS is the last observed state."
  (emacs-servo--script
   emacs-servo--state-script
   (lambda (state)
     (if (or (and (equal state previous) (string-prefix-p "complete" state))
             (> (float-time) deadline))
         (funcall callback state)
       (emacs-servo--later
        0.3 (lambda () (emacs-servo--settle deadline state callback)))))))

(defvar emacs-servo--extract-script
  (with-temp-buffer
    (insert-file-contents (expand-file-name "extract.js" emacs-servo--dir))
    (buffer-string)))

(defun emacs-servo--watch (state delays)
  "Refresh the text if the page changes from STATE; check after each of DELAYS."
  (when delays
    (emacs-servo--later
     (car delays)
     (lambda ()
       (emacs-servo--command
        "/execute/sync" `(:script ,emacs-servo--state-script :args [])
        (lambda (new)
          (cond ((equal new state) (emacs-servo--watch state (cdr delays)))
                ;; Never redraw under a selection or a search.
                ((with-current-buffer (emacs-servo--buffer)
                   (or (region-active-p) isearch-mode))
                 (emacs-servo--watch state (cdr delays)))
                (t (emacs-servo--extract
                    (emacs-servo--place)
                    (lambda () (emacs-servo--watch new (cdr delays)))))))
        #'ignore)))))

(defun emacs-servo--place ()
  "Return the reading place: (ITEM . LINES-BELOW-WINDOW-START), or `top'."
  (with-current-buffer (emacs-servo--buffer)
    (let* ((window (get-buffer-window nil t))
           (start (if window (window-start window) (point-min)))
           (point (if window (window-point window) (point))))
      (if (and (= start (point-min)) (= point (point-min)))
          'top
        (save-excursion
          (goto-char point)
          (cons (emacs-servo--item-at-point)
                (if (< point start) 3 (count-lines start (line-beginning-position)))))))))

(defun emacs-servo--extract (item &optional then)
  "Fetch the laid out text and show it, with point at ITEM.
ITEM is an index, a value of `emacs-servo--place', or nil for the place the
address asks for.  Finally call THEN."
  (emacs-servo--script
   emacs-servo--extract-script
   (lambda (json)
     (let ((page (json-parse-string json :null-object nil)))
       (with-current-buffer (emacs-servo--buffer)
         (emacs-servo--render page)
         (let* ((target (gethash "target" page))
                (item (or item (and (>= target 0) target) 'top)))
           (emacs-servo--goto-item (if (consp item) (car item) item)
                                   (if (consp item) (cdr item) 3))))
       (emacs-servo--set-busy nil)
       (when then (funcall then))))))

(defun emacs-servo--goto-item (item &optional lines)
  "Move to ITEM, an index or `top', in every window showing the page.
Leave LINES lines (default 3) visible above it."
  (let* ((n (length emacs-servo--item-positions))
         (top (or (eq item 'top) (zerop n)))
         (pos (or (and (not top) (aref emacs-servo--item-positions (min item (1- n))))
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

(defvar-keymap emacs-servo-link-map
  :doc "Keys active on links."
  "RET" #'emacs-servo-follow
  "<mouse-2>" #'emacs-servo-follow-mouse
  "<follow-link>" 'mouse-face)

(defun emacs-servo--link-properties (index)
  "Return the text properties for link INDEX."
  `(emacs-servo-link ,index mouse-face highlight keymap ,emacs-servo-link-map
                     help-echo ,(aref emacs-servo--links index)))

(defun emacs-servo--render (page)
  "Replace the buffer with PAGE, a hash table made by extract.js."
  (let* ((inhibit-read-only t)
         (items (gethash "items" page))
         (order (number-sequence 0 (1- (length items))))
         (row nil) (column 0) (last-link -1))
    (setq emacs-servo--links (gethash "links" page)
          emacs-servo--anchors (gethash "anchors" page)
          emacs-servo--title (replace-regexp-in-string "[[:cntrl:]]+" " " (gethash "title" page))
          emacs-servo-url (gethash "url" page)
          emacs-servo--item-positions (make-vector (length items) nil)
          emacs-servo--link-positions (make-vector (length emacs-servo--links) nil))
    (setq order (sort order (lambda (a b)
                              (let ((x (aref items a)) (y (aref items b)))
                                (or (< (aref x 0) (aref y 0))
                                    (and (= (aref x 0) (aref y 0))
                                         (< (aref x 1) (aref y 1))))))))
    (erase-buffer)
    (remove-overlays)
    (dolist (i order)
      (pcase-let* ((`[,r ,c ,text ,link ,flags] (aref items i))
                   (text (replace-regexp-in-string "[[:cntrl:]]" "" text))
                   (heading (/= 0 (logand flags 2)))
                   (face (delq nil (list (and (>= link 0) 'link)
                                         (cond (heading 'emacs-servo-heading)
                                               ((/= 0 (logand flags 1)) 'bold))))))
        (unless (eql r row)
          ;; Keep one blank line where the page has vertical space.
          (when row (insert (if (> r (1+ row)) "\n\n" "\n")))
          (setq row r column 0 last-link -1))
        (let ((gap (cond ((> c column) (- c column))
                         ;; Overlapping or slightly misplaced words must not merge.
                         ((and (< c column) (or (/= 0 (logand flags 4)) (> (- column c) 1))) 1)
                         (t 0)))
              (start (point)))
          (insert-char ?\s gap)
          (when (and (= gap 1) (>= link 0) (= link last-link))
            (add-text-properties start (point)
                                 (append (list 'face face) (emacs-servo--link-properties link))))
          (setq column (+ column gap) start (point))
          (insert text)
          (setq column (+ column (string-width text)) last-link link)
          (add-text-properties start (point) (list 'emacs-servo-item i))
          (when face (put-text-property start (point) 'face face))
          (aset emacs-servo--item-positions i start)
          (when (>= link 0)
            (add-text-properties start (point) (emacs-servo--link-properties link))
            (let ((old (aref emacs-servo--link-positions link)))
              (when (or (null old) (< start old))
                (aset emacs-servo--link-positions link start)))))))
    (if (zerop (length items))
        (insert "(No text on this page.  E: try eww, &: open in your browser)")
      (insert "\n"))
    (goto-char (point-min))
    (set-buffer-modified-p nil)))

;;; Commands

(defun emacs-servo--normalize (input)
  "Turn user INPUT into a URL, or into a web search."
  (setq input (string-trim input))
  (cond ((string-empty-p input) (user-error "No address given"))
        ((string-match-p "\\`\\(https?\\|file\\):" input) input)
        ((string-match-p "\\`[~/]" input)
         (concat "file://" (url-encode-url (expand-file-name input))))
        ((string-match-p "\\`localhost\\(:[0-9]+\\)?\\(/\\|\\'\\)" input) (concat "http://" input))
        ((string-match-p "\\`[^[:space:]/?#]+\\.[^[:space:]/?#.]+\\([/?#:][^[:space:]]*\\)?\\'" input)
         (concat "https://" input))
        (t (concat emacs-servo-search-prefix (url-hexify-string input)))))

;;;###autoload
(defun emacs-servo (url)
  "Show URL as text, laid out by Servo.  Search the web if it is not a URL."
  (interactive
   (list (read-string "URL or search: " nil nil
                      (or (thing-at-point 'url)
                          (and (derived-mode-p 'eww-mode)
                               (plist-get (bound-and-true-p eww-data) :url))))))
  (let ((url (emacs-servo--normalize url)))
    (pop-to-buffer-same-window (emacs-servo--buffer))
    (emacs-servo--visit url)))

;;;###autoload
(defun emacs-servo-browse-url (url &rest _)
  "Open URL; suitable for `browse-url-browser-function'."
  (emacs-servo url))

(defun emacs-servo--visit (url)
  "Go to URL and remember the current page."
  (when emacs-servo-url
    (push (cons emacs-servo-url (emacs-servo--item-at-point)) emacs-servo--back)
    (setq emacs-servo--forward nil))
  (emacs-servo--load url))

(defun emacs-servo--link-at-point ()
  "Return the address of the link at point, or nil."
  (when-let ((i (get-text-property (point) 'emacs-servo-link)))
    (aref emacs-servo--links i)))

(defun emacs-servo-follow ()
  "Follow the link at point."
  (interactive nil emacs-servo-mode)
  (let* ((url (or (emacs-servo--link-at-point) (user-error "No link here")))
         (item (gethash url emacs-servo--anchors)))
    (cond ((and item (>= item 0))
           (push (cons emacs-servo-url (emacs-servo--item-at-point)) emacs-servo--back)
           (setq emacs-servo--forward nil emacs-servo-url url)
           (emacs-servo--goto-item item))
          ((or (string-match-p "\\`https?:" url)
               ;; Only local pages may lead to other local files.
               (and (string-prefix-p "file:" url) (string-prefix-p "file:" emacs-servo-url)))
           (emacs-servo--visit url))
          ((string-prefix-p "mailto:" url) (browse-url-mail url))
          (t (user-error "Not following this kind of link: %s"
                         (truncate-string-to-width url 60))))))

(defun emacs-servo-follow-mouse (event)
  "Follow the link clicked in EVENT."
  (interactive "e" emacs-servo-mode)
  (mouse-set-point event)
  (emacs-servo-follow))

(defun emacs-servo-reload ()
  "Load the current page again."
  (interactive nil emacs-servo-mode)
  (emacs-servo--load (or emacs-servo-url (user-error "No page to reload"))
                     (emacs-servo--item-at-point)))

(defun emacs-servo-back ()
  "Go back one page."
  (interactive nil emacs-servo-mode)
  (let ((entry (or (pop emacs-servo--back) (user-error "No previous page"))))
    (push (cons emacs-servo-url (emacs-servo--item-at-point)) emacs-servo--forward)
    (emacs-servo--go entry)))

(defun emacs-servo-forward ()
  "Go forward one page."
  (interactive nil emacs-servo-mode)
  (let ((entry (or (pop emacs-servo--forward) (user-error "No next page"))))
    (push (cons emacs-servo-url (emacs-servo--item-at-point)) emacs-servo--back)
    (emacs-servo--go entry)))

(defun emacs-servo--go (entry)
  "Show the history ENTRY, a cons (URL . ITEM)."
  (if (equal (car (split-string (car entry) "#"))
             (car (split-string emacs-servo-url "#")))
      (progn (setq emacs-servo-url (car entry))
             (emacs-servo--goto-item (cdr entry)))
    (emacs-servo--load (car entry) (cdr entry))))

(defun emacs-servo--move-link (step)
  "Move to the link STEP places away, in page order."
  (let* ((positions emacs-servo--link-positions)
         (n (length positions))
         (here (get-text-property (point) 'emacs-servo-link))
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
               (message "%s" (aref emacs-servo--links i)))
      (user-error "No more links"))))

(defun emacs-servo-next-link ()
  "Move to the next link."
  (interactive nil emacs-servo-mode)
  (emacs-servo--move-link 1))

(defun emacs-servo-previous-link ()
  "Move to the previous link."
  (interactive nil emacs-servo-mode)
  (emacs-servo--move-link -1))

(defun emacs-servo-open-externally ()
  "Open the link at point, or this page, in the desktop's default browser."
  (interactive nil emacs-servo-mode)
  (let ((url (or (emacs-servo--link-at-point) emacs-servo-url (user-error "No page"))))
    (unless (string-match-p "\\`\\(https?\\|file\\):" url)
      (user-error "Not opening this kind of link"))
    (browse-url-xdg-open url)))

(defun emacs-servo-eww ()
  "Show this page in eww."
  (interactive nil emacs-servo-mode)
  (eww (or emacs-servo-url (user-error "No page"))))

(defun emacs-servo-copy-url ()
  "Copy the address of the link at point, or of this page."
  (interactive nil emacs-servo-mode)
  (let ((url (or (emacs-servo--link-at-point) emacs-servo-url (user-error "No page"))))
    (kill-new url)
    (message "Copied %s" url)))

(defun emacs-servo--size-changed (window)
  "Lay the page out again when WINDOW has a new width."
  (with-current-buffer (window-buffer window)
    (when emacs-servo--resize-timer (cancel-timer emacs-servo--resize-timer))
    (setq emacs-servo--resize-timer
          (run-at-time 0.4 nil #'emacs-servo--relayout (current-buffer)))))

(defun emacs-servo--relayout (buffer)
  "Lay out the page in BUFFER again if its window width changed."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and emacs-servo-url emacs-servo--session (get-buffer-window buffer t)
                 (/= (emacs-servo--wanted-columns) (or emacs-servo--columns 0)))
        (if emacs-servo--busy
            ;; Try again once the running operation is over.
            (setq emacs-servo--resize-timer
                  (run-at-time 0.4 nil #'emacs-servo--relayout buffer))
          (let ((place (emacs-servo--place)))
            (cl-incf emacs-servo--generation)
            (emacs-servo--set-busy "Resizing")
            (emacs-servo--resize (lambda () (emacs-servo--extract place)))))))))

(defun emacs-servo--header ()
  "Return the header line."
  (replace-regexp-in-string
   "%" "%%"
   (concat " " (if emacs-servo--busy (concat "[" emacs-servo--busy "…] ") "")
           (propertize (or emacs-servo--title "") 'face 'bold)
           (if emacs-servo-url (concat "  " (emacs-servo--clean emacs-servo-url)) ""))
   t t))

(defun emacs-servo--clean (url)
  "Return URL without line breaks, for display."
  (replace-regexp-in-string "[[:cntrl:]]" "" url))

(defvar-keymap emacs-servo-mode-map
  :doc "Keymap of `emacs-servo-mode'."
  :parent special-mode-map
  "RET" #'emacs-servo-follow
  "TAB" #'emacs-servo-next-link
  "<backtab>" #'emacs-servo-previous-link
  "G" #'emacs-servo
  "g" #'emacs-servo-reload
  "l" #'emacs-servo-back
  "r" #'emacs-servo-forward
  "w" #'emacs-servo-copy-url
  "E" #'emacs-servo-eww
  "&" #'emacs-servo-open-externally
  "K" #'emacs-servo-kill)

;; Evil's normal state hides the keys above.  Follow the conventions Evil users
;; know from other browsers, and leave the movement commands alone.
(declare-function evil-define-key* "ext:evil-core")
(declare-function evil-set-initial-state "ext:evil-core")
(with-eval-after-load 'evil
  (evil-set-initial-state 'emacs-servo-mode 'normal)
  (evil-define-key* 'normal emacs-servo-mode-map
    (kbd "RET") #'emacs-servo-follow
    (kbd "TAB") #'emacs-servo-next-link
    (kbd "<backtab>") #'emacs-servo-previous-link
    "H" #'emacs-servo-back
    "L" #'emacs-servo-forward
    "o" #'emacs-servo
    "gr" #'emacs-servo-reload
    "yu" #'emacs-servo-copy-url
    "E" #'emacs-servo-eww
    "&" #'emacs-servo-open-externally
    "q" #'quit-window
    "K" #'emacs-servo-kill))

(defun emacs-servo--no-line-numbers ()
  "Turn off line numbers, which take width away from the page."
  (when (bound-and-true-p display-line-numbers-mode)
    (display-line-numbers-mode -1)))

(define-derived-mode emacs-servo-mode special-mode "Servo"
  "Browse pages laid out by Servo.

\\{emacs-servo-mode-map}"
  (setq truncate-lines t
        bidi-paragraph-direction 'left-to-right
        header-line-format '(:eval (emacs-servo--header)))
  (buffer-disable-undo)
  ;; Runs after `global-display-line-numbers-mode' has turned itself on here.
  (add-hook 'after-change-major-mode-hook #'emacs-servo--no-line-numbers 90 t)
  (add-hook 'window-size-change-functions #'emacs-servo--size-changed nil t)
  (add-hook 'kill-buffer-hook #'emacs-servo-kill nil t))

(provide 'emacs-servo)
;;; emacs-servo.el ends here
