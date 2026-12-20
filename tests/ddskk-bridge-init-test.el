;;; ddskk-bridge-init-test.el --- Smoke tests for ddskk-bridge-init.el  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; tests/run-init-test.sh から実行する。HOME を一時ディレクトリにして
;; ddskk-bridge-init.el を読み込んだ Emacs で、基準設定（init.el の leaf ddskk）の
;; 挙動をキーマクロで確認する。SKK-JISYO.L を使う（テスト用辞書は後で用意する）。

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'skk-server)

(defun ddskk-bridge-test--type (keys)
  "Type KEYS into a fresh buffer starting in latin mode; return its text."
  (with-temp-buffer
    (switch-to-buffer (current-buffer))
    (skk-mode 1)
    (skk-latin-mode 1)
    (execute-kbd-macro (kbd keys))
    (buffer-substring-no-properties (point-min) (point-max))))

(ert-deftest ddskk-bridge-init-latin-start ()
  (should (equal (ddskk-bridge-test--type "abc") "abc")))

(ert-deftest ddskk-bridge-init-cj-hiragana ()
  (should (equal (ddskk-bridge-test--type "C-j aiu") "あいう")))

(ert-deftest ddskk-bridge-init-cl-ascii ()
  ;; 既定は DDSKK と同じ l だけ。C-l は設定すると使える。
  (pcase-dolist (`(,init . ,expected)
                 '(("\n" . (nil ("か" "か" nil latin)))
                   ("(keymap-set ddskk-bridge-j-mode-map \"C-l\" #'skk-latin-mode)\n"
                    . (nil ("か" "か" t latin)))))
    (should (equal (ddskk-bridge-init-test--eval-with
                    init
                    '(list (type ?\C-j ?k ?a ?l ?k ?a)
                           (type ?\C-j ?k ?a)
                           (plist-get (ddskk-engine-key "a" ?\C-l) :handled)
                           (progn (type ?l) ddskk-engine-mode)))
                   expected))))

(ert-deftest ddskk-bridge-init-rom-kana-rules ()
  (should (equal (ddskk-bridge-test--type "C-j kalla xn xx z, z. la , .")
                 "かっあんっ,.ぁ、。")))

(ert-deftest ddskk-bridge-init-henkan-cj ()
  (should (equal (ddskk-bridge-test--type "C-j Kanji SPC C-j") "漢字")))

(ert-deftest ddskk-bridge-init-egg-like-newline ()
  (should (equal (ddskk-bridge-test--type "C-j Kanji SPC RET") "漢字")))

(ert-deftest ddskk-bridge-init-cg-cancel ()
  (should (equal (ddskk-bridge-test--type "C-j Kanji C-g") "")))

(ert-deftest ddskk-bridge-init-kininaru ()
  (should (equal (ddskk-bridge-test--type "C-j KiNInaru") "気になる")))

(ert-deftest ddskk-bridge-init-no-record-or-study ()
  (ddskk-bridge-test--type "C-j Kanji SPC C-j")
  (should-not skk-keep-record)
  (should-not (file-exists-p skk-record-file))
  (should-not (featurep 'skk-study)))

(ert-deftest ddskk-bridge-init-user-directory ()
  (should (string-prefix-p (expand-file-name "~/.ddskk-bridge/user/")
                           (expand-file-name skk-jisyo))))

;; DDSKK は skkserv への接続に一度失敗すると skk-server-host を nil にする。
;; 先に走る他のテストで書き換えられる前の値を、読み込み時に記録する。
(defconst ddskk-bridge-init-test--server-host skk-server-host)

(defvar ddskk-engine-test--clipboard)

(ert-deftest ddskk-bridge-init-no-clipboard-writes ()
  ;; kill は Windows のクリップボードに書かない（画面のない Emacs では空にしてしまう）。
  (should-not select-enable-clipboard)
  (should-not interprogram-cut-function)
  (should-not interprogram-paste-function)
  (let ((ddskk-engine-test--clipboard "貼る")
        (c (ddskk-engine-test--fresh-context)))
    (ddskk-engine-test--run "C-j Hoge SPC SPC C-l abc SPC def" c)
    (let ((kill-ring nil))
      (should (equal (nth 1 (ddskk-engine-test--registration
                             (cadr (ddskk-engine-test--run "C-<backspace> C-v" c))))
                     "abc 貼る")))))

(ert-deftest ddskk-bridge-init-no-dictionary-server ()
  ;; 候補を使い切っても skkserv に接続しない（Windows では約 4 秒止まる）。
  (should-not ddskk-bridge-init-test--server-host)
  (let ((process-environment (cons "SKKSERVER" process-environment))
        (skk-server-host ddskk-bridge-init-test--server-host)
        (skk-servers-list nil)
        (skkserv-process nil)
        (connected nil))
    (cl-letf (((symbol-function 'open-network-stream)
               (lambda (&rest args) (push args connected) nil)))
      (should-not (skk-open-server)))
    (should-not connected)))

;;;; 個人設定の間違い

(defun ddskk-bridge-init-test--eval-with (settings form &optional site)
  "Start DDSKK in another Emacs with SETTINGS as the personal settings.
SITE, if non-nil, is the text of the installation's site-start.el.
Return (ERRORS VALUE): the reported errors and the value of FORM,
evaluated after the session \"a\" was opened.  In FORM, (type EVENT...)
types keys and returns the committed text."
  (let ((file (make-temp-file "ddskk-init" nil ".el" settings))
        (site-file (make-temp-file "ddskk-site" nil ".el" (or site "")))
        (init (locate-library "ddskk-bridge-init")))
    (unwind-protect
        (with-temp-buffer
          (call-process
           (expand-file-name invocation-name invocation-directory) nil '(t nil) nil
           "-Q" "--batch" "-L" (file-name-directory init) "-l" init
           "--eval"
           (format "%S" `(progn
                           (setq skk-init-file ,(file-name-sans-extension file))
                           (setq ddskk-bridge-site-file ,(and site site-file))
                           (require 'ddskk-engine)
                           (ddskk-engine-open "a")
                           (defun type (&rest events)
                             (mapconcat (lambda (event)
                                          (plist-get (ddskk-engine-key "a" event) :commit))
                                        events ""))
                           ;; 日本語は \\x... で書き、端末の文字コードによらないようにする。
                           (let ((print-escape-multibyte t))
                             (princ (concat "RESULT"
                                            (prin1-to-string
                                             (let ((value ,form))
                                               (list ddskk-bridge-config-errors value)))))))))
          (goto-char (point-min))
          (should (search-forward "RESULT" nil t))
          (read (current-buffer)))
      (delete-file file)
      (delete-file site-file))))

(defun ddskk-bridge-init-test--start-with (settings)
  "Start DDSKK with SETTINGS; return (ERRORS EGG-LIKE-NEWLINE KANA).
KANA is what typing \"ka\" gives after C-j."
  (pcase-let ((`(,errors ,values)
               (ddskk-bridge-init-test--eval-with
                settings '(list skk-egg-like-newline (type ?\C-j ?k ?a)))))
    (cons errors values)))

(ert-deftest ddskk-bridge-init-good-settings-report-nothing ()
  (should (equal (ddskk-bridge-init-test--start-with "(setq skk-egg-like-newline t)\n")
                 '(nil t "か"))))

;; エラーの手前までの設定で動き、行番号が分かる。
(ert-deftest ddskk-bridge-init-survives-load-errors ()
  (pcase-dolist (`(,settings ,line ,reason)
                 '(("(setq skk-egg-like-newline t)\n\n(no-such\n 1)\n" 3 "no-such")
                   ("(setq skk-egg-like-newline t)\n\n(setq a 1\n" 3 "閉じていません")
                   ("(setq skk-egg-like-newline t)\n)\n" 2 "Invalid read syntax")
                   ("(setq skk-egg-like-newline t)\n(signal 'quit nil)\n" 2 "Quit")))
    (pcase-let ((`(,errors ,egg ,kana) (ddskk-bridge-init-test--start-with settings)))
      (should (= (length errors) 1))
      (should (string-match-p (format "\\.el:%d: .*%s" line reason) (car errors)))
      (should (eq egg t))
      (should (equal kana "か")))))

;; 値がおかしくて起動できなければ、個人設定なしで動く。
(ert-deftest ddskk-bridge-init-survives-bad-values ()
  (pcase-let ((`(,errors ,egg ,kana)
               (ddskk-bridge-init-test--start-with
                "(setq skk-egg-like-newline t)\n(setq skk-rom-kana-rule-list 5)\n")))
    (should (= (length errors) 1))
    (should (string-match-p "個人設定を使わずに" (car errors)))
    (should (eq egg nil))
    (should (equal kana "か"))))

;; 確定のキーを変えても、C-j は変換中も効く。
(ert-deftest ddskk-bridge-init-cj-with-another-kakutei-key ()
  (should (equal (ddskk-bridge-init-test--eval-with
                  "(setq skk-kakutei-key \"\\C-k\")\n"
                  '(list (type ?\C-j ?K ?a ?\C-j) (type ?K ?a ?\C-k)))
                 '(nil ("か" "か")))))

;; `skk-verbose' の案内は、出る前にキーを待つ。IME では待たない。
(ert-deftest ddskk-bridge-init-verbose-does-not-wait ()
  (pcase-let ((`(,errors (,text ,seconds))
               (ddskk-bridge-init-test--eval-with
                "(setq skk-verbose t)\n"
                '(progn
                   (type ?\C-j ?K ?a ?\C-j)    ; 辞書の読み込みは測らない
                   (let ((start (float-time)))
                     (list (type ?K ?a ?\C-j) (- (float-time) start)))))))
    (should-not errors)
    (should (equal text "か"))
    (should (< seconds 1))))

;;;; IME が受け取るキー

(ert-deftest ddskk-bridge-keys-defaults ()
  (should (equal (ddskk-bridge-init-test--eval-with "\n" 'ddskk-bridge-keys-taken)
                 '(nil ((start ("j" "ctrl"))
                        (latin ("j" "ctrl"))
                        (japanese ("j" "ctrl"))
                        (henkan ("backspace" "ctrl") ("delete") ("delete" "ctrl")
                                ("down") ("end") ("escape") ("g" "ctrl") ("home")
                                ("j" "ctrl") ("left") ("left" "ctrl") ("return")
                                ("right") ("right" "ctrl") ("up") ("v" "ctrl")
                                ("z" "ctrl")))))))

;; C-j をほかのキーに変える。元のキーは受け取らない。
(ert-deftest ddskk-bridge-keys-rebound ()
  (should
   (equal
    (ddskk-bridge-init-test--eval-with
     "(keymap-set ddskk-bridge-latin-mode-map \"<henkan>\" #'ddskk-bridge-hiragana-set)
(keymap-unset ddskk-bridge-latin-mode-map \"C-j\" t)
(keymap-set ddskk-bridge-j-mode-map \"<nonconvert>\" #'skk-latin-mode)
(keymap-set ddskk-bridge-j-mode-map \"S-SPC\" #'skk-latin-mode)
(keymap-unset ddskk-bridge-j-mode-map \"C-j\" t)\n"
     '(let ((handled (lambda (event)
                       (and (plist-get (ddskk-engine-key "a" event) :handled) t))))
        (list ddskk-bridge-keys-taken
              (funcall handled ?\C-j) (funcall handled 'henkan) (type ?k ?a)
              (funcall handled ?\C-l) (funcall handled 'muhenkan) ddskk-engine-mode
              (funcall handled 'henkan) ddskk-engine-mode
              (funcall handled (aref (kbd "S-SPC") 0)) ddskk-engine-mode)))
    '(nil (((start ("henkan"))
            (latin ("henkan"))
            (japanese ("muhenkan") ("space" "shift"))
            (henkan ("backspace" "ctrl") ("delete") ("delete" "ctrl")
                    ("down") ("end") ("escape") ("g" "ctrl") ("home")
                    ("j" "ctrl") ("left") ("left" "ctrl") ("return")
                    ("right") ("right" "ctrl") ("up") ("v" "ctrl")
                    ("z" "ctrl")))
           nil t "か" nil t latin t hiragana t latin)))))

;; 変換中は keymap だけで決める。名前が skk- で始まる命令でも、Emacs 全体の
;; keymap にしかなければ何もしない。`ddskk-bridge-pass-to-ddskk' で渡せる。
(ert-deftest ddskk-bridge-keys-composing-by-keymap ()
  (should
   (equal
    (ddskk-bridge-init-test--eval-with
     "(global-set-key (kbd \"C-o\") #'skk-kakutei)
(defun my/commit () (interactive) (skk-kakutei))
(global-set-key (kbd \"C-t\") #'my/commit)
(keymap-set ddskk-bridge-henkan-map \"C-t\" #'ddskk-bridge-pass-to-ddskk)\n"
     '(list (type ?\C-j ?K ?a ?\C-o)
            (plist-get (ddskk-engine-key "a" nil) :preedit)
            (type ?\C-t)))
    '(nil ("" "▽か" "か")))))

;; 自分で書いた命令を、未確定がないときも変換中も使える。
(ert-deftest ddskk-bridge-keys-user-commands ()
  (should
   (equal
    (ddskk-bridge-init-test--eval-with
     "(defun my/insert () (interactive) (insert \"!!\"))
(keymap-set ddskk-bridge-j-mode-map \"C-o\" #'my/insert)
(defun my/commit () (interactive) (skk-kakutei))
(keymap-set skk-j-mode-map \"C-n\" #'my/commit)
(keymap-unset ddskk-bridge-henkan-map \"<escape>\" t)
(keymap-set ddskk-bridge-henkan-map \"C-;\" #'keyboard-quit)\n"
     '(list (type ?\C-j ?\C-o)
            (type ?K ?a ?n ?j ?i ?\s ?\C-n)
            (progn (type ?K ?a 'escape)
                   (plist-get (ddskk-engine-key "a" nil) :preedit))
            (progn (type (aref (kbd "C-;") 0))
                   (plist-get (ddskk-engine-key "a" nil) :preedit))))
    '(nil ("!!" "漢字" "▽か" "")))))

;; 受け取れないキーは理由を残して無視し、ほかの設定は使う。
;; インストールの選択肢「Emacs のキー」（site-start.el）。個人設定で戻せる。
(ert-deftest ddskk-bridge-keys-emacs-keys ()
  (let ((form '(list (cdr (assq 'henkan ddskk-bridge-keys-taken))
                     (type ?\C-j ?K ?a ?n ?j ?i ?\C-b ?\C-b ?\C-d ?\C-a ?\C-f ?\C-h ?\C-e ?\C-j)))
        (henkan '(("a" "ctrl") ("b" "ctrl") ("backspace" "ctrl") ("d" "ctrl") ("delete")
                  ("delete" "ctrl") ("down") ("e" "ctrl") ("end") ("escape") ("f" "ctrl")
                  ("g" "ctrl") ("h" "ctrl") ("home") ("j" "ctrl") ("left") ("left" "ctrl")
                  ("return") ("right") ("right" "ctrl") ("up") ("v" "ctrl") ("z" "ctrl"))))
    (should (equal (ddskk-bridge-init-test--eval-with "\n" form "(ddskk-bridge-emacs-keys)\n")
                   `(nil (,henkan "じ"))))
    (should (equal (ddskk-bridge-init-test--eval-with
                    "(keymap-unset ddskk-bridge-henkan-map \"C-h\" t)\n" form
                    "(ddskk-bridge-emacs-keys)\n")
                   `(nil (,(remove '("h" "ctrl") henkan) "かじ"))))
    ;; site-start.el の間違いも、知らせるだけで入力を止めない。
    (pcase-let ((`(,errors ,kana)
                 (ddskk-bridge-init-test--eval-with "\n" '(type ?\C-j ?k ?a) "(no-such)\n")))
      (should (= (length errors) 1))
      (should (string-match-p "site.*no-such" (car errors)))
      (should (equal kana "か")))))

(ert-deftest ddskk-bridge-keys-translations-rejected ()
  ;; キーの読み替え（キーボードマクロ）は henkan-map で 1 キーだけ。
  (pcase-let
      ((`(,errors ,taken)
        (ddskk-bridge-init-test--eval-with
         "(keymap-set ddskk-bridge-henkan-map \"<f13>\" \"C-x C-f\")
(keymap-set ddskk-bridge-j-mode-map \"<f14>\" \"C-b\")\n"
         'ddskk-bridge-keys-taken)))
    (should (= (length errors) 2))
    (dolist (text '("<f13>: .*1 キー" "<f14>: .*henkan-map だけ"))
      (should (cl-some (lambda (e) (string-match-p text e)) errors)))
    (should-not (assoc "f13" (alist-get 'henkan taken)))
    (should (equal (alist-get 'japanese taken) '(("j" "ctrl"))))))

(ert-deftest ddskk-bridge-keys-rejected ()
  (pcase-let
      ((`(,errors ,taken)
        (ddskk-bridge-init-test--eval-with
         "(keymap-set ddskk-bridge-latin-mode-map \"a\" #'ddskk-bridge-hiragana-set)
(keymap-set ddskk-bridge-latin-mode-map \"C-x C-j\" #'ddskk-bridge-hiragana-set)
(keymap-set ddskk-bridge-latin-mode-map \"M-j\" #'ddskk-bridge-hiragana-set)
(keymap-set ddskk-bridge-latin-mode-map \"<no-such-key>\" #'ddskk-bridge-hiragana-set)
(keymap-set ddskk-bridge-latin-mode-map \"C-o\" 'no-such-command)
(keymap-set ddskk-bridge-latin-mode-map \"RET\" #'ddskk-bridge-hiragana-set)
(keymap-set ddskk-bridge-latin-mode-map \"<f13>\" #'ddskk-bridge-hiragana-set)\n"
         'ddskk-bridge-keys-taken)))
    (should (= (length errors) 6))
    (dolist (text '("キー a: " "キー C-x: 2 打鍵" "Alt" "<no-such-key>: IME" "C-o: .*命令では" "RET: "))
      (should (cl-some (lambda (e) (string-match-p text e)) errors)))
    (should (equal (alist-get 'latin taken)
                   '(("f13") ("j" "ctrl"))))))

;; Emacs のどの書き方でも、打ったキーと一致する。
(ert-deftest ddskk-bridge-keys-notations ()
  (pcase-dolist (`(,notation . ,keys)
                 '(("C-SPC" ("space" "ctrl")) ("C-S-SPC" ("space" "ctrl" "shift"))
                   ("C-RET" ("return" "ctrl")) ("C-<return>" ("return" "ctrl"))
                   ("C-TAB" ("tab" "ctrl")) ("<backtab>" ("tab" "shift"))
                   ("S-TAB" ("tab" "shift"))
                   ("C-m" ("m" "ctrl") ("return")) ("C-_" ("_" "ctrl"))
                   ("C-;" (";" "ctrl")) ("C-S-x" ("x" "ctrl" "shift"))
                   ("C-<f1>" ("f1" "ctrl")) ("<convert>" ("henkan"))
                   ("S-<left>" ("left" "shift")) ("ESC" ("escape"))
                   ("C-<deletechar>" ("delete" "ctrl"))
                   ("S-a") ("C-S-;") ("s-x") ("M-x")))
    (let ((map (make-sparse-keymap))
          (ddskk-bridge-config-errors nil))
      (keymap-set map notation #'ignore)
      (cl-letf (((symbol-function 'ddskk-bridge--config-error)
                 (lambda (&rest _) (push t ddskk-bridge-config-errors))))
        (ert-info (notation)
          (should (equal (ddskk-bridge-keys--collect 'japanese map) keys))
          (should (eq (null keys) (and ddskk-bridge-config-errors t)))
          (pcase-dolist (`(,symbol . ,modifiers) keys)
            (should (eq (ddskk-bridge-keys-command
                         map (ddskk-bridge-keys-event symbol modifiers))
                        'ignore))))))))

;; 日本語入力へ移るキーがなくなったら、C-j を残す。
(ert-deftest ddskk-bridge-keys-always-a-way-in ()
  (pcase-let ((`(,errors ,value)
               (ddskk-bridge-init-test--eval-with
                "(keymap-unset ddskk-bridge-latin-mode-map \"C-j\" t)\n"
                '(list (alist-get 'start ddskk-bridge-keys-taken) (type ?\C-j ?k ?a)))))
    (should (= (length errors) 1))
    (should (equal value '((("j" "ctrl")) "か")))))

;;;; 色・表示文字・使わないアプリ

(defconst ddskk-bridge-init-test--dir
  (file-name-directory (or load-file-name buffer-file-name)))

(ert-deftest ddskk-bridge-frontend-regexps ()
  (let ((case-fold-search t) (count 0))
    (with-temp-buffer
      (insert-file-contents
       (expand-file-name "fixtures/application-regexps.txt" ddskk-bridge-init-test--dir))
      (dolist (line (split-string (buffer-string) "\n" t))
        (unless (string-prefix-p "#" line)
          (pcase-let ((`(,regexp ,translated ,name ,match) (split-string line "\t")))
            (cl-incf count)
            (ert-info (line)
              (should (equal (ddskk-bridge-frontend-translate-regexp regexp) translated))
              (should (eq (and (string-match-p regexp name) t) (equal match "t"))))))))
    (should (> count 20)))
  (dolist (regexp '("\\(a\\)\\1" "\\s-" "\\_<a" "[[:nonascii:]]" "\\(" "[a"))
    (ert-info (regexp)
      (should-error (ddskk-bridge-frontend-translate-regexp regexp)))))

(ert-deftest ddskk-bridge-frontend-defaults ()
  (should (equal (ddskk-bridge-init-test--eval-with
                  "\n" '(list ddskk-bridge-frontend-values ddskk-bridge-disabled-patterns))
                 '(nil (nil ("\\Aemacs"))))))

(ert-deftest ddskk-bridge-frontend-message-timeout ()
  (pcase-dolist (`(,value ,ms ,errors)
                 '(("5" nil 0) ("10" 10000 0) ("2.5" 2500 0) ("nil" 0 0)
                   ("0" nil 1) ("-1" nil 1) ("\"5\"" nil 1)))
    (pcase-let ((`(,errs ,values)
                 (ddskk-bridge-init-test--eval-with
                  (format "(setq ddskk-bridge-message-timeout %s)\n" value)
                  'ddskk-bridge-frontend-values)))
      (should (equal (list value (length errs) (alist-get 'message_timeout_ms values))
                     (list value errors ms))))))

(ert-deftest ddskk-bridge-frontend-settings ()
  (should
   (equal
    (ddskk-bridge-init-test--eval-with
     "(set-face-attribute 'ddskk-bridge-panel nil :foreground \"gray90\" :background \"#123\")
(custom-set-faces '(ddskk-bridge-panel-key ((t (:foreground \"Dark Slate Blue\")))))
(setq ddskk-bridge-mode-labels '((hiragana . \"か\") (latin . \"_\")))
(add-to-list 'ddskk-bridge-disabled-applications \"mstsc\")\n"
     '(list ddskk-bridge-frontend-values ddskk-bridge-disabled-patterns))
    '(nil (((panel_colors (foreground . "#e5e5e5") (background . "#112233")
                          (key_foreground . "#483d8b"))
            (mode_labels (hiragana . "か") (latin . "_")))
           ("mstsc" "\\Aemacs"))))))

;; 使えない値は理由を残し、その項目だけ既定に戻す。
(ert-deftest ddskk-bridge-frontend-rejected ()
  (pcase-let
      ((`(,errors ,values)
        (ddskk-bridge-init-test--eval-with
         "(set-face-attribute 'ddskk-bridge-panel nil :foreground \"no-such-color\" :background \"white\")
(setq ddskk-bridge-mode-labels '((hiragana . \"かな\") (katakana . \"カ\") (kana . \"か\")))
(setq ddskk-bridge-disabled-applications (list \"foo\" #'ignore \"\\\\(\" \"\"))\n"
         '(list ddskk-bridge-frontend-values ddskk-bridge-disabled-patterns))))
    (should (equal values '(((panel_colors (background . "#ffffff"))
                             (mode_labels (katakana . "カ")))
                            ("foo"))))
    (should (= (length errors) 6))
    (should (cl-some (lambda (e) (string-match-p "関数 は使えません" e)) errors))))

;; 値がおかしくて個人設定なしで起動したら、色も既定に戻る。
(ert-deftest ddskk-bridge-frontend-reset-on-fallback ()
  (pcase-let ((`(,errors ,values)
               (ddskk-bridge-init-test--eval-with
                "(set-face-attribute 'ddskk-bridge-panel nil :foreground \"red\")
(setq skk-rom-kana-rule-list 5)\n"
                'ddskk-bridge-frontend-values)))
    (should errors)
    (should-not values)))

(ert-deftest ddskk-bridge-network-local-only ()
  ;; この PC の中にはつながり、外にはつながらない（接続を試みる前に止まる）。
  (let* ((server (make-network-process
                  :name "ddskk-bridge-test-network" :server t :host "127.0.0.1"
                  :service t :family 'ipv4 :noquery t))
         (port (process-contact server :service)))
    (unwind-protect
        (progn
          (dolist (host '("127.0.0.1" local))
            (delete-process (make-network-process
                             :name "c" :host host :service port :family 'ipv4)))
          (delete-process (open-network-stream "c" nil "127.0.0.1" port)))
      (delete-process server)))
  ;; 192.0.2.0/24 と .invalid は例示用で、実在しない。
  (dolist (args '((:host "192.0.2.1" :service 80)
                  (:host "example.invalid" :service 80)
                  (:host "127.0.0.1.example.invalid" :service 80)
                  (:host "localhost\n.example.invalid" :service 80)
                  (:remote [192 0 2 1 80])
                  (:host "127.0.0.1" :remote [192 0 2 1 80])
                  (:server t :service t)
                  (:server t :host "0.0.0.0" :service t)))
    (let ((err (should-error (apply #'make-network-process :name "c" args))))
      (should (string-match-p "does not connect to other" (error-message-string err)))))
  (should-error (open-network-stream "c" nil "192.0.2.1" 80)))

(ert-deftest ddskk-bridge-network-tells-about-servers ()
  (let ((told (lambda (host list)
                (let ((skk-server-host host) (skk-servers-list list)
                      (ddskk-bridge-config-errors nil))
                  (ddskk-bridge-network-finish)
                  (length ddskk-bridge-config-errors)))))
    (should (= 0 (funcall told nil nil)))
    (should (= 0 (funcall told "127.0.0.1" '(("localhost" nil nil 1178)))))
    (should (= 1 (funcall told "192.0.2.1" '(("192.0.2.1" nil nil 1178)))))
    (should (= 1 (funcall told nil '(("dict.example.invalid" nil nil 1178)))))))

;; 辞書を足す関数。置き場は一時フォルダー（HOME と、仮のインストール先）。
(defmacro ddskk-bridge-test--with-dictionaries (files &rest body)
  "Run BODY with FILES, a list of (PLACE NAME CODING TEXT)."
  (declare (indent 1))
  `(let* ((root (file-name-as-directory (make-temp-file "ddskk-dict" t)))
          (ddskk-bridge-root (expand-file-name "app/" root))
          (process-environment (cons (concat "HOME=" root) process-environment))
          (skk-extra-jisyo-file-list nil)
          (skk-itaiji-jisyo nil)
          (skk-search-prog-list skk-search-prog-list)
          (ddskk-bridge-config-errors nil)
          (dir (lambda (place) (if (eq place 'app) (expand-file-name "dict/" ddskk-bridge-root)
                                 (expand-file-name ".ddskk-bridge/jisyo/" root)))))
     (unwind-protect
         (progn
           (pcase-dolist (`(,place ,name ,coding ,text) ,files)
             (make-directory (funcall dir place) t)
             (let ((coding-system-for-write coding))
               (write-region text nil (expand-file-name name (funcall dir place)) nil 'silent)))
           ,@body)
       (delete-directory root t))))

(ert-deftest ddskk-bridge-add-jisyo-finds-files ()
  (ddskk-bridge-test--with-dictionaries
      '((app "SKK-JISYO.geo" euc-jp ";; -*- coding: euc-jp -*-\n;; okuri-ari entries.\n;; okuri-nasi entries.\nあ /亜/\n")
        (app "SKK-JISYO.zipcode" euc-jis-2004 ";; -*- coding: euc-jis-2004 -*-\n;; okuri-ari entries.\n;; okuri-nasi entries.\n1 /一/\n")
        (app "SKK-JISYO.itaiji" euc-jp ";; okuri-ari entries.\n;; okuri-nasi entries.\n亜 /亞/\n")
        (app "both" euc-jp ";; okuri-ari entries.\n;; okuri-nasi entries.\nあ /亜/\n")
        (user "both" utf-8 ";; okuri-ari entries.\n;; okuri-nasi entries.\nあ /亜/\n")
        (user "odd" utf-8 ";; coding: no-such-coding\n;; okuri-ari entries.\n;; okuri-nasi entries.\nあ /亜/\n"))
    (dolist (name '("SKK-JISYO.zipcode" "SKK-JISYO.geo" "both" "odd" "SKK-JISYO.itaiji" "SKK-JISYO.geo"))
      (ddskk-bridge-add-jisyo name))
    (ddskk-bridge-add-jisyo (expand-file-name "both" (funcall dir 'app)))
    (should (equal skk-extra-jisyo-file-list
                   (mapcar (lambda (e) (cons (expand-file-name (nth 1 e) (funcall dir (car e))) (nth 2 e)))
                           '((app "SKK-JISYO.zipcode" euc-jis-2004) (app "SKK-JISYO.geo" euc-jp)
                             (user "both" utf-8) (user "odd" utf-8) (app "both" euc-jp)))))
    (should (equal (file-name-nondirectory (car skk-itaiji-jisyo)) "SKK-JISYO.itaiji"))
    (should-not ddskk-bridge-config-errors)
    ;; ない辞書は知らせるだけ。
    (ddskk-bridge-add-jisyo "SKK-JISYO.none")
    (should (= 1 (length ddskk-bridge-config-errors)))
    ;; SKK の辞書でないものも。
    ;; 英語版の Windows では、指定しないと文字コードを尋ねられて止まる。
    (let ((coding-system-for-write 'utf-8))
      (write-region "あ 亜\n" nil (expand-file-name "notes.txt" (funcall dir 'user)) nil 'silent))
    (ddskk-bridge-add-jisyo "notes.txt")
    (should (= 2 (length ddskk-bridge-config-errors)))
    (should (= 5 (length skk-extra-jisyo-file-list)))))

(ert-deftest ddskk-bridge-add-jisyo-order ()
  (ddskk-bridge-test--with-dictionaries
      '((user "test-first-1" utf-8 ";; okuri-ari entries.\n;; okuri-nasi entries.\nかんじ /先一/\n")
        (user "test-first-2" utf-8 ";; okuri-ari entries.\n;; okuri-nasi entries.\nかんじ /先二/\n")
        (user "test-after" utf-8 ";; okuri-ari entries.\n;; okuri-nasi entries.\nかんじ /後/\n"))
    (ddskk-bridge-add-jisyo "test-after")
    (dotimes (_ 2)
      (ddskk-bridge-add-jisyo "test-first-1" 'first)
      (ddskk-bridge-add-jisyo "test-first-2" 'first))
    (unwind-protect
        (let* ((skk-henkan-key "かんじ") (skk-henkan-okurigana nil) (skk-okuri-char nil)
               (found (seq-mapcat (lambda (form) (copy-sequence (eval form t))) skk-search-prog-list))
               (place (lambda (word) (seq-position found word))))
          (should (< (funcall place "先一") (funcall place "先二")
                     (funcall place "漢字") (funcall place "後"))))
      (dolist (name '("test-first-1" "test-first-2" "test-after"))
        (when (get-buffer (concat " *" name "*")) (kill-buffer (concat " *" name "*")))))))

(ert-deftest ddskk-bridge-main-dictionary ()
  (ddskk-bridge-test--with-dictionaries '((app "SKK-JISYO.geo" euc-jp ""))
    (should (equal (file-name-directory (car (ddskk-bridge-dictionaries-base)))
                   (expand-file-name "~/.ddskk-bridge/"))))
  (ddskk-bridge-test--with-dictionaries '((app "SKK-JISYO.S" euc-jp "") (app "SKK-JISYO.ML" euc-jp ""))
    (should (equal (file-name-nondirectory (car (ddskk-bridge-dictionaries-base))) "SKK-JISYO.ML"))))

;; pdmp（ddskk-bridge-dump.el）から起動したときにすること。
(ert-deftest ddskk-bridge-start-sets-the-user-paths ()
  (let ((skk-jisyo "/where/the/dump/was/made/jisyo")
        (skk-init-file "/where/the/dump/was/made/init")
        (load-path nil))
    (should (memq 'skk-jisyo (ddskk-bridge--user-path-variables)))
    (should (memq 'skk-study-file (ddskk-bridge--user-path-variables)))
    (should-not (memq 'skk-user-directory (ddskk-bridge--user-path-variables)))
    (ddskk-bridge--start)
    (should (equal skk-jisyo (expand-file-name "jisyo" skk-user-directory)))
    (should (equal skk-init-file (expand-file-name "init" skk-user-directory)))
    (should (equal load-path (list ddskk-bridge-ddskk-directory)))))

(ert-deftest ddskk-bridge-preloaded-dictionaries ()
  (let ((entries ";; okuri-ari entries.\n;; okuri-nasi entries.\nあ /亜/\n"))
    (ddskk-bridge-test--with-dictionaries
        `((app "SKK-JISYO.geo" euc-jp ,entries)
          (app "SKK-JISYO.jinmei" euc-jp ,entries)
          (app "SKK-JISYO.law" euc-jp ,entries)
          (user "SKK-JISYO.jinmei" utf-8 ,entries))
      (let ((skk-large-jisyo nil)
            (skk-cdb-large-jisyo nil)
            (ddskk-bridge-dictionaries--preloaded nil)
            (names '(" *SKK-JISYO.geo*" " *SKK-JISYO.jinmei*" " *SKK-JISYO.law*")))
        (unwind-protect
            (progn
              ;; インストール先の辞書だけを読む。
              (ddskk-bridge-dictionaries-preload)
              (should (= 3 (length ddskk-bridge-dictionaries--preloaded)))
              (should (seq-every-p #'get-buffer names))
              ;; 個人設定: geo はインストール先のもの、jinmei は自分で置いたもの。
              ;; law は使わない。
              (ddskk-bridge-add-jisyo "SKK-JISYO.geo")
              (ddskk-bridge-add-jisyo "SKK-JISYO.jinmei")
              (ddskk-bridge-dictionaries-drop-unused)
              (should (get-buffer " *SKK-JISYO.geo*"))
              ;; 名前が同じ別のファイル: 残すと、DDSKK はこのバッファを使ってしまう。
              (should-not (get-buffer " *SKK-JISYO.jinmei*"))
              (should-not (get-buffer " *SKK-JISYO.law*"))
              (should-not ddskk-bridge-dictionaries--preloaded))
          (dolist (name names)
            (when (get-buffer name) (kill-buffer name))))))))

(provide 'ddskk-bridge-init-test)
;;; ddskk-bridge-init-test.el ends here
