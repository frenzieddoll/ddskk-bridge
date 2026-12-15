;;; ddskk-bridge-init-test.el --- Smoke tests for ddskk-bridge-init.el  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; tests/run-init-test.sh から実行する。HOME を一時ディレクトリにして
;; ddskk-bridge-init.el を読み込んだ Emacs で、基準設定（init.el の leaf ddskk）の
;; 挙動をキーマクロで確認する。SKK-JISYO.L を使う（テスト用辞書は後で用意する）。

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'skk-server)

(defun ddskk-bridge-test--type (keys)
  "Type KEYS into a fresh buffer starting in latin mode; return its text."
  (with-temp-buffer
    (switch-to-buffer (current-buffer))
    (skk-mode 1)
    (skk-latin-mode 1)
    (execute-kbd-macro (kbd keys))
    (buffer-substring-no-properties (point-min) (point-max))))

(ert-deftest ddskk-bridge-init-latin-start ()
  (should (equal (ddskk-bridge-test--type "abc") "abc")))

(ert-deftest ddskk-bridge-init-cj-hiragana ()
  (should (equal (ddskk-bridge-test--type "C-j aiu") "あいう")))

(ert-deftest ddskk-bridge-init-cl-ascii ()
  (should (equal (ddskk-bridge-test--type "C-j ka C-l ka") "かka")))

(ert-deftest ddskk-bridge-init-rom-kana-rules ()
  (should (equal (ddskk-bridge-test--type "C-j kalla xn xx z, z. la , .")
                 "かっあんっ,.ぁ、。")))

(ert-deftest ddskk-bridge-init-henkan-cj ()
  (should (equal (ddskk-bridge-test--type "C-j Kanji SPC C-j") "漢字")))

(ert-deftest ddskk-bridge-init-egg-like-newline ()
  (should (equal (ddskk-bridge-test--type "C-j Kanji SPC RET") "漢字")))

(ert-deftest ddskk-bridge-init-cg-cancel ()
  (should (equal (ddskk-bridge-test--type "C-j Kanji C-g") "")))

(ert-deftest ddskk-bridge-init-kininaru ()
  (should (equal (ddskk-bridge-test--type "C-j KiNInaru") "気になる")))

(ert-deftest ddskk-bridge-init-no-record-or-study ()
  (ddskk-bridge-test--type "C-j Kanji SPC C-j")
  (should-not skk-keep-record)
  (should-not (file-exists-p skk-record-file))
  (should-not (featurep 'skk-study)))

(ert-deftest ddskk-bridge-init-user-directory ()
  (should (string-prefix-p (expand-file-name "~/.ddskk-bridge/user/")
                           (expand-file-name skk-jisyo))))

;; DDSKK は skkserv への接続に一度失敗すると skk-server-host を nil にする。
;; 先に走る他のテストで書き換えられる前の値を、読み込み時に記録する。
(defconst ddskk-bridge-init-test--server-host skk-server-host)

(ert-deftest ddskk-bridge-init-no-dictionary-server ()
  ;; 候補を使い切っても skkserv に接続しない（Windows では約 4 秒止まる）。
  (should-not ddskk-bridge-init-test--server-host)
  (let ((process-environment (cons "SKKSERVER" process-environment))
        (skk-server-host ddskk-bridge-init-test--server-host)
        (skk-servers-list nil)
        (skkserv-process nil)
        (connected nil))
    (cl-letf (((symbol-function 'open-network-stream)
               (lambda (&rest args) (push args connected) nil)))
      (should-not (skk-open-server)))
    (should-not connected)))

;;;; 個人設定の間違い

(defun ddskk-bridge-init-test--start-with (settings)
  "Start DDSKK in another Emacs with SETTINGS as the personal settings.
Return (ERRORS EGG-LIKE-NEWLINE KANA): the reported errors, the value of
`skk-egg-like-newline' and what typing \"ka\" gives."
  (let ((file (make-temp-file "ddskk-init" nil ".el" settings))
        (init (locate-library "ddskk-bridge-init")))
    (unwind-protect
        (with-temp-buffer
          (call-process
           (expand-file-name invocation-name invocation-directory) nil '(t nil) nil
           "-Q" "--batch" "-L" (file-name-directory init) "-l" init
           "--eval"
           (format "%S" `(progn
                           (setq skk-init-file ,(file-name-sans-extension file))
                           (require 'ddskk-engine)
                           (ddskk-engine-open "a")
                           (ddskk-engine-key "a" ?\C-j)
                           (ddskk-engine-key "a" ?k)
                           ;; 日本語は \\x... で書き、端末の文字コードによらないようにする。
                           (let ((print-escape-multibyte t))
                             (princ (concat
                                     "RESULT"
                                     (prin1-to-string
                                      (list ddskk-bridge-config-errors
                                            skk-egg-like-newline
                                            (plist-get (ddskk-engine-key "a" ?a)
                                                       :commit)))))))))
          (goto-char (point-min))
          (should (search-forward "RESULT" nil t))
          (read (current-buffer)))
      (delete-file file))))

(ert-deftest ddskk-bridge-init-good-settings-report-nothing ()
  (should (equal (ddskk-bridge-init-test--start-with "(setq skk-egg-like-newline t)\n")
                 '(nil t "か"))))

;; エラーの手前までの設定で動き、行番号が分かる。
(ert-deftest ddskk-bridge-init-survives-load-errors ()
  (pcase-dolist (`(,settings ,line ,reason)
                 '(("(setq skk-egg-like-newline t)\n\n(no-such\n 1)\n" 3 "no-such")
                   ("(setq skk-egg-like-newline t)\n\n(setq a 1\n" 3 "閉じていません")
                   ("(setq skk-egg-like-newline t)\n)\n" 2 "Invalid read syntax")
                   ("(setq skk-egg-like-newline t)\n(signal 'quit nil)\n" 2 "Quit")))
    (pcase-let ((`(,errors ,egg ,kana) (ddskk-bridge-init-test--start-with settings)))
      (should (= (length errors) 1))
      (should (string-match-p (format "\\.el:%d: .*%s" line reason) (car errors)))
      (should (eq egg t))
      (should (equal kana "か")))))

;; 値がおかしくて起動できなければ、個人設定なしで動く。
(ert-deftest ddskk-bridge-init-survives-bad-values ()
  (pcase-let ((`(,errors ,egg ,kana)
               (ddskk-bridge-init-test--start-with
                "(setq skk-egg-like-newline t)\n(setq skk-rom-kana-rule-list 5)\n")))
    (should (= (length errors) 1))
    (should (string-match-p "個人設定を使わずに" (car errors)))
    (should (eq egg nil))
    (should (equal kana "か"))))

(provide 'ddskk-bridge-init-test)
;;; ddskk-bridge-init-test.el ends here
