;; Copyright (C) 2026 Sipmann
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; keybindings-example.scm - example wiring for hxwiki
;;;
;;; Copy the relevant parts into your own ~/.config/helix/init.scm and adjust
;;; to taste. Assumes cogs/keymaps.scm is already present in your Helix config
;;; (see https://github.com/mattwparas/helix-config for that helper).

(require "cogs/keymaps.scm")
(require "hxwiki/hxwiki.scm")

;; Point this at your own vault. Defaults to "~/hxwiki" if you don't call this.
(set-hxwiki-root! "~/hxwiki")

;; How diary notes are named, below <vault>/diary. This is the default; use
;; "%Y-%m-%d" for a single flat folder.
(set-hxwiki-diary-format! "%Y/%m/%d")

;; Name of the per-note folder :hxwiki-paste-image saves clipboard images
;; into (a sibling of the note, not a single vault-wide folder). Defaults to
;; "assets" if you don't call this.
(set-hxwiki-assets-dir-name! "assets")

;; space w w -> open the wiki index
;; space w d -> open/create today's diary entry
;; space w p -> paste the clipboard image into the current note (Windows only for now)
(keymap (global)
  (normal (space (w (w ":hxwiki-index") (d ":hxwiki-diary-today") (p ":hxwiki-paste-image")))))

;; Capital W, as space w t and space w s are Helix's own window commands:
;; space W t -> list open todos     space W a -> add a todo
;; space W x -> tick/untick a todo  space W s -> sync the vault with git
(keymap (global)
  (normal (space (W (t ":hxwiki-todo-list") (a ":hxwiki-todo-add")
                    (x ":hxwiki-todo-toggle") (s ":hxwiki-sync")))))

;; Enter (normal mode), only in .md files, follows/creates the [[link]] under the cursor
(define md-keybindings (deep-copy-global-keybindings))
(merge-keybindings md-keybindings (keymap (normal (ret ":hxwiki-follow-or-create"))))
(set-global-buffer-or-extension-keymap (hash "md" md-keybindings))
