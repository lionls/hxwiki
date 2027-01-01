;; Copyright (C) 2026 Sipmann
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; hxwiki-sync-core.scm - Helix-independent git sync for the vault
;;;
;;; Commits, rebases onto the upstream branch and pushes. Never leaves the
;;; vault mid-rebase: on a conflict the rebase is aborted and the local
;;; commit is kept. See tests/test-sync.scm.

(require-builtin steel/process)
(require-builtin steel/time)
(require "steel/result")
(require "hxwiki-core.scm")

(provide sync-vault!
         run-git)

;; Runs git in `dir`, returning (exit-code . output); exit-code is #f if git
;; couldn't be started. Every way git or ssh could ask a question is turned
;; into a failure, because a prompt would fight Helix for the terminal.
(define (run-git dir args)
  (define cmd (command "git" args))
  (with-current-dir cmd dir)
  (with-env-var cmd "GIT_TERMINAL_PROMPT" "0")
  (with-env-var cmd "GIT_EDITOR" "true")
  (with-env-var cmd "SSH_ASKPASS" "false")
  (with-env-var cmd "SSH_ASKPASS_REQUIRE" "force")
  (with-stdin-piped cmd)
  (with-stdout-piped cmd)
  (with-stderr-piped cmd)
  (define spawned (spawn-process cmd))
  (if (Err? spawned)
      (cons #f "could not run git")
      (let* ([child (Ok->value spawned)]
             [_ (close-output-port (child-stdin child))]
             [out (read-port-to-string (child-stdout child))]
             [err (read-port-to-string (child-stderr child))]
             [status (wait child)])
        (cons (if (Ok? status) (Ok->value status) #f) (trim (string-append out err))))))

(define (git-ok? result) (equal? (car result) 0))

(define (first-line s)
  (car (split-many s "\n")))

(define (canonical path)
  (with-handler (lambda (_) path) (canonicalize-path path)))

(define (failed what result)
  (cons 'error (string-append what ": " (first-line (cdr result)))))

(define (rebasing? git-dir)
  (or (path-exists? (string-append git-dir "/rebase-merge"))
      (path-exists? (string-append git-dir "/rebase-apply"))))

;; Syncs the vault at `root`. Returns ('ok . message) or ('error . message).
(define (sync-vault! root)
  (define top (run-git root '("rev-parse" "--show-toplevel")))
  (cond
    [(not (car top)) (cons 'error (cdr top))]
    [(not (git-ok? top)) (cons 'error "The vault is not a git repository")]
    ;; `git add -A` in a subdirectory of some other repo would sweep up and
    ;; push unrelated work.
    [(not (paths-equal? (canonical (cdr top)) (canonical root)))
     (cons 'error "The vault is inside another git repository; not syncing")]
    [else
     (define git-dir (cdr (run-git root '("rev-parse" "--absolute-git-dir"))))
     (cond
       [(or (rebasing? git-dir) (path-exists? (string-append git-dir "/MERGE_HEAD")))
        (cons 'error "A merge or rebase is in progress; finish it first")]
       [(not (git-ok? (run-git root '("symbolic-ref" "-q" "HEAD"))))
        (cons 'error "The vault is not on a branch")]
       [else (commit-then-exchange! root git-dir)])]))

(define (commit-then-exchange! root git-dir)
  (define added (run-git root '("add" "-A")))
  (define staged (run-git root '("diff" "--cached" "--quiet")))
  (define committed
    (if (and (git-ok? added) (equal? (car staged) 1))
        (run-git root
                 (list "commit" "-q" "-m"
                       (string-append "Sync notes " (local-time/now! "%Y-%m-%d %H:%M"))))
        #f))
  (cond
    [(not (git-ok? added)) (failed "git add failed" added)]
    [(not (member (car staged) '(0 1))) (failed "git diff failed" staged)]
    [(and committed (not (git-ok? committed))) (failed "git commit failed" committed)]
    [(not (git-ok? (run-git root '("rev-parse" "--verify" "-q" "@{upstream}"))))
     (cons 'ok
           (if committed
               "Committed locally; this branch has no upstream to push to"
               "Nothing to commit; this branch has no upstream to push to"))]
    [else (exchange! root git-dir)]))

(define (exchange! root git-dir)
  (define pulled (run-git root '("pull" "-q" "--rebase")))
  (cond
    [(git-ok? pulled)
     (define pushed (run-git root '("push" "-q")))
     (if (git-ok? pushed) (cons 'ok "Synced") (failed "git push failed (notes are committed locally)" pushed))]
    [(rebasing? git-dir)
     (define aborted (run-git root '("rebase" "--abort")))
     (if (git-ok? aborted)
         (cons 'error
               "Conflict, not pushed (committed locally). Resolve with: git pull --rebase")
         (failed "Conflict with the remote, and git rebase --abort failed" aborted))]
    [else (failed "git pull failed (notes are committed locally)" pulled)]))
