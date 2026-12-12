;;; ddskk-engine-test.el --- Tests for ddskk-engine.el  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; tests/run-tests.sh から実行する。テスト用辞書（tests/fixtures）を使う。
;;
;; 基準は「通常のバッファで同じキー列を `execute-kbd-macro' した DDSKK の
;; 結果」とし、エンジン経由の結果（確定文字列 + 最後の未確定文字列）が
;; それと一致することを確かめる。エンジンが消費しなかったキーは、簡単な
;; アプリのモデル（文字の挿入・RET・DEL のみ）に渡す。

;;; Code:

(require 'ert)
(require 'ddskk-engine)

(defvar ddskk-engine-test--counter 0)

(defun ddskk-engine-test--forget ()
  "Empty the user dictionary so that earlier tests do not reorder candidates."
  (when (file-exists-p (skk-jisyo))
    (with-current-buffer (skk-get-jisyo-buffer (skk-jisyo) 'nomsg)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (skk-setup-jisyo-buffer)))))

(defun ddskk-engine-test--fresh-context ()
  "Open a new context in latin mode and return its id."
  (ddskk-engine-test--forget)
  (setq ddskk-engine-mode 'latin)
  (let ((id (format "t%d" (cl-incf ddskk-engine-test--counter))))
    (ddskk-engine-open id)
    (ddskk-engine-focus id t)
    id))

(defun ddskk-engine-test--app-key (text event)
  "Return TEXT after an application without an IME received EVENT."
  (cond ((eq event ?\r) (concat text "\n"))
        ((eq event ?\d) (if (string-empty-p text) text (substring text 0 -1)))
        ((and (characterp event) (<= 32 event 126))
         (concat text (string event)))
        (t text)))

(defun ddskk-engine-test--run (keys &optional context)
  "Feed KEYS (a `kbd' string) to the engine.
Return (APP-TEXT LAST-RESULT RESULTS).  APP-TEXT is the document text
after all commits and pass-through keys."
  (let ((context (or context (ddskk-engine-test--fresh-context)))
        (text "")
        results)
    (dolist (event (append (kbd keys) nil))
      (let ((r (ddskk-engine-key context event)))
        (push r results)
        (setq text (if (plist-get r :handled)
                       (concat text (plist-get r :commit))
                     (ddskk-engine-test--app-key text event)))))
    (list text (car results) (nreverse results))))

(defun ddskk-engine-test--engine-view (keys)
  "Return the document text plus the final preedit after KEYS."
  (pcase-let ((`(,text ,last ,_) (ddskk-engine-test--run keys)))
    (concat text (plist-get last :preedit))))

(defun ddskk-engine-test--reference (keys)
  "Return the buffer text plain DDSKK produces for KEYS from latin mode."
  (ddskk-engine-test--forget)
  (with-temp-buffer
    (switch-to-buffer (current-buffer))
    (skk-mode 1)
    (skk-latin-mode 1)
    (condition-case nil
        (execute-kbd-macro (kbd keys))
      (quit nil))
    (concat (buffer-substring-no-properties (point-min) (point-max))
            (if (and (stringp skk-prefix)) skk-prefix ""))))

(defconst ddskk-engine-test--sequences
  '("abc"                                ; E01
    "C-j aiu"                            ; E02
    "C-j Kanji SPC RET"                  ; E03
    "C-j Kanji SPC SPC C-j"
    "C-j KiNInaru"                       ; E04
    "C-j KiXinaru"                       ; E05
    "C-j OkuRu"
    "C-j KaKu"
    "C-j Kanji SPC C-g"                  ; E06
    "C-j Kanji C-g"
    "C-j ka C-l ka"                      ; E07
    "C-j q aiu C-j aiu"
    "C-j kalla xn xx z, z. la , ."       ; E21
    "C-j hhamma"
    "C-j Kanji SPC RET RET"              ; E22
    "C-j Kisha SPC SPC"
    "C-j Kanji"
    "C-j k"
    "C-j Ka DEL DEL"
    "C-j Kanji SPC DEL"
    "C-j nihonn"
    "C-j Kanji SPC nihon")
  "Key sequences whose engine result must match plain DDSKK.")

(ert-deftest ddskk-engine-matches-reference ()
  (dolist (keys ddskk-engine-test--sequences)
    (should (equal (cons keys (ddskk-engine-test--engine-view keys))
                   (cons keys (ddskk-engine-test--reference keys))))))

(ert-deftest ddskk-engine-latin-passes-through ()
  (pcase-let ((`(,text ,_ ,results) (ddskk-engine-test--run "aB C-g RET")))
    (should (equal text "aB\n"))
    (should (cl-notany (lambda (r) (plist-get r :handled)) results))))

(ert-deftest ddskk-engine-cl-consumed-in-latin ()
  ;; ASCII モードの C-l も IME のキー。何も変えないが、アプリには渡さない。
  (pcase-let ((`(,text ,last ,_) (ddskk-engine-test--run "a C-l b")))
    (should (equal text "ab"))
    (should (eq (plist-get last :mode) 'latin)))
  (pcase-let ((`(,_ ,last ,_) (ddskk-engine-test--run "C-l")))
    (should (plist-get last :handled))
    (should (eq (plist-get last :mode) 'latin))))

(ert-deftest ddskk-engine-commit-and-preedit ()
  (pcase-let ((`(,text ,_ ,results) (ddskk-engine-test--run "C-j Kanji SPC nihon")))
    (should (equal text "漢字にほ"))
    (let ((r (nth 6 results)))           ; SPC
      (should (equal (plist-get r :preedit) "▼漢字"))
      (should (equal (plist-get r :commit) "")))
    (let ((r (nth 7 results)))           ; n: kakutei-early commits 漢字
      (should (equal (plist-get r :commit) "漢字"))
      (should (equal (plist-get r :preedit) "n"))
      (should (= (plist-get r :cursor) 1)))
    (should (equal (plist-get (car (last results)) :preedit) "n"))))

(ert-deftest ddskk-engine-idle-control-keys ()
  ;; 日本語モードで未確定がないとき、RET・DEL・TAB・C-g はアプリへ。
  (pcase-let ((`(,text ,last ,results) (ddskk-engine-test--run "C-j a RET a DEL TAB C-g")))
    (should (equal text "あ\n"))          ; 2 つ目の あ はアプリに渡った DEL で消える
    (should (equal (mapcar (lambda (r) (plist-get r :handled)) results)
                   '(t t nil t nil nil nil)))
    (should (not (plist-get last :handled)))
    (should (eq (plist-get last :mode) 'hiragana))))

(ert-deftest ddskk-engine-cj-consumed-in-japanese ()
  (pcase-let ((`(,_ ,last ,_) (ddskk-engine-test--run "C-j C-j")))
    (should (plist-get last :handled))
    (should (eq (plist-get last :mode) 'hiragana))))

(ert-deftest ddskk-engine-modes ()
  (pcase-let ((`(,_ ,_ ,results) (ddskk-engine-test--run "C-j q C-j C-l")))
    (should (equal (mapcar (lambda (r) (plist-get r :mode)) results)
                   '(hiragana katakana hiragana latin)))))

(defconst ddskk-engine-test--list-keys "C-j Kanji SPC SPC SPC SPC SPC"
  "Keys that open the candidate list: 4 candidates inline, then the list.")

(ert-deftest ddskk-engine-candidate-list ()
  ;; 5 回目の SPC で候補一覧。バッファには ▼ だけが残る（DDSKK と同じ）。
  (pcase-let ((`(,text ,last ,_) (ddskk-engine-test--run ddskk-engine-test--list-keys)))
    (should (equal text ""))
    (should (plist-get last :handled))
    (should (equal (plist-get last :preedit) "▼"))
    (should (plist-get last :composing))
    (should (null (plist-get last :error)))
    (let ((list (plist-get last :candidates)))
      (should (equal (plist-get list :keys) '("A" "S" "D" "F" "J" "K" "L")))
      (should (equal (plist-get list :items)
                     '("寛治" "莞爾" "完爾" "完治" "官寺" "換字" "冠辞"))))))

(ert-deftest ddskk-engine-candidate-list-select ()
  ;; 選択キーで確定し、一覧は閉じる。大文字でもよい。
  (dolist (key '("d" "D"))
    (pcase-let ((`(,text ,last ,_)
                 (ddskk-engine-test--run (concat ddskk-engine-test--list-keys " " key))))
      (should (equal text "完爾"))
      (should (equal (plist-get last :preedit) ""))
      (should (not (plist-get last :composing)))
      (should (null (plist-get last :candidates)))
      (should (plist-get last :hide-candidates)))))

(ert-deftest ddskk-engine-candidate-list-learns ()
  ;; 一覧で選んだ候補は DDSKK と同じく個人辞書で先頭に来る。
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run (concat ddskk-engine-test--list-keys " k") c)
    (should (equal (plist-get (cadr (ddskk-engine-test--run "Kanji SPC" c)) :preedit)
                   "▼換字"))))

(ert-deftest ddskk-engine-candidate-list-back ()
  ;; x で一覧の前（▼ の 4 つ目の候補）に戻る。C-g は ▽ に戻る。
  (pcase-let ((`(,_ ,last ,_)
               (ddskk-engine-test--run (concat ddskk-engine-test--list-keys " x"))))
    (should (equal (plist-get last :preedit) "▼感じ"))
    (should (plist-get last :hide-candidates)))
  (pcase-let ((`(,_ ,last ,_)
               (ddskk-engine-test--run (concat ddskk-engine-test--list-keys " C-g"))))
    (should (equal (plist-get last :preedit) "▽かんじ"))
    (should (null (plist-get last :candidates)))))

(ert-deftest ddskk-engine-candidate-list-ignores-other-keys ()
  (pcase-let ((`(,text ,last ,_)
               (ddskk-engine-test--run (concat ddskk-engine-test--list-keys " q RET"))))
    (should (equal text ""))
    (should (plist-get last :handled))
    (should (equal (plist-get last :preedit) "▼"))
    (should (plist-get last :candidates))
    (should (not (plist-get last :hide-candidates)))))

(ert-deftest ddskk-engine-candidate-list-pages ()
  ;; SPC で次のページ（skk-search-katakana のカンジ）、x で前のページ。
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run ddskk-engine-test--list-keys c)
    (let ((list (plist-get (cadr (ddskk-engine-test--run "SPC" c)) :candidates)))
      (should (equal (plist-get list :keys) '("A")))
      (should (equal (plist-get list :items) '("カンジ")))
      (should (= (plist-get list :rest) 0))
      (should (not (plist-get list :more))))
    (let ((list (plist-get (cadr (ddskk-engine-test--run "x" c)) :candidates)))
      (should (equal (car (plist-get list :items)) "寛治"))
      (should (= (plist-get list :rest) 1)))
    (should (equal (car (ddskk-engine-test--run "SPC a" c)) "カンジ"))))

(ert-deftest ddskk-engine-candidate-list-exhausted-is-cancelled ()
  ;; 最後のページで SPC を押すと DDSKK は辞書登録に入る。未対応なので取消す。
  (pcase-let ((`(,text ,last ,_)
               (ddskk-engine-test--run (concat ddskk-engine-test--list-keys " SPC SPC"))))
    (should (equal text ""))
    (should (eq (plist-get last :error) 'interaction-unsupported))
    (should (equal (plist-get last :preedit) ""))
    (should (plist-get last :hide-candidates))
    (should (eq (plist-get last :mode) 'hiragana))))

(ert-deftest ddskk-engine-candidate-list-cancelled-by-focus ()
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run ddskk-engine-test--list-keys c)
    (let ((r (ddskk-engine-focus c nil)))
      (should (equal (plist-get r :preedit) ""))
      (should (plist-get r :hide-candidates)))
    (ddskk-engine-focus c t)
    (should (equal (car (ddskk-engine-test--run "Kanji SPC C-j" c)) "漢字"))))

(ert-deftest ddskk-engine-registration-is-cancelled ()
  ;; 候補（skk-search-katakana によるホゲ）を使い切ると辞書登録（ミニバッファ）
  ;; に入る。未対応なので取消す。
  (pcase-let ((`(,text ,last ,_) (ddskk-engine-test--run "C-j Hoge SPC SPC")))
    (should (eq (plist-get last :error) 'interaction-unsupported))
    (should (equal (plist-get last :preedit) ""))
    (should (equal text ""))))

(ert-deftest ddskk-engine-usable-after-cancel ()
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j Hoge SPC SPC" c)
    (should (equal (car (ddskk-engine-test--run "Kanji SPC C-j" c)) "漢字"))))

(ert-deftest ddskk-engine-global-mode-and-focus ()
  (let ((a (ddskk-engine-test--fresh-context))
        (b (ddskk-engine-test--fresh-context)))
    (ddskk-engine-focus a t)
    (ddskk-engine-test--run "C-j Kan" a)
    ;; b に移ると a の未確定は取消され、モードは引き継がれる。
    (let ((r (ddskk-engine-focus b t)))
      (should (eq (plist-get r :mode) 'hiragana)))
    (should (equal (car (ddskk-engine-test--run "ai" b)) "あい"))
    (let ((r (ddskk-engine-focus a t)))
      (should (equal (plist-get r :preedit) ""))
      (should (eq (plist-get r :mode) 'hiragana)))
    (ddskk-engine-close a)
    (ddskk-engine-close b)))

(ert-deftest ddskk-engine-reset-cancels ()
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j Kanji SPC" c)
    (let ((r (ddskk-engine-reset c)))
      (should (equal (plist-get r :preedit) ""))
      (should (not (plist-get r :composing))))
    (should (equal (car (ddskk-engine-test--run "a" c)) "あ"))))

(ert-deftest ddskk-engine-utf16-cursor ()
  (should (= (ddskk-engine--utf16-length "a𠀋b") 4)))

(provide 'ddskk-engine-test)
;;; ddskk-engine-test.el ends here
