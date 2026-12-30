;;; ddskk-server-test.el --- Tests for ddskk-server.el  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; 同じ Emacs 内でサーバーを起動し、TCP で接続して JSON Lines をやり取りする。

;;; Code:

(require 'ert)
(require 'ddskk-server)
(declare-function ddskk-engine-test--forget "ddskk-engine-test")

(defconst ddskk-server-test--token (make-string 40 ?x))

(defun ddskk-server-test--connect ()
  "Start a server and return a connected client process."
  (ddskk-engine-test--forget)
  (setq ddskk-engine-mode 'latin)
  (let* ((port (ddskk-server-start ddskk-server-test--token))
         (client (make-network-process
                  :name "ddskk-test-client" :host "127.0.0.1" :service port
                  :family 'ipv4 :coding 'binary :noquery t
                  :filter (lambda (p s) (process-put p 'out (concat (process-get p 'out) s))))))
    (process-put client 'out "")
    client))

(defun ddskk-server-test--connect-more ()
  "Another client of the server started by `ddskk-server-test--connect'."
  (let ((client (make-network-process
                 :name "ddskk-test-client" :host "127.0.0.1"
                 :service (process-contact ddskk-server--process :service)
                 :family 'ipv4 :coding 'binary :noquery t
                 :filter (lambda (p s) (process-put p 'out (concat (process-get p 'out) s))))))
    (process-put client 'out "")
    client))

(defun ddskk-server-test--recv (client)
  "Wait for one reply line from CLIENT and return it parsed, or :closed."
  (let ((deadline (+ (float-time) 5)) nl)
    (while (and (not (setq nl (string-search "\n" (process-get client 'out))))
                (process-live-p client)
                (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (if (not nl)
        :closed
      (let ((line (substring (process-get client 'out) 0 nl)))
        (process-put client 'out (substring (process-get client 'out) (1+ nl)))
        (json-parse-string (decode-coding-string line 'utf-8)
                           :object-type 'alist :array-type 'list
                           :false-object nil :null-object nil)))))

(defun ddskk-server-test--raw (client string)
  (process-send-string client string)
  (ddskk-server-test--recv client))

(defvar ddskk-server-test--id 0)

(defun ddskk-server-test--req (client &rest fields)
  "Send a request built from FIELDS (a plist) and return the reply."
  (let ((alist `((v . 1) (id . ,(cl-incf ddskk-server-test--id)))))
    (while fields
      (push (cons (intern (substring (symbol-name (pop fields)) 1)) (pop fields)) alist))
    (ddskk-server-test--raw
     client (concat (encode-coding-string
                     (json-serialize (nreverse alist) :false-object :false)
                     'utf-8)
                    "\n"))))

(defun ddskk-server-test--hello (client)
  (ddskk-server-test--req client :op "hello" :token ddskk-server-test--token))

(defun ddskk-server-test--key (client context key)
  (ddskk-server-test--req client :op "key" :context context :key key))

(defun ddskk-server-test--type (client context keys)
  "Send KEYS (a `kbd' string, letters and C-x only) and return the replies."
  (mapcar (lambda (ev)
            (ddskk-server-test--key
             client context
             (cond ((eq ev ?\s) '((symbol . "space")))
                   ((eq ev ?\r) '((symbol . "return")))
                   ((< ev 32) `((symbol . ,(string (+ ev 96))) (modifiers . ["ctrl"])))
                   (t `((text . ,(string ev)))))))
          (append (kbd keys) nil)))

(defun ddskk-server-test--commits (replies)
  (mapconcat (lambda (r)
               (mapconcat (lambda (e) (if (equal (alist-get 'type e) "commit")
                                          (alist-get 'text e) ""))
                          (alist-get 'effects r) ""))
             replies ""))

(ert-deftest ddskk-server-rejects-bad-token ()
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (progn
          (should (equal (alist-get 'code (alist-get 'error
                                                     (ddskk-server-test--req c :op "hello" :token "wrong")))
                         "unauthorized"))
          (should (eq (ddskk-server-test--recv c) :closed)))
      (delete-process c)
      (ddskk-server-stop))))

(ert-deftest ddskk-server-requires-hello-first ()
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (progn
          (should (equal (alist-get 'code (alist-get 'error
                                                     (ddskk-server-test--req c :op "open" :context "a")))
                         "unauthorized"))
          (should (eq (ddskk-server-test--recv c) :closed)))
      (delete-process c)
      (ddskk-server-stop))))

(ert-deftest ddskk-server-rejects-bad-json-and-long-lines ()
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (should (equal (alist-get 'code (alist-get 'error (ddskk-server-test--raw c "{nope\n")))
                       "bad_json"))
      (delete-process c)))
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (progn
          (ddskk-server-test--hello c)
          (should (equal (alist-get 'code (alist-get 'error
                                                     (ddskk-server-test--raw
                                                      c (make-string (* 70 1024) ?a))))
                         "too_long")))
      (delete-process c)
      (ddskk-server-stop))))

(ert-deftest ddskk-server-split-chunks ()
  ;; 1 メッセージが複数のチャンクに分かれても、1 チャンクに複数あってもよい。
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (progn
          (ddskk-server-test--hello c)
          (process-send-string c "{\"v\":1,\"id\":1,")
          (accept-process-output nil 0.1)
          (should (equal (ddskk-server-test--raw c "\"op\":\"ping\"}\n{\"v\":1,\"id\":2,\"op\":\"ping\"}\n")
                         '((v . 1) (id . 1) (ok . t))))
          (should (equal (alist-get 'id (ddskk-server-test--recv c)) 2)))
      (delete-process c)
      (ddskk-server-stop))))

(ert-deftest ddskk-server-conversion ()
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (progn
          (should (alist-get 'ok (ddskk-server-test--hello c)))
          (let ((r (ddskk-server-test--req c :op "open" :context "a")))
            (should (equal (alist-get 'mode r) "latin"))
            (should (equal (alist-get 'generation r) 1)))
          (ddskk-server-test--req c :op "focus" :context "a" :focused t)
          ;; ASCII の a はアプリへ。
          (should-not (alist-get 'handled (ddskk-server-test--key c "a" '((text . "a")))))
          (let ((replies (ddskk-server-test--type c "a" "C-j Kanji SPC")))
            (should (equal (alist-get 'mode (car replies)) "hiragana"))
            (should (equal (alist-get 'effects (car (last replies)))
                           '(((type . "set_preedit") (text . "▼漢字") (cursor . 3))))))
          (let ((r (ddskk-server-test--key c "a" '((symbol . "return")))))
            (should (equal (alist-get 'effects r)
                           '(((type . "commit") (text . "漢字")) ((type . "clear_preedit"))))))
          (should (equal (ddskk-server-test--commits
                          (ddskk-server-test--type c "a" "KiNInaru"))
                         "気になる")))
      (delete-process c)
      (ddskk-server-stop))))

(ert-deftest ddskk-server-open-sends-frontend-settings ()
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (progn
          (ddskk-server-test--hello c)
          ;; フォントは既定値なら送らない。受け取るキーはいつも送る。
          (let ((r (ddskk-server-test--req c :op "open" :context "a")))
            (should (assq 'frontend r))
            (should (equal (alist-get 'frontend r)
                           '((keys (start ((symbol . "j") (modifiers "ctrl")))
                                   (latin ((symbol . "j") (modifiers "ctrl"))
                                          ((symbol . "l") (modifiers "ctrl")))
                                   (japanese ((symbol . "j") (modifiers "ctrl"))
                                             ((symbol . "l") (modifiers "ctrl")))
                                   (henkan ((symbol . "backspace") (modifiers "ctrl"))
                                           ((symbol . "delete"))
                                           ((symbol . "delete") (modifiers "ctrl"))
                                           ((symbol . "down"))
                                           ((symbol . "end"))
                                           ((symbol . "escape"))
                                           ((symbol . "g") (modifiers "ctrl"))
                                           ((symbol . "home"))
                                           ((symbol . "j") (modifiers "ctrl"))
                                           ((symbol . "l") (modifiers "ctrl"))
                                           ((symbol . "left"))
                                           ((symbol . "left") (modifiers "ctrl"))
                                           ((symbol . "return"))
                                           ((symbol . "right"))
                                           ((symbol . "right") (modifiers "ctrl"))
                                           ((symbol . "up"))
                                           ((symbol . "v") (modifiers "ctrl"))
                                           ((symbol . "z") (modifiers "ctrl"))))))))
          (let ((ddskk-bridge-panel-font "BIZ UDGothic")
                (ddskk-bridge-panel-font-percent 175))
            (should (equal (assq-delete-all
                            'keys
                            (alist-get 'frontend
                                       (ddskk-server-test--req c :op "open" :context "b")))
                           '((panel_font . "BIZ UDGothic")
                             (panel_font_percent . 175))))))
      (delete-process c)
      (ddskk-server-stop))))

(ert-deftest ddskk-server-message ()
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (progn
          (ddskk-server-test--hello c)
          (ddskk-server-test--req c :op "open" :context "a")
          (ddskk-server-test--req c :op "focus" :context "a" :focused t)
          (let ((rs (ddskk-server-test--type c "a" "C-j KanjiK SPC a")))
            ;; 古い DLL が読めるよう、effects には入れない。
            (should (equal (alist-get 'message (car (last rs 2))) "No okurigana!"))
            (should-not (string-match-p
                         "okurigana" (format "%S" (alist-get 'effects (car (last rs 2))))))
            (should-not (assq 'message (car (last rs))))))
      (delete-process c)
      (ddskk-server-stop))))

(ert-deftest ddskk-server-personal-settings-changed ()
  ;; 個人設定を書き換えたら、フォーカスか日本語入力に入ったときに気付き、
  ;; 次に IME が受け取ったキーで 1 回だけ知らせる。
  (let* ((file (make-temp-file "ddskk-init" nil ".el" ";; one\n"))
         (saved (list skk-init-file ddskk-bridge--personal-read
                      ddskk-bridge--personal-notice ddskk-bridge--personal-noticed))
         (c (ddskk-server-test--connect))
         (notice (lambda (replies)
                   (delq nil (mapcar (lambda (r)
                                       (let ((m (alist-get 'message r)))
                                         (and m (string-match-p "が変わりました" m) m)))
                                     replies)))))
    (unwind-protect
        (progn
          (setq skk-init-file (file-name-sans-extension file)
                ddskk-bridge--personal-read (ddskk-bridge--personal-state)
                ddskk-bridge--personal-notice nil
                ddskk-bridge--personal-noticed nil)
          (ddskk-server-test--hello c)
          (ddskk-server-test--req c :op "open" :context "a")
          (ddskk-server-test--req c :op "focus" :context "a" :focused t)
          (should-not (funcall notice (ddskk-server-test--type c "a" "C-j a l")))
          ;; 中身が同じなら、保存し直しても知らせない。
          (set-file-times file (time-add nil 10))
          (ddskk-server-test--req c :op "focus" :context "a" :focused t)
          (should-not (funcall notice (ddskk-server-test--type c "a" "C-j a l")))
          ;; 書き換えても、見るまでは知らせない。
          (with-temp-file file (insert ";; two\n"))
          (set-file-times file (time-add nil 20))
          (should-not (funcall notice (ddskk-server-test--type c "a" "x")))
          ;; 日本語入力に入ったときに気付き、そのキーで知らせる。
          (let ((rs (ddskk-server-test--type c "a" "C-j")))
            (should (equal (funcall notice rs) (list (format "%s が変わりました。反映するには、入力モードの右クリックメニューで「Emacs を再起動」を選んでください。"
                                                            (file-name-nondirectory file))))))
          ;; 1 回だけ。
          (with-temp-file file (insert ";; three\n"))
          (set-file-times file (time-add nil 30))
          (ddskk-server-test--req c :op "focus" :context "a" :focused t)
          (should-not (funcall notice (ddskk-server-test--type c "a" "a l C-j a"))))
      (delete-process c)
      (ddskk-server-stop)
      (delete-file file)
      (setq skk-init-file (nth 0 saved)
            ddskk-bridge--personal-read (nth 1 saved)
            ddskk-bridge--personal-notice (nth 2 saved)
            ddskk-bridge--personal-noticed (nth 3 saved)))))

(ert-deftest ddskk-server-personal-settings-changed-focus ()
  ;; フォーカスで気付き、次のキーで知らせる。DDSKK のメッセージは消さない。
  (let* ((file (make-temp-file "ddskk-init" nil ".el" ";; one\n"))
         (saved (list skk-init-file ddskk-bridge--personal-read
                      ddskk-bridge--personal-notice ddskk-bridge--personal-noticed))
         (c (ddskk-server-test--connect)))
    (unwind-protect
        (progn
          (setq skk-init-file (file-name-sans-extension file)
                ddskk-bridge--personal-read (ddskk-bridge--personal-state)
                ddskk-bridge--personal-notice nil
                ddskk-bridge--personal-noticed nil)
          (ddskk-server-test--hello c)
          (ddskk-server-test--req c :op "open" :context "a")
          (ddskk-server-test--req c :op "focus" :context "a" :focused t)
          (ddskk-server-test--type c "a" "C-j")
          (with-temp-file file (insert ";; two\n"))
          (set-file-times file (time-add nil 20))
          (ddskk-server-test--req c :op "focus" :context "a" :focused t)
          (let ((rs (ddskk-server-test--type c "a" "KanjiK SPC a")))
            (should (string-match-p "が変わりました" (alist-get 'message (car rs))))
            (should-not (cl-some (lambda (r) (alist-get 'message r)) (cdr (butlast rs 2))))
            (should (equal (alist-get 'message (car (last rs 2))) "No okurigana!"))))
      (delete-process c)
      (ddskk-server-stop)
      (delete-file file)
      (setq skk-init-file (nth 0 saved)
            ddskk-bridge--personal-read (nth 1 saved)
            ddskk-bridge--personal-notice (nth 2 saved)
            ddskk-bridge--personal-noticed (nth 3 saved)))))

(ert-deftest ddskk-server-candidate-list ()
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (progn
          (ddskk-server-test--hello c)
          (ddskk-server-test--req c :op "open" :context "a")
          (ddskk-server-test--req c :op "focus" :context "a" :focused t)
          (let ((r (car (last (ddskk-server-test--type
                               c "a" "C-j Kanji SPC SPC SPC SPC SPC")))))
            (should (equal (alist-get 'effects r)
                           '(((type . "set_preedit") (text . "▼") (cursor . 1))
                             ((type . "show_candidates")
                              (keys . ("A" "S" "D" "F" "J" "K" "L"))
                              (items . ("寛治" "莞爾" "完爾" "完治" "官寺" "換字" "冠辞"))
                              (rest . 1)
                              (more . t))))))
          ;; 選んで確定すると個人辞書が変わり、ほかのテストの候補順が
          ;; 変わるので、x で一覧の前に戻る。
          (let ((r (ddskk-server-test--key c "a" '((text . "x")))))
            (should (equal (alist-get 'effects r)
                           '(((type . "set_preedit") (text . "▼感じ") (cursor . 3))
                             ((type . "hide_candidates")))))))
      (delete-process c)
      (ddskk-server-stop))))

(ert-deftest ddskk-server-registration ()
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (progn
          (ddskk-server-test--hello c)
          (ddskk-server-test--req c :op "open" :context "a")
          (ddskk-server-test--req c :op "focus" :context "a" :focused t)
          (let ((r (car (last (ddskk-server-test--type c "a" "C-j Hoge SPC SPC a")))))
            ;; 元の文書には登録に入る前の候補が残る（Emacs の DDSKK と同じ）。
            (should (equal (alist-get 'effects r)
                           '(((type . "set_preedit") (text . "▼ホゲ") (cursor . 3))
                             ((type . "show_registration") (prompt . "[辞書登録] ほげ: ")
                              (text . "あ") (cursor . 1)))))
            (should (eq (alist-get 'composing r) t)))
          ;; 入力中のものがなければ、C-g で登録をやめる（学習させない）。
          (let ((r (car (last (ddskk-server-test--type c "a" "C-g")))))
            (should (equal (alist-get 'effects r)
                           '(((type . "set_preedit") (text . "▼ホゲ") (cursor . 3))
                             ((type . "hide_registration")))))))
      (delete-process c)
      (ddskk-server-stop))))

(ert-deftest ddskk-server-minibuffer-names ()
  ;; open で features に minibuffer があれば、ミニバッファの effect を新しい名前で返す。
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (progn
          (ddskk-server-test--hello c)
          (ddskk-server-test--req c :op "open" :context "a" :features ["minibuffer"])
          (ddskk-server-test--req c :op "focus" :context "a" :focused t)
          (let ((r (car (last (ddskk-server-test--type c "a" "C-j Hoge SPC SPC a")))))
            (should (member '((type . "show_minibuffer") (prompt . "[辞書登録] ほげ: ")
                              (text . "あ") (cursor . 1))
                            (alist-get 'effects r))))
          (let ((r (car (last (ddskk-server-test--type c "a" "C-g")))))
            (should (member '((type . "hide_minibuffer")) (alist-get 'effects r)))))
      (delete-process c)
      (ddskk-server-stop))))

(ert-deftest ddskk-server-paste ()
  ;; 貼り付けのキー（Ctrl+V）の応答は paste を持ち、フロントエンドがクリップボードの
  ;; 文字を paste で送る。エンジンはクリップボードを読まない。
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (progn
          (ddskk-server-test--hello c)
          (ddskk-server-test--req c :op "open" :context "a")
          (ddskk-server-test--req c :op "focus" :context "a" :focused t)
          (ddskk-server-test--type c "a" "C-j Hoge SPC SPC a")
          (let ((r (ddskk-server-test--key c "a" '((symbol . "v") (modifiers . ["ctrl"])))))
            (should (eq (alist-get 'paste r) t))
            (should (eq (alist-get 'handled r) t)))
          (let ((r (ddskk-server-test--req c :op "paste" :context "a" :text "貼る\r\nほか")))
            (should-not (alist-get 'paste r))
            (should (member '((type . "show_registration") (prompt . "[辞書登録] ほげ: ")
                              (text . "あ貼る") (cursor . 3))
                            (alist-get 'effects r))))
          (should (equal (alist-get 'code (alist-get 'error (ddskk-server-test--req
                                                             c :op "paste" :context "a")))
                         "bad_request"))
          ;; 登録の欄がなければ何もしない。
          (ddskk-server-test--type c "a" "C-g C-g C-g")
          (let ((r (ddskk-server-test--req c :op "paste" :context "a" :text "x")))
            (should (eq (alist-get 'ok r) t))
            (should (equal (alist-get 'effects r) '(((type . "clear_preedit")))))))
      (delete-process c)
      (ddskk-server-stop))))

(ert-deftest ddskk-server-save-delay-old-name ()
  ;; 0.2 までの名前で設定しても効く。
  (should (eq (indirect-variable 'ddskk-server-jisyo-save-delay)
              'ddskk-bridge-jisyo-save-delay)))

(ert-deftest ddskk-server-saves-the-dictionary ()
  ;; 常駐 Emacs は強制終了されるので、更新のたびに（少し後で）保存する。
  (ddskk-engine-test--with ((ddskk-bridge-jisyo-save-delay 0.05))
    (when (timerp ddskk-server--save-timer)
      (cancel-timer ddskk-server--save-timer)
      (setq ddskk-server--save-timer nil))
    (ddskk-engine-test--run "C-j Kanji SPC SPC C-j" (ddskk-engine-test--fresh-context))
    (should (timerp ddskk-server--save-timer))
    (let ((deadline (+ (float-time) 3)))
      (while (and ddskk-server--save-timer (< (float-time) deadline))
        (accept-process-output nil 0.05)))
    (should-not ddskk-server--save-timer)
    (should (string-match-p
             "^かんじ /幹事/"
             (with-temp-buffer
               (insert-file-contents (skk-jisyo))
               (buffer-string))))))

;; 辞書が小さくなる（単語を消した）ときも、尋ねずに保存する。
(ert-deftest ddskk-server-saves-a-smaller-dictionary ()
  (let ((on-disk (lambda () (with-temp-buffer (insert-file-contents (skk-jisyo)) (buffer-string)))))
    (with-current-buffer (skk-get-jisyo-buffer skk-jisyo t)
      (goto-char (point-max))
      (insert "けすてすと /消すテスト/\n"))
    (ddskk-server--save-jisyo)
    (should (string-match-p "^けすてすと /" (funcall on-disk)))
    (with-current-buffer (skk-get-jisyo-buffer skk-jisyo t)
      (goto-char (point-min))
      (search-forward "けすてすと /消すテスト/\n")
      (replace-match ""))
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) (error "Asked"))))
      (ddskk-server--save-jisyo))
    (should-not (string-match-p "けすてすと" (funcall on-disk)))))

(ert-deftest ddskk-server-stats ()
  ;; 切断したクライアントのコンテキストは、エンジンのセッションごと消える。
  (let ((c (ddskk-server-test--connect))
        (d nil))
    (unwind-protect
        (let ((stats (lambda (client)
                       (alist-get 'stats (ddskk-server-test--req
                                          client :op "stats" :token ddskk-server-test--token)))))
          (ddskk-server-test--hello c)
          (should (equal (alist-get 'code (alist-get 'error (ddskk-server-test--req c :op "stats")))
                         "unauthorized"))
          ;; Sessions the engine tests opened directly stay; count from here.
          (let ((base (alist-get 'sessions (funcall stats c))))
            (should (equal (funcall stats c) `((connections . 1) (contexts . 0) (sessions . ,base))))
            (setq d (ddskk-server-test--connect-more))
            (ddskk-server-test--hello d)
            (ddskk-server-test--req d :op "open" :context "a")
            (ddskk-server-test--req d :op "open" :context "b")
            (should (equal (funcall stats c) `((connections . 2) (contexts . 2) (sessions . ,(+ base 2)))))
            (delete-process d)
            (let ((deadline (+ (float-time) 3)))
              (while (and (> (alist-get 'connections (funcall stats c)) 1)
                          (< (float-time) deadline))
		(accept-process-output nil 0.05)))
            (should (equal (funcall stats c) `((connections . 1) (contexts . 0) (sessions . ,base))))))
      (delete-process c)
      (when d (delete-process d))
      (ddskk-server-stop))))

;; shutdown は保存待ちの個人辞書を保存してから、サーバーを止める。
(ert-deftest ddskk-server-shutdown ()
  (let ((c (ddskk-server-test--connect))
        saved)
    (unwind-protect
        (cl-letf (((symbol-function 'ddskk-server--save-jisyo)
                   (lambda () (setq saved t ddskk-server--save-timer nil)))
                  ;; Not `kill-emacs': this is the test's own Emacs.
                  (ddskk-server-exit-function #'ddskk-server-stop))
          (let ((hello (ddskk-server-test--hello c)))
            (should (string-match-p "\\`ddskk-bridge (Emacs " (alist-get 'server hello))))
          (should (equal (alist-get 'code (alist-get 'error (ddskk-server-test--req c :op "shutdown")))
                         "unauthorized"))
          (should (process-live-p ddskk-server--process))
          (ddskk-server--schedule-save)
          (should (alist-get 'ok (ddskk-server-test--req c :op "shutdown" :token ddskk-server-test--token)))
          (should saved)
          (should (null ddskk-server--save-timer))
          (let ((deadline (+ (float-time) 3)))
            (while (and (process-live-p ddskk-server--process) (< (float-time) deadline))
              (accept-process-output nil 0.05)))
          (should-not (process-live-p ddskk-server--process)))
      (delete-process c)
      (ddskk-server-stop))))

;; 個人設定の問題は、トークンを持つクライアント（launcher）にだけ答える。
(ert-deftest ddskk-server-config ()
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (let ((ddskk-bridge-config-errors '("init.el:2: だめ")))
          (ddskk-server-test--hello c)
          (should (equal (alist-get 'code (alist-get 'error (ddskk-server-test--req c :op "config")))
                         "unauthorized"))
          (let ((r (ddskk-server-test--req c :op "config" :token ddskk-server-test--token)))
            (should (equal (alist-get 'errors (alist-get 'config r)) '("init.el:2: だめ"))))
          (setq ddskk-bridge-config-errors nil)
          (let ((r (ddskk-server-test--req c :op "config" :token ddskk-server-test--token)))
            (should (alist-get 'ok r))
            (should (null (alist-get 'errors (alist-get 'config r))))))
      (delete-process c)
      (ddskk-server-stop))))

;; 取り込んだ候補は、そのまま変換に使われる（L 辞書にない見出しで確かめる）。
(ert-deftest ddskk-server-merge-jisyo ()
  (let* ((c (ddskk-server-test--connect))
         (dir (make-temp-file "ddskk-merge" t))
         (file (expand-file-name "jisyo-from-linux" dir))
         backup)
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'euc-jp-dos))
            (write-region (concat ";; okuri-ari entries.\n"
                                  ";; okuri-nasi entries.\n"
                                  "ぽけ /歩毛/\n")
                          nil file nil 'nomsg))
          (ddskk-server-test--hello c)
          ;; トークンのない要求（launcher のパイプ経由のクライアント）は断る。
          (should (equal (alist-get 'code (alist-get 'error
                                                     (ddskk-server-test--req c :op "merge_jisyo"
                                                                             :path file)))
                         "unauthorized"))
          (should (equal (alist-get 'code (alist-get 'error
                                                     (ddskk-server-test--req c :op "merge_jisyo"
                                                                             :token ddskk-server-test--token
                                                                             :path "relative")))
                         "bad_request"))
          (let* ((r (ddskk-server-test--req c :op "merge_jisyo"
                                            :token ddskk-server-test--token :path file))
                 (merge (alist-get 'merge r)))
            (should (alist-get 'ok r))
            (should (equal (alist-get 'entries merge) 1))
            (should (equal (alist-get 'candidates merge) 1))
            (setq backup (alist-get 'backup merge))
            (should (file-exists-p backup)))
          (should (string-match-p
                   "^ぽけ /歩毛/$"
                   (with-temp-buffer
                     (let ((coding-system-for-read 'utf-8-unix))
                       (insert-file-contents (skk-jisyo)))
                     (buffer-string))))
          (ddskk-server-test--req c :op "open" :context "a")
          (should (equal (alist-get 'effects (car (last (ddskk-server-test--type c "a" "C-j Poke SPC"))))
                         '(((type . "set_preedit") (text . "▼歩毛") (cursor . 3)))))
          ;; 同じ辞書をもう一度取り込んでも、何も増えない。
          (let ((merge (alist-get 'merge (ddskk-server-test--req
                                          c :op "merge_jisyo"
                                          :token ddskk-server-test--token :path file))))
            (should (equal (alist-get 'candidates merge) 0))
            (should-not (alist-get 'backup merge))))
      (delete-process c)
      (ddskk-server-stop)
      (when (and backup (file-exists-p backup))
        (delete-file backup))
      (delete-directory dir t)
      (ddskk-engine-test--forget))))

(ert-deftest ddskk-server-generation ()
  (let ((c (ddskk-server-test--connect)))
    (unwind-protect
        (progn
          (ddskk-server-test--hello c)
          (ddskk-server-test--req c :op "open" :context "a")
          (ddskk-server-test--type c "a" "C-j Ka")
          (let ((r (ddskk-server-test--req c :op "reset" :context "a")))
            (should (equal (alist-get 'generation r) 2))
            (should (equal (alist-get 'effects r) '(((type . "clear_preedit"))))))
          (should (equal (alist-get 'code (alist-get 'error
                                                     (ddskk-server-test--req c :op "key" :context "a"
                                                                             :generation 1
                                                                             :key '((text . "a")))))
                         "stale_generation"))
          (should (alist-get 'ok (ddskk-server-test--req c :op "key" :context "a" :generation 2
                                                          :key '((text . "a"))))))
      (delete-process c)
      (ddskk-server-stop))))

(defun ddskk-server-test--z-buffer-p ()
  (cl-some (lambda (b) (string-match-p "\\` \\*ddskk-bridge [0-9]+/z\\*" (buffer-name b)))
           (buffer-list)))

(ert-deftest ddskk-server-close-releases-contexts ()
  (let ((c (ddskk-server-test--connect)))
    (ddskk-server-test--hello c)
    (ddskk-server-test--req c :op "open" :context "z")
    (should (ddskk-server-test--z-buffer-p))
    (delete-process c)
    (accept-process-output nil 0.2)
    (should-not (ddskk-server-test--z-buffer-p))
    (ddskk-server-stop)))

;; skk-study の記録。読み込むと DDSKK に手が入るので、フックは戻す。
(ert-deftest ddskk-server-study-is-kept ()
  (defvar skk-study-file) (defvar skk-study-backup-file) (defvar skk-study-alist)
  (let* ((skk-search-end-function skk-search-end-function)
         (skk-update-end-function skk-update-end-function)
         (dir (make-temp-file "ddskk-study" t))
         (skk-study-file (expand-file-name "study" dir))
         (skk-study-backup-file (expand-file-name "study.bak" dir))
         (skk-study-alist nil)
         (skk-jisyo-fix-order t)
         (ddskk-bridge-study--changed nil)
         (ddskk-bridge-config-errors nil)
         (general (lambda () (cdr (assq 'okuri-nasi (cdr (assoc "general" skk-study-alist)))))))
    (unwind-protect
        (progn
          (require 'skk-study)
          (should-not (memq 'skk-study-save kill-emacs-hook))
          ;; 読むだけなら待たない（DDSKK はメッセージを見せるために待つ）。
          (cl-letf (((symbol-function 'sit-for) (lambda (&rest _) (error "Waited"))))
            (ddskk-bridge-study-finish)
            (should (assoc "general" skk-study-alist))
            (should-not (funcall general))
            (ddskk-server-test--study))
          ;; 個人辞書と一緒に保存し、読み直せる。
          (ddskk-server--save-jisyo)
          (should-not ddskk-bridge-study--changed)
          (let ((learned (funcall general)))
            (should (equal (assoc "かみ" learned) '("かみ" (("あめ" . "雨") "髪"))))
            (setq skk-study-alist nil)
            (ddskk-bridge-study-finish)
            (should (equal (funcall general) learned)))
          (should-not ddskk-bridge-config-errors)
          ;; 壊れた記録はよけて、新しく始める。
          (write-region "((\"general\" . ((okuri-ari" nil skk-study-file nil 'silent)
          (setq skk-study-alist nil)
          (ddskk-bridge-study-finish)
          (should (= 1 (length ddskk-bridge-config-errors)))
          (should (assoc "general" skk-study-alist))
          (should (= 1 (length (directory-files dir nil "\\.broken\\'")))))
      (delete-directory dir t))))

(defun ddskk-server-test--study ()
  "Commit 雨 and then 髪, as if typed."
  (with-temp-buffer
    (skk-mode 1)
    (insert "雨")
    (ring-insert skk-study-data-ring '("あめ" . "雨"))
    (skk-put-last-henkan-data
     (list (cons 'henkan-buffer (current-buffer)) (cons 'henkan-point (point-marker))))
    (insert "髪")
    (skk-study-update (current-buffer) "かみ" nil "髪" nil)))

(defmacro ddskk-server-test--with-two-clients (c d &rest body)
  "Run BODY with C and D bound to clients of one server, after hello."
  (declare (indent 2))
  `(let ((,c (ddskk-server-test--connect)) (,d nil))
     (unwind-protect
         (progn
           (setq ,d (ddskk-server-test--connect-more))
           (ddskk-engine-test--forget)
           (setq ddskk-engine-mode 'hiragana)
           (dolist (client (list ,c ,d))
             (ddskk-server-test--hello client))
           ,@body)
       (delete-process ,c)
       (when ,d (delete-process ,d))
       (ddskk-server-stop))))

(defun ddskk-server-test--effect (reply type)
  "Return the effect of TYPE in REPLY, or nil."
  (cl-find type (alist-get 'effects reply)
           :key (lambda (e) (alist-get 'type e)) :test #'equal))

(ert-deftest ddskk-server-other-requests-during-registration ()
  ;; DDSKK が登録の途中で待っていても、ほかのアプリの要求に応答する。
  (ddskk-server-test--with-two-clients c d
    (ddskk-server-test--req c :op "open" :context "a")
    (ddskk-server-test--req c :op "focus" :context "a" :focused t)
    (should (ddskk-server-test--effect
             (car (last (ddskk-server-test--type c "a" "Hoge SPC SPC Ka")))
             "show_registration"))
    (should (alist-get 'ok (ddskk-server-test--req d :op "ping")))
    (should (alist-get 'ok (ddskk-server-test--req d :op "open" :context "a")))
    (should (alist-get 'ok (ddskk-server-test--req
                            d :op "config" :token ddskk-server-test--token)))
    ;; 登録は続いている。
    (should (equal (ddskk-server-test--commits
                    (ddskk-server-test--type c "a" "nji SPC RET RET"))
                   "漢字"))))

(ert-deftest ddskk-server-merge-during-registration ()
  (let* ((coding-system-for-write 'utf-8-unix)
         (file (make-temp-file "ddskk-bridge" nil ".jisyo"
                               ";; okuri-ari entries.\n;; okuri-nasi entries.\nまーじ /併合/\n")))
    (unwind-protect
        (ddskk-server-test--with-two-clients c d
          (ddskk-server-test--req c :op "open" :context "a")
          (ddskk-server-test--req c :op "focus" :context "a" :focused t)
          (ddskk-server-test--type c "a" "Hoge SPC SPC ka")
          (should (alist-get 'ok (ddskk-server-test--req
                                  d :op "merge_jisyo" :path file
                                  :token ddskk-server-test--token)))
          (should (equal (ddskk-server-test--commits
                          (ddskk-server-test--type c "a" "RET Ma-ji SPC C-j Hoge SPC C-j"))
                         "か併合か")))
      (delete-file file))))

(ert-deftest ddskk-server-disconnect-during-registration ()
  ;; 登録の途中でアプリが終わっても、次のアプリは最初から使える。
  (dolist (keys '("Hoge SPC SPC Fuga SPC SPC Ka" "Kanji SPC SPC SPC SPC SPC"
                  "Kanji SPC X"))
    (ddskk-server-test--with-two-clients c d
      (ddskk-server-test--req c :op "open" :context "a")
      (ddskk-server-test--req c :op "focus" :context "a" :focused t)
      (ddskk-server-test--type c "a" keys)
      (should ddskk-engine--waiting)
      (delete-process c)
      (let ((deadline (+ (float-time) 3)))
        (while (and ddskk-engine--waiting (< (float-time) deadline))
          (accept-process-output nil 0.05)))
      (should-not ddskk-engine--waiting)
      (should-not (active-minibuffer-window))
      (ddskk-server-test--req d :op "open" :context "a")
      (ddskk-server-test--req d :op "focus" :context "a" :focused t)
      (should (equal (ddskk-server-test--commits
                      (ddskk-server-test--type d "a" "Kanji SPC C-j"))
                     "漢字")))))

(ert-deftest ddskk-server-requests-in-one-chunk ()
  ;; まとめて届いた要求にも、届いた順に 1 つずつ応答する。
  (ddskk-server-test--with-two-clients c d
    (ddskk-server-test--req c :op "open" :context "a")
    (ddskk-server-test--req c :op "focus" :context "a" :focused t)
    (process-send-string
     c (cl-loop for ch across "Hoge  a" for id from 1001
                concat (format "{\"v\":1,\"id\":%d,\"op\":\"key\",\"context\":\"a\",\"key\":%s}\n"
                               id (if (eq ch ?\s) "{\"symbol\":\"space\"}"
                                    (format "{\"text\":\"%c\"}" ch)))))
    (let ((replies (cl-loop repeat 7 collect (ddskk-server-test--recv c))))
      (should (equal (mapcar (lambda (r) (alist-get 'id r)) replies)
                     (number-sequence 1001 1007)))
      (should (equal (alist-get 'text (ddskk-server-test--effect
                                       (car (last replies)) "show_registration"))
                     "あ")))))

(provide 'ddskk-server-test)
;;; ddskk-server-test.el ends here
