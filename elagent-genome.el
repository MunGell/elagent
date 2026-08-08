;;; elagent-genome.el --- Self-modification pipeline -*- lexical-binding: t; -*-

;;; Commentary:

;; The only path by which the agent persists changes to itself:
;;
;;   genome-edit  → staged in the working tree (clean-tree precondition)
;;   genome-commit → anti-gaming checks on the test file
;;                 → ERT suite in a SUBPROCESS (a broken genome can't
;;                   take down the live agent)
;;                 → fail: revert, report; pass: hot-reload (except the
;;                   kernel), smoke check, git commit
;;
;; Anti-gaming: the test file is append-only — the pipeline refuses any
;; commit that reduces the ERT test count or modifies/deletes existing
;; test content.  A tripwire, not a proof; `git log' review remains the
;; real oversight.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'elagent-io)
(require 'elagent-tools)

(defvar elagent-genome-dir)

(declare-function elagent--health-check "elagent-core")

(defconst elagent-genome-test-file "test/elagent-test.el"
  "The ERT suite, relative to the genome dir.  Append-only for the agent.")

(defconst elagent-genome-kernel-files '("elagent-core.el")
  "Genome files excluded from hot-reload; their edits load on next start.")

(defvar elagent-genome--pending nil
  "Alist of (RELPATH . CREATED-P) for files staged via genome-edit.")

(defun elagent-genome--dir ()
  (file-name-as-directory (expand-file-name elagent-genome-dir)))

(defun elagent-genome--precondition ()
  "Nil when the tree is clean beyond the agent's pending edits, else a refusal."
  (let* ((pending (mapcar #'car elagent-genome--pending))
         (stray (cl-remove-if (lambda (f) (member f pending))
                              (elagent-git-dirty-files))))
    (when stray
      (format "REFUSED: the genome working tree has changes outside my pending edits: %s. Ask the user to commit or stash them, then retry."
              (string-join stray ", ")))))

(defun elagent-genome--count-occurrences (needle haystack)
  (let ((count 0) (start 0) idx)
    (while (setq idx (string-search needle haystack start))
      (cl-incf count)
      (setq start (1+ idx)))
    count))

(defun elagent-genome--kernel-note (rel)
  (if (member rel elagent-genome-kernel-files)
      (format "\nNOTE: %s is the kernel — this change takes effect on next Emacs start, not via hot-reload." rel)
    ""))

(defun elagent-genome--log-diff (rel)
  (let ((diff (cdr (elagent-git "diff" "--" rel))))
    (unless (string-empty-p diff)
      (elagent-io-log "genome diff for %s:\n%s" rel diff))))

;;;; genome-read

(defun elagent-genome-tool--read (file)
  (let ((full (expand-file-name file (elagent-genome--dir))))
    (if (not (file-readable-p full))
        (format "ERROR: cannot read %s" file)
      (with-temp-buffer
        (insert-file-contents full)
        (buffer-string)))))

;;;; genome-edit

(defun elagent-genome-tool--edit (file old-str new-str)
  (or (elagent-genome--precondition)
      (let ((rel (file-relative-name (expand-file-name file (elagent-genome--dir))
                                     (elagent-genome--dir))))
        (if (string-prefix-p ".." rel)
            (format "ERROR: %s is outside the genome" file)
          (let* ((full (expand-file-name rel (elagent-genome--dir)))
                 (exists (file-exists-p full)))
            (cond
             ((and (not exists) (not (string-empty-p old-str)))
              (format "ERROR: %s does not exist (pass an empty old-str to create a new file)" rel))
             ((not exists)
              (make-directory (file-name-directory full) t)
              (write-region new-str nil full nil 'silent)
              (push (cons rel t) elagent-genome--pending)
              (elagent-io-log "genome-edit created %s (%d chars)" rel (length new-str))
              (format "Created %s; staged in the working tree. Run genome-commit to test + commit.%s"
                      rel (elagent-genome--kernel-note rel)))
             (t
              (let* ((text (with-temp-buffer
                             (insert-file-contents full)
                             (buffer-string)))
                     (count (elagent-genome--count-occurrences old-str text)))
                (cond
                 ((string-empty-p old-str)
                  (format "ERROR: %s already exists — pass the exact text to replace as old-str" rel))
                 ((zerop count)
                  (format "ERROR: old-str not found in %s" rel))
                 ((> count 1)
                  (format "ERROR: old-str occurs %d times in %s — include more context to make it unique"
                          count rel))
                 (t
                  (let ((idx (string-search old-str text)))
                    (write-region (concat (substring text 0 idx)
                                          new-str
                                          (substring text (+ idx (length old-str))))
                                  nil full nil 'silent))
                  (unless (assoc rel elagent-genome--pending)
                    (push (cons rel nil) elagent-genome--pending))
                  (elagent-genome--log-diff rel)
                  (format "Edited %s; staged in the working tree. Run genome-commit to test + commit.%s"
                          rel (elagent-genome--kernel-note rel))))))))))))

;;;; Anti-gaming check

(defun elagent-genome--gaming-check ()
  "Nil when the test-file diff is append-only, else a refusal string."
  (let ((diff (cdr (elagent-git "diff" "HEAD" "--" elagent-genome-test-file))))
    (unless (string-empty-p diff)
      (let* ((head-res (elagent-git "show" (concat "HEAD:" elagent-genome-test-file)))
             (head-text (if (zerop (car head-res)) (cdr head-res) ""))
             (test-path (expand-file-name elagent-genome-test-file
                                          (elagent-genome--dir)))
             (now-text (if (file-exists-p test-path)
                           (with-temp-buffer
                             (insert-file-contents test-path)
                             (buffer-string))
                         "")))
        (cond
         ((< (elagent-genome--count-occurrences "(ert-deftest " now-text)
             (elagent-genome--count-occurrences "(ert-deftest " head-text))
          "REFUSED (anti-gaming): the edit reduces the number of ERT tests.")
         ((cl-some (lambda (line)
                     (and (string-prefix-p "-" line)
                          (not (string-prefix-p "---" line))))
                   (split-string diff "\n"))
          "REFUSED (anti-gaming): the test file is append-only — existing content was modified or deleted."))))))

;;;; Revert / reload

(defun elagent-genome--revert ()
  "Discard all pending genome edits: delete created files, checkout the rest."
  (dolist (entry elagent-genome--pending)
    (when (cdr entry)
      (ignore-errors
        (delete-file (expand-file-name (car entry) (elagent-genome--dir))))))
  (elagent-git "checkout" "--" ".")
  (setq elagent-genome--pending nil))

(defun elagent-genome--reloadable (files)
  (cl-remove-if-not
   (lambda (rel)
     (and (string-suffix-p ".el" rel)
          (not (member rel elagent-genome-kernel-files))))
   files))

(defun elagent-genome--reload (rels)
  "Hot-reload the genome files RELS (relative paths) that exist on disk."
  (dolist (rel rels)
    (let ((full (expand-file-name rel (elagent-genome--dir))))
      (when (file-exists-p full)
        (load full nil t)
        (elagent-io-log "hot-reloaded %s" rel)))))

;;;; Test runner (subprocess)

(defun elagent-genome--run-tests (callback)
  "Run the genome's ERT suite in a batch subprocess.
CALLBACK receives (PASSED-P OUTPUT)."
  (let* ((dir (elagent-genome--dir))
         (emacs (expand-file-name invocation-name invocation-directory))
         (test-file (expand-file-name elagent-genome-test-file dir)))
    (if (not (file-exists-p test-file))
        (funcall callback nil (format "ERROR: %s is missing" elagent-genome-test-file))
      (let* ((default-directory dir)
             (buf (generate-new-buffer " *elagent-ert*")))
        (make-process
         :name "elagent-ert"
         :buffer buf
         :command (list emacs "-Q" "--batch"
                        "-L" dir
                        "-l" test-file
                        "-f" "ert-run-tests-batch-and-exit")
         :connection-type 'pipe
         :sentinel (lambda (proc _event)
                     (unless (process-live-p proc)
                       (let ((output (with-current-buffer buf (buffer-string)))
                             (code (process-exit-status proc)))
                         (kill-buffer buf)
                         (funcall callback (zerop code) output)))))))))

;;;; genome-commit

(defun elagent-genome-tool--commit (callback message)
  "Run the full test → reload → smoke-check → commit pipeline.
CALLBACK receives the outcome as a string."
  (let ((refusal (or (elagent-genome--precondition)
                     (elagent-genome--gaming-check))))
    (cond
     ((and refusal (elagent-genome--precondition))
      (funcall callback refusal))
     (refusal
      (elagent-genome--revert)
      (funcall callback (concat refusal " All pending edits reverted.")))
     ((and (null elagent-genome--pending) (null (elagent-git-dirty-files)))
      (funcall callback "Nothing to commit — no pending genome edits."))
     (t
      (elagent-io-log "genome-commit: running ERT suite in subprocess...")
      (elagent-genome--run-tests
       (lambda (passed output)
         (if (not passed)
             (progn
               (elagent-genome--revert)
               (funcall callback
                        (format "TESTS FAILED — all pending edits reverted.\n%s"
                                (elagent-genome--tail output 8000))))
           (funcall callback (elagent-genome--after-tests-pass message)))))))))

(defun elagent-genome--tail (s n)
  (if (> (length s) n) (concat "[...]\n" (substring s (- (length s) n))) s))

(defun elagent-genome--after-tests-pass (message)
  "Hot-reload, smoke-check, and commit the pending edits; return a report."
  (let* ((files (mapcar #'car elagent-genome--pending))
         (reload (elagent-genome--reloadable files)))
    (condition-case err
        (progn
          (elagent-genome--reload reload)
          (elagent--health-check)
          (apply #'elagent-git "add" "--" files)
          (let ((commit (elagent-git "commit" "-m" message)))
            (if (not (zerop (car commit)))
                (format "ERROR: git commit failed:\n%s" (cdr commit))
              (let ((hash (cdr (elagent-git "rev-parse" "--short" "HEAD"))))
                (setq elagent-genome--pending nil)
                (elagent-io-section "GENOME COMMIT %s: %s" hash message)
                (concat (format "COMMITTED %s: %s" hash message)
                        (if reload
                            (format "\nHot-reloaded: %s" (string-join reload ", "))
                          "")
                        (if (cl-intersection files elagent-genome-kernel-files
                                             :test #'equal)
                            "\nNOTE: kernel changes (elagent-core.el) take effect on next Emacs start."
                          ""))))))
      (error
       (elagent-genome--revert)
       (ignore-errors (elagent-genome--reload reload))
       (format "RELOAD/SMOKE-CHECK FAILED — all pending edits reverted. Error: %s"
               (error-message-string err))))))

;;;; User commands

(defun elagent-reload ()
  "Load every non-kernel genome file from disk into the running Emacs."
  (interactive)
  (dolist (file (directory-files (elagent-genome--dir) nil "\\.el\\'"))
    (unless (member file elagent-genome-kernel-files)
      (load (expand-file-name file (elagent-genome--dir)) nil t)))
  (message "elagent: non-kernel genome files reloaded"))

(defun elagent-rollback ()
  "Interactively revert a genome commit (git revert --no-edit), then reload."
  (interactive)
  (let* ((log (cdr (elagent-git "log" "--oneline" "-15")))
         (lines (split-string log "\n" t))
         (choice (completing-read "Revert genome commit: " lines nil t))
         (hash (car (split-string choice))))
    (let ((result (elagent-git "revert" "--no-edit" hash)))
      (if (zerop (car result))
          (progn
            (elagent-reload)
            (message "elagent: reverted %s (kernel changes need a restart)" hash))
        (message "elagent: revert failed: %s" (cdr result))))))

;;;; Tool registration

(elagent-register-tool "genome-read"
  :fn #'elagent-genome-tool--read
  :description "Read a file from your own source (the genome). Path is relative to the genome directory."
  :args '((:name "file" :type string :description "Path relative to the genome directory, e.g. \"elagent-tools.el\".")))

(elagent-register-tool "genome-edit"
  :fn #'elagent-genome-tool--edit
  :description "Stage an edit to your own source: replace one unique occurrence of old-str with new-str in a genome file (or create a new file with an empty old-str). Refuses when the tree has changes outside your pending edits. Nothing persists until genome-commit passes the tests."
  :args '((:name "file" :type string :description "Path relative to the genome directory.")
          (:name "old-str" :type string :description "Exact text to replace; must occur exactly once. Empty to create a new file.")
          (:name "new-str" :type string :description "Replacement text (or the full content of a new file).")))

(elagent-register-tool "genome-commit"
  :fn #'elagent-genome-tool--commit
  :async t
  :description "Run the self-modification pipeline on the pending genome edits: ERT suite in a subprocess (failure reverts everything), anti-gaming checks on the append-only test file, hot-reload of changed non-kernel files, a smoke check, then git commit. Never pushes."
  :args '((:name "message" :type string :description "The git commit message describing the change.")))

(provide 'elagent-genome)

;;; elagent-genome.el ends here
