;;; key-survey.el --- What each key does, in the engine and in plain DDSKK  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; tools/key-survey/key-survey.sh から動かす。状態（英数、▽、登録の欄…）ごとに
;; 新しい入力を作ってキーを 1 つ送り、1 行ずつ TSV（環境変数 OUT のファイル）に書く:
;;
;;   エンジンでの文書  状態  キー  DDSKK・IME のキーマップ  Emacs 本体
;;   送る前の結果  送った後の結果  本家 DDSKK の文書（前 ⇒ 後、並べられない状態は —）
;;
;; 文書は「前|後⏎次の行」（| がカーソル）に、確定と未確定を入れたもの。本家は
;; 同じキー列を 1 つのキーボードマクロとして普通のバッファで動かす。ミニバッファ
;; や 1 文字を待つところでは止め、「入力待ち」と書く。個人設定は空にする。
;;
;; キーの変換規則（計画書の「キーの変換規則」）を実装するときに、期待と実際を
;; 比べるために使う。エンジンの内部の関数（`ddskk-engine--wants-key-p'）を使う
;; ので、エンジンを変えたら合わせる。

;;; Code:

(advice-add 'sleep-for :override #'ignore)
(advice-add (quote suspend-frame) :override (function ignore)) (advice-add (quote suspend-emacs) :override (function ignore))
(dolist (f (quote (quoted-insert universal-argument execute-extended-command isearch-forward isearch-backward))) (advice-add f :override (function ignore)))
(defvar kb-keys '("a" "A" "l" "L" "q" "Q" "x" "X" "/" "@" "\\" "." "," "-" "[" "1"
  "SPC" "<return>" "TAB" "<backtab>" "DEL" "<escape>" "<delete>" "<left>" "<right>" "<up>" "<down>" "<home>" "<end>" "<prior>" "<next>" "<insert>" "<f1>" "<f5>"
  "C-a" "C-b" "C-c" "C-d" "C-e" "C-f" "C-g" "C-h" "C-i" "C-j" "C-k" "C-l" "C-m" "C-n" "C-o" "C-p" "C-q" "C-r" "C-s" "C-t" "C-u" "C-v" "C-w" "C-x" "C-y" "C-z"
  "C-@" "C-[" "C-\\" "C-]" "C-^" "C-_" "C-/" "C-SPC" "C-<return>" "S-SPC" "S-<return>" "C-<left>" "C-<right>" "M-x"))
(defvar kb-states '(("英数" . "") ("ひらがな" . "C-j") ("カタカナ" . "C-j q") ("▽" . "C-j Ka") ("▼" . "C-j Kanji SPC") ("候補一覧" . "C-j Kanji SPC SPC SPC SPC SPC") ("登録の欄" . "C-j Hoge SPC") ("登録の欄（文字あり）" . "C-j Hoge SPC aiu <left>")))
(defun kb-local (event)
  (let ((b (seq-some (lambda (map) (and (not (eq map (current-global-map)))
                                        (let ((b (lookup-key map (vector event)))) (and (not (numberp b)) b))))
                     (current-active-maps))))
    (cond ((null b) "") ((keymapp b) "prefix") ((symbolp b) (symbol-name b)) (t "other"))))
(defun kb-global (event)
  (let ((b (lookup-key global-map (vector event))))
    (cond ((or (null b) (numberp b)) "") ((keymapp b) "prefix") ((symbolp b) (symbol-name b)) (t "other"))))
(defun kb-summary (r) (replace-regexp-in-string "\t" "⇥" (kb-summary-1 r)))
(defun kb-summary-1 (r)
  (if (not (plist-get r :handled)) (concat "→アプリ" (let ((c (plist-get r :commit))) (if (and c (> (length c) 0)) (format "（確定「%s」）" c) "")))
    (string-join (delq nil (list (let ((c (plist-get r :commit))) (and c (> (length c) 0) (format "確定「%s」" c)))
                                 (let ((p (or (plist-get r :preedit) "")) (cur (plist-get r :cursor))) (format "「%s」" (if (and cur (> (length p) 0)) (concat (substring p 0 (min cur (length p))) "|" (substring p (min cur (length p)))) p)))
                                 (symbol-name (plist-get r :mode))
                                 (and (plist-get r :candidates) "一覧")
                                 (let ((reg (plist-get r :registration)))
                                   (and reg (let ((tx (plist-get reg :text)) (cu (plist-get reg :cursor)))
                                              (format "欄[%s|%s]" (substring tx 0 (min cu (length tx))) (substring tx (min cu (length tx)))))))
                                 (and (plist-get r :message) (format "msg:%s" (plist-get r :message)))
                                 (and (plist-get r :error) "error")))
                 " ")))
(defvar kb-doc nil)
(defun kb-bridge-doc (keys)
  "Document after KEYS through the engine, as kb-ref shows plain DDSKK's."
  (pcase-let* ((c (ddskk-engine-test--fresh-context))
               (`(,text ,last ,_) (ddskk-engine-test--run keys c))
               (p (or (plist-get last :preedit) "")) (cur (or (plist-get last :cursor) (length p))))
    (ignore-errors (ddskk-engine-close c))
    (replace-regexp-in-string "\t" "⇥" (replace-regexp-in-string "\n" "⏎"
      (concat "前" text (substring p 0 (min cur (length p))) "|" (substring p (min cur (length p))) "後\n次の行 "
              (symbol-name (plist-get last :mode))
              (if (plist-get last :handled) "" " (キーはアプリへ)"))))))
(defvar kb-ref-error nil)
(defvar kb-ref-wait nil)
(dolist (f '(read-from-minibuffer read-string yes-or-no-p y-or-n-p read-event read-char read-key read-char-exclusive))
  (advice-add f :around (lambda (o &rest a) (if (bound-and-true-p ddskk-engine--running) (apply o a) (setq kb-ref-wait (format "%s" (or (car-safe a) ""))) (signal 'quit nil)))
              '((depth . -100))))
(defun kb-ref (keys)
  (ddskk-engine-test--forget)
  (setq kb-ref-error nil kb-ref-wait nil)
  (with-temp-buffer
    (switch-to-buffer (current-buffer))
    (local-set-key (kbd "<delete>") #'delete-forward-char)
    (insert "前後\n次の行") (goto-char 2)
    (skk-mode 1) (skk-latin-mode 1)
    (condition-case e (execute-kbd-macro (kbd keys))
      (quit nil)
      (error (setq kb-ref-error (error-message-string e))))
    (let ((s (concat (buffer-substring-no-properties (point-min) (point)) (if (and (stringp skk-prefix) (not (string-empty-p skk-prefix))) skk-prefix "") "|" (buffer-substring-no-properties (point) (point-max)))))
      (setq s (replace-regexp-in-string "\t" "⇥" (replace-regexp-in-string "\n" "⏎" s)))
      (concat s " " (symbol-name (cond (skk-abbrev-mode 'abbrev) (skk-jisx0208-latin-mode 'jisx0208-latin) (skk-latin-mode 'latin) (skk-katakana 'katakana) (skk-j-mode 'hiragana) (t 'off)))
              (if kb-ref-error (concat " err:" kb-ref-error) "") (if kb-ref-wait (concat " 入力待ち:" (string-trim kb-ref-wait)) "")))))
(with-temp-file (getenv "OUT")
  (dolist (st kb-states)
    (dolist (k kb-keys)
      (let* ((c (ddskk-engine-test--fresh-context))
             (event (aref (kbd k) 0))
             (before (car (last (nth 2 (ddskk-engine-test--run (cdr st) c)))))
             (mini (ddskk-engine--minibuffer))
             local global r)
        (with-current-buffer (or mini (ddskk-engine--buffer c))
          (when (not mini) (ddskk-engine--wants-key-p event)) ; selects the IME map
          (setq local (kb-local event) global (kb-global event)))
        (setq r (condition-case e (ddskk-engine-key c event) (error (list :handled t :preedit (format "ERR %S" e)))))
        (ignore-errors (ddskk-engine-close c))
        (setq kb-doc (kb-bridge-doc (string-trim (concat (cdr st) " " k))))
        (insert (replace-regexp-in-string "\n" "⏎" (format "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s" kb-doc (car st) k local global (kb-summary before) (kb-summary r)
                        (if (string-match-p "\\`\\(?:候補一覧\\|登録の欄\\)" (car st)) "—"
                          (let ((before-ref (kb-ref (cdr st)))) (concat before-ref " ⇒ " (kb-ref (string-trim (concat (cdr st) " " k)))))))) "\n")
        ))))

;;; key-survey.el ends here
