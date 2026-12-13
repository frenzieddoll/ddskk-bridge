;;; compile-ddskk.el --- Prepare the bundled DDSKK for installation  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Run by installer\build-package.ps1 on the staged copy of DDSKK:
;;
;;   emacs -Q --batch -l compile-ddskk.el DDSKK_DIR
;;
;; The installed DDSKK is read-only (Program Files), so the files that
;; lisp/ddskk-bridge-init.el would otherwise make on first start are made
;; here: skk-autoloads.el, and the .elc files that make the first start
;; faster. A file that does not compile (one that needs a library
;; outside Emacs, such as Lookup) keeps only its .el; ddskk-bridge does not
;; load those.

;;; Code:

(require 'bytecomp)

(let* ((dir (file-name-as-directory (expand-file-name (pop command-line-args-left))))
       (autoloads (expand-file-name "skk-autoloads.el" dir))
       (failed nil))
  (add-to-list 'load-path dir)
  (loaddefs-generate dir autoloads nil "(provide 'skk-autoloads)\n")
  ;; As in ddskk-bridge-init.el: generating may load skk.el before the file
  ;; exists, so load it before compiling files that require it.
  (load autoloads nil 'nomessage)
  (dolist (file (directory-files dir t "\\.el\\'"))
    (let ((elc (byte-compile-dest-file file))
          (ok (condition-case err
                  (byte-compile-file file)
                (error (message "%s: %s" (file-name-nondirectory file)
                                (error-message-string err))
                       nil))))
      (unless ok
        (push (file-name-nondirectory file) failed)
        (when (file-exists-p elc)
          (delete-file elc)))))
  (message "Not compiled (left as .el): %s"
           (if failed (mapconcat #'identity (nreverse failed) " ") "none")))

;;; compile-ddskk.el ends here
