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

(defvar skk-study-alist)
(defvar skk-study-data-ring)
(defvar skk-study-search-times)

(defmacro ddskk-engine-test--with (bindings &rest body)
  "Run BODY with BINDINGS, as in `let*', of global variables.
A `let' would not reach the thread that runs DDSKK."
  (declare (indent 1))
  `(cl-letf* ,(mapcar (lambda (b) `((default-value ',(car b)) ,(cadr b))) bindings)
             ,@body))

(defun ddskk-engine-test--forget ()
  "Empty the user dictionary so that earlier tests do not reorder candidates."
  ;; 読み込まれていれば、skk-study の記録も（ddskk-dependencies-test.el が読み込む）。
  (when (featurep 'skk-study)
    (setq skk-study-alist (copy-tree '(("general" . ((okuri-ari) (okuri-nasi)))))
          skk-study-data-ring (make-ring skk-study-search-times))
    ;; 空だと、確定の取り消しがエラーになる（docs/dev/upstream-bugs.org）。
    (ring-insert skk-study-data-ring (cons "" "")))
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
  (cond ((memq event '(?\r return)) (concat text "\n"))
        ((eq event ?\d) (if (string-empty-p text) text (substring text 0 -1)))
        ((and (characterp event) (<= 32 event 126))
         (concat text (string event)))
        (t text)))

(defun ddskk-engine-test--events (keys)
  "Return the events of KEYS (a `kbd' string) as the IME sends them.
RET is the Enter key, <return>; Ctrl+M has to be given as an event."
  (mapcar (lambda (event) (if (eq event ?\r) 'return event))
          (kbd keys)))

(defvar ddskk-engine-test--clipboard nil
  "The clipboard text the test frontend gives when a key asks for it.")

(defun ddskk-engine-test--key (context event)
  "Process EVENT in CONTEXT as a frontend does, pasting if asked."
  (let ((r (ddskk-engine-key context event)))
    (if (and (plist-get r :paste) ddskk-engine-test--clipboard)
        (ddskk-engine-paste context ddskk-engine-test--clipboard)
      r)))

(defun ddskk-engine-test--run (keys &optional context)
  "Feed KEYS (a `kbd' string) to the engine.
Return (APP-TEXT LAST-RESULT RESULTS).  APP-TEXT is the document text
after all commits and pass-through keys."
  (let ((context (or context (ddskk-engine-test--fresh-context)))
        (text "")
        results)
    (dolist (event (ddskk-engine-test--events keys))
      (let ((r (ddskk-engine-test--key context event)))
        (push r results)
        ;; 渡されなかったキーも、先に確定があればそれを挿入してからアプリへ。
        (setq text (concat text (plist-get r :commit)))
        (unless (plist-get r :handled)
          (setq text (ddskk-engine-test--app-key text event)))))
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
    ;; テスト用の個人設定は C-l を IME の keymap に割り当てている。
    (let ((old (keymap-global-lookup "C-l")))
      (unwind-protect
          (progn
            (keymap-global-set "C-l" #'skk-latin-mode)
            (condition-case nil
                (execute-kbd-macro (kbd keys))
              (quit nil)))
        (keymap-global-set "C-l" old)))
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

;;;; 対話を含むキー列を、本物の DDSKK と比べる
;;
;; 基準は、普通のバッファとミニバッファで、キー列を 1 つのマクロとして動かした
;; DDSKK（エンジンは関わらない）。文書と個人辞書の両方が同じになること。

(defun ddskk-engine-test--jisyo ()
  "Return the contents of the personal dictionary."
  (with-current-buffer (skk-get-jisyo-buffer (skk-jisyo) 'nomsg)
    (buffer-substring-no-properties (point-min) (point-max))))

(defconst ddskk-engine-test--interactive-sequences
  '(;; ▽ を消しても DDSKK が変換中のままのとき（無作為の比較で見つけた）
    "a l Q DEL C-j ki" "a l Q DEL ki C-g a"
    ;; 辞書登録
    "Hoge SPC SPC Kanji SPC RET RET a"
    "Hoge SPC SPC Fuga SPC SPC Piyo SPC SPC ka RET a RET i RET"
    "Hoge SPC SPC C-g C-g C-g a"
    "Hoge SPC SPC RET C-g C-g a"
    "Hoge SPC SPC Kanji C-g C-g C-g C-g a"
    "Hoge SPC SPC Kanji SPC C-g C-g C-g C-g C-g a"
    "Hoge SPC SPC ka <left> ki <end> ku <home> <right> DEL RET"
    "Hoge SPC SPC kan DEL i RET"
    "Hoge SPC SPC kak RET"
    "Hoge SPC SPC n RET"
    "Hoge SPC SPC C-l abc C-j a RET"
    "Hoge SPC SPC q aiu RET"
    "Hoge SPC SPC Kanji SPC SPC SPC SPC SPC d RET"
    "Hoge SPC SPC Kanji SPC SPC SPC SPC SPC SPC SPC ka RET RET"
    "SoRu SPC so RET"
    "TobidaSu tobida RET"
    "Q2hoge SPC SPC #1 ka RET"
    "Q2hoge SPC SPC C-l #1x RET"
    ;; 候補一覧
    "Kanji SPC SPC SPC SPC SPC d"
    "Kanji SPC SPC SPC SPC SPC SPC a"
    "Kanji SPC SPC SPC SPC SPC SPC x a"
    "Kanji SPC SPC SPC SPC SPC x x C-j"
    "Kanji SPC SPC SPC SPC SPC DEL C-j"
    "Kanji SPC SPC SPC SPC SPC C-g C-g a"
    "Kanji SPC SPC SPC SPC SPC SPC SPC C-g a"
    "Kanji SPC SPC SPC SPC SPC SPC SPC C-g C-g C-g a"
    "Kanji SPC SPC SPC SPC SPC SPC SPC aka RET Kanji SPC RET"
    "Kanji SPC SPC SPC SPC SPC 9 z d"
    "Kanji SPC SPC SPC SPC SPC ^ d"
    ;; 確認
    "Kanji SPC X yes RET a"
    "Kanji SPC X no RET C-j a"
    "Kanji SPC X C-g C-j a"
    "Kanji SPC X ye C-g C-g C-g a"
    ;; 補完、接頭辞・接尾辞、英字の変換
    "Kan TAB C-j a"
    "Kanji SPC > te SPC C-g C-g C-g a"
    "/ abc SPC SPC ka RET"
    ;; 文字コード入力
    "\\ 3021 RET a"
    "\\ C-g a")
  "Key sequences, from hiragana mode, in which DDSKK asks for input.
They must end with nothing being asked.")

(defun ddskk-engine-test--reference-and-jisyo (keys)
  "Return what plain DDSKK makes of KEYS: (TEXT . DICTIONARY)."
  (let ((noninteractive nil)  ; 1 キーの確認は、--batch のままだと 1 行を読む。
        ;; マクロは、エラーと C-g で全体が終わる。手で打ったときのように続ける。
        (go-on (lambda (orig &rest args)
                 (condition-case nil (apply orig args) ((quit error) nil)))))
    (advice-add 'command-execute :around go-on)
    (unwind-protect
        (let ((text (ddskk-engine-test--reference keys)))
          (cons text (ddskk-engine-test--jisyo)))
      (advice-remove 'command-execute go-on))))

(defun ddskk-engine-test--view-and-jisyo (keys)
  "Return what the engine makes of KEYS: (TEXT . DICTIONARY)."
  (let ((text (ddskk-engine-test--engine-view keys)))
    (cons text (ddskk-engine-test--jisyo))))

(defun ddskk-engine-test--should-match-ddskk (keys)
  "Check that KEYS, from hiragana mode, do the same as in plain DDSKK."
  (let ((keys (concat "C-j " keys)))
    (should (equal (cons keys (ddskk-engine-test--view-and-jisyo keys))
                   (cons keys (ddskk-engine-test--reference-and-jisyo keys))))
    (should (equal (list keys nil nil)
                   (list keys (active-minibuffer-window) ddskk-engine--waiting)))))

(ert-deftest ddskk-engine-interaction-matches-ddskk ()
  (dolist (keys ddskk-engine-test--interactive-sequences)
    (ddskk-engine-test--should-match-ddskk keys))
  (ddskk-engine-test--with ((skk-egg-like-newline nil))
    (dolist (keys '("Hoge SPC SPC Fuga RET"
                    "Hoge SPC SPC Kanji SPC RET"
                    "Hoge SPC SPC Kanji SPC SPC SPC SPC SPC d RET"))
      (ddskk-engine-test--should-match-ddskk keys)))
  ;; 登録の終わりの、送り仮名の確認。
  (ddskk-engine-test--with ((skk-check-okurigana-on-touroku 'ask))
    (dolist (answer '("y" "n" "z y" "C-g C-g C-g"))
      (ddskk-engine-test--should-match-ddskk
       (concat "TobidaSu tobidasu RET " answer " a"))))
  (ddskk-engine-test--with ((skk-show-candidates-nth-henkan-char 2))
    (dolist (keys '("Kanji SPC SPC a" "Kanji SPC SPC x C-j"
                    "Kanji SPC SPC SPC x s"))
      (ddskk-engine-test--should-match-ddskk keys))))

(ert-deftest ddskk-engine-latin-passes-through ()
  (pcase-let ((`(,text ,_ ,results) (ddskk-engine-test--run "aB C-g RET")))
    (should (equal text "aB\n"))
    (should (cl-notany (lambda (r) (plist-get r :handled)) results))))

(ert-deftest ddskk-engine-cl-consumed-in-latin ()
  ;; 個人設定（examples/user-init.el）で割り当てた C-l は、ASCII でも IME のキー。何も変えないが、アプリには渡さない。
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

;;;; 外の辞書

(defun ddskk-engine-test--write-cdb (file entries)
  "Write ENTRIES, an alist of unibyte strings, to FILE as a CDB."
  (let* ((num (lambda (n) (unibyte-string (logand n 255) (logand (ash n -8) 255)
                                          (logand (ash n -16) 255) (logand (ash n -24) 255))))
         (tables (make-vector 256 nil))
         (position 2048)
         (records "") (header "") (hashes ""))
    (pcase-dolist (`(,key . ,value) entries)
      (let ((hash 5381))
        (seq-doseq (c key)
          (setq hash (logand (logxor (+ (ash hash 5) hash) c) #xffffffff)))
        (push (cons hash position) (aref tables (logand hash 255)))
        (let ((record (concat (funcall num (length key)) (funcall num (length value)) key value)))
          (setq records (concat records record)
                position (+ position (length record))))))
    (seq-doseq (table tables)
      (let* ((size (* 2 (length table)))
             (slots (make-vector size '(0 . 0))))
        (setq header (concat header (funcall num (+ position (length hashes))) (funcall num size)))
        (dolist (entry table)
          (let ((i (mod (ash (car entry) -8) size)))
            (while (/= 0 (cdr (aref slots i)))
              (setq i (mod (1+ i) size)))
            (aset slots i entry)))
        (seq-doseq (slot slots)
          (setq hashes (concat hashes (funcall num (car slot)) (funcall num (cdr slot)))))))
    (let ((coding-system-for-write 'no-conversion))
      (write-region (concat header records hashes) nil file nil 'quiet))))

(ert-deftest ddskk-engine-cdb-jisyo ()
  (let ((file (make-temp-file "ddskk-bridge" nil ".cdb")))
    (unwind-protect
        (ddskk-engine-test--with ((skk-cdb-large-jisyo file))
          (ddskk-engine-test--write-cdb
           file (mapcar (lambda (e) (cons (encode-coding-string (car e) 'euc-jp)
                                          (encode-coding-string (cdr e) 'euc-jp)))
                        '(("すし" . "/鮨/寿司/") ("てんぷら" . "/天麩羅/"))))
          (should (equal (plist-get (cadr (ddskk-engine-test--run "C-j Susi SPC SPC")) :preedit)
                         "▼寿司"))
          (should (equal (plist-get (cadr (ddskk-engine-test--run "C-j Tenpura SPC")) :preedit)
                         "▼天麩羅")))
      (when (fboundp 'cdb-uninit) (ignore-errors (cdb-uninit file)))
      (ignore-errors (delete-file file)))))

(ert-deftest ddskk-engine-skkserv ()
  ;; この Emacs の中で動かす辞書サーバーで、変換と補完。
  (require 'skk-server)
  (require 'skk-server-completion)
  (let* ((entries '(("さーば" . "/鯖/") ("さーばてすと" . "/試験/")))
         (server (make-network-process
                  :name "ddskk-bridge-test-skkserv" :server t :host "127.0.0.1" :service t
                  :family 'ipv4 :coding 'euc-jp :noquery t
                  :filter
                  (lambda (process request)
                    (when (string-match "\\`\\([14]\\)\\([^ ]+\\) " request)
                      (let* ((key (match-string 2 request))
                             (reply (if (equal (match-string 1 request) "1")
                                        (cdr (assoc key entries))
                                      (concat "/" (mapconcat #'car (seq-filter (lambda (e) (string-prefix-p key (car e))) entries) "/") "/"))))
                        (process-send-string process
                                             (if reply (concat "1" reply "\n") (concat "4" key " \n")))))))))
    ;; DDSKK のスレッドが待つ間、メインスレッドは止まっている。
    (set-process-thread server nil)
    (ddskk-engine-test--with (
                              (skk-server-host "127.0.0.1")
                              (skk-server-portnum (process-contact server :service))
                              (skk-servers-list nil)
                              (skk-server-report-response nil)
                              (skkserv-process nil)
                              (skk-completion-prog-list (append skk-completion-prog-list
                                                                '((skk-comp-by-server-completion)))))
      (unwind-protect
          (progn
            (should (equal (plist-get (cadr (ddskk-engine-test--run "C-j Sa-ba SPC")) :preedit)
                           "▼鯖"))
            (should (equal (plist-get (cadr (ddskk-engine-test--run "C-j Sa- TAB TAB")) :preedit)
                           "▽さーばてすと")))
        (when (processp skkserv-process) (delete-process skkserv-process))
        (delete-process server)))))

(ert-deftest ddskk-engine-tankan-by-strokes ()
  ;; 総画数による単漢字変換。同じ画数の中の順は環境で変わる。
  (ddskk-engine-test--with ((skk-search-prog-list
                             (cons '(skk-tankan-search 'skk-search-jisyo-file skk-large-jisyo 10000)
                                   skk-search-prog-list)))
    (let ((last (cadr (ddskk-engine-test--run "C-j Q4@ SPC"))))
      (should (string-match "\\`▼\\(\\cC\\)\\'" (plist-get last :preedit)))
      (should (= 4 (nth 2 (skk-tankan-get-char-data
                           (string-to-char (match-string 1 (plist-get last :preedit))))))))))

(ert-deftest ddskk-engine-messages ()
  (let ((says (lambda (keys) (plist-get (cadr (ddskk-engine-test--run keys)) :message))))
    (should-not (funcall says "C-j Kanji SPC"))
    (should (equal (funcall says "C-j KanjiK SPC") "No okurigana!"))
    (should-not (funcall says "C-j KanjiK SPC C-g"))
    ;; 辞書の読み込みと Emacs の警告は、キーへの返事ではない。
    (cl-letf (((symbol-function 'skk-previous-candidate)
               (lambda (&rest _)
                 (interactive)
                 (display-warning 'test "a warning"))))
      (should-not (funcall says "C-j Kanji SPC x")))
    ;; 空のメッセージは消す。改行は空白にする。
    (let ((ddskk-engine--message nil)
          (ddskk-engine--catch-messages t))
      (message "a\nb")
      (should (equal ddskk-engine--message "a b"))
      (message "")
      (should-not ddskk-engine--message)
      (message "%s" (make-string 500 ?x))
      (should (<= (length ddskk-engine--message) 200)))
    ;; キーを動かしていないときのものは拾わない。
    (message "outside")
    (should-not ddskk-engine--message)))

(ert-deftest ddskk-engine-annotation-delay ()
  ;; 候補が `skk-annotation-delay' の間とどまるまで待ち、その後の候補では待たない。
  (let ((skk-show-annotation t)
        (skk-annotation-delay 0.2)
        (delay (lambda (context keys)
                 (cdr (plist-get (cadr (ddskk-engine-test--run keys context)) :annotation)))))
    (ddskk-engine-test--forget)
    (let ((context (ddskk-engine-test--fresh-context)))
      (should (equal (funcall delay context "C-j Kann SPC") 200))
      ;; 待つ間に次の候補へ進めば、待ち直す。
      (should (equal (funcall delay context "SPC") 200))
      (sleep-for 0.25)
      (should (equal (funcall delay context "x") 0))
      (should (equal (funcall delay context "SPC") 0))
      ;; 次の変換では、また待つ。
      (should (equal (funcall delay context "C-g C-g C-g Kann SPC") 200)))))

(ert-deftest ddskk-engine-annotation-copy ()
  (let* ((skk-show-annotation t)
         (copied nil)
         (ddskk-engine-copy-function (lambda (text) (push text copied)))
         (run (lambda (keys)
                (ddskk-engine-test--forget)
                (setq copied nil)
                (let ((r (cadr (ddskk-engine-test--run keys))))
                  (list copied (plist-get r :preedit) (plist-get r :message))))))
    (dolist (key '("C-c" "C-w"))
      (should (equal (funcall run (concat "C-j Kann SPC " key))
                     '(("金属の容器") "▼缶" "Copying the current note...done"))))
    ;; DDSKK の変数で変えたキーでも。
    (ddskk-engine-test--with ((skk-annotation-copy-key "\C-y"))
      (should (equal (car (funcall run "C-j Kann SPC C-y")) '("金属の容器"))))
    ;; コピーできない環境では、したことにしない。
    (let ((ddskk-engine-copy-function nil))
      (should (equal (funcall run "C-j Kann SPC C-c") '(nil "▼缶" nil))))
    ;; 注釈がなければ何もしない。
    (should (equal (funcall run "C-j Kanji SPC C-c") '(nil "▼漢字" nil)))
    (should (equal (funcall run "C-j Kann C-c") '(nil "▽かん" nil)))
    (setq skk-show-annotation nil)
    (should (equal (funcall run "C-j Kann SPC C-c") '(nil "▼缶" nil)))))

(ert-deftest ddskk-engine-completion-continues ()
  ;; 補完の直後の . と , は次・前の補完（`last-command' で決まる）。
  (let ((c (ddskk-engine-test--fresh-context))
        (preedit (lambda (r) (plist-get (cadr r) :preedit))))
    (ddskk-engine-test--run "C-j" c)
    (with-current-buffer (skk-get-jisyo-buffer (skk-jisyo) 'nomsg)
      (let ((inhibit-read-only t))
        (goto-char skk-okuri-nasi-min)
        (insert "\nきかい /機械/\nきかん /期間/")))
    (should (equal (funcall preedit (ddskk-engine-test--run "Kika TAB" c)) "▽きかい"))
    (should (equal (funcall preedit (ddskk-engine-test--run "." c)) "▽きかん"))
    (should (equal (funcall preedit (ddskk-engine-test--run "," c)) "▽きかい"))
    (should (equal (funcall preedit (ddskk-engine-test--run "TAB" c)) "▽きかん"))
    ;; カーソルを動かした後の . は句点。
    (should (equal (funcall preedit (ddskk-engine-test--run "<left> <end>" c)) "▽きかん"))
    (should-not (equal (funcall preedit (ddskk-engine-test--run "," c)) "▽きかい"))))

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

(ert-deftest ddskk-engine-candidate-text-evaluates-lisp ()
  ;; DDSKK の候補一覧と同じく、S式の候補は評価した結果を出す。
  (should (equal (ddskk-engine--candidate-text "(concat \"今日\" \"は\")") "今日は"))
  (should (equal (ddskk-engine--candidate-text "漢字;注釈") "漢字"))
  ;; 評価に失敗したら書かれたまま出す。
  (should (equal (ddskk-engine--candidate-text "(error \"x\")") "(error \"x\")"))
  ;; 数値変換の候補 (元 . 変換後) は変換後を出す。
  (should (equal (ddskk-engine--candidate-text '("#1" . "1")) "1")))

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

(ert-deftest ddskk-engine-candidate-list-exhausted-registers ()
  ;; 最後のページで SPC を押すと DDSKK と同じく辞書登録に入る。何も登録
  ;; せずに C-g で戻ると、最後に見せたページに戻る。
  (let ((c (ddskk-engine-test--fresh-context)))
    (let ((last (cadr (ddskk-engine-test--run (concat ddskk-engine-test--list-keys " SPC SPC") c))))
      (should (equal (plist-get (plist-get last :registration) :prompt) "[辞書登録] かんじ: "))
      (should (plist-get last :hide-candidates)))
    (let ((last (cadr (ddskk-engine-test--run "C-g" c))))
      (should (plist-get last :hide-registration))
      (should (equal (plist-get (plist-get last :candidates) :items) '("カンジ"))))))

(ert-deftest ddskk-engine-candidate-list-forced-registration ()
  ;; 一覧で . を押すと、候補が残っていても DDSKK と同じく辞書登録に入る。
  (let* ((c (ddskk-engine-test--fresh-context))
         (last (cadr (ddskk-engine-test--run (concat ddskk-engine-test--list-keys " .") c))))
    (should (equal (plist-get (plist-get last :registration) :prompt) "[辞書登録] かんじ: "))
    (should (plist-get last :hide-candidates))
    ;; 空の登録と C-g では、見ていたページに戻る。一覧はそのまま使える。
    (dolist (key '("RET" ". C-g"))
      (setq last (cadr (ddskk-engine-test--run key c)))
      (should (plist-get last :hide-registration))
      (should (equal (car (plist-get (plist-get last :candidates) :items)) "寛治")))
    ;; 登録した語で確定し、次からその語が先頭に来る。
    (should (equal (car (ddskk-engine-test--run ". tesuto RET" c)) "てすと"))
    (should (equal (plist-get (cadr (ddskk-engine-test--run "Kanji SPC" c)) :preedit)
                   "▼てすと"))))

(ert-deftest ddskk-engine-candidate-list-decorated ()
  ;; 候補の装飾の関数は、一覧では LISTING-P を non-nil にして呼ぶ。
  (dolist (f (list (lambda (c listing) (concat (if listing "L" "I") c))
                   (lambda (c _) (cons (concat "L" (car (split-string c ";"))) ";注"))
                   (lambda (c _) (cons (concat "L" (car (split-string c ";"))) '("≒" . "注")))))
    (ddskk-engine-test--with ((skk-treat-candidate-appearance-function f))
      (should (equal (ddskk-engine--candidate-text "漢字;注釈") "L漢字"))
      (should (equal (ddskk-engine--candidate-text '("#1" . "1")) "L1"))))
  ;; 関数が失敗したら装飾しない。確定する文字には付かない。
  (ddskk-engine-test--with ((skk-treat-candidate-appearance-function (lambda (&rest _) (error "x"))))
    (should (equal (ddskk-engine--candidate-text "漢字;注釈") "漢字")))
  (ddskk-engine-test--with ((skk-treat-candidate-appearance-function
                             (lambda (c listing) (if listing (concat "L" c) c))))
    (pcase-let ((`(,text ,_ ,results)
                 (ddskk-engine-test--run (concat ddskk-engine-test--list-keys " d"))))
      (should (equal text "完爾"))
      (should (cl-some (lambda (r)
                         (equal (car (plist-get (plist-get r :candidates) :items)) "L寛治"))
                       results)))))

(ert-deftest ddskk-engine-candidate-list-cancelled-by-focus ()
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run ddskk-engine-test--list-keys c)
    (let ((r (ddskk-engine-focus c nil)))
      (should (equal (plist-get r :preedit) ""))
      (should (plist-get r :hide-candidates)))
    (ddskk-engine-focus c t)
    (should (equal (car (ddskk-engine-test--run "Kanji SPC C-j" c)) "漢字"))))

(defun ddskk-engine-test--registration (result)
  "Return (PROMPT TEXT CURSOR) of the registration in RESULT, or nil."
  (when-let* ((r (plist-get result :registration)))
    (list (plist-get r :prompt) (plist-get r :text) (plist-get r :cursor))))

(ert-deftest ddskk-engine-registration ()
  ;; 候補（skk-search-katakana によるホゲ）を使い切ると辞書登録。登録欄では
  ;; 普通に変換でき、RET で登録する。登録した語で確定する。テストの設定は
  ;; `skk-egg-like-newline' が t なので、変換中の RET は確定だけ（DDSKK と同じ）。
  (let ((c (ddskk-engine-test--fresh-context)))
    (let ((last (cadr (ddskk-engine-test--run "C-j Hoge SPC SPC" c))))
      (should (equal (ddskk-engine-test--registration last)
                     '("[辞書登録] ほげ: " "" 0)))
      (should (plist-get last :composing))
      (should (plist-get last :handled)))
    (pcase-let ((`(,text ,last ,_) (ddskk-engine-test--run "Kanji SPC" c)))
      (should (equal text ""))
      (should (equal (ddskk-engine-test--registration last)
                     '("[辞書登録] ほげ: " "▼漢字" 3))))
    (pcase-let ((`(,text ,last ,_) (ddskk-engine-test--run "RET" c)))
      (should (equal text ""))
      (should (equal (ddskk-engine-test--registration last)
                     '("[辞書登録] ほげ: " "漢字" 2))))
    (pcase-let ((`(,text ,last ,_) (ddskk-engine-test--run "RET" c)))
      (should (equal text "漢字"))
      (should (null (plist-get last :registration)))
      (should (plist-get last :hide-registration))
      (should (not (plist-get last :composing))))
    ;; 登録した語は次から先頭の候補になる。
    (should (equal (plist-get (cadr (ddskk-engine-test--run "Hoge SPC" c)) :preedit)
                   "▼漢字"))))

(ert-deftest ddskk-engine-registration-ret-commits-romaji-conversion ()
  ;; ▽ のまま RET でも、その読みで登録する（ミニバッファの DDSKK と同じ）。
  (ddskk-engine-test--with ((skk-egg-like-newline nil))
    (should (equal (car (ddskk-engine-test--run "C-j Hoge SPC SPC Fuga RET")) "ふが"))
    (should (equal (car (ddskk-engine-test--run "C-j Hoge SPC SPC Kanji SPC RET")) "漢字")))
  ;; ローマ字の途中だけなら、`skk-egg-like-newline' でも登録を終える。
  (should (equal (car (ddskk-engine-test--run "C-j Hoge SPC SPC kan RET")) "かん")))

(ert-deftest ddskk-engine-before-is-forgotten ()
  ;; 直前の「お」を見る長音は、アプリがキーを受け取った後や、フォーカスが
  ;; 移った後には使わない。
  (let ((c (ddskk-engine-test--fresh-context)))
    (should (equal (car (ddskk-engine-test--run "C-j ohta" c)) "おおた"))
    (dolist (forget (list (lambda () (ddskk-engine-key c ?h t))
                          (lambda ()
                            (ddskk-engine-focus c nil)
                            (ddskk-engine-focus c t)
                            (ddskk-engine-key c ?h))))
      (ddskk-engine-test--run "o" c)
      (funcall forget)
      (should (equal (car (ddskk-engine-test--run "ta" c)) "た")))))

(ert-deftest ddskk-engine-number-help ()
  ;; 数を含む語の登録には、DDSKK の数値変換タイプの案内が付く。
  (dolist (show '(t nil))
    (ddskk-engine-test--with ((skk-show-num-type-info show))
      (let* ((c (ddskk-engine-test--fresh-context))
             (r (plist-get (cadr (ddskk-engine-test--run "C-j Q2hoge SPC SPC" c))
                           :registration)))
        (should r)
        (should (eq show (and (plist-get r :help)
                              (string-search "#1 全角数字" (plist-get r :help))
                              t)))
        ;; 登録が終われば残らない。
        (ddskk-engine-test--run "C-g C-g C-g" c)
        (should (null (plist-get (plist-get (cadr (ddskk-engine-test--run
                                                   "Hoge SPC SPC" c))
                                            :registration)
                                 :help)))))))

(ert-deftest ddskk-engine-paren-cursor ()
  (ddskk-engine-test--with ((skk-auto-insert-paren t))
    (let ((c (ddskk-engine-test--fresh-context)))
      (let ((last (cadr (ddskk-engine-test--run "C-j [" c))))
        (should (equal (plist-get last :commit) "「」"))
        (should (eql (plist-get last :commit-cursor) 1)))
      (let ((last (cadr (ddskk-engine-test--run "a" c))))
        (should (equal (plist-get last :commit) "あ"))
        (should (null (plist-get last :commit-cursor))))
      ;; 全英モードの DDSKK は、閉じ括弧がカーソルの後ろにあれば重ねない
      ;; （ひらがなモードでは重ねる）。アプリがキーを受け取れば分からなくなる。
      (should (equal (plist-get (cadr (ddskk-engine-test--run "L (" c)) :commit) "（）"))
      (should (equal (plist-get (cadr (ddskk-engine-test--run "a (" c)) :commit) "（"))
      (should (equal (plist-get (ddskk-engine-key c ?\( t) :commit) "（）")))))

(ert-deftest ddskk-engine-okurigana-question ()
  ;; 登録の終わりに DDSKK が 1 キーで尋ねる。ほかのキーは無視する。
  (ddskk-engine-test--with ((skk-check-okurigana-on-touroku 'ask))
    (let ((c (ddskk-engine-test--fresh-context)))
      (let ((last (cadr (ddskk-engine-test--run "C-j TobidaSu tobidasu RET z" c))))
        (should (string-suffix-p "(y or n) " (car (ddskk-engine-test--registration last)))))
      ;; C-g は、DDSKK と同じく命令ごとやめる（▼に戻る）。
      (should (equal (plist-get (cadr (ddskk-engine-test--run "C-g" c)) :preedit) "▼とびだす"))
      (should-not (active-minibuffer-window))
      (ddskk-engine-test--run "C-g C-g" c)
      (should (equal (car (ddskk-engine-test--run "TobidaSu C-l tobi C-j dasu RET n" c))
                     "tobiだすす")))))

(ert-deftest ddskk-engine-registration-quit ()
  ;; 何も入力せずに C-g で、登録に入る前の候補（▼ホゲ）に戻る。
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j Hoge SPC SPC" c)
    ;; 入力中の C-g は DDSKK の取消（登録は続く）。
    (should (equal (ddskk-engine-test--registration
                    (cadr (ddskk-engine-test--run "Ka C-g" c)))
                   '("[辞書登録] ほげ: " "" 0)))
    (let ((last (cadr (ddskk-engine-test--run "C-g" c))))
      (should (equal (plist-get last :preedit) "▼ホゲ"))
      (should (plist-get last :hide-registration)))))

(ert-deftest ddskk-engine-registration-nested ()
  ;; 登録欄での変換が尽きると、さらに登録に入る。
  (let ((c (ddskk-engine-test--fresh-context)))
    (should (equal (car (ddskk-engine-test--registration
                         (cadr (ddskk-engine-test--run "C-j Hoge SPC SPC Fuga SPC SPC" c))))
                   "[[辞書登録]] ふが: "))
    (should (equal (ddskk-engine-test--registration
                    (cadr (ddskk-engine-test--run "Kanji SPC RET RET" c)))
                   '("[辞書登録] ほげ: " "漢字" 2)))
    (pcase-let ((`(,text ,last ,_) (ddskk-engine-test--run "RET" c)))
      (should (equal text "漢字"))
      (should (null (plist-get last :registration))))
    (should (equal (plist-get (cadr (ddskk-engine-test--run "Fuga SPC" c)) :preedit)
                   "▼漢字"))))

(ert-deftest ddskk-engine-registration-cancelled-by-focus ()
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j Hoge SPC SPC Fuga SPC SPC Ka" c)
    (let ((r (ddskk-engine-focus c nil)))
      (should (equal (plist-get r :preedit) ""))
      (should (null (plist-get r :registration)))
      (should (plist-get r :hide-registration)))
    (should-not (active-minibuffer-window))
    (ddskk-engine-focus c t)
    (should (equal (car (ddskk-engine-test--run "Kanji SPC C-j" c)) "漢字"))))

;; アプリが登録の途中で終わる（ExitProcess など、フォーカスの喪失なしに
;; 接続が切れる）と、そのコンテキストだけが閉じられる。登録は全体で1つなので、
;; 残っていると次のアプリのキーがそこへ入ってしまう。
(ert-deftest ddskk-engine-registration-dropped-on-close ()
  (let ((a (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j Hoge SPC SPC Fuga SPC SPC Ka" a)
    (should (active-minibuffer-window))
    (ddskk-engine-close a)
    (should-not (active-minibuffer-window))
    (should (equal (car (ddskk-engine-test--run "C-j Kanji SPC C-j")) "漢字"))))

;; ▼のまま閉じても確定しない（DDSKK はバッファを消す前に確定して学習する）。
;; 選ばれていない候補を個人辞書が覚えてはいけない。
(ert-deftest ddskk-engine-close-does-not-commit ()
  (dolist (keys '("C-j Kanji SPC SPC" "C-j Kanji SPC SPC SPC SPC SPC"))
    (let ((a (ddskk-engine-test--fresh-context))
          ;; Not a fresh context: that would empty the personal dictionary.
          (b (format "t%d" (cl-incf ddskk-engine-test--counter))))
      (ddskk-engine-test--run keys a)
      (ddskk-engine-close a)
      (ddskk-engine-open b)
      (ddskk-engine-focus b t)
      (should (equal (plist-get (cadr (ddskk-engine-test--run "C-j Kanji SPC" b)) :preedit)
                     "▼漢字"))
      (ddskk-engine-close b))))

;; ほかのコンテキストが閉じても、登録は続く。
(ert-deftest ddskk-engine-registration-survives-other-close ()
  (let ((a (ddskk-engine-test--fresh-context))
        (b (format "t%d" (cl-incf ddskk-engine-test--counter))))
    (ddskk-engine-open b)
    (ddskk-engine-test--run "C-j Hoge SPC SPC" a)
    (ddskk-engine-close b)
    (should (active-minibuffer-window))
    (pcase-let ((`(,text ,_ ,_) (ddskk-engine-test--run "Kanji SPC RET RET" a)))
      (should (equal text "漢字")))))

(ert-deftest ddskk-engine-motion-in-reading ()
  ;; ▽の読みの中の移動・削除は DDSKK と同じ。Windows のキーで（C-b などに読み替える）。
  (let ((last (cadr (ddskk-engine-test--run "C-j Kanji <left> <left> <delete>"))))
    (should (equal (plist-get last :preedit) "▽かじ"))
    (should (eql (plist-get last :cursor) 2)))
  ;; Emacs のキーそのものは何もしない（アプリにも渡さない）。
  (let ((last (cadr (ddskk-engine-test--run "C-j Kanji C-b C-a C-d C-e C-f"))))
    (should (plist-get last :handled))
    (should (equal (plist-get last :preedit) "▽かんじ"))
    (should (eql (plist-get last :cursor) 4)))
  ;; DDSKK はカーソルの前までの読みを変換する。
  (should (string-match-p "\\`▼.じ\\'"
                          (plist-get (cadr (ddskk-engine-test--run
                                            "C-j Kanji <left> <left> <delete> SPC"))
                                     :preedit)))
  (should (equal (plist-get (cadr (ddskk-engine-test--run "C-j Kanji <left> <left> <right> a"))
                            :preedit)
                 "▽かんあじ"))
  (let ((last (cadr (ddskk-engine-test--run "C-j Kanji <left> <left>"))))
    (should (plist-get last :handled))
    (should (equal (plist-get last :preedit) "▽かんじ"))
    (should (eql (plist-get last :cursor) 2))))

(ert-deftest ddskk-engine-motion-stays-in-the-reading ()
  ;; カーソルは読みの外へ出ない。Home・End は読みの先頭・末尾。
  (dolist (case '(("C-j Kanji <left> <left> <left> <left>" "▽かんじ" 1)
                  ("C-j Kanji <right>" "▽かんじ" 4)
                  ("C-j Kanji <delete>" "▽かんじ" 4)
                  ("C-j Kanji <home>" "▽かんじ" 1)
                  ("C-j Kanji C-a C-e" "▽かんじ" 4)
                  ("C-j Kanji <home> <delete>" "▽んじ" 1)))
    (pcase-let ((`(,text ,last ,_) (ddskk-engine-test--run (car case))))
      (should (equal text ""))
      (should (plist-get last :handled))
      (should (equal (plist-get last :preedit) (nth 1 case)))
      (should (eql (plist-get last :cursor) (nth 2 case))))))

(ert-deftest ddskk-engine-composing-swallows-other-keys ()
  ;; ▼での移動、DDSKK の使わないキーは何もしない（アプリにも渡さない）。
  (dolist (keys '("C-j Kanji SPC <left>" "C-j Kanji SPC C-f" "C-j Kanji SPC <end>"
                  "C-j Kanji SPC C-n" "C-j Kanji SPC C-]" "C-j k <left>"))
    (pcase-let ((`(,text ,last ,_) (ddskk-engine-test--run keys)))
      (should (equal text ""))
      (should (plist-get last :handled))
      (should (equal (plist-get last :commit) ""))
      (should (plist-get last :composing))))
  (should (equal (plist-get (cadr (ddskk-engine-test--run "C-j Kanji SPC <left> C-n C-]"))
                            :preedit)
                 "▼漢字")))

;;;; キーの変換規則（計画書の「キーの変換規則」）

(ert-deftest ddskk-engine-key-rules-up-down ()
  ;; ▼ の ↑↓ は確定してアプリへ。▽ と候補一覧では何もしない。
  (dolist (key '("<up>" "<down>"))
    (pcase-let ((`(,text ,last ,_) (ddskk-engine-test--run (concat "C-j Kanji SPC " key))))
      (should (equal text "漢字"))
      (should-not (plist-get last :handled))
      (should (equal (plist-get last :commit) "漢字"))
      (should-not (plist-get last :composing)))
    (let ((last (cadr (ddskk-engine-test--run (concat "C-j Kanji " key)))))
      (should (plist-get last :handled))
      (should (equal (plist-get last :preedit) "▽かんじ")))
    (let ((last (cadr (ddskk-engine-test--run (concat ddskk-engine-test--list-keys " " key)))))
      (should (plist-get last :handled))
      (should (plist-get last :candidates)))))

(ert-deftest ddskk-engine-key-rules-ctrl-m ()
  ;; Ctrl+M（RET、?\r）は Enter（<return>）ではない。入力中は何もしない。
  (let ((c (ddskk-engine-test--fresh-context)))
    (dolist (keys '("C-j Ka" "SPC"))
      (let ((before (plist-get (cadr (ddskk-engine-test--run keys c)) :preedit))
            (last (ddskk-engine-key c ?\r)))
        (should (plist-get last :handled))
        (should (equal (plist-get last :commit) ""))
        (should (equal (plist-get last :preedit) before))))
    (should (equal (car (ddskk-engine-test--run "RET" c)) "カ")))
  ;; 何も入力していなければ、どちらもアプリへ。
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j" c)
    (should-not (plist-get (ddskk-engine-key c ?\r) :handled))
    (should-not (plist-get (ddskk-engine-key c 'return) :handled))))

(ert-deftest ddskk-engine-key-rules-windows-keys ()
  ;; Ctrl+Z は C-/（DDSKK の skk-undo）。
  (should (equal (plist-get (cadr (ddskk-engine-test--run "C-j Kanji SPC C-z")) :preedit)
                 "▽かんじ"))
  ;; ▽ で貼り付けはしない。Emacs の C-y も何もしない。
  (let ((ddskk-engine-test--clipboard "貼る"))
    (dolist (key '("C-v" "C-y"))
      (let ((last (cadr (ddskk-engine-test--run (concat "C-j Ka " key)))))
        (should (plist-get last :handled))
        (should (equal (plist-get last :preedit) "▽か")))))
  ;; 候補一覧では、Emacs 全体の keymap にしかないキー（C-]）は何もしない。Esc は取消。
  (let ((last (cadr (ddskk-engine-test--run (concat ddskk-engine-test--list-keys " C-] <left>")))))
    (should (plist-get last :candidates)))
  (should (equal (plist-get (cadr (ddskk-engine-test--run
                                   (concat ddskk-engine-test--list-keys " <escape>")))
                            :preedit)
                 "▽かんじ")))

(ert-deftest ddskk-engine-key-rules-registration ()
  ;; 登録の欄では、単語単位の操作と貼り付け（Ctrl+V）が Emacs のキーとして効く。
  (let ((c (ddskk-engine-test--fresh-context))
        (ddskk-engine-test--clipboard "貼る"))
    (ddskk-engine-test--run "C-j Hoge SPC SPC C-l abc SPC def" c)
    (should (equal (ddskk-engine-test--registration
                    (cadr (ddskk-engine-test--run "C-<backspace>" c)))
                   (list "[辞書登録] ほげ: " "abc " 4)))
    (should (equal (ddskk-engine-test--registration
                    (cadr (ddskk-engine-test--run "C-<left>" c)))
                   (list "[辞書登録] ほげ: " "abc " 0)))
    (should (equal (ddskk-engine-test--registration
                    (cadr (ddskk-engine-test--run "C-<delete>" c)))
                   (list "[辞書登録] ほげ: " " " 0)))
    (should (equal (ddskk-engine-test--registration
                    (cadr (ddskk-engine-test--run "C-<right> C-v" c)))
                   (list "[辞書登録] ほげ: " " 貼る" 3)))
    ;; Emacs の C-y（kill ring）は何もしない。
    (should (equal (ddskk-engine-test--registration
                    (cadr (ddskk-engine-test--run "C-y" c)))
                   (list "[辞書登録] ほげ: " " 貼る" 3)))))

(ert-deftest ddskk-engine-key-rules-changeable ()
  ;; 表は keymap なので、利用者が変えられる。C-b を前のように読みの中で動かす。
  (let ((old (lookup-key ddskk-bridge-henkan-map (kbd "C-b"))))
    (unwind-protect
        (progn
          (keymap-set ddskk-bridge-henkan-map "C-b" "C-b")
          (keymap-set ddskk-bridge-henkan-map "<left>" "C-f")
          (should (eql (plist-get (cadr (ddskk-engine-test--run "C-j Kanji C-b C-b")) :cursor)
                       2))
          (should (eql (plist-get (cadr (ddskk-engine-test--run "C-j Kanji C-b C-b <left>"))
                                  :cursor)
                       3)))
      (keymap-set ddskk-bridge-henkan-map "<left>" "C-b")
      (define-key ddskk-bridge-henkan-map (kbd "C-b") old))))

(ert-deftest ddskk-engine-unknown-key ()
  ;; Emacs のイベントにならないキー（nil）：変換中は何もしない。
  (let ((c (ddskk-engine-test--fresh-context)))
    (should-not (plist-get (ddskk-engine-key c nil) :handled))
    (ddskk-engine-test--run "C-j Kanji" c)
    (let ((r (ddskk-engine-key c nil)))
      (should (plist-get r :handled))
      (should (equal (plist-get r :preedit) "▽かんじ")))))

(ert-deftest ddskk-engine-escape-is-quit-while-composing ()
  (should (equal (plist-get (cadr (ddskk-engine-test--run "C-j Kanji SPC <escape>"))
                            :preedit)
                 "▽かんじ"))
  (let ((last (cadr (ddskk-engine-test--run "C-j Kanji <escape>"))))
    (should (plist-get last :handled))
    (should (equal (plist-get last :preedit) "")))
  ;; 何もなければアプリへ。
  (should-not (plist-get (cadr (ddskk-engine-test--run "C-j <escape>")) :handled))
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j Hoge SPC SPC" c)
    (should (plist-get (cadr (ddskk-engine-test--run "<escape>" c)) :hide-registration))))

(ert-deftest ddskk-engine-list-swallows-motion ()
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j Kanji SPC SPC SPC SPC SPC" c)
    (dolist (keys '("<left>" "<home>" "C-f"))
      (let ((last (cadr (ddskk-engine-test--run keys c))))
        (should (plist-get last :handled))
        (should (plist-get last :candidates))))
    (let ((r (ddskk-engine-key c nil)))
      (should (plist-get r :handled))
      (should (plist-get r :candidates)))))

(ert-deftest ddskk-engine-registration-field-editing ()
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j Hoge SPC SPC C-l abc <left> <left> X <end> Y" c)
    (let ((last (cadr (ddskk-engine-test--run "<home> <delete> <right>" c))))
      (should (equal (ddskk-engine-test--registration last)
                     (list "[辞書登録] ほげ: " "XbcY" 1)))
      (should-not (plist-get last :error)))
    ;; DDSKK の使わないキー、Emacs のキー、↑↓（入力の履歴）は飲み込む。
    (let ((last (cadr (ddskk-engine-test--run "C-n C-a C-d <up> <down>" c))))
      (should (plist-get last :handled))
      (should (equal (nth 1 (ddskk-engine-test--registration last)) "XbcY")))
    (should (equal (plist-get (ddskk-engine-key c nil) :handled) t))
    ;; DDSKK のミニバッファと同じく、▽のまま欄の中を動ける。
    (ddskk-engine-test--run "<home> C-j Ka" c)
    (should (equal (ddskk-engine-test--registration
                    (cadr (ddskk-engine-test--run "<right>" c)))
                   (list "[辞書登録] ほげ: " "▽かXbcY" 3)))))

(ert-deftest ddskk-engine-registration-paste ()
  (let ((c (ddskk-engine-test--fresh-context))
        (ddskk-engine-test--clipboard "貼る\nほか"))
    (ddskk-engine-test--run "C-j Hoge SPC SPC Ka" c)
    (should (equal (ddskk-engine-test--registration
                    (cadr (ddskk-engine-test--run "C-v" c)))
                   (list "[辞書登録] ほげ: " "▽か貼る" 4)))
    (should (equal (car (ddskk-engine-test--run "RET RET" c)) "か貼る"))))

(ert-deftest ddskk-engine-question-field-editing ()
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j Kanji SPC X ys <left> e <end>" c)
    (should (equal (cdr (ddskk-engine-test--registration
                         (cadr (ddskk-engine-test--run "<home> <right>" c))))
                   (list "yes" 1)))))

(defconst ddskk-engine-test--purge-prompt
  "Really purge \"かんじ /漢字/ \"? (yes or no) ")

(ert-deftest ddskk-engine-purge-asks ()
  ;; ▼ で X（辞書から削除）は yes-or-no-p で確かめる。答えは入力欄で。
  (let ((c (ddskk-engine-test--fresh-context)))
    (let ((last (cadr (ddskk-engine-test--run "C-j Kanji SPC X" c))))
      (should (equal (ddskk-engine-test--registration last)
                     (list ddskk-engine-test--purge-prompt "" 0)))
      (should (equal (plist-get last :preedit) "▼漢字"))
      (should (eq (plist-get last :mode) 'hiragana)))
    (should (equal (ddskk-engine-test--registration
                    (cadr (ddskk-engine-test--run "yes" c)))
                   (list ddskk-engine-test--purge-prompt "yes" 3)))
    (let ((last (cadr (ddskk-engine-test--run "RET" c))))
      (should (equal (plist-get last :preedit) ""))
      (should (plist-get last :hide-registration))
      (should (not (plist-get last :composing))))
    ;; 削除した候補は出なくなる。
    (should (equal (plist-get (cadr (ddskk-engine-test--run "Kanji SPC" c)) :preedit)
                   "▼幹事"))))

(ert-deftest ddskk-engine-purge-declined ()
  ;; no、または C-g では何もしない。yes・no 以外の答えには、もう一度尋ねる。
  (dolist (answer '("no RET" "y RET no RET" "ye C-g"))
    (let ((c (ddskk-engine-test--fresh-context)))
      (ddskk-engine-test--run "C-j Kanji SPC X" c)
      (let ((last (cadr (ddskk-engine-test--run answer c))))
        (should (equal (plist-get last :preedit) "▼漢字"))
        (should (null (plist-get last :registration))))
      (should (equal (car (ddskk-engine-test--run "C-j" c)) "漢字")))))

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

;; l で始まる規則を足すと、▽ の中の l は途中のローマ字になる。そこで矢印を
;; 押すと l の規則（英数へ）が働き、▽ は確定する。
(ert-deftest ddskk-engine-motion-ends-pending-mode-key ()
  (ddskk-engine-test--with ((skk-rom-kana-rule-list (cons '("la" nil "ぁ") skk-rom-kana-rule-list))
                            (skk-rule-tree (skk-compile-rule-list skk-rom-kana-base-rule-list
                                                                  skk-rom-kana-rule-list)))
    (dolist (keys '("C-j A l <right>" "C-j A l <left>"))
      (pcase-let ((`(,text ,last) (ddskk-engine-test--run keys)))
        (should (equal text "あ"))
        (should (equal (plist-get last :preedit) ""))
        (should-not (plist-get last :composing))
        (should (eq (plist-get last :mode) 'latin))))))

(ert-deftest ddskk-engine-reset-cancels ()
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j Kanji SPC" c)
    (let ((r (ddskk-engine-reset c)))
      (should (equal (plist-get r :preedit) ""))
      (should (not (plist-get r :composing))))
    (should (equal (car (ddskk-engine-test--run "a" c)) "あ"))))

(ert-deftest ddskk-engine-utf16-cursor ()
  (should (= (ddskk-engine--utf16-length "a𠀋b") 4)))

;;;; DDSKK を途中で待たせる

(defvar ddskk-engine-test--count 0)

(defmacro ddskk-engine-test--with-x (body &rest forms)
  "Run FORMS with x in ▼ bound to a command doing BODY."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'skk-previous-candidate)
              (lambda (&rest _) (interactive) ,body)))
     (setq ddskk-engine-test--count 0)
     ,@forms))

(defun ddskk-engine-test--buffers ()
  "Return the names of the buffers that may pile up."
  (cl-remove-if-not (lambda (name) (string-match-p "bridge\\|Minibuf" name))
                    (mapcar #'buffer-name (buffer-list))))

(ert-deftest ddskk-engine-command-runs-once ()
  ;; 2 回尋ねる命令も、動くのは 1 回だけ。
  (ddskk-engine-test--with-x
      (progn (cl-incf ddskk-engine-test--count)
             (message "%s %s" (yes-or-no-p "1? ") (read-string "2? " "あ")))
    (let ((c (ddskk-engine-test--fresh-context)))
      (should (equal (ddskk-engine-test--registration
                      (cadr (ddskk-engine-test--run "C-j Kanji SPC x" c)))
                     '("1? (yes or no) " "" 0)))
      (should (equal (ddskk-engine-test--registration
                      (cadr (ddskk-engine-test--run "yes RET" c)))
                     '("2? " "あ" 1)))
      (should (equal (plist-get (cadr (ddskk-engine-test--run "b RET" c)) :message)
                     "t あb"))
      (should (= ddskk-engine-test--count 1)))))

(ert-deftest ddskk-engine-error-after-a-question ()
  (ddskk-engine-test--with-x (progn (yes-or-no-p "1? ") (error "だめ"))
    (let* ((c (ddskk-engine-test--fresh-context))
           (last (cadr (ddskk-engine-test--run "C-j Kanji SPC x no RET" c))))
      (should (equal (plist-get last :message) "だめ"))
      (should (eq (plist-get last :error) 'command-error))
      (should (equal (plist-get last :preedit) "▼漢字"))
      (should (equal (car (ddskk-engine-test--run "C-j a" c)) "漢字あ")))))

(ert-deftest ddskk-engine-error-in-a-minibuffer ()
  ;; 登録の欄でのエラーは、登録を終わらせない。
  (let* ((c (ddskk-engine-test--fresh-context))
         (last (cadr (ddskk-engine-test--run "C-j Hoge SPC SPC KanjiK SPC" c))))
    (should (equal (plist-get last :message) "No okurigana!"))
    (should (plist-get last :registration))
    (should (equal (car (ddskk-engine-test--run "C-g ka RET" c)) "か"))))

(ert-deftest ddskk-engine-abandon-leaves-nothing ()
  ;; 登録・一覧・確認のどこでも、フォーカス喪失・reset・close で全部終わる。
  ;; 候補が尽きた後の登録では、C-g だけだと一覧が開き直る。
  (dolist (keys '("Hoge SPC SPC Fuga SPC SPC Ka"
                  "Kanji SPC SPC SPC SPC SPC"
                  "Kanji SPC SPC SPC SPC SPC SPC SPC"
                  "Hoge SPC SPC Kanji SPC SPC SPC SPC SPC"
                  "Kanji SPC X ye"))
    (dolist (leave (list (lambda (c) (ddskk-engine-focus c nil))
                         (lambda (c) (ddskk-engine-reset c))
                         (lambda (c) (ddskk-engine-close c) nil)))
      (let* ((c (ddskk-engine-test--fresh-context))
             (jisyo (ddskk-engine-test--jisyo)))
        (ddskk-engine-test--run (concat "C-j " keys) c)
        (should ddskk-engine--waiting)
        (when-let* ((r (funcall leave c)))
          (should (equal (plist-get r :preedit) ""))
          (should-not (plist-get r :composing))
          (should-not (plist-get r :registration))
          (should-not (plist-get r :candidates)))
        (should-not ddskk-engine--waiting)
        (should-not (active-minibuffer-window))
        (should (equal (ddskk-engine-test--jisyo) jisyo))
        (ddskk-engine-close c)
        (should (equal (car (ddskk-engine-test--run "C-j Kanji SPC C-j")) "漢字"))))))

(ert-deftest ddskk-engine-other-contexts-while-waiting ()
  ;; 登録の間に別のアプリが開いても、登録は続く。そこで打つと取消される。
  (let* ((a (ddskk-engine-test--fresh-context))
         (b (format "t%d" (cl-incf ddskk-engine-test--counter))))
    (ddskk-engine-test--run "C-j Hoge SPC SPC Ka" a)
    (let ((r (ddskk-engine-open b)))
      (should-not (plist-get r :composing))
      (should-not (plist-get r :registration)))
    (should (equal (ddskk-engine-test--registration
                    (cadr (ddskk-engine-test--run "n" a)))
                   '("[辞書登録] ほげ: " "▽かn" 3)))
    (should (equal (car (ddskk-engine-test--run "ai" b)) "あい"))
    (should-not ddskk-engine--waiting)
    (should (equal (plist-get (ddskk-engine-focus a t) :preedit) ""))
    (ddskk-engine-close a)
    (ddskk-engine-close b)))

(ert-deftest ddskk-engine-thread-comes-back ()
  ;; DDSKK のスレッドで想定外のエラーが起きても、スレッドが終わっても、
  ;; 次のキーから使える。
  (dolist (keys '("C-j" "C-j Kanji SPC" "C-j Hoge SPC SPC"
                  "C-j Kanji SPC SPC SPC SPC SPC"))
    (let ((c (ddskk-engine-test--fresh-context)))
      (ddskk-engine-test--run keys c)
      (thread-signal ddskk-engine--thread 'error '("test"))
      (dotimes (_ 10) (thread-yield) (sleep-for 0.001))
      (ddskk-engine-reset c)
      (should-not (active-minibuffer-window))
      (should (equal (car (ddskk-engine-test--run "Kanji SPC C-j" c)) "漢字"))
      ;; 対話も元どおり。
      (should (equal (car (ddskk-engine-test--run "Fuga SPC SPC a RET" c)) "あ")))))

(ert-deftest ddskk-engine-nothing-piles-up ()
  (let ((c (ddskk-engine-test--fresh-context)) before)
    (dotimes (i 30)
      (ddskk-engine-test--run "C-j Hoge SPC SPC Fuga SPC SPC a RET C-g C-g C-g C-g" c)
      (when (= i 2) (setq before (ddskk-engine-test--buffers))))
    (should (equal (length before) (length (ddskk-engine-test--buffers))))
    (should (<= (length (all-threads)) 2))))

(ert-deftest ddskk-engine-deep-nesting ()
  (let ((c (ddskk-engine-test--fresh-context)) last)
    (ddskk-engine-test--run "C-j" c)
    (dolist (a '("Ho" "Hu" "Ha" "Hi" "He"))
      (dolist (b '("ga" "gi" "gu" "ge"))
        (setq last (cadr (ddskk-engine-test--run (concat a b " SPC SPC") c)))))
    (should (string-prefix-p "[[[[[[[[[[[[[[[[[[[[辞書登録"
                             (plist-get (plist-get last :registration) :prompt)))
    (ddskk-engine-reset c)
    (should (= (minibuffer-depth) 0))))

(ert-deftest ddskk-engine-result-has-no-side-effects ()
  ;; 結果を作り直しても、候補の S式は評価されない。
  (let ((c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j" c)
    (with-current-buffer (skk-get-jisyo-buffer (skk-jisyo) 'nomsg)
      (let ((inhibit-read-only t))
        (goto-char skk-okuri-nasi-min)
        (insert "\nほげ /a/b/c/d/(number-to-string (cl-incf ddskk-engine-test--count))/e/")))
    (setq ddskk-engine-test--count 0)
    (let ((list (plist-get (cadr (ddskk-engine-test--run "Hoge SPC SPC SPC SPC SPC" c))
                           :candidates))
          (count ddskk-engine-test--count))
      (should (equal (car (plist-get list :items)) "1"))
      (should (equal (plist-get (ddskk-engine-key c nil) :candidates) list))
      (should (= ddskk-engine-test--count count)))))

(ert-deftest ddskk-engine-annotation-evaluated-once ()
  ;; 注釈の S式は、候補が出たときに 1 回だけ。DDSKK に渡らないキーや、結果を
  ;; 作り直すときには評価しない。
  (let ((skk-show-annotation t)
        (skk-annotation-delay 0)
        (c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j" c)
    (with-current-buffer (skk-get-jisyo-buffer (skk-jisyo) 'nomsg)
      (let ((inhibit-read-only t))
        (goto-char skk-okuri-nasi-min)
        (insert "\nほげ /a;(number-to-string (cl-incf ddskk-engine-test--count))/b/")))
    (setq ddskk-engine-test--count 0)
    (should (equal (car (plist-get (cadr (ddskk-engine-test--run "Hoge SPC" c)) :annotation))
                   "1"))
    (dolist (event '(nil ?\C-n f5))
      (should (equal (car (plist-get (ddskk-engine-key c event) :annotation)) "1")))
    (with-current-buffer (ddskk-engine--buffer c)
      (should (equal (ddskk-engine--view) (ddskk-engine--view))))
    (should (= ddskk-engine-test--count 1))))

(defvar ddskk-engine-test--last-commands nil)

(defun ddskk-engine-test--note-last-command ()
  "Note `last-command', for `ddskk-engine-last-command-carried-over'."
  (interactive)
  (push (list last-command real-last-command) ddskk-engine-test--last-commands))

(ert-deftest ddskk-engine-last-command-carried-over ()
  ;; 何も入力していないときは、キーごとに新しいキーボードマクロになる。
  ;; DDSKK は、確定の後のキーで `last-command' を見る（確定辞書の直後の x）。
  (let ((maps (list skk-j-mode-map ddskk-bridge-j-mode-map ddskk-bridge-henkan-map)))
    (unwind-protect
        (progn
          (dolist (map maps)
            (keymap-set map "C-o" #'ddskk-engine-test--note-last-command))
          (dolist (keys '("a" "Kanji SPC RET" "Ka"))
            (let ((plain (progn (setq ddskk-engine-test--last-commands nil)
                                (ddskk-engine-test--reference (concat "C-j " keys " C-o"))
                                ddskk-engine-test--last-commands))
                  (context (ddskk-engine-test--fresh-context)))
              (setq ddskk-engine-test--last-commands nil)
              (ddskk-engine-test--run (concat "C-j " keys " C-o") context)
              (should (equal (cons keys ddskk-engine-test--last-commands)
                             (cons keys plain)))
              (ddskk-engine-close context)))
          ;; アプリがキーを受け取った後は、前のコマンドを引き継がない。
          (let ((context (ddskk-engine-test--fresh-context)))
            (ddskk-engine-test--run "C-j a" context)
            (setq ddskk-engine-test--last-commands nil)
            (ddskk-engine-key context ?\C-o t)
            (should (equal ddskk-engine-test--last-commands '((nil nil))))
            (ddskk-engine-close context)))
      (dolist (map maps)
        (keymap-unset map "C-o" t)))))

(provide 'ddskk-engine-test)
;;; ddskk-engine-test.el ends here
