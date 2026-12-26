;;; servo-tests.el --- Tests for servo -*- lexical-binding: t; -*-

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

(provide 'servo-tests)
;;; servo-tests.el ends here
