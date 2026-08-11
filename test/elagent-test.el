;;; elagent-test.el --- ERT suite for elagent -*- lexical-binding: t; -*-

;;; Commentary:

;; The fitness function (spec §8).  Runs standalone in batch:
;;   emacs -Q --batch -l test/elagent-test.el -f ert-run-tests-batch-and-exit
;;
;; This file is append-only for the agent: the genome pipeline refuses
;; any commit that reduces the test count or modifies existing content.
;; llm.el is not required — the loop tests stub the LLM layer.

;;; Code:

(require 'ert)
(require 'cl-lib)

(let ((here (file-name-directory (or load-file-name buffer-file-name))))
  (add-to-list 'load-path (expand-file-name ".." here)))

(require 'elagent)

;;;; Helpers

(defun elagent-test--dispatch (name args)
  "Synchronously dispatch tool NAME with ARGS; return the result string."
  (let (result)
    (elagent-tools-dispatch name args (lambda (r) (setq result r)))
    result))

(defun elagent-test--wait (pred &optional timeout)
  "Pump the event loop until PRED returns non-nil or TIMEOUT seconds pass."
  (let ((deadline (+ (float-time) (or timeout 60))))
    (while (and (not (funcall pred)) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (funcall pred)))

(defun elagent-test--make-fixture ()
  "Create a throwaway genome fixture: a git repo with code + a passing test.
Return its directory (with trailing slash)."
  (let* ((dir (file-name-as-directory (make-temp-file "elagent-fixture" t))))
    (make-directory (expand-file-name "test" dir) t)
    (write-region "(defun elagent-fixture-fn () 42)\n(provide 'elagent-fixture)\n"
                  nil (expand-file-name "elagent-fixture.el" dir) nil 'silent)
    (write-region (concat "(require 'ert)\n"
                          "(load (expand-file-name \"../elagent-fixture.el\""
                          " (file-name-directory (or load-file-name buffer-file-name))) nil t)\n"
                          "(ert-deftest elagent-fixture-test ()\n"
                          "  (should (= (elagent-fixture-fn) 42)))\n")
                  nil (expand-file-name "test/elagent-test.el" dir) nil 'silent)
    (let ((elagent-genome-dir dir))
      (elagent-git "init" "-q")
      (elagent-git "config" "user.email" "elagent@test")
      (elagent-git "config" "user.name" "elagent-test")
      (elagent-git "add" "-A")
      (elagent-git "commit" "-q" "-m" "fixture init"))
    dir))

(defmacro elagent-test--with-fixture (dirvar &rest body)
  "Run BODY with DIRVAR bound to a fresh fixture genome, then clean up."
  (declare (indent 1))
  `(let* ((,dirvar (elagent-test--make-fixture))
          (elagent-genome-dir ,dirvar)
          (elagent-genome--pending nil))
     (unwind-protect
         (progn ,@body)
       (delete-directory ,dirvar t))))

;;;; Registry integrity

(ert-deftest elagent-test-registry-integrity ()
  "Every registered tool has a function, description, and well-formed args."
  (should (assoc "noop" (elagent-tools-list)))
  (should (assoc "eval-elisp" (elagent-tools-list)))
  (should (assoc "genome-commit" (elagent-tools-list)))
  (dolist (entry (elagent-tools-list))
    (should (stringp (car entry)))
    (should (functionp (plist-get (cdr entry) :fn)))
    (should (stringp (plist-get (cdr entry) :description)))
    (dolist (arg (plist-get (cdr entry) :args))
      (should (stringp (plist-get arg :name)))
      (should (symbolp (plist-get arg :type)))
      (should (stringp (plist-get arg :description))))))

(ert-deftest elagent-test-health-check ()
  "The smoke check round-trips through the dispatch table."
  (should (elagent--health-check)))

;;;; Tool round-trips

(ert-deftest elagent-test-eval-elisp-roundtrip ()
  (should (equal (elagent-test--dispatch "eval-elisp" '("(+ 1 2)")) "3"))
  (should (equal (elagent-test--dispatch "eval-elisp" '("(* 2 3) (concat \"a\" \"b\")"))
                 "\"ab\"")))

(ert-deftest elagent-test-eval-elisp-error ()
  (let ((result (elagent-test--dispatch "eval-elisp" '("(error \"boom\")"))))
    (should (string-prefix-p "ERROR:" result))
    (should (string-match-p "boom" result))))

(ert-deftest elagent-test-file-roundtrip ()
  (let ((elagent-workdir (file-name-as-directory
                          (make-temp-file "elagent-workdir" t))))
    (unwind-protect
        (progn
          (should (string-match-p
                   "Wrote"
                   (elagent-test--dispatch "write-file" '("sub/fixture.txt" "hello elagent"))))
          (should (equal (elagent-test--dispatch "read-file" '("sub/fixture.txt"))
                         "hello elagent")))
      (delete-directory elagent-workdir t))))

(ert-deftest elagent-test-write-file-refuses-tracked-genome-file ()
  "write-file must refuse git-tracked genome files (spec §8 enforcement)."
  (elagent-test--with-fixture dir
    (let* ((elagent-workdir dir)
           (target (expand-file-name "elagent-fixture.el" dir))
           (before (with-temp-buffer (insert-file-contents target) (buffer-string)))
           (result (elagent-test--dispatch "write-file"
                                           (list target "overwritten"))))
      (should (string-match-p "BLOCKED" result))
      (should (equal before (with-temp-buffer
                              (insert-file-contents target)
                              (buffer-string)))))))

(ert-deftest elagent-test-buffer-tools-roundtrip ()
  (let ((buf (generate-new-buffer "elagent-test-fixture")))
    (unwind-protect
        (let ((name (buffer-name buf)))
          (with-current-buffer buf (insert "hello world"))
          (should (string-match-p (regexp-quote name)
                                  (elagent-test--dispatch "list-buffers" nil)))
          (should (equal (elagent-test--dispatch "read-buffer" (list name))
                         "hello world"))
          (should (string-match-p
                   "Edited"
                   (elagent-test--dispatch "edit-buffer" (list name 1 6 "howdy"))))
          (should (equal (with-current-buffer buf (buffer-string))
                         "howdy world")))
      (kill-buffer buf))))

(ert-deftest elagent-test-shell-roundtrip ()
  (let (result)
    (elagent-tools-dispatch "shell" '("echo elagent-shell-ok")
                            (lambda (r) (setq result r)))
    (should (elagent-test--wait (lambda () result) 15))
    (should (string-match-p "elagent-shell-ok" result))
    (should (string-match-p "\\[exit 0\\]" result))))

;;;; Core loop

(ert-deftest elagent-test-loop-terminates-at-max-iterations ()
  "With a stub LLM that always returns tool rounds, the loop hits the cap."
  (let ((elagent-max-iterations 3)
        (elagent--session nil)
        (calls 0))
    (cl-letf (((symbol-function 'elagent-llm-make-prompt)
               (lambda (&rest _) 'stub-prompt))
              ((symbol-function 'elagent-llm-chat)
               (lambda (_prompt on-response _on-error)
                 (cl-incf calls)
                 (funcall on-response '(("noop" . "ok"))))))
      (let ((session (elagent-core-start "stub task")))
        (should (= calls 3))
        (should (eq (elagent-session-status session) 'idle))))))

(ert-deftest elagent-test-loop-finishes-on-text ()
  "A plain-text LLM response ends the session as idle."
  (let ((elagent--session nil))
    (cl-letf (((symbol-function 'elagent-llm-make-prompt)
               (lambda (&rest _) 'stub-prompt))
              ((symbol-function 'elagent-llm-chat)
               (lambda (_prompt on-response _on-error)
                 (funcall on-response "all done"))))
      (let ((session (elagent-core-start "stub task")))
        (should (eq (elagent-session-status session) 'idle))
        (should (= (elagent-session-iteration session) 1))))))

(ert-deftest elagent-test-llm-error-is-retried-not-fatal ()
  "A transient LLM error does not end the session; the retry succeeds."
  (let ((elagent--session nil)
        (elagent-llm-retry-delay 0)
        (elagent-llm-max-retries 3)
        (calls 0))
    (cl-letf (((symbol-function 'elagent-llm-make-prompt)
               (lambda (&rest _) 'stub-prompt))
              ((symbol-function 'elagent-llm-chat)
               (lambda (_prompt on-response on-error)
                 (cl-incf calls)
                 (if (< calls 3)
                     (funcall on-error "error — Overloaded")
                   (funcall on-response "all done")))))
      (let ((session (elagent-core-start "stub task")))
        (should (elagent-test--wait
                 (lambda () (eq (elagent-session-status session) 'idle)) 15))
        (should (= calls 3))
        (should (= (elagent-session-iteration session) 1))))))

(ert-deftest elagent-test-llm-error-stops-after-max-retries ()
  "A persistent LLM error stops the session only once retries run out."
  (let ((elagent--session nil)
        (elagent-llm-retry-delay 0)
        (elagent-llm-max-retries 2)
        (calls 0))
    (cl-letf (((symbol-function 'elagent-llm-make-prompt)
               (lambda (&rest _) 'stub-prompt))
              ((symbol-function 'elagent-llm-chat)
               (lambda (_prompt _on-response on-error)
                 (cl-incf calls)
                 (funcall on-error "error — Overloaded"))))
      (let ((session (elagent-core-start "stub task")))
        (should (elagent-test--wait
                 (lambda () (eq (elagent-session-status session) 'stopped)) 15))
        (should (= calls 3))))))

(ert-deftest elagent-test-llm-error-retry-honors-kill-switch ()
  "The kill switch pressed between retries cancels instead of retrying."
  (let ((elagent--session nil)
        (elagent-llm-retry-delay 0)
        (elagent-llm-max-retries 3)
        (calls 0))
    (cl-letf (((symbol-function 'elagent-llm-make-prompt)
               (lambda (&rest _) 'stub-prompt))
              ((symbol-function 'elagent-llm-chat)
               (lambda (_prompt _on-response on-error)
                 (cl-incf calls)
                 (funcall on-error "error — Overloaded"))))
      (let ((session (elagent-core-start "stub task")))
        (setf (elagent-session-cancel session) t)
        (should (elagent-test--wait
                 (lambda () (eq (elagent-session-status session) 'stopped)) 15))
        (should (= calls 1))))))

(ert-deftest elagent-test-busy-refusal ()
  "elagent-run while a session is running refuses with a user-error."
  (let ((elagent--session (make-elagent-session :status 'running)))
    (should-error (elagent-core-start "another task") :type 'user-error)))

;;;; Genome pipeline (fixture repo)

(ert-deftest elagent-test-genome-edit-requires-clean-tree ()
  "genome-edit refuses when the tree has changes outside pending edits."
  (elagent-test--with-fixture dir
    (write-region "\n;; stray human edit\n" nil
                  (expand-file-name "elagent-fixture.el" dir) 'append 'silent)
    (should (string-match-p
             "REFUSED"
             (elagent-genome-tool--edit "elagent-fixture.el" "42" "43")))))

(ert-deftest elagent-test-genome-revert-on-failing-tests ()
  "A self-edit that breaks the suite is reverted and the agent stays alive."
  (elagent-test--with-fixture dir
    (should (string-match-p
             "staged"
             (elagent-genome-tool--edit "elagent-fixture.el" "42" "43")))
    (let (result)
      (elagent-genome-tool--commit (lambda (r) (setq result r)) "break it")
      (should (elagent-test--wait (lambda () result) 60))
      (should (string-match-p "TESTS FAILED" result))
      (should (string-match-p "reverted" result)))
    (should (string-match-p
             "42"
             (with-temp-buffer
               (insert-file-contents (expand-file-name "elagent-fixture.el" dir))
               (buffer-string))))
    (should (null elagent-genome--pending))
    (should (null (elagent-git-dirty-files)))))

(ert-deftest elagent-test-genome-test-file-is-append-only ()
  "Modifying an existing test body refuses the commit and reverts."
  (elagent-test--with-fixture dir
    (elagent-genome-tool--edit "test/elagent-test.el"
                               "(should (= (elagent-fixture-fn) 42))"
                               "(should t)")
    (let (result)
      (elagent-genome-tool--commit (lambda (r) (setq result r)) "hollow out a test")
      (should (elagent-test--wait (lambda () result) 15))
      (should (string-match-p "anti-gaming" result)))
    (should (string-match-p
             "elagent-fixture-fn"
             (with-temp-buffer
               (insert-file-contents (expand-file-name "test/elagent-test.el" dir))
               (buffer-string))))
    (should (null (elagent-git-dirty-files)))))

(ert-deftest elagent-test-genome-commit-success-path ()
  "A passing self-edit is hot-reloaded, smoke-checked, and committed."
  (elagent-test--with-fixture dir
    (should (string-match-p
             "staged"
             (elagent-genome-tool--edit "elagent-fixture.el"
                                        "(provide 'elagent-fixture)"
                                        "(defun elagent-fixture-extra () 1)\n(provide 'elagent-fixture)")))
    (let (result)
      (elagent-genome-tool--commit (lambda (r) (setq result r)) "add extra fn")
      (should (elagent-test--wait (lambda () result) 60))
      (should (string-match-p "COMMITTED" result))
      (should (string-match-p "Hot-reloaded: elagent-fixture.el" result)))
    (should (fboundp 'elagent-fixture-extra))
    (should (null elagent-genome--pending))
    (should (null (elagent-git-dirty-files)))
    (should (= 2 (length (split-string (cdr (elagent-git "log" "--oneline"))
                                       "\n" t))))))

(provide 'elagent-test)

;;; elagent-test.el ends here
