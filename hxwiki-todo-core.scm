;; Copyright (C) 2026 Sipmann
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; hxwiki-todo-core.scm - Helix-independent logic for todo lists
;;;
;;; Parses, toggles, adds, collects and orders Markdown tasks
;;; ("- [ ] text", optionally due "@YYYY-MM-DD" or picked for today with a
;;; leading "!"). No Helix APIs, so it runs
;;; under a bare `steel` process -- see tests/test-todo.scm.

(require "hxwiki-core.scm")

(provide task-marker-index
         task-done?
         task-body
         task-due
         task-picked?
         toggle-done
         toggle-picked
         update-task
         open-tasks-in-text
         collect-open-tasks
         todo-text
         todo-due
         todo-path
         todo-line
         todo-note
         todo-rows
         todo-overdue?
         todo-for-today?
         add-task-to-text
         done-entry
         add-log-entry
         remove-log-entry
         project-names
         project-path
         split-project-prefix
         project-for-path)

;; --- single lines ---

(define (leading-blanks line)
  (- (string-length line) (string-length (trim-start line))))

;; Index of the character between the brackets of a task line, or #f if
;; `line` isn't a task ("- [ ]", "* [x]", "+ [X]", at any indentation).
(define (task-marker-index line)
  (define body (trim-start line))
  (if (and (>= (string-length body) 5)
           (member (substring body 0 3) '("- [" "* [" "+ ["))
           (member (substring body 3 4) '(" " "x" "X"))
           (string=? (substring body 4 5) "]")
           (or (= (string-length body) 5)
               (string=? (trim (substring body 5 6)) "")))
      (+ (leading-blanks line) 3)
      #f))

(define (task-done? line)
  (define i (task-marker-index line))
  (and i (not (string=? (substring line i (+ i 1)) " "))))

;; The text after the checkbox ("" for an empty placeholder task), or #f.
(define (task-body line)
  (define i (task-marker-index line))
  (and i (trim (substring line (+ i 2) (string-length line)))))

(define (all-digits? s)
  (and (not (string=? s ""))
       (null? (filter (lambda (c) (not (char-digit? c))) (string->list s)))))

(define (in-range? s low high)
  (and (all-digits? s)
       (let ([n (string->number s)]) (and (>= n low) (<= n high)))))

(define (valid-date? s)
  (and (= (string-length s) 10)
       (all-digits? (substring s 0 4))
       (string=? (substring s 4 5) "-")
       (in-range? (substring s 5 7) 1 12)
       (string=? (substring s 7 8) "-")
       (in-range? (substring s 8 10) 1 31)))

;; The first "@YYYY-MM-DD" in `text` as "YYYY-MM-DD", or #f. ISO dates sort
;; correctly as plain strings, so they're never parsed any further.
(define (task-due text)
  (define (search pieces)
    (cond
      [(null? pieces) #f]
      [(let ([p (car pieces)])
         (and (>= (string-length p) 10)
              (valid-date? (substring p 0 10))
              (or (= (string-length p) 10) (not (all-digits? (substring p 10 11))))))
       (substring (car pieces) 0 10)]
      [else (search (cdr pieces))]))
  (if (string-contains? text "@") (search (cdr (split-many text "@"))) #f))

;; Whether a task's text starts with "!", i.e. it was picked for today. "!["
;; is a Markdown image instead.
(define (task-picked? body)
  (and (starts-with? body "!") (not (starts-with? body "!["))))

;; The task line `line`, ticked if it was open and vice versa.
(define (toggle-done line)
  (define i (task-marker-index line))
  (string-append (substring line 0 i)
                 (if (task-done? line) " " "x")
                 (substring line (+ i 1) (string-length line))))

;; The task line `line` with its "!" added or removed.
(define (toggle-picked line)
  (define after-box (+ (task-marker-index line) 2))
  (define body (trim-start (substring line after-box (string-length line))))
  (string-append (substring line 0 after-box)
                 (if (task-picked? body)
                     (string-append " " (trim-start (substring body 1 (string-length body))))
                     (string-append " ! " body))))

;; Returns `text` with `change` applied to the task on 1-based line `n`, or #f
;; if that line no longer holds the task `body` -- the note was edited since
;; it was read, and some other line must not be changed by accident.
(define (update-task text n body change)
  (define lines (split-many text "\n"))
  (if (and (<= n (length lines)) (equal? (task-body (list-ref lines (- n 1))) body))
      (string-join (append (take lines (- n 1))
                           (list (change (list-ref lines (- n 1))))
                           (drop lines n))
                   "\n")
      #f))

;; --- collecting ---

;; One open task: its text, due date (or #f), file, 1-based line, and the
;; note's vault-relative name.
(struct todo (text due path line note))

(define (fence? line)
  (define body (trim-start line))
  (or (starts-with? body "```") (starts-with? body "~~~")))

;; Open, non-empty tasks in `text`, in order. Fenced code blocks are skipped,
;; so a note documenting the syntax doesn't produce tasks.
(define (open-tasks-in-text text path note)
  (define (scan lines n fenced acc)
    (cond
      [(null? lines) (reverse acc)]
      [(fence? (car lines)) (scan (cdr lines) (+ n 1) (not fenced) acc)]
      [else
       (define line (car lines))
       (define body (and (not fenced) (not (task-done? line)) (task-body line)))
       (scan (cdr lines)
             (+ n 1)
             fenced
             (if (and body (not (string=? body "")))
                 (cons (todo body (task-due body) path n note) acc)
                 acc))]))
  (scan (split-many text "\n") 1 #f '()))

;; Every open task in the vault, except in templates. `read-note` maps a path to its text, letting
;; the editor supply unsaved buffer contents instead of what's on disk.
(define (collect-open-tasks read-note)
  (apply append
         (map (lambda (path) (open-tasks-in-text (read-note path) path (path->root-relative path)))
              (filter (lambda (path) (not (starts-with? path (string-append (templates-dir) "/"))))
                      (sort (list-md-files (wiki-root)) string<?)))))

;; --- ordering ---

(define (pad-number n)
  (define s (number->string n))
  (string-append (substring "00000000" 0 (max 0 (- 8 (string-length s)))) s))

(define (sort-by-due todos)
  (define (key t)
    (string-append (or (todo-due t) "9999-99-99") " " (todo-path t) " " (pad-number (todo-line t))))
  (sort todos (lambda (a b) (string<? (key a) (key b)))))

(define (unique-notes todos)
  (define (go rest seen)
    (cond
      [(null? rest) (reverse seen)]
      [(member (todo-note (car rest)) seen) (go (cdr rest) seen)]
      [else (go (cdr rest) (cons (todo-note (car rest)) seen))]))
  (go todos '()))

(define (todo-overdue? t today)
  (and (todo-due t) (string<? (todo-due t) today)))

;; Due today, or picked with "!" (and not already overdue)
(define (todo-for-today? t today)
  (and (not (todo-overdue? t today))
       (or (equal? (todo-due t) today) (task-picked? (todo-text t)))))

;; Display rows for the todo list: strings are section headings, todos are
;; entries. Overdue tasks come first, then today's, then one section per note
;; with dated tasks ahead of undated ones.
(define (todo-rows todos today)
  (define (section title tasks)
    (if (null? tasks) '() (cons title (sort-by-due tasks))))
  (define (overdue? t) (todo-overdue? t today))
  (define (for-today? t) (todo-for-today? t today))
  (define rest (filter (lambda (t) (not (or (overdue? t) (for-today? t)))) todos))
  (append (section "Overdue" (filter overdue? todos))
          (section "Today" (filter for-today? todos))
          (apply append
                 (map (lambda (note)
                        (section note (filter (lambda (t) (string=? (todo-note t) note)) rest)))
                      (unique-notes rest)))))

;; --- adding ---

(define (heading? line)
  (and (starts-with? line "#") (starts-with? (trim-start-matches line "#") " ")))

(define (titled? line titles)
  (and (heading? line)
       (member (string-downcase (trim (trim-start-matches line "#"))) titles)
       #t))

;; Splits `lines` into (before . rest), where rest starts at the first line
;; satisfying `pred` (and is empty if there is none).
(define (split-at-first pred lines)
  (define (go rest acc)
    (if (or (null? rest) (pred (car rest)))
        (cons (reverse acc) rest)
        (go (cdr rest) (cons (car rest) acc))))
  (go lines '()))

(define (blank? line) (string=? (trim line) ""))

(define (drop-blank lines)
  (if (and (not (null? lines)) (blank? (car lines))) (drop-blank (cdr lines)) lines))

(define (indented? line) (and (not (blank? line)) (> (leading-blanks line) 0)))

;; Adds `entry` to the body lines of a Todo section: in place of an empty
;; placeholder task, else after the last task (and its indented details),
;; else at the top.
(define (add-to-section section entry)
  (define placeholder
    (split-at-first (lambda (l) (equal? (task-body l) "")) section))
  (define from-end (split-at-first task-marker-index (reverse section)))
  (cond
    [(not (null? (cdr placeholder)))
     (append (car placeholder) (list entry) (cddr placeholder))]
    [(not (null? (cdr from-end)))
     (let* ([tasks (reverse (cdr from-end))]
            [details (split-at-first (lambda (l) (not (indented? l))) (reverse (car from-end)))])
       (append tasks (car details) (list entry) (cdr details)))]
    [else (append (list "" entry "") (drop-blank section))]))

;; Returns `text` with the lines of its first section titled one of `titles`
;; passed through `change`. Without such a section, one is added at the end,
;; headed `heading` and holding `entry`. Keeps CRLF files CRLF.
(define (change-section text titles change heading entry)
  (define eol (if (string-contains? text "\r\n") "\r\n" "\n"))
  (define split (split-at-first (lambda (l) (titled? l titles)) (split-many text eol)))
  (define result
    (if (null? (cdr split))
        (let ([body (trim-end text)])
          (string-append body
                         (if (string=? body "") "" (string-append eol eol))
                         (string-join (list heading "" entry) eol)))
        (let ([section (split-at-first heading? (cddr split))])
          (string-join (append (car split)
                               (list (cadr split))
                               (change (car section))
                               (cdr section))
                       eol))))
  (if (ends-with? result eol) result (string-append result eol)))

;; Returns `text` with the open task `task` added to its "Todo" section.
(define (add-task-to-text text task)
  (define entry (string-append "- [ ] " task))
  (change-section text
                  '("todo" "todos")
                  (lambda (section) (add-to-section section entry))
                  "## Todo"
                  entry))

;; --- log of finished tasks ---

;; What the log says about a finished task, without bullet and time. `note` is
;; the vault-relative name of its note, or #f if that's the diary note itself.
(define (done-entry note body)
  (string-append "Done: "
                 (if note (string-append "[[/" note "]] ") "")
                 (if (task-picked? body) (trim-start (substring body 1 (string-length body))) body)))

;; Returns `text` with `entry` at the end of its "Log" section, in place of an
;; empty bullet if there is one.
(define (add-log-entry text time entry)
  (define line (string-append "- " time " " entry))
  (define (add section)
    (define placeholder (split-at-first (lambda (l) (string=? (trim l) "-")) section))
    (define from-end (split-at-first (lambda (l) (not (blank? l))) (reverse section)))
    (cond
      [(not (null? (cdr placeholder))) (append (car placeholder) (list line) (cddr placeholder))]
      [(null? (cdr from-end)) (list "" line "")]
      [else (append (reverse (cdr from-end)) (list line) (reverse (car from-end)))]))
  (change-section text '("log") add "## Log" line))

;; Returns `text` without the last line that logged `entry`, at whatever time.
(define (remove-log-entry text entry)
  (define lines (split-many text "\n"))
  (define skip (string-length "- 00:00 "))
  (define (logged? line)
    (define l (trim line))
    (and (starts-with? l "- ")
         (> (string-length l) skip)
         (string=? (substring l skip (string-length l)) entry)))
  (define from-end (split-at-first logged? (reverse lines)))
  (if (null? (cdr from-end))
      text
      (string-join (append (reverse (cddr from-end)) (reverse (car from-end))) "\n")))

;; --- projects ---

(define (projects-dir) (string-append (wiki-root) "/projects"))

;; Names of the notes under <vault>/projects, e.g. "foo" or "clients/acme".
(define (project-names)
  (define skip (string-length "projects/"))
  (if (is-dir? (projects-dir))
      (map (lambda (p)
             (let ([rel (path->root-relative p)]) (substring rel skip (string-length rel))))
           (sort (list-md-files (projects-dir)) string<?))
      '()))

(define (project-path name) (string-append (projects-dir) "/" name ".md"))

(define (find-project name names)
  (define wanted (string-downcase (trim name)))
  (define found (filter (lambda (n) (string=? (string-downcase n) wanted)) names))
  (if (null? found) #f (car found)))

;; Splits "project: task" into (project . task) when the prefix names a known
;; project, else returns (#f . input) -- so an ordinary colon is left alone.
(define (split-project-prefix input names)
  (define pieces (split-many input ":"))
  (define project (and (not (null? (cdr pieces))) (find-project (car pieces) names)))
  (if project
      (cons project (trim (string-join (cdr pieces) ":")))
      (cons #f (trim input))))

;; The project `path` belongs to: the one whose note it is, else the one named
;; after the nearest enclosing directory (so ~/dev/foo/src/x.rs is "foo").
(define (project-for-path path names)
  (define own (filter (lambda (n) (paths-equal? path (project-path n))) names))
  (define (climb p)
    (cond
      [(or (not p) (string=? p "")) #f]
      [(find-project (file-name p) names) => (lambda (n) n)]
      [else (climb (path-parent p))]))
  (if (null? own) (climb path) (car own)))
