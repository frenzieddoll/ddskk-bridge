;;; -*- lexical-binding: t; -*-
;; テスト用の個人設定: IME が受け取るキーを既定から変える
;; （keys-cases.txt・keys-tsf-cases.txt・keys-routing-sequences.txt で使う）。

(keymap-unset ddskk-bridge-latin-mode-map "C-j" t)
(keymap-unset ddskk-bridge-latin-mode-map "C-l" t)
(keymap-set ddskk-bridge-latin-mode-map "<henkan>" #'ddskk-bridge-hiragana-set)
(keymap-set ddskk-bridge-latin-mode-map "C-;" #'ddskk-bridge-hiragana-set)

(keymap-unset ddskk-bridge-j-mode-map "C-j" t)
(keymap-unset ddskk-bridge-j-mode-map "C-l" t)
(keymap-set ddskk-bridge-j-mode-map "<muhenkan>" #'skk-latin-mode)
(keymap-set ddskk-bridge-j-mode-map "S-SPC" #'skk-latin-mode)
(keymap-set ddskk-bridge-j-mode-map "<f13>" #'skk-toggle-characters)

(keymap-set ddskk-bridge-henkan-map "<muhenkan>" #'keyboard-quit)
(keymap-set ddskk-bridge-henkan-map "<henkan>" #'skk-kakutei)

;; 注釈（▼の下に、少したってから出る）。
(setq skk-show-annotation t skk-annotation-delay 0.1)

;; 閉じ括弧を自動で入れ、カーソルを括弧の間に置く。
(setq skk-auto-insert-paren t)

;; 2 つのキーの同時打鍵で変換を始める。
(setq skk-sticky-key '(?f ?j) skk-sticky-double-interval 1)
