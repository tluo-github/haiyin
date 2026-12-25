; 海印 Windows 安装包（Inno Setup 6）。由 build.ps1 调用：
;   ISCC /DAppVersion=1.6.0 /DSourceDir=<publish 目录> /DOutputDir=<输出目录> haiyin.iss
; 按用户安装到 %LOCALAPPDATA%\Programs\Haiyin，不要管理员；卸载不动 %USERPROFILE%\.haiyin\ 里的数据。

#ifndef AppVersion
  #define AppVersion "1.6.0"
#endif
#ifndef SourceDir
  #error 需要 /DSourceDir=<dotnet publish 输出目录>
#endif
#ifndef OutputDir
  #define OutputDir "output"
#endif

[Setup]
AppId={{D9320017-E33F-4BBB-B78D-C351630D38A3}
AppName=海印
AppVersion={#AppVersion}
AppVerName=海印 {#AppVersion}
AppPublisher=海印
DefaultDirName={localappdata}\Programs\Haiyin
DefaultGroupName=海印
DisableProgramGroupPage=yes
DisableDirPage=auto
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#OutputDir}
; 发布到 GitHub Release 的附件名只能用 ASCII（中文会被改成点），检查更新按 *-win-x64-setup.exe 找包
OutputBaseFilename=haiyin-{#AppVersion}-win-x64-setup
SetupIconFile=..\src\Haiyin.App\Assets\haiyin.ico
UninstallDisplayIcon={app}\Haiyin.exe
UninstallDisplayName=海印
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
; 覆盖安装时先关掉正在运行的海印
CloseApplications=force
; 这个防护会传给装完拉起的海印和它启动的 CLI，让技能、副账号用的目录联接全部读不了；本安装包不提权，用不上它
RedirectionGuard=no
RestartApplications=no
MinVersion=10.0.17763

[Languages]
Name: "chs"; MessagesFile: "ChineseSimplified.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[InstallDelete]
; 覆盖安装前清掉旧版本的程序文件，避免残留过期 dll
Type: filesandordirs; Name: "{app}\*"

[Icons]
Name: "{autoprograms}\海印"; Filename: "{app}\Haiyin.exe"
Name: "{autodesktop}\海印"; Filename: "{app}\Haiyin.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\Haiyin.exe"; Description: "{cm:LaunchProgram,海印}"; Flags: nowait postinstall skipifsilent
; 应用内「检查更新」用 /SILENT 覆盖安装：装完自动重新打开海印
Filename: "{app}\Haiyin.exe"; Flags: nowait skipifnotsilent
