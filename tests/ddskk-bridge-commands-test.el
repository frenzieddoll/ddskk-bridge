;;; ddskk-bridge-commands-test.el --- Tests for commands in dictionaries  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; 辞書の候補に書いた `ddskk-bridge-on-commit' を、エンジンを通して確かめる。

;;; Code:

(require 'ert)
(require 'ddskk-engine)
(require 'ddskk-engine-test)
(require 'ddskk-bridge-commands)

(defconst ddskk-bridge-commands-test--root
  (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name)))
  "The top folder of the repository.")

(defvar ddskk-bridge-commands-test--ran nil
  "What the test commands did, newest first.")

(defun ddskk-bridge-commands-test--note (what)
  "Note that a test command did WHAT."
  (push what ddskk-bridge-commands-test--ran))

(defconst ddskk-bridge-commands-test--entries
  "@ask /(ddskk-bridge-on-commit \"[確かめる]\" '(when (yes-or-no-p \"する？ \") (ddskk-bridge-commands-test--note 'ask)))/
@fail /(ddskk-bridge-on-commit \"[失敗]\" (lambda () (error \"だめでした\")))/
@two /(ddskk-bridge-on-commit \"[一つ目]\" '(ddskk-bridge-commands-test--note 'one))/(ddskk-bridge-on-commit \"[二つ目]\" '(ddskk-bridge-commands-test--note 'two))/
"
  "The okuri-nasi entries of the test dictionary.")

(defmacro ddskk-bridge-commands-test--with (&rest body)
  "Run BODY with the test dictionary of commands in use."
  (declare (indent 0))
  `(let ((file (make-temp-file "ddskk-commands" nil ".jisyo")))
     (unwind-protect
         (progn
           ;; 英語版の Windows では、指定しないと文字コードを尋ねられて止まる。
           (let ((coding-system-for-write 'utf-8))
             (with-temp-file file
               (insert ";; okuri-ari entries.\n;; okuri-nasi entries.\n"
                       ddskk-bridge-commands-test--entries)))
           (ddskk-engine-test--with ((skk-extra-jisyo-file-list (list (cons file 'utf-8))))
             (setq ddskk-bridge-commands-test--ran nil)
             ,@body))
       (delete-file file))))

(defun ddskk-bridge-commands-test--run (keys)
  "Run KEYS from hiragana mode; return (DOCUMENT LAST-RESULT)."
  (pcase-let ((`(,text ,last ,_) (ddskk-engine-test--run (concat "C-j " keys))))
    (list (concat text (plist-get last :preedit)) last)))

(ert-deftest ddskk-bridge-commands-show-the-label ()
  (ddskk-bridge-commands-test--with
    (should (equal (car (ddskk-bridge-commands-test--run "/ @two SPC")) "▼[一つ目]"))
    (should (equal (car (ddskk-bridge-commands-test--run "/ @two SPC SPC")) "▼[二つ目]"))
    ;; 表示しただけでは何もしない。
    (should-not ddskk-bridge-commands-test--ran)))

(ert-deftest ddskk-bridge-commands-run-on-ret-and-c-j ()
  (ddskk-bridge-commands-test--with
    (dolist (commit '("RET" "C-j"))
      (setq ddskk-bridge-commands-test--ran nil)
      (pcase-let ((`(,document ,last)
                   (ddskk-bridge-commands-test--run (concat "/ @two SPC SPC " commit " a"))))
        ;; 文書には何も入らない（RET の改行も）。
        (should (equal (cons commit document) (cons commit "あ")))
        (should-not (plist-get last :composing))
        (should (equal ddskk-bridge-commands-test--ran '(two)))))))

(ert-deftest ddskk-bridge-commands-other-commits-drop-the-label ()
  (ddskk-bridge-commands-test--with
    (should (equal (car (ddskk-bridge-commands-test--run "/ @two SPC a")) "あ"))
    (should (equal (car (ddskk-bridge-commands-test--run "/ @two SPC C-g")) "▽@two"))
    (should (equal (car (ddskk-bridge-commands-test--run "/ @two SPC C-g C-g")) ""))
    (should-not ddskk-bridge-commands-test--ran)))

(ert-deftest ddskk-bridge-commands-not-learned ()
  (ddskk-bridge-commands-test--with
    (ddskk-bridge-commands-test--run "/ @two SPC RET / @two SPC a")
    (should-not (string-match-p "@two\\|on-commit" (ddskk-engine-test--jisyo)))
    ;; 確定しても、候補の順は変わらない。
    (should (equal (car (ddskk-bridge-commands-test--run "/ @two SPC SPC RET / @two SPC"))
                   "▼[一つ目]"))))

(ert-deftest ddskk-bridge-commands-ask ()
  (ddskk-bridge-commands-test--with
    (pcase-let ((`(,_ ,last) (ddskk-bridge-commands-test--run "/ @ask SPC RET")))
      (should (equal (plist-get (plist-get last :registration) :prompt)
                     "する？ (yes or no) ")))
    (ddskk-bridge-commands-test--run "/ @ask SPC RET n o RET")
    (should-not ddskk-bridge-commands-test--ran)
    (ddskk-bridge-commands-test--run "/ @ask SPC RET C-g")
    (should-not ddskk-bridge-commands-test--ran)
    (pcase-let ((`(,document ,last)
                 (ddskk-bridge-commands-test--run "/ @ask SPC RET y e s RET")))
      (should (equal document ""))
      (should-not (plist-get last :registration))
      (should (equal ddskk-bridge-commands-test--ran '(ask))))))

(ert-deftest ddskk-bridge-commands-errors ()
  (ddskk-bridge-commands-test--with
    (pcase-let ((`(,document ,last) (ddskk-bridge-commands-test--run "/ @fail SPC RET")))
      (should (equal document ""))
      (should (equal (plist-get last :message) "だめでした")))
    (should (equal (car (ddskk-bridge-commands-test--run "/ @fail SPC RET a")) "あ"))))

(ert-deftest ddskk-bridge-commands-menu ()
  ;; Emacs は OS のことをしない: yes と答えたキーの結果の :menu で、フロントエンドに頼む。
  (should-error (ddskk-bridge-menu "format-c") :type 'user-error)
  (let ((file (expand-file-name "dict/SKK-JISYO.bridge" ddskk-bridge-commands-test--root)))
    (ddskk-engine-test--with ((skk-extra-jisyo-file-list (list (cons file 'utf-8))))
      (pcase-let ((`(,_ ,last) (ddskk-bridge-commands-test--run "/ @log SPC RET y e s RET")))
        (should (equal (plist-get last :menu) "open-log")))
      (pcase-let ((`(,_ ,last) (ddskk-bridge-commands-test--run "/ @log SPC RET n o RET")))
        (should-not (plist-get last :menu)))
      (pcase-let ((`(,_ ,last) (ddskk-bridge-commands-test--run "a")))
        (should-not (plist-get last :menu))))))

(ert-deftest ddskk-bridge-commands-dictionary ()
  ;; 同梱の辞書: 並び順、IME のメニューにある操作だけ、確かめてから行う。
  (let* ((file (expand-file-name "dict/SKK-JISYO.bridge" ddskk-bridge-commands-test--root))
         (lines (with-temp-buffer
                  (insert-file-contents file)
                  (should (re-search-forward "^;; okuri-ari entries\\.\n;; okuri-nasi entries\\.\n" nil t))
                  (split-string (buffer-substring (point) (point-max)) "\n" t)))
         (heads (mapcar (lambda (line) (car (split-string line " "))) lines)))
    (should (equal heads (sort (copy-sequence heads) #'string<)))
    (should (equal (sort (copy-sequence ddskk-bridge-menu-commands) #'string<)
                   (sort (mapcar (lambda (line)
                                   (let ((form (car (read-from-string
                                                     (substring line (1+ (string-search "/" line)))))))
                                     (should (eq (car form) 'ddskk-bridge-on-commit))
                                     (should (stringp (nth 1 form)))
                                     (should (eq (car-safe (nth 2 form)) 'quote))
                                     (let ((command (nth 1 (nth 2 form))))
                                       (should (eq (car command) 'ddskk-bridge-menu-confirm))
                                       (nth 1 command))))
                                 lines)
                         #'string<)))))

(ert-deftest ddskk-bridge-commands-bundled ()
  ;; 同梱の辞書を引くと、ラベルを見せ、確定で尋ね、no なら何もしない。
  (let ((file (expand-file-name "dict/SKK-JISYO.bridge" ddskk-bridge-commands-test--root))
        called)
    (cl-letf (((symbol-function 'ddskk-bridge-menu) (lambda (command) (push command called))))
      (ddskk-engine-test--with ((skk-extra-jisyo-file-list (list (cons file 'utf-8))))
        (should (equal (car (ddskk-bridge-commands-test--run "/ @restart SPC"))
                       "▼[Emacs を再起動]"))
        (pcase-let ((`(,document ,last) (ddskk-bridge-commands-test--run "/ @restart SPC RET")))
          (should (equal document ""))
          (should (equal (plist-get (plist-get last :registration) :prompt)
                         "Emacs を再起動しますか？ (yes or no) ")))
        (ddskk-bridge-commands-test--run "/ @restart SPC RET n o RET")
        (should-not called)
        (ddskk-bridge-commands-test--run "/ @log SPC RET y e s RET")
        (should (equal called '("open-log")))))))

(provide 'ddskk-bridge-commands-test)
;;; ddskk-bridge-commands-test.el ends here
