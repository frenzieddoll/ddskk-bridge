;;; ddskk-server.el --- IPC server for ddskk-bridge  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; IME フロントエンド（Rust）から ddskk-engine を操作するためのサーバー。
;; 127.0.0.1 の TCP で待ち受け、UTF-8 の JSON Lines（1 行 1 メッセージ）で
;; 要求・応答をやり取りする。仕様は protocol/specification.org。
;;
;; - 最初の要求は hello で、共有秘密（トークン）が一致しなければ切断する。
;;   トークンは起動側（ランチャー・CLI）が安全な乱数で作り、環境変数
;;   DDSKK_BRIDGE_TOKEN で渡す。
;; - 任意の Elisp 評価は提供しない。許可した op だけを処理する。
;; - 受信はプロセスフィルタでバッファに溜めるだけにし、要求の処理は
;;   タイマーから、メインスレッドで行う。DDSKK は別のスレッドで動き、辞書登録
;;   などでキーを待つ間も、ここはほかの要求に応答できる（ddskk-engine.el）。
;;
;; バッチ起動:
;;   DDSKK_BRIDGE_TOKEN=... emacs -Q --batch -L lisp -l ddskk-bridge-init.el \
;;     -l ddskk-server.el -f ddskk-server-run-batch
;; 待ち受けポートは標準エラーに "DDSKK-BRIDGE-PORT <port>" の 1 行で出す
;; （バッチモードの標準出力はパイプだとバッファリングされ、すぐに届かない）。

;;; Code:

(require 'cl-lib)
(require 'ddskk-engine)
(require 'ddskk-bridge-frontend)
(require 'ddskk-bridge-study)

(defconst ddskk-server-protocol-version 1)

(defvar ddskk-server-max-line-bytes (* 64 1024)
  "Maximum size of one request line in bytes.")

(defvar ddskk-server-max-connections 128
  "Maximum number of client connections.
The TSF DLL opens one per UI thread of each application using the IME.")

(defvar ddskk-server-max-contexts-per-connection 256)

(defvar ddskk-server--process nil "The listening process.")

(defvar ddskk-server--token nil "Shared secret clients must present.")

(defvar ddskk-server--queue nil "Pending (PROCESS . LINE) in reverse order.")

(defvar ddskk-server--drain-scheduled nil)

(defvar ddskk-server--connection-counter 0)

(cl-defstruct (ddskk-server--conn (:constructor ddskk-server--make-conn))
  id
  (pending "")
  (authenticated nil)
  ;; context id (client) -> (:generation N :seq N)
  (contexts (make-hash-table :test #'equal)))

;;;; Start / stop

(defun ddskk-server-start (token &optional port)
  "Listen on 127.0.0.1 PORT (0 = any) and require TOKEN.  Return the port."
  (unless (and (stringp token) (>= (length token) 32))
    (error "ddskk-server: token must be at least 32 characters"))
  (ddskk-server-stop)
  (setq ddskk-server--token token)
  (setq ddskk-server--process
        (make-network-process
         :name "ddskk-bridge-server"
         :server t
         :host "127.0.0.1"
         :service (or port 0)
         :family 'ipv4
         :coding 'binary
         :noquery t
         :filter #'ddskk-server--filter
         :sentinel #'ddskk-server--sentinel
         :log #'ddskk-server--accept))
  (process-contact ddskk-server--process :service))

(defun ddskk-server-stop ()
  "Stop listening and drop all connections."
  (dolist (p (process-list))
    (when (process-get p 'ddskk-server-conn)
      (delete-process p)))
  (when (process-live-p ddskk-server--process)
    (delete-process ddskk-server--process))
  (setq ddskk-server--process nil
        ddskk-server--queue nil))

(defun ddskk-server-run-batch ()
  "Start the server from the environment and serve until killed.
For `emacs --batch'.  Prints the port to standard error."
  (let* ((token (getenv "DDSKK_BRIDGE_TOKEN"))
         (port (ddskk-server-start token)))
    (setenv "DDSKK_BRIDGE_TOKEN" nil)
    (message "DDSKK-BRIDGE-PORT %d" port)
    ;; ランチャーのログ（emacs.log）の見出しに続く1行。
    (message "%s" (ddskk-server--version))
    (while (process-live-p ddskk-server--process)
      (accept-process-output nil 60))))

;;;; Saving the personal dictionary
;;
;; DDSKK は個人辞書を `skk-jisyo-save-count' 回の更新ごとか Emacs の終了時に
;; 保存するが、`skk-save-jisyo' は --batch では何もしない。また常駐 Emacs は
;; ランチャーのジョブごと強制終了されるので（ログオフ・ランチャーの停止）、
;; 終了時の保存も動かない。更新から少し待ってまとめて、保存の本体
;; （`skk-save-jisyo-function'）を呼ぶ。

(define-obsolete-variable-alias 'ddskk-server-jisyo-save-delay
  'ddskk-bridge-jisyo-save-delay "0.3.0")

(defvar ddskk-bridge-jisyo-save-delay 3
  "Seconds after a dictionary update before the personal dictionary is saved.")

(defvar ddskk-server--save-timer nil)

(defun ddskk-server--in-main-thread (function)
  "Call FUNCTION; in the DDSKK thread, have a timer do it soon instead.
Timers also run in that thread, while DDSKK waits for a dictionary
server.  Requests and saving are for the time between the keys."
  (if ddskk-engine--running
      (run-at-time 0.01 nil #'ddskk-server--in-main-thread function)
    (funcall function)))

(defun ddskk-server--save-jisyo ()
  "Save DDSKK's personal dictionary and skk-study's data, also under --batch."
  (setq ddskk-server--save-timer nil)
  (when (file-exists-p (skk-jisyo))
    (ddskk-bridge-jisyo--save))
  (ddskk-bridge-study-save))

(defun ddskk-server--schedule-save (&rest _)
  "Save the personal dictionary soon, once for a burst of updates."
  (unless (timerp ddskk-server--save-timer)
    (setq ddskk-server--save-timer
          (run-at-time ddskk-bridge-jisyo-save-delay nil
                       #'ddskk-server--in-main-thread
                       #'ddskk-server--save-jisyo))))

(advice-add 'skk-update-jisyo :after #'ddskk-server--schedule-save)

;;;; Merging a dictionary into the personal dictionary
;;
;; ddskk-bridge-server.exe --merge-jisyo FILE が送る。要求はトークンも持つ:
;; launcher の名前付きパイプ経由のクライアント（AppContainer のアプリを含む）は
;; トークンを知らないので、任意のファイルを個人辞書へ読み込ませることはできない。

(declare-function ddskk-bridge-jisyo--save "ddskk-bridge-jisyo")
(declare-function ddskk-bridge-merge-jisyo "ddskk-bridge-jisyo")

(defun ddskk-server--ensure-ddskk ()
  "Start DDSKK (and read the personal settings) if no context did yet."
  (unless (bound-and-true-p skk-mode-invoked)
    (ddskk-engine-open "merge")
    (ddskk-engine-close "merge")))

(defun ddskk-server--merge-jisyo (id req)
  "Handle a merge_jisyo request REQ with ID."
  (let ((token (alist-get 'token req))
        (path (alist-get 'path req)))
    (cond
     ((not (and (stringp token) (string= token ddskk-server--token)))
      (ddskk-server--error-reply id "unauthorized" "merge_jisyo needs the token"))
     ((not (and (stringp path) (file-name-absolute-p path)))
      (ddskk-server--error-reply id "bad_request" "merge_jisyo needs an absolute path"))
     (t
      (condition-case err
          (progn
            (ddskk-server--ensure-ddskk)
            (let ((result (ddskk-bridge-merge-jisyo path)))
              `((v . ,ddskk-server-protocol-version) (id . ,id) (ok . t)
                (merge . ((entries . ,(plist-get result :entries))
                          (candidates . ,(plist-get result :candidates))
                          (backup . ,(or (plist-get result :backup) :null)))))))
        (error (ddskk-server--error-reply id "merge_failed" (error-message-string err))))))))

;;;; Errors in the personal settings
;;
;; ランチャーが Emacs を起動した後に config で尋ね、間違いがあれば利用者に
;; 見せる（常駐 Emacs には画面がない）。個人設定は DDSKK の起動で読まれる
;; ので、まだなら起動する。内容に利用者のファイルのパスを含むので、
;; merge_jisyo と同じくトークンを要る。

(defvar ddskk-bridge-config-errors)     ; ddskk-bridge-init.el

(defun ddskk-server--config (id req)
  "Handle a config request REQ with ID."
  (if (not (and (stringp (alist-get 'token req))
                (string= (alist-get 'token req) ddskk-server--token)))
      (ddskk-server--error-reply id "unauthorized" "config needs the token")
    (ddskk-server--ensure-ddskk)
    `((v . ,ddskk-server-protocol-version) (id . ,id) (ok . t)
      (config . ((errors . ,(vconcat (bound-and-true-p ddskk-bridge-config-errors)))
                 ;; launcher が保存し、Emacs が動いていないときも使う。
                 ,@(when-let* ((frontend (ddskk-server--frontend-settings)))
                     `((frontend . ,frontend)))
                 (disabled_applications . ,(vconcat ddskk-bridge-disabled-patterns)))))))

;;;; Version and shutdown
;;
;; hello の応答の server は版を含む（ランチャーのバージョン情報が使う）。
;; shutdown はランチャーの「Emacs を再起動」が送る: 保存待ちの個人辞書を
;; すぐに保存してから終わる（強制終了だと最後の数秒の更新が失われる）。
;; トークンを要る（AppContainer のアプリが直接止めることはできない。止めたい
;; ときはランチャーに頼む）。

(defvar ddskk-server-exit-function #'ddskk-server--exit
  "Called after the reply to shutdown (tests replace it).")

(defun ddskk-server--exit ()
  "Stop serving and exit Emacs.
`ddskk-server-run-batch' waits in `accept-process-output', which a timer
does not end: exit here rather than wait for its loop to notice."
  (ddskk-server-stop)
  (kill-emacs 0))

(defun ddskk-server--version ()
  "The server's name and versions, for hello and the log."
  (format "ddskk-bridge (Emacs %s; %s)" emacs-version
          (if (fboundp 'skk-version) (skk-version) "DDSKK")))

(defun ddskk-server--shutdown (id req)
  "Handle a shutdown request REQ with ID: save, reply, then stop serving."
  (if (not (and (stringp (alist-get 'token req))
                (string= (alist-get 'token req) ddskk-server--token)))
      (ddskk-server--error-reply id "unauthorized" "shutdown needs the token")
    (when (timerp ddskk-server--save-timer)
      (cancel-timer ddskk-server--save-timer)
      (ddskk-server--save-jisyo))
    ;; 応答を送ってから終わる。
    (run-at-time 0.2 nil ddskk-server-exit-function)
    `((v . ,ddskk-server-protocol-version) (id . ,id) (ok . t))))

;;;; Statistics (tests)
;;
;; 接続とコンテキストの数。アプリの終了や IME の切替の後に何も残らないことを
;; テスト（ddskk-bridge-tsf-harness lifetime）が確かめる。merge_jisyo と同じく
;; トークンを要る。

(defun ddskk-server--stats (id req)
  "Handle a stats request REQ with ID."
  (if (not (and (stringp (alist-get 'token req))
                (string= (alist-get 'token req) ddskk-server--token)))
      (ddskk-server--error-reply id "unauthorized" "stats needs the token")
    (let ((connections 0) (contexts 0))
      (dolist (p (process-list))
        (let ((conn (process-get p 'ddskk-server-conn)))
          (when (and conn (process-live-p p))
            (setq connections (1+ connections)
                  contexts (+ contexts (hash-table-count
                                        (ddskk-server--conn-contexts conn)))))))
      `((v . ,ddskk-server-protocol-version) (id . ,id) (ok . t)
        (stats . ((connections . ,connections)
                  (contexts . ,contexts)
                  (sessions . ,(hash-table-count ddskk-engine--sessions))))))))

;;;; Frontend settings
;;
;; IME の画面（候補一覧・辞書登録）の設定。個人設定（~/.ddskk-bridge/user/init.el）
;; に setq で書く。open の応答で各アプリの IME に渡すので、変えたら常駐
;; Emacs を再起動する。

(defvar ddskk-bridge-panel-font nil
  "Font name for the candidate list and the registration, or nil.
nil uses Windows's message font.")

(defvar ddskk-bridge-panel-font-percent nil
  "Text size of the candidate list and the registration, or nil.
In percent of Windows's message font (9 pt at 100% scaling), from 50 to
400.  nil uses the IME's default (150).")

(defun ddskk-server--frontend-settings ()
  "Return the frontend settings for the reply to `open'."
  (append
   (when (and (stringp ddskk-bridge-panel-font)
              (not (string-empty-p ddskk-bridge-panel-font)))
     `((panel_font . ,ddskk-bridge-panel-font)))
   (when (natnump ddskk-bridge-panel-font-percent)
     `((panel_font_percent . ,ddskk-bridge-panel-font-percent)))
   ddskk-bridge-frontend-values
   (when ddskk-bridge-keys-taken
     `((keys . ,(ddskk-server--taken-keys))))))

(defun ddskk-server--taken-keys ()
  "Return `ddskk-bridge-keys-taken' in the form of the protocol."
  (mapcar (pcase-lambda (`(,state . ,keys))
            (cons state
                  (vconcat
                   (mapcar (pcase-lambda (`(,symbol . ,modifiers))
                             `((symbol . ,symbol)
                               ,@(and modifiers
                                      `((modifiers . ,(vconcat modifiers))))))
                           keys))))
          ddskk-bridge-keys-taken))

;;;; Connections

(defun ddskk-server--live-connections ()
  (cl-count-if (lambda (p) (and (process-get p 'ddskk-server-conn)
                                (process-live-p p)))
               (process-list)))

(defun ddskk-server--accept (_server process _message)
  "Set up the new connection PROCESS."
  (if (> (ddskk-server--live-connections) ddskk-server-max-connections)
      (delete-process process)
    (set-process-query-on-exit-flag process nil)
    (process-put process 'ddskk-server-conn
                 (ddskk-server--make-conn
                  :id (cl-incf ddskk-server--connection-counter)))))

(defun ddskk-server--sentinel (process _event)
  "Release the contexts of PROCESS when it is closed."
  (let ((conn (process-get process 'ddskk-server-conn)))
    (when (and conn (not (process-live-p process)))
      (maphash (lambda (ctx _) (ignore-errors
                                 (ddskk-engine-close (ddskk-server--engine-id conn ctx))))
               (ddskk-server--conn-contexts conn))
      (clrhash (ddskk-server--conn-contexts conn))
      (process-put process 'ddskk-server-conn nil))))

(defun ddskk-server--filter (process string)
  "Split STRING from PROCESS into lines and queue them."
  (let ((conn (process-get process 'ddskk-server-conn)))
    (when conn
      (let ((data (concat (ddskk-server--conn-pending conn) string))
            (start 0)
            nl)
        (while (setq nl (string-search "\n" data start))
          (push (cons process (substring data start nl)) ddskk-server--queue)
          (setq start (1+ nl)))
        (setq data (substring data start))
        (if (> (length data) ddskk-server-max-line-bytes)
            (progn
              (ddskk-server--send process
                                  (ddskk-server--error-reply nil "too_long" "Line too long"))
              (delete-process process))
          (setf (ddskk-server--conn-pending conn) data))
        (unless ddskk-server--drain-scheduled
          (setq ddskk-server--drain-scheduled t)
          (run-at-time 0 nil #'ddskk-server--in-main-thread
                       #'ddskk-server--drain))))))

(defun ddskk-server--drain ()
  "Process queued requests in arrival order."
  (setq ddskk-server--drain-scheduled nil)
  (while ddskk-server--queue
    (let* ((items (reverse ddskk-server--queue)))
      (setq ddskk-server--queue nil)
      (dolist (item items)
        (let ((process (car item)))
          (when (process-live-p process)
            (ddskk-server--handle-line process (cdr item))))))))

(defun ddskk-server--send (process reply)
  "Send REPLY (an alist) to PROCESS as one JSON line."
  (when (process-live-p process)
    (process-send-string
     process
     (concat (encode-coding-string
              (json-serialize reply :false-object :false :null-object :null)
              'utf-8)
             "\n"))))

;;;; Requests

(defun ddskk-server--error-reply (id code message)
  `((v . ,ddskk-server-protocol-version)
    (id . ,(or id :null))
    (ok . :false)
    (error . ((code . ,code) (message . ,message)))))

(defun ddskk-server--parse (line)
  "Parse LINE (unibyte UTF-8) into an alist, or return nil."
  (when (<= (length line) ddskk-server-max-line-bytes)
    (condition-case nil
        (let ((obj (json-parse-string (decode-coding-string line 'utf-8)
                                      :object-type 'alist
                                      :array-type 'list
                                      :null-object nil
                                      :false-object nil)))
          (and (consp obj) obj))
      (error nil))))

(defun ddskk-server--handle-line (process line)
  "Handle one request LINE from PROCESS."
  (let* ((conn (process-get process 'ddskk-server-conn))
         (req (ddskk-server--parse line))
         (id (and req (alist-get 'id req)))
         (op (and req (alist-get 'op req))))
    (cond
     ((null conn) nil)
     ((null req)
      (ddskk-server--send process (ddskk-server--error-reply nil "bad_json" "Invalid JSON"))
      (delete-process process))
     ((not (integerp id))
      (ddskk-server--send process (ddskk-server--error-reply nil "bad_request" "Missing id")))
     ((not (eql (alist-get 'v req) ddskk-server-protocol-version))
      (ddskk-server--send process (ddskk-server--error-reply id "bad_version" "Unsupported protocol version")))
     ((not (ddskk-server--conn-authenticated conn))
      (if (and (equal op "hello")
               (stringp (alist-get 'token req))
               (string= (alist-get 'token req) ddskk-server--token))
          (progn
            (setf (ddskk-server--conn-authenticated conn) t)
            (ddskk-server--send process
                                `((v . ,ddskk-server-protocol-version)
                                  (id . ,id) (ok . t)
                                  (server . ,(ddskk-server--version))
                                  (mode . ,(symbol-name ddskk-engine-mode)))))
        (ddskk-server--send process (ddskk-server--error-reply id "unauthorized" "Authentication failed"))
        (delete-process process)))
     (t
      (ddskk-server--send
       process
       (condition-case err
           (ddskk-server--dispatch conn id op req)
         (error (ddskk-server--error-reply id "internal" (error-message-string err)))))))))

(defun ddskk-server--engine-id (conn context)
  (format "%d/%s" (ddskk-server--conn-id conn) context))

(defun ddskk-server--context-state (conn context)
  (gethash context (ddskk-server--conn-contexts conn)))

(declare-function ddskk-bridge-personal-check "ddskk-bridge-init" ())
(declare-function ddskk-bridge-personal-notice "ddskk-bridge-init" ())

(defun ddskk-server--personal-check ()
  "Note if the personal settings changed (see ddskk-bridge-init.el)."
  (when (fboundp 'ddskk-bridge-personal-check)
    (ddskk-bridge-personal-check)))

(defun ddskk-server--with-notice (result)
  "Return the key RESULT, showing the personal settings' notice if due.
Only a key the IME took shows it, and not over DDSKK's own message."
  (if (and (plist-get result :handled)
           (not (plist-get result :message))
           (fboundp 'ddskk-bridge-personal-notice))
      (let ((notice (ddskk-bridge-personal-notice)))
        (if notice (plist-put (copy-sequence result) :message notice) result))
    result))

(defun ddskk-server--result-reply (id context state result)
  "Build a reply for engine RESULT in CONTEXT with STATE."
  (let ((effects nil)
        (commit (plist-get result :commit))
        (preedit (plist-get result :preedit)))
    (when (and commit (not (string-empty-p commit)))
      (push `((type . "commit") (text . ,commit)
              ,@(when (plist-get result :commit-cursor)
                  `((cursor . ,(plist-get result :commit-cursor)))))
            effects))
    (push (if (string-empty-p preedit)
              '((type . "clear_preedit"))
            `((type . "set_preedit") (text . ,preedit)
              (cursor . ,(plist-get result :cursor))))
          effects)
    (let ((registration (plist-get result :registration)))
      (cond
       (registration
        (push `((type . ,(if (plist-get state :minibuffer)
                             "show_minibuffer"
                           "show_registration"))
                (prompt . ,(plist-get registration :prompt))
                (text . ,(plist-get registration :text))
                (cursor . ,(plist-get registration :cursor))
                ,@(when (plist-get registration :help)
                    `((help . ,(plist-get registration :help)))))
              effects))
       ((plist-get result :hide-registration)
        (push `((type . ,(if (plist-get state :minibuffer)
                             "hide_minibuffer"
                           "hide_registration")))
              effects))))
    (let ((list (plist-get result :candidates)))
      (cond
       (list
        (push `((type . "show_candidates")
                (keys . ,(vconcat (plist-get list :keys)))
                (items . ,(vconcat (plist-get list :items)))
                (rest . ,(plist-get list :rest))
                (more . ,(if (plist-get list :more) t :false)))
              effects))
       ((plist-get result :hide-candidates)
        (push '((type . "hide_candidates")) effects))))
    `((v . ,ddskk-server-protocol-version)
      (id . ,id) (ok . t)
      (context . ,context)
      (generation . ,(plist-get state :generation))
      (seq . ,(plist-get state :seq))
      (handled . ,(if (plist-get result :handled) t :false))
      (mode . ,(symbol-name (plist-get result :mode)))
      (composing . ,(if (plist-get result :composing) t :false))
      (effects . ,(vconcat (nreverse effects)))
      ;; effects に入れないのは、更新前の DLL を読み込んだままのアプリのため:
      ;; 知らない effect があると応答全体が読めないが、知らない項目は無視する。
      ,@(when (plist-get result :message)
          `((message . ,(plist-get result :message))))
      ,@(when-let* ((annotation (plist-get result :annotation)))
          `((annotation . ((text . ,(car annotation))
                           (delay_ms . ,(cdr annotation))))))
      ,@(when (plist-get result :error)
          `((warning . ,(symbol-name (plist-get result :error)))))
      ;; クリップボードの 1 行目を paste で送ってほしい（貼り付けのキー）。
      ,@(when (plist-get result :paste)
          '((paste . t)))
      ;; キーの応答の後で、フロントエンドにしてほしいメニューの操作（/@restart など）。
      ,@(when (plist-get result :menu)
          `((menu . ,(plist-get result :menu)))))))

(defun ddskk-server--key-event (key)
  "Convert the protocol KEY object to an Emacs event.
Return nil for a key with no Emacs event (an IME key, Shift+arrow...):
the engine still sees it, to commit before the application gets it."
  (let ((text (alist-get 'text key))
        (symbol (alist-get 'symbol key))
        (mods (alist-get 'modifiers key)))
    (cond
     ((and (stringp text) (= (length text) 1) (null mods))
      (aref text 0))
     ((stringp symbol)
      (ddskk-bridge-keys-event symbol mods)))))

(defun ddskk-server--dispatch (conn id op req)
  "Run OP of REQ for CONN and return the reply."
  (let* ((context (alist-get 'context req))
         (state (and (stringp context) (ddskk-server--context-state conn context)))
         (eid (and (stringp context) (ddskk-server--engine-id conn context))))
    (pcase op
      ("ping" `((v . ,ddskk-server-protocol-version) (id . ,id) (ok . t)))
      ("merge_jisyo" (ddskk-server--merge-jisyo id req))
      ("stats" (ddskk-server--stats id req))
      ("shutdown" (ddskk-server--shutdown id req))
      ("config" (ddskk-server--config id req))
      ((guard (not (stringp context)))
       (ddskk-server--error-reply id "bad_request" "Missing context"))
      ("open"
       (cond
        (state (ddskk-server--error-reply id "exists" "Context already open"))
        ((>= (hash-table-count (ddskk-server--conn-contexts conn))
             ddskk-server-max-contexts-per-connection)
         (ddskk-server--error-reply id "limit" "Too many contexts"))
        (t
         ;; features: 古い DLL（更新の後もアプリに残っている）には、最初の名前で返す。
         (setq state (list :generation 1 :seq 0
                           :minibuffer (and (member "minibuffer" (alist-get 'features req))
                                            t)))
         (puthash context state (ddskk-server--conn-contexts conn))
         ;; 個人設定は最初の open（DDSKK の起動）で読まれるので、その後で。
         (let ((reply (ddskk-server--result-reply id context state
                                                  (ddskk-engine-open eid))))
           (append reply
                   `((frontend . ,(or (ddskk-server--frontend-settings)
                                      (make-hash-table)))))))))
      ((guard (null state))
       (ddskk-server--error-reply id "unknown_context" "Unknown context"))
      ("close"
       (ddskk-engine-close eid)
       (remhash context (ddskk-server--conn-contexts conn))
       `((v . ,ddskk-server-protocol-version) (id . ,id) (ok . t) (context . ,context)))
      ((guard (and (alist-get 'generation req)
                   (not (eql (alist-get 'generation req) (plist-get state :generation)))))
       (ddskk-server--error-reply id "stale_generation" "Stale generation"))
      ("key"
       (let ((event (ddskk-server--key-event (alist-get 'key req))))
         (cond
          ((equal (alist-get 'kind (alist-get 'key req)) "up")
           (ddskk-server--result-reply id context state
                                       (list :handled nil :commit "" :preedit ""
                                             :cursor 0 :mode ddskk-engine-mode)))
          (t
           (plist-put state :seq (1+ (plist-get state :seq)))
           (let* ((mode ddskk-engine-mode)
                  (result (ddskk-engine-key eid event (alist-get 'after_app_key req))))
             ;; 日本語入力に入ったとき、個人設定が変わっていないか見る。
             (when (and (eq mode 'latin) (not (eq ddskk-engine-mode 'latin)))
               (ddskk-server--personal-check))
             (ddskk-server--result-reply id context state
                                         (ddskk-server--with-notice result)))))))
      ("focus"
       (let ((focused (alist-get 'focused req)))
         (if focused
             (ddskk-server--personal-check)
           (plist-put state :generation (1+ (plist-get state :generation))))
         (ddskk-server--result-reply id context state
                                     (ddskk-engine-focus eid focused))))
      ("paste"
       (let ((text (alist-get 'text req)))
         (if (stringp text)
             (ddskk-server--result-reply id context state (ddskk-engine-paste eid text))
           (ddskk-server--error-reply id "bad_request" "Missing text"))))
      ("reset"
       (plist-put state :generation (1+ (plist-get state :generation)))
       (ddskk-server--result-reply id context state (ddskk-engine-reset eid)))
      (_ (ddskk-server--error-reply id "unknown_op" "Unknown op")))))

(provide 'ddskk-server)
;;; ddskk-server.el ends here
