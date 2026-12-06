; Relay Deck installer for Windows (Inno Setup 6.4+).
;
; Don't compile this file directly: run installer\windows\build.ps1, which
; builds the core and the desktop app, stages them, and passes these defines:
;   AppVersion  e.g. 1.0.0
;   StageDir    folder holding relay_deck_desktop.exe, relay-deck-core.exe and the rest
;   OutputDir   where RelayDeck-Setup-<version>.exe is written

#ifndef AppVersion
  #error AppVersion is not defined. Build with installer\windows\build.ps1.
#endif
#ifndef StageDir
  #error StageDir is not defined. Build with installer\windows\build.ps1.
#endif
#ifndef OutputDir
  #define OutputDir "..\..\dist"
#endif

#define AppName "Relay Deck"
#define AppExe "relay_deck_desktop.exe"
#define CoreExe "relay-deck-core.exe"
#define FirewallRule "Relay Deck core"

[Setup]
; Keep AppId the same in every release, so upgrades replace the old install.
AppId={{6F3B9C2E-4A71-4D8B-9E25-1C7A0D5B8F43}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher=Relay Deck
VersionInfoVersion={#AppVersion}
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
; Per-user install by default (no admin prompt). Choosing "all users" in the
; dialog installs to Program Files and also adds the firewall rule.
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
OutputDir={#OutputDir}
OutputBaseFilename=RelayDeck-Setup-{#AppVersion}
SetupIconFile=..\..\apps\desktop\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#AppExe}
UninstallDisplayName={#AppName}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
CloseApplications=force
RestartApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked
Name: "startup"; Description: "Start the Relay Deck service when I sign in, so phones can connect without opening the app"; GroupDescription: "Startup:"

[Files]
Source: "{#StageDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\{#AppExe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExe}"; Tasks: desktopicon

[Registry]
; HKA is HKCU for a per-user install and HKLM for an all-users install.
Root: HKA; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "RelayDeckCore"; ValueData: """{app}\{#CoreExe}"""; Flags: uninsdeletevalue; Tasks: startup

[Run]
; Without an inbound rule, Windows asks on first run; per-user installs leave it to that prompt.
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""{#FirewallRule}"""; Flags: runhidden; Check: IsAdminInstallMode
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall add rule name=""{#FirewallRule}"" dir=in action=allow program=""{app}\{#CoreExe}"" enable=yes profile=private"; Flags: runhidden; Check: IsAdminInstallMode
Filename: "{app}\{#AppExe}"; Description: "{cm:LaunchProgram,{#AppName}}"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{sys}\taskkill.exe"; Parameters: "/F /IM {#AppExe}"; Flags: runhidden; RunOnceId: "KillApp"
Filename: "{sys}\taskkill.exe"; Parameters: "/F /IM {#CoreExe}"; Flags: runhidden; RunOnceId: "KillCore"
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""{#FirewallRule}"""; Flags: runhidden; Check: IsAdminInstallMode; RunOnceId: "DelFirewall"

; Pairings, controls and arrangements in %APPDATA%\RelayDeck are kept on
; uninstall, so reinstalling keeps paired phones.

[Code]
procedure StopRelayDeck();
var
  Code: Integer;
begin
  // The core runs in the tray and outlives the GUI, so the Restart Manager
  // can't always close it. Stop both before files are replaced.
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM {#AppExe}', '', SW_HIDE, ewWaitUntilTerminated, Code);
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM {#CoreExe}', '', SW_HIDE, ewWaitUntilTerminated, Code);
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  StopRelayDeck();
  Result := '';
end;
