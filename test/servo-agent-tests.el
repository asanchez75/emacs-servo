;;; servo-agent-tests.el --- Tests for servo-agent -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Adam Sanchez
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Run: emacs -Q --batch -L . -l test/servo-agent-tests.el --eval '(ert-run-tests-batch-and-exit "^sat-")'
;; Like an agent, these tests know the page only from the text that is returned.

(require 'servo-tests)

(defmacro sat--with-page (page &rest body)
  "Open PAGE as an agent, bind the text to `page', and evaluate BODY."
  (declare (indent 1))
  ;; Served, because Servo drops what a form sends to a local file.
  `(cl-letf* (((symbol-function 'servo--wanted-columns) (lambda () 78))
              (server (est--serve))
              (page nil))
     (unwind-protect
         (progn (setq page (servo-agent-open (format "http://127.0.0.1:%d/%s" (process-contact server :service) ,page)))
                ,@body)
       (when (get-buffer "*servo*") (kill-buffer "*servo*"))
       (delete-process server))))

(defun sat--ref (before page)
  "Return the reference that follows the text BEFORE in PAGE."
  (should (string-match (concat (regexp-quote before) "[^{\n]*{\\(e[0-9]+\\)}") page))
  (match-string 1 page))

(defun sat--has (text page)
  (unless (string-search text page) (ert-fail (list text page))))

(ert-deftest sat-manual-is-found-and-names-what-exists ()
  (should (string-search "servo-agent-open" (documentation 'servo)))
  (should (string-search "servo-agent-help" (documentation 'servo-mode)))
  (let ((manual (servo-agent-help)) (start 0))
    (should (< (length manual) 4000))
    (while (string-match "(\\(servo-agent-[a-z-]+\\)" manual start)
      (setq start (match-end 0))
      (should (fboundp (intern (match-string 1 manual)))))))

(ert-deftest sat-open-returns-the-loaded-page ()
  (sat--with-page "links.html"
    (sat--has "Page: Links page" page)
    (sat--has "Browser: Servo" page)
    (sat--has "Big heading" page)
    (should-not servo--busy)
    (sat--has "FROM-JS" (servo-agent-click (sat--ref "the grid page" page)))
    (sat--has "Big heading" (servo-agent-back))
    (sat--has "FROM-JS" (servo-agent-forward))))

(ert-deftest sat-find-outline-links-and-anchors ()
  (sat--with-page "links.html"
    (sat--has "Far section" (servo-agent-outline))
    (should-not (string-search "first point" (servo-agent-outline)))
    (should (string-match-p "\\`[0-9]+: .*second point\\'" (servo-agent-find "SECOND")))
    (sat--has "No line" (servo-agent-find "nowhere"))
    (sat--has "grid.html" (servo-agent-links "grid"))
    (should-not (string-search "jump" (servo-agent-links "grid")))
    (should (string-match-p "\n\n[0-9]+: Far section" (servo-agent-click (sat--ref "jump down" page))))
    (should-error (servo-agent-click (sat--ref "script" page)))
    (sat--has "LATE-JS" (servo-agent-wait-for "LATE-JS"))
    (should-error (servo-agent-wait-for "NEVER" 1))))

(ert-deftest sat-forms ()
  (sat--with-page "form.html"
    (let ((name (sat--ref "Name" page)) (code (sat--ref "Code" page)))
      ;; Filling in a field does not submit, unless asked to; references last.
      (setq page (servo-agent-fill name "Ada"))
      (sat--has "[Ada" page)
      (should-not (string-search "GOT" page))
      (should (equal name (sat--ref "Name" page)))
      (should-error (servo-agent-fill code "secret"))
      (should-error (servo-agent-fill (sat--ref "Send it" page) "x"))
      (should-error (servo-agent-click name))
      (servo-agent-select (sat--ref "[Red" page) "green")
      (should (string-search "Red | Green" (cadr (should-error (servo-agent-select (sat--ref "[Green" (servo-agent-read)) "blue")))))
      (sat--has "[x]" (servo-agent-click (sat--ref "[ ]" page)))
      (setq page (servo-agent-click (sat--ref "Send it" page)))
      (sat--has "GOT name=Ada" page)
      (sat--has "news=yes" page)
      (sat--has "color=g" page)
      ;; That was another document.
      (sat--has "no longer" (cadr (should-error (servo-agent-click name))))
      (sat--has "unknown" (cadr (should-error (servo-agent-click "e99999"))))
      (sat--has "GOT q=clojure" (servo-agent-fill (sat--ref "[Search box" page) "clojure" t)))))

(ert-deftest sat-long-pages-come-in-parts ()
  (sat--with-page "form.html"
    (let* ((whole (servo-agent-read)) (servo-agent-max-chars 150) (line 1) (all "") part)
      (while line
        (setq part (servo-agent-read line)
              line (and (string-match "\\[more: (servo-agent-read \\([0-9]+\\))" part)
                        (string-to-number (match-string 1 part))))
        (should (< (length part) 700))
        (setq all (concat all part)))
      (dolist (text (cdr (split-string (cadr (split-string whole "\n\n")) "\n")))
        (sat--has text all)))))

(ert-deftest sat-works-inside-a-filter-with-one-connection ()
  "As in mate, which runs the Lisp of an agent while it reads the answer."
  (let* ((connections 0) result
         (count (lambda (&rest args) (unless (plist-get args :server) (cl-incf connections))))
         (process (make-process :name "sat" :command '("echo" "go") :noquery t
                                :filter (lambda (_ _)
                                          (setq result
                                                (condition-case err
                                                    (sat--with-page "links.html"
                                                      (servo-agent-click (sat--ref "the grid page" page)))
                                                  (error (format "%S" err))))))))
    (ignore process)
    (advice-add 'make-network-process :before count)
    (unwind-protect
        (with-timeout (20) (while (not result) (accept-process-output nil 0.05)))
      (advice-remove 'make-network-process count))
    (sat--has "FROM-JS" result)
    (should (= 1 connections))))

(ert-deftest sat-failures-are-errors ()
  (sat--with-page "links.html"
    (sat--has "Could not load" (servo-agent-open "http://localhost:1/"))
    (cl-letf (((symbol-function 'servo--robot-check-p) (lambda (&rest _) t)))
      (sat--has "robot check" (cadr (should-error (servo-agent-reload)))))
    ;; A page that does not arrive in time is no error: it may still come.
    (cl-letf (((symbol-function 'servo--refresh) #'ignore) (servo-agent-timeout 0.5))
      (sat--has "State: not ready" (servo-agent-reload)))
    (should-error (servo-agent-open "x" 'firefox))))

(provide 'servo-agent-tests)
;;; servo-agent-tests.el ends here
