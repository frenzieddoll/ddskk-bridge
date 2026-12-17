;;; ddskk-bridge-commands.el --- Commands typed as dictionary words  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; 辞書の候補に `ddskk-bridge-on-commit' の式を書くと、その候補は表示（▼ と候補
;; 一覧）では LABEL を見せるだけで、RET か `skk-kakutei-key'（C-j）で確定した
;; ときに初めて COMMANDS を実行する。文書には何も入れず、個人辞書にも覚えさせ
;; ない。ほかのキーでの確定（▼ のまま次の文字を打つなど）では、LABEL を消すだけ。
;;
;; DDSKK は、先頭が関数の S 式の候補を、表示のたびに評価する（マクロは評価しな
;; い）。そこで COMMANDS は、評価しても何も起きない形（'(式) か (lambda () 式)）
;; で書き、確定では評価する前の候補（`skk-get-current-candidate' の noconv）を
;; 読んで実行する。DDSKK は候補を ; で切る（後ろは注釈）ので、; は書けない。
;;
;; インストーラーで選べる SKK-JISYO.bridge に、IME のメニューと同じ操作
;; （/@restart など）がある。どれも実行する前に yes-or-no-p で確かめる。

;;; Code:

(require 'skk)

(defvar ddskk-bridge-root)              ; ddskk-bridge-init.el

(defun ddskk-bridge-on-commit (label &rest commands)
  "A dictionary candidate showing LABEL that runs COMMANDS when committed.
Write it as a candidate in a dictionary, each of COMMANDS a quoted form
or a function of no arguments:

  @hello /(ddskk-bridge-on-commit \"[挨拶]\" \='(message \"こんにちは\"))/

Converting shows LABEL.  Committing it with RET or `skk-kakutei-key'
inserts nothing and runs COMMANDS in order, which may ask with
`yes-or-no-p'.  Committing it in another way (typing on in ▼) only drops
LABEL.  The candidate is never added to the personal dictionary.
DDSKK cuts candidates at a semicolon (an annotation follows), so the
candidate cannot have one."
  (ignore commands)
  label)

(defun ddskk-bridge-commands--current ()
  "Return the command form of the current candidate in ▼, or nil.
That is the `ddskk-bridge-on-commit' form, as written in the dictionary."
  (when (eq skk-henkan-mode 'active)
    (let ((word (ignore-errors (skk-get-current-candidate 'noconv))))
      (when (and (stringp word)
                 (string-prefix-p "(ddskk-bridge-on-commit" word))
        (let ((form (ignore-errors (car (read-from-string word)))))
          (and (eq (car-safe form) 'ddskk-bridge-on-commit) form))))))

(defun ddskk-bridge-commands--explicit-p ()
  "Return non-nil if the key being run commits on purpose: RET or C-j."
  (or (memq last-command-event '(?\r return))
      (and skk-kakutei-key
           (equal (vector last-command-event) (vconcat skk-kakutei-key)))))

(defun ddskk-bridge-commands--run (form)
  "Run the commands of the `ddskk-bridge-on-commit' FORM.
An error is shown as DDSKK shows one, and stops the rest of FORM."
  (condition-case err
      (dolist (command (mapcar (lambda (arg) (eval arg t)) (nthcdr 2 form)))
        (if (functionp command)
            (funcall command)
          (eval command t)))
    (quit nil)
    (error (message "%s" (error-message-string err)))))

(defun ddskk-bridge-commands--kakutei (orig &optional arg word)
  "Commit as ORIG with ARG and WORD; a command candidate inserts nothing.
With RET or C-j, run the command afterwards."
  (let ((form (and (not word) (ddskk-bridge-commands--current))))
    (if (not form)
        (funcall orig arg word)
      (let ((explicit (ddskk-bridge-commands--explicit-p)))
        ;; 見せていた LABEL を消してから確定する。確定する語（評価する前の
        ;; 式）は、個人辞書に書かない。
        (when (and (markerp skk-henkan-start-point) (markerp skk-henkan-end-point))
          (delete-region skk-henkan-start-point skk-henkan-end-point))
        (let ((skk-search-excluding-word-pattern-function (lambda (_word) t)))
          (funcall orig arg word))
        (when explicit
          (ddskk-bridge-commands--run form))))))

(advice-add 'skk-kakutei :around #'ddskk-bridge-commands--kakutei)

(defun ddskk-bridge-commands--newline (orig &rest args)
  "Call ORIG with ARGS, unless RET commits a command candidate.
DDSKK's RET commits and then inserts a newline; a command inserts nothing."
  (if (ddskk-bridge-commands--current)
      (skk-kakutei)
    (apply orig args)))

;; DDSKK の advice（確定してから改行する）の外側に付ける。
(dolist (command '(newline newline-and-indent))
  (advice-add command :around #'ddskk-bridge-commands--newline '((depth . -100))))

;;;; The IME's menu

(defconst ddskk-bridge-menu-commands
  '("restart" "open-settings" "open-folder" "open-log" "merge" "version")
  "What `ddskk-bridge-menu' can do: the items of the IME's menu.")

(defun ddskk-bridge-menu (command)
  "Do COMMAND of the IME's menu, as choosing it there does.
COMMAND is one of `ddskk-bridge-menu-commands'.  The launcher does it,
after this key's answer is back in the application."
  (unless (member command ddskk-bridge-menu-commands)
    (user-error "知らない操作です: %s" command))
  (let ((program (expand-file-name "ddskk-bridge-server.exe" ddskk-bridge-root)))
    (unless (file-executable-p program)
      (user-error "%s がありません" program))
    ;; ランチャーは受け取るとすぐに答え、あとは自分で行う。再起動では、この
    ;; Emacs に終わるように頼む。頼みはキーの合間に読むので、このキーの応答
    ;; がアプリに返った後になる。
    (with-temp-buffer
      (let ((status (call-process program nil t nil "--command" command)))
        (unless (eql status 0)
          (user-error "%s" (string-trim (if (zerop (buffer-size))
                                            (format "%s: %s" command status)
                                          (buffer-string)))))))))

(defun ddskk-bridge-menu-confirm (command prompt)
  "Do COMMAND of the IME's menu after PROMPT is answered with yes.
For the candidates of SKK-JISYO.bridge."
  (when (yes-or-no-p prompt)
    (ddskk-bridge-menu command)))

(provide 'ddskk-bridge-commands)
;;; ddskk-bridge-commands.el ends here
