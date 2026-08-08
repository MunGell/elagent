;;; elagent-io.el --- UI layer for elagent -*- lexical-binding: t; -*-

;;; Commentary:

;; The only file allowed to touch the UI.  All user-facing output from
;; the agent core and tools goes through the functions here: the
;; *elagent-log* buffer, per-session transcript files under
;; <genome>/logs/, and echo-area status messages.  A future daemon
;; split swaps this file's implementation for a socket transport.

;;; Code:

(defvar elagent-genome-dir)

(defvar elagent-io-log-buffer-name "*elagent-log*")

(defvar elagent-io--log-file nil
  "Transcript file for the current session, or nil before the first session.")

(define-derived-mode elagent-log-mode special-mode "elagent-log"
  "Major mode for the elagent session log."
  (setq-local truncate-lines nil))

(defun elagent-io--buffer ()
  (let ((buf (get-buffer-create elagent-io-log-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'elagent-log-mode)
        (elagent-log-mode)))
    buf))

(defun elagent-io--append (text)
  (with-current-buffer (elagent-io--buffer)
    (let ((inhibit-read-only t))
      (save-excursion
        (goto-char (point-max))
        (insert text))))
  (when elagent-io--log-file
    (ignore-errors
      (let ((coding-system-for-write 'utf-8))
        (write-region text nil elagent-io--log-file 'append 'silent)))))

(defun elagent-io-start-session-log (session-id)
  "Open a transcript file for SESSION-ID under the genome's logs/ directory."
  (let ((dir (expand-file-name "logs/" elagent-genome-dir)))
    (make-directory dir t)
    (setq elagent-io--log-file
          (expand-file-name (format "session-%s.log" session-id) dir))))

(defun elagent-io-log (fmt &rest args)
  "Append a timestamped line formatted from FMT and ARGS to the log."
  (elagent-io--append
   (concat (format-time-string "[%H:%M:%S] ")
           (apply #'format fmt args)
           "\n")))

(defun elagent-io-section (fmt &rest args)
  "Start a new visual section in the log, titled from FMT and ARGS."
  (elagent-io--append (concat "\n" (make-string 70 ?─) "\n"))
  (apply #'elagent-io-log fmt args))

(defun elagent-io-warn (fmt &rest args)
  "Log a warning line formatted from FMT and ARGS."
  (apply #'elagent-io-log (concat "⚠ " fmt) args))

(defun elagent-io-tool-call (name args)
  "Log the invocation of tool NAME with ARGS, verbatim."
  (elagent-io-log "→ %s %s" name
                  (mapconcat (lambda (a) (format "%S" a)) args " ")))

(defun elagent-io-tool-result (name result)
  "Log RESULT of tool NAME, verbatim."
  (elagent-io-log "← %s:\n%s" name result))

(defun elagent-io-message (who text)
  "Log a message TEXT attributed to WHO (e.g. \"agent\")."
  (elagent-io-log "%s:\n%s" who text))

(defun elagent-io-status (fmt &rest args)
  "Show a status line in the echo area."
  (message "elagent: %s" (apply #'format fmt args)))

(defun elagent-io-pop-to-log ()
  "Display the log buffer."
  (pop-to-buffer (elagent-io--buffer)))

(provide 'elagent-io)

;;; elagent-io.el ends here
