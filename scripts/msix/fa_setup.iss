; Fa - per-user Windows installer (Inno Setup 6).
;
; gh-2535 design (the "how do normal people install this" answer):
;   - PrivilegesRequired=lowest + {autopf}: with lowest privileges Inno maps
;     {autopf} to %LOCALAPPDATA%\Programs\Fa - NO UAC prompt, same shape as
;     the VS Code "user installer". A corrupt/partial install never needs
;     admin to fix (re-run the installer).
;   - Stable asset name (fa-setup-windows-x64.exe, no version suffix - same
;     contract as fa-app-windows-x64.zip) so the fa1.dev download button
;     never rots; re-running a NEW installer over an old install is the
;     supported update path (files are replaced in place, CloseApplications
;     asks only when Fa.exe is actually running).
;   - One AppId forever: updates land in the same install, the uninstaller
;     entry is replaced, never duplicated.
;
; Version + build dir come from the CI side:
;   iscc fa_setup.iss /DAPP_VERSION=1.2.3 /DBUILD_DIR=C:\abs\Release /Oout.exe
; Unsigned by default; scripts/msix/build_setup.ps1 signs via Azure
; Trusted Signing when the repo secrets are configured (TRUSTED_SIGNING_*),
; so warnings disappear the moment signing is enabled - no script change.
;
; NOTE: ASCII-only file (gh-1945 rule). ISCC 6 decodes a BOM-less .iss in
; the system ANSI codepage - UTF-8 punctuation would mojibake.

#ifndef APP_VERSION
  #define APP_VERSION "0.0.0"
#endif

#ifndef BUILD_DIR
  #define BUILD_DIR "build"
#endif

#define APP_NAME "Fa"
#define APP_EXE "Fa.exe"

[Setup]
AppId={{7A3F2C41-9B6E-4D58-A1F7-5C2E84D90B13}
AppName={#APP_NAME}
AppVersion={#APP_VERSION}
AppPublisher=IstiN
AppPublisherURL=https://fa1.dev
AppSupportURL=https://github.com/IstiN/flutter_agent_harness
DefaultDirName={autopf}\{#APP_NAME}
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputBaseFilename=fa-setup-windows-x64
OutputDir=.
Compression=lzma2/max
SolidCompression=yes
LZMAUseSeparateProcess=yes
WizardStyle=modern
UninstallDisplayName={#APP_NAME}
UninstallDisplayIcon={app}\{#APP_EXE}
SetupIconFile=..\..\flutter_app\windows\runner\resources\app_icon.ico
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
Name: "russian"; MessagesFile: "compiler:Languages\Russian.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; \
  GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#BUILD_DIR}\*"; DestDir: "{app}"; Flags: recursesubdirs createallsubdirs ignoreversion

[Icons]
Name: "{autoprograms}\{#APP_NAME}"; Filename: "{app}\{#APP_EXE}"
Name: "{autodesktop}\{#APP_NAME}"; Filename: "{app}\{#APP_EXE}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#APP_EXE}"; Description: "{cm:LaunchProgram,{#APP_NAME}}"; Flags: nowait postinstall skipifsilent
