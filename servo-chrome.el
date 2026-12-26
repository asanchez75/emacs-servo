;;; servo-chrome.el --- Show pages of your own Chrome in servo.el -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Adam Sanchez
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Package-Requires: ((emacs "29.1") (websocket "1.13"))

;;; Commentary:

;; Some sites refuse Servo.  For those, `servo' can show a tab of an ordinary
;; Chrome instead, laid out and used in the same way.  Emacs reaches the tab
;; through browser-gt (https://github.com/dmgerman/browser-gt), unmodified.
;;
;; Robot checks are for you to pass, in the Chrome window.  While a check is
;; showing, no code is run in the page: Emacs only looks at the tab's title and
;; address, and carries on once the check has gone.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'servo)

(defcustom servo-chrome-browser-gt-directory
  (expand-file-name "../browser-gt/" servo--dir)
  "Directory of browser-gt, used if it is not already on `load-path'."
  :type 'directory :group 'servo)

(defcustom servo-chrome-program "google-chrome"
  "Program that starts Chrome."
  :type 'string :group 'servo)

(defcustom servo-chrome-profile (expand-file-name "~/.config/chrome-emacs")
  "Chrome profile directory used for these pages, apart from your usual one."
  :type 'directory :group 'servo)

(defcustom servo-chrome-client nil
  "Name of the browser-gt client to use, or nil if only one is connected."
  :type '(choice (const nil) string) :group 'servo)

(defcustom servo-chrome-allow-browser-actions nil
  "Whether browser-gt may start Org captures and eww from the browser.
Its extension passes such requests on from any web page, not only from its
own menus, so they are off unless you want them.  Set this before loading."
  :type 'boolean :group 'servo)

(defvar browser-gt--handlers)
(defvar browser-gt--server-process)
(declare-function browser-gt-start "ext:browser-gt")
(declare-function browser-gt-request-async "ext:browser-gt")
(declare-function browser-gt-connected-clients "ext:browser-gt")
(declare-function websocket-origin "ext:websocket")
(declare-function websocket-close "ext:websocket")

(defvar servo-chrome--tab nil "Id of the Chrome tab that Emacs shows.")
(defvar servo-chrome--timer nil "Timer that looks for changes made in Chrome.")
(defvar servo-chrome--followed nil
  "Address last followed.  Not followed twice, in case the page gives another.")

;;; Connection

(defun servo-chrome--only-extensions (function ws)
  "Call FUNCTION with WS if a browser extension opened it, else close it.
browser-gt accepts any connection, even one made by a web page.  Browsers
state the true origin, so pages can be told apart from the extension."
  (if (string-match-p "\\`\\(chrome\\|moz\\)-extension://" (or (websocket-origin ws) ""))
      (funcall function ws)
    (message "browser-gt: refused a connection from %s"
             (servo--clean (or (websocket-origin ws) "an unknown program")))
    (websocket-close ws)))

(with-eval-after-load 'browser-gt
  (unless servo-chrome-allow-browser-actions
    (dolist (name '("ORG_CAPTURE" "ORG_ROAM_CAPTURE" "EWW"))
      (setq browser-gt--handlers (assoc-delete-all name browser-gt--handlers))))
  (advice-add 'browser-gt--on-open :around #'servo-chrome--only-extensions))

(defun servo-chrome--running-p ()
  "Non-nil if a Chrome is using `servo-chrome-profile'."
  (when-let* ((lock (file-symlink-p (expand-file-name "SingletonLock" servo-chrome-profile)))
              ((string-match "-\\([0-9]+\\)\\'" lock)))
    (file-exists-p (format "/proc/%s" (match-string 1 lock)))))

(defun servo-chrome--with-client (callback)
  "Call CALLBACK once Chrome is connected, starting it if needed."
  (unless (require 'browser-gt nil t)
    (let ((load-path (cons servo-chrome-browser-gt-directory load-path)))
      (unless (require 'browser-gt nil t)
        (servo--set-busy nil)
        (user-error "The browser-gt package, or websocket, is missing; see README.md"))))
  (unless (process-live-p browser-gt--server-process)
    (browser-gt-start))
  (unless (or (browser-gt-connected-clients) (servo-chrome--running-p))
    (call-process servo-chrome-program nil 0 nil
                  (concat "--user-data-dir=" (expand-file-name servo-chrome-profile))
                  "--no-first-run" "--no-default-browser-check"
                  (format "--window-size=%d,1000"
                          (+ 16 (* servo--cell-width (servo--wanted-columns))))))
  (servo-chrome--await-client callback (+ (float-time) 20)))

(defun servo-chrome--await-client (callback deadline)
  "Call CALLBACK once a client is connected; give up at DEADLINE."
  (cond ((cl-some (lambda (name) (not (string-prefix-p "unknown-" name)))
                  (browser-gt-connected-clients))
         (funcall callback))
        ((> (float-time) deadline)
         (servo-chrome--fail "Chrome's browser-gt extension did not connect; see README.md"))
        (t (servo--later 0.2 (lambda () (servo-chrome--await-client callback deadline))))))

(defun servo-chrome--fail (text)
  "End the running operation and show TEXT."
  (servo--set-busy nil)
  (servo--fail "Servo (Chrome): %s" (truncate-string-to-width (servo--clean text) 250)))

(defun servo-chrome--request (name payload callback &optional on-error)
  "Send request NAME with PAYLOAD; call CALLBACK with the answer.
On failure call ON-ERROR with a message, or show the message.  Do nothing if
a newer operation has started."
  (let ((generation servo--generation))
    (browser-gt-request-async
     name payload
     (lambda (answer)
       (when (= generation servo--generation)
         (if (equal (plist-get answer :status) "error")
             (funcall (or on-error #'servo-chrome--fail)
                      (or (plist-get answer :message) "unknown error"))
           (funcall callback answer))))
     servo-chrome-client)))

;;; The tab

(defun servo-chrome--get-tab (callback)
  "Call CALLBACK with Emacs's tab as a plist, or nil if it is gone."
  (servo-chrome--request
   "GET_ALL_TABS" nil
   (lambda (tabs)
     (funcall callback (cl-find servo-chrome--tab tabs
                                :key (lambda (tab) (plist-get tab :id)))))))

(defun servo-chrome--check-p (tab)
  "Non-nil if TAB is showing a robot check."
  (servo--robot-check-p (plist-get tab :title) (plist-get tab :url)))

(defun servo-chrome--when-ready (callback &optional told)
  "Call CALLBACK with the tab once it has loaded and shows no robot check.
TOLD is non-nil once the user has been told about a check."
  (servo-chrome--get-tab
   (lambda (tab)
     (cond
      ((null tab) (setq servo-chrome--tab nil)
       (servo-chrome--fail "the tab was closed; reload to open it again"))
      ((servo-chrome--check-p tab)
       (servo--set-busy "Robot check: pass it in the Chrome window")
       (unless told
         (message "This site wants a robot check.  Pass it in the Chrome window; the page then appears here"))
       (servo--later 1 (lambda () (servo-chrome--when-ready callback t))))
      ((not (equal (plist-get tab :status) "complete"))
       (servo--later 0.25 (lambda () (servo-chrome--when-ready callback told))))
      (t (when told (servo--set-busy "Loading"))
         (funcall callback tab))))))

(defun servo-chrome--open (url callback)
  "Show URL in Emacs's tab, then call CALLBACK."
  (servo-chrome--with-client
   (lambda ()
     (servo-chrome--get-tab
      (lambda (tab)
        (if (and tab (not (servo-chrome--check-p tab))
                 (string-match-p "\\`https?:" (or (plist-get tab :url) "")))
            (servo-chrome--leave url (plist-get tab :url) callback)
          ;; No tab yet, or one that must be left alone: use a new one.
          (servo-chrome--request
           "OPEN_TAB" `(:url ,url :active t)
           (lambda (new)
             (let ((old (and tab servo-chrome--tab)))
               (setq servo-chrome--tab (plist-get new :id))
               (when old
                 (servo-chrome--request "CLOSE_TAB" `(:id ,old) #'ignore #'ignore)))
             (servo--later 0.3 (lambda ()
                                 (servo-chrome--when-ready
                                  (lambda (_) (funcall callback))))))))))))
  (unless (timerp servo-chrome--timer)
    (setq servo-chrome--timer (run-at-time 1 1 #'servo-chrome--follow))))

(defun servo-chrome--leave (url from callback)
  "Send the tab from address FROM to URL, then call CALLBACK."
  (let ((deadline (+ (float-time) 3)))
    (servo-chrome--eval
     (format "window.__servoLeaving = 1; setTimeout(() => { %s }, 0); 'ok'"
             (format (if (equal (servo--base-url url) (servo--base-url from))
                         ;; Only the fragment may differ, which alone loads nothing.
                         "location.replace(%s); location.reload()"
                       "location.assign(%s)")
                     (json-serialize url)))
     (lambda (_)
       (cl-labels
           ((arrived ()
              (servo-chrome--when-ready
               (lambda (_)
                 (servo-chrome--eval
                  "String(!!window.__servoLeaving)"
                  (lambda (still-here)
                    (if (and (equal still-here "true")
                             (< (float-time) deadline))
                        (servo--later 0.2 #'arrived)
                      (funcall callback))))))))
         (servo--later 0.2 #'arrived)))
     t)))

;;; Following the tab

(defun servo-chrome--follow ()
  "Show the page of Emacs's tab if the tab has gone to another address.
The user may have moved it in Chrome, or a script of the page did."
  (cond
   ((not (and servo-chrome--tab servo--chrome (get-buffer "*servo*")))
    (cancel-timer servo-chrome--timer)
    (setq servo-chrome--timer nil servo-chrome--followed nil))
   ((and (not servo--busy) (get-buffer-window "*servo*" 'visible)
         (not (servo--occupied-p)) (browser-gt-connected-clients))
    (servo-chrome--request
     "GET_ALL_TABS" nil
     (lambda (tabs)
       (when-let* ((tab (cl-find servo-chrome--tab tabs
                                 :key (lambda (tab) (plist-get tab :id))))
                   (url (plist-get tab :url))
                   ((not servo--busy))
                   ((not (servo--occupied-p))))
         (with-current-buffer (servo--buffer)
           (cond
            ((equal (servo--base-url url) (servo--base-url (or servo-url "")))
             (setq servo-chrome--followed nil))
            ((and (string-match-p "\\`https?:" url)
                  (equal (plist-get tab :status) "complete")
                  (not (equal url servo-chrome--followed)))
             (setq servo-chrome--followed url
                   servo--origin (cons servo-url (servo--item-at-point)))
             (cl-incf servo--generation)
             (servo--set-busy "Following Chrome")
             (servo--refresh 'top servo-watch-delays))))))
     #'ignore))))

;;; Running code in the page

(defun servo-chrome--eval (code callback &optional once on-error tries)
  "Evaluate CODE in the tab and call CALLBACK with its value.
The page may go away meanwhile, so try again a few times, counted by TRIES,
unless ONCE is non-nil.  ON-ERROR is as for `servo-chrome--request'."
  (servo-chrome--when-ready
   (lambda (_)
     (let ((failed
            (lambda (text)
              (if (or once (>= (or tries 0) 8)
                      (string-match-p "denied\\|timeout\\|unavailable\\|connected" text))
                  (funcall (or on-error #'servo-chrome--fail) text)
                (servo--later 0.3 (lambda ()
                                    (servo-chrome--eval code callback once on-error
                                                        (1+ (or tries 0)))))))))
       (servo-chrome--request
        "EVAL_IN_ACTIVE_TAB" `(:code ,code :tabId ,servo-chrome--tab)
        (lambda (answer)
          (let ((frame (car (plist-get answer :result))))
            (if (or (null frame) (plist-get frame :error))
                (funcall failed (format "%s" (or (plist-get frame :error) "no result")))
              (funcall callback (plist-get frame :result)))))
        failed)))))

(defun servo-chrome--style ()
  "Return `cell.css', arranged to win over the page's own rules.
An early cascade layer makes its !important rules the strongest."
  (concat "@layer servo-cells{"
          (with-temp-buffer
            (insert-file-contents (expand-file-name "cell.css" servo--dir))
            (buffer-string))
          (format "html{scrollbar-width:none!important;box-sizing:border-box!important;width:%dpx!important;min-width:0!important;max-width:none!important;margin:0!important}"
                  (* servo--cell-width
                     (with-current-buffer (servo--buffer) servo--columns)))
          "}"))

(defun servo-chrome--script (script args callback on-error)
  "Run SCRIPT, a function body, with ARGS; call CALLBACK or ON-ERROR.
The character grid is applied only while a page is being measured."
  (servo-chrome--eval
   (concat
    "(() => { const run = () => (function() {" script "\n}).apply(null, "
    (json-serialize (vconcat args)) ");\n"
    (if (not (eq script servo--snapshot-script)) "return run(); })()"
      (concat
       "const sheet = new CSSStyleSheet(), before = [...document.adoptedStyleSheets];"
       "sheet.replaceSync(" (json-serialize (servo-chrome--style)) ");"
       "document.adoptedStyleSheets = [...before, sheet];"
       ;; ASCII only: a long answer arrives in pieces, which may split a character.
       "try { return run().replace(/[^\\x00-\\x7f]/g, c => '\\\\u' + c.charCodeAt(0).toString(16).padStart(4, '0')); }"
       "finally { document.adoptedStyleSheets = before; } })()")))
   callback (eq script servo--act-script) on-error))

(defun servo-chrome--close ()
  "Close Emacs's tab."
  (when (and servo-chrome--tab (featurep 'browser-gt) (browser-gt-connected-clients))
    (servo-chrome--request "CLOSE_TAB" `(:id ,servo-chrome--tab) #'ignore #'ignore))
  (setq servo-chrome--tab nil))

(provide 'servo-chrome)
;;; servo-chrome.el ends here
