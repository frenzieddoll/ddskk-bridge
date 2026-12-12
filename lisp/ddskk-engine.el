;;; ddskk-engine.el --- Drive DDSKK from external key events  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; IME 用に、外部から 1 キーずつ与えたイベントで本物の DDSKK を動かし、
;; 確定文字列・未確定文字列・モードを取り出す。
;;
;; 入力コンテキストごとに専用バッファを持つ。キーは `execute-kbd-macro' で
;; 1 キーずつ Emacs のコマンドループに通すので、DDSKK のキーマップ、
;; `this-command-keys'、`last-command-event'、pre/post-command-hook、
;; DDSKK の advice（newline / keyboard-quit 等）と ddskk-ime-init.el の
;; advice がそのまま効く。
;;
;; バッファの中身は「確定済み + 未確定（▽/▼ 以降）」で、ローマ字の途中は
;; `skk-prefix'（オーバーレイ表示）にある。各キーの処理後に確定済み部分を
;; 取り出してバッファから削除する。
;;
;; 候補一覧（`read-event'）や辞書登録（ミニバッファ）などの対話には
;; まだ対応しない。対話に入ったら取消し、`interaction-unsupported' を返す。
;;
;; 入力モードは全体で 1 つ（`ddskk-engine-mode'）。フォーカスを得た
;; コンテキストに適用し、フォーカスを失ったコンテキストの未確定は取消す。

;;; Code:

(require 'skk)
(require 'cl-lib)

(defvar ddskk-engine-mode 'latin
  "Current input mode shared by all contexts.
One of `latin', `hiragana', `katakana', `jisx0208-latin' or `abbrev'.")

(defvar ddskk-engine-latin-keys (list ?\C-j ?\C-l)
  "Keys passed to DDSKK in latin mode when nothing is being composed.
C-l changes nothing there, but the IME's own keys never reach the
application.  All other keys go to the application.")

(defvar ddskk-engine-composing-commands
  '(newline newline-and-indent keyboard-quit self-insert-command
    delete-backward-char backward-delete-char-untabify)
  "Non-DDSKK commands that DDSKK handles while composing.
DDSKK advises or remaps these to commit or cancel the conversion.")

(defvar ddskk-engine--sessions (make-hash-table :test #'equal)
  "Context id -> session buffer.")

(defvar ddskk-engine--focused nil
  "Context id that has the focus, or nil.")

(defvar ddskk-engine--running nil
  "Non-nil while a key is being executed by the engine.")

(define-error 'ddskk-engine-interaction
              "DDSKK requested interactive input")

;;;; Interaction guard

(defun ddskk-engine--macro-exhausted-p ()
  "Return non-nil if the key being executed has been consumed."
  (and ddskk-engine--running
       executing-kbd-macro
       (>= executing-kbd-macro-index (length executing-kbd-macro))))

(defun ddskk-engine--guard-read (orig &rest args)
  "Signal instead of waiting for input inside the engine.
Call ORIG with ARGS otherwise."
  (if (ddskk-engine--macro-exhausted-p)
      (signal 'ddskk-engine-interaction (list orig))
    (apply orig args)))

(defun ddskk-engine--guard-minibuffer (orig &rest args)
  "Signal instead of entering the minibuffer inside the engine.
Call ORIG with ARGS otherwise."
  (if ddskk-engine--running
      (signal 'ddskk-engine-interaction (list orig))
    (apply orig args)))

(dolist (f '(read-event read-char read-char-exclusive read-key))
  (advice-add f :around #'ddskk-engine--guard-read))
(advice-add 'read-from-minibuffer :around #'ddskk-engine--guard-minibuffer)

;;;; State

(defun ddskk-engine--current-mode ()
  "Return the DDSKK mode of the current buffer."
  (cond (skk-abbrev-mode 'abbrev)
        (skk-jisx0208-latin-mode 'jisx0208-latin)
        ((and skk-j-mode skk-katakana) 'katakana)
        (skk-j-mode 'hiragana)
        (t 'latin)))

(defun ddskk-engine--apply-mode (mode)
  "Put the current buffer into MODE."
  (unless (eq mode (ddskk-engine--current-mode))
    (pcase mode
      ('latin (skk-latin-mode-on))
      ('hiragana (skk-j-mode-on))
      ('katakana (skk-j-mode-on t))
      ('jisx0208-latin (skk-jisx0208-latin-mode-on))
      ;; ▽ モードは未確定を持つので、フォーカス移動後は持ち越さない。
      ('abbrev (skk-j-mode-on)))))

(defun ddskk-engine--prefix ()
  "Return the pending romaji prefix."
  (if (stringp skk-prefix) skk-prefix ""))

(defun ddskk-engine--preedit-start ()
  "Return the buffer position where uncommitted text starts."
  (if (and skk-henkan-mode
           (markerp skk-henkan-start-point)
           (marker-position skk-henkan-start-point))
      ;; ▽/▼ は `skk-henkan-start-point' の直前にある。
      (max (point-min) (1- skk-henkan-start-point))
    (point-max)))

(defun ddskk-engine--idle-p ()
  "Return non-nil if nothing is being composed in the current buffer."
  (and (null skk-henkan-mode)
       (string-empty-p (ddskk-engine--prefix))))

(defun ddskk-engine--utf16-length (string)
  "Return the length of STRING in UTF-16 code units."
  (cl-loop for c across string sum (if (> c #xFFFF) 2 1)))

(defvar-local ddskk-engine--commit-end nil
  "Marker after the text already reported as committed.")

(defun ddskk-engine--take-commit ()
  "Return the text committed since the last call.
The buffer is emptied only when nothing is being composed: deleting
text while DDSKK holds a romaji prefix moves point, and DDSKK then
drops the prefix."
  (unless (markerp ddskk-engine--commit-end)
    (setq ddskk-engine--commit-end (copy-marker (point-min))))
  (let* ((start (max (point-min) ddskk-engine--commit-end))
         (end (max start (ddskk-engine--preedit-start)))
         (text (buffer-substring-no-properties start end)))
    (set-marker ddskk-engine--commit-end end)
    (when (ddskk-engine--idle-p)
      (erase-buffer))
    text))

(defun ddskk-engine--preedit ()
  "Return (TEXT . CURSOR) for the uncommitted text.
CURSOR counts UTF-16 code units from the start of TEXT."
  (let* ((start (ddskk-engine--preedit-start))
         (pt (max start (point)))
         (before (concat (buffer-substring-no-properties start pt)
                         (ddskk-engine--prefix)))
         (after (buffer-substring-no-properties pt (point-max))))
    (cons (concat before after) (ddskk-engine--utf16-length before))))

(defun ddskk-engine--result (handled commit &optional error)
  "Build a key result plist for the current buffer.
HANDLED, COMMIT and ERROR are stored as given."
  (let ((preedit (ddskk-engine--preedit)))
    (list :handled handled
          :commit commit
          :preedit (car preedit)
          :cursor (cdr preedit)
          :mode ddskk-engine-mode
          :composing (not (ddskk-engine--idle-p))
          :error error)))

;;;; Sessions

(defun ddskk-engine--buffer (context-id)
  "Return the live session buffer of CONTEXT-ID or signal an error."
  (let ((buf (gethash context-id ddskk-engine--sessions)))
    (unless (buffer-live-p buf)
      (error "Unknown context: %S" context-id))
    buf))

(defmacro ddskk-engine--with-session (context-id &rest body)
  "Run BODY in the session buffer of CONTEXT-ID shown in the selected window."
  (declare (indent 1))
  (let ((buf (make-symbol "buf")))
    `(let ((,buf (ddskk-engine--buffer ,context-id)))
       ;; `execute-kbd-macro' は選択ウィンドウのバッファでコマンドを実行する。
       (unless (eq (window-buffer (selected-window)) ,buf)
         (set-window-buffer (selected-window) ,buf))
       (with-current-buffer ,buf
         ,@body))))

(defun ddskk-engine-open (context-id)
  "Create a session for CONTEXT-ID and return its key result plist."
  (let ((buf (get-buffer-create (format " *ddskk-ime %s*" context-id))))
    (puthash context-id buf ddskk-engine--sessions)
    (with-current-buffer buf
      (setq buffer-undo-list t)
      (erase-buffer)
      (unless skk-mode
        (skk-mode 1))
      (ddskk-engine--apply-mode ddskk-engine-mode)
      (ddskk-engine--result nil ""))))

(defun ddskk-engine-close (context-id)
  "Discard the session of CONTEXT-ID."
  (let ((buf (gethash context-id ddskk-engine--sessions)))
    (remhash context-id ddskk-engine--sessions)
    (when (equal ddskk-engine--focused context-id)
      (setq ddskk-engine--focused nil))
    (when (buffer-live-p buf)
      (kill-buffer buf))
    nil))

(defun ddskk-engine--cancel ()
  "Discard everything being composed in the current buffer."
  (let ((tries 0))
    ;; DDSKK 標準の C-g（▼→▽→取消）を使う。
    (while (and (not (ddskk-engine--idle-p)) (< tries 3))
      (cl-incf tries)
      (condition-case nil
          (let ((ddskk-engine--running t))
            (execute-kbd-macro (vector ?\C-g)))
        ((quit error) nil))
      (ddskk-engine--take-commit)))
  (unless (ddskk-engine--idle-p)
    (skk-erase-prefix 'clean)
    (setq skk-henkan-mode nil)
    (erase-buffer))
  (when (eq (ddskk-engine--current-mode) 'abbrev)
    (skk-j-mode-on))
  ;; フォーカスを失ったコンテキストのモードは全体のモードに反映しない。
  (when (eq (current-buffer)
            (and ddskk-engine--focused
                 (gethash ddskk-engine--focused ddskk-engine--sessions)))
    (setq ddskk-engine-mode (ddskk-engine--current-mode))))

(defun ddskk-engine-reset (context-id)
  "Cancel the uncommitted input of CONTEXT-ID and return its key result."
  (ddskk-engine--with-session context-id
    (ddskk-engine--cancel)
    (ddskk-engine--result nil "")))

(defun ddskk-engine-focus (context-id focused)
  "Tell the engine that CONTEXT-ID got (FOCUSED non-nil) or lost the focus.
Losing the focus cancels the uncommitted input.  Return the key result."
  (if focused
      (progn
        (when (and ddskk-engine--focused
                   (not (equal ddskk-engine--focused context-id))
                   (gethash ddskk-engine--focused ddskk-engine--sessions))
          (ddskk-engine-focus ddskk-engine--focused nil))
        (setq ddskk-engine--focused context-id)
        (ddskk-engine--with-session context-id
          (ddskk-engine--apply-mode ddskk-engine-mode)
          (ddskk-engine--result nil "")))
    (when (equal ddskk-engine--focused context-id)
      (setq ddskk-engine--focused nil))
    (ddskk-engine-reset context-id)))

;;;; Keys

(defun ddskk-engine--skk-command-p (command)
  "Return non-nil if COMMAND belongs to DDSKK or the IME settings."
  (and (symbolp command)
       (string-match-p "\\`\\(?:skk-\\|ddskk-\\)" (symbol-name command))))

(defun ddskk-engine--wants-key-p (event)
  "Return non-nil if DDSKK should process EVENT in the current state."
  (let ((command (key-binding (vector event) t)))
    (cond
     ((not (ddskk-engine--idle-p))
      (or (ddskk-engine--skk-command-p command)
          (memq command ddskk-engine-composing-commands)))
     ((eq (ddskk-engine--current-mode) 'latin)
      (memq event ddskk-engine-latin-keys))
     ;; 未確定がなければ、印字可能文字と C-j・C-l だけ。DEL・TAB も DDSKK の
     ;; コマンドに束縛されているが、アプリに渡す（crates/routing と同じ規則）。
     (t (and (or (and (characterp event) (<= 32 event 126))
                 (memq event '(?\C-j ?\C-l)))
             (ddskk-engine--skk-command-p command))))))

(defun ddskk-engine-key (context-id event)
  "Process the Emacs input EVENT in CONTEXT-ID.
Return a plist:
  :handled    non-nil if the engine consumed EVENT; nil means the
              application should receive it
  :commit     text to insert into the document
  :preedit    uncommitted text, including ▽/▼ and romaji in progress
  :cursor     cursor position in :preedit in UTF-16 code units
  :mode       the input mode after EVENT
  :composing  non-nil if anything is uncommitted
  :error      nil, or `interaction-unsupported' if DDSKK asked for
              interactive input and the conversion was cancelled"
  (unless (equal ddskk-engine--focused context-id)
    (ddskk-engine-focus context-id t))
  (ddskk-engine--with-session context-id
    (if (not (ddskk-engine--wants-key-p event))
        (ddskk-engine--result nil "")
      (let ((error-kind nil)
            (commit ""))
        (condition-case nil
            (let ((ddskk-engine--running t))
              (execute-kbd-macro (vector event)))
          (ddskk-engine-interaction
           (setq error-kind 'interaction-unsupported))
          (quit nil)
          ;; DDSKK の `skk-error' 等。状態はそのまま残す。
          (error (setq error-kind 'command-error)))
        (if (eq error-kind 'interaction-unsupported)
            (ddskk-engine--cancel)
          (setq commit (ddskk-engine--take-commit)))
        (setq ddskk-engine-mode (ddskk-engine--current-mode))
        (ddskk-engine--result t commit error-kind)))))

(provide 'ddskk-engine)
;;; ddskk-engine.el ends here
