;;; ddskk-engine-loop.el --- A command loop fed one key at a time  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; DDSKK のスレッドで Emacs 本物のコマンドループを回し、外から 1 キーずつ与える。
;; ここは Emacs の動きだけに頼り、DDSKK の関数や変数は使わない（DDSKK との
;; 境目は ddskk-engine-adapter.el）。

;;; Code:

(require 'cl-lib)

(declare-function ddskk-engine--idle-p "ddskk-engine-adapter")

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

(defun ddskk-engine--not-while-running (orig &rest args)
  "Do nothing inside the engine; call ORIG with ARGS otherwise."
  (unless ddskk-engine--running
    (apply orig args)))

;;;; The DDSKK thread
;;
;; DDSKK は途中で入力を求める（辞書登録、確認、候補一覧）。呼び出しを保った
;; まま待てるよう、別のスレッドで動かす。メインスレッドはキーを渡し、DDSKK が
;; 次のキーを待つか、終わるまで待つ。同時に動くことはない。
;;
;; スレッドにするのは、待つ間も呼び出し元へ戻れることと、動的束縛が混ざらない
;; ことのため（DDSKK は全体が動的束縛で、n・loop などの変数が見えてしまう）。

(defvar ddskk-engine--thread nil "The thread that runs DDSKK.")

;; 2 つは最初の要求のときに作る。読み込みのときに作ると、pdmp に入れられない
;; （ddskk-bridge-dump.el）。
(defvar ddskk-engine--mutex nil)

(defvar ddskk-engine--condition nil)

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
  (unless ddskk-engine--mutex
    (setq ddskk-engine--mutex (make-mutex "ddskk-engine")
          ddskk-engine--condition (make-condition-variable ddskk-engine--mutex)))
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

(defvar ddskk-engine--last-command nil
  "(LAST-COMMAND . REAL-LAST-COMMAND) when the last command loop ended.
Each key with nothing being composed runs a new keyboard macro, and
Emacs starts one with `last-command' nil; the first command gets these
back, as it would in Emacs (DDSKK looks at `last-command' after a
commit).  nil after the application got a key.")

(defvar ddskk-engine--first-command nil
  "Non-nil until the first command of the running command loop starts.")

(defun ddskk-engine--restore-last-command ()
  "Give the first command of a command loop the last one's `last-command'.
For `pre-command-hook'."
  (when (and ddskk-engine--first-command
             (eq executing-kbd-macro ddskk-engine--macro))
    (setq ddskk-engine--first-command nil
          last-command (car ddskk-engine--last-command)
          real-last-command (cdr ddskk-engine--last-command))))

(defun ddskk-engine-forget-last-command ()
  "Forget the last command: something else had the key since."
  (setq ddskk-engine--last-command nil))

(defun ddskk-engine--command-loop (event)
  "Run Emacs's command loop in the session buffer, from the key EVENT.
Return when nothing is being composed any more.  The keys after EVENT
come from `ddskk-engine--next-key'."
  (unwind-protect
      (progn
        (set-window-buffer (selected-window) ddskk-engine--session)
        (set-buffer ddskk-engine--session)
        (setq ddskk-engine--macro (vector event)
              ddskk-engine--first-command t)
        ;; hook の関数は、一度でもエラーになると Emacs が外してしまう。
        (add-hook 'pre-command-hook #'ddskk-engine--restore-last-command)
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
    ;; Emacs はこの後で、これを `last-command' に写す。
    (setq ddskk-engine--last-command (cons this-command real-this-command))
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

;; 音を鳴らすと、キーボードマクロがエラーで終わってしまう。
(advice-add 'ding :around #'ddskk-engine--not-while-running)

(provide 'ddskk-engine-loop)
;;; ddskk-engine-loop.el ends here
