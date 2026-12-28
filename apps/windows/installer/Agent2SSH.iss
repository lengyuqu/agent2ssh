; ISCC arguments and release identity are supplied by package-installer.ps1.
#define Product "Agent2SSH Native"
#define IconFile "..\..\..\src-tauri\icons\icon.ico"

[Setup]
AppId=Agent2SSH.Native.Windows
AppName={#Product}
AppVersion={#AppVersion}
AppPublisher=Agent2SSH
AppPublisherURL=https://github.com/lengyuqu/agent2ssh
VersionInfoVersion={#AppVersion}.0
VersionInfoProductVersion={#AppVersion}.0
VersionInfoDescription={#Product} Setup
SetupIconFile={#IconFile}
DefaultDirName={localappdata}\Programs\{#Product}
DisableProgramGroupPage=yes
DisableDirPage=auto
UninstallDisplayIcon={app}\Agent2SSH.ico
PrivilegesRequired=lowest
MinVersion=10.0.22000
ArchitecturesAllowed=x64os
ArchitecturesInstallIn64BitMode=x64os
#if Ver >= EncodeVer(7, 0, 0)
SetupArchitecture=x64
#endif
WizardStyle=modern
Compression=lzma2/normal
SolidCompression=yes
CloseApplications=no
RestartApplications=no
OutputBaseFilename=Agent2SSH-Native-{#AppVersion}-win-x64-Setup

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
#if FileExists(CompilerPath + "Languages\ChineseSimplified.isl")
Name: "chinesesimplified"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"
#endif

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#PackageDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#IconFile}"; DestDir: "{app}"; DestName: "Agent2SSH.ico"; Flags: ignoreversion

[Icons]
Name: "{userprograms}\{#Product}"; Filename: "{app}\Agent2SSHNative.exe"; WorkingDir: "{app}"; IconFilename: "{app}\Agent2SSH.ico"
Name: "{userdesktop}\{#Product}"; Filename: "{app}\Agent2SSHNative.exe"; WorkingDir: "{app}"; IconFilename: "{app}\Agent2SSH.ico"; Tasks: desktopicon

[Run]
Filename: "{app}\Agent2SSHNative.exe"; Description: "{cm:LaunchProgram,{#Product}}"; WorkingDir: "{app}"; Flags: nowait postinstall skipifsilent
