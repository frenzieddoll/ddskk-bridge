;;; ddskk-bridge-keys.el --- Keys the IME takes, as keymaps  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; IME がアプリから受け取るキーを、Emacs の keymap で決める。個人設定
;; （~/.ddskk-bridge/user/init.el）で `keymap-set'・`keymap-unset' して変える:
;;
;;   (keymap-set ddskk-bridge-latin-mode-map "<henkan>" #'ddskk-bridge-hiragana-set)
;;   (keymap-set ddskk-bridge-j-mode-map "<muhenkan>" #'skk-latin-mode)
;;   (keymap-unset ddskk-bridge-latin-mode-map "C-j" t)
;;
;; 未確定がないとき、IME はここにあるキー（と日本語での印字可能文字）だけを
;; 受け取り、ほかはアプリに渡す。DDSKK の keymap から決めないのは、
;; `skk-j-mode-map' には C-x や TAB もあり、アプリから奪ってしまうため。
;; 変換中は、`ddskk-bridge-henkan-map' と DDSKK の keymap（Emacs 全体の
;; keymap 以外）にあるキーを DDSKK が処理し、ほかのキーは何もしない。
;; DDSKK の keymap や変数もそのまま効く。
;;
;; Windows の編集のキーは、`ddskk-bridge-henkan-map' で Emacs のキーに読み替える
;; （計画書の「キーの変換規則」）。割り当てる先を 1 キーのキーボードマクロにする:
;;
;;   (keymap-set ddskk-bridge-henkan-map "<left>" "C-b")
;;
;; 読み替えたキーは、▽ の読みの中・登録の欄では Emacs のキーとして動く。
;; Emacs のキー（C-b など）そのものは、DDSKK の keymap になければ何もしない。
;; Enter は <return>、Ctrl+M は RET（C-m）として届く。"RET" と書いたキーは両方。
;;
;; 割り当てと、IME に知らせる「受け取るキー」の一覧は、同じ keymap から作る
;; （`ddskk-bridge-keys-finish'）。

;;; Code:

(require 'cl-lib)

(declare-function ddskk-bridge--config-error "ddskk-bridge-init")
(declare-function skk-kakutei "skk")
(defvar skk-henkan-mode)

(defvar ddskk-bridge-latin-mode-map (make-sparse-keymap)
  "Keys the IME takes in ASCII mode.
A key bound to `ddskk-bridge-hiragana-set' also starts Emacs if it is
not running.")

(defvar ddskk-bridge-j-mode-map (make-sparse-keymap)
  "Keys the IME takes in Japanese modes while nothing is being composed.
Besides these it always takes the printable characters and SPC.")

(defvar ddskk-bridge-henkan-map (make-sparse-keymap)
  "Keys with a meaning of their own while something is being composed.
DDSKK then gets the keys of this map and of DDSKK's own keymaps (any
keymap but the global one); the other keys do nothing.  This map comes
before DDSKK's.  Bind a key to `ddskk-bridge-pass-to-ddskk' to give it
to DDSKK as Emacs would, global keymap included.")

(defun ddskk-bridge-keys-reset ()
  "Give the three keymaps their default contents."
  (pcase-dolist (`(,map . ,keys)
                 `((,ddskk-bridge-latin-mode-map
                    ("C-j" . ddskk-bridge-hiragana-set))
                   (,ddskk-bridge-j-mode-map
                    ("C-j" . ddskk-bridge-hiragana-set))
                   (,ddskk-bridge-henkan-map
                    ;; DDSKK が Emacs 全体の keymap のまま扱うキー（newline・
                    ;; keyboard-quit への advice、`skk-kakutei-key' を変えたときの
                    ;; C-j）。Ctrl+M（RET）は受け取らない。
                    ("<return>" . ddskk-bridge-pass-to-ddskk)
                    ("C-g" . ddskk-bridge-pass-to-ddskk)
                    ("C-j" . ddskk-bridge-pass-to-ddskk)
                    ;; Windows の編集のキーを Emacs のキーに読み替える。
                    ("<escape>" . "C-g")
                    ("<left>" . "C-b")
                    ("<right>" . "C-f")
                    ("<home>" . "C-a")
                    ("<end>" . "C-e")
                    ("<delete>" . "C-d")
                    ("C-z" . "C-/")
                    ("C-<left>" . "M-b")
                    ("C-<right>" . "M-f")
                    ("C-<backspace>" . "M-DEL")
                    ("C-<delete>" . "M-d")
                    ("C-v" . "C-y")
                    ;; ▼ では確定してアプリへ（本家は確定して next-line）。
                    ("<up>" . ddskk-bridge-kakutei-and-pass)
                    ("<down>" . ddskk-bridge-kakutei-and-pass))))
    (setcdr map nil)
    (pcase-dolist (`(,key . ,command) keys)
      (keymap-set map key command))))

(ddskk-bridge-keys-reset)

;;;; Selecting the keymap
;;
;; DDSKK の keymap より前に効くよう、`emulation-mode-map-alists' に置く。

(defvar-local ddskk-bridge--latin-keys nil "Non-nil: use the ASCII keymap.")
(defvar-local ddskk-bridge--j-keys nil "Non-nil: use the Japanese keymap.")
(defvar-local ddskk-bridge--henkan-keys nil "Non-nil: use the composing keymap.")

(defvar ddskk-bridge--keymap-alist nil
  "The element of `emulation-mode-map-alists' for the three keymaps.")

(add-to-list 'emulation-mode-map-alists 'ddskk-bridge--keymap-alist)

(defun ddskk-bridge-keys-select (state)
  "Make the keymap of STATE active in the current buffer.
STATE is `latin', `japanese', `henkan', or nil for none."
  (setq ddskk-bridge--latin-keys (eq state 'latin)
        ddskk-bridge--j-keys (eq state 'japanese)
        ddskk-bridge--henkan-keys (eq state 'henkan)))

(defun ddskk-bridge-pass-to-ddskk ()
  "Run what the key does without the IME's keymaps.
In `ddskk-bridge-henkan-map', this gives the key to DDSKK while
composing even when only the global keymap has it."
  (interactive)
  (let* ((keys (this-command-keys-vector))
         (lookup (lambda (keys)
                   (let ((ddskk-bridge--latin-keys nil)
                         (ddskk-bridge--j-keys nil)
                         (ddskk-bridge--henkan-keys nil))
                     (key-binding keys t))))
         (command (funcall lookup keys)))
    ;; <return> などは、Emacs と同じく RET などとしても引く。
    (unless (commandp command)
      (let ((translated (lookup-key local-function-key-map keys)))
        (when (arrayp translated)
          (setq keys translated
                command (funcall lookup keys)
                last-command-event (aref keys (1- (length keys)))))))
    (when (and (commandp command) (not (eq command this-command)))
      (setq this-command command
            real-this-command command)
      (call-interactively command nil keys))))

(defun ddskk-bridge-keys-command (map event)
  "Return the command EVENT has in MAP, or nil."
  (let ((binding (and event (lookup-key map (vector event)))))
    (and (commandp binding) binding)))

(defvar ddskk-bridge--pass-key nil
  "Non-nil: the key just processed goes on to the application.
Set by `ddskk-bridge-kakutei-and-pass'; the engine reads and clears it.")

(defun ddskk-bridge-kakutei-and-pass ()
  "In ▼, commit and give the key to the application; elsewhere do nothing.
For ↑↓: DDSKK commits and moves to the next line there."
  (interactive)
  ;; コマンドループは、この後で `this-command' を `last-command' に写す。
  (setq this-command nil)
  (when (and (eq skk-henkan-mode 'active) (not (minibufferp)))
    (skk-kakutei)
    (setq ddskk-bridge--pass-key t)))

(defconst ddskk-bridge-emacs-keys
  '("C-f" "C-b" "C-a" "C-e" "C-d" ("C-h" . "DEL"))
  "The keys `ddskk-bridge-emacs-keys' makes work while composing.
A key, or (KEY . AS-KEY).")

(defun ddskk-bridge-emacs-keys ()
  "Make Emacs's motion and deletion keys work while composing.
In ▽ and the registration field, C-f C-b C-a C-e C-d move and delete as
in Emacs, and C-h deletes backward; the application then does not get
them (Ctrl+F, Ctrl+B, ... while composing).  The option of setup
\(\"Emacs のキー\") calls this in site-start.el.  Undo one with
`keymap-unset' on `ddskk-bridge-henkan-map'."
  (dolist (key ddskk-bridge-emacs-keys)
    (let ((key (if (consp key) (car key) key))
          (as (if (consp key) (cdr key) key)))
      ;; Windows のキーと同じく、読み替え（キーボードマクロ）にする: C-f
      ;; そのものは、変換中は何もしない。
      (keymap-set ddskk-bridge-henkan-map key as))))

;;;; Keys and the protocol
;;
;; プロトコルのキー（protocol/specification.org の「キー」）と Emacs の
;; イベントの対応。1つ目がキーを打ったときのイベントで、残りは個人設定で
;; 使える別名（端末・X・Windows の Emacs での呼び名）。

(defconst ddskk-bridge-keys--names
  `(("return" return ?\r) ("backspace" ?\d backspace) ("space" ?\s)
    ("tab" ?\t tab) ("escape" escape ?\e)
    ("left" left) ("right" right) ("up" up) ("down" down)
    ("home" home) ("end" end) ("pageup" prior) ("pagedown" next)
    ("insert" insert) ("delete" delete deletechar)
    ("henkan" henkan convert) ("muhenkan" muhenkan nonconvert)
    ,@(mapcar (lambda (n) (list (format "f%d" n) (intern (format "f%d" n))))
              (number-sequence 1 24)))
  "Protocol symbol, the Emacs event it becomes, and other names for it.")

(defconst ddskk-bridge-keys--modifiers
  '(("ctrl" . control) ("shift" . shift) ("alt" . meta)))

(defun ddskk-bridge-keys-event (symbol modifiers)
  "Return the Emacs event for the protocol key SYMBOL with MODIFIERS.
Return nil if there is none."
  (let ((base (cond ((cadr (assoc symbol ddskk-bridge-keys--names)))
                    ((= (length symbol) 1) (aref symbol 0))))
        (mods (delq nil (mapcar (lambda (m)
                                  (cdr (assoc m ddskk-bridge-keys--modifiers)))
                                modifiers))))
    (when base
      (if mods (event-convert-list (append mods (list base))) base))))

(defun ddskk-bridge-keys--protocol (event)
  "Return the protocol keys that become EVENT, as (SYMBOL MODIFIER...).
There are two for C-m and RET and the like, which Emacs does not tell
apart.  Return nil if the IME cannot take such a key."
  (let* ((named (lambda (base)
                  (car (cl-find-if (lambda (n) (memq base (cdr n)))
                                   ddskk-bridge-keys--names))))
         (plain (funcall named event))
         (mods (event-modifiers event))
         (base (cond ((eq event 'backtab) (setq mods '(shift)) 'tab)
                     ;; C-RET・C-TAB は C-<return>・C-<tab> のつもりで書かれる。
                     ((and (integerp event) (> event #x3fffff)
                           (memq (logand event #x3fffff) '(?\r ?\t)))
                      (when (zerop (logand event #x4000000))
                        ;; 文字そのものが C-m・C-i なので control と見なされている。
                        (setq mods (remq 'control mods)))
                      (logand event #x3fffff))
                     (t (event-basic-type event))))
         (name (or (funcall named base)
                   (and (characterp base) (<= 33 base 126) (char-to-string base))))
         keys)
    (when plain
      (push (list plain) keys))
    (when (and name mods (not (eq event ?\e))
               (null (cl-set-difference mods '(control shift)))
               ;; 文字の Shift は文字に含まれる（S-a は A、C-S-; は C-+）。
               ;; Ctrl と英字のときだけ別に届く。
               (or (> (length name) 1) (not (memq 'shift mods))
                   (and (memq 'control mods) (<= ?a base ?z))))
      (push (cons name (delq nil (list (and (memq 'control mods) "ctrl")
                                       (and (memq 'shift mods) "shift"))))
            keys))
    keys))

;;;; The keys to take

(defvar ddskk-bridge-keys-taken nil
  "The keys the IME takes, for the frontend; nil before DDSKK starts.
An alist of `latin', `japanese', `henkan' and `start' (the keys that
start Emacs), each with a list of (SYMBOL MODIFIER...).")

(defconst ddskk-bridge-keys--start-commands
  '(ddskk-bridge-hiragana-set skk-kakutei)
  "Commands that turn Japanese input on.")

(defun ddskk-bridge-keys--problem (state event binding)
  "Say why the IME cannot take EVENT with BINDING in STATE, or return nil."
  (cond
   ((consp event) "文字の範囲は指定できません")
   ((and (eq event ?\e) (keymapp binding)) "Alt との組み合わせは使えません")
   ((keymapp binding) "2 打鍵以上のキーは使えません")
   ((and (eq state 'latin)
         (or (memq event '(?\r ?\t ?\d return tab backspace))
             (and (characterp event) (<= 32 event 126))))
    "ASCII 入力で打てなくなるので使えません")
   ((and (not (characterp event)) (null (ddskk-bridge-keys--protocol event)))
    "IME が受け取れないキーです")
   ((and (arrayp binding) (/= (length binding) 1))
    "読み替える先（キーボードマクロ）は 1 キーにしてください")
   ((and (arrayp binding) (not (eq state 'henkan)))
    "キーの読み替えは ddskk-bridge-henkan-map だけで使えます")
   ((not (commandp binding))
    (format "%S は命令ではありません（関数なら (interactive) が要ります）" binding))))

(defun ddskk-bridge-keys--collect (state map)
  "Return the protocol keys bound in MAP, the keymap of STATE.
Report and drop the keys the IME cannot take."
  (let (bindings keys)
    ;; 親 keymap（set-keymap-parent）のキーも含める。
    (map-keymap (lambda (event binding)
                  (when binding (push (cons event binding) bindings)))
                map)
    (pcase-dolist (`(,event . ,binding) (nreverse bindings))
      (if-let* ((problem (ddskk-bridge-keys--problem state event binding)))
          (progn
            (ddskk-bridge--config-error
             "キー %s: %s。"
             (cond ((consp event) (format "%c..%c" (car event) (cdr event)))
                   ((and (eq event ?\e) (keymapp binding)) "M-…")
                   (t (key-description (vector event))))
             problem)
            (unless (consp event)
              (define-key map (vector event) nil)))
        (dolist (key (ddskk-bridge-keys--protocol event))
          ;; 別名（<return> など）で書かれたキーを、打ったときのイベントでも引けるようにする。
          (let ((typed (ddskk-bridge-keys-event (car key) (cdr key))))
            (unless (or (equal typed event) (lookup-key map (vector typed)))
              (define-key map (vector typed) binding)))
          (cl-pushnew key keys :test #'equal))))
    ;; 設定の順によらず、同じ設定なら同じ一覧にする。
    (sort keys (lambda (a b) (string< (string-join a " ") (string-join b " "))))))

(defun ddskk-bridge-keys-finish ()
  "Put the keymaps into effect, after the personal settings were read."
  (dolist (symbol '(ddskk-bridge-latin-mode-map ddskk-bridge-j-mode-map
                                                ddskk-bridge-henkan-map))
    (unless (keymapp (symbol-value symbol))
      (ddskk-bridge--config-error "%s が keymap ではありません。空として扱います。" symbol)
      (set symbol (make-sparse-keymap))))
  (let* ((latin (ddskk-bridge-keys--collect 'latin ddskk-bridge-latin-mode-map))
         (startp (lambda (key)
                   (memq (ddskk-bridge-keys-command
                          ddskk-bridge-latin-mode-map
                          (ddskk-bridge-keys-event (car key) (cdr key)))
                         ddskk-bridge-keys--start-commands)))
         (start (cl-remove-if-not startp latin)))
    (unless start
      ;; このままでは日本語入力に入れない。
      (ddskk-bridge--config-error
       "ddskk-bridge-latin-mode-map に日本語入力へ移るキー（ddskk-bridge-hiragana-set）がありません。C-j を使います。")
      (keymap-set ddskk-bridge-latin-mode-map "C-j" #'ddskk-bridge-hiragana-set)
      (setq start '(("j" "ctrl")))
      (cl-pushnew '("j" "ctrl") latin :test #'equal))
    (setq ddskk-bridge-keys-taken
          `((start . ,start)
            (latin . ,latin)
            (japanese . ,(ddskk-bridge-keys--collect 'japanese ddskk-bridge-j-mode-map))
            (henkan . ,(ddskk-bridge-keys--collect 'henkan ddskk-bridge-henkan-map)))))
  (setq ddskk-bridge--keymap-alist
        `((ddskk-bridge--latin-keys . ,ddskk-bridge-latin-mode-map)
          (ddskk-bridge--j-keys . ,ddskk-bridge-j-mode-map)
          (ddskk-bridge--henkan-keys . ,ddskk-bridge-henkan-map))))

(provide 'ddskk-bridge-keys)
;;; ddskk-bridge-keys.el ends here
