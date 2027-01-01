;; Copyright (C) 2026 Sipmann
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; hxwiki.scm - VimWiki-style note-taking plugin for Helix
;;;
;;; Provides link following/creation and a daily diary for a plain-Markdown
;;; wiki vault, inspired by VimWiki. The Helix-independent logic (vault path
;;; handling, [[link]] scanning/resolution, rename-with-link-update) lives in
;;; hxwiki-core.scm so it can be unit-tested outside of Helix -- see tests/.
;;;
;;; Usage:
;;;   :hxwiki-index               - Open (or create) the vault's index.md
;;;   :hxwiki-diary-today         - Open/create today's diary entry (diary/YYYY/MM/DD.md)
;;;   :hxwiki-follow-or-create    - Follow the [[link]] under the cursor, creating
;;;                                 the target file if it doesn't exist yet
;;;   :hxwiki-rename <new-name>   - Rename the current note to <new-name> (same
;;;                                 syntax as a [[link]] name) and rewrite every
;;;                                 [[link]] across the vault that pointed at it
;;;   (set-hxwiki-root! path)     - Point the plugin at a different vault; "~" is
;;;                                 expanded to the user's home directory
;;;
;;; Default vault root is "~/hxwiki"; override with `set-hxwiki-root!` in init.scm.

(require "helix/editor.scm")
(require "helix/misc.scm")
(require "helix/components.scm")
(require "helix/ext.scm")
(require (prefix-in helix. "helix/commands.scm"))
(require (prefix-in helix.static. "helix/static.scm"))
(require-builtin helix/core/text as text.)
(require-builtin steel/time)
(require "hxwiki-core.scm")
(require "hxwiki-todo-core.scm")
(require "hxwiki-sync-core.scm")

(provide hxwiki-index
         hxwiki-diary-today
         hxwiki-follow-or-create
         hxwiki-rename
         hxwiki-paste-image
         hxwiki-todo-toggle
         hxwiki-todo-add
         hxwiki-todo-list
         hxwiki-sync
         set-hxwiki-root!
         set-hxwiki-diary-format!
         set-hxwiki-assets-dir-name!)

;; --- helpers ---

(define (current-doc-text)
  (text.rope->string (editor->text (editor->doc-id (editor-focus)))))

(define (current-doc-path)
  (editor-document->path (editor->doc-id (editor-focus))))

;; Resolves a [[link]] name relative to the currently focused note.
(define (link-name->path name)
  (link-name->path-from (or (path-parent (current-doc-path)) (wiki-root)) name))

;; --- commands ---

;; The @doc of every command is a single line: Helix sizes the popup that
;; lists the keys of a menu by its number of keys, so longer ones would push
;; other keys out of view.

;;@doc
;; Open the wiki's start page, index.md
(define (hxwiki-index)
  (helix.open (string-append (wiki-root) "/index.md")))

;; Today's diary note, named by set-hxwiki-diary-format!
(define (diary-path)
  (string-append (wiki-root) "/diary/" (local-time/now! (wiki-diary-format)) ".md"))

(define (fill-in template)
  (fill-template template (local-time/now! "%Y-%m-%d") (local-time/now! "%A")))

(define (new-diary-text) (fill-in (diary-template)))

;; Opens the note at `path`. If it doesn't exist yet, its buffer starts with
;; the text returned by `new-text`, or empty if that's #f.
(define (open-note! path new-text)
  ;; A new note opened before but not saved yet already has its text
  (define is-new (not (or (path-exists? path) (find-doc (open-docs) path))))
  (ensure-parent-dir! path)
  (helix.open path)
  (when is-new
    (define text (new-text))
    (when text (helix.static.insert_string text))))

;;@doc
;; Open today's diary note (new ones start from templates/diary.md)
(define (hxwiki-diary-today)
  (open-note! (diary-path) new-diary-text))

;; New notes below projects/ start from templates/project.md.
;;@doc
;; Follow the [[link]] under the cursor, creating the note if needed
(define (hxwiki-follow-or-create)
  (define text (current-doc-text))
  (define pos (cursor-position))
  (define name (find-link-at text pos))
  (if name
      (let ([target (link-name->path name)])
        (open-note! target
                    (lambda ()
                      (define template (project-template target))
                      (and template (fill-in template)))))
      (set-status! "No [[link]] under the cursor")))

;; Renames the current note to <new-name> (same syntax as a [[link]] name:
;; "/"-prefixed to anchor it to the wiki root, otherwise relative to the
;; current note's directory) and rewrites every [[link]] across the vault
;; that pointed at it. The note being renamed must already be saved to disk.
;;@doc
;; Rename this note and update all links to it: <new-name>
(define (hxwiki-rename . args)
  (if (null? args)
      (set-status! "Usage: :hxwiki-rename <new-name>")
      (let* ([new-name (string-join args " ")]
             [old-path (current-doc-path)])
        (cond
          [(not (and old-path (is-file? old-path)))
           (set-status! "Current buffer is not a saved note")]
          [else
           (let ([new-path (link-name->path new-name)])
             (cond
               [(paths-equal? old-path new-path) (set-status! "Already named that")]
               [(path-exists? new-path)
                (set-status! (string-append "A note already exists at " new-path))]
               [else
                (define updated (update-links-in-vault! old-path new-path))
                (ensure-parent-dir! new-path)
                (rename-file-or-directory! old-path new-path)
                (helix.open new-path)
                (set-status!
                 (string-append "Renamed to "
                                 new-path
                                 " ("
                                 (number->string updated)
                                 " note(s) updated)"))]))]))))

;; Saves the image currently on the OS clipboard into a folder next to the
;; current note (named by (wiki-assets-dir-name), "assets" by default --
;; override with set-hxwiki-assets-dir-name!) and inserts a ![](...) link to
;; it at the cursor. The current buffer must already be a saved note.
;; Windows only for now.
;;@doc
;; Paste the clipboard image into this note (Windows only)
(define (hxwiki-paste-image)
  (define doc-path (current-doc-path))
  (if (not (and doc-path (is-file? doc-path)))
      (set-status! "Current buffer is not a saved note")
      (let* ([dir (assets-dir-for doc-path)]
             [filename (string-append "paste-" (local-time/now! "%Y%m%d-%H%M%S") ".png")]
             [target (unique-path (string-append dir "/" filename))])
        (ensure-parent-dir! target)
        (let ([result (paste-clipboard-image! target)])
          (cond
            [(equal? result 'ok)
             (helix.static.insert_string
              (string-append "![](" (wiki-assets-dir-name) "/" (file-name target) ")"))]
            [(equal? result 'no-image) (set-status! "Clipboard has no image")]
            [(equal? result 'unsupported)
             (set-status! "hxwiki-paste-image: only Windows is supported so far")]
            [else (set-status! "hxwiki-paste-image: failed to run PowerShell")])))))

;; --- open buffers ---

;; Resolves symlinks, so a path from the editor matches one built from the
;; wiki root. Paths that don't exist yet are returned as they are.
(define (canonical path)
  (with-handler (lambda (_) path) (canonicalize-path path)))

;; (canonical-path . doc-id) for every open document that has a file.
(define (open-docs)
  (map (lambda (id) (cons (canonical (editor-document->path id)) id))
       (filter editor-document->path (editor-all-documents))))

(define (find-doc docs path)
  (define wanted (canonical path))
  (define found (filter (lambda (d) (string=? (car d) wanted)) docs))
  (if (null? found) #f (cdr (car found))))

(define (vault-docs)
  (define prefix (string-append (canonical (wiki-root)) "/"))
  (filter (lambda (d) (starts-with? (car d) prefix)) (open-docs)))

;; --- todo commands ---

(define (today) (local-time/now! "%Y-%m-%d"))

;; Where a task without a "project:" prefix goes: the project of the current
;; file, else of Helix's working directory, else #f (today's diary).
(define (default-project names)
  (define doc (current-doc-path))
  (or (and doc (project-for-path doc names)) (project-for-path (helix.static.get-helix-cwd) names)))

;; Applies `change` (text -> text, or #f to give up) to the note at `path` and
;; refreshes its buffer. Returns #f on success, else why nothing was written:
;; writing underneath unsaved edits would make one of the two lose.
(define (edit-note! path new-note-text change)
  (define doc (find-doc (open-docs) path))
  (if (and doc (editor-document-dirty? doc))
      (string-append "Not changed: save " (path->root-relative path) " first")
      (let ([text (change (if (path-exists? path) (read-file-to-string path) new-note-text))])
        (cond
          [text
           (ensure-parent-dir! path)
           (write-string-to-file! path text)
           (when doc (editor-document-reload doc))
           #f]
          [else (string-append (path->root-relative path) " has changed; reopen the list")]))))

;; `path` as a path below (wiki-root), or #f if it's outside the vault.
(define (vault-path path)
  (define root (canonical (wiki-root)))
  (define full (canonical path))
  (if (starts-with? full (string-append root "/"))
      (string-append (wiki-root) (substring full (string-length root) (string-length full)))
      #f))

;; Whether ticking a task of the note at `path` (from vault-path) is logged
(define (logged-note? path)
  (and path (not (starts-with? path (string-append (templates-dir) "/")))))

(define (log-entry path body)
  (done-entry (if (paths-equal? path (diary-path)) #f (path->root-relative path))
              (anchor-links body path)))

(define (change-log text entry done)
  (if done
      (add-log-entry text (local-time/now! "%H:%M") entry)
      (remove-log-entry text entry)))

;; Why today's diary can't be written to right now, or #f.
(define (diary-problem)
  (define doc (find-doc (open-docs) (diary-path)))
  (and doc (editor-document-dirty? doc) "Not changed: save today's diary first"))

;; Records in today's diary that the task `body` of the note at `path` was
;; ticked, or takes that back. Returns #f on success, else what went wrong.
(define (log-done! path body done)
  (if (or done (path-exists? (diary-path)))
      (edit-note! (diary-path)
                  (new-diary-text)
                  (lambda (text) (change-log text (log-entry path body) done)))
      #f))

;; Replaces characters `from` to `to` of the current buffer.
(define (replace-range! from to replacement)
  (helix.static.set-current-selection-object!
   (helix.static.range->selection (helix.static.range from to)))
  (helix.static.replace-selection-with replacement))

;; Logs a task that was just ticked in today's diary itself. That buffer has
;; unsaved changes now, so the buffer is edited rather than the file. Keeps the
;; cursor at `column` of the task, which moves if the log is above it.
(define (log-in-buffer! path line-number column body done)
  (define rope (current-rope))
  (define task-line (text.rope->string (text.rope->line rope line-number)))
  (replace-range! 0
                  (text.rope-len-chars rope)
                  (change-log (text.rope->string rope) (log-entry path body) done))
  (define changed (current-rope))
  (define (task-at? n)
    (and (>= n 0)
         (< n (text.rope-len-lines changed))
         (string=? (text.rope->string (text.rope->line changed n)) task-line)))
  (define now-at
    (cond
      [(task-at? line-number) line-number]
      [(task-at? (+ line-number 1)) (+ line-number 1)]
      [(task-at? (- line-number 1)) (- line-number 1)]
      [else 0]))
  (define pos (+ (text.rope-line->char changed now-at) column))
  (helix.static.set-current-selection-object!
   (helix.static.range->selection (helix.static.range pos pos))))

(define (current-rope) (editor->text (editor->doc-id (editor-focus))))

;; Ticking a task in the vault also logs it in today's diary.
;;@doc
;; Tick or untick the task on this line (ticked ones go in today's log)
(define (hxwiki-todo-toggle)
  (define rope (current-rope))
  (define line-number (helix.static.get-current-line-number))
  (define line (text.rope->string (text.rope->line rope line-number)))
  (define marker (task-marker-index line))
  (define path (and (current-doc-path) (vault-path (current-doc-path))))
  (define logged (and marker (logged-note? path) (not (string=? (task-body line) ""))))
  (define in-diary (and logged (paths-equal? path (diary-path))))
  (define problem (and logged (not in-diary) (diary-problem)))
  (cond
    [(not marker) (set-status! "No task on this line")]
    [problem (set-error! problem)]
    [else
     (define selection (helix.static.current-selection-object))
     (define line-start (text.rope-line->char rope line-number))
     (define column (- (cursor-position) line-start))
     (define done (not (task-done? line)))
     (replace-range! (+ line-start marker) (+ line-start marker 1) (if done "x" " "))
     ;; Same length before and after, so the old selection is still valid
     (helix.static.set-current-selection-object! selection)
     (when in-diary (log-in-buffer! path line-number column (task-body line) done))
     (helix.static.commit_undo_checkpoint)
     (when (and logged (not in-diary))
       (define failure (log-done! path (task-body line) done))
       (when failure (set-error! failure)))]))

(define (add-todo! input)
  (define names (project-names))
  (define parsed (split-project-prefix input names))
  (define project (or (car parsed) (default-project names)))
  (define path (if project (project-path project) (diary-path)))
  (define task (cdr parsed))
  (if (string=? task "")
      (set-status! "Nothing to add")
      (let ([problem (edit-note! path
                                 (new-diary-text)
                                 (lambda (text) (add-task-to-text text task)))])
        (if problem
            (set-error! problem)
            (set-status! (string-append "Added to " (path->root-relative path)))))))

;; Without a "project:" prefix the task goes to the project matching the
;; current file or working directory, else to today's diary. Prompts when called
;; without arguments.
;;@doc
;; Add a task from anywhere: [project:] task [@YYYY-MM-DD]
(define (hxwiki-todo-add . args)
  (if (null? args)
      (push-component! (prompt "Todo ([project:] task): " add-todo!))
      (add-todo! (string-join args " "))))

;; --- todo list window ---

(define LIST-NAME "hxwiki-todo-list")

;; All fields are boxes except `project`, the name of the project Tab narrows
;; the list to (or #f). `rows` is a vector of headings (strings) and todos;
;; `selected` and `top` are row indices; `ticked` holds the todos ticked since
;; the rows were read, which stay visible so a slip can be undone.
(struct TodoList (project scoped rows selected top ticked))

;; Unsaved notes are read as they look in the editor, so that line numbers
;; match what Enter jumps to.
(define (read-rows project)
  (define docs (vault-docs))
  (define (read-note path)
    (define doc (find-doc docs path))
    (if doc (text.rope->string (editor->text doc)) (read-file-to-string path)))
  (define todos (collect-open-tasks read-note))
  (define shown
    (if project
        (filter (lambda (t) (paths-equal? (todo-path t) (project-path project))) todos)
        todos))
  (list->vector (todo-rows shown (today))))

(define (row-count state) (vector-length (unbox (TodoList-rows state))))
(define (row-at state i) (vector-ref (unbox (TodoList-rows state)) i))

;; The selected todo, or #f if the list is empty.
(define (selected-todo state)
  (if (= (row-count state) 0) #f (row-at state (unbox (TodoList-selected state)))))

(define (same-todo? a b)
  (and (string=? (todo-path a) (todo-path b)) (= (todo-line a) (todo-line b))))

(define (ticked? state t)
  (not (null? (filter (lambda (other) (same-todo? t other)) (unbox (TodoList-ticked state))))))

;; The nearest task row from `i` (inclusive) in direction `step`, or #f.
(define (next-task state i step)
  (cond
    [(or (< i 0) (>= i (row-count state))) #f]
    [(string? (row-at state i)) (next-task state (+ i step) step)]
    [else i]))

(define (select! state i step)
  (define target (next-task state i step))
  (when target (set-box! (TodoList-selected state) target)))

;; Reads the notes again, keeping `t` (a todo or #f) selected if it's listed.
(define (refresh! state t)
  (set-box! (TodoList-rows state)
            (read-rows (and (unbox (TodoList-scoped state)) (TodoList-project state))))
  (set-box! (TodoList-ticked state) '())
  (set-box! (TodoList-selected state) 0)
  (set-box! (TodoList-top state) 0)
  (select! state 0 1)
  (when t
    (let loop ([i 0])
      (when (< i (row-count state))
        (define row (row-at state i))
        (if (and (not (string? row)) (same-todo? row t))
            (set-box! (TodoList-selected state) i)
            (loop (+ i 1)))))))

(define (edit-todo! t change)
  (edit-note! (todo-path t) "" (lambda (text) (update-task text (todo-line t) (todo-text t) change))))

(define (tick-selected! state)
  (define t (selected-todo state))
  (when t
    (define ticked (unbox (TodoList-ticked state)))
    (define done (not (ticked? state t)))
    (define problem
      (or (diary-problem)
          (edit-todo! t toggle-done)
          (log-done! (todo-path t) (todo-text t) done)))
    (cond
      [problem (set-error! problem)]
      [(not done)
       (set-box! (TodoList-ticked state)
                 (filter (lambda (other) (not (same-todo? t other))) ticked))]
      [else (set-box! (TodoList-ticked state) (cons t ticked))])))

(define (pick-selected! state)
  (define t (selected-todo state))
  (when (and t (not (ticked? state t)))
    (define problem (edit-todo! t toggle-picked))
    (if problem (set-error! problem) (refresh! state t))))

(define (toggle-scope! state)
  (cond
    [(TodoList-project state)
     (set-box! (TodoList-scoped state) (not (unbox (TodoList-scoped state))))
     (refresh! state (selected-todo state))]
    [else (set-status! "No project note matches this file or folder")]))

(define (clip s width)
  (cond
    [(<= width 0) ""]
    [(<= (string-length s) width) s]
    [else (string-append (substring s 0 (- width 1)) "…")]))

;; Scrolls just enough to keep the selection visible, showing the heading
;; above it when it's the first task of its section.
(define (scroll! state height)
  (define selected (unbox (TodoList-selected state)))
  (define first-wanted
    (if (and (> selected 0) (string? (row-at state (- selected 1)))) (- selected 1) selected))
  (define top (unbox (TodoList-top state)))
  (define lowest (+ 1 (- selected height)))
  (set-box! (TodoList-top state) (max (min top first-wanted) lowest 0)))

(define (list-title state)
  (string-append " Todos: "
                 (if (unbox (TodoList-scoped state)) (TodoList-project state) "all notes")
                 " "))

(define (list-help state)
  (string-append " Enter open  x done  ! today  "
                 (cond
                   [(unbox (TodoList-scoped state)) "Tab all notes  "]
                   [(TodoList-project state)
                    (string-append "Tab only " (TodoList-project state) "  ")]
                   [else ""])
                 "Esc close "))

;; The note is named where the section heading doesn't already do so
(define (row-label state t now)
  (string-append (if (ticked? state t) "✓ " "  ")
                 (todo-text t)
                 (if (or (todo-overdue? t now) (todo-for-today? t now))
                     (string-append "  (" (todo-note t) ")")
                     "")))

(define (render-todo-list state rect frame)
  (define width (min 100 (- (area-width rect) 4)))
  (define height (min (+ 2 (max 1 (row-count state))) (- (area-height rect) 4)))
  (when (and (> width 10) (> height 2))
    (define x (+ (area-x rect) (quotient (- (area-width rect) width) 2)))
    (define y (+ (area-y rect) (quotient (- (area-height rect) height) 2)))
    (define inner (- width 4))
    (define box-area (area x y width height))
    (define base (theme-scope-ref "ui.popup"))
    (define normal (theme-scope-ref "ui.text"))
    (define now (today))
    (buffer/clear-with frame box-area base)
    (block/render frame box-area (make-block base normal "all" "rounded"))
    (frame-set-string! frame (+ x 2) y (clip (list-title state) inner) normal)
    (frame-set-string! frame (+ x 2) (+ y height -1) (clip (list-help state) inner) normal)
    (if (= (row-count state) 0)
        (frame-set-string! frame (+ x 2) (+ y 1) (clip "No open todos" inner) normal)
        (scroll! state (- height 2)))
    (define top (unbox (TodoList-top state)))
    (let loop ([line 0])
      (define i (+ top line))
      (when (and (< line (- height 2)) (< i (row-count state)))
        (define row (row-at state i))
        (define row-y (+ y 1 line))
        (define selected (= i (unbox (TodoList-selected state))))
        (when selected
          (buffer/clear-with frame
                             (area (+ x 1) row-y (- width 2) 1)
                             (theme-scope-ref "ui.menu.selected")))
        (if (string? row)
            (frame-set-string! frame (+ x 2) row-y (clip row inner) (theme-scope-ref "markup.heading"))
            (frame-set-string! frame
                               (+ x 2)
                               row-y
                               (clip (row-label state row now) inner)
                               (cond
                                 [selected (theme-scope-ref "ui.menu.selected")]
                                 [(ticked? state row) (theme-scope-ref "comment")]
                                 [(todo-overdue? row now) (theme-scope-ref "error")]
                                 [(todo-for-today? row now) (theme-scope-ref "warning")]
                                 [else normal])))
        (loop (+ line 1))))))

(define (open-todo! t)
  (helix.open (todo-path t))
  (helix.goto-line (todo-line t)))

(define (handle-todo-list-event state event)
  (define selected (unbox (TodoList-selected state)))
  (define last-row (- (row-count state) 1))
  (define char (key-event-char event))
  (define (key? c) (equal? char c))
  (cond
    [(not (key-event? event)) event-result/ignore]
    [(or (key-event-escape? event) (key? #\q)) event-result/close]
    [(key-event-enter? event)
     (define t (selected-todo state))
     (when t (enqueue-thread-local-callback (lambda () (open-todo! t))))
     event-result/close]
    [else
     (cond
       [(or (key-event-down? event) (key? #\j)) (select! state (+ selected 1) 1)]
       [(or (key-event-up? event) (key? #\k)) (select! state (- selected 1) -1)]
       [(key-event-page-down? event) (select! state (min (+ selected 10) last-row) 1)]
       [(key-event-page-up? event) (select! state (max (- selected 10) 0) 1)]
       [(key? #\g) (select! state 0 1)]
       [(key? #\G) (select! state last-row -1)]
       [(key? #\x) (tick-selected! state)]
       [(key? #\!) (pick-selected! state)]
       [(key-event-tab? event) (toggle-scope! state)])
     event-result/consume]))

;; Lists the open tasks of every note: overdue ones first, then today's, then
;; by note. Tab narrows the list to the project matching the current file or
;; working directory.
;;@doc
;; List open tasks: overdue, today, then by note (Tab: this project)
(define (hxwiki-todo-list)
  (define state
    (TodoList (default-project (project-names)) (box #f) (box (vector)) (box 0) (box 0) (box '())))
  (refresh! state #f)
  (if (= (row-count state) 0)
      (set-status! "No open todos")
      (push-component! (new-component! LIST-NAME
                                       state
                                       render-todo-list
                                       (hash "handle_event" handle-todo-list-event)))))

;; --- sync ---

(define *syncing* (box #f))

;; Shows what the sync pulled in. Notes edited meanwhile are left alone;
;; Helix itself warns before overwriting a file that changed on disk.
(define (reload-clean-notes!)
  (for-each (lambda (d)
              (when (and (path-exists? (car d)) (not (editor-document-dirty? (cdr d))))
                (editor-document-reload (cdr d))))
            (vault-docs)))

;; Runs in the background. On a conflict nothing is pushed and the notes stay
;; as they were.
;;@doc
;; Sync notes with git: commit, pull, push
(define (hxwiki-sync)
  (define unsaved (filter (lambda (d) (editor-document-dirty? (cdr d))) (vault-docs)))
  (cond
    [(unbox *syncing*) (set-status! "Already syncing")]
    [(not (null? unsaved))
     (set-error! (string-append "Not synced: save " (file-name (car (car unsaved))) " first"))]
    [else
     (define root (wiki-root))
     (set-box! *syncing* #t)
     (set-status! "Syncing notes...")
     (spawn-native-thread
      (lambda ()
        (define result
          (with-handler (lambda (e) (cons 'error (string-append "Sync failed: " (to-string e))))
                        (sync-vault! root)))
        (hx.with-context
         (lambda ()
           (set-box! *syncing* #f)
           (if (equal? (car result) 'ok) (set-status! (cdr result)) (set-error! (cdr result)))
           (reload-clean-notes!)))))]))
