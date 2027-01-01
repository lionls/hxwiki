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

;;@doc
;; Opens (or creates) the wiki's index.md
(define (hxwiki-index)
  (helix.open (string-append (wiki-root) "/index.md")))

;;@doc
;; Opens (or creates) today's diary entry, at diary/YYYY/MM/DD.md
(define (hxwiki-diary-today)
  (define date (local-time/now! "%Y-%m-%d"))
  (define date-path (local-time/now! "%Y/%m/%d"))
  (define rel (string-append "diary/" date-path ".md"))
  (define full (string-append (wiki-root) "/" rel))
  (define is-new (not (path-exists? full)))
  (ensure-parent-dir! full)
  (helix.open full)
  (when is-new
    (helix.static.insert_string (string-append "# " date "\n\n"))))

;;@doc
;; Follows the [[...]] link under the cursor, creating the target file if it
;; doesn't exist yet
(define (hxwiki-follow-or-create)
  (define text (current-doc-text))
  (define pos (cursor-position))
  (define name (find-link-at text pos))
  (if name
      (let ([target (link-name->path name)])
        (ensure-parent-dir! target)
        (helix.open target))
      (set-status! "No [[link]] under the cursor")))

;;@doc
;; Renames the current note to <new-name> (same syntax as a [[link]] name:
;; "/"-prefixed to anchor it to the wiki root, otherwise relative to the
;; current note's directory) and rewrites every [[link]] across the vault
;; that pointed at it. The note being renamed must already be saved to disk.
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

;;@doc
;; Saves the image currently on the OS clipboard into a folder next to the
;; current note (named by (wiki-assets-dir-name), "assets" by default --
;; override with set-hxwiki-assets-dir-name!) and inserts a ![](...) link to
;; it at the cursor. The current buffer must already be a saved note.
;; Windows only for now.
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

;;@doc
;; Toggles the task on the cursor's line between "- [ ]" and "- [x]"
(define (hxwiki-todo-toggle)
  (define rope (editor->text (editor->doc-id (editor-focus))))
  (define line-number (helix.static.get-current-line-number))
  (define line (text.rope->string (text.rope->line rope line-number)))
  (define marker (task-marker-index line))
  (if marker
      (let ([selection (helix.static.current-selection-object)]
            [pos (+ (text.rope-line->char rope line-number) marker)])
        (helix.static.set-current-selection-object!
         (helix.static.range->selection (helix.static.range pos (+ pos 1))))
        (helix.static.replace-selection-with (if (task-done? line) " " "x"))
        ;; Same length before and after, so the old selection is still valid
        (helix.static.set-current-selection-object! selection)
        (helix.static.commit_undo_checkpoint))
      (set-status! "No task on this line")))

(define (today) (local-time/now! "%Y-%m-%d"))

(define (diary-path)
  (string-append (wiki-root) "/diary/" (local-time/now! "%Y/%m/%d") ".md"))

;; Where a task without a "project:" prefix goes: the project of the current
;; file, else of Helix's working directory, else #f (today's diary).
(define (default-project names)
  (define doc (current-doc-path))
  (or (and doc (project-for-path doc names)) (project-for-path (helix.static.get-helix-cwd) names)))

(define (add-todo! input)
  (define names (project-names))
  (define parsed (split-project-prefix input names))
  (define project (or (car parsed) (default-project names)))
  (define path (if project (project-path project) (diary-path)))
  (define doc (find-doc (open-docs) path))
  (cond
    [(string=? (cdr parsed) "") (set-status! "Nothing to add")]
    ;; Writing the file underneath unsaved edits would make one of them lose
    [(and doc (editor-document-dirty? doc))
     (set-error! (string-append "Not added: save " (path->root-relative path) " first"))]
    [else
     (define text
       (if (path-exists? path)
           (read-file-to-string path)
           (string-append "# " (today) "\n")))
     (ensure-parent-dir! path)
     (write-string-to-file! path (add-task-to-text text (cdr parsed)))
     (when doc (editor-document-reload doc))
     (set-status! (string-append "Added to " (path->root-relative path)))]))

;;@doc
;; Adds a task to a project note's "Todo" section, from any file:
;; `:hxwiki-todo-add [project:] task`. Without a project it goes to the one
;; matching the current file or working directory, else to today's diary.
;; Prompts when called without arguments.
(define (hxwiki-todo-add . args)
  (if (null? args)
      (push-component! (prompt "Todo ([project:] task): " add-todo!))
      (add-todo! (string-join args " "))))

;; --- todo list window ---

(define LIST-NAME "hxwiki-todo-list")

;; `rows` is a vector of headings (strings) and todos; `selected` and `top`
;; are boxed row indices.
(struct TodoList (rows selected top))

(define (row-at state i) (vector-ref (TodoList-rows state) i))

;; The nearest task row from `i` (inclusive) in direction `step`, or #f.
(define (next-task state i step)
  (cond
    [(or (< i 0) (>= i (vector-length (TodoList-rows state)))) #f]
    [(string? (row-at state i)) (next-task state (+ i step) step)]
    [else i]))

(define (select! state i step)
  (define target (next-task state i step))
  (when target (set-box! (TodoList-selected state) target))
  event-result/consume)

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
    (if (string? (row-at state (- selected 1))) (- selected 1) selected))
  (define top (unbox (TodoList-top state)))
  (define lowest (+ 1 (- selected height)))
  (set-box! (TodoList-top state) (max (min top first-wanted) lowest 0)))

(define (render-todo-list state rect frame)
  (define width (min 100 (- (area-width rect) 4)))
  (define height (min (+ 2 (vector-length (TodoList-rows state))) (- (area-height rect) 4)))
  (when (and (> width 10) (> height 2))
    (define x (+ (area-x rect) (quotient (- (area-width rect) width) 2)))
    (define y (+ (area-y rect) (quotient (- (area-height rect) height) 2)))
    (define box-area (area x y width height))
    (define base (theme-scope-ref "ui.popup"))
    (define normal (theme-scope-ref "ui.text"))
    (define now (today))
    (buffer/clear-with frame box-area base)
    (block/render frame box-area (make-block base normal "all" "rounded"))
    (frame-set-string! frame (+ x 2) y (clip " Todos - Enter: open, Esc: close " (- width 4)) normal)
    (scroll! state (- height 2))
    (define top (unbox (TodoList-top state)))
    (let loop ([line 0])
      (define i (+ top line))
      (when (and (< line (- height 2)) (< i (vector-length (TodoList-rows state))))
        (define row (row-at state i))
        (define row-y (+ y 1 line))
        (define inner (- width 4))
        (cond
          [(string? row)
           (frame-set-string! frame (+ x 2) row-y (clip row inner) (theme-scope-ref "markup.heading"))]
          [else
           (define due (todo-due row))
           (define late (and due (string<? due now)))
           (define label
             (string-append "  "
                            (todo-text row)
                            (if late (string-append "  (" (todo-note row) ")") "")))
           (define selected (= i (unbox (TodoList-selected state))))
           (when selected
             (buffer/clear-with frame (area (+ x 1) row-y (- width 2) 1) (theme-scope-ref "ui.menu.selected")))
           (frame-set-string! frame (+ x 2) row-y (clip label inner)
                              (cond
                                [selected (theme-scope-ref "ui.menu.selected")]
                                [late (theme-scope-ref "error")]
                                [(equal? due now) (theme-scope-ref "warning")]
                                [else normal]))])
        (loop (+ line 1))))))

(define (open-todo! t)
  (helix.open (todo-path t))
  (helix.goto-line (todo-line t)))

(define (handle-todo-list-event state event)
  (define selected (unbox (TodoList-selected state)))
  (define char (key-event-char event))
  (cond
    [(not (key-event? event)) event-result/ignore]
    [(or (key-event-escape? event) (equal? char #\q)) event-result/close]
    [(key-event-enter? event)
     (define t (row-at state selected))
     (enqueue-thread-local-callback (lambda () (open-todo! t)))
     event-result/close]
    [(or (key-event-down? event) (equal? char #\j)) (select! state (+ selected 1) 1)]
    [(or (key-event-up? event) (equal? char #\k)) (select! state (- selected 1) -1)]
    [(key-event-page-down? event)
     (select! state (min (+ selected 10) (- (vector-length (TodoList-rows state)) 1)) 1)]
    [(or (key-event-page-up? event) (equal? char #\g)) (select! state (if (equal? char #\g) 0 (max 0 (- selected 10))) 1)]
    [(equal? char #\G) (select! state (- (vector-length (TodoList-rows state)) 1) -1)]
    [else event-result/consume]))

;;@doc
;; Lists the open tasks of every note: overdue ones first, then by note.
;; Enter jumps to the task; j/k or the arrows move; Esc or q closes.
(define (hxwiki-todo-list)
  (define docs (vault-docs))
  ;; Unsaved notes are listed as they look in the editor, so that line
  ;; numbers match what Enter jumps to
  (define (read-note path)
    (define doc (find-doc docs path))
    (if doc (text.rope->string (editor->text doc)) (read-file-to-string path)))
  (define rows (todo-rows (collect-open-tasks read-note) (today)))
  (if (null? rows)
      (set-status! "No open todos")
      ;; Row 0 is always a heading, so the first task is row 1
      (push-component! (new-component! LIST-NAME
                                       (TodoList (list->vector rows) (box 1) (box 0))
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

;;@doc
;; Commits all notes, pulls with rebase and pushes, in the background. On a
;; conflict nothing is pushed and the notes stay as they were.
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
