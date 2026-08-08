;;; elagent-tools.el --- Tool registry and v1 tools -*- lexical-binding: t; -*-

;;; Commentary:

;; The tool registry and the v1 tool implementations, plus the shared
;; git helpers and the genome write-guard.  Adding a tool is one
;; `elagent-register-tool' call — this is the primary self-improvement
;; surface.
;;
;; Enforcement (spec §8/§9): git-tracked files in the genome repo can
;; only change through the genome pipeline.  `write-file' refuses them
;; outright; `shell' and `eval-elisp' are wrapped in a guard that
;; snapshots the repo before the call and reverts any new modification
;; to tracked files (or a moved HEAD) afterwards.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'elagent-io)

(defvar elagent-genome-dir)
(defvar elagent-workdir)
(defvar elagent-shell-timeout)
(defvar elagent-read-file-max-bytes)

(declare-function elagent-core-cancelled-p "elagent-core")

;;;; Git helpers (shared with elagent-genome.el)

(defun elagent-git (&rest args)
  "Run git with ARGS in the genome repo.
Return a cons of (EXIT-CODE . OUTPUT) with stdout and stderr mixed."
  (with-temp-buffer
    (let ((code (apply #'call-process "git" nil t nil
                       "-C" (expand-file-name elagent-genome-dir) args)))
      (cons (if (integerp code) code -1)
            (string-trim-right (buffer-string))))))

(defun elagent-git-dirty-files ()
  "Return the tracked files with uncommitted modifications in the genome repo."
  (let ((out (cdr (elagent-git "status" "--porcelain" "--untracked-files=no"))))
    (mapcar (lambda (line)
              (let ((path (substring line (min 3 (length line)))))
                (if (string-match " -> " path)
                    (substring path (match-end 0))
                  path)))
            (split-string out "\n" t))))

(defun elagent-genome-file-tracked-p (path)
  "Return non-nil when PATH is a git-tracked file in the genome repo."
  (let ((rel (file-relative-name (expand-file-name path) elagent-genome-dir)))
    (and (not (string-prefix-p ".." rel))
         (zerop (car (elagent-git "ls-files" "--error-unmatch" "--" rel))))))

;;;; Registry

(defvar elagent--tools nil
  "Alist of tool NAME to a plist (:fn :description :args :async :genome-guard).")

(cl-defun elagent-register-tool (name &key fn description args async genome-guard)
  "Register (or replace) tool NAME in the registry.
FN implements the tool; async tools take a callback as their first
argument.  DESCRIPTION and ARGS (a list of plists with :name :type
:description :optional) become the tool definition offered to the LLM.
GENOME-GUARD wraps the call in the tracked-genome-file write guard."
  (setf (alist-get name elagent--tools nil nil #'equal)
        (list :fn fn :description description :args args
              :async async :genome-guard genome-guard))
  name)

(defun elagent-tools-list ()
  "Return the tool registry as an alist of NAME to properties."
  elagent--tools)

;;;; Genome write guard

(defun elagent-tools--genome-state ()
  "Snapshot (HEAD . DIRTY-TRACKED-FILES) of the genome repo."
  (cons (cdr (elagent-git "rev-parse" "HEAD"))
        (elagent-git-dirty-files)))

(defun elagent-tools--genome-guard (before result)
  "Revert genome changes made since snapshot BEFORE; annotate RESULT."
  (let ((notes nil)
        (after (elagent-tools--genome-state)))
    (unless (equal (car after) (car before))
      (elagent-git "reset" "--mixed" (car before))
      (push "HEAD moved and was reset back" notes)
      (setq after (elagent-tools--genome-state)))
    (let ((new (cl-remove-if (lambda (f) (member f (cdr before)))
                             (cdr after))))
      (when new
        (dolist (f new)
          (elagent-git "checkout" "--" f))
        (push (format "modified tracked genome files reverted: %s"
                      (string-join new ", "))
              notes)))
    (if (null notes)
        result
      (concat result
              "\n\nBLOCKED: " (string-join (nreverse notes) "; ")
              ". Tracked genome files can only change via genome-edit + genome-commit."))))

;;;; Dispatch

(defun elagent-tools-dispatch (name args callback)
  "Dispatch tool NAME with ARGS; call CALLBACK with the result string.
Logs the call and result verbatim, honors the kill switch, and applies
the genome write guard for tools registered with :genome-guard."
  (let ((entry (cdr (assoc name elagent--tools))))
    (cond
     ((null entry)
      (funcall callback (format "ERROR: unknown tool %S" name)))
     ((elagent-core-cancelled-p)
      (elagent-io-tool-call name args)
      (funcall callback "CANCELLED: the user pressed the kill switch. Stop working."))
     (t
      (elagent-io-tool-call name args)
      (let* ((guard (plist-get entry :genome-guard))
             (before (and guard (elagent-tools--genome-state)))
             (finish (lambda (result)
                       (let ((result (if guard
                                         (elagent-tools--genome-guard before result)
                                       result)))
                         (elagent-io-tool-result name result)
                         (funcall callback result)))))
        (condition-case err
            (if (plist-get entry :async)
                (apply (plist-get entry :fn) finish args)
              (funcall finish (apply (plist-get entry :fn) args)))
          (error
           (funcall finish (format "ERROR: %s" (error-message-string err))))))))))

;;;; Path helpers

(defun elagent-tools--inside-workdir-p (path)
  (string-prefix-p
   (file-truename (file-name-as-directory (expand-file-name elagent-workdir)))
   (file-truename path)))

(defun elagent-tools--resolve (path)
  "Resolve PATH against `elagent-workdir', flagging escapes in the log."
  (let ((full (expand-file-name path elagent-workdir)))
    (unless (elagent-tools--inside-workdir-p full)
      (elagent-io-warn "OUTSIDE WORKDIR: %s" full))
    full))

;;;; Tool implementations

(defun elagent-tool--noop ()
  "ok")

(defun elagent-tool--eval-elisp (form)
  "Evaluate every elisp form in the string FORM; return the last value printed."
  (let ((pos 0) (len (length form)) (result nil) (any nil))
    (condition-case err
        (progn
          (while (< pos len)
            (let ((parsed (read-from-string form pos)))
              (setq result (eval (car parsed) t)
                    any t
                    pos (cdr parsed))
              (while (and (< pos len)
                          (memq (aref form pos) '(?\s ?\t ?\n ?\r)))
                (cl-incf pos))))
          (if any (format "%S" result) "ERROR: empty input"))
      (error (format "ERROR: %s" (error-message-string err))))))

(defun elagent-tool--shell (callback command)
  "Run COMMAND in a shell asynchronously; CALLBACK gets output + exit status.
The process is killed after `elagent-shell-timeout' seconds.  Note: only
the direct child is killed on timeout; detached grandchildren may survive."
  (let* ((default-directory (file-name-as-directory
                             (expand-file-name elagent-workdir)))
         (_ (make-directory default-directory t))
         (buf (generate-new-buffer " *elagent-shell*"))
         (timer nil)
         (done nil)
         (finish (lambda (status)
                   (unless done
                     (setq done t)
                     (when timer (cancel-timer timer))
                     (let ((output (with-current-buffer buf (buffer-string))))
                       (kill-buffer buf)
                       (funcall callback (format "%s%s" output status))))))
         (proc (make-process
                :name "elagent-shell"
                :buffer buf
                :command (list shell-file-name shell-command-switch command)
                :connection-type 'pipe
                :sentinel (lambda (p _event)
                            (unless (process-live-p p)
                              (funcall finish (format "[exit %s]"
                                                      (process-exit-status p))))))))
    (setq timer (run-at-time
                 elagent-shell-timeout nil
                 (lambda ()
                   (when (process-live-p proc)
                     (kill-process proc)
                     (funcall finish (format "[TIMEOUT after %ss — process killed]"
                                             elagent-shell-timeout))))))))

(defun elagent-tool--read-file (path)
  (let ((full (elagent-tools--resolve path)))
    (cond
     ((not (file-exists-p full)) (format "ERROR: %s does not exist" full))
     ((not (file-readable-p full)) (format "ERROR: %s is not readable" full))
     (t
      (let ((size (file-attribute-size (file-attributes full))))
        (with-temp-buffer
          (insert-file-contents full nil 0 elagent-read-file-max-bytes)
          (concat (buffer-string)
                  (when (> size elagent-read-file-max-bytes)
                    (format "\n[TRUNCATED at %d bytes; file is %d bytes]"
                            elagent-read-file-max-bytes size)))))))))

(defun elagent-tool--write-file (path content)
  (let ((full (elagent-tools--resolve path)))
    (if (elagent-genome-file-tracked-p full)
        (format "BLOCKED: %s is a git-tracked genome file. Use genome-edit + genome-commit."
                full)
      (make-directory (file-name-directory full) t)
      (write-region content nil full nil 'silent)
      (format "Wrote %d chars to %s" (length content) full))))

(defun elagent-tool--list-buffers ()
  (mapconcat
   (lambda (buf)
     (with-current-buffer buf
       (format "%-40s %s%s"
               (buffer-name)
               major-mode
               (if buffer-file-name (concat "  " buffer-file-name) ""))))
   (cl-remove-if (lambda (b) (string-prefix-p " " (buffer-name b)))
                 (buffer-list))
   "\n"))

(defun elagent-tool--read-buffer (name)
  (let ((buf (get-buffer name)))
    (if (not buf)
        (format "ERROR: no buffer named %S" name)
      (with-current-buffer buf
        (buffer-substring-no-properties (point-min) (point-max))))))

(defun elagent-tool--edit-buffer (name start end text)
  (let ((buf (get-buffer name)))
    (if (not buf)
        (format "ERROR: no buffer named %S" name)
      (with-current-buffer buf
        (unless (and buffer-file-name
                     (elagent-tools--inside-workdir-p buffer-file-name))
          (elagent-io-warn "OUTSIDE WORKDIR: buffer %S%s" name
                           (if buffer-file-name
                               (format " (%s)" buffer-file-name)
                             " (not visiting a file)")))
        (if (or (< start 1) (> end (point-max)) (> start end))
            (format "ERROR: invalid region [%d, %d) — buffer has %d chars"
                    start end (buffer-size))
          (save-excursion
            (delete-region start end)
            (goto-char start)
            (insert text))
          (format "Edited buffer %S; region [%d, %d) replaced; buffer is now %d chars"
                  name start end (buffer-size)))))))

;;;; Default registry

(defun elagent-tools-register-defaults ()
  "Register the v1 tool set.  Idempotent."
  (elagent-register-tool "noop"
    :fn #'elagent-tool--noop
    :description "No-op health-check tool. Returns \"ok\". Used by the smoke check after genome reloads; do not remove.")
  (elagent-register-tool "eval-elisp"
    :fn #'elagent-tool--eval-elisp
    :genome-guard t
    :description "Evaluate Emacs Lisp form(s) in the live Emacs and return the printed value of the last form, or an error string. Full introspection and runtime redefinition are available; changes made here do not persist across restarts."
    :args '((:name "form" :type string :description "One or more elisp forms to evaluate, as text.")))
  (elagent-register-tool "shell"
    :fn #'elagent-tool--shell
    :async t
    :genome-guard t
    :description "Run a shell command asynchronously with cwd set to the workdir. Returns combined stdout+stderr plus the exit status. Killed after the configured timeout. Cannot modify git-tracked genome files."
    :args '((:name "command" :type string :description "The shell command line to run.")))
  (elagent-register-tool "read-file"
    :fn #'elagent-tool--read-file
    :description "Read a UTF-8 text file. Relative paths resolve against the workdir. Large files are truncated."
    :args '((:name "path" :type string :description "File path, relative to the workdir or absolute.")))
  (elagent-register-tool "write-file"
    :fn #'elagent-tool--write-file
    :genome-guard t
    :description "Write UTF-8 text to a file, creating parent directories. Relative paths resolve against the workdir. Refuses git-tracked genome files — use genome-edit for those."
    :args '((:name "path" :type string :description "File path, relative to the workdir or absolute.")
            (:name "content" :type string :description "The full new file content.")))
  (elagent-register-tool "list-buffers"
    :fn #'elagent-tool--list-buffers
    :description "List live buffers with their major mode and visited file, one per line."
    :args nil)
  (elagent-register-tool "read-buffer"
    :fn #'elagent-tool--read-buffer
    :description "Return the full text of a buffer by name."
    :args '((:name "name" :type string :description "The buffer name.")))
  (elagent-register-tool "edit-buffer"
    :fn #'elagent-tool--edit-buffer
    :description "Replace a region of a buffer. Positions are 1-based character positions; the region [start, end) is deleted and text inserted in its place."
    :args '((:name "name" :type string :description "The buffer name.")
            (:name "start" :type integer :description "1-based start position of the region.")
            (:name "end" :type integer :description "End position (exclusive).")
            (:name "text" :type string :description "Replacement text."))))

(elagent-tools-register-defaults)

(provide 'elagent-tools)

;;; elagent-tools.el ends here
