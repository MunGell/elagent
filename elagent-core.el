;;; elagent-core.el --- KERNEL: agent loop driver and session state -*- lexical-binding: t; -*-

;;; Commentary:

;; THE KERNEL.  This file holds the session struct and the loop driver
;; and is excluded from hot-reload: self-edits to it are test-gated and
;; committed like any other genome change, but take effect on the next
;; Emacs start.  This is what makes mid-session hot-reload safe — no
;; function on the live call stack is redefined under itself, and the
;; `cl-defstruct' never changes under a live instance.
;;
;; The core never touches the UI directly; all user-facing output goes
;; through elagent-io.el, and all agent-triggered actions go through
;; the tool dispatch table in elagent-tools.el.

;;; Code:

(require 'cl-lib)

(defvar elagent-max-iterations)
(defvar elagent-llm-max-retries)
(defvar elagent-llm-retry-delay)

(declare-function elagent-io-start-session-log "elagent-io")
(declare-function elagent-io-section "elagent-io")
(declare-function elagent-io-message "elagent-io")
(declare-function elagent-io-status "elagent-io")
(declare-function elagent-io-warn "elagent-io")
(declare-function elagent-llm-make-prompt "elagent-llm")
(declare-function elagent-llm-chat "elagent-llm")
(declare-function elagent-tools-dispatch "elagent-tools")

(cl-defstruct elagent-session
  id task status start-time iteration prompt cancel)

(defvar elagent--session nil
  "The current `elagent-session', or nil.  v1: one session at a time.")

(defun elagent-core-busy-p ()
  "Return non-nil while a session is actively running."
  (and elagent--session
       (memq (elagent-session-status elagent--session)
             '(running awaiting-llm))))

(defun elagent-core-cancelled-p ()
  "Return non-nil when the kill switch has been pressed."
  (and elagent--session (elagent-session-cancel elagent--session)))

(defun elagent-core-start (task &optional improve)
  "Start a new session for TASK; IMPROVE biases the system prompt.
Refuses with a minibuffer error while a session is already running."
  (when (elagent-core-busy-p)
    (user-error "elagent: session running — C-c a k (elagent-stop) to stop it first"))
  (let ((session (make-elagent-session
                  :id (format-time-string "%Y%m%d-%H%M%S")
                  :task task
                  :status 'running
                  :start-time (current-time)
                  :iteration 0)))
    (setq elagent--session session)
    (elagent-io-start-session-log (elagent-session-id session))
    (elagent-io-section "TASK: %s" task)
    (condition-case err
        (setf (elagent-session-prompt session)
              (elagent-llm-make-prompt task improve))
      (error
       (elagent-core--finish session 'stopped
                             (format "setup failed: %s" (error-message-string err)))
       (signal (car err) (cdr err))))
    (elagent-core--step session)
    session))

(defun elagent-core--step (session)
  "Run one iteration of the agent loop for SESSION."
  (cond
   ((elagent-session-cancel session)
    (elagent-core--finish session 'stopped "cancelled by user"))
   ((>= (elagent-session-iteration session) elagent-max-iterations)
    (elagent-core--finish session 'idle
                          (format "hit elagent-max-iterations (%d)"
                                  elagent-max-iterations)))
   (t
    (cl-incf (elagent-session-iteration session))
    (elagent-core--llm-call session 1))))

(defun elagent-core--llm-call (session attempt)
  "Issue the LLM request for SESSION's current iteration; ATTEMPT counts from 1.
The kill switch is honored here so it also covers retries scheduled by
`elagent-core--handle-llm-error'."
  (if (elagent-session-cancel session)
      (elagent-core--finish session 'stopped "cancelled by user")
    (setf (elagent-session-status session) 'awaiting-llm)
    (condition-case err
        (elagent-llm-chat
         (elagent-session-prompt session)
         (lambda (response) (elagent-core--handle-response session response))
         (lambda (errmsg) (elagent-core--handle-llm-error session attempt errmsg)))
      (error
       (elagent-core--finish session 'stopped
                             (format "LLM call failed: %s" (error-message-string err)))
       (signal (car err) (cdr err))))))

(defun elagent-core--handle-llm-error (session attempt errmsg)
  "Retry SESSION's failed LLM call with backoff; stop when retries run out.
A transient provider error (rate limit, overload, network) must not end
the session — the call is retried up to `elagent-llm-max-retries' times,
waiting `elagent-llm-retry-delay' seconds doubled per consecutive
failure, before the session is finished as stopped."
  (cond
   ((elagent-session-cancel session)
    (elagent-core--finish session 'stopped "cancelled by user"))
   ((> attempt elagent-llm-max-retries)
    (elagent-core--finish
     session 'stopped
     (format "LLM error (after %d retries): %s" elagent-llm-max-retries errmsg)))
   (t
    (let ((delay (* elagent-llm-retry-delay (expt 2 (1- attempt)))))
      (elagent-io-warn "LLM error (attempt %d/%d, retrying in %ss): %s"
                       attempt (1+ elagent-llm-max-retries) delay errmsg)
      (run-at-time delay nil #'elagent-core--llm-call session (1+ attempt))))))

(defun elagent-core--handle-response (session response)
  "Handle an LLM RESPONSE for SESSION.
A string is the final answer; anything else means llm.el ran a round of
tool calls (already dispatched and logged) and the loop continues."
  (setf (elagent-session-status session) 'running)
  (if (stringp response)
      (progn
        (elagent-io-message "agent" response)
        (elagent-core--finish session 'idle "task complete"))
    (elagent-core--step session)))

(defun elagent-core--finish (session status reason)
  (setf (elagent-session-status session) status)
  (elagent-io-section "SESSION END (%s): %s" status reason)
  (elagent-io-status "%s — %s" status reason))

(defun elagent--health-check ()
  "Post-reload smoke check: a trivial end-to-end tool dispatch.
Return t, or signal an error when the dispatch path is broken."
  (let (result)
    (elagent-tools-dispatch "noop" nil (lambda (r) (setq result r)))
    (unless (equal result "ok")
      (error "elagent health check failed: %S" result))
    t))

(provide 'elagent-core)

;;; elagent-core.el ends here
