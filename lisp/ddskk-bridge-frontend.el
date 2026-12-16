;;; ddskk-bridge-frontend.el --- Looks of the IME, and where it works  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; 候補一覧の色、メッセージを出す時間、タスクバーの表示文字、IME を使わないアプリ。個人設定
;; （~/.ddskk-bridge/user/init.el）で変える:
;;
;;   (set-face-attribute 'ddskk-bridge-panel nil
;;                       :foreground "gray90" :background "gray15")
;;   (setq ddskk-bridge-message-timeout 10)
;;   (setq ddskk-bridge-mode-labels '((hiragana . "か") (latin . "_")))
;;   (add-to-list 'ddskk-bridge-disabled-applications "mstsc")
;;
;; 個人設定を読んだ後に `ddskk-bridge-frontend-finish' が値を確かめ、IME に
;; 渡す形にする。使えない値は理由を知らせ、その項目だけ既定に戻す。

;;; Code:

(require 'cl-lib)

(declare-function ddskk-bridge--config-error "ddskk-bridge-init")

(defgroup ddskk-bridge nil
  "The Windows side of DDSKK Bridge."
  :group 'skk)

(defface ddskk-bridge-panel '((t))
  "The candidate list and the dictionary registration.
Only the foreground and the background are used; those not set are the
colors of Windows."
  :group 'ddskk-bridge)

(defface ddskk-bridge-panel-key '((t))
  "The selection keys of the candidate list, and the registration's prompt.
Used like `ddskk-bridge-panel'."
  :group 'ddskk-bridge)

(defcustom ddskk-bridge-message-timeout 5
  "Seconds to show a message of DDSKK, or nil for until the next key.
The next key and leaving the application always remove it.  In Emacs it
stays in the echo area, but the IME shows it over the application."
  :type '(choice (number :tag "Seconds") (const :tag "Until the next key" nil))
  :group 'ddskk-bridge)

(defcustom ddskk-bridge-mode-labels nil
  "Characters for the input modes in the taskbar, where not the default.
An alist from the mode (`latin', `hiragana', `katakana',
`jisx0208-latin', `abbrev') to a string of one character."
  :type '(alist :key-type (choice (const latin) (const hiragana) (const katakana)
                                  (const jisx0208-latin) (const abbrev))
                :value-type string)
  :group 'ddskk-bridge)

(defcustom ddskk-bridge-disabled-applications '("\\`emacs.*\\.exe\\'")
  "Applications in which the IME does nothing: every key is theirs.
A list of regexps, matched with the name of the executable without its
directory, ignoring case.

Unlike in `recentf-exclude', a function cannot be used: the launcher
also has to decide while Emacs is not running, so it keeps the regexps
and matches them itself.  For the same reason, constructs that only
Emacs has (back references, \\\\s, \\\\c, \\\\_<) are not available."
  :type '(repeat regexp)
  :group 'ddskk-bridge)

(defvar ddskk-bridge-frontend-values nil
  "The checked values for the frontend, in the form of the protocol.")

(defvar ddskk-bridge-disabled-patterns nil
  "`ddskk-bridge-disabled-applications' in the launcher's syntax.")

(defun ddskk-bridge-frontend-reset ()
  "Undo what the personal settings did to the faces."
  (dolist (face '(ddskk-bridge-panel ddskk-bridge-panel-key))
    (set-face-attribute face nil :foreground 'unspecified :background 'unspecified
                        :inherit 'unspecified)))

;;;; Colors

(defun ddskk-bridge-frontend--color (face attribute)
  "Return the color ATTRIBUTE of FACE as \"#rrggbb\", or nil if not set."
  (let ((color (face-attribute face attribute nil t)))
    (unless (or (not (stringp color)) (string-prefix-p "unspecified" color))
      ;; 画面のない Emacs は近い端末の色に丸めるので、`color-values' は使えない。
      (if-let* ((rgb (or (color-values-from-color-spec color)
                         (cdr (assoc (tty-color-canonicalize color)
                                     color-name-rgb-alist)))))
          (apply #'format "#%02x%02x%02x" (mapcar (lambda (c) (ash c -8)) rgb))
        (ddskk-bridge--config-error
         "face %s: 色 %S が分かりません。Windows の色を使います。" face color)
        nil))))

(defun ddskk-bridge-frontend--colors ()
  "Return the colors of the faces that are set."
  (cl-loop for (name face attribute)
           in '((foreground ddskk-bridge-panel :foreground)
                (background ddskk-bridge-panel :background)
                (key_foreground ddskk-bridge-panel-key :foreground)
                (key_background ddskk-bridge-panel-key :background))
           for color = (ddskk-bridge-frontend--color face attribute)
           when color collect (cons name color)))

;;;; Messages

(defun ddskk-bridge-frontend--message-timeout ()
  "Return `ddskk-bridge-message-timeout' in milliseconds; 0 is no limit."
  (let ((value ddskk-bridge-message-timeout))
    (cond
     ((null value) 0)
     ((and (numberp value) (<= 0.1 value 3600)) (round (* 1000 value)))
     (t (ddskk-bridge--config-error
         "ddskk-bridge-message-timeout: %S は使えません。0.1〜3600 の秒数か nil にしてください。5 秒にします。"
         value)
        5000))))

;;;; Labels

(defun ddskk-bridge-frontend--labels ()
  "Return the usable elements of `ddskk-bridge-mode-labels'."
  (if (not (proper-list-p ddskk-bridge-mode-labels))
      (ignore (ddskk-bridge--config-error
               "ddskk-bridge-mode-labels: ((hiragana . \"か\")) のような並びではありません: %S"
               ddskk-bridge-mode-labels))
    (let (labels)
      (dolist (element ddskk-bridge-mode-labels)
        (pcase element
          ((and `(,mode . ,(and (pred stringp) label))
                (guard (memq mode '(latin hiragana katakana jisx0208-latin abbrev)))
                (guard (and (= (length label) 1)
                            (string-match-p "[[:graph:]]" label))))
           ;; 同じモードが2つあれば、`alist-get' と同じく前のもの。
           (unless (assq mode labels)
             (push (cons mode label) labels)))
          (_ (ddskk-bridge--config-error
              "ddskk-bridge-mode-labels: %S は使えません。モード（latin hiragana katakana jisx0208-latin abbrev）と1文字の組にしてください。"
              element))))
      (nreverse labels))))

;;;; Applications
;;
;; launcher（Rust の regex）が Emacs の代わりに照合するので、書き方を変換する。

(defun ddskk-bridge-frontend--unsupported (what)
  (error "%s は使えません（Emacs が動いていないときにも判定するため）" what))

(defun ddskk-bridge-frontend--translate-bracket ()
  "Translate the bracket expression at point, whose `[' was just passed."
  (let ((out "[") (first t) done)
    (when (eq (char-after) ?^)
      (forward-char)
      (setq out "[^"))
    (while (not done)
      (cond
       ((and (not first) (eq (char-after) ?\])) (forward-char) (setq done t))
       ((looking-at "\\[:\\([a-z]+\\):\\]")
        (unless (member (match-string 1)
                        '("alpha" "alnum" "digit" "upper" "lower" "space" "punct"
                          "xdigit" "word" "blank" "cntrl" "graph" "print" "ascii"))
          (ddskk-bridge-frontend--unsupported (match-string 0)))
        (setq out (concat out (match-string 0)))
        (goto-char (match-end 0)))
       (t (let ((c (char-after)))
            (forward-char)
            (setq out (concat out (and (memq c '(?\] ?\[ ?\\ ?& ?~ ?^)) "\\")
                              (string c))))))
      (setq first nil))
    (concat out "]")))

(defun ddskk-bridge-frontend-translate-regexp (regexp)
  "Return the Emacs REGEXP in the syntax of Rust's regex crate.
Signal an error if it is invalid or cannot be translated."
  (string-match-p regexp "")            ; 間違っていればここでエラー
  (with-temp-buffer
    (insert regexp)
    (goto-char (point-min))
    (let ((case-fold-search nil)
          (start t)                     ; 式・括弧の中・選択肢の先頭か
          (out nil))
      (cl-flet ((put (text &optional at-start)
                  (push text out)
                  (setq start at-start)))
        (while (not (eobp))
          (cond
           ((looking-at "\\\\(\\?:") (put "(?:" t) (goto-char (match-end 0)))
           ((looking-at "\\\\(\\?[0-9]+:") (put "(?:" t) (goto-char (match-end 0)))
           ((looking-at "\\\\{\\([0-9,]*\\)\\\\}")
            (let ((range (match-string 1)))
              (goto-char (match-end 0))
              ;; Emacs では \\{,3\\} の下限は 0。
              (put (format "{%s}" (cond ((member range '("" ",")) "0,")
                                        ((string-prefix-p "," range) (concat "0" range))
                                        (t range))))))
           ((eq (char-after) ?\\)
            (let ((c (char-after (1+ (point)))))
              (forward-char 2)
              (pcase c
                (?\( (put "(" t))
                (?| (put "|" t))
                (?\) (put ")"))
                (?` (put "\\A" t))
                (?' (put "\\z"))
                (?< (put "\\b{start}"))
                (?> (put "\\b{end}"))
                ((or ?w ?W ?b ?B) (put (string ?\\ c)))
                ((or ?s ?S ?c ?C ?_ ?=)
                 (ddskk-bridge-frontend--unsupported (string ?\\ c)))
                ((pred (<= ?1 _ ?9))
                 (ddskk-bridge-frontend--unsupported (string ?\\ c)))
                (_ (put (ddskk-bridge-frontend--literal c))))))
           (t
            (let ((c (char-after)))
              (forward-char)
              (pcase c
                (?\[ (put (ddskk-bridge-frontend--translate-bracket)))
                (?. (put "."))
                ;; 先頭の * などと、先頭でない ^、末尾でない $ はただの文字。
                ((or ?* ?+ ??) (put (if start (string ?\\ c) (string c))))
                (?^ (if start (put "^" t) (put "\\^")))
                (?$ (put (if (looking-at "\\'\\|\\\\)\\|\\\\|") "$" "\\$")))
                (_ (put (ddskk-bridge-frontend--literal c)))))))))
      (apply #'concat (nreverse out)))))

(defun ddskk-bridge-frontend--literal (c)
  "Return the character C for matching itself."
  (if (memq c (string-to-list "\\.+*?()|[]{}^$#&-~"))
      (string ?\\ c)
    (string c)))

(defun ddskk-bridge-frontend--patterns ()
  "Return `ddskk-bridge-disabled-applications' for the launcher."
  (if (not (proper-list-p ddskk-bridge-disabled-applications))
      (progn
        (ddskk-bridge--config-error
         "ddskk-bridge-disabled-applications: 正規表現のリストではありません: %S"
         ddskk-bridge-disabled-applications)
        ;; Emacs の窓で使えなくならないよう、既定のものは残す。
        (mapcar #'ddskk-bridge-frontend-translate-regexp
                (eval (car (get 'ddskk-bridge-disabled-applications 'standard-value)) t)))
    (let (patterns)
      (dolist (regexp ddskk-bridge-disabled-applications)
        (condition-case err
            (cond
             ((functionp regexp)
              (ddskk-bridge-frontend--unsupported "関数"))
             ((not (stringp regexp)) (error "正規表現の文字列ではありません"))
             ;; 空の正規表現はすべてに一致し、どこでも入力できなくなる。
             ((string-empty-p regexp) (error "空の正規表現は、すべてのアプリに一致します"))
             (t (push (ddskk-bridge-frontend-translate-regexp regexp) patterns)))
          (error (ddskk-bridge--config-error
                  "ddskk-bridge-disabled-applications: %S: %s。この項目は無視します。"
                  regexp (error-message-string err)))))
      (nreverse patterns))))

(defun ddskk-bridge-frontend-finish ()
  "Check the settings, after the personal settings were read."
  (let ((colors (ddskk-bridge-frontend--colors))
        (labels (ddskk-bridge-frontend--labels))
        (timeout (ddskk-bridge-frontend--message-timeout)))
    (setq ddskk-bridge-frontend-values
          (append (and colors `((panel_colors . ,colors)))
                  (and labels `((mode_labels . ,labels)))
                  (and (/= timeout 5000) `((message_timeout_ms . ,timeout))))
          ddskk-bridge-disabled-patterns (ddskk-bridge-frontend--patterns))))

(provide 'ddskk-bridge-frontend)
;;; ddskk-bridge-frontend.el ends here
