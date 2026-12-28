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
CloseApplications=yes
CloseApplicationsFilter=*.exe,*.dll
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

[Code]
function NormalizeDirPrefix(const Dir: string): string;
begin
  Result := UpperCase(AddBackslash(RemoveBackslashUnlessRoot(Trim(Dir))));
end;

function GetDaemonConfigDir(): string;
var
  EnvDir: string;
begin
  EnvDir := Trim(GetEnv('AGENT2SSH_CONFIG_DIR'));
  if EnvDir <> '' then
    Result := EnvDir
  else
    Result := AddBackslash(GetEnv('USERPROFILE')) + '.agent2ssh';
end;

function QueryAndTerminateInDir(const Prefix: string; TerminateNow: Boolean;
  out MatchedCount: Integer; out DaemonPidsCsv, Summary: string): Boolean;
var
  Locator, Service, Processes, Proc: Variant;
  I, Pid: Integer;
  Name, ExePath, Entry: string;
begin
  Result := False;
  MatchedCount := 0;
  DaemonPidsCsv := '';
  Summary := '';
  try
    Locator := CreateOleObject('WbemScripting.SWbemLocator');
    Service := Locator.ConnectServer('.', 'root\cimv2');
    Processes := Service.ExecQuery(
      'SELECT ProcessId, Name, ExecutablePath FROM Win32_Process WHERE ' +
      'Name = ''Agent2SSHNative.exe'' OR Name = ''agent2ssh-daemon.exe'' OR ' +
      'Name = ''agent2ssh-mcp.exe'' OR Name = ''agent2ssh.exe''');
    for I := 0 to Processes.Count - 1 do
    begin
      Proc := Processes.ItemIndex(I);
      if VarIsNull(Proc.ExecutablePath) or VarIsEmpty(Proc.ExecutablePath) then
        Continue;
      ExePath := UpperCase(String(Proc.ExecutablePath));
      if Copy(ExePath, 1, Length(Prefix)) <> Prefix then
        Continue;
      Pid := Proc.ProcessId;
      Name := String(Proc.Name);
      MatchedCount := MatchedCount + 1;
      if UpperCase(Name) = 'AGENT2SSH-DAEMON.EXE' then
      begin
        if DaemonPidsCsv = '' then
          DaemonPidsCsv := ',' + IntToStr(Pid) + ','
        else
          DaemonPidsCsv := DaemonPidsCsv + IntToStr(Pid) + ',';
      end;
      Entry := Name + ' (' + IntToStr(Pid) + ')';
      if Summary = '' then
        Summary := Entry
      else
        Summary := Summary + ', ' + Entry;
      if TerminateNow then
      begin
        try
          Proc.Terminate();
        except
          // Process may have exited between enumeration and termination.
        end;
      end;
    end;
    Result := True;
  except
    Result := False;
  end;
end;

procedure TryGracefulDaemonStop(const TargetDir, DaemonPidsCsv: string);
var
  CliPath, PidFile, PidStr: string;
  RawPid: AnsiString;
  ResultCode: Integer;
begin
  CliPath := AddBackslash(TargetDir) + 'tools\agent2ssh.exe';
  if (DaemonPidsCsv = '') or (not FileExists(CliPath)) then
    Exit;
  PidFile := AddBackslash(GetDaemonConfigDir()) + 'daemon.pid';
  if not FileExists(PidFile) then
    Exit;
  RawPid := '';
  if not LoadStringFromFile(PidFile, RawPid) then
    Exit;
  PidStr := Trim(String(RawPid));
  if (PidStr = '') or (Pos(',' + PidStr + ',', DaemonPidsCsv) = 0) then
    Exit;
  Exec(CliPath, 'daemon stop', TargetDir, SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

procedure FallbackPowerShellStop(const Prefix: string);
var
  Escaped, Cmd: string;
  ResultCode: Integer;
begin
  Escaped := Prefix;
  StringChangeEx(Escaped, '''', '''''', True);
  Cmd := '-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "' +
    '$p = ''' + Escaped + '''; ' +
    'Get-Process -Name ''Agent2SSHNative'',''agent2ssh-daemon'',''agent2ssh-mcp'',''agent2ssh'' ' +
    '-ErrorAction SilentlyContinue | ' +
    'Where-Object { $_.Path -and $_.Path.StartsWith($p, [StringComparison]::OrdinalIgnoreCase) } | ' +
    'Stop-Process -Force -ErrorAction SilentlyContinue"';
  Exec('powershell.exe', Cmd, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

function StopAppProcesses(const TargetDir: string; out BlockingSummary: string): Boolean;
var
  Prefix, DaemonPidsCsv: string;
  MatchedCount, Poll, Attempt: Integer;
  HadMatches: Boolean;
begin
  Result := True;
  BlockingSummary := '';
  if (Trim(TargetDir) = '') or (not DirExists(TargetDir)) then
    Exit;
  Prefix := NormalizeDirPrefix(TargetDir);
  if not QueryAndTerminateInDir(Prefix, False, MatchedCount, DaemonPidsCsv, BlockingSummary) then
  begin
    FallbackPowerShellStop(Prefix);
    Sleep(400);
    BlockingSummary := '';
    Exit;
  end;
  if MatchedCount = 0 then
    Exit;

  HadMatches := True;
  if DaemonPidsCsv <> '' then
  begin
    TryGracefulDaemonStop(TargetDir, DaemonPidsCsv);
    for Poll := 1 to 10 do
    begin
      if not QueryAndTerminateInDir(Prefix, False, MatchedCount, DaemonPidsCsv, BlockingSummary) then
      begin
        FallbackPowerShellStop(Prefix);
        Sleep(400);
        BlockingSummary := '';
        Exit;
      end;
      if (MatchedCount = 0) or (DaemonPidsCsv = '') then
        Break;
      Sleep(150);
    end;
  end;

  for Attempt := 1 to 34 do
  begin
    if not QueryAndTerminateInDir(Prefix, True, MatchedCount, DaemonPidsCsv, BlockingSummary) then
    begin
      FallbackPowerShellStop(Prefix);
      Sleep(400);
      BlockingSummary := '';
      Exit;
    end;
    if MatchedCount = 0 then
      Break;
    Sleep(150);
  end;

  if MatchedCount = 0 then
  begin
    if HadMatches then
      Sleep(300);
    BlockingSummary := '';
    Result := True;
  end
  else
  begin
    Result := False;
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Blocking: string;
begin
  Result := '';
  if not StopAppProcesses(ExpandConstant('{app}'), Blocking) then
  begin
    if ActiveLanguage = 'chinesesimplified' then
      Result := '无法自动结束安装目录中仍在运行的进程：' + Blocking + #13#10 + '请手动关闭后重试安装。'
    else
      Result := 'Could not stop processes still running from the installation directory: ' + Blocking + #13#10 + 'Please close them manually and retry.';
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Blocking: string;
begin
  if CurUninstallStep = usUninstall then
    StopAppProcesses(ExpandConstant('{app}'), Blocking);
end;
