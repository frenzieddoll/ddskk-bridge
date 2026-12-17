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
;; DDSKK の advice（newline / keyboard-quit 等）と ddskk-bridge-init.el の
;; advice がそのまま効く。
;;
;; バッファの中身は「確定済み + 未確定（▽/▼ 以降）」で、ローマ字の途中は
;; `skk-prefix'（オーバーレイ表示）にある。各キーの処理後に確定済み部分を
;; 取り出してバッファから削除する。
;;
;; DDSKK がキーを待つ対話のうち、候補一覧（`read-event'）、辞書登録
;; （ミニバッファ）、確認（`yes-or-no-p'）は、待つ部分をエンジンが引き継ぐ。
;; ほかの対話に入ったら取消し、`interaction-unsupported' を返す。
;;
;; 入力モードは全体で 1 つ（`ddskk-engine-mode'）。フォーカスを得た
;; コンテキストに適用し、フォーカスを失ったコンテキストの未確定は取消す。

;;; Code:

(require 'skk)
(require 'cl-lib)
(require 'seq)
(require 'ddskk-bridge-keys)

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

(defvar ddskk-engine--running nil
  "Non-nil while a key is being executed by the engine.")

(define-error 'ddskk-engine-interaction
              "DDSKK requested interactive input")

(define-error 'ddskk-engine-list
              "DDSKK started its candidate list")

(define-error 'ddskk-engine-register
              "DDSKK started a dictionary registration")

;;;; Candidate list, registration and question levels: what is going on
;;
;; 使い方は、それぞれの節（Candidate list、Dictionary registration）にある。

(defvar-local ddskk-engine--list nil
  "The candidate list being shown: (BASE . PAGE), or nil.
BASE is the index in `skk-henkan-list' of the first listed candidate.")

(defvar ddskk-engine--registrations nil
  "Registration and question levels, innermost first.
Each is a plist: :buffer where the answer is typed, :requester the
buffer whose command asked for it, and either :key, the reading being
registered (with :forced if candidates were left), or :question, the
prompt of DDSKK's `yes-or-no-p' with :event, the key whose command
asked it.")

(defvar ddskk-engine--in-registration nil
  "Non-nil while DDSKK's `skk-henkan-in-minibuff' runs.")

(defvar ddskk-engine--registered-word nil
  "The word to return from DDSKK's registration minibuffer, or nil.")

(defvar ddskk-engine--registration-counter 0
  "Number of the last registration or question buffer.")

(defvar ddskk-engine--answer nil
  "`yes' or `no': the answer to give DDSKK's `yes-or-no-p', or nil.")

(defvar ddskk-engine--key-event nil
  "The key being executed by the engine, or nil.")

(defmacro ddskk-engine--in-buffer (buffer &rest body)
  "Run BODY in BUFFER shown in the selected window.
`execute-kbd-macro' runs commands in the selected window's buffer."
  (declare (indent 1))
  (let ((buf (make-symbol "buf")))
    `(let ((,buf ,buffer))
       (unless (eq (window-buffer (selected-window)) ,buf)
         (set-window-buffer (selected-window) ,buf))
       (with-current-buffer ,buf
         ,@body))))

;;;; Running a key
;;
;; `execute-kbd-macro' は呼ぶたびに新しいコマンドループを始めるので、直前の
;; コマンド（`last-command'）が伝わらない。DDSKK は補完を続けるか（TAB・. ・,）を
;; これで決めるので、前のキーのコマンドをバッファごとに覚えておき、渡す。
;; 未確定がないときは渡さない: DDSKK は確定の直後のキーで確定した文字を
;; 書き換えることがある（`skk-undo-kakutei'）が、その文字はもうバッファにない。

(defvar-local ddskk-engine--last-command nil
  "The command the last key ran in this buffer, or nil.")

(defvar ddskk-engine--pending-last-command nil
  "The value to give `last-command' before the next command.")

(defun ddskk-engine--set-last-command ()
  "Give `last-command' its value of the key before, once."
  (when ddskk-engine--pending-last-command
    (setq last-command ddskk-engine--pending-last-command
          ddskk-engine--pending-last-command nil)))

(defun ddskk-engine--execute (event)
  "Run the command of EVENT in the current buffer, as the next key typed."
  (let ((buffer (current-buffer))
        (ddskk-engine--pending-last-command
         (and (not (ddskk-engine--idle-p)) ddskk-engine--last-command)))
    ;; 途中で抜けたとき（候補一覧・辞書登録に入るなど）は引き継がない。
    (setq ddskk-engine--last-command nil)
    (add-hook 'pre-command-hook #'ddskk-engine--set-last-command -100 t)
    (execute-kbd-macro (vector event))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (setq ddskk-engine--last-command last-command)))))

;;;; Messages
;;
;; DDSKK の案内とエラーはエコーエリアに出る。1 キーの間に最後に出たものを、
;; 文を変えずに結果に入れ、IME の画面に出す。キーへの返事ではないもの（辞書の
;; 読み込みの経過、Emacs の警告）は除く。

(defvar ddskk-engine--message nil
  "The last message of the key being run, or nil.")

(defvar ddskk-engine--catch-messages nil
  "Non-nil while messages are meant for the user of the IME.")

(defun ddskk-engine--one-line (text)
  "Return TEXT as one line of a limited length, or nil if it is empty."
  (unless (string-empty-p text)
    (truncate-string-to-width
     (replace-regexp-in-string "[\n\t ]+" " " (substring-no-properties text))
     200 nil nil "…")))

(defun ddskk-engine--set-message (text)
  "Make TEXT the message of the key being run; nil or \"\" clears it."
  (setq ddskk-engine--message
        (and text (ddskk-engine--one-line text))))

(defun ddskk-engine--catch-message (text)
  "Note TEXT, the value of `message', and return it."
  (when ddskk-engine--catch-messages
    (ddskk-engine--set-message text))
  text)

(advice-add 'message :filter-return #'ddskk-engine--catch-message)

(defun ddskk-engine--without-messages (orig &rest args)
  "Call ORIG with ARGS, ignoring its messages."
  (let ((ddskk-engine--catch-messages nil))
    (apply orig args)))

(dolist (f '(skk-get-jisyo-buffer display-warning))
  (advice-add f :around #'ddskk-engine--without-messages))

(defun ddskk-engine--unavailable-message ()
  "Return the message for a command that needs a minibuffer.
DDSKK has none for it.  In the language DDSKK uses."
  (if skk-japanese-message-and-error
      "この操作は IME では使えません"
    "Not available in the IME"))

(defun ddskk-engine--not-while-running (orig &rest args)
  "Do nothing inside the engine; call ORIG with ARGS otherwise."
  (unless ddskk-engine--running
    (apply orig args)))

;; `skk-verbose' の案内は、キー入力を待ってから出る。1 キーずつ返すエンジン
;; では、キーのたびに IME が止まってしまう。
(advice-add 'skk-henkan-on-message :around #'ddskk-engine--not-while-running)

;;;; Annotations
;;
;; DDSKK の skk-annotation.el は、キー入力を待ちながら注釈を表示する。1 キー
;; ずつ返すエンジンでは使えない（対話とみなされ、変換が取消される）ので、
;; 読み込まずに、同じ変数に従って注釈を結果に入れる。表示までの時間を待つのは
;; IME の側。読み込まないのは、同梱の Emacs にない compile.el が要るためでもある。

(defvar-local ddskk-engine--pair nil
  "The last candidate put in the buffer: (WORD . NOTE).")

(defvar-local ddskk-engine--annotation-start nil
  "When the wait for the annotation began, or nil after it was over.
DDSKK waits `skk-annotation-delay' until a candidate stays that long,
and no more for the next candidates of the same conversion.")

(defun ddskk-engine--note-candidate (pair)
  "Remember PAIR, the value of `skk-insert-new-word', and return it."
  (when ddskk-engine--running
    (setq ddskk-engine--pair pair))
  pair)

(advice-add 'skk-insert-new-word :filter-return #'ddskk-engine--note-candidate)

(defun ddskk-engine--show-annotation-p (where)
  "Return non-nil to show annotations in WHERE.
WHERE is `list', `minibuf' (a registration) or nil (elsewhere).  See
`skk-show-annotation'."
  (and skk-show-annotation
       (not (and (eq (car-safe skk-show-annotation) 'not)
                 (memq where (cdr skk-show-annotation))))))

(defun ddskk-engine--note-text (note)
  "Return NOTE of a candidate as text: without its `*', and evaluated."
  (condition-case nil
      (let ((ddskk-engine--running t))
        (substring-no-properties
         (skk-eval-string (if (string-prefix-p "*" note) (substring note 1) note))))
    ((error quit) note)))

(defun ddskk-engine--annotation-text (registration)
  "Return the annotation of the candidate in the current buffer, or nil.
REGISTRATION is non-nil if the buffer is that of a registration."
  (when-let* (((eq skk-henkan-mode 'active))
              ((not ddskk-engine--list))
              (note (cdr-safe ddskk-engine--pair))
              ((stringp note))
              ((ddskk-engine--show-annotation-p (and registration 'minibuf)))
              ((or (not skk-annotation-function)
                   (ignore-errors (funcall skk-annotation-function note)))))
    (ddskk-engine--one-line (ddskk-engine--note-text note))))

(defun ddskk-engine--annotation (registration)
  "Return (TEXT . DELAY) for the candidate in the current buffer, or nil.
DELAY is in milliseconds.  REGISTRATION is as in
`ddskk-engine--annotation-text'."
  (when (and skk-show-annotation (eq skk-henkan-mode 'active))
    (let ((now (float-time)))
      (cond
       (skk-annotation-first-candidate
        (setq skk-annotation-first-candidate nil
              ddskk-engine--annotation-start now))
       ((and ddskk-engine--annotation-start
             (< (- now ddskk-engine--annotation-start) skk-annotation-delay))
        (setq ddskk-engine--annotation-start now))
       (t (setq ddskk-engine--annotation-start nil))))
    (when-let* ((text (ddskk-engine--annotation-text registration)))
      (cons text (if ddskk-engine--annotation-start
                     (max 0 (round (* 1000 skk-annotation-delay)))
                   0)))))

;; 既定が nil なのは、常駐 Emacs の `w32-set-clipboard-data' がエラーなしで戻るのに、
;; 貼り付けられなかったため（計画書の課題）。できないのに「コピーした」と出さない。
(defvar ddskk-engine-copy-function nil
  "Function putting its argument, a string, on the clipboard.
nil: annotations cannot be copied.")

(defun ddskk-engine--annotation-key (event registration)
  "Do what EVENT means for annotations in the current buffer.
Return non-nil if it means something.  REGISTRATION is as in
`ddskk-engine--annotation-text'."
  (cond
   ((null event) nil)
   (ddskk-engine--list
    ;; 一覧での表示の切り替え（`skk-annotation-toggle-display-p' と同じ）。
    (when (and (eq event skk-annotation-toggle-display-char) skk-show-annotation)
      (setq skk-show-annotation
            (pcase skk-show-annotation
              (`(not . ,places)
               (if (memq 'list places)
                   (if (cdr places) '(not minibuf) t)
                 '(not list minibuf)))
              (_ '(not list))))
      t))
   ;; DDSKK のキー（既定は C-w）のほか、Windows の C-c でもコピーする。
   ((and ddskk-engine-copy-function
         (or (equal (vector event) (vconcat skk-annotation-copy-key))
             (and (eq event ?\C-c)
                  (not (ddskk-bridge-keys-command ddskk-bridge-henkan-map event)))))
    (when-let* ((text (ddskk-engine--annotation-text registration)))
      (condition-case err
          (progn
            (funcall ddskk-engine-copy-function text)
            (ddskk-engine--set-message
             (if skk-japanese-message-and-error
                 "現在の注釈をコピーしました"
               "Copying the current note...done")))
        (error (ddskk-engine--set-message (error-message-string err))))
      t))))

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
DDSKK's dictionary registration starts a registration level instead
(see `ddskk-engine--push-registration').  Call ORIG with ARGS outside
the engine."
  (cond
   ((not ddskk-engine--running) (apply orig args))
   ((not ddskk-engine--in-registration)
    (signal 'ddskk-engine-interaction (list orig)))
   (ddskk-engine--registered-word
    ;; 登録が終わり、DDSKK の続きを動かしている。
    (prog1 ddskk-engine--registered-word
      (setq ddskk-engine--registered-word nil)))
   (t
    (ddskk-engine--push-registration (car args) (cadr args))
    (signal 'ddskk-engine-register nil))))

(defvar ddskk-engine--registration-help nil
  "DDSKK's help for the registration about to start, or nil.")

(defun ddskk-engine--mark-registration (orig &rest args)
  "Call ORIG with ARGS, marking its minibuffer as dictionary registration."
  (let ((ddskk-engine--in-registration t)
        (ddskk-engine--registration-help nil))
    (apply orig args)))

(advice-add 'skk-henkan-in-minibuff :around #'ddskk-engine--mark-registration)

(defun ddskk-engine--note-num-type-info (orig &rest args)
  "Keep the help on number types that ORIG shows in a window.
It is shown with the registration.  Call ORIG with ARGS."
  (if (not ddskk-engine--running)
      (apply orig args)
    (let ((name " *数値変換タイプ*"))
      (when (get-buffer name)
        (kill-buffer name))
      (save-window-excursion
        (save-current-buffer (apply orig args)))
      (when-let* ((buf (get-buffer name)))
        (setq ddskk-engine--registration-help
              (with-current-buffer buf (buffer-string)))
        (kill-buffer buf)))))

(advice-add 'skk-show-num-type-info :around #'ddskk-engine--note-num-type-info)

(dolist (f '(read-event read-char read-char-exclusive read-key))
  (advice-add f :around #'ddskk-engine--guard-read))
;; C で実装された関数は互いに直接呼び合い、`read-from-minibuffer' の
;; advice を通らないので、それぞれに付ける。
(dolist (f '(read-from-minibuffer read-string completing-read
             read-no-blanks-input))
  (advice-add f :around #'ddskk-engine--guard-minibuffer))

(defvar ddskk-engine--finishing nil
  "The registration level being finished, with the word as :word, or nil.")

(defun ddskk-engine--guard-yes-or-no (orig &rest args)
  "Ask DDSKK's `yes-or-no-p' question in a question level inside the engine.
Call ORIG with ARGS outside the engine."
  (cond
   ((not ddskk-engine--running) (apply orig args))
   (ddskk-engine--answer
    ;; 答えが出て、DDSKK のコマンドをもう一度動かしている。
    (prog1 (eq ddskk-engine--answer 'yes)
      (setq ddskk-engine--answer nil)))
   ((not ddskk-engine--key-event)
    (signal 'ddskk-engine-interaction (list orig)))
   (t
    (ddskk-engine--push-question (car args) ddskk-engine--key-event)
    (signal 'ddskk-engine-register nil))))

(advice-add 'yes-or-no-p :around #'ddskk-engine--guard-yes-or-no)

(defun ddskk-engine--guard-y-or-n (orig &rest args)
  "Ask DDSKK's `y-or-n-p' question in a question level inside the engine.
DDSKK asks when a registration ends (`skk-check-okurigana-on-touroku').
Call ORIG with ARGS outside the engine."
  (cond
   ((not ddskk-engine--running) (apply orig args))
   (ddskk-engine--answer
    (prog1 (eq ddskk-engine--answer 'yes)
      (setq ddskk-engine--answer nil)))
   ((not (or ddskk-engine--finishing ddskk-engine--key-event))
    (signal 'ddskk-engine-interaction (list orig)))
   (t
    (ddskk-engine--push-question (car args) ddskk-engine--key-event
                                 ddskk-engine--finishing t)
    (signal 'ddskk-engine-register nil))))

(advice-add 'y-or-n-p :around #'ddskk-engine--guard-y-or-n)

;;;; Two keys pressed together (`skk-sticky-key' as a list)
;;
;; DDSKK は 1 つ目のキーの後、`skk-sticky-double-interval' 秒だけ次のキーを
;; 待つ。IME では、待つ間アプリが止まり、次のキーはその後で届く。代わりに、
;; 1 つ目のキーをすぐ処理し、時間内に 2 つ目が来たら 1 つ目を取り消す。

(defvar ddskk-engine--key-count 0
  "Number of the keys processed so far.")

(defvar-local ddskk-engine--chord nil
  "The first key of a possible chord: (CHAR COUNT TIME UNDO), or nil.
UNDO is a function that takes back what CHAR did.")

(defun ddskk-engine--chord-undo (mode prefix point)
  "Return a function to undo the key just processed, or nil if impossible.
MODE, PREFIX and POINT are `skk-henkan-mode', the pending romaji and the
point before it."
  (cond
   ((equal (ddskk-engine--prefix) (char-to-string last-command-event))
    (lambda () (skk-erase-prefix 'clean)))
   ((and (eq mode 'on) (eq skk-henkan-mode 'on) (string-empty-p prefix)
         (string-empty-p (ddskk-engine--prefix))
         (< point (point)))
    (let ((end (point)))
      (lambda () (delete-region point end))))))

(defun ddskk-engine--insert (orig &rest args)
  "Detect the chord of `skk-sticky-key' without waiting.
Call ORIG, `skk-insert' with DDSKK's own detection, with ARGS."
  (if (not (and ddskk-engine--running (consp skk-sticky-key)))
      (apply orig args)
    (pcase-let ((`(,char ,count ,time ,undo) ddskk-engine--chord)
                (key (memq last-command-event skk-sticky-key)))
      (setq ddskk-engine--chord nil)
      (if (and key char
               (not (eq last-command-event char))
               (= ddskk-engine--key-count (1+ count))
               (< (- (float-time) time) skk-sticky-double-interval))
          (progn
            (funcall undo)
            (skk-sticky-set-henkan-point))
        (let ((mode skk-henkan-mode)
              (prefix (ddskk-engine--prefix))
              (point (point)))
          (let ((skk-sticky-key nil))
            (apply orig args))
          (when-let* ((key)
                      (undo (ddskk-engine--chord-undo mode prefix point)))
            (setq ddskk-engine--chord
                  (list last-command-event ddskk-engine--key-count
                        (float-time) undo))))))))

;; DDSKK の advice（待つ方）の外側に付ける。
(with-eval-after-load 'skk-sticky
  (advice-add 'skk-insert :around #'ddskk-engine--insert))

;;;; Candidate list
;;
;; DDSKK はある回数の SPC の後、候補一覧を出して `read-event' で選択キーを
;; 待つ。エンジンは 1 キーずつ返すので、その待ちの部分をここで引き継ぐ。
;; 一覧の間はバッファに ▼ だけが残り（DDSKK と同じ）、キーは
;; `ddskk-engine--list-key' が処理する。

(defvar-local ddskk-engine--list-shown nil
  "Non-nil if the last result of this session showed a candidate list.")

(defun ddskk-engine--start-list (orig &rest args)
  "Start the candidate list without waiting for a key inside the engine.
Call ORIG with ARGS otherwise."
  (if (not ddskk-engine--running)
      (apply orig args)
    (when skk-use-face
      (skk-henkan-face-off))
    (delete-region skk-henkan-start-point skk-henkan-end-point)
    (setq ddskk-engine--list (cons (1- skk-show-candidates-nth-henkan-char)
                                   ;; 空の登録の後は、最後に見せたページから。
                                   (or (car-safe skk-exit-show-candidates) 0)))
    (setq skk-exit-show-candidates nil)
    ;; `skk-henkan' から抜ける。候補はまだ挿入しない。
    (signal 'ddskk-engine-list nil)))

(advice-add 'skk-henkan-show-candidates :around #'ddskk-engine--start-list)

(defun ddskk-engine--list-keys ()
  "Return the selection keys of one page."
  (seq-take skk-henkan-show-candidates-keys
            skk-henkan-number-to-display-candidates))

(defun ddskk-engine--list-start (page)
  "Return the index in `skk-henkan-list' of the first candidate of PAGE."
  (+ (car ddskk-engine--list) (* page (length (ddskk-engine--list-keys)))))

(defun ddskk-engine--list-fill (count)
  "Search until `skk-henkan-list' has COUNT candidates or nothing is left."
  (while (and skk-current-search-prog-list
              (null (nthcdr (1- count) skk-henkan-list)))
    (let ((cands (skk-search)))
      (when cands
        (setq skk-henkan-list (skk-nunion skk-henkan-list cands))
        (skk-henkan-list-filter)))
    (ddskk-engine--list-drop-empty))
  (ddskk-engine--list-drop-empty))

(defun ddskk-engine--list-drop-empty ()
  "Drop the listed candidates whose number conversion gave nothing.
Such as #9 (shogi) for a number without two digits.  DDSKK ends the page
there, so that the candidates after it cannot be selected."
  (setq skk-henkan-list
        (nconc (seq-take skk-henkan-list (car ddskk-engine--list))
               (seq-remove (lambda (c) (null (if (consp c) (cdr c) c)))
                           (nthcdr (car ddskk-engine--list) skk-henkan-list)))))

(defun ddskk-engine--list-page (page)
  "Return the candidates of PAGE, searching further if needed."
  (let ((start (ddskk-engine--list-start page))
        (size (length (ddskk-engine--list-keys))))
    ;; 1 つ先まで探して、次のページがあるか分かるようにする。
    (ddskk-engine--list-fill (+ start size 1))
    (seq-take (nthcdr start skk-henkan-list) size)))

(defun ddskk-engine--list-more-p (page)
  "Return non-nil if there may be candidates after PAGE."
  (or skk-current-search-prog-list
      (nthcdr (+ (ddskk-engine--list-start page)
                 (length (ddskk-engine--list-keys)))
              skk-henkan-list)))

(defun ddskk-engine--decorated (word)
  "Return (TEXT SEPARATOR NOTE) of WORD, a candidate for the list.
As `skk-treat-candidate-appearance-function' wants it, if set.
SEPARATOR and NOTE are nil without an annotation."
  (let ((split (lambda (text)
                 (let ((pair (skk-treat-strip-note-from-word text)))
                   (list (car pair) (and (cdr pair) ";") (cdr pair))))))
    (or (when (skk-check-treat-candidate-appearance-function)
          (condition-case nil
              ;; 返り値は「候補（注釈つきでもよい）」、(候補 . 注釈)、
              ;; (候補 . (セパレータ . 注釈))。
              (pcase (save-match-data
                       (skk-treat-candidate-appearance (copy-sequence word) 'list))
                (`(,text ,separator . ,note) (list text separator note))
                (`(,text . ,(and (pred stringp) note))
                 (list text ";" (string-remove-prefix ";" note)))
                (`(,text) (list text nil nil))
                (text (funcall split text)))
            (error nil)))
        (funcall split word))))

(defun ddskk-engine--candidate-text (candidate)
  "Return CANDIDATE from `skk-henkan-list' as shown in the list.
A Lisp candidate such as (skk-current-date) is shown evaluated, as
DDSKK's own list does; if evaluating fails, it is shown as written.
Its annotation follows (\"巻;まき\"), or only the separator, as
`skk-show-annotation' says."
  (pcase-let ((`(,text ,separator ,note)
               (ddskk-engine--decorated
                (if (consp candidate) (cdr candidate) candidate))))
    (concat (condition-case nil
                (substring-no-properties (skk-eval-string text))
              (error text))
            (and skk-show-annotation separator
                 (substring-no-properties separator))
            (and note
                 (ddskk-engine--show-annotation-p 'list)
                 (ddskk-engine--one-line (ddskk-engine--note-text note))))))

(defun ddskk-engine--list-info ()
  "Return the candidate list as a plist for the result, or nil."
  (when ddskk-engine--list
    (let* ((page (cdr ddskk-engine--list))
           (items (ddskk-engine--list-page page)))
      (list :keys (mapcar (lambda (c) (upcase (char-to-string c)))
                          (seq-take (ddskk-engine--list-keys) (length items)))
            :items (mapcar #'ddskk-engine--candidate-text items)
            :rest (max 0 (- (length skk-henkan-list)
                            (ddskk-engine--list-start page)
                            (length items)))
            :more (and skk-current-search-prog-list t)))))

(defvar ddskk-engine--registration-forced nil
  "Non-nil while a key asks for a registration though candidates are left.")

(defvar ddskk-engine--force-registration nil
  "Non-nil to have `skk-henkan' register a word though candidates are left.")

(defun ddskk-engine--no-candidate (orig &rest args)
  "Return nil once for a forced registration, or call ORIG with ARGS.
`skk-henkan' enters the dictionary registration when there is no
candidate.  Only once: after an empty registration it shows the list
again."
  (if ddskk-engine--force-registration
      (setq ddskk-engine--force-registration nil)
    (apply orig args)))

(advice-add 'skk-henkan-1 :around #'ddskk-engine--no-candidate)

(defun ddskk-engine--leave-list (count)
  "Leave the candidate list as DDSKK does, with `skk-henkan-count' COUNT.
DDSKK then runs `skk-previous-candidate': COUNT 0 goes back to ▽, the
first listed index goes back to the last candidate shown inline."
  (setq ddskk-engine--list nil)
  (setq skk-henkan-count count)
  (execute-kbd-macro
   (vector (aref (car (where-is-internal 'skk-previous-candidate skk-j-mode-map)) 0))))

(defun ddskk-engine--ignored-in-list-p (event)
  "Return non-nil if EVENT means nothing to the candidate list.
That is a key without an event or a character, or one for moving."
  (or (not (characterp event)) (ddskk-engine--motion event)))

(defun ddskk-engine--list-key (event)
  "Handle EVENT while the candidate list is shown.
Return nil, or an error kind for the result."
  (let* ((page (cdr ddskk-engine--list))
         (items (ddskk-engine--list-page page))
         (char (event-to-character event))
         (key (skk-event-key event))
         (num (and char
                   (cl-position (downcase char)
                                (seq-take (ddskk-engine--list-keys) (length items))
                                :key #'downcase))))
    (cond
     (num
      (setq skk-henkan-count (+ (ddskk-engine--list-start page) num))
      (setq ddskk-engine--list nil)
      ;; DDSKK と同じく、`skk-kakutei-flag' を立てて挿入すると確定する。
      (setq skk-kakutei-flag t)
      (skk-insert-new-word (skk-get-current-candidate))
      nil)
     ((eq char skk-start-henkan-char)
      (if (ddskk-engine--list-more-p page)
          (setcdr ddskk-engine--list (1+ page))
        ;; 候補が尽きると DDSKK は辞書登録に入る。DDSKK と同じ状態にして
        ;; `skk-henkan' を呼ぶ（次の候補がないので登録になる）。
        (let ((start (ddskk-engine--list-start page)))
          (setq ddskk-engine--list nil)
          (setq skk-exit-show-candidates (cons page start))
          (setq skk-henkan-count (+ start (length items)))
          (skk-henkan)))
      nil)
     ((eq char skk-force-registration-mode-char)
      ;; 候補が残っていても辞書登録に入る。DDSKK は skk-henkan-count を START に
      ;; するので、登録した語の代わりに START の候補を個人辞書に覚える（登録した
      ;; 語が残らない）。候補が尽きたときと同じく、最後の候補の次を指させる。
      (let ((start (ddskk-engine--list-start page)))
        (setq ddskk-engine--list nil)
        (setq skk-exit-show-candidates (cons page start))
        (setq skk-henkan-count (length skk-henkan-list))
        (let ((ddskk-engine--force-registration t)
              (ddskk-engine--registration-forced t))
          (skk-henkan)))
      nil)
     ((skk-key-binding-member key '(skk-previous-candidate
                                    skk-delete-backward-char
                                    skk-undo)
                              skk-j-mode-map)
      (if (> page 0)
          (setcdr ddskk-engine--list (1- page))
        (ddskk-engine--leave-list (car ddskk-engine--list)))
      nil)
     ((skk-key-binding-member key skk-quit-commands skk-j-mode-map)
      (ddskk-engine--leave-list 0)
      nil)
     ;; ほかのキーは DDSKK と同じく無視する。
     (t nil))))

;;;; Dictionary registration
;;
;; DDSKK は登録する語をミニバッファで読み、その後同じ関数の中で変換を続ける。
;; エンジンは 1 キーずつ返すので、ミニバッファに入る時点で DDSKK の呼び出し
;; を中断し、登録用のバッファ（登録レベル）を積む。以後のキーは一番上の
;; レベルで DDSKK の通常の入力として処理する（そこでの変換・候補一覧・
;; さらに入れ子の登録も同じ仕組み）。RET で登録を終えると、依頼元の
;; バッファで `skk-henkan' をもう一度呼び、今度はミニバッファの代わりに
;; 登録した語を返す。空の登録の扱い、辞書の更新、確定は DDSKK 自身が行う。

(defun ddskk-engine--push-question (prompt event &optional finishing single)
  "Start a question level for DDSKK's `yes-or-no-p' PROMPT asked by EVENT.
The answer is typed as plain text (yes or no), as in Emacs; with SINGLE
it is one key, as for `y-or-n-p'.  FINISHING is the registration level
whose end asks, or nil."
  (let ((buf (generate-new-buffer
              (format " *ddskk-bridge question %d*"
                      (cl-incf ddskk-engine--registration-counter)))))
    (push (list :buffer buf :requester (current-buffer)
                :question prompt :event event
                :finishing finishing :single single)
          ddskk-engine--registrations)
    (with-current-buffer buf
      (setq buffer-undo-list t))))

(defun ddskk-engine--finish-question (answer)
  "Leave the innermost question level with ANSWER (non-nil for yes).
The asking key runs again in the requesting buffer and gets ANSWER."
  (let* ((level (pop ddskk-engine--registrations))
         (requester (plist-get level :requester))
         (event (plist-get level :event)))
    (kill-buffer (plist-get level :buffer))
    (when (buffer-live-p requester)
      (ddskk-engine--in-buffer requester
        (let ((ddskk-engine--answer (if answer 'yes 'no))
              (finishing (plist-get level :finishing)))
          (if finishing
              (ddskk-engine--continue-henkan finishing)
            (ddskk-engine--run
             (lambda ()
               (let ((ddskk-engine--key-event event))
                 (execute-kbd-macro (vector event))
                 nil)))))))))

(defun ddskk-engine--single-key-answer (level event)
  "Handle EVENT in LEVEL, a question answered with one key."
  (cond
   ((memq event '(?y ?Y ?\s)) (ddskk-engine--finish-question t))
   ((memq event '(?n ?N ?\d)) (ddskk-engine--finish-question nil))
   ((eq event ?\C-g)
    (if (plist-get level :finishing)
        ;; 登録そのものをやめる（空の登録）。
        (setf (plist-get (plist-get level :finishing) :word) ""))
    (ddskk-engine--finish-question nil))))

(defun ddskk-engine--question-key (event)
  "Handle EVENT in the innermost question level."
  (cond
   ((eq event ?\r)
    (ddskk-engine--finish-question
     (string= (string-trim (buffer-string)) "yes")))
   ((eq event ?\C-g)
    (ddskk-engine--finish-question nil))
   ((eq event ?\d)
    (unless (bobp) (delete-char -1)))
   ((ddskk-engine--motion event)
    (ddskk-engine--field-motion (ddskk-engine--motion event)))
   ((and (characterp event) (<= 32 event 126))
    (insert event)))
  nil)

(defun ddskk-engine--push-registration (prompt &optional initial)
  "Start a registration level for DDSKK's minibuffer PROMPT.
INITIAL is what the field starts with (`skk-read-from-minibuffer-function')."
  (let ((buf (generate-new-buffer
              (format " *ddskk-bridge registration %d*"
                      (cl-incf ddskk-engine--registration-counter))))
        (key (replace-regexp-in-string
              "\\`\\[*辞書登録\\]* \\|: \\'" "" prompt)))
    (push (list :buffer buf :requester (current-buffer) :key key
                :forced ddskk-engine--registration-forced
                :help ddskk-engine--registration-help)
          ddskk-engine--registrations)
    (with-current-buffer buf
      (setq buffer-undo-list t)
      (skk-mode 1)
      ;; ミニバッファと同じく、ひらがなモードで始める。
      (skk-j-mode-on)
      (when (stringp initial)
        (insert initial)))))

(defun ddskk-engine--drop-registrations ()
  "Abandon every registration level."
  (dolist (level ddskk-engine--registrations)
    (let ((buf (plist-get level :buffer)))
      (when (buffer-live-p buf)
        (kill-buffer buf))))
  (setq ddskk-engine--registrations nil))

(defun ddskk-engine--registration-info ()
  "Return the innermost registration as a plist for the result, or nil."
  (when-let* ((level (car ddskk-engine--registrations))
              (buf (plist-get level :buffer))
              ((buffer-live-p buf)))
    (with-current-buffer buf
      (let* ((depth (cl-count-if (lambda (l) (plist-get l :key))
                                 ddskk-engine--registrations))
             (before (concat (buffer-substring-no-properties (point-min) (point))
                             (if (plist-get level :key) (ddskk-engine--shown-prefix) ""))))
        (list :prompt (if (plist-get level :key)
                          (format "%s辞書登録%s %s: "
                                  (make-string depth ?\[)
                                  (make-string depth ?\])
                                  (plist-get level :key))
                        (concat (plist-get level :question)
                                (if (plist-get level :single)
                                    "(y or n) "
                                  "(yes or no) ")))
              :help (plist-get level :help)
              :text (concat before (buffer-substring-no-properties (point) (point-max)))
              :cursor (ddskk-engine--utf16-length before))))))

(defun ddskk-engine--registration-key (event)
  "Handle EVENT in the innermost registration level.
Return nil, or an error kind for the result."
  (let* ((level (car ddskk-engine--registrations))
         (buf (plist-get level :buffer)))
    (ddskk-engine--in-buffer buf
      (cond
       ((plist-get level :single)
        (ddskk-engine--single-key-answer level event))
       ((plist-get level :question)
        (ddskk-engine--question-key event))
       ((or (null event)
            (and ddskk-engine--list (ddskk-engine--ignored-in-list-p event)))
        ;; 知らないキー、候補一覧での移動キーは飲み込む。
        nil)
       ((and (eq event ?\C-v) (not ddskk-engine--list))
        (ddskk-engine--paste))
       ((and (ddskk-engine--motion event) (not ddskk-engine--list))
        ;; 入力欄はエンジンのバッファそのものなので、DDSKK のミニバッファと
        ;; 同じく ▽・▼ のままでも欄の中を動ける。
        (ddskk-engine--field-motion (ddskk-engine--motion event))
        nil)
       ((not (or ddskk-engine--list
                 (ddskk-engine--wants-key-p event)
                 (memq event '(?\r ?\C-g ?\d ?\t ?\s))
                 (and (characterp event) (<= 32 event 126))))
        ;; そのほかのキー（DDSKK が使わない Ctrl キーなど）は飲み込む。
        nil)
       ((and (eq event ?\r) (not ddskk-engine--list))
        ;; DDSKK のミニバッファと同じく、RET は未確定を確定して登録を終える。
        ;; `skk-egg-like-newline' なら、▽・▼ では確定するだけ。
        (let ((stay (and skk-egg-like-newline skk-henkan-mode)))
          (unless (ddskk-engine--idle-p)
            (ddskk-engine--finish-romaji)
            (let ((ddskk-engine--running t))
              (skk-kakutei)))
          (unless stay
            (ddskk-engine--finish-registration
             (buffer-substring-no-properties (point-min) (point-max))))))
       ((and (eq event ?\C-g) (not ddskk-engine--list) (ddskk-engine--idle-p))
        ;; 何も入力中でなければ、登録をやめる（空の登録）。
        (ddskk-engine--finish-registration ""))
       (t
        (let ((error-kind (ddskk-engine--run (lambda ()
                                               (let ((ddskk-engine--key-event event))
                                                 (if ddskk-engine--list
                                                     (ddskk-engine--list-key event)
                                                   (ddskk-engine--execute event)
                                                   nil))))))
          (when (eq error-kind 'interaction-unsupported)
            (ddskk-engine--cancel))
          error-kind))))))

(defun ddskk-engine--finish-registration (word)
  "Leave the innermost registration level, registering WORD (\"\" for none).
DDSKK continues the conversion in the requesting buffer."
  (let* ((level (pop ddskk-engine--registrations))
         (requester (plist-get level :requester)))
    (kill-buffer (plist-get level :buffer))
    (when (buffer-live-p requester)
      (ddskk-engine--in-buffer requester
        (ddskk-engine--continue-henkan (append (list :word word) level))))))

(defun ddskk-engine--continue-henkan (level)
  "Continue DDSKK's conversion after the registration LEVEL got its :word."
  (let ((ddskk-engine--finishing level)
        (ddskk-engine--key-event nil)
        (ddskk-engine--registered-word (plist-get level :word))
        (ddskk-engine--force-registration (plist-get level :forced)))
    (ddskk-engine--run #'skk-henkan)))

(defun ddskk-engine--run (function)
  "Call FUNCTION as DDSKK input in the current buffer.
Return its value if it is an error kind, or the kind of the failure."
  (condition-case err
      (let ((ddskk-engine--running t)
            (ddskk-engine--catch-messages t)
            ;; 注釈はエンジンが出す（Annotations を参照）。
            (skk-show-annotation nil))
        (funcall function))
    (ddskk-engine-list nil)
    (ddskk-engine-register nil)
    (ddskk-engine-interaction 'interaction-unsupported)
    (quit nil)
    ;; DDSKK の `skk-error' 等。状態はそのまま残す。
    (error
     (ddskk-engine--set-message (error-message-string err))
     'command-error)))

;;;; Moving the cursor
;;
;; 未確定文字列はアプリの文書の中にあり、エンジンのバッファには未確定の
;; 部分しかない。DDSKK は ▽・▼ の外へもカーソルを動かせるが、IME では
;; 外の文字が見えない。そこで ▽ の読みの中だけ DDSKK と同じに動かし、
;; 読みの外へは出さない。▼ での移動は何もしない（▼ の中で動かしても、
;; 確定後のカーソルの位置をアプリに伝えられない）。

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

(defun ddskk-engine--finish-romaji ()
  "End the romaji in progress as DDSKK does before a command of another kind.
A pending n becomes ん; anything else is dropped."
  (unless (string-empty-p (ddskk-engine--prefix))
    (skk-kana-cleanup 'force)))

(defun ddskk-engine--composition-motion (motion)
  "Do MOTION inside the ▽ reading of the current buffer, if possible.
The cursor never leaves the reading; elsewhere MOTION does nothing."
  (setq ddskk-engine--last-command nil)
  (when (eq skk-henkan-mode 'on)
    (ddskk-engine--finish-romaji))
  (when (and (eq skk-henkan-mode 'on)
             (markerp skk-henkan-start-point))
    (let ((start (marker-position skk-henkan-start-point)))
      (pcase motion
        ('left (when (> (point) start) (backward-char)))
        ('right (unless (eobp) (forward-char)))
        ('home (goto-char start))
        ('end (goto-char (point-max)))
        ('delete (unless (eobp) (delete-char 1)))))))

(defun ddskk-engine--field-motion (motion)
  "Do MOTION in an input field (the whole buffer)."
  (setq ddskk-engine--last-command nil)
  (ddskk-engine--finish-romaji)
  (pcase motion
    ('left (unless (bobp) (backward-char)))
    ('right (unless (eobp) (forward-char)))
    ('home (goto-char (point-min)))
    ('end (goto-char (point-max)))
    ('delete (unless (eobp) (delete-char 1)))))

(defvar ddskk-engine-clipboard-function
  (lambda ()
    (if (fboundp 'w32-get-clipboard-data)
        (w32-get-clipboard-data)
      (ignore-errors (gui-get-selection 'CLIPBOARD 'UTF8_STRING))))
  "Function returning the clipboard text, or nil.")

(defun ddskk-engine--paste ()
  "Insert the first line of the clipboard text into the input field."
  (let ((text (funcall ddskk-engine-clipboard-function)))
    (when (stringp text)
      (insert (car (split-string (substring-no-properties text) "[\r\n]")))))
  nil)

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

(defun ddskk-engine--shown-prefix ()
  "Return the pending romaji prefix as shown: nothing if `skk-echo' is nil."
  (if skk-echo (ddskk-engine--prefix) ""))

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

(defvar-local ddskk-engine--before nil
  "The last committed character if the cursor is still after it, or nil.")

(defvar-local ddskk-engine--before-size 0
  "Size of the text in the buffer put there by `ddskk-engine--put-before'.")

(defvar-local ddskk-engine--after nil
  "The character after the cursor if the engine committed it there, or nil.
It is the closing paren of `skk-auto-insert-paren'.")

(defvar-local ddskk-engine--after-put nil
  "Non-nil while `ddskk-engine--after' is in the session buffer.")

(defvar-local ddskk-engine--commit-cursor nil
  "Where the cursor goes in the text last committed, or nil for its end.
In UTF-16 code units.")

(defun ddskk-engine--take-commit ()
  "Return the text committed since the last call.
Set `ddskk-engine--commit-cursor' for it.
The buffer is emptied only when nothing is being composed: deleting
text while DDSKK holds a romaji prefix moves point, and DDSKK then
drops the prefix."
  (unless (markerp ddskk-engine--commit-end)
    (setq ddskk-engine--commit-end (copy-marker (point-min))))
  (let* ((start (max (point-min) ddskk-engine--commit-end))
         (end (max start (ddskk-engine--preedit-start)))
         (text (buffer-substring-no-properties start end))
         (inside (and (null skk-henkan-mode) (<= start (point)) (< (point) end)
                      (point))))
    (set-marker ddskk-engine--commit-end end)
    (setq ddskk-engine--commit-cursor
          (and inside (ddskk-engine--utf16-length
                       (buffer-substring-no-properties start inside))))
    (unless (string-empty-p text)
      (unless (eql inside start)
        (setq ddskk-engine--before
              (char-to-string (char-before (or inside end))))))
    (when inside
      ;; 閉じ括弧はアプリのカーソルの後ろにある。ここに残すと、この後の入力が
      ;; その前に入り、確定した文字として数えられない。
      (setq ddskk-engine--after (char-to-string (char-after inside)))
      (delete-region inside end))
    (when (ddskk-engine--idle-p)
      (ddskk-engine--count-erased)
      (erase-buffer)
      (setq ddskk-engine--before-size 0))
    text))

;; DDSKK は、直前の文字を見て入力を変えることがある（お の後の h は長音、
;; 数字の後の句読点は `skk-use-auto-kutouten'）。確定した文字は消しているので、
;; 最後の 1 文字を覚えておき、キーを処理する前にバッファへ戻す。アプリが別の
;; キーを受け取ったら、カーソルの前の文字は分からないので忘れる。

(defun ddskk-engine--put-before ()
  "Put the character before the cursor back into the idle session buffer."
  (when (and ddskk-engine--before (bobp) (eobp))
    (insert ddskk-engine--before)
    (setq ddskk-engine--before-size (length ddskk-engine--before))
    (unless (markerp ddskk-engine--commit-end)
      (setq ddskk-engine--commit-end (make-marker)))
    (set-marker ddskk-engine--commit-end (point))))

;; 自動で入れた閉じ括弧の前で同じ括弧を打つと、DDSKK は閉じ括弧を重ねない。
;; カーソルの後ろの文字を見て決めるので、キーを処理する間だけ戻す。

(defun ddskk-engine--put-after ()
  "Put the character after the cursor back for the next key."
  (when (and ddskk-engine--after (null skk-henkan-mode) (eobp))
    (save-excursion (insert ddskk-engine--after))
    (setq ddskk-engine--after-put t)))

(defun ddskk-engine--drop-after ()
  "Remove what `ddskk-engine--put-after' inserted."
  (when ddskk-engine--after-put
    (setq ddskk-engine--after-put nil)
    (when (equal (char-before (point-max)) (string-to-char ddskk-engine--after))
      (delete-region (1- (point-max)) (point-max)))))

;; skk-study は、直前の確定から `skk-study-max-distance' 文字より離れた語を
;; 関連付けない。確定した文字は消しているので、消した分を数えて補う。

(defvar-local ddskk-engine--erased 0
  "Characters erased from the buffer since DDSKK's last conversion.")

(defun ddskk-engine--count-erased ()
  "Note that the buffer is about to be erased."
  (let* ((point (skk-get-last-henkan-datum 'henkan-point))
         (here (and (markerp point) (eq (marker-buffer point) (current-buffer))
                    (> point (point-min)))))
    (setq ddskk-engine--erased
          (if here
              ;; 前に消した後で、新しく変換して確定した。
              (- (point-max) point)
            (+ ddskk-engine--erased
               (- (buffer-size) ddskk-engine--before-size))))))

(defvar skk-study-max-distance)

(defun ddskk-engine--study-distance (buffer)
  "Return how much more than DDSKK sees BUFFER moved since the last conversion."
  (with-current-buffer buffer
    (let ((point (skk-get-last-henkan-datum 'henkan-point)))
      (if (and (markerp point) (eq (marker-buffer point) buffer)
               (= point (point-min)))
          (- ddskk-engine--erased ddskk-engine--before-size)
        0))))

(defun ddskk-engine--study-update (update buffer &rest args)
  "Call UPDATE, `skk-study-update', with BUFFER and ARGS.
Its idea of the distance from the last conversion includes erased text."
  (let ((skk-study-max-distance
         (and skk-study-max-distance
              (- skk-study-max-distance (ddskk-engine--study-distance buffer)))))
    (apply update buffer args)))

(with-eval-after-load 'skk-study
  (advice-add 'skk-study-update :around #'ddskk-engine--study-update))

(defun ddskk-engine--preedit ()
  "Return (TEXT . CURSOR) for the uncommitted text.
CURSOR counts UTF-16 code units from the start of TEXT."
  (let* ((start (ddskk-engine--preedit-start))
         (pt (max start (point)))
         (before (concat (buffer-substring-no-properties start pt)
                         (ddskk-engine--shown-prefix)))
         (after (buffer-substring-no-properties pt (point-max))))
    (cons (concat before after) (ddskk-engine--utf16-length before))))

(defvar-local ddskk-engine--registration-shown nil
  "Non-nil if the last result of this session showed a registration.")

(defun ddskk-engine--result (handled commit &optional error)
  "Build a key result plist for the current (session) buffer.
HANDLED, COMMIT and ERROR are stored as given.  :candidates is the
candidate list (see `ddskk-engine--list-info'), or nil; :registration
the dictionary registration being typed (see
`ddskk-engine--registration-info'), or nil.  :hide-candidates and
:hide-registration are non-nil when one shown by an earlier result has
gone.  :message is what DDSKK said, or nil; :annotation that of the
candidate and the time to wait for it (see `ddskk-engine--annotation').  During a registration,
:mode is the registration's mode."
  (let* ((preedit (ddskk-engine--preedit))
         (registration (ddskk-engine--registration-info))
         (active (if registration
                     (plist-get (car ddskk-engine--registrations) :buffer)
                   (current-buffer)))
         (list (with-current-buffer active (ddskk-engine--list-info)))
         (annotation (with-current-buffer active
                       (ddskk-engine--annotation (and registration t)))))
    (prog1
        (list :handled handled
              :commit commit
              :commit-cursor (and (not (string-empty-p commit))
                                  ddskk-engine--commit-cursor)
              :preedit (car preedit)
              :cursor (cdr preedit)
              :mode (if (and registration
                             (plist-get (car ddskk-engine--registrations) :key))
                        (with-current-buffer active (ddskk-engine--current-mode))
                      ddskk-engine-mode)
              :composing (or (and registration t) (not (ddskk-engine--idle-p)))
              :candidates list
              :hide-candidates (and ddskk-engine--list-shown (not list))
              :registration registration
              :hide-registration (and ddskk-engine--registration-shown
                                      (not registration))
              :message (if (eq error 'interaction-unsupported)
                           (ddskk-engine--unavailable-message)
                         ddskk-engine--message)
              :annotation annotation
              :error error)
      (setq ddskk-engine--list-shown (and list t))
      (setq ddskk-engine--registration-shown (and registration t)))))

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
  `(ddskk-engine--in-buffer (ddskk-engine--buffer ,context-id)
     ,@body))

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
      (ddskk-engine--result nil ""))))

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
    ;; - 登録・確認は全体で1つなので、このセッションが始めたものを残すと、
    ;;   次のセッションのキーがそこへ入る（`ddskk-engine--cancel' が捨てる）。
    (when (buffer-live-p buf)
      (ddskk-engine--in-buffer buf
        (ignore-errors (ddskk-engine--cancel))
        ;; 取消せなかったときも、確定させない。
        (setq skk-henkan-mode nil))
      (kill-buffer buf))
    (when (and ddskk-engine--registrations
               (not (buffer-live-p
                     (plist-get (car (last ddskk-engine--registrations)) :requester))))
      (ddskk-engine--drop-registrations))
    nil))

(defun ddskk-engine--cancel ()
  "Discard everything being composed in the current buffer."
  (when (and ddskk-engine--registrations
             (eq (current-buffer)
                 (plist-get (car (last ddskk-engine--registrations)) :requester)))
    ;; 登録も含めて取消す。
    (ddskk-engine--drop-registrations))
  (setq ddskk-engine--list nil)
  (setq ddskk-engine--before nil
        ddskk-engine--after nil)
  ;; 個人設定のキーに関係なく、DDSKK の C-g を使う。
  (ddskk-bridge-keys-select nil)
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
  :preedit    uncommitted text, including ▽/▼ and romaji in progress
  :cursor     cursor position in :preedit in UTF-16 code units
  :mode       the input mode after EVENT
  :composing  non-nil if anything is uncommitted
  :message    DDSKK's message to show until the next key, or nil
  :annotation (TEXT . DELAY): the candidate's annotation, to show DELAY ms
              later until the next key, or nil
  :error      nil, or `interaction-unsupported' if DDSKK asked for
              interactive input and the conversion was cancelled"
  (unless (equal ddskk-engine--focused context-id)
    (ddskk-engine-focus context-id t))
  (cl-incf ddskk-engine--key-count)
  (let ((session (ddskk-engine--buffer context-id))
        (ddskk-engine--message nil))
    (ddskk-engine--with-session context-id
      (when after-app-key
        (setq ddskk-engine--before nil
              ddskk-engine--after nil))
      (when (and (eq event ?\S-\t)
                 (or ddskk-engine--registrations (not (ddskk-engine--idle-p)))
                 (not (ddskk-bridge-keys-command ddskk-bridge-henkan-map event)))
        (setq event (ddskk-engine--backtab-event)))
      (when (and (or ddskk-engine--registrations ddskk-engine--list
                     (not (ddskk-engine--idle-p)))
                 (eq (ddskk-bridge-keys-command ddskk-bridge-henkan-map event)
                     'keyboard-quit))
        ;; 何か入力中なら、取消のキー（既定では ESC）は C-g として扱う。
        ;; 候補一覧・辞書登録・確認は C-g を見ている。
        (setq event ?\C-g))
      (cond
       ((with-current-buffer (if ddskk-engine--registrations
                                 (plist-get (car ddskk-engine--registrations) :buffer)
                               (current-buffer))
          (ddskk-engine--annotation-key event (and ddskk-engine--registrations t)))
        (ddskk-engine--result t ""))
       (ddskk-engine--registrations
        ;; 登録中のキーはすべて登録のレベルへ。
        (let ((error-kind (ddskk-engine--registration-key event)))
          (with-current-buffer session
            (ddskk-engine--in-buffer session
              (let ((commit (ddskk-engine--take-commit)))
                (setq ddskk-engine-mode (ddskk-engine--current-mode))
                (ddskk-engine--result t commit error-kind))))))
       ((and ddskk-engine--list (ddskk-engine--ignored-in-list-p event))
        (ddskk-engine--result t ""))
       ((and (not ddskk-engine--list)
             (not (ddskk-engine--idle-p))
             (ddskk-engine--motion event)
             (not (ddskk-bridge-keys-command ddskk-bridge-henkan-map event)))
        ;; 途中のローマ字を終えるとき、それがモードを変えるキー（l で始まる
        ;; 規則を足したときの l など）なら、▽ が確定して英数になる。
        (let* ((error-kind (ddskk-engine--run
                            (lambda ()
                              (ddskk-engine--composition-motion
                               (ddskk-engine--motion event))
                              nil)))
               (commit (ddskk-engine--take-commit)))
          (setq ddskk-engine-mode (ddskk-engine--current-mode))
          (ddskk-engine--result t commit error-kind)))
       ((not (or ddskk-engine--list
                 (and event (ddskk-engine--wants-key-p event))))
        ;; 変換中に DDSKK の使わないキー（↑↓、Ctrl+Z など）は何もしない。
        ;; 変換中でなければアプリへ。
        (ddskk-engine--result (not (ddskk-engine--idle-p)) ""))
       (t
        (when (ddskk-engine--idle-p)
          (ddskk-engine--put-before))
        (ddskk-engine--put-after)
        (let ((error-kind (ddskk-engine--run
                           (lambda ()
                             (let ((ddskk-engine--key-event event))
                               (if ddskk-engine--list
                                   (ddskk-engine--list-key event)
                                 (ddskk-engine--execute event)
                                 nil)))))
              (commit ""))
          (ddskk-engine--drop-after)
          (if (eq error-kind 'interaction-unsupported)
              (ddskk-engine--cancel)
            (setq commit (ddskk-engine--take-commit)))
          (setq ddskk-engine-mode (ddskk-engine--current-mode))
          (ddskk-engine--result t commit error-kind)))))))

(provide 'ddskk-engine)
;;; ddskk-engine.el ends here
