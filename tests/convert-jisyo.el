;;; convert-jisyo.el --- Make the EUC-JP test dictionary  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; 使い方: emacs -Q --batch -l tests/convert-jisyo.el SRC DST
;; tests/fixtures/SKK-JISYO.test（UTF-8）の先頭コメントを除き、
;; SKK-JISYO.L と同じ EUC-JP で DST に書く。

;;; Code:

(let ((src (pop command-line-args-left))
      (dst (pop command-line-args-left)))
  (with-temp-buffer
    (insert-file-contents src)
    (goto-char (point-min))
    (while (looking-at ";") (forward-line))
    (delete-region (point-min) (point))
    (insert ";; okuri-ari entries.\n")
    (let ((coding-system-for-write 'euc-jp-unix))
      (write-region nil nil dst))))

;;; convert-jisyo.el ends here
