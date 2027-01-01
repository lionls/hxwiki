;; Copyright (C) 2026 Sipmann
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; test-sync.scm - vault sync against real, throwaway git repositories
;;;
;;; Run from the repo root: steel < tests/test-sync.scm

(require "tests/harness.scm")
(require "hxwiki-core.scm")
(require "hxwiki-sync-core.scm")

(define tmp "tests/tmp-sync")
(define a (string-append tmp "/a"))
(define b (string-append tmp "/b"))

(define (git! dir . args)
  (define r (run-git dir args))
  (unless (equal? (car r) 0)
    (error (string-append "git " (string-join args " ") ": " (cdr r))))
  (cdr r))

(define (identity! dir)
  (git! dir "config" "user.name" "Test")
  (git! dir "config" "user.email" "test@example.com")
  (git! dir "config" "commit.gpgsign" "false"))

(define (note dir) (string-append dir "/note.md"))
(define (status result) (car result))

(when (path-exists? tmp)
  (delete-directory! tmp))
(create-directory! a)

(check-equal! "refuses a folder inside another repository" (status (sync-vault! a)) 'error)

(git! a "init" "-q" "-b" "main")
(identity! a)
(write-string-to-file! (note a) "one\n")
(check-equal! "commits without an upstream" (status (sync-vault! a)) 'ok)
(check-equal! "new notes are committed" (git! a "ls-files") "note.md")

(git! tmp "init" "-q" "--bare" "-b" "main" "remote.git")
(git! a "remote" "add" "origin" "../remote.git")
(git! a "push" "-q" "-u" "origin" "main")
(git! tmp "clone" "-q" "remote.git" "b")
(identity! b)

(write-string-to-file! (note a) "one\ntwo\n")
(check-equal! "pushes" (sync-vault! a) (cons 'ok "Synced"))
(check-equal! "pulls" (sync-vault! b) (cons 'ok "Synced"))
(check-equal! "the other clone has the change" (read-file-to-string (note b)) "one\ntwo\n")

;; Separate notes changed on both sides merge cleanly
(write-string-to-file! (string-append a "/a.md") "a\n")
(write-string-to-file! (string-append b "/b.md") "b\n")
(check-equal! "first side" (sync-vault! a) (cons 'ok "Synced"))
(check-equal! "second side rebases" (sync-vault! b) (cons 'ok "Synced"))
(check-true! "has both notes" (path-exists? (string-append b "/a.md")))

;; The same line changed on both sides
(sync-vault! a)
(write-string-to-file! (note a) "from a\n")
(write-string-to-file! (note b) "from b\n")
(sync-vault! a)
(define conflict (sync-vault! b))
(check-equal! "conflict is an error" (status conflict) 'error)
(check-true! "conflict is named" (starts-with? (cdr conflict) "Conflict"))
(check-equal! "local note is untouched" (read-file-to-string (note b)) "from b\n")
(check-equal! "no rebase left behind, nothing uncommitted" (git! b "status" "--porcelain") "")
(check-equal! "still on the branch" (git! b "symbolic-ref" "--short" "HEAD") "main")
(check-equal! "remote keeps the first version" (git! a "show" "origin/main:note.md") "from a")

;; An unreachable remote keeps the commit
(git! a "remote" "set-url" "origin" "../gone.git")
(write-string-to-file! (note a) "offline\n")
(check-equal! "unreachable remote is an error" (status (sync-vault! a)) 'error)
(check-equal! "but the note is committed" (git! a "show" "HEAD:note.md") "offline")

(delete-directory! tmp)
(summarize! "sync")
