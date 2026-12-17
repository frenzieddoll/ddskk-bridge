;;; ddskk-engine.el --- Drive DDSKK from external key events  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; IME 用に、外部から 1 キーずつ与えたイベントで本物の DDSKK を動かし、
;; 確定文字列・未確定文字列・モードを取り出す。
;;
;; 入力コンテキストごとに専用バッファを持つ。DDSKK は専用のスレッドで動き、
;; そこで Emacs 本物のコマンドループを回す。キーは「1 つずつ届くキーボード
;; マクロ」としてそのループに入るので、DDSKK のキーマップ、`last-command'、
;; pre/post-command-hook、ミニバッファ（辞書登録・確認）、`read-event' で待つ
;; 候補一覧は、どれも本来の動きをする。エンジンは、DDSKK が次のキーを待つ
;; ところで画面の状態を取り出して返し、次のキーが来たら続きから動かす。
;;
;; バッファの中身は「確定済み + 未確定（▽/▼ 以降）」で、ローマ字の途中は
;; `skk-prefix'（オーバーレイ表示）にある。各キーの処理後に確定済み部分を
;; 取り出してバッファから削除する。
;;
;; 入力モードは全体で 1 つ（`ddskk-engine-mode'）。フォーカスを得た
;; コンテキストに適用し、フォーカスを失ったコンテキストの未確定は取消す。

;; ファイルは 4 つに分かれる。
;; - ddskk-engine-loop.el: スレッドとコマンドループ（Emacs だけに頼る）
;; - ddskk-engine-adapter.el: DDSKK への advice と、状態の読み取り
;; - ddskk-engine-document.el: 確定と未確定の取り出し、アプリの文書の写し
;; - このファイル: セッション、キーの振り分け、結果

;;; Code:

(require 'skk)
(require 'cl-lib)
(require 'seq)
(require 'ddskk-bridge-keys)
(require 'ddskk-engine-loop)
(require 'ddskk-engine-adapter)
(require 'ddskk-engine-document)

(defvar ddskk-engine-mode 'latin
  "Current input mode shared by all contexts.
One of `latin', `hiragana', `katakana', `jisx0208-latin' or `abbrev'.")

(defvar ddskk-engine-composing-commands
  '(newline newline-and-indent keyboard-quit self-insert-command
            delete-backward-char backward-delete-char-untabify)
  "Non-DDSKK commands that DDSKK handles while composing.
DDSKK advises or remaps these to commit or cancel the conversion.")

(defvar ddskk-engine--sessions (make-hash-table :test #'equal)
  "Context id -> session buffer.")

(defvar ddskk-engine--focused nil
  "Context id that has the focus, or nil.")

;;;; Result
;;
;; 結果は、DDSKK がキーを処理し終えたときの画面の状態（view）から作る。view を
;; 読むだけでは、候補や注釈の S 式は評価されず、DDSKK の状態も変わらない。

(defvar-local ddskk-engine--published nil
  "The view in the last result of this session.")

(defun ddskk-engine--view ()
  "Return what the current (session) buffer shows, as a plist.
During a registration, :mode is that of its minibuffer."
  (let* ((mine (eq (current-buffer) ddskk-engine--session))
         (minibuffer (and mine (ddskk-engine--minibuffer)))
         (preedit (ddskk-engine--preedit)))
    (list :preedit (car preedit)
          :cursor (cdr preedit)
          :mode (if (and minibuffer (buffer-local-value 'skk-mode minibuffer))
                    (with-current-buffer minibuffer (ddskk-engine--current-mode))
                  ddskk-engine-mode)
          :composing (or (and mine ddskk-engine--waiting t)
                         (not (ddskk-engine--idle-p)))
          :candidates (and mine ddskk-engine--list)
          :registration (and mine (ddskk-engine--minibuffer-info))
          :message ddskk-engine--message
          :annotation (with-current-buffer (or minibuffer (current-buffer))
                        (ddskk-engine--annotation))
          :error ddskk-engine--error)))

(defun ddskk-engine--result (handled commit)
  "Build a key result plist for the current (session) buffer.
HANDLED is stored as given, and COMMIT is a plist from
`ddskk-engine--take-commit'; `ddskk-engine-key' describes the rest.
:hide-candidates and :hide-registration are non-nil when one shown by an
earlier result has gone."
  (let* ((view (ddskk-engine--view))
         (gone (lambda (what)
                 (and (plist-get ddskk-engine--published what)
                      (not (plist-get view what))))))
    (prog1
        (append (list :handled handled) commit view
                (list :hide-candidates (funcall gone :candidates)
                      :hide-registration (funcall gone :registration)))
      (setq ddskk-engine--published view))))

;;;; Sessions

(defun ddskk-engine--buffer (context-id)
  "Return the live session buffer of CONTEXT-ID or signal an error."
  (let ((buf (gethash context-id ddskk-engine--sessions)))
    (unless (buffer-live-p buf)
      (error "Unknown context: %S" context-id))
    buf))

(defun ddskk-engine-open (context-id)
  "Create a session for CONTEXT-ID and return its key result plist."
  (let ((buf (get-buffer-create (format " *ddskk-bridge %s*" context-id))))
    (puthash context-id buf ddskk-engine--sessions)
    (with-current-buffer buf
      (setq buffer-undo-list t)
      (erase-buffer)
      (unless skk-mode
        (skk-mode 1))
      (ddskk-engine--apply-mode ddskk-engine-mode)
      (ddskk-engine--result nil ddskk-engine--no-commit))))

(defun ddskk-engine-close (context-id)
  "Discard the session of CONTEXT-ID."
  (let ((buf (gethash context-id ddskk-engine--sessions)))
    (remhash context-id ddskk-engine--sessions)
    (when (equal ddskk-engine--focused context-id)
      (setq ddskk-engine--focused nil))
    ;; アプリが ExitProcess などで終わると、フォーカスの喪失（取消）なしに
    ;; ここへ来る。未確定を取消してから消す:
    ;; - DDSKK はバッファを消す前に ▼ を確定する（kill-buffer-hook）ので、
    ;;   選ばれていない候補を個人辞書が覚えてしまう。
    ;; - DDSKK のスレッドがこのバッファの中で待っていると、消せない。
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (ignore-errors (ddskk-engine--cancel))
        ;; 取消せなかったときも、確定させない。
        (setq skk-henkan-mode nil))
      (kill-buffer buf))
    nil))

(defun ddskk-engine--feed (event)
  "Have DDSKK process EVENT in the current session buffer."
  (setq ddskk-engine--session (current-buffer)
        ddskk-engine--pauses 0)
  (ddskk-engine--send (cons 'key event)))

(defun ddskk-engine--abandon ()
  "Take DDSKK out of whatever it waits in for the current session buffer.
Its commands and minibuffers are left without going on."
  (when (and ddskk-engine--waiting (eq (current-buffer) ddskk-engine--session))
    (ddskk-engine--send 'abandon)))

(defun ddskk-engine--cancel ()
  "Discard everything being composed in the current buffer."
  ;; C-g を 1 つ送るのでは足りない: DDSKK は、空の登録の後に候補一覧を
  ;; 開き直すなど、続きを動かす。
  (ddskk-engine--abandon)
  (setq ddskk-engine--before nil
        ddskk-engine--after nil)
  ;; 個人設定のキーに関係なく、DDSKK の C-g を使う。
  (ddskk-bridge-keys-select nil)
  (let ((tries 0))
    ;; DDSKK 標準の C-g（▼→▽→取消）を使う。
    (while (and (not (ddskk-engine--idle-p)) (< tries 3))
      (cl-incf tries)
      (ddskk-engine--feed ?\C-g)
      (unless ddskk-engine--document
        (ddskk-engine--take-commit))))
  (setq ddskk-engine--message nil
        ddskk-engine--error nil)
  (ddskk-engine--abandon)
  (unless (ddskk-engine--idle-p)
    (skk-erase-prefix 'clean)
    (setq skk-henkan-mode nil)
    (unless ddskk-engine--document
      (erase-buffer)))
  ;; 確定の取り消しなどで文書から消えた文字を、失わせない。
  (ddskk-engine--restore-origin)
  (when (eq (ddskk-engine--current-mode) 'abbrev)
    (skk-j-mode-on))
  ;; フォーカスを失ったコンテキストのモードは全体のモードに反映しない。
  (when (eq (current-buffer)
            (and ddskk-engine--focused
                 (gethash ddskk-engine--focused ddskk-engine--sessions)))
    (setq ddskk-engine-mode (ddskk-engine--current-mode))))

(defun ddskk-engine-reset (context-id)
  "Cancel the uncommitted input of CONTEXT-ID and return its key result."
  (ddskk-engine-forget-last-command)
  (with-current-buffer (ddskk-engine--buffer context-id)
    (ddskk-engine--cancel)
    (ddskk-engine--result nil (ddskk-engine--cancelled-commit))))

(defun ddskk-engine--cancelled-commit ()
  "Return the commit after `ddskk-engine--cancel'.
Only a known document may have something to put back."
  (if ddskk-engine--document
      (ddskk-engine--take-commit)
    ddskk-engine--no-commit))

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
        (with-current-buffer (ddskk-engine--buffer context-id)
          (ddskk-engine--apply-mode ddskk-engine-mode)
          (ddskk-engine--result nil ddskk-engine--no-commit)))
    (when (equal ddskk-engine--focused context-id)
      (setq ddskk-engine--focused nil))
    (prog1 (ddskk-engine-reset context-id)
      ;; 戻ってくるまでに、文書は変わるかもしれない。
      (with-current-buffer (ddskk-engine--buffer context-id)
        (ddskk-engine--forget-document)))))

(defun ddskk-engine-set-document (context-id before &optional after selected)
  "Tell the engine the text around the cursor of CONTEXT-ID.
BEFORE and AFTER are the text before and after the cursor, or around the
SELECTED text; they need not be all of it.  BEFORE nil means that it is
not known (any more).

Only for an application whose text can be replaced: from now on, results
may have :commit-replaces.  It lasts until the application gets a key
\(see AFTER-APP-KEY in `ddskk-engine-key') or CONTEXT-ID loses the focus.
Return non-nil if the engine knows the document now.  While something is
being composed, only BEFORE nil has an effect."
  (with-current-buffer (ddskk-engine--buffer context-id)
    (cond
     ((null before)
      (ddskk-engine--forget-document))
     ((and (ddskk-engine--idle-p)
           (not (and ddskk-engine--waiting (eq (current-buffer) ddskk-engine--session))))
      (ddskk-engine--learn-document before (or after "") (or selected ""))))
    (and ddskk-engine--document t)))

;;;; Keys

(defun ddskk-engine--motion (event)
  "Return the cursor motion EVENT stands for, or nil.
One of `left', `right', `home', `end' or `delete'.  Emacs keys (C-b...)
and the keys Windows sends for them (AutoHotkey) mean the same."
  (pcase event
    ((or 'left ?\C-b) 'left)
    ((or 'right ?\C-f) 'right)
    ((or 'home ?\C-a) 'home)
    ((or 'end ?\C-e) 'end)
    ((or 'delete 'deletechar ?\C-d) 'delete)))

;; 既定が nil なのは、常駐 Emacs の `w32-set-clipboard-data' がエラーなしで戻るのに、
;; 貼り付けられなかったため（計画書の課題）。できないのに「コピーした」と出さない。
(defvar ddskk-engine-copy-function nil
  "Function putting its argument, a string, on the clipboard.
nil: annotations cannot be copied.")

(defun ddskk-engine--annotation-key (event)
  "Do what EVENT means for annotations in the current buffer.
Return non-nil if it means something."
  (cond
   ((null event) nil)
   (ddskk-engine--list nil)
   ;; DDSKK のキー（既定は C-w）のほか、Windows の C-c でもコピーする。
   ((and ddskk-engine-copy-function
         (or (equal (vector event) (vconcat skk-annotation-copy-key))
             (and (eq event ?\C-c)
                  (not (ddskk-bridge-keys-command ddskk-bridge-henkan-map event)))))
    (when-let* ((text (car (ddskk-engine--annotation))))
      (condition-case err
          (progn
            (funcall ddskk-engine-copy-function text)
            (ddskk-engine--set-message
             (if skk-japanese-message-and-error
                 "現在の注釈をコピーしました"
               "Copying the current note...done")))
        (error (ddskk-engine--set-message (error-message-string err))))
      t))))

(defvar ddskk-engine-clipboard-function
  (lambda ()
    (if (fboundp 'w32-get-clipboard-data)
        (w32-get-clipboard-data)
      (ignore-errors (gui-get-selection 'CLIPBOARD 'UTF8_STRING))))
  "Function returning the clipboard text, or nil.")

(defun ddskk-engine--paste ()
  "Insert the first line of the clipboard text into the minibuffer."
  (let ((text (funcall ddskk-engine-clipboard-function)))
    (when (stringp text)
      (let ((line (car (split-string (substring-no-properties text) "[\r\n]"))))
        (ddskk-engine--send (cons 'call (lambda () (insert line))))))))

(defun ddskk-engine--minibuffer-key-p (event)
  "Return non-nil if EVENT is for the minibuffer, the current buffer.
Other keys (Ctrl keys DDSKK does not use...) do nothing."
  (and event
       (or (ddskk-engine--wants-key-p event)
           (memq event '(?\r ?\C-g ?\d ?\t ?\s))
           (ddskk-engine--motion event)
           (and (characterp event) (<= 32 event 126)))))

(defun ddskk-engine--skk-command-p (command)
  "Return non-nil if COMMAND belongs to DDSKK or the IME settings."
  (and (symbolp command)
       (string-match-p "\\`\\(?:skk-\\|ddskk-\\)" (symbol-name command))))

(defun ddskk-engine--local-command-p (event)
  "Return non-nil if EVENT has a command outside the global keymap.
That is a command of DDSKK's or the IME's keymaps, or one the user put
there, rather than one of Emacs's own for editing (C-n, <f1>...)."
  (commandp (seq-some (lambda (map)
                        (and (not (eq map (current-global-map)))
                             (let ((binding (lookup-key map (vector event))))
                               (and (not (numberp binding)) binding))))
                      (current-active-maps))))

(defun ddskk-engine--wants-key-p (event)
  "Return non-nil if DDSKK should process EVENT in the current state.
Also select the IME's keymap for that state, for running EVENT."
  (let* ((idle (ddskk-engine--idle-p))
         (latin (eq (ddskk-engine--current-mode) 'latin)))
    (ddskk-bridge-keys-select (cond ((not idle) 'henkan) (latin 'latin) (t 'japanese)))
    (let ((command (key-binding (vector event) t)))
      (cond
       ((not idle)
        (or (ddskk-engine--skk-command-p command)
            (memq command ddskk-engine-composing-commands)
            (ddskk-engine--local-command-p event)))
       (latin (ddskk-bridge-keys-command ddskk-bridge-latin-mode-map event))
       ;; 未確定がなければ、印字可能文字と、IME の keymap のキーだけ。DEL・TAB も
       ;; DDSKK のコマンドに束縛されているが、アプリに渡す（crates/routing と
       ;; 同じ規則）。
       (t (or (ddskk-bridge-keys-command ddskk-bridge-j-mode-map event)
              (and (characterp event) (<= 32 event 126)
                   (ddskk-engine--skk-command-p command))))))))

(defun ddskk-engine--backtab-event ()
  "Return the event DDSKK's keymap has for Shift+Tab.
It depends on how Emacs runs (`skk-previous-completion-backtab-key')."
  (or (seq-find (lambda (event) (commandp (lookup-key skk-j-mode-map (vector event))))
                '(backtab S-tab S-iso-lefttab))
      ?\S-\t))

(defun ddskk-engine-key (context-id event &optional after-app-key)
  "Process the Emacs input EVENT in CONTEXT-ID.
EVENT nil stands for a key Emacs has no event for (an IME key, ...).
AFTER-APP-KEY non-nil means that the application got a key since the last
EVENT, so that the cursor may be elsewhere.
Return a plist:
  :handled    non-nil if the engine consumed EVENT; nil means the
              application should receive it (after :commit)
  :commit     text to insert into the document
  :commit-cursor  where the cursor goes in :commit in UTF-16 code units
              (between the parens of `skk-auto-insert-paren'), or nil for
              the end
  :commit-replaces  (BEFORE . AFTER): how much text before and after the
              cursor (the selection) :commit replaces, in UTF-16 code
              units, or nil.  Only after `ddskk-engine-set-document'
  :preedit    uncommitted text, including ▽/▼ and romaji in progress
  :cursor     cursor position in :preedit in UTF-16 code units
  :mode       the input mode after EVENT
  :composing  non-nil if anything is uncommitted
  :message    DDSKK's message to show until the next key, or nil
  :annotation (TEXT . DELAY): the candidate's annotation, to show DELAY ms
              later until the next key, or nil
  :error      nil, or `command-error' if a command failed"
  (unless (equal ddskk-engine--focused context-id)
    (ddskk-engine-focus context-id t))
  (cl-incf ddskk-engine--key-count)
  (setq ddskk-engine--message nil
        ddskk-engine--error nil)
  (with-current-buffer (ddskk-engine--buffer context-id)
    (when after-app-key
      (ddskk-engine-forget-last-command)
      (ddskk-engine--forget-document)
      (setq ddskk-engine--before nil
            ddskk-engine--after nil))
    (let* ((composing (or ddskk-engine--waiting (not (ddskk-engine--idle-p))))
           (command (ddskk-bridge-keys-command ddskk-bridge-henkan-map event))
           (minibuffer (ddskk-engine--minibuffer)))
      (when composing
        (cond
         ((eq command 'keyboard-quit)
          ;; 何か入力中なら、取消のキー（既定では ESC）は C-g として扱う。
          (setq event ?\C-g))
         ((and (eq event ?\S-\t) (not command))
          (setq event (ddskk-engine--backtab-event)))))
      (cond
       ((with-current-buffer (or minibuffer (current-buffer))
          (ddskk-engine--annotation-key event))
        (ddskk-engine--result t ddskk-engine--no-commit))
       ((eq ddskk-engine--waiting 'event)
        ;; 候補一覧など。文字でないキーと移動のキーには意味がない。
        (when (and (characterp event) (not (ddskk-engine--motion event)))
          (ddskk-engine--feed event))
        (ddskk-engine--key-result))
       (minibuffer
        (cond
         ((eq event ?\C-v) (ddskk-engine--paste))
         ((with-current-buffer minibuffer (ddskk-engine--minibuffer-key-p event))
          ;; 画面のある Emacs と同じ読み替え。
          (ddskk-engine--feed (if (eq event 'delete) 'deletechar event))))
        (ddskk-engine--key-result))
       ((and composing (ddskk-engine--motion event) (not command))
        ;; 途中のローマ字を終えるとき、それがモードを変えるキー（l で始まる
        ;; 規則を足したときの l など）なら、▽ が確定して英数になる。
        (let ((motion (ddskk-engine--motion event)))
          (ddskk-engine--send
           (cons 'call (lambda () (ddskk-engine--composition-motion motion)))))
        (ddskk-engine--key-result))
       ((not (and event (ddskk-engine--wants-key-p event)))
        ;; 変換中に DDSKK の使わないキー（↑↓、Ctrl+Z など）は何もしない。
        ;; 変換中でなければアプリへ。
        (ddskk-engine--result composing ddskk-engine--no-commit))
       (t
        (ddskk-engine--around-key composing
                                  (lambda () (ddskk-engine--feed event)))
        (ddskk-engine--key-result))))))

(defun ddskk-engine--key-result ()
  "Return the result after DDSKK processed a key in the current buffer."
  (let ((commit (ddskk-engine--take-commit)))
    (setq ddskk-engine-mode (ddskk-engine--current-mode))
    (let ((minibuffer (ddskk-engine--minibuffer)))
      (with-current-buffer (or minibuffer (current-buffer))
        (ddskk-engine--prepare-annotation (and minibuffer t))))
    (ddskk-engine--result t commit)))

(provide 'ddskk-engine)
;;; ddskk-engine.el ends here
