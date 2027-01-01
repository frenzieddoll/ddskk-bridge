;;; ddskk-engine-adapter.el --- Where the engine touches DDSKK  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; DDSKK が画面に出すもの（モード、▽▼、候補一覧、注釈、登録）を読み取り、
;; IME では動かせないところを差し替える。DDSKK の関数への advice は、すべて
;; ここにある。DDSKK を更新したら、ここと tests/check-ddskk.el の報告を見る。

;;; Code:

(require 'skk)
(require 'cl-lib)
(require 'seq)
(require 'ddskk-engine-loop)

;;;; State

(defun ddskk-engine--current-mode ()
  "Return the DDSKK mode of the current buffer."
  (cond (skk-abbrev-mode 'abbrev)
        (skk-jisx0208-latin-mode 'jisx0208-latin)
        ((and skk-j-mode skk-katakana) 'katakana)
        (skk-j-mode 'hiragana)
        (t 'latin)))

(defun ddskk-engine--apply-mode (mode)
  "Put the current buffer into MODE."
  (unless (eq mode (ddskk-engine--current-mode))
    (pcase mode
      ('latin (skk-latin-mode-on))
      ('hiragana (skk-j-mode-on))
      ('katakana (skk-j-mode-on t))
      ('jisx0208-latin (skk-jisx0208-latin-mode-on))
      ;; ▽ モードは未確定を持つので、フォーカス移動後は持ち越さない。
      ('abbrev (skk-j-mode-on)))))

(defun ddskk-engine--prefix ()
  "Return the pending romaji prefix."
  (if (stringp skk-prefix) skk-prefix ""))

(defun ddskk-engine--shown-prefix ()
  "Return the pending romaji prefix as shown: nothing if `skk-echo' is nil."
  (if skk-echo (ddskk-engine--prefix) ""))

(defun ddskk-engine--preedit-start ()
  "Return the buffer position where uncommitted text starts."
  (if (and skk-henkan-mode
           (markerp skk-henkan-start-point)
           (marker-position skk-henkan-start-point))
      ;; ▽/▼ は `skk-henkan-start-point' の直前にある。
      (max (point-min) (1- skk-henkan-start-point))
    (point-max)))

(defun ddskk-engine--idle-p ()
  "Return non-nil if nothing is being composed in the current buffer."
  (and (null skk-henkan-mode)
       (string-empty-p (ddskk-engine--prefix))))

(defun ddskk-engine--utf16-length (string)
  "Return the length of STRING in UTF-16 code units."
  (cl-loop for c across string sum (if (> c #xFFFF) 2 1)))

(defvar ddskk-engine--key-count 0
  "Number of the keys processed so far.")

;;;; Messages

(dolist (f '(skk-get-jisyo-buffer display-warning))
  (advice-add f :around #'ddskk-engine--without-messages))

;; `skk-verbose' の案内は、キー入力を待ってから出る。1 キーずつ返すエンジン
;; では、キーのたびに IME が止まってしまう。
(advice-add 'skk-henkan-on-message :around #'ddskk-engine--not-while-running)

;;;; Annotations
;;
;; DDSKK の skk-annotation.el は同梱の Emacs にない compile.el を要り、別の
;; ウィンドウやエコーエリアに出すものなので、読み込まない。同じ変数に従って
;; 注釈を結果に入れる。表示までの時間を待つのは IME の側。

(defvar-local ddskk-engine--pair nil
  "The last candidate put in the buffer: (WORD . NOTE).")

(defvar-local ddskk-engine--annotation-start nil
  "When the wait for the annotation began, or nil after it was over.
DDSKK waits `skk-annotation-delay' until a candidate stays that long,
and no more for the next candidates of the same conversion.")

(defun ddskk-engine--note-candidate (pair)
  "Remember PAIR, the value of `skk-insert-new-word', and return it."
  (when ddskk-engine--running
    (setq ddskk-engine--pair pair))
  pair)

(advice-add 'skk-insert-new-word :filter-return #'ddskk-engine--note-candidate)

(defun ddskk-engine--toggle-annotation ()
  "Switch the annotations in the candidate list on or off.
As `skk-annotation-toggle-display-p' does."
  (when skk-show-annotation
    (setq skk-show-annotation
          (pcase skk-show-annotation
            (`(not . ,places)
             (if (memq 'list places)
                 (if (cdr places) '(not minibuf) t)
               '(not list minibuf)))
            (_ '(not list))))))

(defun ddskk-engine--replace-annotation ()
  "Replace the functions of skk-annotation.el that DDSKK calls itself.
Not with advice: for an autoloaded function, that only takes effect
after the file is loaded."
  (defalias 'skk-annotation-find-and-show #'ignore)
  (defalias 'skk-annotation-toggle-display-p #'ddskk-engine--toggle-annotation))

(ddskk-engine--replace-annotation)
;; 個人設定などが読み込んだときのため。
(with-eval-after-load 'skk-annotation
  (ddskk-engine--replace-annotation))

(defun ddskk-engine--show-annotation-p (where)
  "Return non-nil to show annotations in WHERE.
WHERE is `list', `minibuf' (a registration) or nil (elsewhere).  See
`skk-show-annotation'."
  (and skk-show-annotation
       (not (and (eq (car-safe skk-show-annotation) 'not)
                 (memq where (cdr skk-show-annotation))))))

(defun ddskk-engine--note-text (note)
  "Return NOTE of a candidate as text: without its `*', and evaluated."
  (condition-case nil
      (let ((ddskk-engine--display-only t))
        (substring-no-properties
         (skk-eval-string (if (string-prefix-p "*" note) (substring note 1) note))))
    ((error quit) note)))

(defun ddskk-engine--annotation-text (registration)
  "Return the annotation of the candidate in the current buffer, or nil.
REGISTRATION is non-nil if the buffer is that of a registration."
  (when-let* (((eq skk-henkan-mode 'active))
              ((not ddskk-engine--list))
              (note (cdr-safe ddskk-engine--pair))
              ((stringp note))
              ((ddskk-engine--show-annotation-p (and registration 'minibuf)))
              ((or (not skk-annotation-function)
                   (ignore-errors (funcall skk-annotation-function note)))))
    (ddskk-engine--one-line (ddskk-engine--note-text note))))

(defvar-local ddskk-engine--prepared-annotation nil
  "The annotation after the last key: (TEXT DELAY KEY-COUNT TIME), or nil.")

(defun ddskk-engine--prepare-annotation (registration)
  "Note the annotation of the candidate in the current buffer, after a key.
REGISTRATION is as in `ddskk-engine--annotation-text'.  This is where a
Lisp annotation is evaluated; `ddskk-engine--annotation' only reads it."
  (setq ddskk-engine--prepared-annotation nil)
  (when (and skk-show-annotation (eq skk-henkan-mode 'active))
    (let ((now (float-time)))
      (cond
       (skk-annotation-first-candidate
        (setq skk-annotation-first-candidate nil
              ddskk-engine--annotation-start now))
       ((and ddskk-engine--annotation-start
             (< (- now ddskk-engine--annotation-start) skk-annotation-delay))
        (setq ddskk-engine--annotation-start now))
       (t (setq ddskk-engine--annotation-start nil)))
      (when-let* ((text (ddskk-engine--annotation-text registration)))
        (setq ddskk-engine--prepared-annotation
              (list text
                    (if ddskk-engine--annotation-start
                        (max 0 (round (* 1000 skk-annotation-delay)))
                      0)
                    ddskk-engine--key-count now))))))

(defun ddskk-engine--annotation ()
  "Return (TEXT . DELAY) of the annotation in the current buffer, or nil.
DELAY is in milliseconds, and what is left of it for a later key that
DDSKK did not get."
  (pcase ddskk-engine--prepared-annotation
    (`(,text ,delay ,count ,time)
     (cons text
           (if (eql count ddskk-engine--key-count)
               delay
             (max 0 (- delay (round (* 1000 (- (float-time) time))))))))))

;;;; Candidate list
;;
;; 一覧のキー（選択、次・前のページ、登録、取消）は DDSKK のループがそのまま
;; 処理する。ここでは、DDSKK が画面に出すものを受け取るだけ。

(defun ddskk-engine--show-list (orig keys candidates)
  "Take the list DDSKK is about to show: KEYS for the first of CANDIDATES.
Return the number of candidates shown.  Call ORIG outside the engine."
  (if (not ddskk-engine--running)
      (funcall orig keys candidates)
    (let ((items (seq-take candidates
                           (min (length keys)
                                skk-henkan-number-to-display-candidates))))
      (setq ddskk-engine--list
            (and items
                 (list :keys (seq-take keys (length items))
                       :items (mapcar #'ddskk-engine--candidate-text items)
                       :rest (- (length candidates) (length items))
                       :more (and skk-current-search-prog-list t))))
      (length items))))

(advice-add 'skk-henkan-show-candidate-subr :around #'ddskk-engine--show-list)

(defun ddskk-engine--decorated (word)
  "Return (TEXT SEPARATOR NOTE) of WORD, a candidate for the list.
As `skk-treat-candidate-appearance-function' wants it, if set.
SEPARATOR and NOTE are nil without an annotation."
  (let ((split (lambda (text)
                 (let ((pair (skk-treat-strip-note-from-word text)))
                   (list (car pair) (and (cdr pair) ";") (cdr pair))))))
    (or (when (skk-check-treat-candidate-appearance-function)
          (condition-case nil
              ;; 返り値は「候補（注釈つきでもよい）」、(候補 . 注釈)、
              ;; (候補 . (セパレータ . 注釈))。
              (pcase (save-match-data
                       (skk-treat-candidate-appearance (copy-sequence word) 'list))
                (`(,text ,separator . ,note) (list text separator note))
                (`(,text . ,(and (pred stringp) note))
                 (list text ";" (string-remove-prefix ";" note)))
                (`(,text) (list text nil nil))
                (text (funcall split text)))
            (error nil)))
        (funcall split word))))

(defun ddskk-engine--candidate-text (candidate)
  "Return CANDIDATE from `skk-henkan-list' as shown in the list.
A Lisp candidate such as (skk-current-date) is shown evaluated, as
DDSKK's own list does; if evaluating fails, it is shown as written.
Its annotation follows (\"巻;まき\"), or only the separator, as
`skk-show-annotation' says."
  (pcase-let ((`(,text ,separator ,note)
               (ddskk-engine--decorated
                (if (consp candidate) (cdr candidate) candidate))))
    (concat (condition-case nil
                (let ((ddskk-engine--display-only t))
                  (substring-no-properties (skk-eval-string text)))
              (error text))
            (and skk-show-annotation separator
                 (substring-no-properties separator))
            (and note
                 (ddskk-engine--show-annotation-p 'list)
                 (ddskk-engine--one-line (ddskk-engine--note-text note))))))

;; DDSKK の不具合を避ける（docs/dev/upstream-bugs.org）。本家が直ったら消す。

(defun ddskk-engine--drop-empty-candidates (&rest _)
  "Drop the candidates for the list whose number conversion gave nothing.
Such as #9 (shogi) for a number without two digits.  DDSKK ends the page
there, so that the candidates after it cannot be selected."
  (when ddskk-engine--running
    (let ((first (1- skk-show-candidates-nth-henkan-char)))
      (setq skk-henkan-list
            (nconc (seq-take skk-henkan-list first)
                   (seq-remove (lambda (c) (null (if (consp c) (cdr c) c)))
                               (nthcdr first skk-henkan-list)))))))

;; 一覧に入るときと、一覧の中で続きを探したとき。
(advice-add 'skk-henkan-show-candidates :before #'ddskk-engine--drop-empty-candidates)
(advice-add 'skk-henkan-list-filter :after #'ddskk-engine--drop-empty-candidates)

(defun ddskk-engine--register-after-candidates (&rest _)
  "Have a word registered though candidates are left learned as itself.
DDSKK leaves `skk-henkan-count' at a candidate of the list, and learns
that one instead of the new word.  Point it after the last candidate, as
when there are none left."
  (when (and ddskk-engine--running
             skk-exit-show-candidates
             (eql skk-henkan-count (cdr skk-exit-show-candidates)))
    (setq skk-henkan-count (length skk-henkan-list))))

(advice-add 'skk-henkan-in-minibuff :before #'ddskk-engine--register-after-candidates)

;;;; Minibuffer
;;
;; 辞書登録（何段でも）、確認、文字コード入力などは Emacs のミニバッファで
;; 動く。一番内側のものを取り出して IME の入力欄に出す。

(defvar ddskk-engine--registration-help nil
  "DDSKK's help for the registration about to start, or nil.")

(defvar-local ddskk-engine--help nil
  "The help to show with this minibuffer, or nil.")

(defun ddskk-engine--note-num-type-info (orig &rest args)
  "Keep the help on number types that ORIG shows in a window.
It is shown with the registration.  Call ORIG with ARGS."
  (if (not ddskk-engine--running)
      (apply orig args)
    (let ((name " *数値変換タイプ*"))
      (when (get-buffer name)
        (kill-buffer name))
      (save-window-excursion
        (save-current-buffer (apply orig args)))
      (when-let* ((buf (get-buffer name)))
        (setq ddskk-engine--registration-help
              (with-current-buffer buf (buffer-string)))
        (kill-buffer buf)))))

(advice-add 'skk-show-num-type-info :around #'ddskk-engine--note-num-type-info)

(defun ddskk-engine--minibuffer-setup ()
  "Attach the help for a registration to its minibuffer."
  (when ddskk-engine--running
    (setq ddskk-engine--help ddskk-engine--registration-help
          ddskk-engine--registration-help nil)))

(add-hook 'minibuffer-setup-hook #'ddskk-engine--minibuffer-setup)

(defun ddskk-engine--minibuffer-message (orig format &rest args)
  "Show a message of the minibuffer ([No match]...) in the IME.
Call ORIG with FORMAT and ARGS outside the engine."
  (if ddskk-engine--running
      (ddskk-engine--set-message (apply #'format-message format args))
    (apply orig format args)))

(advice-add 'minibuffer-message :around #'ddskk-engine--minibuffer-message)

(defun ddskk-engine--minibuffer ()
  "Return the buffer of the minibuffer DDSKK waits in, or nil."
  (when-let* ((window (and ddskk-engine--waiting (active-minibuffer-window))))
    (window-buffer window)))

(defun ddskk-engine--minibuffer-info ()
  "Return what DDSKK asks as a plist for the result, or nil.
That is the innermost minibuffer, or the message of a command that reads
a key itself and shows no candidate list."
  (if-let* ((buffer (ddskk-engine--minibuffer)))
      (with-current-buffer buffer
        (let* ((start (minibuffer-prompt-end))
               (point (max start (point)))
               (before (concat (buffer-substring-no-properties start point)
                               (ddskk-engine--shown-prefix))))
          (list :prompt (substring-no-properties (or (minibuffer-prompt) ""))
                :help ddskk-engine--help
                :text (concat before (buffer-substring-no-properties point (point-max)))
                :cursor (ddskk-engine--utf16-length before))))
    (when (and (eq ddskk-engine--waiting 'event) (not ddskk-engine--list))
      (list :prompt (concat (or ddskk-engine--message "") " ") :text "" :cursor 0))))

;;;; Two keys pressed together (`skk-sticky-key' as a list)
;;
;; DDSKK は 1 つ目のキーの後、`skk-sticky-double-interval' 秒だけ次のキーを
;; 待つ。IME では、待つ間アプリが止まり、次のキーはその後で届く。代わりに、
;; 1 つ目のキーをすぐ処理し、時間内に 2 つ目が来たら 1 つ目を取り消す。

(defvar-local ddskk-engine--chord nil
  "The first key of a possible chord: (CHAR COUNT TIME UNDO), or nil.
UNDO is a function that takes back what CHAR did.")

(defun ddskk-engine--chord-undo (mode prefix point)
  "Return a function to undo the key just processed, or nil if impossible.
MODE, PREFIX and POINT are `skk-henkan-mode', the pending romaji and the
point before it."
  (cond
   ((equal (ddskk-engine--prefix) (char-to-string last-command-event))
    (lambda () (skk-erase-prefix 'clean)))
   ((and (eq mode 'on) (eq skk-henkan-mode 'on) (string-empty-p prefix)
         (string-empty-p (ddskk-engine--prefix))
         (< point (point)))
    (let ((end (point)))
      (lambda () (delete-region point end))))))

(defun ddskk-engine--insert (orig &rest args)
  "Detect the chord of `skk-sticky-key' without waiting.
Call ORIG, `skk-insert' with DDSKK's own detection, with ARGS."
  (if (not (and ddskk-engine--running (consp skk-sticky-key)))
      (apply orig args)
    (pcase-let ((`(,char ,count ,time ,undo) ddskk-engine--chord)
                (key (memq last-command-event skk-sticky-key)))
      (setq ddskk-engine--chord nil)
      (if (and key char
               (not (eq last-command-event char))
               (= ddskk-engine--key-count (1+ count))
               (< (- (float-time) time) skk-sticky-double-interval))
          (progn
            (funcall undo)
            (skk-sticky-set-henkan-point))
        (let ((mode skk-henkan-mode)
              (prefix (ddskk-engine--prefix))
              (point (point)))
          (let ((skk-sticky-key nil))
            (apply orig args))
          (when-let* ((key)
                      (undo (ddskk-engine--chord-undo mode prefix point)))
            (setq ddskk-engine--chord
                  (list last-command-event ddskk-engine--key-count
                        (float-time) undo))))))))

;; DDSKK の advice（待つ方）の外側に付ける。
(with-eval-after-load 'skk-sticky
  (advice-add 'skk-insert :around #'ddskk-engine--insert))

;;;; Undoing a commit
;;
;; `skk-undo-kakutei' と、確定辞書で確定した直後の x は、確定した語を文書から
;; 消して ▼ に戻す。文書を知らないときは、その語がバッファにない（ミニバッファ
;; の中の語は、ミニバッファにある）。

(defvar ddskk-engine--document)         ; ddskk-engine-document.el

(defun ddskk-engine--undo-kakutei (orig &rest args)
  "Call ORIG with ARGS when the committed word can be seen.
Without the document, show why nothing happens."
  (if (or (not ddskk-engine--running) (minibufferp) ddskk-engine--document)
      (apply orig args)
    (skk-message "このアプリでは確定アンドゥできません"
                 "Cannot undo kakutei in this application")))

(advice-add 'skk-undo-kakutei-subr :around #'ddskk-engine--undo-kakutei)

;;;; Romaji in progress

(defun ddskk-engine--finish-romaji ()
  "End the romaji in progress as DDSKK does before a command of another kind.
A pending n becomes ん; anything else is dropped."
  (unless (string-empty-p (ddskk-engine--prefix))
    (skk-kana-cleanup 'force)))

;;;; Distance from the last conversion (skk-study)
;;
;; skk-study は、直前の確定から `skk-study-max-distance' 文字より離れた語を
;; 関連付けない。確定した文字は消しているので、消した分を数えて補う。

(defvar-local ddskk-engine--before-size 0
  "Size of the text in the buffer put there by `ddskk-engine--put-before'.")

(defvar-local ddskk-engine--erased 0
  "Characters erased from the buffer since DDSKK's last conversion.")

(defun ddskk-engine--count-erased ()
  "Note that the buffer is about to be erased."
  (let* ((point (skk-get-last-henkan-datum 'henkan-point))
         (here (and (markerp point) (eq (marker-buffer point) (current-buffer))
                    (> point (point-min)))))
    (setq ddskk-engine--erased
          (if here
              ;; 前に消した後で、新しく変換して確定した。
              (- (point-max) point)
            (+ ddskk-engine--erased
               (- (buffer-size) ddskk-engine--before-size))))))

(defvar skk-study-max-distance)

(defun ddskk-engine--study-distance (buffer)
  "Return how much more than DDSKK sees BUFFER moved since the last conversion."
  (with-current-buffer buffer
    (let ((point (skk-get-last-henkan-datum 'henkan-point)))
      (if (and (markerp point) (eq (marker-buffer point) buffer)
               (= point (point-min)))
          (- ddskk-engine--erased ddskk-engine--before-size)
        0))))

(defun ddskk-engine--study-update (update buffer &rest args)
  "Call UPDATE, `skk-study-update', with BUFFER and ARGS.
Its idea of the distance from the last conversion includes erased text."
  (let ((skk-study-max-distance
         (and skk-study-max-distance
              (- skk-study-max-distance (ddskk-engine--study-distance buffer)))))
    (apply update buffer args)))

(with-eval-after-load 'skk-study
  (advice-add 'skk-study-update :around #'ddskk-engine--study-update))

(provide 'ddskk-engine-adapter)
;;; ddskk-engine-adapter.el ends here
