; Zephyr Windows installer — x64 (x86_64).
; Built by GitHub Actions from the staged portable payload
; (Zephyr.exe, DLLs, .dxil shaders, Fonts, Plot Styles, Patterns,
; lisp, Tools/mcp-bridge.py). See packaging/windows/README.md.
;
; Local build:
;   ISCC "/DMyAppVersion=1.0.0" "/DMySrcDir=C:\dev\pkg-x64" packaging\windows\zephyr-x64.iss

#ifndef MyAppVersion
  #define MyAppVersion "1.0.0"
#endif
#ifndef MySrcDir
  #define MySrcDir "pkg-x64"
#endif
#ifndef MyIconFile
  #define MyIconFile "..\icons\zephyr.ico"
#endif

[Setup]
AppName=Zephyr
AppVersion={#MyAppVersion}
AppVerName=Zephyr {#MyAppVersion} (x64)
AppPublisher=Zephyr
AppPublisherURL=https://joseph-montanez.github.io/zephyr/#download
AppId={{598E20D1-3D26-4435-9012-DF1C69A3D68C}
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
DefaultDirName={autopf}\Zephyr
DisableProgramGroupPage=yes
OutputDir=output
OutputBaseFilename=Zephyr-Setup-Windows-x64
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
PrivilegesRequired=admin
UninstallDisplayName=Zephyr
UninstallDisplayIcon={app}\Zephyr.exe
SetupIconFile={#MyIconFile}
VersionInfoVersion={#MyAppVersion}

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#MySrcDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Zephyr"; Filename: "{app}\Zephyr.exe"
Name: "{autodesktop}\Zephyr"; Filename: "{app}\Zephyr.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\Zephyr.exe"; Description: "{cm:LaunchProgram,Zephyr}"; Flags: nowait postinstall skipifsilent
