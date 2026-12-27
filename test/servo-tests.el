;;; servo-tests.el --- Tests for servo -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Adam Sanchez
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Run: emacs -Q --batch -L . -l test/servo-tests.el -f ert-run-tests-batch-and-exit
;; Uses only the local pages in test/pages; needs install.sh to have been run.

(require 'ert)
(require 'servo)

(defconst est--pages
  (expand-file-name "pages/" (file-name-directory (or load-file-name buffer-file-name))))

(defun est--wait ()
  "Wait until the browser is idle."
  (let ((deadline (+ (float-time) 20)))
    (while (and servo--busy (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (should-not servo--busy)))

(defun est--open (page)
  (cl-letf (((symbol-function 'servo--wanted-columns) (lambda () 78)))
    (servo (concat est--pages page))
    (est--wait)))

(defun est--find (text)
  (goto-char (point-min))
  (search-forward text)
  (goto-char (match-beginning 0)))

(defmacro est--with-page (page &rest body)
  (declare (indent 1))
  `(unwind-protect
       (progn (est--open ,page)
              (with-current-buffer "*servo*" ,@body))
     (when (get-buffer "*servo*") (kill-buffer "*servo*"))))

(ert-deftest est-grid-layout-and-javascript ()
  (est--with-page "grid.html"
                  (est--find "Nav1")
                  (let ((line (buffer-substring (line-beginning-position) (line-end-position))))
                    (should (string-match-p "Nav1 +MAIN link body.* +ASIDE text" line)))
                  (est--find "HEADER") (est--find "FROM-JS")
                  (goto-char (point-min))
                  (should-not (search-forward "HIDDEN" nil t))))

(ert-deftest est-wide-characters-align ()
  (est--with-page "cjk.html"
                  (est--find "right")
                  (should (= (current-column) (progn (est--find "right") 21)))
                  (goto-char (point-min))
                  (let ((n 0)) (while (re-search-forward "[日本語テキスト]" nil t) (cl-incf n))
                       (should (= n 14)))))

(ert-deftest est-content-details ()
  (est--with-page "links.html"
                  (should (equal servo--title "Links page"))
                  (est--find "• first point")
                  (est--find "3. third") (est--find "4. fourth")
                  (est--find "Emacs[1] rocks")
                  ;; Late script ran, and saw none of our temporary wrappers.
                  (let ((deadline (+ (float-time) 6)))
                    (while (and (not (progn (goto-char (point-min)) (search-forward "LATE-JS" nil t)))
                                (< (float-time) deadline))
                      (accept-process-output nil 0.05)))
                  (est--find "LATE-JS 0")
                  (goto-char (point-min))
                  (should-not (search-forward "SECRET" nil t))))

;; Whether the text at point is displayed underlined.
(defun est--underlined-p ()
  (cl-some (lambda (face) (eq t (face-attribute face :underline nil t)))
           (ensure-list (get-text-property (point) 'face))))

(ert-deftest est-links-are-underlined ()
  (est--with-page "links.html"
    (est--find "the grid page")
    (dotimes (_ (length "the grid page"))
      (should (est--underlined-p))
      (forward-char))
    (should-not (est--underlined-p))
    (est--find "Big heading")
    (should-not (est--underlined-p))))

(ert-deftest est-links-stay-underlined-with-font-lock ()
  ;; Batch Emacs has no Font Lock; turn it on as a user's keywords would.
  (est--with-page "links.html"
    (let ((noninteractive nil))
      (font-lock-add-keywords nil '(("no such text" . 'bold)))
      (font-lock-mode 1)
      (font-lock-flush)
      (font-lock-ensure))
    (should font-lock-mode)
    (est--find "the grid page")
    (should (est--underlined-p))))

(ert-deftest est-links-history-and-anchors ()
  (cl-letf (((symbol-function 'servo--wanted-columns) (lambda () 78)))
    (est--with-page "links.html"
                    (goto-char (point-min))
                    (servo-next-link)
                    (should (looking-at "the grid page"))
                    (servo-next-link)
                    (should (looking-at "jump down"))
                    (servo-follow)
                    (should (looking-at "Far section"))
                    (servo-back)
                    (should (looking-at "jump down"))
                    (servo-next-link)
                    (should-error (servo-follow) :type 'user-error)
                    (servo-previous-link) (servo-previous-link)
                    (servo-follow) (est--wait)
                    (est--find "HEADER")
                    (servo-back) (est--wait)
                    (should (looking-at "the grid page"))
                    (servo-forward) (est--wait)
                    (est--find "HEADER"))))

(ert-deftest est-relayout-keeps-page ()
  (est--with-page "links.html"
                  (est--find "Far")
                  (let ((width 50))
                    (cl-letf (((symbol-function 'servo--wanted-columns) (lambda () width)))
                      (set-window-buffer nil (current-buffer))
                      (set-window-point nil (point))
                      (servo--relayout (current-buffer))
                      (should servo--busy)
                      (est--wait)
                      (should (= servo--columns 50))
                      (should (looking-at "Far section"))))))

(ert-deftest est-port-is-loopback-only ()
  (est--with-page "grid.html"
                  (let ((addresses (servo--listen-addresses servo--port)))
                    (should addresses)
                    (should (cl-every #'servo--loopback-p addresses)))))

(ert-deftest est-refuses-exposed-port ()
  (cl-letf (((symbol-function 'servo--listen-addresses) (lambda (_) '("00000000"))))
    (servo (concat est--pages "grid.html"))
    (est--wait)
    (should-not servo--session)
    (should-not servo--process)
    (kill-buffer "*servo*")))

(ert-deftest est-recovers-after-crash ()
  (est--with-page "grid.html"
                  (signal-process servo--process 'KILL)
                  (let ((deadline (+ (float-time) 5)))
                    (while (and servo--process (< (float-time) deadline))
                      (accept-process-output nil 0.05)))
                  (should-not servo--process)
                  (servo-reload) (est--wait)
                  (est--find "HEADER")))

(ert-deftest est-normalize ()
  (should (equal (servo--normalize "gnu.org/software") "https://gnu.org/software"))
  (should (equal (servo--normalize "http://a.b/") "http://a.b/"))
  (should (equal (servo--normalize "localhost:8080/x") "http://localhost:8080/x"))
  (should (string-prefix-p servo-search-prefix (servo--normalize "what is emacs?")))
  (should (string-prefix-p servo-search-prefix (servo--normalize "javascript:alert(1)"))))

(ert-deftest est-evil-never-stays-in-insert-state ()
  (skip-unless (require 'evil nil t))
  (unwind-protect
      (est--with-page "links.html"
        (evil-local-mode 1)
        (set-window-buffer nil (current-buffer))
        (dolist (key '("a" "A" "I" "R"))
          (execute-kbd-macro key)
          (should (eq evil-state 'normal))
          (should (eq (key-binding "o") 'servo))))
    (evil-mode -1)))

;;; Forms, over HTTP because browsers do not submit forms to files.

(defun est--serve ()
  "Serve test/pages on a free loopback port."
  (make-network-process
   :name "est-http" :server t :host "127.0.0.1" :service t :family 'ipv4 :noquery t :coding 'binary
   :filter (lambda (p request)
             (when (string-match "\\`GET /\\([a-z]+\\.html\\)?" request)
               (let ((file (match-string 1 request)))
                 (process-send-string
                  p (if (not file) "HTTP/1.1 404 No\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                      (let ((body (with-temp-buffer
                                    (set-buffer-multibyte nil)
                                    (insert-file-contents-literally (concat est--pages file))
                                    (buffer-string))))
                        (format "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
                                (length body) body))))
                 (process-send-eof p))))))

(defmacro est--with-form (&rest body)
  `(cl-letf* ((server (est--serve))
              ((symbol-function 'servo--wanted-columns) (lambda () 78)))
     (unwind-protect
         (progn (servo (format "http://127.0.0.1:%d/form.html" (process-contact server :service)))
                (est--wait)
                (with-current-buffer "*servo*" ,@body))
       (when (get-buffer "*servo*") (kill-buffer "*servo*"))
       (delete-process server))))

(defun est--await (text)
  "Wait for TEXT to appear on the page."
  (let ((deadline (+ (float-time) 6)))
    (while (and (not (save-excursion (goto-char (point-min)) (search-forward text nil t)))
                (< (float-time) deadline))
      (accept-process-output nil 0.05)))
  (est--find text) (est--wait))

(ert-deftest est-form-controls-are-visible ()
  (est--with-form
   (dolist (text '("[Your name " "[•••••••" "[ ] Newsletter" "(•) Small" "( ) Large" "[Red" "▾]"
                   "[line one↵line two" "[frozen" "[Send it]" "[Icon only]" "[Icon link]" "[live field"))
     (est--find text))
   (goto-char (point-min))
   (should-not (search-forward "SECRET" nil t))
   (should-not (string-match-p "hunter2" (format "%S" (append servo--links nil))))
   (est--find "[frozen")
   (should-error (servo-follow) :type 'user-error)))

(ert-deftest est-form-fill-in-and-submit ()
  (est--with-form
   (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "Zoé 日本"))
             ((symbol-function 'read-passwd) (lambda (&rest _) "s3cret"))
             ((symbol-function 'completing-read) (lambda (&rest _) "Green")))
     (est--find "[Your name") (servo-follow) (est--wait) (est--find "[Zoé 日本")
     (est--find "[••") (servo-follow) (est--wait) (est--find "[•••••• ")
     (est--find "[ ] News") (servo-follow) (est--wait) (est--find "[x] News")
     (est--find "( ) Large") (servo-follow) (est--wait) (est--find "(•) Large") (est--find "( ) Small")
     (est--find "[Red") (servo-follow) (est--wait) (est--find "[Green")
     (est--find "Send it") (servo-follow))
   (est--await "GOT name=Zoé 日本")
   (let ((text (replace-regexp-in-string "[ \n]+" " " (buffer-string))))
     (dolist (part '("code=s3cret" "news=yes" "size=l" "color=g" "go=1"))
       (should (string-search part text))))
   ;; The form page went into the history.
   (should (= 1 (length servo--back)))
   (servo-back) (est--wait)
   (should (string-suffix-p "form.html" servo-url))))

(ert-deftest est-form-search-box-submits-at-once ()
  (est--with-form
   (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "emacs")))
     (goto-char (aref servo--link-positions
                      (seq-position servo--links "Search box"
                                    (lambda (l s) (and (hash-table-p l) (equal s (gethash "label" l)))))))
     (servo-edit-field))
   (est--await "GOT q=emacs")))

(ert-deftest est-form-scripted-controls ()
  (est--with-form
   (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "abc")))
     (est--find "[live field") (servo-follow) (est--await "ENTER-abc"))
   (est--find "[Icon only]") (servo-follow) (est--await "ICON-CLICKED")
   (should-not servo--back)))

(defun est--help-line (description)
  "Return the C-h m line ending in DESCRIPTION, with single spaces."
  (save-window-excursion
    (with-temp-buffer
      (servo-mode)
      (describe-mode)))
  (with-current-buffer "*Help*"
    (goto-char (point-min))
    (should (re-search-forward (concat "^.* " (regexp-quote description) "$")))
    (string-join (split-string (match-string-no-properties 0)) " ")))

(ert-deftest est-help-shows-plain-keys ()
  (skip-unless (not (bound-and-true-p evil-mode)))
  (should (equal (est--help-line "next / previous link") "Links TAB / S-TAB next / previous link"))
  (should (equal (est--help-line "back / forward") "l / r back / forward"))
  (should (equal (est--help-line "open an address or search") "Pages G open an address or search")))

;; Run with Evil on the load path to include this one.
(ert-deftest est-help-shows-evil-keys ()
  (skip-unless (require 'evil nil t))
  (unwind-protect
      (progn
        (evil-mode 1)
        (should (equal (est--help-line "next / previous link")
                       "Links TAB / S-TAB next / previous link"))
        (should (equal (est--help-line "back / forward") "H / L back / forward"))
        (should (equal (est--help-line "reload") "gr reload"))
        (should (equal (est--help-line "copy address of link or page")
                       "yu copy address of link or page"))
        ;; A changed key shows up at once.
        (evil-define-key* 'normal servo-mode-map "gR" #'servo-reload "gr" nil)
        (should (equal (est--help-line "reload") "gR reload")))
    (evil-define-key* 'normal servo-mode-map "gr" #'servo-reload "gR" nil)
    (evil-mode -1)))

(ert-deftest est-reload-retries-a-failed-first-load ()
  (with-temp-buffer
    (servo-mode)
    (cl-letf* ((loaded nil)
               ((symbol-function 'servo--load)
                (lambda (url &rest _) (push url loaded))))
      (should-error (servo-reload) :type 'user-error)
      (setq servo--requested-url "http://a.test/")
      (servo-reload)
      (setq servo-url "http://b.test/")
      (servo-reload)
      (should (equal loaded '("http://b.test/" "http://a.test/"))))))

;;; Frames

(ert-deftest est-frames-can-be-switched-and-are-not-copied ()
  (let ((servo-frames 'page))
    (est--with-page "frames.html"
      (est--find "┌──") (est--find "│ A framed paragraph")
      (should (get-text-property (point) 'servo-frame))
      (let ((copy (filter-buffer-substring (point-min) (point-max))))
        (should (string-match-p "A framed paragraph" copy))
        (should-not (string-match-p "[│─┌┐└┘]" copy))
        (should-not (string-match-p " $" copy)))
      (servo-cycle-frames) (est--wait) (should (eq servo-frames 'all))
      (est--find "│")
      (servo-cycle-frames) (est--wait) (should (eq servo-frames 'none))
      (goto-char (point-min))
      (should-not (re-search-forward "[│─┌┐└┘]" nil t))
      (est--find "A framed paragraph"))))

(ert-deftest est-style-sheet-text-and-page-left-alone ()
  (est--with-page "frames.html"
    (est--find "one · two")
    ;; A link that names itself only to screen readers.
    (est--find "[Log in]")
    ;; The page's own script saw the browser's layout before and after.
    (let (result)
      (servo--script "return document.documentElement.attributes.length + ' ' + document.querySelector('.half').getBoundingClientRect().width"
                     (lambda (value) (setq result value)))
      (while (not result) (accept-process-output nil 0.05))
      (should (equal result "0 382")))))

(ert-deftest est-layout-program-failure-is-reported ()
  (est--with-page "frames.html"
    (servo--set-busy "Testing")
    (servo--lay-out "{}" 'top)
    (est--wait)
    (est--find "A framed paragraph")
    (delete-process servo-layout--process)
    (servo-reload) (est--wait)
    (est--find "A framed paragraph")))

;;; Animations

(defun est--cpu-seconds ()
  "Return the processor time that Servo has used."
  (let ((attributes (process-attributes (process-id servo--process))))
    (float-time (alist-get 'time attributes))))

(ert-deftest est-animations-end-at-once-and-leave-servo-idle ()
  (est--with-page "animation.html"
    (est--find "blinking") (est--find "faded in")
    (sleep-for 1)
    (let ((before (est--cpu-seconds)) used)
      (sleep-for 2)
      (setq used (- (est--cpu-seconds) before))
      (message "Servo used %.2f s in 2 s" used)
      (should (< used 0.5)))))

;;; Labels

(defun est--labels ()
  "Return the labels shown, in page order, as (LABEL . TEXT-UNDER-IT)."
  (mapcar (lambda (o) (cons (substring-no-properties (overlay-get o 'display))
                            (buffer-substring-no-properties (overlay-start o) (overlay-end o))))
          (sort (seq-filter (lambda (o) (stringp (overlay-get o 'display)))
                            (overlays-in (point-min) (point-max)))
                (lambda (a b) (< (overlay-start a) (overlay-start b))))))

(defmacro est--typing (keys &rest body)
  "Evaluate BODY while KEYS are typed.  A function among them is called first."
  (declare (indent 1))
  `(let ((keys ,keys))
     (cl-letf (((symbol-function 'read-key)
                (lambda (&rest _)
                  (while (functionp (car keys)) (funcall (pop keys)))
                  (or (pop keys) (error "Too few keys")))))
       ,@body)))

(ert-deftest est-labels-follow-links ()
  (skip-unless (require 'avy nil t))
  (est--with-page "links.html"
    (let (labels occupied)
      (goto-char (point-min))
      (est--typing (list (lambda () (setq labels (est--labels) occupied (servo--occupied-p))) ?a)
        (servo-hint-move))
      (should (equal labels '(("s" . "t") ("a" . "j") ("d" . "s"))))
      (should occupied) (should-not (servo--occupied-p))
      (should (looking-at "jump down"))
      (should-not (est--labels)))
    ;; Quitting leaves everything as it was; other keys do nothing.
    (est--typing (list ?z ?\e) (servo-hint-follow))
    (should (looking-at "jump down"))
    (should-not (est--labels))
    (est--typing (list ?a) (servo-hint-follow))
    (should (looking-at "Far section"))
    (goto-char (point-min)) (set-window-start nil (point-min))
    (est--typing (list ?s) (servo-hint-follow))
    (est--wait) (est--find "FROM-JS")))

(ert-deftest est-labels-with-several-letters ()
  (skip-unless (require 'avy nil t))
  (est--with-page "links.html"
    (let ((servo-hint-keys "sa") labels)
      (goto-char (point-min))
      ;; DEL takes back the first letter.
      (est--typing (list (lambda () (setq labels (mapcar #'car (est--labels)))) ?a ?\d ?a ?a)
        (servo-hint-move))
      (should (= 3 (length labels)))
      (dolist (a labels)
        (dolist (b labels) (should (or (eq a b) (not (string-prefix-p a b))))))
      (should (looking-at "script"))
      ;; The page is replaced while a label is being typed.
      (should-error (est--typing (list (lambda () (let ((inhibit-read-only t)) (goto-char (point-min)) (insert "x"))) ?a ?a)
                      (servo-hint-follow))
                    :type 'user-error))))

(ert-deftest est-labels-only-what-is-in-view-and-usable ()
  (skip-unless (require 'avy nil t))
  (est--with-form
   (let ((all (servo--visible-links)))
     (dolist (pos all)
       (should-not (equal "frozen" (gethash "value" (let ((l (aref servo--links (get-text-property pos 'servo-link))))
                                                      (if (stringp l) (make-hash-table) l))))))
     (goto-char (car (last all))) (forward-line 0)
     (set-window-start nil (point))
     (should (< (length (servo--visible-links)) (length all))))))

;;; Names

(ert-deftest est-names-of-fields-and-icons ()
  (est--with-page "names.html"
    (est--find "[Find a page")
    ;; A visible label is not repeated.
    (est--find "Visible") (should-not (save-excursion (search-forward "Hidden name" nil t)))
    ;; Not the style sheet inside the button.
    (est--find "[Speak]") (should (equal (gethash "label" (servo--target-at-point)) "Speak"))))

(ert-deftest est-buttons-without-a-name ()
  "They show a dot, never text from outside them, and the menu stays in order."
  (est--with-page "menu.html"
    (let ((menu (lambda ()
                  (mapcar (lambda (line) (string-trim-right (truncate-string-to-width line 29)))
                          (split-string (buffer-substring-no-properties (point-min) (point-max)) "\n")))))
      (should (equal (seq-take (seq-remove #'string-empty-p (funcall menu)) 5)
                     '("  Getting Started [·]" "   Introduction" "   Concepts [·]" "   Glossary" "  Deployment [·]")))
      (est--find "Indexing") (est--find "Body text")
      ;; Without a size or a picture there is nothing to see in a browser either.
      (est--find "BeforeAfter") (est--find "[·] Drawn")
      (est--find "Concepts") (search-forward "[") (servo-follow) (est--await "Documents")
      (should (member "  Deployment [·]" (funcall menu))))))

;;; Tables

(ert-deftest est-tables-that-scroll-are-tables ()
  "Many sites make a table a block, so that it can scroll."
  (est--with-page "table.html"
    (est--find "Above")
    (dolist (row '("│ +File +│ BPW +│" "│ model\\.gguf │ 9\\.21 │" "│ other\\.gguf │ 8\\.50 │"))
      (should (re-search-forward row nil t)))
    (est--find "Below")
    (est--find "model.gguf") (servo-follow) (est--wait) (est--find "HEADER")))

;;; Hidden overflow

(ert-deftest est-only-what-a-browser-hides-is-hidden ()
  "What only our letters make too large for its box is shown."
  (est--with-page "hidden.html"
    (dolist (line '("^ *┌─+┐$" "^ *│name of a badge in a frame *│$" "^ *└─+┘$"))
      (should (re-search-forward line nil t))
      (forward-line 0))
    (est--find "First line")
    (should-not (save-excursion (search-forward "CUT-LINE" nil t)))
    ;; The table scrolls in a browser, so that all its columns can be reached.
    (est--find "column08") (est--find "8.88") (est--find "Below")))

(provide 'servo-tests)
;;; servo-tests.el ends here
