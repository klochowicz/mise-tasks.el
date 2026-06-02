;;; mise-tasks-test.el --- Tests for mise-tasks  -*- lexical-binding: t; -*-

;; Tests run without invoking the real mise binary — each test stubs
;; out `mise-tasks--call-mise' with a deterministic fixture so they
;; pass on CI without mise being installed.

;;; Code:

(require 'ert)
(require 'mise-tasks)

;;;; Helpers

(defmacro mise-tasks-test--with-temp-project (tree &rest body)
  "Run BODY inside a temp project whose layout is described by TREE.

TREE is a list of (REL-PATH . CONTENT) pairs.  Each REL-PATH is created
relative to the temp root with CONTENT written to it.  Inside BODY,
`project-root' is bound to the absolute root directory."
  (declare (indent 1))
  `(let* ((project-root (make-temp-file "mise-tasks-test-" t)))
     (unwind-protect
         (progn
           (dolist (entry ,tree)
             (let* ((rel (car entry))
                    (content (cdr entry))
                    (full (expand-file-name rel project-root)))
               (make-directory (file-name-directory full) t)
               (with-temp-file full (insert content))))
           ,@body)
       (delete-directory project-root t))))

(defun mise-tasks-test--stub-call-mise (responses)
  "Return a function suitable as advice for `mise-tasks--call-mise'.

RESPONSES is an alist of (CWD-MATCH . (EXIT . OUTPUT)) entries.
CWD-MATCH is a substring matched against the call's CWD."
  (lambda (_args cwd)
    (or (cdr (seq-find (lambda (entry)
                         (string-match-p (regexp-quote (car entry)) cwd))
                       responses))
        (cons 1 ""))))

;;;; Config detection

(ert-deftest mise-tasks-test-config-files-at-finds-mise-toml ()
  (mise-tasks-test--with-temp-project '(("mise.toml" . "[tasks.x]\nrun = \"x\""))
    (should (equal (mise-tasks--config-files-at project-root)
                   '("mise.toml")))))

(ert-deftest mise-tasks-test-config-files-at-returns-nil-when-empty ()
  (mise-tasks-test--with-temp-project nil
    (should (null (mise-tasks--config-files-at project-root)))))

(ert-deftest mise-tasks-test-walk-up-finds-root-from-subdir ()
  (mise-tasks-test--with-temp-project
      '(("mise.toml" . "[tasks.x]\nrun = \"x\"")
        ("sub/.keep" . ""))
    (let* ((sub (expand-file-name "sub" project-root))
           (found (mise-tasks--walk-up sub)))
      (should (file-equal-p found project-root)))))

;;;; Monorepo detection

(ert-deftest mise-tasks-test-monorepo-detection-positive ()
  (mise-tasks-test--with-temp-project
      '(("mise.toml" . "experimental_monorepo_root = true\n[monorepo]\nconfig_roots = []\n"))
    (let ((mise-tasks-monorepo-mode 'auto))
      (should (mise-tasks--monorepo-p project-root)))))

(ert-deftest mise-tasks-test-monorepo-detection-negative ()
  (mise-tasks-test--with-temp-project
      '(("mise.toml" . "[tasks.x]\nrun = \"x\"\n"))
    (let ((mise-tasks-monorepo-mode 'auto))
      (should-not (mise-tasks--monorepo-p project-root)))))

(ert-deftest mise-tasks-test-monorepo-detection-respects-false ()
  (mise-tasks-test--with-temp-project
      '(("mise.toml" . "experimental_monorepo_root = false\n"))
    (let ((mise-tasks-monorepo-mode 'auto))
      (should-not (mise-tasks--monorepo-p project-root)))))

(ert-deftest mise-tasks-test-monorepo-override-always ()
  (mise-tasks-test--with-temp-project '(("mise.toml" . ""))
    (let ((mise-tasks-monorepo-mode 'always))
      (should (mise-tasks--monorepo-p project-root)))))

(ert-deftest mise-tasks-test-monorepo-override-never ()
  (mise-tasks-test--with-temp-project
      '(("mise.toml" . "experimental_monorepo_root = true\n"))
    (let ((mise-tasks-monorepo-mode 'never))
      (should-not (mise-tasks--monorepo-p project-root)))))

;;;; Command building

(ert-deftest mise-tasks-test-build-command-no-args ()
  ;; Regression: `--' must NOT appear before the task name.  mise treats
  ;; `mise run -- TASK' as "run a missing task with TASK as an argument",
  ;; which drops into mise's interactive picker.
  (let ((mise-tasks-executable "mise"))
    (should (equal (mise-tasks--build-command "lint" nil)
                   "mise run lint"))
    (should-not (string-match-p " -- " (mise-tasks--build-command "lint" nil)))))

(ert-deftest mise-tasks-test-build-command-with-extra-args ()
  ;; `--' is the separator BETWEEN the task name and arguments passed
  ;; through to the task, so it must appear only when extra args exist.
  (let ((mise-tasks-executable "mise"))
    (should (equal (mise-tasks--build-command "test" "--release")
                   "mise run test -- --release"))))

(ert-deftest mise-tasks-test-build-command-quotes-special-chars ()
  (let ((mise-tasks-executable "mise"))
    (should (string-match-p "mise run //rust:test\\|mise run //rust\\\\:test"
                            (mise-tasks--build-command "//rust:test" nil)))))

(ert-deftest mise-tasks-test-build-command-empty-extra-args ()
  ;; Empty string for extra-args must still produce a clean command.
  (let ((mise-tasks-executable "mise"))
    (should (equal (mise-tasks--build-command "lint" "")
                   "mise run lint"))))

;;;; JSON parsing

(ert-deftest mise-tasks-test-json-to-plist-basic ()
  (let* ((alist '((name . "lint")
                  (description . "Run linters")
                  (source . "/p/mise.toml")
                  (global . :json-false)))
         (plist (mise-tasks--json-to-plist alist)))
    (should (equal (plist-get plist :name) "lint"))
    (should (equal (plist-get plist :description) "Run linters"))
    (should-not (plist-get plist :global))))

(ert-deftest mise-tasks-test-json-to-plist-global-task ()
  (let* ((alist '((name . "deploy") (description . "") (source . "/g/c.toml")
                  (global . t)))
         (plist (mise-tasks--json-to-plist alist)))
    (should (plist-get plist :global))))

(ert-deftest mise-tasks-test-json-to-plist-monorepo-name-preserved ()
  ;; Monorepo names (e.g. //rust:test) come through unchanged — display
  ;; and run name are the same, and mise itself resolves cwd from the
  ;; name when running.
  (let* ((alist '((name . "//rust:test") (description . "T")
                  (source . "/p/rust/mise.toml") (global . :json-false)))
         (plist (mise-tasks--json-to-plist alist)))
    (should (equal (plist-get plist :name) "//rust:test"))))

;;;; Annotation function

(ert-deftest mise-tasks-test-annotation-fn-returns-nil-when-empty ()
  (let* ((by-name (make-hash-table :test 'equal))
         (task '(:name "lint" :description "" :global nil)))
    (puthash "lint" task by-name)
    (let ((annotate (mise-tasks--make-annotation-function by-name)))
      (should-not (funcall annotate "lint")))))

(ert-deftest mise-tasks-test-annotation-fn-shows-description ()
  (let* ((by-name (make-hash-table :test 'equal))
         (task '(:name "lint" :description "Run linters" :global nil)))
    (puthash "lint" task by-name)
    (let* ((annotate (mise-tasks--make-annotation-function by-name))
           (result (funcall annotate "lint")))
      (should result)
      (should (string-match-p "Run linters" result)))))

(ert-deftest mise-tasks-test-annotation-fn-marks-global ()
  (let* ((by-name (make-hash-table :test 'equal))
         (task '(:name "deploy" :description "Ship it" :global t)))
    (puthash "deploy" task by-name)
    (let* ((annotate (mise-tasks--make-annotation-function by-name))
           (result (funcall annotate "deploy")))
      (should (string-match-p "\\[global\\]" result))
      (should (string-match-p "Ship it" result)))))

(ert-deftest mise-tasks-test-annotation-fn-handles-missing-task ()
  ;; When the completion framework hands back a candidate that was never
  ;; registered (shouldn't happen with REQUIRE-MATCH=t but be defensive),
  ;; the annotation function must not crash.
  (let* ((by-name (make-hash-table :test 'equal))
         (annotate (mise-tasks--make-annotation-function by-name)))
    (should-not (funcall annotate "phantom"))))

;;;; Candidate labelling (collision disambiguation)

(ert-deftest mise-tasks-test-candidate-label-no-collision ()
  (let ((task '(:name "lint" :global nil :source "/p/mise.toml")))
    (should (equal (mise-tasks--candidate-label task nil) "lint"))))

(ert-deftest mise-tasks-test-candidate-label-collision-with-source ()
  ;; A global `deploy' colliding with a project `deploy' must end up
  ;; with a distinguishing suffix that includes the source filename so
  ;; both remain selectable in completion.
  (let ((task '(:name "deploy" :global t :source "/g/config.toml")))
    (should (equal (mise-tasks--candidate-label task t)
                   "deploy [global:config.toml]"))))

(ert-deftest mise-tasks-test-candidate-label-collision-without-source ()
  ;; The name-only fallback path produces tasks with :source = nil;
  ;; disambiguation must still produce a unique label.
  (let ((task '(:name "deploy" :global nil :source nil)))
    (should (equal (mise-tasks--candidate-label task t)
                   "deploy [local]"))))

;;;; Completion table metadata

(ert-deftest mise-tasks-test-completion-table-exposes-metadata ()
  (let* ((annotate (lambda (_) "  hint"))
         (table (mise-tasks--make-completion-table '("a" "b") annotate))
         (meta (funcall table "" nil 'metadata)))
    (should (eq (car meta) 'metadata))
    (should (eq (cdr (assq 'annotation-function (cdr meta))) annotate))
    (should (eq (cdr (assq 'category (cdr meta))) 'mise-task))))

;;;; Resolve task

(ert-deftest mise-tasks-test-resolve-task-finds-match ()
  (let* ((tasks '((:name "a") (:name "b")))
         (resolved (mise-tasks--resolve-task "b" tasks)))
    (should (equal (plist-get resolved :name) "b"))))

(ert-deftest mise-tasks-test-resolve-task-falls-back ()
  (let* ((tasks '((:name "a")))
         (resolved (mise-tasks--resolve-task "missing" tasks)))
    (should (equal (plist-get resolved :name) "missing"))
    (should-not (plist-get resolved :global))))

;;;; Projectile integration

(ert-deftest mise-tasks-test-in-mise-project-p-positive ()
  (mise-tasks-test--with-temp-project
      '(("mise.toml" . "[tasks.x]\nrun = \"x\""))
    (let ((default-directory project-root))
      (should (mise-tasks--in-mise-project-p)))))

(ert-deftest mise-tasks-test-in-mise-project-p-negative ()
  (let ((scratch (make-temp-file "mise-tasks-no-config-" t)))
    (unwind-protect
        (let ((default-directory scratch))
          (should-not (mise-tasks--in-mise-project-p)))
      (delete-directory scratch t))))

(ert-deftest mise-tasks-test-projectile-mode-installs-advice ()
  ;; Stub projectile-compile-project so we don't need projectile loaded.
  (let ((stub (lambda () 'original)))
    (defalias 'projectile-compile-project stub)
    (unwind-protect
        (progn
          (mise-tasks-projectile-mode 1)
          (should (advice-member-p
                   #'mise-tasks--projectile-compile-advice
                   'projectile-compile-project))
          (mise-tasks-projectile-mode -1)
          (should-not (advice-member-p
                       #'mise-tasks--projectile-compile-advice
                       'projectile-compile-project)))
      (fmakunbound 'projectile-compile-project))))

(ert-deftest mise-tasks-test-projectile-advice-falls-back-outside-mise ()
  ;; Stub projectile-compile-project; stub the advice's in-mise check
  ;; to return nil; ensure the original (stub) runs unchanged.
  (let ((called nil))
    (defalias 'projectile-compile-project
      (lambda () (interactive) (setq called 'original)))
    (unwind-protect
        (cl-letf (((symbol-function 'mise-tasks--in-mise-project-p)
                   (lambda () nil)))
          (mise-tasks-projectile-mode 1)
          (call-interactively 'projectile-compile-project)
          (should (eq called 'original))
          (mise-tasks-projectile-mode -1))
      (fmakunbound 'projectile-compile-project))))

(ert-deftest mise-tasks-test-projectile-advice-routes-to-mise-in-project ()
  (let ((called nil))
    (defalias 'projectile-compile-project
      (lambda () (interactive) (setq called 'original)))
    (unwind-protect
        (cl-letf (((symbol-function 'mise-tasks--in-mise-project-p)
                   (lambda () t))
                  ((symbol-function 'mise-tasks-run)
                   (lambda (&optional _) (interactive) (setq called 'mise))))
          (mise-tasks-projectile-mode 1)
          (call-interactively 'projectile-compile-project)
          (should (eq called 'mise))
          (mise-tasks-projectile-mode -1))
      (fmakunbound 'projectile-compile-project))))

;;;; Trust flow (untrusted-config detection)

(ert-deftest mise-tasks-test-untrusted-config-extracts-path ()
  ;; The trust error names the offending config on stderr; we must surface
  ;; that exact path so we can `mise trust' it.
  (let ((stderr (concat
                 "mise ERROR error parsing config file: /p/mise.toml\n"
                 "mise ERROR Config files in /p/mise.toml are not trusted.\n"
                 "Trust them with `mise trust'.\n")))
    (should (equal (mise-tasks--untrusted-config 1 stderr) "/p/mise.toml"))))

(ert-deftest mise-tasks-test-untrusted-config-nil-on-success ()
  ;; A zero exit is never an untrusted error, regardless of stderr text.
  (should-not (mise-tasks--untrusted-config
               0 "Config files in /p/mise.toml are not trusted.")))

(ert-deftest mise-tasks-test-untrusted-config-nil-on-other-error ()
  ;; A non-trust parse failure must not be mistaken for an untrusted config.
  (should-not (mise-tasks--untrusted-config 1 "mise ERROR invalid TOML at line 3")))

(ert-deftest mise-tasks-test-untrusted-config-nil-on-empty-stderr ()
  (should-not (mise-tasks--untrusted-config 1 ""))
  (should-not (mise-tasks--untrusted-config 1 nil)))

;;;; Trust flow (signal from discovery)

(ert-deftest mise-tasks-test-parse-json-signals-on-untrusted ()
  ;; Discovery must surface the untrust as a typed signal so only
  ;; interactive entry points (not background discovery) drive the UX.
  (cl-letf (((symbol-function 'mise-tasks--call-mise)
             (lambda (&rest _)
               (list 1 "" "mise ERROR Config files in /r/mise.toml are not trusted."))))
    (let ((err (should-error (mise-tasks--parse-json-output
                              '("tasks" "--json") "/r/")
                             :type 'mise-tasks-untrusted)))
      (should (equal (cadr err) "/r/mise.toml")))))

(ert-deftest mise-tasks-test-parse-json-passes-through-on-success ()
  ;; A successful mise call must NOT raise the trust signal.
  (cl-letf (((symbol-function 'mise-tasks--call-mise)
             (lambda (&rest _) (list 0 "[]" ""))))
    (should (equal (mise-tasks--parse-json-output '("tasks" "--json") "/r/")
                   nil))))

;;;; Trust flow (interactive entry-point wrapper never prompts)

(ert-deftest mise-tasks-test-list-tasks-or-suggest-trust-passes-through ()
  ;; When discovery returns tasks cleanly, the wrapper neither prompts
  ;; nor touches the trust machinery — it just forwards the result.
  (let ((prompted nil) (trust-calls 0))
    (cl-letf (((symbol-function 'mise-tasks--list-tasks)
               (lambda (_root) '((:name "lint"))))
              ((symbol-function 'mise-tasks--trust-all)
               (lambda (_root) (setq trust-calls (1+ trust-calls))))
              ((symbol-function 'mise-tasks--confirm-trust)
               (lambda (_path) (setq prompted t) t)))
      (should (equal (mise-tasks--list-tasks-or-suggest-trust "/r/")
                     '((:name "lint"))))
      (should-not prompted)
      (should (zerop trust-calls)))))

(ert-deftest mise-tasks-test-list-tasks-or-suggest-trust-never-prompts ()
  ;; The critical invariant: even when discovery raises the untrust
  ;; signal, the entry-point wrapper MUST NOT prompt or call `mise
  ;; trust' — that prevents auto-callers (project-open hooks, etc.) from
  ;; triggering a dialog.  It must raise a `user-error' pointing the
  ;; user at `mise-tasks-trust'.
  (let ((prompted nil) (trust-calls 0))
    (cl-letf (((symbol-function 'mise-tasks--list-tasks)
               (lambda (_root)
                 (signal 'mise-tasks-untrusted '("/r/mise.toml"))))
              ((symbol-function 'mise-tasks--trust-all)
               (lambda (_root) (setq trust-calls (1+ trust-calls))))
              ((symbol-function 'mise-tasks--confirm-trust)
               (lambda (_path) (setq prompted t) t)))
      (let ((err (should-error (mise-tasks--list-tasks-or-suggest-trust "/r/")
                               :type 'user-error)))
        (should (string-match-p "mise-tasks-trust" (cadr err)))
        (should (string-match-p "/r/mise.toml" (cadr err))))
      (should-not prompted)
      (should (zerop trust-calls)))))

;;;; mise-tasks-trust command (the only place that prompts)

(ert-deftest mise-tasks-test-trust-command-confirms-and-trusts ()
  ;; On confirm, the command shows the config, prompts once, and runs
  ;; `mise trust --all' at the project root.
  (let ((confirmed-path nil) (trust-root nil))
    (cl-letf (((symbol-function 'mise-tasks--project-root) (lambda () "/r/"))
              ((symbol-function 'mise-tasks--primary-config)
               (lambda (_root) "/r/mise.toml"))
              ((symbol-function 'mise-tasks--confirm-trust)
               (lambda (path) (setq confirmed-path path) t))
              ((symbol-function 'mise-tasks--trust-all)
               (lambda (root) (setq trust-root root))))
      (mise-tasks-trust)
      (should (equal confirmed-path "/r/mise.toml"))
      (should (equal trust-root "/r/")))))

(ert-deftest mise-tasks-test-trust-command-aborts-on-decline ()
  ;; Declining must raise `user-error' and skip `mise trust --all'.
  (let ((trust-calls 0))
    (cl-letf (((symbol-function 'mise-tasks--project-root) (lambda () "/r/"))
              ((symbol-function 'mise-tasks--primary-config)
               (lambda (_root) "/r/mise.toml"))
              ((symbol-function 'mise-tasks--confirm-trust)
               (lambda (_path) nil))
              ((symbol-function 'mise-tasks--trust-all)
               (lambda (_root) (setq trust-calls (1+ trust-calls)))))
      (should-error (mise-tasks-trust) :type 'user-error)
      (should (zerop trust-calls)))))

(ert-deftest mise-tasks-test-trust-command-falls-back-to-root ()
  ;; When no recognised config file is present (edge case), pass the
  ;; project root instead of nil so the confirm prompt still gets a
  ;; meaningful path.
  (let ((confirmed-path nil))
    (cl-letf (((symbol-function 'mise-tasks--project-root) (lambda () "/r/"))
              ((symbol-function 'mise-tasks--primary-config)
               (lambda (_root) nil))
              ((symbol-function 'mise-tasks--confirm-trust)
               (lambda (path) (setq confirmed-path path) t))
              ((symbol-function 'mise-tasks--trust-all)
               (lambda (_root) nil)))
      (mise-tasks-trust)
      (should (equal confirmed-path "/r/")))))

(ert-deftest mise-tasks-test-trust-all-invokes-mise-trust-all ()
  ;; Sanity: `mise-tasks--trust-all' calls `mise trust --all' (not the
  ;; per-file `mise trust <path>') so a single confirmation covers
  ;; nested parents.
  (let ((captured-args nil))
    (cl-letf (((symbol-function 'mise-tasks--call-mise)
               (lambda (args _root)
                 (setq captured-args args)
                 (list 0 "" ""))))
      (mise-tasks--trust-all "/r/")
      (should (equal captured-args '("trust" "--all"))))))

(ert-deftest mise-tasks-test-trust-all-signals-on-failure ()
  (cl-letf (((symbol-function 'mise-tasks--call-mise)
             (lambda (&rest _) (list 1 "" "mise ERROR something broke"))))
    (should-error (mise-tasks--trust-all "/r/") :type 'user-error)))

(provide 'mise-tasks-test)

;;; mise-tasks-test.el ends here
