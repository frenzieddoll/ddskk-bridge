; DDSKK Bridge のデモの打鍵（AutoHotkey v1.1）
;
; 2 つの使い方がある。
;
; 1. 録画を全部まかせる: examples\record-demos.ps1 が、デモごとに
;    「AutoHotkeyU64.exe demo-keys.ahk ラベル メモ帳のPID HOME 拡大の回数」
;    の形でこのスクリプトを呼ぶ（ラベルの打鍵をして終わる）。設定と辞書は
;    record-demos.ps1 が別の HOME に用意するので、自分の設定は変わらない。
;
; 2. 手で録画する: 引数なしで起動し、録画中に F6〜F11 を押す。メモ帳などに
;    デモのキーを一定の速さで打つ。
;    F7〜F9・F11 は examples/demo-init.el と examples/SKK-JISYO.demo を
;    入れてから使う。F6 は基本の辞書（SKK-JISYO.L）だけで動く。
;    F10 はインストーラーで「bridge: IME のコマンド」を選び、init.el に
;    (ddskk-bridge-add-jisyo "SKK-JISYO.bridge") があるときに使う。
;
;   F6  Basic     文章: 6 つの文を書く（漢字・送り仮名・カタカナ・英数）
;   F7  Calendar  暦: ひので・まんげつ・きゅうれき・がんたん
;   F8  Calc      計算と数値: /=1+2*3・/=2^100・/=sqrt(2)・1234#ぜいこみ・3#にちご
;   F10 Commands  IME のコマンド: /@version で版を表示し、/@restart で Emacs を再起動してすぐ変換する
;   F11 Ask       自分のコマンド: /@name で名前を尋ね、挨拶をメッセージに出す
;   F12 打鍵を止める（スクリプトを読み直す）
;
; 録画スクリプトだけから使うもの（設定は record-demos.ps1 の $Demos）:
;   EmacsKeys     変換中の Emacs のキー（C-a・C-f・C-d・C-e・C-h）
;   Registration  辞書登録の中で、さらに辞書登録する
;   Candidates    候補・注釈・候補一覧・DDSKK のメッセージ
;   Settings      init.el を書き換え、/@restart で反映する
;   Extensions    DDSKK の拡張: skk-hint・単漢字・総画数・Lisp のシンボルの補完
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
; 最後の画面を見せる時間（ミリ秒）
EndTime := 1500

; 録画スクリプトからの呼び出し: ラベル PID HOME 拡大の回数
if (A_Args.Length() >= 1) {
    DemoLabel := A_Args[1]
    DemoPid := A_Args[2]
    DemoHome := A_Args[3]
    DemoZoom := A_Args[4]
    if (DemoPid != "") {
        WinActivate, ahk_pid %DemoPid%
        WinWaitActive, ahk_pid %DemoPid%,, 10
        if ErrorLevel
            ExitApp, 2
        Sleep, 300
    }
    if !IsLabel(DemoLabel)
        ExitApp, 3
    Gosub, %DemoLabel%
    ExitApp, 0
}
return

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
    global EndTime
    Sleep, 300
    Send, ^l
    Sleep, %EndTime%
}

; キーを 1 つ送り、wait ミリ秒待つ。
Key(keys, wait := 500) {
    Send, %keys%
    Sleep, %wait%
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

; /@version のメッセージボックスを、メモ帳の左上寄りに移して見せ、閉じる。
; 手で録画するとき（DemoPid がない）は、ボックスが出るのを待つだけ。
ShowVersionBox() {
    global DemoPid
    box := "ahk_class #32770 ahk_exe ddskk-bridge-server.exe"
    WinWait, %box%,, 10
    if ErrorLevel
        return
    if (DemoPid != "") {
        WinGetPos, x, y,,, ahk_pid %DemoPid%
        WinMove, %box%,, x + 60, y + 140
    }
    WinActivate, %box%
    Sleep, 3500
    ControlSend,, {Enter}, %box%
    WinWaitClose, %box%,, 5
    if (DemoPid != "") {
        WinActivate, ahk_pid %DemoPid%
        WinWaitActive, ahk_pid %DemoPid%,, 5
    }
    Sleep, 500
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
    SetKeyDelay, 120, 30
}

; 録画の前: メモ帳の文字を大きくする（Ctrl+＋ を DemoZoom 回）。
Setup:
    Loop, %DemoZoom%
    {
        Send, ^{NumpadAdd}
        Sleep, 80
    }
    Sleep, 500
return

; 録画の後: 未確定を確定して英数に戻し、文書を空にしてメモ帳を閉じる
; （空なので保存を尋ねられない）。
Cleanup:
    Send, ^j
    Sleep, 300
    Send, ^l
    Sleep, 300
    Send, ^a
    Sleep, 200
    Send, {Delete}
    Sleep, 300
    WinClose, ahk_pid %DemoPid%
    WinWaitClose, ahk_pid %DemoPid%,, 5
return

Basic:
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

Calendar:
    Start()
    Convert("Hinode")
    Convert("Mangetu")
    Convert("Kyuureki")
    Convert("Gantan", true)
    Finish()
return

Calc:
    Start()
    Convert("/=1+2*3")
    Convert("/=2^100")
    Convert("/=sqrt(2)")
    Convert("Q1234zeikomi")
    Convert("Q3nitigo", true)
    Finish()
return

Commands:
    Start()
    Command("/@version")
    ; 版はランチャーのメッセージボックスに出る。録画の範囲（メモ帳の中）に
    ; 移して前に出し、見せてから OK で閉じる。
    ShowVersionBox()
    Command("/@restart")
    ; 再起動を待ってから、すぐ変換できることを見せる。
    Sleep, 2000
    ; 再起動の直後は最初のキーが届かないことがあるので、C-j を 2 回送る
    ; （届いていれば、2 回目は何も起きない）。
    Send, ^j
    Send, ^j
    Sleep, 300
    Convert("Saikidou", true)
    Finish()
return

Ask:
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

; ▽かいいぎ の余分な「い」を C-a・C-f・C-d で消し、C-e で末尾に戻って変換する。
; ▽きかいい の最後の「い」は C-h で消す。
EmacsKeys:
    Start()
    SendRaw, Kaiigi
    Sleep, 1000
    Key("^a", 700)
    Key("^f", 500)
    Key("^f", 700)
    Key("^d", 900)
    Key("^e", 700)
    Key("{Space}", ShowTime)
    Key("{Enter}", NextTime)
    Key("{Enter}", 300)
    SendRaw, Kikaii
    Sleep, 1000
    Key("^h", 900)
    Key("{Space}", ShowTime)
    Key("{Enter}", NextTime)
    Finish()
return

; 辞書にない「にゃんこせんせい」を登録する。登録の欄で「にゃんこ」も辞書に
; ないので、その中でさらに登録する（q でカタカナにして確定）。
Registration:
    Start()
    SendRaw, Nyankosensei
    Sleep, 500
    Key("{Space}", 1500)
    SendRaw, Nyanko
    Sleep, 500
    Key("{Space}", 1500)
    ; ▽にゃんこ を q でカタカナにして確定する。
    SendRaw, Nyankoq
    Sleep, 800
    Key("{Enter}", 1200)
    SendRaw, Sensei
    Sleep, 300
    Key("{Space}", ShowTime)
    Key("^j", 800)
    Key("{Enter}", NextTime)
    Key("{Enter}", 300)
    ; 登録した語で変換できる。
    Convert("Nyankosensei", true)
    Finish()
return

; 候補を SPC で替え（注釈が下に出る）、5 回目の SPC で候補一覧を出して選ぶ。
; 補完できる読みがないときは、DDSKK のメッセージが出る。
Candidates:
    Start()
    SendRaw, Sikou
    Sleep, 300
    Key("{Space}", ShowTime)
    Key("{Space}", 1400)
    Key("{Space}", 1400)
    Key("{Space}", 1400)
    Key("{Space}", 2200)
    Key("d", NextTime)
    Key("{Enter}", 300)
    SendRaw, Hoge
    Sleep, 300
    Key("{Tab}", 2500)
    Key("^g", NextTime)
    Finish()
return

; init.el を開いて候補一覧の文字を大きくし、/@restart で反映する。
Settings:
    Start()
    SendRaw, Sikou
    Sleep, 300
    Loop, 5
        Key("{Space}", 400)
    Sleep, 1200
    Key("^g", 300)
    Key("^g", 300)
    Key("^l", 500)
    ; init.el を新しいタブで開く。
    ; ファイル名の欄にパスを入れる（1 文字ずつ打つと長く、録画が冗長になる）。
    Send, ^o
    WinWait, ahk_class #32770 ahk_pid %DemoPid%,, 10
    Sleep, 800
    ControlSetText, Edit1, %DemoHome%\.ddskk-bridge\user\init.el, ahk_class #32770 ahk_pid %DemoPid%
    Sleep, 300
    ControlSend, Edit1, {Enter}, ahk_class #32770 ahk_pid %DemoPid%
    WinWaitClose, ahk_class #32770 ahk_pid %DemoPid%,, 10
    Sleep, 1500
    Key("^{End}", 500)
    Key("{Enter}", 300)
    SendRaw, (setq ddskk-bridge-panel-font-percent 320)
    Sleep, 1000
    Key("^s", 1000)
    Key("^w", 1000)
    ; 日本語入力に入ると、init.el が変わったことを知らせる（次のキーで消えるので、
    ; 何も打たずに見せる）。
    Start()
    Sleep, 4000
    Command("/@restart")
    Sleep, 2000
    Send, ^j
    Send, ^j
    Sleep, 300
    SendRaw, Sikou
    Sleep, 300
    Loop, 5
        Key("{Space}", 400)
    Sleep, 2000
    Key("^g", 300)
    Key("^g", 300)
    Finish()
return

; skk-hint（; の後の読みで絞る）、単漢字（@）、総画数（Q4@）、Lisp のシンボルの補完。
Extensions:
    Start()
    Convert("Kandou;aida")
    ; 読みが「たん」の漢字を 1 字ずつ、注釈（部首と画数）付きで出す。
    SendRaw, Tan@
    Sleep, 300
    Key("{Space}", 1500)
    Key("{Space}", 1500)
    Key("{Space}", 1500)
    Key("{Enter}", NextTime)
    Key("{Enter}", 300)
    ; 総画数が 4 の漢字。
    SendRaw, Q4@
    Sleep, 300
    Key("{Space}", 1500)
    Key("{Space}", 1500)
    Key("{Enter}", NextTime)
    Key("{Enter}", 300)
    SendRaw, /defi~
    Sleep, 300
    Key("{Space}", 1200)
    Key("{Space}", 1200)
    Key("{Enter}", NextTime)
    Finish()
return

F6::Gosub, Basic
F7::Gosub, Calendar
F8::Gosub, Calc
F10::Gosub, Commands
F11::Gosub, Ask
F12::Reload
