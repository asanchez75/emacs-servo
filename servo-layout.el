;;; servo-layout.el --- Run the layout program for servo -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Adam Sanchez
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The program in layout/ turns a snapshot of a page, recorded in the browser by
;; snapshot.js, into words and lines at places on a grid of characters.  It reads
;; requests and writes answers, one line of JSON each; see layout/src/main.rs.

;;; Code:

(require 'json)
(require 'subr-x)

(defcustom servo-layout-program
  (expand-file-name "layout/target/release/cellpage"
                    (file-name-directory (or load-file-name buffer-file-name default-directory)))
  "Path of the program that lays out pages.  Built by install.sh."
  :type 'file
  :group 'servo)

(defvar servo-layout--process nil)
(defvar servo-layout--waiting nil "Callbacks for the answers to come, oldest first.")

(defun servo-layout-stop ()
  "Stop the layout program."
  (when-let ((process servo-layout--process))
    (setq servo-layout--process nil servo-layout--waiting nil)
    (delete-process process)
    (when (buffer-live-p (process-buffer process)) (kill-buffer (process-buffer process)))))

(defun servo-layout--filter (process text)
  "Collect TEXT from PROCESS, and pass on each complete answer."
  (when (buffer-live-p (process-buffer process))
    (let (answers)
      (with-current-buffer (process-buffer process)
        (goto-char (point-max))
        (insert text)
        (goto-char (point-min))
        (while (search-forward "\n" nil t)
          (push (delete-and-extract-region (point-min) (point)) answers)))
      (dolist (answer (nreverse answers))
        (when-let ((callback (pop servo-layout--waiting)))
          (funcall callback (json-parse-string answer :null-object nil :false-object nil)))))))

(defun servo-layout--sentinel (process _event)
  "Tell whoever waits for PROCESS that it ended."
  (when (and (eq process servo-layout--process) (not (process-live-p process)))
    (let ((waiting servo-layout--waiting))
      (servo-layout-stop)
      (dolist (callback waiting)
        (funcall callback #s(hash-table test equal data ("error" "the layout program stopped")))))))

(defun servo-layout--start ()
  "Start the layout program unless it is running."
  (unless (process-live-p servo-layout--process)
    (unless (file-executable-p servo-layout-program)
      (user-error "The layout program is missing; run install.sh"))
    (servo-layout-stop)
    (setq servo-layout--process
          (make-process :name "servo-layout" :buffer (generate-new-buffer " *servo-layout*")
                        :command (list servo-layout-program)
                        :connection-type 'pipe :coding 'utf-8-unix :noquery t :stderr nil
                        :filter #'servo-layout--filter :sentinel #'servo-layout--sentinel))))

(defun servo-layout-request (snapshot columns frames callback)
  "Lay out SNAPSHOT in COLUMNS and call CALLBACK with the page, a hash table.
SNAPSHOT is JSON text, or nil for the last one again.  FRAMES is `page',
`all' or `none'.  If something goes wrong the table has the key \"error\"."
  (servo-layout--start)
  (setq servo-layout--waiting (append servo-layout--waiting (list callback)))
  (process-send-string
   servo-layout--process
   (format "{\"columns\":%d,\"frames\":\"%s\"%s}\n" columns frames
           (if snapshot (concat ",\"snapshot\":" snapshot) ""))))

(provide 'servo-layout)
;;; servo-layout.el ends here
