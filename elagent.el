;;; elagent.el --- Self-improving agent harness for Emacs -*- lexical-binding: t; -*-

;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (llm "0.18.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/MunGell/elagent

;;; Commentary:

;; Entry point for elagent: configuration variables, user commands, and
;; the `C-c a' keymap.  See elagent-spec.md for the design.
;;
;; The agent's own source directory (the "genome") is a git repository;
;; the agent can modify itself only through the test-gated pipeline in
;; elagent-genome.el.

;;; Code:

(defgroup elagent nil
  "Self-improving agent harness running inside Emacs."
  :group 'tools
  :prefix "elagent-")

(defvar elagent-genome-dir
  (file-name-as-directory
   (file-name-directory (or load-file-name (buffer-file-name) default-directory)))
  "Directory containing the agent's own source (the genome git repo).")

(defcustom elagent-workdir elagent-genome-dir
  "Default working directory for the shell and file tools.
Paths outside it are allowed but flagged in the log.  Git-tracked files
in the genome repo are write-protected regardless of this setting."
  :type 'directory)

(defcustom elagent-max-iterations 25
  "Maximum LLM round-trips per session before the loop aborts."
  :type 'natnum)

(defcustom elagent-shell-timeout 120
  "Seconds before a `shell' tool process is killed."
  :type 'natnum)

(defcustom elagent-llm-max-retries 3
  "How many times a failed LLM call is retried before the session stops.
Transient provider errors (rate limits, overload, network) are retried
with exponential backoff; only after this many retries fail in a row is
the session finished as stopped."
  :type 'natnum)

(defcustom elagent-llm-retry-delay 2
  "Base delay in seconds before retrying a failed LLM call.
Doubles on each consecutive failure (exponential backoff)."
  :type 'number)

(defcustom elagent-read-file-max-bytes 200000
  "Maximum bytes returned by the read-file tool (larger files are truncated)."
  :type 'natnum)

(defcustom elagent-llm-provider nil
  "An llm.el provider object, or nil to auto-configure Claude.
When nil, elagent builds an `llm-claude' provider using
`elagent-llm-model' and an API key from auth-source
\(machine api.anthropic.com)."
  :type '(choice (const :tag "Auto (Claude via auth-source)" nil) sexp))

(defcustom elagent-llm-model "claude-opus-5"
  "Chat model used when auto-configuring the default Claude provider."
  :type 'string)

(defcustom elagent-bind-keys t
  "When non-nil, bind `elagent-command-map' to \\`C-c a' at load time."
  :type 'boolean)

(require 'elagent-io)
(require 'elagent-tools)
(require 'elagent-genome)
(require 'elagent-llm)
(require 'elagent-core)

;;;###autoload
(defun elagent-run (task)
  "Prompt for TASK and start the agent loop."
  (interactive "sTask: ")
  (elagent-core-start task))

;;;###autoload
(defun elagent-improve (prompt)
  "Start a self-improvement session for PROMPT.
Shorthand for a task of the form \"Improve yourself: ...\" with the
system prompt biased toward the genome tools."
  (interactive "sImprove yourself: ")
  (elagent-core-start (concat "Improve yourself: " prompt) 'improve))

(defun elagent-status ()
  "Show the current session state in the echo area."
  (interactive)
  (if (null elagent--session)
      (message "elagent: no session yet")
    (message "elagent: %s — task %S, iteration %d/%d"
             (elagent-session-status elagent--session)
             (elagent-session-task elagent--session)
             (elagent-session-iteration elagent--session)
             elagent-max-iterations)))

(defun elagent-stop ()
  "Kill switch: set the cancel flag on the running session."
  (interactive)
  (if (and elagent--session (elagent-core-busy-p))
      (progn
        (setf (elagent-session-cancel elagent--session) t)
        (elagent-io-log "⛔ kill switch pressed — cancelling at next checkpoint")
        (message "elagent: cancelling..."))
    (message "elagent: no active session")))

(defun elagent-log ()
  "Pop to the *elagent-log* buffer."
  (interactive)
  (elagent-io-pop-to-log))

(defvar elagent-command-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "r") #'elagent-run)
    (define-key map (kbd "i") #'elagent-improve)
    (define-key map (kbd "s") #'elagent-status)
    (define-key map (kbd "k") #'elagent-stop)
    (define-key map (kbd "b") #'elagent-rollback)
    (define-key map (kbd "l") #'elagent-log)
    map)
  "Keymap for elagent commands, bound to \\`C-c a' by default.")

(when elagent-bind-keys
  (global-set-key (kbd "C-c a") elagent-command-map))

(provide 'elagent)

;;; elagent.el ends here
