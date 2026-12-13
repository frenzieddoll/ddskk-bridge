;;; ddskk-bridge-jisyo-test.el --- Tests for ddskk-bridge-jisyo.el  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; 個人辞書の文字コードの判別・正規化とマージ。DDSKK の個人辞書へのマージは
;; ddskk-server-test.el（merge_jisyo 要求）で試す。

;;; Code:

(require 'ert)
(require 'ddskk-bridge-jisyo)

(defun ddskk-bridge-jisyo-test--dict (ari nasi)
  "A dictionary text with the okuri-ari lines ARI and okuri-nasi lines NASI."
  (concat ";; -*- mode: fundamental; coding: utf-8 -*-\n"
          ";; okuri-ari entries.\n"
          (mapconcat (lambda (l) (concat l "\n")) ari "")
          ";; okuri-nasi entries.\n"
          (mapconcat (lambda (l) (concat l "\n")) nasi "")))

(defmacro ddskk-bridge-jisyo-test--with-dir (var &rest body)
  "Run BODY with VAR bound to a new temporary directory."
  (declare (indent 1))
  `(let ((,var (file-name-as-directory (make-temp-file "ddskk-jisyo-test" t))))
     (unwind-protect (progn ,@body)
       (delete-directory ,var t))))

(defun ddskk-bridge-jisyo-test--write (file text coding)
  (let ((coding-system-for-write coding))
    (write-region text nil file nil 'nomsg)))

(defun ddskk-bridge-jisyo-test--bytes (file)
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

;;;; 解析

(ert-deftest ddskk-bridge-jisyo-parse-roundtrip ()
  (dolist (line '("かんじ /漢字/幹事;manager/"
                  "おくr /送/贈/[る/送;send/贈/]/[り/送/]/"
                  "a /(concat \"a\\057b\")/"))
    (let ((entry (ddskk-bridge-jisyo--parse-line line)))
      (should entry)
      (should (equal (concat (car entry) " /"
                             (ddskk-bridge-jisyo--format-items (cdr entry)))
                     line))))
  (should (equal (cdr (ddskk-bridge-jisyo--parse-line "おくr /送/[る/送/]/"))
                 '("送" ("る" "送"))))
  ;; 候補の形をしていない行・コメントは見出しとして扱わない。
  (should-not (ddskk-bridge-jisyo--parse-line ";; okuri-ari entries."))
  (should-not (ddskk-bridge-jisyo--parse-line "かんじ /漢字"))
  (should-not (ddskk-bridge-jisyo--parse-line "かんじ /[る/送/"))
  (should-not (ddskk-bridge-jisyo--parse-line "かんじ //")))

;;;; マージ

(ert-deftest ddskk-bridge-jisyo-merge-keeps-order-and-appends ()
  (let* ((mine (ddskk-bridge-jisyo-test--dict
                '("おくr /贈/[る/贈/]/" "かk /書/[く/書/]/")
                '("かんじ /幹事/漢字;kanji/" "へんかん /変換/")))
         (theirs (ddskk-bridge-jisyo-test--dict
                  '("かk /書/描/[く/描/書/]/[け/書/]/" "よm /読/[む/読/]/")
                  '("かんじ /漢字/感じ;feeling/幹事/" "にほんご /日本語/")))
         (result (ddskk-bridge-jisyo-merge-text mine theirs)))
    (should (equal (car result)
                   (ddskk-bridge-jisyo-test--dict
                    '("おくr /贈/[る/贈/]/"
                      "かk /書/描/[く/書/描/]/[け/書/]/"
                      "よm /読/[む/読/]/")
                    '("かんじ /幹事/漢字;kanji/感じ;feeling/"
                      "へんかん /変換/"
                      "にほんご /日本語/"))))
    ;; 新しい見出し: よm, にほんご。新しい候補: 描, [く 描], [け 書],
    ;; よm の 2 つ, 感じ, 日本語。
    (should (equal (cdr result) '(2 7)))))

(ert-deftest ddskk-bridge-jisyo-merge-nothing-new ()
  (let* ((mine (ddskk-bridge-jisyo-test--dict '("かk /書/[く/書/]/") '("かんじ /漢字/")))
         (result (ddskk-bridge-jisyo-merge-text mine mine)))
    (should (equal result (list mine 0 0)))))

(ert-deftest ddskk-bridge-jisyo-merge-into-empty ()
  ;; 空の個人辞書へのマージは、取り込む辞書のコピーになる。
  (let* ((theirs (ddskk-bridge-jisyo-test--dict '("かk /書/[く/書/]/") '("かんじ /漢字/" "あ /亜/")))
         (result (ddskk-bridge-jisyo-merge-text (ddskk-bridge-jisyo-test--dict nil nil) theirs)))
    (should (equal result (list theirs 3 4)))))

(ert-deftest ddskk-bridge-jisyo-merge-duplicate-midashi ()
  ;; 取り込む辞書の中で重複した見出しは1行にまとめる。
  (let ((result (ddskk-bridge-jisyo-merge-text
                 (ddskk-bridge-jisyo-test--dict nil nil)
                 (ddskk-bridge-jisyo-test--dict nil '("かんじ /漢字/" "かんじ /感じ/")))))
    (should (equal result (list (ddskk-bridge-jisyo-test--dict nil '("かんじ /漢字/感じ/"))
                                1 2)))))

(ert-deftest ddskk-bridge-jisyo-merge-needs-headers ()
  (should-error (ddskk-bridge-jisyo-merge-text (ddskk-bridge-jisyo-test--dict nil nil)
                                            "かんじ /漢字/\n")))

;;;; 文字コード

(ert-deftest ddskk-bridge-jisyo-read-euc-crlf ()
  (ddskk-bridge-jisyo-test--with-dir dir
    (let ((text (ddskk-bridge-jisyo-test--dict '("かk /書/[く/書/]/") '("かんじ /漢字/"))))
      (ddskk-bridge-jisyo-test--write (concat dir "euc") text 'euc-jp-dos)
      (ddskk-bridge-jisyo-test--write (concat dir "utf8") text 'utf-8-dos)
      (ddskk-bridge-jisyo-test--write (concat dir "bom") text 'utf-8-with-signature-unix)
      (should (equal (ddskk-bridge-jisyo-detect (concat dir "euc")) '(euc-jis-2004 . t)))
      (should (eq (car (ddskk-bridge-jisyo-detect (concat dir "utf8"))) 'utf-8))
      (dolist (name '("euc" "utf8" "bom"))
        (should (equal (ddskk-bridge-jisyo-read (concat dir name)) text))))))

(ert-deftest ddskk-bridge-jisyo-normalize ()
  (ddskk-bridge-jisyo-test--with-dir dir
    (let ((file (concat dir "jisyo"))
          (text (ddskk-bridge-jisyo-test--dict nil '("かんじ /漢字/"))))
      ;; utf-8-unix ならそのまま。
      (ddskk-bridge-jisyo-test--write file text 'utf-8-unix)
      (should-not (ddskk-bridge-jisyo-normalize-file file))
      ;; CRLF は LF に。元はバックアップに残る。
      (ddskk-bridge-jisyo-test--write file text 'utf-8-dos)
      (let ((backup (ddskk-bridge-jisyo-normalize-file file)))
        (should (file-exists-p backup))
        (should (string-search "\r\n" (ddskk-bridge-jisyo-test--bytes backup))))
      (should (equal (ddskk-bridge-jisyo-test--bytes file) (encode-coding-string text 'utf-8)))
      ;; EUC-JP は UTF-8 に。coding: の指定も直す。
      (ddskk-bridge-jisyo-test--write file (string-replace "utf-8" "euc-jp" text) 'euc-jp-unix)
      (should (ddskk-bridge-jisyo-normalize-file file))
      (should (equal (ddskk-bridge-jisyo-test--bytes file) (encode-coding-string text 'utf-8)))
      ;; 2 回目のバックアップは別の名前になる。
      (should (= (length (directory-files dir nil "\\.bak\\'")) 2))
      ;; 空のファイル・ないファイルは触らない。
      (ddskk-bridge-jisyo-test--write file "" 'utf-8-dos)
      (should-not (ddskk-bridge-jisyo-normalize-file file))
      (should-not (ddskk-bridge-jisyo-normalize-file (concat dir "missing"))))))

(provide 'ddskk-bridge-jisyo-test)
;;; ddskk-bridge-jisyo-test.el ends here
