;;; elagent-llm.el --- llm.el wrapper for elagent -*- lexical-binding: t; -*-

;;; Commentary:

;; The only file that talks to llm.el: provider construction, prompt
;; building, converting the tool registry into llm tool definitions,
;; and the async chat call.  llm.el executes tool calls itself through
;; the async wrappers built here, which route every call through
;; `elagent-tools-dispatch' (audit log, kill switch, genome guard).
;;
;; Tool definitions are rebuilt from the registry on EVERY chat call,
;; so a tool the agent registers mid-session is offered to the model on
;; the very next iteration without restart (spec §6, milestone M2).

;;; Code:

(require 'cl-lib)
(require 'elagent-tools)
(require 'llm nil t)

(defvar elagent-genome-dir)
(defvar elagent-llm-provider)
(defvar elagent-llm-model)

(declare-function llm-make-chat-prompt "llm")
(declare-function llm-make-tool "llm")
(declare-function llm-chat-async "llm")
(declare-function make-llm-claude "llm-claude")
(declare-function auth-source-pick-first-password "auth-source")

(defconst elagent-llm--improve-addendum
  "The current task is a SELF-IMPROVEMENT task. Work primarily with the
genome tools: genome-read to inspect your source, genome-edit to stage
changes, genome-commit to run the test-gated pipeline. Add an ERT test
for any new behavior (the test file is append-only). Remember that
elagent-core.el is the kernel: edits to it only load on next restart."
  "Extra system-prompt text appended for `elagent-improve' sessions.")

(defun elagent-llm--require ()
  (unless (require 'llm nil t)
    (user-error "elagent: the `llm' package is required — install it from GNU ELPA")))

(defun elagent-llm--provider ()
  "Return the configured llm provider, auto-building Claude when unset."
  (or elagent-llm-provider
      (setq elagent-llm-provider (elagent-llm--default-provider))))

(defun elagent-llm--default-provider ()
  (unless (require 'llm-claude nil t)
    (user-error "elagent: set `elagent-llm-provider' (llm-claude is unavailable)"))
  (require 'auth-source)
  (let ((key (auth-source-pick-first-password :host "api.anthropic.com")))
    (unless key
      (user-error
       "elagent: no auth-source entry for api.anthropic.com — add one or set `elagent-llm-provider'"))
    (make-llm-claude :key key :chat-model elagent-llm-model)))

(defun elagent-llm--system-prompt (improve)
  "Read prompts/system.md from the genome; IMPROVE appends the genome bias."
  (let* ((file (expand-file-name "prompts/system.md" elagent-genome-dir))
         (base (if (file-readable-p file)
                   (with-temp-buffer
                     (insert-file-contents file)
                     (buffer-string))
                 "You are elagent, an agent running inside GNU Emacs.")))
    (if improve
        (concat base "\n\n" elagent-llm--improve-addendum)
      base)))

(defun elagent-llm--tools ()
  "Build llm.el tool definitions from the registry, fresh."
  (mapcar (lambda (entry)
            (elagent-llm--make-tool (car entry) (cdr entry)))
          (elagent-tools-list)))

(defun elagent-llm--make-tool (name props)
  (llm-make-tool
   :name name
   :description (plist-get props :description)
   :args (mapcar (lambda (a)
                   (list :name (plist-get a :name)
                         :description (plist-get a :description)
                         :type (plist-get a :type)
                         :optional (plist-get a :optional)))
                 (plist-get props :args))
   :async t
   :function (lambda (callback &rest args)
               (elagent-tools-dispatch name args callback))))

(defun elagent-llm-make-prompt (task &optional improve)
  "Build a fresh llm chat prompt for TASK; IMPROVE biases toward the genome."
  (elagent-llm--require)
  (llm-make-chat-prompt task
                        :context (elagent-llm--system-prompt improve)
                        :tools (elagent-llm--tools)))

(defun elagent-llm--set-prompt-tools (prompt tools)
  "Set the tools slot of PROMPT to TOOLS.
Built with `eval' at runtime because the `llm-chat-prompt' struct only
exists once llm.el is loaded — a compile-time `setf' on its accessor
would fail to macroexpand when llm.el is absent (e.g. in batch tests)."
  (eval `(setf (cl-struct-slot-value 'llm-chat-prompt 'tools ,prompt) ',tools)
        t))

(defun elagent-llm-chat (prompt on-response on-error)
  "Send PROMPT via `llm-chat-async'; tools are rebuilt from the registry.
ON-RESPONSE receives the final text (a string) or, when llm.el executed
a round of tool calls, the list of their results.  ON-ERROR receives a
formatted error string."
  (elagent-llm--require)
  (elagent-llm--set-prompt-tools prompt (elagent-llm--tools))
  (llm-chat-async (elagent-llm--provider) prompt
                  on-response
                  (lambda (type message)
                    (funcall on-error (format "%s — %s" type message)))))

(provide 'elagent-llm)

;;; elagent-llm.el ends here
