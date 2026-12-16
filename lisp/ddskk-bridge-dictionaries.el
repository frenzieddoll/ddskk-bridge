;;; ddskk-bridge-dictionaries.el --- Choosing dictionaries  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; 共有辞書（読み取り専用）の置き場と、個人設定から使う関数。
;; - 同梱の辞書はインストール先の dict にある。基本の辞書（L・ML・M・S の
;;   どれか）は `skk-large-jisyo' になる。
;; - 利用者が用意した辞書は ~/.ddskk-bridge/jisyo に置く。
;; - 基本の辞書のほかは、個人設定の `ddskk-bridge-add-jisyo' で選ぶ。値は
;;   DDSKK の変数に入れるだけなので、DDSKK の変数を直接設定してもよい。

;;; Code:

(defvar ddskk-bridge-root)              ; ddskk-bridge-init.el
(defvar skk-extra-jisyo-file-list)
(defvar skk-itaiji-jisyo)
(defvar skk-search-prog-list)
(declare-function ddskk-bridge--config-error "ddskk-bridge-init" (format &rest args))

(defun ddskk-bridge-dictionaries--find (name)
  "Return the full name of the dictionary NAME, or nil if there is none.
A name with a directory is a file name; others are looked for in
~/.ddskk-bridge/jisyo and among the installed dictionaries."
  (let ((files (if (file-name-directory name)
                   (list (expand-file-name name "~/.ddskk-bridge/jisyo"))
                 (list (expand-file-name name "~/.ddskk-bridge/jisyo")
                       (expand-file-name name (expand-file-name "dict" ddskk-bridge-root))))))
    (seq-find (lambda (file) (and (file-readable-p file) (not (file-directory-p file))))
              files)))

(defun ddskk-bridge-dictionaries--coding (file)
  "Return the coding system of the dictionary FILE, nil if it is not one.
It is the one its first line names, or else UTF-8 if the file is valid
UTF-8, or else EUC-JP."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (let ((named (and (looking-at ".*coding: *\\([-_a-zA-Z0-9]+\\)")
                      (intern (downcase (match-string 1))))))
      (cond
       ;; この 2 行がないと、DDSKK は引くたびにエラーにする。
       ((not (and (re-search-forward "^;; okuri-ari entries\\." nil t)
                  (re-search-forward "^;; okuri-nasi entries\\." nil t)))
        nil)
       ((and named (coding-system-p named)) named)
       ((seq-every-p (lambda (c) (not (memq (char-charset c) '(eight-bit eight-bit-control))))
                     (decode-coding-string (buffer-string) 'utf-8))
        'utf-8)
       (t 'euc-jp)))))

(defun ddskk-bridge-dictionaries-base ()
  "Return the main dictionary for `skk-large-jisyo', as (FILE . CODING)."
  (let ((file (or (seq-find #'file-exists-p
                            (mapcar (lambda (size)
                                      (expand-file-name (concat "dict/SKK-JISYO." size)
                                                        ddskk-bridge-root))
                                    '("L" "ML" "M" "S")))
                  ;; 開発・テスト用。
                  (expand-file-name "~/.ddskk-bridge/SKK-JISYO.L"))))
    ;; 配布元のまま EUC-JP。`skk-jisyo-code'（個人辞書）は使わせない。
    (cons file 'euc-jp)))

(defun ddskk-bridge-dictionaries--search-first (dictionary)
  "Have DDSKK search DICTIONARY just before the main dictionary."
  (let ((search `(skk-search-jisyo-file ',dictionary 10000))
        (base (seq-find (lambda (form)
                          (and (consp form)
                               (memq (car (last form (if (cddr form) 2 1)))
                                     '(skk-cdb-large-jisyo skk-large-jisyo))
                               (memq (car form) '(skk-search-cdb-jisyo skk-search-jisyo-file))))
                        skk-search-prog-list)))
    (unless (member search skk-search-prog-list)
      ;; 基本の辞書を引かない設定なら、最後に足す。
      (setq skk-search-prog-list
            (if base
                (mapcan (lambda (form)
                          (if (eq form base) (list search form) (list form)))
                        skk-search-prog-list)
              (append skk-search-prog-list (list search)))))))

(defun ddskk-bridge-add-jisyo (name &optional first)
  "Use the dictionary NAME besides the main one.  For the personal settings.
NAME is a file in ~/.ddskk-bridge/jisyo or an installed dictionary, such
as \"SKK-JISYO.geo\", or a file name with its directory.  Its entries must
be sorted, as for `skk-extra-jisyo-file-list'.  The dictionaries are
searched in the order added, after the main one; with FIRST non-nil,
before it."
  (let* ((file (ddskk-bridge-dictionaries--find name))
         (coding (and file (ddskk-bridge-dictionaries--coding file)))
         (dictionary (cons file coding)))
    (cond
     ((not file)
      (ddskk-bridge--config-error
       "辞書 %s が見つかりません。この辞書は使わずに動いています。\nインストーラーで選ぶか、~/.ddskk-bridge/jisyo に置いてください。"
       name))
     ((not coding)
      (ddskk-bridge--config-error
       "%s は SKK の辞書ではないようです（「;; okuri-ari entries.」と「;; okuri-nasi entries.」の行がありません）。この辞書は使わずに動いています。"
       (abbreviate-file-name file)))
     ;; 異体字辞書は、DDSKK に専用の変数がある（1文字の漢字を引く）。
     ((string-prefix-p "SKK-JISYO.itaiji" (file-name-nondirectory file))
      (setq skk-itaiji-jisyo dictionary))
     (first (ddskk-bridge-dictionaries--search-first dictionary))
     ((not (member dictionary skk-extra-jisyo-file-list))
      (setq skk-extra-jisyo-file-list
            (append skk-extra-jisyo-file-list (list dictionary)))))))

(provide 'ddskk-bridge-dictionaries)
;;; ddskk-bridge-dictionaries.el ends here
