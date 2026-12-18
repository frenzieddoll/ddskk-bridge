;;; ddskk-engine-document.el --- Committed and uncommitted text  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; セッションのバッファから、アプリへ渡す確定と未確定を取り出す。
;; バッファの持ち方は 2 つある。
;;
;; - 文書を知らないとき（今の IME はいつもこちら）: 確定した文字は、取り出し
;;   たら消す。DDSKK が直前の文字を見る場合のため、最後の 1 文字だけを次の
;;   キーの前に戻す。
;; - 文書を知っているとき（shadow buffer）: `ddskk-engine-set-document' で
;;   カーソルの周りの写しを受け取り、消さずに持つ。DDSKK が写しを変えたら、
;;   前の写しとの差を「カーソルの前後を何文字消し、何を入れるか」にする。
;;   `skk-undo-kakutei' や、すでにある文字の変換ができるようになる。
;;
;; 正本はアプリの文書で、写しはいつでも捨ててよい。アプリがキーを受け取った
;; り、フォーカスが移ったりしたら捨てて、文書を知らないときの動きに戻る。

;;; Code:

(require 'cl-lib)
(require 'skk)
(require 'ddskk-engine-loop)
(require 'ddskk-engine-adapter)

;;;; State

(defvar-local ddskk-engine--document nil
  "What the application has, if known: (TEXT CURSOR . SELECTION), or nil.
CURSOR and SELECTION, the other end of the selected text, are indices in
TEXT; they are equal without a selection.")

(defvar-local ddskk-engine--origin nil
  "The document before the current composition: (TEXT . CURSOR).")

(defvar-local ddskk-engine--tail nil
  "Marker at the end of the uncommitted text in a known document.")

(defconst ddskk-engine-document-limit 2000
  "Number of characters kept before the cursor in a known document.")

(defvar-local ddskk-engine--commit-end nil
  "Marker after the text already reported as committed.")

(defvar-local ddskk-engine--before nil
  "The last committed character if the cursor is still after it, or nil.")

(defvar-local ddskk-engine--after nil
  "The character after the cursor if the engine committed it there, or nil.
It is the closing paren of `skk-auto-insert-paren'.")

(defvar-local ddskk-engine--after-put nil
  "Non-nil while `ddskk-engine--after' is in the session buffer.")

;;;; Uncommitted text

(defun ddskk-engine--preedit-range ()
  "Return (START . END) of the uncommitted text in the current buffer."
  (cond
   ((not ddskk-engine--document)
    (cons (max (ddskk-engine--preedit-start)
               ;; DDSKK は、▽ を消しても変換中のままのことがある
               ;; （ローマ字の途中で Q、DEL）。その前は確定した文字。
               (if (markerp ddskk-engine--commit-end)
                   ddskk-engine--commit-end
                 (point-min)))
          (point-max)))
   (skk-henkan-mode
    (let ((start (ddskk-engine--preedit-start)))
      (cons start (max start ddskk-engine--tail))))
   (t (cons (point) (point)))))

(defun ddskk-engine--preedit ()
  "Return (TEXT . CURSOR) for the uncommitted text.
CURSOR counts UTF-16 code units from the start of TEXT."
  (pcase-let* ((`(,start . ,end) (ddskk-engine--preedit-range))
               (pt (min end (max start (point))))
               (before (concat (buffer-substring-no-properties start pt)
                               (ddskk-engine--shown-prefix)))
               (after (buffer-substring-no-properties pt end)))
    (cons (concat before after) (ddskk-engine--utf16-length before))))

;;;; Committed text
;;
;; 確定は plist で表す。
;;   :commit           入れる文字
;;   :commit-cursor    入れた後のカーソルの位置（:commit の先頭から、UTF-16）。
;;                     nil なら終わり
;;   :commit-replaces  (BEFORE . AFTER)。入れる前に消す、カーソル（選択範囲が
;;                     あればその両端）の前と後ろの文字数（UTF-16）。nil なら
;;                     消さない。文書を知っているときだけ

(defconst ddskk-engine--no-commit '(:commit "")
  "Nothing to commit.")

(defun ddskk-engine--take-commit ()
  "Return the change of the document since the last call, as a plist."
  (if ddskk-engine--document
      (ddskk-engine--take-edit)
    (ddskk-engine--take-text)))

(defun ddskk-engine--take-text ()
  "Return the text committed since the last call, for an unknown document.
The buffer is emptied only when nothing is being composed: deleting
text while DDSKK holds a romaji prefix moves point, and DDSKK then
drops the prefix."
  (unless (markerp ddskk-engine--commit-end)
    (setq ddskk-engine--commit-end (copy-marker (point-min))))
  (let* ((start (max (point-min) ddskk-engine--commit-end))
         (end (max start (ddskk-engine--preedit-start)))
         (text (buffer-substring-no-properties start end))
         (inside (and (null skk-henkan-mode) (<= start (point)) (< (point) end)
                      (point)))
         (cursor (and inside (ddskk-engine--utf16-length
                              (buffer-substring-no-properties start inside)))))
    (set-marker ddskk-engine--commit-end end)
    (unless (string-empty-p text)
      (unless (eql inside start)
        (setq ddskk-engine--before
              (char-to-string (char-before (or inside end))))))
    (when inside
      ;; 閉じ括弧はアプリのカーソルの後ろにある。ここに残すと、この後の入力が
      ;; その前に入り、確定した文字として数えられない。
      (setq ddskk-engine--after (char-to-string (char-after inside)))
      (delete-region inside end))
    (when (ddskk-engine--idle-p)
      (ddskk-engine--count-erased)
      (erase-buffer)
      (setq ddskk-engine--before-size 0))
    (if (string-empty-p text)
        ddskk-engine--no-commit
      (list :commit text :commit-cursor cursor))))

;; DDSKK は、直前の文字を見て入力を変えることがある（お の後の h は長音、
;; 数字の後の句読点は `skk-use-auto-kutouten'）。確定した文字は消しているので、
;; 最後の 1 文字を覚えておき、キーを処理する前にバッファへ戻す。アプリが別の
;; キーを受け取ったら、カーソルの前の文字は分からないので忘れる。

(defun ddskk-engine--put-before ()
  "Put the character before the cursor back into the idle session buffer."
  (when (and ddskk-engine--before (bobp) (eobp))
    (insert ddskk-engine--before)
    (setq ddskk-engine--before-size (length ddskk-engine--before))
    (unless (markerp ddskk-engine--commit-end)
      (setq ddskk-engine--commit-end (make-marker)))
    (set-marker ddskk-engine--commit-end (point))))

;; 自動で入れた閉じ括弧の前で同じ括弧を打つと、DDSKK は閉じ括弧を重ねない。
;; カーソルの後ろの文字を見て決めるので、キーを処理する間だけ戻す。

(defun ddskk-engine--put-after ()
  "Put the character after the cursor back for the next key."
  (when (and ddskk-engine--after (null skk-henkan-mode) (eobp))
    (save-excursion (insert ddskk-engine--after))
    (setq ddskk-engine--after-put t)))

(defun ddskk-engine--drop-after ()
  "Remove what `ddskk-engine--put-after' inserted."
  (when ddskk-engine--after-put
    (setq ddskk-engine--after-put nil)
    (when (equal (char-before (point-max)) (string-to-char ddskk-engine--after))
      (delete-region (1- (point-max)) (point-max)))))

(defun ddskk-engine--around-key (composing function)
  "Call FUNCTION, which has DDSKK process a key, with the text it looks at.
COMPOSING non-nil means that something was being composed before."
  (if ddskk-engine--document
      (funcall function)
    (unless composing
      (ddskk-engine--put-before))
    (ddskk-engine--put-after)
    (funcall function)
    (ddskk-engine--drop-after)))

;;;; A known document

(defun ddskk-engine--note-tail ()
  "Note where the uncommitted text ends, after a key.
Before a composition that is point, so that what is typed there goes
before the marker, and the document's own text after it."
  (unless (markerp ddskk-engine--tail)
    (setq ddskk-engine--tail (make-marker))
    (set-marker-insertion-type ddskk-engine--tail t))
  (cond
   ((null skk-henkan-mode)
    (set-marker ddskk-engine--tail (point)))
   ((and skk-undo-kakutei-flag (markerp skk-henkan-end-point))
    ;; `skk-undo-kakutei' は、カーソルより前の語を ▼ に戻す。
    (set-marker ddskk-engine--tail
                (min (point-max)
                     (+ skk-henkan-end-point (length skk-henkan-okurigana)))))))

(defun ddskk-engine--committed ()
  "Return (TEXT . CURSOR) of the current buffer without uncommitted text."
  (pcase-let ((`(,start . ,end) (ddskk-engine--preedit-range)))
    (cons (concat (buffer-substring-no-properties (point-min) start)
                  (buffer-substring-no-properties end (point-max)))
          (- start (point-min)))))

(defun ddskk-engine--edit (old new)
  "Return the commit that changes OLD into NEW.
OLD is like `ddskk-engine--document', NEW is (TEXT . CURSOR)."
  (pcase-let* ((`(,old-text ,old-cursor . ,old-mark) old)
               (`(,new-text . ,new-cursor) new)
               (first (min old-cursor old-mark))
               (last (max old-cursor old-mark)))
    (if (and (equal old-text new-text) (= old-cursor new-cursor))
        ddskk-engine--no-commit
      ;; 変わっていない前と後ろを除く。カーソルは、前も後も範囲に含める。
      (let* ((common (compare-strings old-text nil nil new-text nil nil))
             (start (min first new-cursor
                         (if (eq common t) (length old-text) (1- (abs common)))))
             (rest (min (- (length old-text) last)
                        (- (length new-text) new-cursor)))
             (same 0)
             end text before after)
        (while (and (< same rest)
                    (eq (aref old-text (- (length old-text) same 1))
                        (aref new-text (- (length new-text) same 1))))
          (cl-incf same))
        (setq end (- (length old-text) same)
              text (substring new-text start (- (length new-text) same))
              before (ddskk-engine--utf16-length (substring old-text start first))
              after (ddskk-engine--utf16-length (substring old-text last end)))
        (list :commit text
              :commit-cursor (and (< (- new-cursor start) (length text))
                                  (ddskk-engine--utf16-length
                                   (substring text 0 (- new-cursor start))))
              :commit-replaces (and (or (> before 0) (> after 0))
                                    (cons before after)))))))

(defun ddskk-engine--take-edit ()
  "Return the change of a known document since the last call."
  (ddskk-engine--note-tail)
  (let* ((new (ddskk-engine--committed))
         (edit (ddskk-engine--edit ddskk-engine--document new)))
    (unless (eq edit ddskk-engine--no-commit)
      (ddskk-engine--know new))
    (when (ddskk-engine--idle-p)
      (ddskk-engine--trim)
      (setq ddskk-engine--origin
            (cons (car ddskk-engine--document) (cadr ddskk-engine--document))))
    edit))

(defun ddskk-engine--know (text-and-cursor &optional mark)
  "Note that the application has TEXT-AND-CURSOR, with the selection to MARK."
  (pcase-let ((`(,text . ,cursor) text-and-cursor))
    (setq ddskk-engine--document (cons text (cons cursor (or mark cursor))))))

(defun ddskk-engine--trim ()
  "Forget text far before the cursor; nothing must be being composed."
  (let ((excess (- (point) (point-min) (* 2 ddskk-engine-document-limit))))
    (when (> excess 0)
      (delete-region (point-min) (+ (point-min) excess ddskk-engine-document-limit))
      (ddskk-engine--know (ddskk-engine--committed)))))

(defun ddskk-engine--replace-buffer (text cursor)
  "Make TEXT the contents of the current buffer, with point at CURSOR.
DDSKK's notes on where the last conversion was are no longer right."
  (ddskk-engine--count-erased)
  (erase-buffer)
  (insert text)
  (goto-char (+ (point-min) cursor))
  (setq ddskk-engine--before-size cursor
        skk-henkan-end-point nil)
  (deactivate-mark))

(defun ddskk-engine--same-document-p (before after)
  "Return non-nil if BEFORE and AFTER the cursor agree with what is known.
Either may reach farther than the other."
  (when ddskk-engine--document
    (pcase-let* ((`(,text ,cursor . ,mark) ddskk-engine--document)
                 (known-before (substring text 0 cursor))
                 (known-after (substring text cursor)))
      (and (= cursor mark)
           (or (string-suffix-p before known-before)
               (string-suffix-p known-before before))
           (or (string-prefix-p after known-after)
               (string-prefix-p known-after after))
           ;; 何も教えられていないのに「同じ」とは言えない。
           (eq (string-empty-p before) (string-empty-p known-before))))))

(defun ddskk-engine--forget-document ()
  "Keep only the uncommitted text in the current buffer.
From here on it is as with an unknown document."
  (when ddskk-engine--document
    (pcase-let ((`(,start . ,end) (ddskk-engine--preedit-range)))
      (ddskk-engine--count-erased)
      (delete-region end (point-max))
      (delete-region (point-min) start))
    (setq ddskk-engine--document nil
          ddskk-engine--origin nil
          ddskk-engine--before-size 0
          ddskk-engine--before nil
          ddskk-engine--after nil)
    (unless skk-henkan-mode
      (setq skk-henkan-end-point nil))
    (unless (markerp ddskk-engine--commit-end)
      (setq ddskk-engine--commit-end (make-marker)))
    (set-marker ddskk-engine--commit-end (point-min))))

(defun ddskk-engine--learn-document (before after selected)
  "Take BEFORE, SELECTED and AFTER as the text around the cursor.
Nothing must be being composed."
  (unless (and (string-empty-p selected)
               (ddskk-engine--same-document-p before after))
    (let* ((text (concat before selected after))
           (mark (length before))
           (cursor (+ mark (length selected))))
      (ddskk-engine--replace-buffer text cursor)
      (setq ddskk-engine--before nil
            ddskk-engine--after nil)
      (ddskk-engine--know (cons text cursor) mark)
      (setq ddskk-engine--origin (cons text cursor))
      (unless (= mark cursor)
        (set-mark (+ (point-min) mark))
        (activate-mark))
      (ddskk-engine--note-tail))))

(defun ddskk-engine--restore-origin ()
  "Undo what the composition just cancelled did to a known document."
  (when ddskk-engine--document
    (pcase-let ((`(,text . ,cursor) ddskk-engine--origin))
      (unless (equal (ddskk-engine--committed) ddskk-engine--origin)
        (ddskk-engine--replace-buffer text cursor)))))

;;;; Moving the cursor
;;
;; DDSKK は ▽・▼ の外へもカーソルを動かせるが、文書を知らないときは外の文字が
;; 見えない。そこで ▽ の読みの中だけ DDSKK と同じに動かす。文書を知っていれば、
;; → で後ろの文字を読みに入れられる（読みの前で Q、→、SPC で変換し直せる）。
;; ▼ での移動は何もしない（▼ の中で動かしても、確定後のカーソルの位置をアプリ
;; に伝えられない）。

(defun ddskk-engine--composition-motion (motion)
  "Do MOTION in the ▽ reading of the current buffer, if possible.
Elsewhere MOTION does nothing."
  ;; コマンドループは、この後で `this-command' を `last-command' に写す。
  (setq this-command nil)
  (when (eq skk-henkan-mode 'on)
    (ddskk-engine--finish-romaji))
  (when (and (eq skk-henkan-mode 'on)
             (markerp skk-henkan-start-point))
    (let ((start (marker-position skk-henkan-start-point))
          (end (cdr (ddskk-engine--preedit-range))))
      (pcase motion
        ('left (when (> (point) start) (backward-char)))
        ('right (unless (eobp)
                  (forward-char)
                  (when (> (point) end)
                    (set-marker ddskk-engine--tail (point)))))
        ('home (goto-char start))
        ('end (goto-char end))
        ('delete (when (< (point) end) (delete-char 1)))))))

(provide 'ddskk-engine-document)
;;; ddskk-engine-document.el ends here
