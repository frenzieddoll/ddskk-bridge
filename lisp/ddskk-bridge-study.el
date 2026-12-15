;;; ddskk-bridge-study.el --- Keeping what skk-study learns  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; DDSKK の skk-study（直前に確定した語に合わせて候補の順を変える）を、
;; 個人設定に (require 'skk-study) と書いたときに、常駐 Emacs で使えるように
;; する。DDSKK のままでは、
;; - 最初の変換のときに学習の結果を読み、経過を見せるために 1 秒待つ。
;;   ここでは個人設定を読んだ後に読んでおく。
;; - Emacs の終了時にしか保存しない。ここでは個人辞書と一緒に保存する
;;   （ddskk-server.el）。

;;; Code:

(require 'ring)

(defvar skk-study-alist)
(defvar skk-study-data-ring)
(defvar skk-study-file)
(defvar skk-study-search-times)
(declare-function ddskk-bridge--config-error "ddskk-bridge-init" (format &rest args))
(declare-function skk-study-read "skk-study" (&optional nomsg force))
(declare-function skk-study-save-1 "skk-study" (nomsg))

(defvar ddskk-bridge-study--changed nil
  "Non-nil if something was learned since the last save.")

(defun ddskk-bridge-study--note-change (&rest _)
  "Remember that there is something to save."
  (setq ddskk-bridge-study--changed t))

(with-eval-after-load 'skk-study
  ;; 終了時の保存はメッセージを見せるために 1 秒待つ。保存はこちらでする。
  (remove-hook 'kill-emacs-hook 'skk-study-save)
  (advice-add 'skk-study-update :after #'ddskk-bridge-study--note-change))

(defun ddskk-bridge-study--read ()
  "Read what was learned, without a message.  Signal an error if unreadable."
  (skk-study-read 'nomsg 'force)
  (unless (and (proper-list-p skk-study-alist) (assoc "general" skk-study-alist))
    (error "No data")))

(defun ddskk-bridge-study-finish ()
  "Read what skk-study learned, if the personal settings use it."
  (when (featurep 'skk-study)
    (unless skk-study-data-ring
      (setq skk-study-data-ring (make-ring skk-study-search-times)))
    (condition-case nil
        (ddskk-bridge-study--read)
      (error
       ;; 壊れたままだと変換のたびにエラーになる。よけて、新しく始める。
       (let ((broken (format "%s.%s.broken" (expand-file-name skk-study-file)
                             (format-time-string "%Y%m%d-%H%M%S"))))
         (setq skk-study-alist nil)
         (condition-case err
             (progn
               (rename-file skk-study-file broken t)
               (ddskk-bridge-study--read)
               (ddskk-bridge--config-error
                "学習の記録（skk-study）が読めませんでした。新しく記録を始めます。元のファイルは %s に残してあります。"
                (abbreviate-file-name broken)))
           (error
            (setq skk-study-alist (list (list "general" (list 'okuri-ari) (list 'okuri-nasi))))
            (ddskk-bridge--config-error
             "学習の記録（%s）が読めませんでした: %s"
             (abbreviate-file-name skk-study-file) (error-message-string err)))))))))

(defun ddskk-bridge-study-save ()
  "Save what skk-study learned since the last save."
  (when (and ddskk-bridge-study--changed (featurep 'skk-study))
    (setq ddskk-bridge-study--changed nil)
    (skk-study-save-1 'nomsg)))

(provide 'ddskk-bridge-study)
;;; ddskk-bridge-study.el ends here
