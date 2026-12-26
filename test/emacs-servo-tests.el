;;; emacs-servo-tests.el --- Tests for emacs-servo -*- lexical-binding: t; -*-

;; Run: emacs -Q --batch -L . -l test/emacs-servo-tests.el -f ert-run-tests-batch-and-exit
;; Uses only the local pages in test/pages; needs install.sh to have been run.

(require 'ert)
(require 'emacs-servo)

(defconst est--pages
  (expand-file-name "pages/" (file-name-directory (or load-file-name buffer-file-name))))

(defun est--wait ()
  "Wait until the browser is idle."
  (let ((deadline (+ (float-time) 20)))
    (while (and emacs-servo--busy (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (should-not emacs-servo--busy)))

(defun est--open (page)
  (cl-letf (((symbol-function 'emacs-servo--wanted-columns) (lambda () 78)))
    (emacs-servo (concat est--pages page))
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
    (should (equal emacs-servo--title "Links page"))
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

(ert-deftest est-links-history-and-anchors ()
  (cl-letf (((symbol-function 'emacs-servo--wanted-columns) (lambda () 78)))
    (est--with-page "links.html"
      (goto-char (point-min))
      (emacs-servo-next-link)
      (should (looking-at "the grid page"))
      (emacs-servo-next-link)
      (should (looking-at "jump down"))
      (emacs-servo-follow)
      (should (looking-at "Far section"))
      (emacs-servo-back)
      (should (looking-at "jump down"))
      (emacs-servo-next-link)
      (should-error (emacs-servo-follow) :type 'user-error)
      (emacs-servo-previous-link) (emacs-servo-previous-link)
      (emacs-servo-follow) (est--wait)
      (est--find "HEADER")
      (emacs-servo-back) (est--wait)
      (should (looking-at "the grid page"))
      (emacs-servo-forward) (est--wait)
      (est--find "HEADER"))))

(ert-deftest est-relayout-keeps-page ()
  (est--with-page "links.html"
    (est--find "Far")
    (let ((width 50))
      (cl-letf (((symbol-function 'emacs-servo--wanted-columns) (lambda () width)))
        (set-window-buffer nil (current-buffer))
        (set-window-point nil (point))
        (emacs-servo--relayout (current-buffer))
        (should emacs-servo--busy)
        (est--wait)
        (should (= emacs-servo--columns 50))
        (should (looking-at "Far section"))))))

(ert-deftest est-port-is-loopback-only ()
  (est--with-page "grid.html"
    (let ((addresses (emacs-servo--listen-addresses emacs-servo--port)))
      (should addresses)
      (should (cl-every #'emacs-servo--loopback-p addresses)))))

(ert-deftest est-refuses-exposed-port ()
  (cl-letf (((symbol-function 'emacs-servo--listen-addresses) (lambda (_) '("00000000"))))
    (emacs-servo (concat est--pages "grid.html"))
    (est--wait)
    (should-not emacs-servo--session)
    (should-not emacs-servo--process)
    (kill-buffer "*servo*")))

(ert-deftest est-recovers-after-crash ()
  (est--with-page "grid.html"
    (signal-process emacs-servo--process 'KILL)
    (let ((deadline (+ (float-time) 5)))
      (while (and emacs-servo--process (< (float-time) deadline))
        (accept-process-output nil 0.05)))
    (should-not emacs-servo--process)
    (emacs-servo-reload) (est--wait)
    (est--find "HEADER")))

(ert-deftest est-normalize ()
  (should (equal (emacs-servo--normalize "gnu.org/software") "https://gnu.org/software"))
  (should (equal (emacs-servo--normalize "http://a.b/") "http://a.b/"))
  (should (equal (emacs-servo--normalize "localhost:8080/x") "http://localhost:8080/x"))
  (should (string-prefix-p emacs-servo-search-prefix (emacs-servo--normalize "what is emacs?")))
  (should (string-prefix-p emacs-servo-search-prefix (emacs-servo--normalize "javascript:alert(1)"))))

(provide 'emacs-servo-tests)
;;; emacs-servo-tests.el ends here
