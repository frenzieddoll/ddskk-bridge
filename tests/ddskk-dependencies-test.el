;;; ddskk-dependencies-test.el --- What we rely on in DDSKK  -*- lexical-binding: t; -*-

;;; Commentary:

;; DDSKK を更新したときに、どこを見直せばよいかを知るためのテストと報告。
;;
;; - テスト: lisp/ の中の skk- で始まる名前が、すべて今の DDSKK にあること。
;;   名前は lisp/ から集めるので、使うものが増えても書き足さなくてよい。
;; - 報告（tests/check-ddskk.sh）: 動きの中身にまで頼っている関数
;;   （`ddskk-dependencies-reviewed'）が、前に確かめたときから変わったか。

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'ddskk-engine)

(defvar ddskk-dependencies--root
  (file-name-directory (directory-file-name
                        (file-name-directory (or load-file-name buffer-file-name)))))

(defvar ddskk-dependencies--fingerprints
  (expand-file-name "tests/fixtures/ddskk-fingerprints.txt" ddskk-dependencies--root)
  "File with one \"FUNCTION HASH\" a line, for the DDSKK last reviewed.")

(defconst ddskk-dependencies-reviewed
  '((skk-henkan-show-candidates
     . "候補一覧のループ。read-event で待ち、skk-henkan-show-candidate-subr で表示する")
    (skk-henkan-show-candidate-subr
     . "置き換えている。引数は (keys candidates)、値は表示した数")
    (skk-henkan-candidate-list
     . "候補の表示のしかた。ddskk-engine--decorated が同じことをする")
    (skk-henkan-list-filter
     . "候補が増えるたびに呼ばれる。空の候補（nil）をこの後で除く")
    (skk-henkan-in-minibuff
     . "辞書登録。skk-henkan-count と skk-exit-show-candidates を直前に直す")
    (skk-henkan-1
     . "5 番目の候補から一覧に入る")
    (skk-show-num-type-info
     . "数値変換の説明を出すバッファの名前")
    (skk-insert-new-word
     . "値は (候補 . 注釈)")
    (skk-treat-strip-note-from-word
     . "候補を (語 . 注釈) に分ける")
    (skk-annotation-toggle-display-p
     . "置き換えている。skk-show-annotation の切り替え方")
    (skk-annotation-find-and-show
     . "置き換えている。画面に出すだけで、ほかの働きがないこと")
    (skk-insert
     . "同時打鍵（skk-sticky）の外側に付ける")
    (skk-sticky-double-p
     . "同時打鍵の判定。ddskk-engine--insert が待たずに同じことをする")
    (skk-kana-cleanup
     . "途中のローマ字の終え方。カーソル移動の前に呼ぶ")
    (skk-erase-prefix
     . "途中のローマ字を消す")
    (skk-henkan-off-by-quit
     . "C-g で ▽ をやめる")
    (skk-henkan-inactivate
     . "C-g で ▼ から ▽ に戻る")
    (skk-kakutei
     . "確定。skk-henkan-mode と skk-henkan-start-point の戻し方")
    (skk-study-update
     . "直前の確定との距離。skk-study-max-distance を補う")
    (skk-jisyo
     . "個人辞書の場所")
    (keyboard-quit@skk-ad
     . "C-g の働き。外からの取消でも、これを使う")
    (exit-minibuffer@skk-ad
     . "登録での RET。▼ の確定と、登録の終わり")
    (skk-insert@skk-sticky-ad-double
     . "同時打鍵の待ち。skk-sticky-key を nil にして避ける"))
  "DDSKK functions whose behavior, not only the name, we rely on.
Each is (FUNCTION . WHAT TO CHECK WHEN IT HAS CHANGED).")

(defun ddskk-dependencies--read-forms (file)
  "Return all the Lisp forms in FILE."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (let (forms)
      (condition-case nil
          (while t (push (read (current-buffer)) forms))
        (end-of-file nil))
      (nreverse forms))))

(defun ddskk-dependencies--symbols ()
  "Return the skk- symbols in lisp/, each with the files using it."
  (let ((table (make-hash-table)))
    (dolist (file (directory-files (expand-file-name "lisp" ddskk-dependencies--root)
                                   t "\\.el\\'"))
      (cl-labels ((walk (x)
                    (cond
                     ((consp x)
                      (while (consp x) (walk (pop x)))
                      (walk x))
                     ((vectorp x) (mapc #'walk x))
                     ((and x (symbolp x)
                           (string-prefix-p "skk-" (symbol-name x)))
                      (cl-pushnew (file-name-nondirectory file) (gethash x table)
                                  :test #'equal)))))
        (walk (ddskk-dependencies--read-forms file))))
    (let (result)
      (maphash (lambda (k v) (push (cons k v) result)) table)
      (sort result (lambda (a b) (string< (car a) (car b)))))))

(defun ddskk-dependencies--known-p (symbol)
  "Return non-nil if DDSKK has SYMBOL."
  (or (fboundp symbol) (boundp symbol) (featurep symbol) (facep symbol)
      (locate-library (symbol-name symbol))))

(defun ddskk-dependencies--load ()
  "Load the parts of DDSKK that are otherwise loaded when needed."
  (dolist (f '(skk-study skk-sticky skk-cdb skk-server skk-server-completion skk-num skk-comp))
    (require f nil t)))

(ert-deftest ddskk-dependencies-exist ()
  (ddskk-dependencies--load)
  (should-not (seq-remove (lambda (x) (ddskk-dependencies--known-p (car x)))
                          (ddskk-dependencies--symbols))))

(ert-deftest ddskk-dependencies-take-the-same-arguments ()
  ;; 置き換えている関数と、引数を付けて呼ぶ関数。
  (ddskk-dependencies--load)
  (pcase-dolist (`(,f . ,arity)
                 '((skk-henkan-show-candidate-subr . (2 . 2))
                   (skk-insert-new-word . (1 . 1))
                   (skk-treat-strip-note-from-word . (1 . 1))
                   (skk-treat-candidate-appearance . (2 . 2))
                   (skk-erase-prefix . (0 . 1))
                   (skk-kana-cleanup . (0 . 1))
                   (skk-j-mode-on . (0 . 1))))
    (should (equal (list f (func-arity (advice--cd*r (symbol-function f))))
                   (list f arity)))))

;;;; 報告

(defun ddskk-dependencies--source (directory)
  "Return a table from each function to its definition in DIRECTORY, DDSKK."
  (let ((table (make-hash-table)))
    (dolist (file (directory-files directory t "\\`skk.*\\.el\\'"))
      (unless (string-match-p "autoloads" file)
        (dolist (form (ignore-errors (ddskk-dependencies--read-forms file)))
          (when (memq (car-safe form) '(defun defsubst defmacro cl-defun define-inline))
            (puthash (nth 1 form) form table))
          ;; (define-advice FUNCTION (HOW ARGS NAME) ...) は FUNCTION@NAME。
          (when (eq (car-safe form) 'define-advice)
            (puthash (intern (format "%s@%s" (nth 1 form) (car (last (nth 2 form)))))
                     form table)))))
    table))

(defun ddskk-dependencies--fingerprint (form)
  "Return a hash of the function definition FORM without its docstring."
  (let ((print-length nil) (print-level nil))
    (pcase-let ((`(,_ ,name ,args . ,body) form))
      (when (and (stringp (car body)) (cdr body))
        (setq body (cdr body)))
      (substring (sha1 (encode-coding-string (prin1-to-string (list name args body)) 'utf-8))
                 0 12))))

(defun ddskk-dependencies-report ()
  "Print what to review in the DDSKK this Emacs loaded.
With UPDATE=1 in the environment, record the functions as reviewed."
  (let* ((directory (file-name-directory (locate-library "skk.el" t)))
         (source (ddskk-dependencies--source directory))
         (old (with-temp-buffer
                (when (file-exists-p ddskk-dependencies--fingerprints)
                  (insert-file-contents ddskk-dependencies--fingerprints))
                (mapcar #'split-string (split-string (buffer-string) "\n" t))))
         (changed 0)
         lines)
    (ddskk-dependencies--load)
    (dolist (x (ddskk-dependencies--symbols))
      (unless (ddskk-dependencies--known-p (car x))
        (cl-incf changed)
        (princ (format "なし  %s（%s）\n" (car x) (string-join (cdr x) ", ")))))
    (pcase-dolist (`(,f . ,why) ddskk-dependencies-reviewed)
      (let* ((form (gethash f source))
             (new (and form (ddskk-dependencies--fingerprint form))))
        (push (format "%s %s\n" f (or new "-")) lines)
        (unless (equal new (cadr (assoc (symbol-name f) old)))
          (cl-incf changed)
          (princ (format "%s  %s: %s\n" (if form "変更" "なし") f why)))))
    (princ (if (= changed 0)
               "前に確かめた DDSKK から、頼っている関数は変わっていません。\n"
             (format "見直すもの: %d\n" changed)))
    (when (equal (getenv "UPDATE") "1")
      (let ((coding-system-for-write 'utf-8-unix))
        (write-region (apply #'concat (nreverse lines)) nil
                      ddskk-dependencies--fingerprints nil 'silent))
      (princ "今の DDSKK を、確かめたものとして記録しました。\n"))
    changed))

(provide 'ddskk-dependencies-test)
;;; ddskk-dependencies-test.el ends here
