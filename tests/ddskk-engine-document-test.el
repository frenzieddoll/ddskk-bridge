;;; ddskk-engine-document-test.el --- Tests for a known document  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; アプリの文書を知っているときのエンジン（ddskk-engine-document.el）。
;;
;; 基準は「同じ文字の入った普通のバッファで動かした DDSKK」。エンジンの方は、
;; 結果の :commit と :commit-replaces だけを見て文書を書き換えるアプリの
;; モデルを通し、文書が同じになることを確かめる。

;;; Code:

(require 'ert)
(require 'ddskk-engine)
(require 'ddskk-engine-test)

(defvar ddskk-document-test--app nil
  "The document of the application: (BEFORE . AFTER), around the cursor.")

(defun ddskk-document-test--drop (string n from-end)
  "Return STRING without N UTF-16 code units at its start, or FROM-END."
  (while (> n 0)
    (let ((c (aref string (if from-end (1- (length string)) 0))))
      (cl-decf n (if (> c #xFFFF) 2 1))
      (setq string (if from-end (substring string 0 -1) (substring string 1)))))
  (should (= n 0))
  string)

(defun ddskk-document-test--apply (result)
  "Change the document as RESULT says."
  (pcase-let* ((`(,before . ,after) ddskk-document-test--app)
               (`(,drop-before . ,drop-after)
                (or (plist-get result :commit-replaces) '(0 . 0)))
               (text (plist-get result :commit))
               (cursor (plist-get result :commit-cursor))
               (rest (if cursor (ddskk-document-test--drop text cursor nil) "")))
    (setq ddskk-document-test--app
          (cons (concat (ddskk-document-test--drop before drop-before t)
                        (substring text 0 (- (length text) (length rest))))
                (concat rest (ddskk-document-test--drop after drop-after nil))))))

(defun ddskk-document-test--open (before after)
  "Open a context in an application with BEFORE and AFTER the cursor."
  (let ((context (ddskk-engine-test--fresh-context)))
    (setq ddskk-document-test--app (cons before after))
    (should (ddskk-engine-set-document context before after))
    context))

(defun ddskk-document-test--keys (context keys)
  "Feed KEYS to CONTEXT; return (BEFORE PREEDIT AFTER LAST-RESULT)."
  (let (last)
    (dolist (event (ddskk-engine-test--events keys))
      (setq last (ddskk-engine-test--key context event))
      (ddskk-document-test--apply last)
      (should (plist-get last :handled)))
    (list (car ddskk-document-test--app) (plist-get last :preedit)
          (cdr ddskk-document-test--app) last)))

(defun ddskk-document-test--reference (before after keys)
  "Return the text and point of plain DDSKK after KEYS.
KEYS are typed between BEFORE and AFTER, from latin mode."
  (ddskk-engine-test--forget)
  (with-temp-buffer
    (switch-to-buffer (current-buffer))
    (skk-mode 1)
    (skk-latin-mode 1)
    (insert before)
    (save-excursion (insert after))
    (condition-case nil
        (execute-kbd-macro (kbd keys))
      ((quit beginning-of-buffer end-of-buffer) nil))
    (concat (buffer-substring-no-properties (point-min) (point))
            (if (stringp skk-prefix) skk-prefix "")
            "|"
            (buffer-substring-no-properties (point) (point-max)))))

(defun ddskk-document-test--engine (before after keys)
  "Return what `ddskk-document-test--reference' does, through the engine."
  (pcase-let* ((context (ddskk-document-test--open before after))
               (`(,b ,preedit ,a ,last) (ddskk-document-test--keys context keys))
               (rest (ddskk-document-test--drop preedit (plist-get last :cursor) nil)))
    (prog1 (concat b (substring preedit 0 (- (length preedit) (length rest)))
                   "|" rest a)
      (ddskk-engine-close context))))

(defmacro ddskk-document-test--with-undo-key (&rest body)
  "Run BODY with C-^ bound to `skk-undo-kakutei'."
  `(unwind-protect
       (progn
         (keymap-set ddskk-bridge-j-mode-map "C-^" #'skk-undo-kakutei)
         (keymap-set skk-j-mode-map "C-^" #'skk-undo-kakutei)
         ,@body)
     (keymap-unset ddskk-bridge-j-mode-map "C-^" t)
     (keymap-unset skk-j-mode-map "C-^" t)))

(ert-deftest ddskk-document-matches-reference ()
  (ddskk-document-test--with-undo-key
   (let (failed)
     (dolist (around '(("" . "") ("東京へ" . "を見る") ("𠀋お" . "") ("12" . "。\nか")))
       (dolist (keys '("C-j a" "C-j aiu" "C-j k" "C-j ohsaka" "C-j Kanji" "C-j KanjiK"
                       "C-j Kanji SPC" "C-j Kanji SPC RET" "C-j Kanji SPC SPC C-j"
                       "C-j Kanji SPC wo" "C-j Kanji C-g" "C-j Kanji SPC C-g"
                       "C-j Kanji SPC C-g C-g a" "C-j KaKu" "C-j KaKu C-j"
                       "C-j Kanji q" "C-j Kanji l" "C-j Kanji C-j Kanji SPC C-j"
                       "C-j Kanji DEL DEL" "C-j Q C-g" "C-j /abc C-j"
                       ;; 確定の取り消し。
                       "C-j Kanji SPC RET C-^" "C-j Kanji SPC RET C-^ C-j"
                       "C-j Kanji SPC RET C-^ SPC" "C-j Kanji SPC RET wo C-^"
                       "C-j Kanji SPC RET wo C-^ C-j" "C-j Kanji SPC RET wo C-^ C-g"
                       "C-j Kanji SPC RET wo C-^ C-g C-g"
                       "C-j Kanji SPC RET wo C-^ SPC C-j a"
                       "C-j KaKu C-j C-^" "C-j KaKu C-j C-^ C-j"
                       "C-j KaKu C-j wo C-^ C-g" "C-j C-^"))
         (let ((engine (ddskk-document-test--engine (car around) (cdr around) keys))
               (reference (ddskk-document-test--reference
                           (car around) (cdr around) keys)))
           (unless (equal engine reference)
             (push (list around keys engine reference) failed)))))
     (should-not (nreverse failed)))))

(ert-deftest ddskk-document-converts-existing-text ()
  ;; → で、後ろにある文字を読みに入れる。
  (dolist (keys '("C-j Q <right>" "C-j Q <right> C-j" "C-j Q <right> <right> <right>"
                  "C-j Q <right> <right> <right> SPC"
                  "C-j Q <right> <right> <right> SPC RET wo"
                  "C-j Q <right> <right> <right> SPC C-g"
                  "C-j Q <right> <right> <right> C-g"))
    (should (equal (list keys (ddskk-document-test--engine "東京へ" "かんじを見る" keys))
                   (list keys (ddskk-document-test--reference
                               "東京へ" "かんじを見る" keys)))))
  (let ((c (ddskk-document-test--open "東京へ" "かんじを見る")))
    (should (equal (seq-take (ddskk-document-test--keys
                              c "C-j Q <right> <right> <right> SPC RET")
                             3)
                   '("東京へ漢字" "" "を見る")))
    ;; 文書の終わりでは、何もしない。
    (ddskk-document-test--keys c "Q <right> <right> <right> <right> <right>")
    (should (equal (seq-take (ddskk-document-test--keys c "C-j") 3)
                   '("東京へ漢字を見る" "" "")))))

(ert-deftest ddskk-document-edits ()
  (ddskk-document-test--with-undo-key
   (let* ((c (ddskk-document-test--open "東京へ" "見る"))
          (edit (lambda (keys)
                  (let ((r (nth 3 (ddskk-document-test--keys c keys))))
                    (list (plist-get r :commit) (plist-get r :commit-cursor)
                          (plist-get r :commit-replaces) (plist-get r :preedit))))))
     ;; ふつうの入力では、何も消さない。
     (should (equal (funcall edit "C-j Kanji SPC") '("" nil nil "▼漢字")))
     (should (equal (funcall edit "RET") '("漢字" nil nil "")))
     (should (equal (funcall edit "wo") '("を" nil nil "")))
     ;; 取り消した語だけが未確定になり、後の文字は文書に残る。
     (let ((r (funcall edit "C-^")))
       (should (equal (car r) "を"))
       (should (equal (cadr r) 0))
       (should (equal (nth 2 r) '(3 . 0)))
       (should (string-prefix-p "▼" (nth 3 r))))
     (should (equal (cdr ddskk-document-test--app) "を見る")))))

(ert-deftest ddskk-document-cancel-restores ()
  ;; 外からの取消（フォーカス喪失、reset）は、取り消した確定を失わせない。
  (ddskk-document-test--with-undo-key
   (dolist (leave (list (lambda (c) (ddskk-engine-focus c nil))
                        #'ddskk-engine-reset))
     (dolist (keys '("C-^" "C-^ C-g" "C-^ SPC" "Q <right>" "Hoge SPC SPC Ka" "Kanji SPC"))
       (let ((c (ddskk-document-test--open "東京へ" "見る")) r)
         (ddskk-document-test--keys c "C-j Kanji SPC RET wo")
         (ddskk-document-test--keys c keys)
         (setq r (funcall leave c))
         (ddskk-document-test--apply r)
         (should (equal (list keys ddskk-document-test--app)
                        (list keys '("東京へ漢字を" . "見る"))))
         (should-not (plist-get r :composing))
         (should (equal (plist-get r :preedit) ""))
         (ddskk-engine-close c))))))

(ert-deftest ddskk-document-registration ()
  ;; 登録の間、文書はそのまま。登録した語は正しいところに入る。
  (let ((c (ddskk-document-test--open "東京へ" "見る")))
    (should (equal (seq-take (ddskk-document-test--keys c "C-j Hoge SPC SPC a") 3)
                   '("東京へ" "▼ホゲ" "見る")))
    (should (equal (seq-take (ddskk-document-test--keys c "RET") 3)
                   '("東京へあ" "" "見る")))))

(ert-deftest ddskk-document-same-text-keeps-undo ()
  ;; アプリが同じ文書をもう一度知らせても、取り消せる。違えば取り消さない。
  (ddskk-document-test--with-undo-key
   (dolist (case '(("東京へ漢字を" "見る" t) ("漢字を" "" t) ("前の行\n東京へ漢字を" "見るよ" t)
                   ("東京へ漢字" "を見る" nil) ("" "" nil) ("大阪" "見る" nil)))
     (pcase-let ((`(,before ,after ,undo) case)
                 (c (ddskk-document-test--open "東京へ" "見る")))
       (ddskk-document-test--keys c "C-j Kanji SPC RET wo")
       (should (ddskk-engine-set-document c before after))
       (setq ddskk-document-test--app (cons before after))
       (let ((r (ddskk-engine-key c ?\C-^)))
         (should (equal (list case (string-prefix-p "▼" (plist-get r :preedit)))
                        (list case undo)))
         (unless undo
           (should (equal (plist-get r :commit) ""))))
       (ddskk-engine-close c)))))

(ert-deftest ddskk-document-forgotten ()
  ;; 文書が分からなくなったら、何も消さない、前からの動きに戻る。
  (ddskk-document-test--with-undo-key
   (dolist (forget (list (lambda (c) (ddskk-engine-set-document c nil))
                         (lambda (c) (ddskk-engine-focus c nil) (ddskk-engine-focus c t))
                         (lambda (c) (ddskk-engine-key c ?i t))))
     (let ((c (ddskk-document-test--open "東京へ" "見る")))
       (ddskk-document-test--keys c "C-j Kanji SPC RET wo")
       (funcall forget c)
       (should (equal (car (ddskk-engine-test--run "C-^ C-g Kanji SPC RET a" c)) "漢字あ"))
       (dolist (r (nth 2 (ddskk-engine-test--run "C-^ C-g KaKu C-j" c)))
         (should-not (plist-get r :commit-replaces)))
       (ddskk-engine-close c)))
   ;; 変換の途中でも、未確定は残る。
   (let ((c (ddskk-document-test--open "東京へ" "見る")))
     (ddskk-document-test--keys c "C-j Kanji SPC")
     (should-not (ddskk-engine-set-document c nil))
     (let ((r (ddskk-engine-test--run "RET" c)))
       (should (equal (car r) "漢字"))
       (should-not (plist-get (cadr r) :commit-replaces))))))

(ert-deftest ddskk-document-ignored-while-composing ()
  (let ((c (ddskk-document-test--open "東京へ" "見る")))
    (ddskk-document-test--keys c "C-j Kanji")
    (ddskk-engine-set-document c "別の文書" "")
    (should (equal (seq-take (ddskk-document-test--keys c "SPC RET") 3)
                   '("東京へ漢字" "" "見る")))))

(ert-deftest ddskk-document-selection ()
  ;; 選択範囲を括弧で囲む（`skk-use-auto-enclose-pair-of-region'）。
  (ddskk-engine-test--with ((skk-auto-insert-paren t)
                            (skk-use-auto-enclose-pair-of-region t)
                            (transient-mark-mode t))
    (let ((c (ddskk-engine-test--fresh-context)))
      (ddskk-engine-key c ?\C-j)
      (should (ddskk-engine-set-document c "東京" "へ" "タワー"))
      (let ((r (ddskk-engine-key c ?\[)))
        (should (equal (plist-get r :commit) "「タワー」"))
        ;; 選択範囲そのものは、数に入らない。
        (should-not (plist-get r :commit-replaces))))))

(ert-deftest ddskk-document-stays-small ()
  (let ((c (ddskk-document-test--open "" "見る")))
    (ddskk-engine-key c ?\C-j)
    (dotimes (_ (* 5 ddskk-engine-document-limit))
      (ddskk-document-test--apply (ddskk-engine-key c ?a)))
    (should (= (length (car ddskk-document-test--app)) (* 5 ddskk-engine-document-limit)))
    (should (equal (cdr ddskk-document-test--app) "見る"))
    (with-current-buffer (ddskk-engine--buffer c)
      (should (<= (buffer-size) (+ 2 (* 2 ddskk-engine-document-limit)))))))

(ert-deftest ddskk-document-unknown-by-default ()
  (let ((r (nth 2 (ddskk-engine-test--run "C-j Kanji SPC RET KaKu C-j Hoge C-g"))))
    (should-not (seq-some (lambda (x) (plist-get x :commit-replaces)) r))))

(ert-deftest ddskk-document-kakutei-jisyo-undo ()
  ;; 確定辞書で確定した直後の x は、確定を取り消して次の候補を出す。
  (let ((file (make-temp-file "ddskk-kakutei-jisyo")))
    (unwind-protect
        (progn
          ;; 英語版の Windows では、指定しないと文字コードを尋ねられて止まる。
          (let ((coding-system-for-write 'utf-8))
            (with-temp-file file
              (insert ";; okuri-ari entries.\n;; okuri-nasi entries.\nかんじ /漢字/\n")))
          (ddskk-engine-test--with ((skk-kakutei-jisyo (cons file 'utf-8)))
            (setq skk-kakutei-jisyo-cache-buffer-alist nil)
            (pcase-dolist (`(,keys ,expected)
                           '(("Kanji SPC x" ("前" "▼幹事" "後"))
                             ("Kanji SPC x x" ("前" "▼漢字" "後"))
                             ("Kanji SPC x C-g" ("前" "▽かんじ" "後"))
                             ("Kanji SPC x SPC RET" ("前監事" "" "後"))))
              (let ((c (ddskk-document-test--open "前" "後")))
                (should (equal (cons keys (butlast (ddskk-document-test--keys
                                                    c (concat "C-j " keys))))
                               (cons keys expected)))
                (ddskk-engine-close c)))
            ;; 辞書登録のミニバッファの中では、文書を知らなくても取り消せる。
            (ddskk-document-test--with-undo-key
             (ddskk-engine-test--should-match-ddskk "Hoge KaKu C-j C-^ C-j RET"))
            ;; 文書を知らなければ、取り消せないと知らせるだけ。
            (pcase-let ((`(,text ,last ,_)
                         (ddskk-engine-test--run "C-j Kanji SPC x a")))
              (should (equal text "漢字あ"))
              (should-not (plist-get last :composing)))))
      (setq skk-kakutei-jisyo-cache-buffer-alist nil)
      (delete-file file))))

(provide 'ddskk-engine-document-test)
;;; ddskk-engine-document-test.el ends here
