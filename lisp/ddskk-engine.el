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
  "Non-nil in the thread that runs DDSKK.")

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

(defun ddskk-engine--not-while-running (orig &rest args)
  "Do nothing inside the engine; call ORIG with ARGS otherwise."
  (unless ddskk-engine--running
    (apply orig args)))

;; `skk-verbose' の案内は、キー入力を待ってから出る。1 キーずつ返すエンジン
;; では、キーのたびに IME が止まってしまう。
(advice-add 'skk-henkan-on-message :around #'ddskk-engine--not-while-running)

;;;; The DDSKK thread
;;
;; DDSKK は途中で入力を求める（辞書登録、確認、候補一覧）。呼び出しを保った
;; まま待てるよう、別のスレッドで動かす。メインスレッドはキーを渡し、DDSKK が
;; 次のキーを待つか、終わるまで待つ。同時に動くことはない。
;;
;; スレッドにするのは、待つ間も呼び出し元へ戻れることと、動的束縛が混ざらない
;; ことのため（DDSKK は全体が動的束縛で、n・loop などの変数が見えてしまう）。

(defvar ddskk-engine--thread nil "The thread that runs DDSKK.")

(defvar ddskk-engine--mutex (make-mutex "ddskk-engine"))

(defvar ddskk-engine--condition (make-condition-variable ddskk-engine--mutex))

(defvar ddskk-engine--request nil
  "What the DDSKK thread is to do next, or nil.
\(key . EVENT), (call . FUNCTION), or `abandon' to leave every command
and minibuffer DDSKK is in.")

(defvar ddskk-engine--parked nil
  "Non-nil while the DDSKK thread waits for a request.")

(defvar ddskk-engine--waiting nil
  "What DDSKK waits for: nil if it is not in the middle of anything.
`command' if it waits for the next key in its command loop (composing,
or in a minibuffer), `event' if a command reads a key itself.")

(defvar ddskk-engine--list nil
  "The candidate list DDSKK shows, as a plist for the result, or nil.")

(defvar ddskk-engine--session nil
  "The session buffer DDSKK runs in, or ran in last.")

(defun ddskk-engine--park (waiting)
  "Wait for a request in the DDSKK thread and return it.
WAITING is the value for `ddskk-engine--waiting'."
  (with-mutex ddskk-engine--mutex
    (setq ddskk-engine--waiting waiting
          ddskk-engine--parked t)
    (condition-notify ddskk-engine--condition t)
    (while (null ddskk-engine--request)
      (condition-wait ddskk-engine--condition))
    (prog1 ddskk-engine--request
      (setq ddskk-engine--request nil))))

(defun ddskk-engine--wait-until-parked ()
  "Wait until the DDSKK thread is done.  The mutex must be held."
  (while (not ddskk-engine--parked)
    (condition-wait ddskk-engine--condition)))

(defun ddskk-engine--send (request)
  "Have the DDSKK thread do REQUEST and wait until it needs another."
  (with-mutex ddskk-engine--mutex
    (unless (and ddskk-engine--thread (thread-live-p ddskk-engine--thread))
      (setq ddskk-engine--parked nil
            ddskk-engine--request nil
            ddskk-engine--thread (make-thread #'ddskk-engine--thread-main "ddskk"))
      (ddskk-engine--wait-until-parked))
    (setq ddskk-engine--request request
          ddskk-engine--parked nil)
    (condition-notify ddskk-engine--condition t)
    (ddskk-engine--wait-until-parked)))

(defun ddskk-engine--thread-main ()
  "Do the requests for DDSKK, forever."
  (unwind-protect
      (let ((ddskk-engine--running t)
            (ddskk-engine--catch-messages t)
            (command-error-function #'ddskk-engine--command-error))
        (while t
          (catch 'ddskk-engine-abandon
            (pcase (ddskk-engine--park nil)
              (`(call . ,function)
               (with-current-buffer ddskk-engine--session
                 (ddskk-engine--safely function)))
              (`(key . ,event)
               (ddskk-engine--command-loop event))))))
    ;; ここに来るのは想定外のとき。待っているメインスレッドを放し、次の
    ;; 要求で作り直させる。
    (with-mutex ddskk-engine--mutex
      (setq ddskk-engine--waiting nil
            ddskk-engine--parked t)
      (condition-notify ddskk-engine--condition t))))

(defvar ddskk-engine--idle-buffer " *ddskk-bridge idle*"
  "Name of the buffer the DDSKK thread is in between conversions.
A session buffer must not be current there when it is killed.")

(defvar ddskk-engine--macro nil
  "The keyboard macro of the running command loop: its first key.")

(defun ddskk-engine--command-loop (event)
  "Run Emacs's command loop in the session buffer, from the key EVENT.
Return when nothing is being composed any more.  The keys after EVENT
come from `ddskk-engine--next-key'."
  (unwind-protect
      (progn
        (set-window-buffer (selected-window) ddskk-engine--session)
        (set-buffer ddskk-engine--session)
        (setq ddskk-engine--macro (vector event))
        ;; hook の関数は、一度でもエラーになると Emacs が外してしまう。
        (add-hook 'post-command-hook #'ddskk-engine--next-key 100)
        (ddskk-engine--safely
         (lambda () (execute-kbd-macro ddskk-engine--macro))))
    (setq unread-command-events nil
          ddskk-engine--macro nil
          ddskk-engine--list nil)
    (ignore-errors (delete-other-windows))
    (let ((idle (get-buffer-create ddskk-engine--idle-buffer)))
      (set-window-buffer (selected-window) idle)
      (set-buffer idle))))

(defun ddskk-engine--await (waiting)
  "Return the next key event, or nil after doing some other request.
WAITING is the value for `ddskk-engine--waiting'."
  (pcase (ddskk-engine--park waiting)
    ('abandon (throw 'ddskk-engine-abandon nil))
    (`(call . ,function) (ddskk-engine--safely function) nil)
    (`(key . ,event) event)))

(defun ddskk-engine--next-key ()
  "Give the command loop its next key, for `post-command-hook'.
`ddskk-engine--command-loop' puts it there; the loop runs it before each
key.  With nothing being composed it gets
none, and ends as any keyboard macro does."
  (when (and ddskk-engine--running
             (eq executing-kbd-macro ddskk-engine--macro)
             (> executing-kbd-macro-index 0))
    (while (and (null unread-command-events)
                (or (active-minibuffer-window)
                    (not (ddskk-engine--idle-p))))
      (when-let* ((event (ddskk-engine--await 'command)))
        (setq unread-command-events (list event))))))

;;;; Errors
;;
;; コマンドのエラーと C-g は、Emacs ではそのコマンドだけを終わらせ、コマンド
;; ループは続く。キーボードマクロの中ではマクロごと終わってしまうので、
;; コマンドごとに受け止める。

(defvar ddskk-engine--error nil
  "`command-error' if a command failed while the last key ran, or nil.")

(defun ddskk-engine--failed (data)
  "Show the error DATA to the user, as Emacs does in the echo area."
  (ddskk-engine--set-message (error-message-string data))
  (setq ddskk-engine--error 'command-error))

(defun ddskk-engine--safely (function)
  "Call FUNCTION, showing an error instead of passing it on."
  (condition-case err
      (funcall function)
    (quit nil)
    (error (ddskk-engine--failed err) nil)))

(defun ddskk-engine--command-execute (orig &rest args)
  "Call ORIG with ARGS; inside the engine, an error ends only this command."
  (if ddskk-engine--running
      (ddskk-engine--safely (lambda () (apply orig args)))
    (apply orig args)))

(advice-add 'command-execute :around #'ddskk-engine--command-execute)

(defun ddskk-engine--command-error (data _context _caller)
  "Handle the error DATA outside of a command, for `command-error-function'.
The default one ends Emacs under --batch."
  (ddskk-engine--failed data)
  ;; Emacs はここでマクロをやめる。続きのキーを受け取れるように戻す。
  (setq executing-kbd-macro ddskk-engine--macro))

;;;; Waiting for input
;;
;; ミニバッファは Emacs のものがそのまま動く。コマンドが自分でキーを読む
;; ところだけ、次のキーを待つように替える。

(defvar ddskk-engine--display-only nil
  "Non-nil while Lisp in a candidate or note is evaluated to show it.")

(defun ddskk-engine--refuse-input (orig &rest args)
  "Signal an error if called to show something; else call ORIG with ARGS."
  (if ddskk-engine--display-only
      (error "Input while showing a candidate")
    (apply orig args)))

(dolist (f '(read-from-minibuffer read-string completing-read
                                  read-no-blanks-input))
  (advice-add f :around #'ddskk-engine--refuse-input))

(defun ddskk-engine--read-event (orig &rest args)
  "Wait for the next key inside the engine; else call ORIG with ARGS."
  (cond
   (ddskk-engine--display-only (error "Input while showing a candidate"))
   ((or (not ddskk-engine--running) unread-command-events)
    (apply orig args))
   (t
    (let (event)
      (while (null event)
        (setq event (ddskk-engine--await 'event)))
      (setq ddskk-engine--list nil)
      ;; キーボードからの C-g は、読まれる前に quit になる。
      (if (eq event ?\C-g)
          (signal 'quit nil)
        event)))))

(dolist (f '(read-event read-char read-char-exclusive read-key))
  (advice-add f :around #'ddskk-engine--read-event))

(defun ddskk-engine--y-or-n-p (orig &rest args)
  "Call ORIG with ARGS so that it takes one key, as in a normal Emacs.
Under --batch it would read a line."
  (cond (ddskk-engine--display-only (error "Input while showing a candidate"))
        (ddskk-engine--running
         (prog1 (let ((noninteractive nil)) (apply orig args))
           ;; 答えを付けた質問が、エコーエリアに残る。
           (ddskk-engine--set-message nil)))
        (t (apply orig args))))

(advice-add 'y-or-n-p :around #'ddskk-engine--y-or-n-p)

(defun ddskk-engine--yes-or-no-p (orig prompt)
  "Ask PROMPT as ORIG, `yes-or-no-p', does, again until the answer is valid.
The C function stops for two seconds before it asks again."
  (cond
   (ddskk-engine--display-only (error "Input while showing a candidate"))
   ((not ddskk-engine--running) (funcall orig prompt))
   (use-short-answers (y-or-n-p prompt))
   (t
    (let (answer)
      (while (not (member answer '("yes" "no")))
        (when answer
          (message "Please answer yes or no."))
        (setq answer (downcase (read-from-minibuffer
                                (concat prompt yes-or-no-prompt) nil nil nil
                                'yes-or-no-p-history))))
      (equal answer "yes")))))

(advice-add 'yes-or-no-p :around #'ddskk-engine--yes-or-no-p)

(defvar ddskk-engine--pauses 0
  "Number of pauses skipped since the last key.")

(defun ddskk-engine--sit-for (orig seconds &rest args)
  "Do not make the user wait: skip a pause of SECONDS inside the engine.
DDSKK pauses to let a message be read; the IME keeps it shown anyway.
Call ORIG with SECONDS and ARGS elsewhere, and for a short wait, which
is for something else (a dictionary server).  A command that goes on
until a key comes (a clock) gets nil, for a key, after a while."
  (if (and ddskk-engine--running (>= seconds 0.1))
      (< (cl-incf ddskk-engine--pauses) 50)
    (apply orig seconds args)))

(advice-add 'sit-for :around #'ddskk-engine--sit-for)

(defun ddskk-engine--ding (orig &rest args)
  "Do nothing inside the engine; call ORIG with ARGS otherwise.
The bell would end the keyboard macro with an error."
  (unless ddskk-engine--running
    (apply orig args)))

(advice-add 'ding :around #'ddskk-engine--ding)

;;;; Annotations
;;
;; DDSKK の skk-annotation.el は同梱の Emacs にない compile.el を要り、別の
;; ウィンドウやエコーエリアに出すものなので、読み込まない。同じ変数に従って
;; 注釈を結果に入れる。表示までの時間を待つのは IME の側。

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

(defun ddskk-engine--toggle-annotation ()
  "Switch the annotations in the candidate list on or off.
As `skk-annotation-toggle-display-p' does."
  (when skk-show-annotation
    (setq skk-show-annotation
          (pcase skk-show-annotation
            (`(not . ,places)
             (if (memq 'list places)
                 (if (cdr places) '(not minibuf) t)
               '(not list minibuf)))
            (_ '(not list))))))

(defun ddskk-engine--replace-annotation ()
  "Replace the functions of skk-annotation.el that DDSKK calls itself.
Not with advice: for an autoloaded function, that only takes effect
after the file is loaded."
  (defalias 'skk-annotation-find-and-show #'ignore)
  (defalias 'skk-annotation-toggle-display-p #'ddskk-engine--toggle-annotation))

(ddskk-engine--replace-annotation)
;; 個人設定などが読み込んだときのため。
(with-eval-after-load 'skk-annotation
  (ddskk-engine--replace-annotation))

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
      (let ((ddskk-engine--display-only t))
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
   (ddskk-engine--list nil)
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

;;;; Candidate list
;;
;; 一覧のキー（選択、次・前のページ、登録、取消）は DDSKK のループがそのまま
;; 処理する。ここでは、DDSKK が画面に出すものを受け取るだけ。

(defvar-local ddskk-engine--list-shown nil
  "Non-nil if the last result of this session showed a candidate list.")

(defun ddskk-engine--show-list (orig keys candidates)
  "Take the list DDSKK is about to show: KEYS for the first of CANDIDATES.
Return the number of candidates shown.  Call ORIG outside the engine."
  (if (not ddskk-engine--running)
      (funcall orig keys candidates)
    (let ((items (seq-take candidates
                           (min (length keys)
                                skk-henkan-number-to-display-candidates))))
      (setq ddskk-engine--list
            (and items
                 (list :keys (seq-take keys (length items))
                       :items (mapcar #'ddskk-engine--candidate-text items)
                       :rest (- (length candidates) (length items))
                       :more (and skk-current-search-prog-list t))))
      (length items))))

(advice-add 'skk-henkan-show-candidate-subr :around #'ddskk-engine--show-list)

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
                (let ((ddskk-engine--display-only t))
                  (substring-no-properties (skk-eval-string text)))
              (error text))
            (and skk-show-annotation separator
                 (substring-no-properties separator))
            (and note
                 (ddskk-engine--show-annotation-p 'list)
                 (ddskk-engine--one-line (ddskk-engine--note-text note))))))

;; DDSKK の不具合を避ける（ddskk-upstream-bugs.org）。本家が直ったら消す。

(defun ddskk-engine--drop-empty-candidates (&rest _)
  "Drop the candidates for the list whose number conversion gave nothing.
Such as #9 (shogi) for a number without two digits.  DDSKK ends the page
there, so that the candidates after it cannot be selected."
  (when ddskk-engine--running
    (let ((first (1- skk-show-candidates-nth-henkan-char)))
      (setq skk-henkan-list
            (nconc (seq-take skk-henkan-list first)
                   (seq-remove (lambda (c) (null (if (consp c) (cdr c) c)))
                               (nthcdr first skk-henkan-list)))))))

;; 一覧に入るときと、一覧の中で続きを探したとき。
(advice-add 'skk-henkan-show-candidates :before #'ddskk-engine--drop-empty-candidates)
(advice-add 'skk-henkan-list-filter :after #'ddskk-engine--drop-empty-candidates)

(defun ddskk-engine--register-after-candidates (&rest _)
  "Have a word registered though candidates are left learned as itself.
DDSKK leaves `skk-henkan-count' at a candidate of the list, and learns
that one instead of the new word.  Point it after the last candidate, as
when there are none left."
  (when (and ddskk-engine--running
             skk-exit-show-candidates
             (eql skk-henkan-count (cdr skk-exit-show-candidates)))
    (setq skk-henkan-count (length skk-henkan-list))))

(advice-add 'skk-henkan-in-minibuff :before #'ddskk-engine--register-after-candidates)

;;;; Minibuffer
;;
;; 辞書登録（何段でも）、確認、文字コード入力などは Emacs のミニバッファで
;; 動く。一番内側のものを取り出して IME の入力欄に出す。

(defvar ddskk-engine--registration-help nil
  "DDSKK's help for the registration about to start, or nil.")

(defvar-local ddskk-engine--help nil
  "The help to show with this minibuffer, or nil.")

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

(defun ddskk-engine--minibuffer-setup ()
  "Attach the help for a registration to its minibuffer."
  (when ddskk-engine--running
    (setq ddskk-engine--help ddskk-engine--registration-help
          ddskk-engine--registration-help nil)))

(add-hook 'minibuffer-setup-hook #'ddskk-engine--minibuffer-setup)

(defun ddskk-engine--minibuffer-message (orig format &rest args)
  "Show a message of the minibuffer ([No match]...) in the IME.
Call ORIG with FORMAT and ARGS outside the engine."
  (if ddskk-engine--running
      (ddskk-engine--set-message (apply #'format-message format args))
    (apply orig format args)))

(advice-add 'minibuffer-message :around #'ddskk-engine--minibuffer-message)

(defun ddskk-engine--minibuffer ()
  "Return the buffer of the minibuffer DDSKK waits in, or nil."
  (when-let* ((window (and ddskk-engine--waiting (active-minibuffer-window))))
    (window-buffer window)))

(defun ddskk-engine--minibuffer-info ()
  "Return what DDSKK asks as a plist for the result, or nil.
That is the innermost minibuffer, or the message of a command that reads
a key itself and shows no candidate list."
  (if-let* ((buffer (ddskk-engine--minibuffer)))
      (with-current-buffer buffer
        (let* ((start (minibuffer-prompt-end))
               (point (max start (point)))
               (before (concat (buffer-substring-no-properties start point)
                               (ddskk-engine--shown-prefix))))
          (list :prompt (substring-no-properties (or (minibuffer-prompt) ""))
                :help ddskk-engine--help
                :text (concat before (buffer-substring-no-properties point (point-max)))
                :cursor (ddskk-engine--utf16-length before))))
    (when (and (eq ddskk-engine--waiting 'event) (not ddskk-engine--list))
      (list :prompt (concat (or ddskk-engine--message "") " ") :text "" :cursor 0))))

(defun ddskk-engine--minibuffer-key-p (event)
  "Return non-nil if EVENT is for the minibuffer, the current buffer.
Other keys (Ctrl keys DDSKK does not use...) do nothing."
  (and event
       (or (ddskk-engine--wants-key-p event)
           (memq event '(?\r ?\C-g ?\d ?\t ?\s))
           (ddskk-engine--motion event)
           (and (characterp event) (<= 32 event 126)))))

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
  ;; コマンドループは、この後で `this-command' を `last-command' に写す。
  (setq this-command nil)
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

(defun ddskk-engine--result (handled commit)
  "Build a key result plist for the current (session) buffer.
HANDLED and COMMIT are stored as given; `ddskk-engine-key' describes the
rest.  :candidates is the candidate list (see `ddskk-engine--show-list'),
:registration what DDSKK asks (see `ddskk-engine--minibuffer-info').
:hide-candidates and :hide-registration are non-nil when one shown by an
earlier result has gone.  During a registration, :mode is that of its
minibuffer."
  (let* ((mine (eq (current-buffer) ddskk-engine--session))
         (minibuffer (and mine (ddskk-engine--minibuffer)))
         (preedit (ddskk-engine--preedit))
         (registration (and mine (ddskk-engine--minibuffer-info)))
         (list (and mine ddskk-engine--list))
         (annotation (with-current-buffer (or minibuffer (current-buffer))
                       (ddskk-engine--annotation (and minibuffer t)))))
    (prog1
        (list :handled handled
              :commit commit
              :commit-cursor (and (not (string-empty-p commit))
                                  ddskk-engine--commit-cursor)
              :preedit (car preedit)
              :cursor (cdr preedit)
              :mode (if (and minibuffer (buffer-local-value 'skk-mode minibuffer))
                        (with-current-buffer minibuffer (ddskk-engine--current-mode))
                      ddskk-engine-mode)
              :composing (or (and mine ddskk-engine--waiting t)
                             (not (ddskk-engine--idle-p)))
              :candidates list
              :hide-candidates (and ddskk-engine--list-shown (not list))
              :registration registration
              :hide-registration (and ddskk-engine--registration-shown
                                      (not registration))
              :message ddskk-engine--message
              :annotation annotation
              :error ddskk-engine--error)
      (setq ddskk-engine--list-shown (and list t))
      (setq ddskk-engine--registration-shown (and registration t)))))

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
      (ddskk-engine--take-commit)))
  (setq ddskk-engine--message nil
        ddskk-engine--error nil)
  (ddskk-engine--abandon)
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
  (with-current-buffer (ddskk-engine--buffer context-id)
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
        (with-current-buffer (ddskk-engine--buffer context-id)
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
  :error      nil, or `command-error' if a command failed"
  (unless (equal ddskk-engine--focused context-id)
    (ddskk-engine-focus context-id t))
  (cl-incf ddskk-engine--key-count)
  (setq ddskk-engine--message nil
        ddskk-engine--error nil)
  (with-current-buffer (ddskk-engine--buffer context-id)
    (when after-app-key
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
          (ddskk-engine--annotation-key event (and minibuffer t)))
        (ddskk-engine--result t ""))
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
        (ddskk-engine--result composing ""))
       (t
        (unless composing
          (ddskk-engine--put-before))
        (ddskk-engine--put-after)
        (ddskk-engine--feed event)
        (ddskk-engine--drop-after)
        (ddskk-engine--key-result))))))

(defun ddskk-engine--key-result ()
  "Return the result after DDSKK processed a key in the current buffer."
  (let ((commit (ddskk-engine--take-commit)))
    (setq ddskk-engine-mode (ddskk-engine--current-mode))
    (ddskk-engine--result t commit)))

(provide 'ddskk-engine)
;;; ddskk-engine.el ends here
