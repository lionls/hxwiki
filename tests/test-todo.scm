;; Copyright (C) 2026 Sipmann
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; test-todo.scm - task parsing, ordering and adding
;;;
;;; Run from the repo root: steel < tests/test-todo.scm

(require "tests/harness.scm")
(require "hxwiki-core.scm")
(require "hxwiki-todo-core.scm")

;;;; Recognising tasks ;;;;

(check-equal! "marker of an open task" (task-marker-index "- [ ] a") 3)
(check-equal! "marker of an indented task" (task-marker-index "  * [x] a") 5)
(check-equal! "marker after multi-byte text is a char index" (task-marker-index "- [ ] é") 3)
(check-equal! "marker with CR line ending" (task-marker-index "- [ ]\r") 3)
(check-false! "plain bullet" (task-marker-index "- a"))
(check-false! "link bullet" (task-marker-index "- [[note]]"))
(check-false! "markdown link that looks close" (task-marker-index "- [x](url)"))
(check-false! "empty line" (task-marker-index ""))
(check-false! "open is not done" (task-done? "- [ ] a"))
(check-true! "capital X is done" (task-done? "- [X] a"))
(check-equal! "body" (task-body "- [ ] buy milk ") "buy milk")
(check-equal! "empty body" (task-body "- [ ] ") "")

;;;; Due dates ;;;;

(check-equal! "due date" (task-due "pay @2027-01-15 now") "2027-01-15")
(check-equal! "due date after another @" (task-due "ask @bob @2027-01-15") "2027-01-15")
(check-false! "no due date" (task-due "mail a@b.c"))
(check-false! "impossible month" (task-due "@2027-13-01"))
(check-false! "too many digits" (task-due "@2027-01-155"))

;;;; Changing a task line ;;;;

(check-true! "picked" (task-picked? "! call"))
(check-false! "an image is not picked" (task-picked? "![](a.png)"))
(check-equal! "tick" (toggle-done "  - [ ] a [ ]") "  - [x] a [ ]")
(check-equal! "untick" (toggle-done "- [X] a\r") "- [ ] a\r")
(check-equal! "pick" (toggle-picked "- [ ] a @2027-01-15\r") "- [ ] ! a @2027-01-15\r")
(check-equal! "unpick" (toggle-picked "* [ ] ! a") "* [ ] a")
(check-equal! "unpick without a space" (toggle-picked "- [ ] !a") "- [ ] a")
(check-equal! "update one line" (update-task "x\n- [ ] a\n- [ ] a\n" 3 "a" toggle-done)
              "x\n- [ ] a\n- [x] a\n")
(check-false! "line now holds another task" (update-task "- [ ] b\n" 1 "a" toggle-done))
(check-false! "line is gone" (update-task "x" 5 "a" toggle-done))

;;;; Collecting and ordering ;;;;

(define vault "tests/tmp-todo")
(when (path-exists? vault)
  (delete-directory! vault))
(create-directory! (string-append vault "/projects/clients"))
(set-hxwiki-root! vault)
(define foo (string-append vault "/projects/foo.md"))
(define acme (string-append vault "/projects/clients/acme.md"))
(write-string-to-file! foo "# foo\n- [ ] undated\n- [x] done\n- [ ] soon @2027-02-01\n- [ ] \n- [ ] ! picked\n- [ ] ! picked late @2026-12-02\n")
(write-string-to-file! acme "```\n- [ ] example\n```\n- [ ] late @2026-12-01\n- [ ] today @2027-01-01\n")

(create-directory! (string-append vault "/templates"))
(write-string-to-file! (string-append vault "/templates/diary.md")
                       "# {{weekday}} {{date}}\n\n- [ ] in a template\n")

(define todos (collect-open-tasks read-file-to-string))
(check-equal! "skips done, empty, fenced and template tasks" (length todos) 6)
(define rows
  (map (lambda (r) (if (string? r) r (list (todo-text r) (todo-line r))))
       (todo-rows todos "2027-01-01")))
(check-equal! "overdue, today, then per note by due date"
              rows
              '("Overdue" ("late @2026-12-01" 4) ("! picked late @2026-12-02" 7)
                "Today" ("today @2027-01-01" 5) ("! picked" 6)
                "projects/foo" ("soon @2027-02-01" 4) ("undated" 2)))
(check-equal! "no tasks, no rows" (todo-rows '() "2027-01-01") '())
(check-equal! "read-note can supply unsaved text"
              (map todo-text (collect-open-tasks (lambda (_) "- [ ] unsaved")))
              '("unsaved" "unsaved"))

;;;; Adding ;;;;

(check-equal! "after the last task"
              (add-task-to-text "# a\n\n## Todo\n\n- [ ] one\n\n## Notes\n\n- [ ] other\n" "two")
              "# a\n\n## Todo\n\n- [ ] one\n- [ ] two\n\n## Notes\n\n- [ ] other\n")
(check-equal! "replaces the empty placeholder"
              (add-task-to-text "## Todo\n\n- [ ] \n\n## Decisions\n" "one")
              "## Todo\n\n- [ ] one\n\n## Decisions\n")
(check-equal! "keeps a task's indented details with it"
              (add-task-to-text "## Todo\n- [ ] one\n  detail\n" "two")
              "## Todo\n- [ ] one\n  detail\n- [ ] two\n")
(check-equal! "empty section"
              (add-task-to-text "## TODO\n\n## Notes\n" "one")
              "## TODO\n\n- [ ] one\n\n## Notes\n")
(check-equal! "creates a missing section"
              (add-task-to-text "# a\n\ntext\n" "one")
              "# a\n\ntext\n\n## Todo\n\n- [ ] one\n")
(check-equal! "empty note" (add-task-to-text "" "one") "## Todo\n\n- [ ] one\n")
(check-equal! "keeps CRLF"
              (add-task-to-text "## Todo\r\n\r\n- [ ] one\r\n" "two")
              "## Todo\r\n\r\n- [ ] one\r\n- [ ] two\r\n")

;;;; Logging finished tasks ;;;;

(check-equal! "entry links to the note, without the !"
              (done-entry "projects/foo" "! ship") "Done: [[/projects/foo]] ship")
(check-equal! "entry of the diary's own task" (done-entry #f "ship") "Done: ship")
(check-equal! "log after earlier entries"
              (add-log-entry "## Log\n\n- 09:00 a\n\n## End\n" "10:15" "Done: b")
              "## Log\n\n- 09:00 a\n- 10:15 Done: b\n\n## End\n")
(check-equal! "log replaces an empty bullet"
              (add-log-entry "## Log\n\n- \n" "10:15" "Done: b")
              "## Log\n\n- 10:15 Done: b\n")
(check-equal! "log into an empty section"
              (add-log-entry "## Log\n\n" "10:15" "Done: b")
              "## Log\n\n- 10:15 Done: b\n")
(check-equal! "log creates a missing section"
              (add-log-entry "# d\n" "10:15" "Done: b")
              "# d\n\n## Log\n\n- 10:15 Done: b\n")
(check-equal! "unlog removes only the latest match"
              (remove-log-entry "- 09:00 Done: b\n- 09:30 Done: bb\n- 10:15 Done: b\nx\n" "Done: b")
              "- 09:00 Done: b\n- 09:30 Done: bb\nx\n")
(check-equal! "unlog without a match" (remove-log-entry "- \n- b\n" "Done: b") "- \n- b\n")
(check-equal! "relative links are anchored for the log"
              (anchor-links "read [[../index]], [[clients/acme]] and [[/x]]" foo)
              "read [[/index]], [[/projects/clients/acme]] and [[/x]]")

;;;; Choosing a project ;;;;

(define names (project-names))
(check-equal! "project names" names '("clients/acme" "foo"))
(check-equal! "known prefix" (split-project-prefix "Foo: fix: it" names) (cons "foo" "fix: it"))
(check-equal! "unknown prefix stays text" (split-project-prefix "note: x" names) (cons #f "note: x"))
(check-equal! "no prefix" (split-project-prefix "x" names) (cons #f "x"))
(check-equal! "the project's own note" (project-for-path acme names) "clients/acme")
(check-equal! "code directory named after it" (project-for-path "/u/dev/foo/src/x.rs" names) "foo")
(check-false! "unrelated path" (project-for-path "/u/dev/bar/x.rs" names))

;;;; Diary template ;;;;

(check-equal! "template from the vault"
              (fill-template (diary-template) "2027-01-01" "Friday")
              "# Friday 2027-01-01\n\n- [ ] in a template\n")
;;;; Project template ;;;;

(define new-project (string-append vault "/projects/clients/new.md"))
(check-false! "no project template" (project-template new-project))
(write-string-to-file! (string-append vault "/templates/project.md") "# {{name}}\n{{date}}\n")
(check-equal! "named after the note" (project-template new-project) "# new\n{{date}}\n")
(check-equal! "reached through a relative link"
              (project-template (string-append vault "/diary/2027/../../projects/foo2.md"))
              "# foo2\n{{date}}\n")
(check-false! "other notes stay empty" (project-template (string-append vault "/goals.md")))

(delete-directory! vault)
(check-equal! "default template"
              (fill-template (diary-template) "2027-01-01" "Friday")
              "# 2027-01-01\n")
(summarize! "todo")
