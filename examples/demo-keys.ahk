; DDSKK Bridge のデモの打鍵（AutoHotkey v1.1）
;
; 録画中に F7・F8・F9 を押すと、メモ帳などにデモのキーを一定の速さで打つ。
; examples/demo-init.el と examples/SKK-JISYO.demo を入れてから使う。
;
;   F7  暦: ひので・まんげつ・きゅうれき・がんたん
;   F8  計算: /=1+2*3・/=2^100・/=sqrt(2)
;   F9  数値: 1234#ぜいこみ・3#にちご
;   F12 打鍵を止める（スクリプトを読み直す）
;
; 始める前に: 入力方式を DDSKK Bridge にして、英数（C-l の状態）にしておく。
; 各デモは C-j でひらがなにして始め、C-l で英数に戻して終わる。

#NoEnv
#SingleInstance Force
SendMode Event
; 1 キーごとの間と押している時間（ミリ秒）。速すぎると見づらい。
SetKeyDelay, 120, 30

; 変換したあと、結果を見せる時間（ミリ秒）
ShowTime := 1800
; 確定したあと、次へ移るまでの時間（ミリ秒）
NextTime := 600

; 読みを打って変換し、結果を見せてから確定して改行する。
Convert(reading, last := false) {
    global ShowTime, NextTime
    SendRaw, %reading%
    Sleep, 300
    Send, {Space}
    Sleep, %ShowTime%
    ; かなモードの RET は確定だけ（改行しない）。
    Send, {Enter}
    Sleep, %NextTime%
    if (!last) {
        Send, {Enter}
        Sleep, 300
    }
}

Start() {
    Send, ^j
    Sleep, 400
}

Finish() {
    Sleep, 300
    Send, ^l
}

F7::
    Start()
    Convert("Hinode")
    Convert("Mangetu")
    Convert("Kyuureki")
    Convert("Gantan", true)
    Finish()
return

F8::
    Start()
    Convert("/=1+2*3")
    Convert("/=2^100")
    Convert("/=sqrt(2)", true)
    Finish()
return

F9::
    Start()
    Convert("Q1234zeikomi")
    Convert("Q3nitigo", true)
    Finish()
return

F12::Reload
