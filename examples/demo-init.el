;;; demo-init --- Lisp candidates that use Emacs itself  -*- lexical-binding: t; -*-

;; DDSKK Bridge のデモ: Emacs の機能（暦・calc）や自作関数を S式の候補で呼ぶ。
;; 使い方: この内容を ~/.ddskk-bridge/user/init.el の末尾に足し、
;; examples/SKK-JISYO.demo を ~/.ddskk-bridge/jisyo/ に置いて、Emacs を再起動する。
;;   ひので SPC      → 日の出 6:44・日の入り 16:27（東京）
;;   まんげつ SPC    → 次の満月は 12月24日(木) 10:26am
;;   きゅうれき SPC  → 旧暦 11月7日
;;   がんたん SPC    → 元日まであと17日
;;   Q1234zeikomi SPC → 1,234円（税込 1,357円）
;;   /=1+2*3 SPC     → 7（読みを calc で計算する。/=2^100、/=sqrt(2) も）
;;   /@name SPC RET  → 名前を尋ね、「こんにちは、太郎」とメッセージに出す（確定したときに動くコマンド）
;; 関数名に / は使えない（SKK の辞書では / が候補の区切り）。


(require 'solar)
(require 'lunar)
(require 'cal-china)
(require 'calc)

;; 東京（日の出・月の満ち欠け・旧暦の計算に使う）
(setq calendar-latitude 35.68
      calendar-longitude 139.77
      calendar-location-name "東京"
      calendar-time-zone 540
      calendar-standard-time-zone-name "JST"
      calendar-daylight-time-zone-name "JST"
      calendar-daylight-savings-starts nil
      calendar-daylight-savings-ends nil
      calendar-chinese-time-zone 540)

(defun my-hm (hours)
  "小数の時刻 HOURS を H:MM にする。"
  (let ((m (round (* hours 60))))
    (format "%d:%02d" (/ m 60) (% m 60))))

(defun my-date-string (date)
  "calendar の DATE を 12月24日(木) にする。"
  (format "%d月%d日(%s)" (car date) (cadr date)
          (aref ["日" "月" "火" "水" "木" "金" "土"]
                (calendar-day-of-week date))))

(defun my-sunrise ()
  "今日の東京の日の出と日の入り。"
  (let ((l (solar-sunrise-sunset (calendar-current-date))))
    (format "日の出 %s・日の入り %s" (my-hm (car (nth 0 l))) (my-hm (car (nth 1 l))))))

(defun my-next-full-moon ()
  "今日以降で最初の満月の日時。"
  (let* ((today (calendar-current-date))
         (now (calendar-absolute-from-gregorian today))
         (moon (seq-find (lambda (p)
                           (and (= (nth 2 p) 2)
                                (>= (calendar-absolute-from-gregorian (car p)) now)))
                         (lunar-phase-list (car today) (nth 2 today)))))
    (if moon
        (format "次の満月は %s %s" (my-date-string (car moon))
                (car (split-string (cadr moon))))
      "満月が見つからない")))

(defun my-kyureki ()
  "今日の旧暦。"
  (let* ((d (calendar-chinese-from-absolute
             (calendar-absolute-from-gregorian (calendar-current-date))))
         (month (nth 2 d)))
    (format "旧暦 %s%d月%d日" (if (integerp month) "" "閏") (floor month) (nth 3 d))))

(defun my-days-until-newyear ()
  "元日までの日数。"
  (let* ((today (calendar-current-date))
         (newyear (list 1 1 (1+ (nth 2 today)))))
    (format "元日まであと%d日"
            (- (calendar-absolute-from-gregorian newyear)
               (calendar-absolute-from-gregorian today)))))

(defun my-comma (n)
  "整数 N を 1,234 の形にする。"
  (let ((s (number-to-string n)))
    (while (string-match "\\([0-9]\\)\\([0-9]\\{3\\}\\)\\(,\\|\\'\\)" s)
      (setq s (replace-match "\\1,\\2\\3" t nil s)))
    s))

(defun my-zeikomi ()
  "見出しの数字（1234#ぜいこみ）の税込み金額。"
  (let ((n (string-to-number (car skk-num-list))))
    (format "%s円（税込 %s円）" (my-comma n) (my-comma (floor (* n 1.1))))))

;; 読みが = で始まれば calc で計算する（/=1+2*3 SPC → 7）。
(defun my-skk-search-calc ()
  (when (and skk-henkan-key (string-prefix-p "=" skk-henkan-key))
    (let ((r (calc-eval (substring skk-henkan-key 1))))
      (and (stringp r) (list r)))))
(add-to-list 'skk-search-prog-list '(my-skk-search-calc))

;; 確定したときに動くコマンド（SKK-JISYO.demo の @name）。名前を尋ねて挨拶する。
(defun my-ime-hello ()
  "名前を尋ね、挨拶をメッセージに出す。"
  (let ((name (read-string "名前: ")))
    (message "こんにちは、%s" name)))

;; デモの辞書は共通辞書より先に引く（ひので SPC ですぐ日の出の時刻を出す）。
(add-to-list 'skk-search-prog-list
             '(skk-search-jisyo-file '("~/.ddskk-bridge/jisyo/SKK-JISYO.demo" . utf-8) 10000))

;;; demo-init.el ends here
