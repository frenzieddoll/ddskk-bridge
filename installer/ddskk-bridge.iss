; Inno Setup 6 script for ddskk-bridge. Built by installer\build-package.ps1,
; which stages the files and passes:
;   /DAppVersion=X.Y.Z /DStageDir=...\target\package\stage
;
; Installs for all users into Program Files (readable from sandboxed
; apps), registers the 64- and 32-bit TSF DLLs, starts the launcher at
; every logon (HKLM Run) and right away for the installing user.
;
; Upgrades need no restart: the IME DLLs are loaded by nearly every
; application, so they cannot be overwritten; they are renamed out of
; the way first (a loaded DLL may be renamed) and the old copies are
; deleted at the next restart. Uninstalling does the same with DLLs
; still in use. The DLLs' names carry the build time, so that a deletion
; scheduled for an old DLL never hits a new one of the same name.
;
; This file is UTF-8 with a BOM, for the Japanese texts.

#ifndef AppVersion
  #error Pass /DAppVersion=X.Y.Z (see installer\build-package.ps1)
#endif
#ifndef StageDir
  #error Pass /DStageDir=PATH (see installer\build-package.ps1)
#endif

#define BuildStamp GetDateTimeString('yyyymmddhhnnss', '', '')

; CLSID_TEXT_SERVICE in crates/windows-tsf/src/tip/mod.rs.
#define TipClsid "{F496280C-36C8-4EEB-8559-173078E759E5}"

[Setup]
AppId={{34E81DCD-0D8D-40D1-A084-D9A6E04BE524}
AppName=DDSKK Bridge
AppVersion={#AppVersion}
AppPublisher=frenzieddoll
AppPublisherURL=https://github.com/frenzieddoll/ddskk-bridge
DefaultDirName={autopf}\ddskk-bridge
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
LicenseFile={#StageDir}\licenses\ddskk-bridge-LICENSE.txt
OutputBaseFilename=ddskk-bridge-{#AppVersion}-setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
SetupIconFile=..\assets\icon.ico
UninstallDisplayName=DDSKK Bridge
UninstallDisplayIcon={app}\ddskk-bridge-server.exe
; Applications keep using the renamed DLLs until they restart; that is
; fine, so do not offer to close them.
CloseApplications=no

[Languages]
Name: "ja"; MessagesFile: "compiler:Languages\Japanese.isl"
Name: "en"; MessagesFile: "compiler:Default.isl"

[CustomMessages]
ja.DictSetup=使う辞書を選ぶ
en.DictSetup=Choose the dictionaries
ja.DictBase=基本の辞書（SKK-JISYO）
en.DictBase=Main dictionary (SKK-JISYO)
ja.DictExtra=追加の辞書（使うには init.el に書きます。初めてのときは自動で書きます）
en.DictExtra=More dictionaries (used when listed in init.el; written there for new users)
ja.DictBaseL=L（約17万語。おすすめ）
en.DictBaseL=L (about 170,000 words; recommended)
ja.DictBaseML=ML（約5万語）
en.DictBaseML=ML (about 50,000 words)
ja.DictBaseM=M（約8千語）
en.DictBaseM=M (about 8,000 words)
ja.DictBaseS=S（約3千語）
en.DictBaseS=S (about 3,000 words)
ja.Dict_lisp=lisp: 日付・時刻・単位の換算（きょう、いま、#にちご など）
en.Dict_lisp=lisp: Dates, times, units (kyou, ima, ...)
ja.Dict_jinmei=jinmei: 人名（姓・名）
en.Dict_jinmei=jinmei: Family and given names
ja.Dict_fullname=fullname: 有名人などの氏名
en.Dict_fullname=fullname: Full names of well-known people
ja.Dict_propernoun=propernoun: 固有名詞（会社・製品・作品など）
en.Dict_propernoun=propernoun: Proper nouns
ja.Dict_geo=geo: 地名
en.Dict_geo=geo: Place names
ja.Dict_station=station: 駅名
en.Dict_station=station: Railway stations
ja.Dict_okinawa=okinawa: 沖縄の言葉・地名・人名
en.Dict_okinawa=okinawa: Okinawan words and names
ja.Dict_law=law: 法律用語
en.Dict_law=law: Legal terms
ja.Dict_assoc=assoc: 記号・略語などの連想
en.Dict_assoc=assoc: Symbols and abbreviations
ja.Dict_pubdicplus=pubdic+: Pubdic+ の追加の語
en.Dict_pubdicplus=pubdic+: Additional words from Pubdic+
ja.Dict_edict=edict: 英和（英単語から日本語）
en.Dict_edict=edict: English to Japanese
ja.Dict_zipcode=zipcode: 郵便番号から住所（/1000001 のように打つ）
en.Dict_zipcode=zipcode: Addresses by postal code (/1000001)
ja.Dict_office_zipcode=office.zipcode: 郵便番号（事業所）
en.Dict_office_zipcode=office.zipcode: Postal codes of offices
ja.Dict_jis2=JIS2: JIS 第2水準の漢字（部首の名前で引く）
en.Dict_jis2=JIS2: JIS level 2 kanji, by radical name
ja.Dict_jis2004=JIS2004: JIS X 0213:2004 で追加された漢字
en.Dict_jis2004=JIS2004: Kanji added in JIS X 0213:2004
ja.Dict_jis3_4=JIS3_4: JIS 第3・第4水準の漢字
en.Dict_jis3_4=JIS3_4: JIS level 3 and 4 kanji
ja.Dict_itaiji=itaiji: 異体字
en.Dict_itaiji=itaiji: Variant kanji
ja.Dict_bridge=bridge: IME のコマンド（/@restart で Emacs を再起動 など。確かめてから行う）
en.Dict_bridge=bridge: IME commands (/@restart restarts Emacs, ...; asks first)
ja.Options=オプション:
en.Options=Options:
ja.FastStart=日本語入力を速く始める（DDSKK と選んだ辞書を、インストールのときに読み込んでおく。インストールが約 20 秒延び、ディスクを 25〜45 MB 使う）
en.FastStart=Start Japanese input faster (read DDSKK and the chosen dictionaries now; setup takes about 20 s more and 25-45 MB of disk)
ja.EmacsKeys=変換中に Emacs のキーを使う（▽ と登録の欄で、C-f C-b C-a C-e C-d C-h が Emacs と同じに動く。そのあいだアプリの Ctrl+F などは効かない）
en.EmacsKeys=Use Emacs keys while composing (C-f C-b C-a C-e C-d C-h act as in Emacs in ▽ and the registration field; the application's Ctrl+F etc. do not work then)
ja.Dumping=辞書を読み込んで、日本語入力が速く始まるようにしています…
en.Dumping=Reading the dictionaries so that Japanese input starts fast...

; One "type" only, so setup shows just the list. The dictionaries go into
; Program Files: DDSKK runs Lisp in them, so changing them should need an
; administrator. The launcher makes a new user's init.el from the ones it
; finds there (crates\launcher\src\first_settings.rs).
[Types]
Name: "custom"; Description: "{cm:DictSetup}"; Flags: iscustom

[Components]
Name: "base"; Description: "{cm:DictBase}"; Types: custom; Flags: fixed
Name: "base\l"; Description: "{cm:DictBaseL}"; Types: custom; Flags: exclusive
Name: "base\ml"; Description: "{cm:DictBaseML}"; Flags: exclusive
Name: "base\m"; Description: "{cm:DictBaseM}"; Flags: exclusive
Name: "base\s"; Description: "{cm:DictBaseS}"; Flags: exclusive
Name: "extra"; Description: "{cm:DictExtra}"
Name: "extra\lisp"; Description: "{cm:Dict_lisp}"
Name: "extra\jinmei"; Description: "{cm:Dict_jinmei}"
Name: "extra\fullname"; Description: "{cm:Dict_fullname}"
Name: "extra\propernoun"; Description: "{cm:Dict_propernoun}"
Name: "extra\geo"; Description: "{cm:Dict_geo}"
Name: "extra\station"; Description: "{cm:Dict_station}"
Name: "extra\okinawa"; Description: "{cm:Dict_okinawa}"
Name: "extra\law"; Description: "{cm:Dict_law}"
Name: "extra\assoc"; Description: "{cm:Dict_assoc}"
Name: "extra\pubdicplus"; Description: "{cm:Dict_pubdicplus}"
Name: "extra\edict"; Description: "{cm:Dict_edict}"
Name: "extra\zipcode"; Description: "{cm:Dict_zipcode}"
Name: "extra\office_zipcode"; Description: "{cm:Dict_office_zipcode}"
Name: "extra\jis2"; Description: "{cm:Dict_jis2}"
Name: "extra\jis2004"; Description: "{cm:Dict_jis2004}"
Name: "extra\jis3_4"; Description: "{cm:Dict_jis3_4}"
Name: "extra\itaiji"; Description: "{cm:Dict_itaiji}"
Name: "extra\bridge"; Description: "{cm:Dict_bridge}"

[Files]
; The 32-bit DLL first: the TSF profile records the path of the DLL that
; registered last, and that should be the 64-bit one.
Source: "{#StageDir}\bin\ddskk_bridge_tsf32.dll"; DestDir: "{app}\bin"; DestName: "ddskk_bridge_tsf32-{#BuildStamp}.dll"; Flags: ignoreversion regserver 32bit
Source: "{#StageDir}\bin\ddskk_bridge_tsf64.dll"; DestDir: "{app}\bin"; DestName: "ddskk_bridge_tsf64-{#BuildStamp}.dll"; Flags: ignoreversion regserver 64bit
Source: "{#StageDir}\ddskk-bridge-server.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#StageDir}\lisp\*"; DestDir: "{app}\lisp"; Flags: ignoreversion recursesubdirs
Source: "site-start-emacs-keys.el"; DestDir: "{app}"; DestName: "site-start.el"; Tasks: emacskeys; Flags: ignoreversion
Source: "{#StageDir}\ddskk\*"; DestDir: "{app}\ddskk"; Flags: ignoreversion recursesubdirs
Source: "{#StageDir}\dict\SKK-JISYO.L"; DestDir: "{app}\dict"; Components: base\l; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.ML"; DestDir: "{app}\dict"; Components: base\ml; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.M"; DestDir: "{app}\dict"; Components: base\m; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.S"; DestDir: "{app}\dict"; Components: base\s; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.lisp"; DestDir: "{app}\dict"; Components: extra\lisp; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.jinmei"; DestDir: "{app}\dict"; Components: extra\jinmei; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.fullname"; DestDir: "{app}\dict"; Components: extra\fullname; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.propernoun"; DestDir: "{app}\dict"; Components: extra\propernoun; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.geo"; DestDir: "{app}\dict"; Components: extra\geo; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.station"; DestDir: "{app}\dict"; Components: extra\station; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.okinawa"; DestDir: "{app}\dict"; Components: extra\okinawa; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.law"; DestDir: "{app}\dict"; Components: extra\law; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.assoc"; DestDir: "{app}\dict"; Components: extra\assoc; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.pubdic+"; DestDir: "{app}\dict"; Components: extra\pubdicplus; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.edict"; DestDir: "{app}\dict"; Components: extra\edict; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.zipcode"; DestDir: "{app}\dict"; Components: extra\zipcode; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.office.zipcode"; DestDir: "{app}\dict"; Components: extra\office_zipcode; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.JIS2"; DestDir: "{app}\dict"; Components: extra\jis2; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.JIS2004"; DestDir: "{app}\dict"; Components: extra\jis2004; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.JIS3_4"; DestDir: "{app}\dict"; Components: extra\jis3_4; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.itaiji"; DestDir: "{app}\dict"; Components: extra\itaiji; Flags: ignoreversion
Source: "{#StageDir}\dict\SKK-JISYO.bridge"; DestDir: "{app}\dict"; Components: extra\bridge; Flags: ignoreversion
Source: "{#StageDir}\emacs\*"; DestDir: "{app}\emacs"; Flags: ignoreversion recursesubdirs
Source: "{#StageDir}\doc\*"; DestDir: "{app}\doc"; Flags: ignoreversion recursesubdirs
Source: "{#StageDir}\licenses\*"; DestDir: "{app}\licenses"; Flags: ignoreversion recursesubdirs

; Options, on a page of their own after the dictionaries. Checked unless
; unticked (or marked unchecked), also when updating from a version
; without them (Setup keeps which tasks were unticked).
[Tasks]
; [Run] makes emacs\ddskk-bridge.pdmp.
Name: "faststart"; Description: "{cm:FastStart}"; GroupDescription: "{cm:Options}"
; site-start.el (installer\site-start-emacs-keys.el), read before each
; user's init.el. Off unless ticked.
Name: "emacskeys"; Description: "{cm:EmacsKeys}"; GroupDescription: "{cm:Options}"; Flags: unchecked

[InstallDelete]
; Files of an earlier version that this one does not have, and
; dictionaries no longer chosen.
Type: filesandordirs; Name: "{app}\lisp"
Type: filesandordirs; Name: "{app}\ddskk"
Type: filesandordirs; Name: "{app}\emacs"
Type: filesandordirs; Name: "{app}\dict"
Type: filesandordirs; Name: "{app}\licenses"
; Made from the options above: gone unless chosen again.
Type: files; Name: "{app}\site-start.el"

[Registry]
Root: HKLM; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "ddskk-bridge-server"; ValueData: """{app}\ddskk-bridge-server.exe"""; Flags: uninsdeletevalue

[Run]
; Emacs with DDSKK and the chosen dictionaries read, which the launcher
; starts from (lisp\ddskk-bridge-dump.el). Made here because it holds the
; dictionaries chosen above and works only with this emacs.exe. Nothing of
; the user's goes into it. If it fails, or "faststart" is not chosen, Emacs
; starts without it ([InstallDelete] removed any earlier one with emacs\).
Filename: "{app}\emacs\bin\emacs.exe"; Parameters: "-Q --batch -L ""{app}\lisp"" -l ddskk-bridge-dump -f ddskk-bridge-dump ""{app}\emacs\ddskk-bridge.pdmp"""; StatusMsg: "{cm:Dumping}"; Tasks: faststart; Flags: runhidden
; As the user who ran setup, not elevated: applications must be able to
; reach the launcher's pipe.
Filename: "{app}\ddskk-bridge-server.exe"; Flags: nowait runasoriginaluser

[UninstallDelete]
; Made at install time ([Run] above).
Type: files; Name: "{app}\emacs\ddskk-bridge.pdmp"
; DLL copies set aside earlier, if free now (else deleted at restart).
Type: files; Name: "{app}\bin\*.old-*"
Type: files; Name: "{app}\*.old-*"

[Code]
procedure StopLaunchers;
var
  Code: Integer;
begin
  // Every user's launcher (setup runs elevated); each takes its Emacs
  // with it (job object).
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM ddskk-bridge-server.exe', '',
       SW_HIDE, ewWaitUntilTerminated, Code);
  Sleep(500);
end;

// Move DLLs that cannot be deleted (loaded by applications) out of the
// way, and have Windows delete them, under their new name, at the next
// restart.
procedure SetAsideDlls(const Dir, Pattern: String);
var
  Find: TFindRec;
  Path, Aside: String;
  N: Integer;
begin
  if FindFirst(Dir + '\' + Pattern, Find) then
  try
    repeat
      Path := Dir + '\' + Find.Name;
      if not DeleteFile(Path) then
      begin
        N := 0;
        repeat
          N := N + 1;
          Aside := Path + '.old-' + IntToStr(N);
        until not FileExists(Aside);
        if RenameFile(Path, Aside) then
          RestartReplace(Aside, '')
        else
          Log('Could not set aside ' + Path);
      end;
    until not FindNext(Find);
  finally
    FindClose(Find);
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  App: String;
begin
  StopLaunchers;
  App := ExpandConstant('{app}');
  // Earlier set-aside copies are already due at restart; delete the free
  // ones now.
  DelTree(App + '\bin\*.old-*', False, True, False);
  DelTree(App + '\*.old-*', False, True, False);
  SetAsideDlls(App + '\bin', '*.dll');
  // Copies left by installer\install.ps1 (development installs).
  SetAsideDlls(App, 'ddskk_bridge_tsf*.dll');
  RegDeleteValue(HKCU, 'Software\Microsoft\Windows\CurrentVersion\Run', 'ddskk-bridge-server');
  Result := '';
end;

function InitializeUninstall: Boolean;
begin
  StopLaunchers;
  Result := True;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
  begin
    // TSF leaves the IME's emptied keys behind (and the per-user one it
    // made when the IME was turned on). Only our CLSID is touched.
    RegDeleteKeyIncludingSubkeys(HKLM, 'SOFTWARE\Microsoft\CTF\TIP\{#TipClsid}');
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\Microsoft\CTF\TIP\{#TipClsid}');
    // DLLs still in use (the uninstaller could not delete them) go at
    // the next restart, then the folders: restart deletions run in
    // order, so they are empty by then.
    SetAsideDlls(ExpandConstant('{app}\bin'), '*.dll');
    if DirExists(ExpandConstant('{app}\bin')) then
      RestartReplace(ExpandConstant('{app}\bin'), '');
    if DirExists(ExpandConstant('{app}')) then
      RestartReplace(ExpandConstant('{app}'), '');
  end;
end;
