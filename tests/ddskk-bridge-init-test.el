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

(provide 'ddskk-bridge-init-test)
;;; ddskk-bridge-init-test.el ends here
