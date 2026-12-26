;;; servo-chrome-tests.el --- Tests for servo-chrome -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Adam Sanchez
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Run: emacs -Q --batch -L . -L DIR-OF-WEBSOCKET -l test/servo-chrome-tests.el --eval '(ert-run-tests-batch-and-exit "^sct-")'
;; Starts a throwaway headless Chrome with the browser-gt extension, and opens
;; only local pages in it.  Needs Node.  A copy of the extension uses a port of its
;; own, so that a Chrome that is in use does not connect to the tests.

(require 'servo-tests)
(require 'servo-chrome)

(defvar sct--requests nil)
(defvar sct--check-until 0)

(defun sct--page (path)
  "Return (HEADERS . BODY) for PATH."
  (pcase path
    ("/form.html" (cons "" (with-temp-buffer
                             (insert-file-contents (concat est--pages "form.html")) (buffer-string))))
    ("/a" (cons "" "<title>A</title><p>PAGE-A <a href=/b>to b</a> <a href='#far'>down</a><div style='height:3000px'></div><p id=far>FAR"))
    ;; Leaves by itself: after a change of the field, and only later than Emacs watches.
    ("/auto" (cons "" "<title>Auto</title><p>PAGE-AUTO <input aria-label=Find onchange=\"setTimeout(() => location = '/b', 1500)\"><button onclick=\"document.title = 'pressed'\">Press</button>"))
    ("/b" (cons "" "<title>B</title><p>PAGE-B"))
    ;; Strict CSP, and a page style that fights the character grid.
    ("/csp" (cons "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'\r\n"
                  "<title>C</title><style>#x p{font-size:40px!important;width:auto}</style><div id=x style='display:grid;grid-template-columns:300px 1fr'><p>LEFT</p><p>RIGHT</p></div>"))
    ;; Columns that only exist if a container is wide enough, one inside another.
    ("/container" (cons "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'\r\n"
                        "<title>Q</title><style>.c{container-type:inline-size;width:80%;padding:0 5px;box-sizing:border-box}.d{width:50%}.g{display:grid;grid-template-columns:200px 1fr}.w{display:contents}
@container (min-width: 500px){.r{grid-column:2;grid-row:1}}@container (min-width: 200px) and (max-width: 499px){.i{padding-left:100px}}</style>
<div class=c id=c><div class=g><div class=w><p class=r>RIGHT</p></div><p>LEFT</p></div><div class='c d' id=d style='color: red;'><p class=i>INNER</p></div></div>
<p><a href=#x style='position:absolute;clip:rect(1px,1px,1px,1px)'>UNSEEN</a>"))
    ("/long" (cons "" (concat "<title>L</title><p>"
                              (mapconcat (lambda (i) (format "é日本%d" i)) (number-sequence 1 12000) " ") " END-OF-PAGE")))
    ("/check" (if (< (float-time) sct--check-until)
                  (cons "" "<title>Just a moment...</title><p>checking<script>
new MutationObserver(() => fetch('/touched')).observe(document, {childList: true, subtree: true, attributes: true});
setInterval(() => document.adoptedStyleSheets.length && fetch('/touched'), 20);
setTimeout(() => location.reload(), 700)</script>")
                (cons "" "<title>In</title><p>PASSED-CHECK")))
    ("/attack" (cons "" (format "<title>X</title><p id=o>wait<script>
const w = new WebSocket('ws://127.0.0.1:%d');
w.onopen = () => w.send(JSON.stringify({id: '1', name: 'SCT', payload: {via: 'socket'}}));
w.onclose = () => o.textContent = 'SOCKET-CLOSED';
setTimeout(() => postMessage({source: 'browser-gt', name: 'SCT', payload: {via: 'relay'}}, '*'), 300)</script>" sct--port)))
    (_ '("" . "<title>none</title>"))))

(defun sct--serve ()
  (make-network-process
   :name "sct" :server t :host "127.0.0.1" :service t :family 'ipv4 :noquery t :coding 'binary
   :filter (lambda (p request)
             (when (string-match "\\`GET \\(/[^ ?]*\\)" request)
               (push (match-string 1 request) sct--requests)
               (let* ((page (sct--page (match-string 1 request)))
                      (body (encode-coding-string (cdr page) 'utf-8)))
                 (process-send-string
                  p (format "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n%sContent-Length: %d\r\nConnection: close\r\n\r\n%s"
                            (car page) (length body) body))
                 (process-send-eof p))))))

(defvar sct--server (sct--serve))
(defvar sct--dir (make-temp-file "servo-chrome-test" t))
(defvar sct--port (servo--free-port))
(setq browser-gt-port sct--port)
(copy-directory (expand-file-name "extension/build/chrome" servo-chrome-browser-gt-directory)
                (concat sct--dir "/extension") nil t t)
(let ((file (concat sct--dir "/extension/src/ws-client.js")))
  (with-temp-file file
    (insert-file-contents file)
    (while (search-forward "127.0.0.1:9130" nil t)
      (replace-match (format "127.0.0.1:%d" sct--port) t t))))
(defvar sct--ready nil "Non-nil once the test Chrome has set up the extension.")
(defvar sct--chrome
  (make-process :name "sct-chrome" :noquery t :buffer nil
                :filter (lambda (_ text) (when (string-search "toggle ok" text) (setq sct--ready t))) :connection-type 'pipe
                :command (list "node" (concat est--pages "../chrome.mjs") (concat sct--dir "/profile") "55"
                               (concat sct--dir "/extension"))))
(add-hook 'kill-emacs-hook
          (lambda () (when (process-live-p sct--chrome) (signal-process sct--chrome 'TERM) (sleep-for 0.5))
            (ignore-errors (delete-directory sct--dir t))))

(with-timeout (20 (error "The test Chrome did not start"))
  (while (not sct--ready) (accept-process-output nil 0.1)))

;; The Chrome above stands in for the one that would be started.
(fset 'servo-chrome--running-p (lambda () t))
(setq servo-chrome-sites '("127.0.0.1"))

(defun sct--open (path)
  (servo (format "http://127.0.0.1:%d%s" (process-contact sct--server :service) path))
  (est--wait))

(defmacro sct--with-page (path &rest body)
  (declare (indent 1))
  `(cl-letf (((symbol-function 'servo--wanted-columns) (lambda () 78)))
     (sct--open ,path)
     (with-current-buffer "*servo*" ,@body)))

(ert-deftest sct-1-links-history-and-reload ()
  (sct--with-page "/a"
    (est--find "PAGE-A")
    (should-not servo--process)
    (est--find "to b") (servo-follow) (est--wait) (est--find "PAGE-B")
    (servo-back) (est--wait) (should (looking-at "to b"))
    (est--find "down") (servo-follow) (should (looking-at "FAR"))
    (let ((n (cl-count "/a" sct--requests :test #'equal)))
      (servo-reload) (est--wait) (est--find "PAGE-A")
      (should (> (cl-count "/a" sct--requests :test #'equal) n)))))

(ert-deftest sct-2-grid-wins-over-page-rules-and-csp ()
  (sct--with-page "/csp"
    (est--find "LEFT") (should (= 1 (count-lines (point) (progn (est--find "RIGHT") (1+ (point))))))
    (should (<= 30 (current-column) 32))))

(ert-deftest sct-12-container-queries-hold-while-measuring ()
  (sct--with-page "/container"
    (est--find "LEFT") (should (= 2 (current-column)))
    (let ((row (line-number-at-pos)))
      (est--find "RIGHT") (should (= row (line-number-at-pos))) (should (= 22 (current-column))))
    (est--find "INNER") (should (= 13 (current-column)))
    (goto-char (point-min)) (should-not (search-forward "UNSEEN" nil t))
    ;; The page is as it was.
    (let (result)
      (servo--script "return [c.outerHTML.includes('x-cells'), c.hasAttribute('style'), d.getAttribute('style')].join()"
                     (lambda (value) (setq result value)))
      (with-timeout (5) (while (not result) (accept-process-output nil 0.05)))
      (should (equal result "false,false,color: red;")))))

(ert-deftest sct-3-long-answers-keep-their-characters ()
  (sct--with-page "/long"
    (est--find "END-OF-PAGE")
    (goto-char (point-min))
    (should-not (search-forward "\ufffd" nil t))
    (should (= 12000 (how-many "é")))
    (should (<= (apply #'max (mapcar #'string-width (split-string (buffer-string) "\n"))) 78))))

(ert-deftest sct-4-robot-check-is-left-alone ()
  (setq sct--check-until (+ (float-time) 2.5) sct--requests nil)
  (sct--with-page "/check"
    (est--find "PASSED-CHECK")
    (should (> (cl-count "/check" sct--requests :test #'equal) 1))
    (should-not (member "/touched" sct--requests))))

(ert-deftest sct-5-pages-cannot-connect ()
  (let (seen)
    (browser-gt-register-handler "SCT" (lambda (p) (push (plist-get p :via) seen) '((status . "ok"))))
    (sct--with-page "/attack"
      (est--await "SOCKET-CLOSED")
      (accept-process-output nil 1)
      (message "Reached Emacs from a page: %S" seen)
      (should-not (member "socket" seen))
      ;; browser-gt's own actions, which pages could trigger, are off by default.
      (should-not (assoc "EWW" browser-gt--handlers))
      (should-not (assoc "ORG_CAPTURE" browser-gt--handlers)))))

(ert-deftest sct-6-forms ()
  (sct--with-page "/form.html"
    (est--find "[•••••••")
    (should-error (servo-follow) :type 'user-error)
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "Zoé 日本")))
      (est--find "[Your name") (servo-follow) (est--wait))
    (est--find "Send it") (servo-follow) (est--await "GOT name=Zoé 日本")))

(ert-deftest sct-7-closed-tab-is-opened-again ()
  (sct--with-page "/a"
    (browser-gt-request "CLOSE_TAB" (list :id servo-chrome--tab))
    (servo-reload) (est--wait) (est--find "PAGE-A")
    (kill-buffer) (should-not servo-chrome--tab)))

;;; Following Chrome

(defun sct--in-chrome (code)
  "Run CODE in the tab, as if the user had done something in Chrome."
  (browser-gt-request "EVAL_IN_ACTIVE_TAB" (list :code code :tabId servo-chrome--tab)))

(ert-deftest sct-8-emacs-follows-a-late-change ()
  (sct--with-page "/auto"
    (est--find "PAGE-AUTO")
    (let ((servo-action-watch-delays nil))
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "x")))
        (est--find "[") (servo-follow) (est--await "PAGE-B")))
    (est--wait)
    (should (string-suffix-p "/b" servo-url))
    ;; The page left behind is in the history.
    (servo-back) (est--wait) (est--find "PAGE-AUTO")))

(ert-deftest sct-9-emacs-follows-chrome-but-not-while-typing ()
  (sct--with-page "/a"
    (accept-process-output nil 4)          ; Past the checks after loading.
    (cl-letf (((symbol-function 'active-minibuffer-window) #'selected-window))
      (sct--in-chrome "setTimeout(() => { location = '/b' }, 0); 1")
      (let ((end (+ (float-time) 3)))
        (while (< (float-time) end) (accept-process-output nil 0.1)))
      (est--find "PAGE-A"))
    (est--await "PAGE-B")))

(ert-deftest sct-10-entering-nothing-does-nothing ()
  (sct--with-page "/auto"
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "")))
      (est--find "[") (servo-follow))
    (let ((end (+ (float-time) 3)))
      (while (< (float-time) end) (accept-process-output nil 0.1)))
    (est--find "PAGE-AUTO")))

(ert-deftest sct-11-stale-page-is-refreshed ()
  (sct--with-page "/auto"
    (accept-process-output nil 4)
    ;; Same address, so there is nothing to follow, but another page.
    (sct--in-chrome "setTimeout(() => location.reload(), 0); 1")
    (accept-process-output nil 1)
    (est--find "Press") (servo-follow) (est--wait)
    (est--find "Press") (servo-follow) (est--wait)
    (should (equal servo--title "pressed"))))

;; Agents, and staying in Chrome

(ert-deftest sct-13-agent-stays-in-chrome-until-told ()
  (cl-letf (((symbol-function 'servo--wanted-columns) (lambda () 78)))
    (let* ((port (process-contact sct--server :service))
           (other (format "http://localhost:%d/b" port)) ; Not in `servo-chrome-sites'.
           (tab (lambda () (let (url)
                             (servo-chrome--get-tab (lambda (tab) (setq url (plist-get tab :url))))
                             (with-timeout (5) (while (not url) (accept-process-output nil 0.05)))
                             url))))
      (should (string-match-p "Browser: Chrome" (servo-agent-open (format "http://127.0.0.1:%d/a" port))))
      (let ((page (servo-agent-open other)))
        (should (string-match-p "Browser: Chrome" page))
        (should (string-match-p "PAGE-B" page)))
      (should (equal (funcall tab) other))
      (should (string-match-p "PAGE-A" (servo-agent-back)))
      ;; A script leaves the page 1.5 s after the field changed.
      (let* ((page (servo-agent-open (format "http://127.0.0.1:%d/auto" port)))
             (field (progn (string-match "\\[Find.*?\\]{\\(e[0-9]+\\)}" page) (match-string 1 page))))
        (should (string-match-p "PAGE-B" (servo-agent-fill field "x" t))))
      (should (string-match-p "Browser: Servo\n" (servo-agent-open other 'servo)))
      (should-not servo--chrome))))

(provide 'servo-chrome-tests)
;;; servo-chrome-tests.el ends here
