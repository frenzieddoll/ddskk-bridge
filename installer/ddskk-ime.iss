; Inno Setup 6 script for ddskk-ime. Built by installer\build-package.ps1,
; which stages the files and passes:
;   /DAppVersion=0.1.0 /DStageDir=...\target\package\stage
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
; Keep this file ASCII.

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
AppId={{8F23A261-9879-42AD-9135-98F6FB35BE19}
AppName=DDSKK IME
AppVersion={#AppVersion}
AppPublisher=frenzieddoll
AppPublisherURL=https://github.com/frenzieddoll/ddskk-ime
DefaultDirName={autopf}\ddskk-ime
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
LicenseFile={#StageDir}\licenses\ddskk-ime-LICENSE.txt
OutputBaseFilename=ddskk-ime-{#AppVersion}-setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
UninstallDisplayName=DDSKK IME
UninstallDisplayIcon={app}\ddskk-ime-server.exe
; Applications keep using the renamed DLLs until they restart; that is
; fine, so do not offer to close them.
CloseApplications=no

[Languages]
Name: "ja"; MessagesFile: "compiler:Languages\Japanese.isl"
Name: "en"; MessagesFile: "compiler:Default.isl"

[Files]
; The 32-bit DLL first: the TSF profile records the path of the DLL that
; registered last, and that should be the 64-bit one.
Source: "{#StageDir}\bin\ddskk_ime_tsf32.dll"; DestDir: "{app}\bin"; DestName: "ddskk_ime_tsf32-{#BuildStamp}.dll"; Flags: ignoreversion regserver 32bit
Source: "{#StageDir}\bin\ddskk_ime_tsf64.dll"; DestDir: "{app}\bin"; DestName: "ddskk_ime_tsf64-{#BuildStamp}.dll"; Flags: ignoreversion regserver 64bit
Source: "{#StageDir}\ddskk-ime-server.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#StageDir}\lisp\*"; DestDir: "{app}\lisp"; Flags: ignoreversion recursesubdirs
Source: "{#StageDir}\ddskk\*"; DestDir: "{app}\ddskk"; Flags: ignoreversion recursesubdirs
Source: "{#StageDir}\dict\*"; DestDir: "{app}\dict"; Flags: ignoreversion recursesubdirs
Source: "{#StageDir}\emacs\*"; DestDir: "{app}\emacs"; Flags: ignoreversion recursesubdirs
Source: "{#StageDir}\doc\*"; DestDir: "{app}\doc"; Flags: ignoreversion recursesubdirs
Source: "{#StageDir}\licenses\*"; DestDir: "{app}\licenses"; Flags: ignoreversion recursesubdirs

[InstallDelete]
; Files of an earlier version that this one does not have.
Type: filesandordirs; Name: "{app}\lisp"
Type: filesandordirs; Name: "{app}\ddskk"
Type: filesandordirs; Name: "{app}\emacs"
Type: filesandordirs; Name: "{app}\licenses"

[Registry]
Root: HKLM; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "ddskk-ime-server"; ValueData: """{app}\ddskk-ime-server.exe"""; Flags: uninsdeletevalue

[Run]
; As the user who ran setup, not elevated: applications must be able to
; reach the launcher's pipe.
Filename: "{app}\ddskk-ime-server.exe"; Flags: nowait runasoriginaluser

[UninstallDelete]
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
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM ddskk-ime-server.exe', '',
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
  SetAsideDlls(App, 'ddskk_ime_tsf*.dll');
  RegDeleteValue(HKCU, 'Software\Microsoft\Windows\CurrentVersion\Run', 'ddskk-ime-server');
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
