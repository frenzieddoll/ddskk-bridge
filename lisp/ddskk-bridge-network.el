;;; ddskk-bridge-network.el --- No connections beyond this PC  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; 常駐 Emacs からの接続を、この PC の中（ランチャーと、127.0.0.1 の
;; 辞書サーバー）に限る。変換する読みには何でも含まれ得るうえ、DDSKK は
;; Lisp の式になっている候補を実行するので、外から受け取った候補を使うと、
;; 読みが漏れるだけでなく、任意の処理を実行されるおそれがある。
;;
;; 防ぐのは、DDSKK の説明どおりに設定しただけで危険になること。個人設定は
;; 何でも書ける Lisp なので、わざと外す人や、ほかのプログラムを起動しての
;; 通信までは防げない。許可する設定は、意図して用意していない。

;;; Code:

(declare-function ddskk-bridge--config-error "ddskk-bridge-init" (format &rest args))
(defvar skk-server-host)
(defvar skk-servers-list)

(defun ddskk-bridge-network--local-host-p (host)
  "Return non-nil if HOST names this PC (loopback) without a lookup."
  (or (eq host 'local)
      (and (stringp host)
           (let ((case-fold-search t))
             (string-match-p
              "\\`\\(?:localhost\\|127\\(?:\\.[0-9]\\{1,3\\}\\)\\{3\\}\\|::1\\)\\'"
              host)))))

(defun ddskk-bridge-network--guard (make &rest args)
  "Call MAKE, `make-network-process', with ARGS only for this PC."
  (let ((host (plist-get args :host)))
    (if (or (null args)
            (and (not (plist-get args :remote))
                 (not (plist-get args :local))
                 (or (ddskk-bridge-network--local-host-p host)
                     ;; 相手を省いた接続は localhost。待ち受けでは省けない。
                     (and (null host) (not (plist-get args :server))))))
        (apply make args)
      (error "DDSKK Bridge does not connect to other computers: %s"
             (or host (plist-get args :remote) (plist-get args :local))))))

(advice-add 'make-network-process :around #'ddskk-bridge-network--guard)

(defun ddskk-bridge-network-finish ()
  "Tell about dictionary servers that cannot be used.
DDSKK itself only falls back to the other dictionaries, silently."
  (dolist (host (delete-dups
                 (delq nil (append (list skk-server-host (getenv "SKKSERVER"))
                                   (mapcar #'car-safe
                                           (and (proper-list-p skk-servers-list)
                                                skk-servers-list))))))
    (unless (ddskk-bridge-network--local-host-p host)
      (ddskk-bridge--config-error
       "辞書サーバー %s は使えません。安全のため、この PC の中（127.0.0.1）のサーバーにだけ接続します。"
       host))))

(provide 'ddskk-bridge-network)
;;; ddskk-bridge-network.el ends here
