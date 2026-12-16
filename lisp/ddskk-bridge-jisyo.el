;;; ddskk-bridge-jisyo.el --- Normalize and merge SKK personal dictionaries  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; ddskk-bridge の個人辞書は UTF-8・改行 LF（utf-8-unix）に揃える。そのうえで、
;; 別の環境（Linux の DDSKK など）で育てた個人辞書を取り込めるようにする。
;;
;; - `ddskk-bridge-jisyo-detect': 辞書ファイルの文字コード（UTF-8 / EUC-JP）と
;;   改行（LF / CRLF）を中身から判別する。
;; - `ddskk-bridge-jisyo-normalize-file': 個人辞書を utf-8-unix に書き直す
;;   （元のファイルはバックアップに残す）。ddskk-bridge-init.el が、DDSKK が
;;   個人辞書を初めて読む直前に呼ぶ。
;; - `ddskk-bridge-merge-jisyo': 辞書ファイルを DDSKK の個人辞書（読み込み済みの
;;   辞書バッファ）へマージして保存する。常駐 Emacs では ddskk-server.el の
;;   merge_jisyo 要求（ddskk-bridge-server.exe --merge-jisyo FILE）から呼ばれ、
;;   通常の Emacs でも M-x で使える（この ファイルを読み込めば DDSKK 以外に
;;   依存しない）。
;;
;; マージの規則: 今の辞書の見出し・候補の並びはそのまま残し、取り込む辞書に
;; しかない候補をその見出しの候補の後ろに、しかない見出しを各節（送りあり・
;; 送りなし）の最後に足す。送りありの [る/候補/] は送り仮名ごとに同じ規則で
;; 合わせる。候補の同一性は注釈（; 以降）を除いた語で判断し、注釈は今の辞書の
;; ものを残す。

;;; Code:

(require 'subr-x)

(defconst ddskk-bridge-jisyo--okuri-ari-header ";; okuri-ari entries.")
(defconst ddskk-bridge-jisyo--okuri-nasi-header ";; okuri-nasi entries.")

;;;; 文字コードの判別

(defconst ddskk-bridge-jisyo--codings '(utf-8 euc-jis-2004 euc-jp)
  "Coding systems tried in order; the first that decodes every byte wins.")

(defun ddskk-bridge-jisyo--raw-bytes-p (string)
  "Non-nil if decoded STRING still contains undecodable raw bytes."
  (let ((found nil) (i 0) (n (length string)))
    (while (and (not found) (< i n))
      (when (eq (char-charset (aref string i)) 'eight-bit)
        (setq found t))
      (setq i (1+ i)))
    found))

(defun ddskk-bridge-jisyo-detect (file)
  "Return (CODING . CRLF) for dictionary FILE.
CODING is the first of `ddskk-bridge-jisyo--codings' that decodes the whole
file (ASCII-only files count as utf-8); CRLF is non-nil if lines end in CR LF."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (let ((bytes (buffer-string)))
      (cons (or (seq-find (lambda (coding)
                            (not (ddskk-bridge-jisyo--raw-bytes-p
                                  (decode-coding-string bytes coding t))))
                          ddskk-bridge-jisyo--codings)
                'raw-text)
            (and (string-search "\r\n" bytes) t)))))

(defun ddskk-bridge-jisyo-read (file)
  "Return the text of dictionary FILE, decoded, with LF line ends and no BOM."
  (let* ((detected (ddskk-bridge-jisyo-detect file))
         (coding (coding-system-change-eol-conversion
                  (car detected) (if (cdr detected) 'dos 'unix))))
    (with-temp-buffer
      (let ((coding-system-for-read coding))
        (insert-file-contents file))
      (goto-char (point-min))
      (when (eq (char-after) #xfeff)
        (delete-char 1))
      ;; dos は CR LF だけを直す。CR が1つだけ残った行も落とす。
      (while (search-forward "\r" nil t)
        (replace-match ""))
      (buffer-string))))

;;;; 個人辞書の正規化

(defun ddskk-bridge-jisyo--backup-name (file)
  "A new backup name for FILE: FILE.YYYYMMDD-HHMMSS.bak (made unique)."
  (let* ((base (format "%s.%s" file (format-time-string "%Y%m%d-%H%M%S")))
         (name (concat base ".bak"))
         (n 1))
    (while (file-exists-p name)
      (setq n (1+ n)
            name (format "%s-%d.bak" base n)))
    name))

(defun ddskk-bridge-jisyo-backup (file)
  "Copy FILE to a new backup next to it and return the backup's name."
  (let ((backup (ddskk-bridge-jisyo--backup-name file)))
    (copy-file file backup nil t)
    backup))

(defun ddskk-bridge-jisyo--fix-coding-cookie (coding)
  "Make a `coding:' cookie on the first line of the current buffer say CODING."
  (save-excursion
    (goto-char (point-min))
    (when (re-search-forward "coding:[ \t]*\\([^ \t\n;]+\\)" (line-end-position) t)
      (replace-match (symbol-name coding) t t nil 1))))

(defun ddskk-bridge-jisyo-normalize-file (file &optional coding)
  "Rewrite FILE in CODING (default utf-8-unix) unless it already is.
The file is left alone when it is missing or empty, or already decodes
as CODING with the same line ends.  Otherwise the original is kept as a
backup; return the backup's name (nil if nothing was done)."
  (let ((coding (or coding 'utf-8-unix)))
    (when (and (file-exists-p file)
               (> (file-attribute-size (file-attributes file)) 0))
      (let* ((detected (ddskk-bridge-jisyo-detect file))
             (same-coding (eq (coding-system-base (car detected))
                              (coding-system-base coding)))
             (crlf (cdr detected))
             (want-crlf (eq (coding-system-eol-type coding) 1)))
        (unless (and same-coding (eq (and crlf t) want-crlf))
          (let ((text (ddskk-bridge-jisyo-read file))
                (backup (ddskk-bridge-jisyo-backup file)))
            (with-temp-buffer
              (insert text)
              (ddskk-bridge-jisyo--fix-coding-cookie (coding-system-base coding))
              (let ((coding-system-for-write coding))
                (write-region nil nil file nil 'nomsg)))
            backup))))))

;;;; 辞書の解析

;; 1行の候補部分は要素のリストにする。要素は候補の文字列か、送りありの
;; ブロック ("る" . 候補のリスト)。

(defun ddskk-bridge-jisyo--parse-items (body)
  "Parse BODY, the text after `MIDASHI /' up to the line end, into elements.
Return nil if BODY is not a well-formed candidate list."
  (when (string-suffix-p "/" body)
    (let ((tokens (split-string (substring body 0 -1) "/"))
          (elements nil)
          (block nil)
          (ok t))
      (dolist (token tokens)
        (cond
         ((not ok))
         (block
          (if (equal token "]")
              (progn (push (cons (car block) (nreverse (cdr block))) elements)
                     (setq block nil))
            (push token (cdr block))))
         ((and (string-prefix-p "[" token) (> (length token) 1))
          (setq block (list (substring token 1))))
         ((string-empty-p token) (setq ok nil))
         (t (push token elements))))
      (and ok (null block) (nreverse elements)))))

(defun ddskk-bridge-jisyo--format-items (elements)
  "Inverse of `ddskk-bridge-jisyo--parse-items'."
  (concat
   (mapconcat (lambda (e)
                (if (consp e)
                    (concat "[" (car e) "/" (mapconcat #'identity (cdr e) "/") "/]")
                  e))
              elements "/")
   "/"))

(defun ddskk-bridge-jisyo--parse-line (line)
  "Return (MIDASHI . ELEMENTS) for an entry LINE, or nil."
  (when-let* (((not (string-prefix-p ";;" line)))
              (sep (string-search " /" line))
              ((> sep 0))
              (elements (ddskk-bridge-jisyo--parse-items (substring line (+ sep 2)))))
    (cons (substring line 0 sep) elements)))

(defun ddskk-bridge-jisyo--split (text)
  "Split dictionary TEXT into (HEAD ARI NASI), each a list of lines.
HEAD runs to the okuri-ari header (included).  ARI is the okuri-ari
section up to the okuri-nasi header (included in ARI), NASI the rest.
Signal an error if a header is missing."
  (let* ((lines (split-string text "\n"))
         (ari (seq-position lines ddskk-bridge-jisyo--okuri-ari-header))
         (nasi (seq-position lines ddskk-bridge-jisyo--okuri-nasi-header)))
    (unless (and ari nasi (< ari nasi))
      (error "Not an SKK dictionary (no okuri-ari / okuri-nasi headers)"))
    ;; 末尾の改行で生じる空文字列は捨てる。
    (when (equal (car (last lines)) "")
      (setq lines (butlast lines)))
    (list (seq-take lines (1+ ari))
          (seq-subseq lines (1+ ari) (1+ nasi))
          (seq-drop lines (1+ nasi)))))

;;;; マージ

(defun ddskk-bridge-jisyo--word (candidate)
  "CANDIDATE without its annotation."
  (if-let* ((i (string-search ";" candidate)))
      (substring candidate 0 i)
    candidate))

(defun ddskk-bridge-jisyo--merge-candidates (mine theirs)
  "Append to the list MINE the candidates of THEIRS it lacks.
Return (MERGED . ADDED)."
  (let ((words (mapcar #'ddskk-bridge-jisyo--word mine))
        (added 0)
        (extra nil))
    (dolist (c theirs)
      (let ((w (ddskk-bridge-jisyo--word c)))
        (unless (member w words)
          (push w words)
          (push c extra)
          (setq added (1+ added)))))
    (cons (append mine (nreverse extra)) added)))

(defun ddskk-bridge-jisyo--merge-elements (mine theirs)
  "Merge the element list THEIRS into MINE.  Return (MERGED . ADDED)."
  (let* ((plain (seq-remove #'consp mine))
         (merged (ddskk-bridge-jisyo--merge-candidates plain (seq-remove #'consp theirs)))
         (added (cdr merged))
         (new-plain (nthcdr (length plain) (car merged)))
         (result nil)
         (last-plain (let ((i nil))
                       (seq-do-indexed (lambda (e n) (unless (consp e) (setq i n))) mine)
                       i)))
    ;; 新しい候補は今の最後の候補の後ろ（候補がなければ先頭）に入れる。
    (when (null last-plain)
      (setq result (reverse new-plain)))
    (seq-do-indexed
     (lambda (e n)
       (push (if (consp e)
                 (let ((block (assoc (car e) theirs)))
                   (if block
                       (let ((m (ddskk-bridge-jisyo--merge-candidates (cdr e) (cdr block))))
                         (setq added (+ added (cdr m)))
                         (cons (car e) (car m)))
                     e))
               e)
             result)
       (when (eql n last-plain)
         (setq result (append (reverse new-plain) result))))
     mine)
    ;; 今の辞書にない送り仮名のブロックは最後に足す。
    (dolist (e theirs)
      (when (and (consp e) (not (assoc (car e) mine)))
        (setq added (+ added (length (cdr e))))
        (push e result)))
    (cons (nreverse result) added)))

(defun ddskk-bridge-jisyo--count (elements)
  "Number of candidates in ELEMENTS."
  (seq-reduce (lambda (n e) (+ n (if (consp e) (length (cdr e)) 1))) elements 0))

(defun ddskk-bridge-jisyo--merge-section (mine theirs)
  "Merge the section lines THEIRS into the lines MINE.
A last line of MINE that is the okuri-nasi header stays last.
Return (LINES ENTRIES CANDIDATES), the counts being what was added."
  (let* ((trailer (and mine (equal (car (last mine)) ddskk-bridge-jisyo--okuri-nasi-header)
                       (last mine)))
         ;; 各行を (LINE) の箱に入れ、見出しから箱を引けるようにする。
         (boxes (mapcar #'list (if trailer (butlast mine) mine)))
         (index (make-hash-table :test #'equal))
         (new nil)
         (entries 0)
         (candidates 0))
    (dolist (box boxes)
      (when-let* ((entry (ddskk-bridge-jisyo--parse-line (car box))))
        (unless (gethash (car entry) index)
          (puthash (car entry) box index))))
    (dolist (line theirs)
      (when-let* ((entry (ddskk-bridge-jisyo--parse-line line)))
        (let ((box (gethash (car entry) index)))
          (if box
              (let* ((own (ddskk-bridge-jisyo--parse-line (car box)))
                     (m (ddskk-bridge-jisyo--merge-elements (cdr own) (cdr entry))))
                (when (> (cdr m) 0)
                  (setq candidates (+ candidates (cdr m)))
                  (setcar box (concat (car entry) " /"
                                      (ddskk-bridge-jisyo--format-items (car m))))))
            ;; 取り込む辞書の中で見出しが重複していても1行にまとめる。
            (setq box (list line)
                  entries (1+ entries)
                  candidates (+ candidates (ddskk-bridge-jisyo--count (cdr entry))))
            (puthash (car entry) box index)
            (push box new)))))
    (list (append (mapcar #'car boxes) (mapcar #'car (nreverse new)) trailer)
          entries candidates)))

(defun ddskk-bridge-jisyo-merge-text (mine theirs)
  "Merge dictionary text THEIRS into MINE.
Return (TEXT ENTRIES CANDIDATES): the merged text and how many entries
and candidates were added."
  (pcase-let* ((`(,head ,ari ,nasi) (ddskk-bridge-jisyo--split mine))
               (`(,_ ,their-ari ,their-nasi) (ddskk-bridge-jisyo--split theirs))
               (`(,ari ,e1 ,c1) (ddskk-bridge-jisyo--merge-section ari their-ari))
               (`(,nasi ,e2 ,c2) (ddskk-bridge-jisyo--merge-section nasi their-nasi)))
    (list (concat (mapconcat #'identity (append head ari nasi) "\n") "\n")
          (+ e1 e2) (+ c1 c2))))

;;;; DDSKK の個人辞書へのマージ

(declare-function skk-get-jisyo-buffer "skk")
(declare-function skk-jisyo "skk-vars")
(defvar skk-jisyo)
(defvar skk-save-jisyo-function)
(defvar skk-compare-jisyo-size-when-saving)

(defun ddskk-bridge-jisyo-merge-into-buffer (buffer file)
  "Merge dictionary FILE into the dictionary BUFFER.
Return (ENTRIES CANDIDATES), the numbers added."
  (let ((theirs (ddskk-bridge-jisyo-read file)))
    (with-current-buffer buffer
      (pcase-let ((`(,text ,entries ,candidates)
                   (ddskk-bridge-jisyo-merge-text (buffer-string) theirs)))
        (when (> candidates 0)
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert text)
            (set-buffer-modified-p t)))
        (list entries candidates)))))

(defun ddskk-bridge-jisyo--save ()
  "Save the personal dictionary, even if it got smaller (words were deleted).
DDSKK would ask, which the resident Emacs cannot answer: the save would
fail, and so would each later one.  DDSKK keeps the dictionary from
before as `skk-backup-jisyo'."
  (let ((skk-compare-jisyo-size-when-saving nil))
    (funcall skk-save-jisyo-function 'quiet)))

;;;###autoload
(defun ddskk-bridge-merge-jisyo (file)
  "Merge the SKK dictionary FILE into DDSKK's personal dictionary and save it.
FILE may be UTF-8 or EUC-JP, with LF or CRLF line ends.  The personal
dictionary is saved first and copied to a backup, which is kept only
if something was added.
Return a plist (:entries N :candidates M :backup NAME-OR-NIL)."
  (interactive "fMerge SKK dictionary: ")
  (require 'skk)
  (let ((file (expand-file-name file))
        (buffer (skk-get-jisyo-buffer skk-jisyo 'nomsg))
        (own (expand-file-name (skk-jisyo))))
    (unless (file-readable-p file)
      (error "Cannot read %s" file))
    (when (string= (file-truename file) (file-truename own))
      (error "%s is the personal dictionary itself" file))
    ;; 取り込む辞書が壊れていたら、何も変えないうちに止める。
    (ddskk-bridge-jisyo--split (ddskk-bridge-jisyo-read file))
    (ddskk-bridge-jisyo--save)
    (let ((backup (and (file-exists-p own) (ddskk-bridge-jisyo-backup own))))
      (pcase-let ((`(,entries ,candidates)
                   (ddskk-bridge-jisyo-merge-into-buffer buffer file)))
        (if (> candidates 0)
            (ddskk-bridge-jisyo--save)
          ;; 何も増えなければ、バックアップは要らない。
          (when backup
            (delete-file backup)
            (setq backup nil)))
        (when (called-interactively-p 'interactive)
          (message "Merged %s: %d new entries, %d new candidates (backup: %s)"
                   (file-name-nondirectory file) entries candidates backup))
        (list :entries entries :candidates candidates :backup backup)))))

(provide 'ddskk-bridge-jisyo)
;;; ddskk-bridge-jisyo.el ends here
