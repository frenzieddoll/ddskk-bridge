;;; ddskk-bridge-dump.el --- Make the IME's Emacs into a pdmp  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; 常駐 Emacs の起動を速くするため、インストーラーが次のように実行する:
;;
;;   emacs -Q --batch -L LISP -l ddskk-bridge-dump -f ddskk-bridge-dump OUT.pdmp
;;
;; DDSKK と ddskk-bridge の Lisp を読み込み、インストールした辞書をすべて
;; バッファに読み込んだ Emacs を OUT.pdmp に書く。ランチャーはこれがあれば
;;
;;   emacs --dump-file=OUT.pdmp -Q --batch -L LISP -f ddskk-bridge--start ...
;;
;; で起動し（ddskk-bridge-init.el は読まない）、読めなければふつうに起動する。
;;
;; 利用者ごとのこと（個人設定、個人辞書、パス）は pdmp に入れない。インストーラー
;; は管理者として動き、その利用者は IME を使う人とは限らない。
;; - DDSKK を起動しない（skk-mode は個人設定を読む）。
;; - 個人辞書のファイルを作らない（`ddskk-bridge--dumping'）。
;; - pdmp に入れられないもの（スレッド、mutex、プロセス）を作らない。
;; pdmp は、それを作った emacs.exe でしか読めない。

;;; Code:

(defvar ddskk-bridge--dumping t)

;; ネイティブコンパイルのできる Emacs は、組み込み関数に advice を付けると
;; その呼び口（trampoline）を ~/.emacs.d/eln-cache に作り、pdmp はそれを読めない。
;; 同梱の Windows 版 Emacs はネイティブコンパイルができない（libgccjit を入れて
;; いない）ので作られない。ほかの Emacs（Linux のテスト）でも作らせない。
(setq native-comp-enable-subr-trampolines nil)

(require 'ddskk-bridge-init)
(require 'ddskk-server)

(declare-function ddskk-bridge-dictionaries-preload "ddskk-bridge-dictionaries")

(defun ddskk-bridge-dump ()
  "Write this Emacs, with DDSKK and the dictionaries, as a pdmp.
The file name is the next command line argument."
  (let ((file (expand-file-name (pop command-line-args-left))))
    ;; skk-mode が初めのときに読むもの。どれも DDSKK の動きは変えない。
    (require 'skk-cus)
    (ddskk-bridge-dictionaries-preload)
    (setq ddskk-bridge--dumping nil)
    (message "ddskk-bridge: writing %s with %d dictionaries"
             file (length ddskk-bridge-dictionaries--preloaded))
    (dump-emacs-portable file)))

(provide 'ddskk-bridge-dump)
;;; ddskk-bridge-dump.el ends here
