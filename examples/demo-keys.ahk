; DDSKK Bridge のデモの打鍵（AutoHotkey v1.1）
;
; 録画中に F6〜F11 を押すと、メモ帳などにデモのキーを一定の速さで打つ。
; F7〜F9 は examples/demo-init.el と examples/SKK-JISYO.demo を入れてから使う。
; F6 は基本の辞書（SKK-JISYO.L）だけで動く。
; F10 はインストーラーで「bridge: IME のコマンド」を選び、init.el に
; (ddskk-bridge-add-jisyo "SKK-JISYO.bridge") があるときに使う。
; F11 は F7〜F9 と同じく demo-init.el と SKK-JISYO.demo を使う。
;
;   F6  文章: 6 つの文を書く（漢字・送り仮名・カタカナ・英数）
;   F7  暦: ひので・まんげつ・きゅうれき・がんたん
;   F8  計算: /=1+2*3・/=2^100・/=sqrt(2)
;   F9  数値: 1234#ぜいこみ・3#にちご
;   F10 IME のコマンド: /@version で版を表示し、/@restart で Emacs を再起動してすぐ変換する
;   F11 自分のコマンド: /@name で名前を尋ね、挨拶をメッセージに出す
;   F12 打鍵を止める（スクリプトを読み直す）
;
; 始める前に: 入力方式を DDSKK Bridge にして、英数（C-l の状態）にしておく。
; 各デモは C-j でひらがなにして始め、C-l で英数に戻して終わる。
; C-l は既定では効かない。examples/user-init.el の C-l の割り当てを init.el に書く。

#NoEnv
#SingleInstance Force
SendMode Event
; 1 キーごとの間と押している時間（ミリ秒）。速すぎると見づらい。
SetKeyDelay, 120, 30

; 変換したあと、結果を見せる時間（ミリ秒）
ShowTime := 1000
; 確定したあと、次へ移るまでの時間（ミリ秒）
NextTime := 600
; 文章（F6）で、変換の結果を見せる時間（ミリ秒）
PauseTime := 450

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

; コマンドを変換して説明を見せ、確定して yes と答える。
Command(reading) {
    global ShowTime
    SendRaw, %reading%
    Sleep, 300
    Send, {Space}
    Sleep, %ShowTime%
    Send, {Enter}
    Sleep, 800
    SendRaw, yes
    Sleep, 500
    Send, {Enter}
}

; 文章を打つ。keys の記号:
;   空白  変換（前後に間を置く）
;   _     キーは打たず、変換の結果を見せる間だけ置く
;   {..}  英数で打つ（C-l で入り、C-j で戻る）
Write(keys) {
    global PauseTime
    SetKeyDelay, 70, 30
    Loop, Parse, keys
    {
        c := A_LoopField
        if (c = " ") {
            Sleep, 200
            Send, {Space}
            Sleep, %PauseTime%
        } else if (c = "_") {
            Sleep, %PauseTime%
        } else if (c = "{") {
            Send, ^l
            Sleep, 100
        } else if (c = "}") {
            Send, ^j
            Sleep, 100
        } else {
            SendRaw, %c%
            if (c = "," or c = ".")
                Sleep, %PauseTime%
        }
    }
}

F6::
    Start()
    Write("Honmono no{DDSKK}ga,{Windows}deUgoI_teimasu.")
    Send, {Enter}
    Write("Nihongowo,Jibun deKugiRi_nagaraKaKi_masu.")
    Send, {Enter}
    Write("Bunsetu noKugiRi_niMayoWa_zu,OmoTta_toorinoBunsyou ninarimasu.")
    Send, {Enter}
    Write("KatakanaqmoKantan niUTe_masu.")
    Send, {Enter}
    Write("Jisyo toSettei ha,{Emacs}toOnaJi_monowo_TukaE_masu.")
    Send, {Enter}
    Write("konoBunsyou mo,Honmono no{DDSKK}deKaKi_masita.")
    Finish()
return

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

F10::
    Start()
    Command("/@version")
    ; 版のメッセージを見せる。
    Sleep, 3000
    Command("/@restart")
    ; 再起動を待ってから、すぐ変換できることを見せる。
    Sleep, 2000
    ; 再起動の直後は最初のキーが届かないことがあるので、C-j を 2 回送る
    ; （届いていれば、2 回目は何も起きない）。
    Send, ^j
;    Sleep, 300
    Send, ^j
    Sleep, 300
    Convert("Saikidou", true)
    Finish()
return

F11::
    Start()
    SendRaw, /@name
    Sleep, 300
    Send, {Space}
    Sleep, %ShowTime%
    Send, {Enter}
    Sleep, 800
    ; 尋ねる欄でも C-j で日本語を打てる。
    Send, ^j
    Sleep, 300
    SendRaw, Tarou
    Sleep, 300
    Send, {Space}
    Sleep, %ShowTime%
    ; 1 回目の RET で名前を確定し、2 回目で答える。
    Send, {Enter}
    Sleep, 500
    Send, {Enter}
    ; 挨拶のメッセージを見せる。
    Sleep, 3000
    Finish()
return

F12::Reload
