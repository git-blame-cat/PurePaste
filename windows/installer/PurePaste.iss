; PurePaste Windows 全局安装脚本（Inno Setup 6）
; - 默认全局安装到 C:\Program Files\PurePaste，不内置 .NET 10 运行时（安装包仅 ~5-8 MB）
; - 安装前自动检测 .NET 10 Desktop Runtime (x64)，缺失则内置进度条直连微软官方下载并安装
; - 写入 .installed 标记文件供应用内自动更新精准识别「安装版」通道

#ifndef MyAppVersion
  #define MyAppVersion "3.0.25"
#endif
#ifndef SourceDir
  #define SourceDir "..\..\artifacts\windows\publish-installer"
#endif
#ifndef OutputDir
  #define OutputDir "..\..\artifacts\windows\release"
#endif
#ifndef OutputBaseFilename
  #define OutputBaseFilename "PurePaste-" + MyAppVersion + "-win-x64-setup"
#endif
#ifndef AppIcon
  #define AppIcon "..\Resources\PurePaste.ico"
#endif

[Setup]
AppId={{7B6E3A6A-9D5E-4A9F-B2B6-6A4B3C7F8E12}
AppName=PurePaste
AppVersion={#MyAppVersion}
AppVerName=PurePaste {#MyAppVersion}
AppPublisher=PurePaste
AppPublisherURL=https://github.com/git-blame-cat/PurePaste
AppSupportURL=https://github.com/git-blame-cat/PurePaste/issues
DefaultDirName={autopf}\PurePaste
DefaultGroupName=PurePaste
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#OutputDir}
OutputBaseFilename={#OutputBaseFilename}
SetupIconFile={#AppIcon}
UninstallDisplayIcon={app}\PurePaste.exe
UninstallDisplayName=PurePaste
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
DisableProgramGroupPage=yes
CloseApplications=yes
CloseApplicationsFilter=PurePaste.exe
RestartApplications=no
VersionInfoVersion={#MyAppVersion}.0

[Languages]
Name: "default"; MessagesFile: "compiler:Default.isl"

[Messages]
SetupWindowTitle=安装 %1
WelcomeLabel1=欢迎使用 [name] 安装向导
WelcomeLabel2=本程序将在你的电脑上全局安装 [name/ver]（纯原生剪贴板与端到端同步工具）。%n%n如本机尚未安装 .NET 10 Desktop Runtime (x64)，安装程序将自动从微软官方下载并安装所需运行环境。
ButtonNext=下一步(&N) >
ButtonBack=< 上一步(&B)
ButtonCancel=取消
ButtonInstall=安装(&I)
ButtonFinish=完成(&F)
WizardSelectDir=选择安装位置
SelectDirDesc=你要将 [name] 安装到哪个文件夹？
SelectDirLabel3=安装程序将把 [name] 安装到以下文件夹。
SelectDirBrowseLabel=点击「下一步」继续；如需更改目录，请点击「浏览」。
ButtonBrowse=浏览(&R)...
WizardSelectTasks=选择附加任务
SelectTasksDesc=希望执行哪些附加任务？
SelectTasksLabel2=请选择在安装 [name] 时要执行的附加任务，然后点击「下一步」。
WizardReady=准备安装
ReadyLabel1=安装程序现已准备好在你的电脑上安装 [name]。
ReadyLabel2a=点击「安装」继续安装；如需修改任何设置，请点击「上一步」。
WizardInstalling=正在安装
InstallingLabel=正在安装 [name]，请稍候…
FinishedHeadingLabel=[name] 安装完成
FinishedLabelNoIcons=安装程序已完成 [name] 的安装。
FinishedLabel=安装程序已完成 [name] 的安装。你可以通过桌面或开始菜单快捷方式启动应用。
ClickFinish=点击「完成」退出安装向导。

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "附加快捷方式："

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Excludes: "*.pdb"; Flags: ignoreversion recursesubdirs createallsubdirs

[UninstallDelete]
Type: files; Name: "{app}\.installed"

[Icons]
Name: "{group}\PurePaste"; Filename: "{app}\PurePaste.exe"
Name: "{group}\卸载 PurePaste"; Filename: "{uninstallexe}"
Name: "{autodesktop}\PurePaste"; Filename: "{app}\PurePaste.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\PurePaste.exe"; Description: "立即启动 PurePaste"; Flags: nowait postinstall skipifsilent runasoriginaluser
Filename: "{app}\PurePaste.exe"; Flags: nowait skipifnotsilent runasoriginaluser

[Code]
const
  DotNetDesktopDownloadUrl = 'https://aka.ms/dotnet/10.0/windowsdesktop-runtime-win-x64.exe';
  DotNetDesktopInstallerName = 'windowsdesktop-runtime-10-win-x64.exe';

var
  DownloadPage: TDownloadWizardPage;

function HasDotNet10InRegKey(RootKey: Integer; const SubKey: string): Boolean;
var
  Names: TArrayOfString;
  I: Integer;
begin
  Result := False;
  if RegGetValueNames(RootKey, SubKey, Names) then
  begin
    for I := 0 to GetArrayLength(Names) - 1 do
    begin
      if Pos('10.', Names[I]) = 1 then
      begin
        Result := True;
        Exit;
      end;
    end;
  end;
end;

function HasDotNet10InSharedDir(): Boolean;
var
  FindRec: TFindRec;
  BaseDir: string;
begin
  Result := False;
  BaseDir := ExpandConstant('{commonpf64}\dotnet\shared\Microsoft.WindowsDesktop.App\10.*');
  if FindFirst(BaseDir, FindRec) then
  begin
    try
      repeat
        if (FindRec.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0 then
        begin
          Result := True;
          Exit;
        end;
      until not FindNext(FindRec);
    finally
      FindClose(FindRec);
    end;
  end;
end;

function IsDotNet10DesktopInstalled(): Boolean;
begin
  Result :=
    HasDotNet10InRegKey(HKLM32, 'SOFTWARE\dotnet\Setup\InstalledVersions\x64\sharedfx\Microsoft.WindowsDesktop.App') or
    HasDotNet10InRegKey(HKLM64, 'SOFTWARE\dotnet\Setup\InstalledVersions\x64\sharedfx\Microsoft.WindowsDesktop.App') or
    HasDotNet10InSharedDir();
end;

procedure InitializeWizard();
begin
  DownloadPage := CreateDownloadPage(
    '正在下载 .NET 10 运行环境',
    '本机尚未检测到 .NET 10 Desktop Runtime (x64)，正在从微软官方服务器下载安装程序…',
    nil
  );
end;

function UpdateReadyMemo(Space, NewLine, MemoUserInfoInfo, MemoDirInfo, MemoTypeInfo,
  MemoComponentsInfo, MemoGroupInfo, MemoTasksInfo: string): string;
begin
  Result := '';
  if MemoDirInfo <> '' then
    Result := Result + MemoDirInfo + NewLine + NewLine;
  if MemoTasksInfo <> '' then
    Result := Result + MemoTasksInfo + NewLine + NewLine;
  if not IsDotNet10DesktopInstalled() then
    Result := Result + '运行环境依赖：' + NewLine +
      Space + '未检测到 .NET 10 Desktop Runtime (x64)，点击「安装」后将自动从微软官方下载并安装。' + NewLine;
end;

function NextButtonClick(CurPageID: Integer): Boolean;
var
  InstallerPath: string;
  ResultCode: Integer;
begin
  Result := True;
  if (CurPageID = wpReady) and (not IsDotNet10DesktopInstalled()) then
  begin
    DownloadPage.Clear;
    DownloadPage.Add(DotNetDesktopDownloadUrl, DotNetDesktopInstallerName, '');
    DownloadPage.Show;
    try
      try
        DownloadPage.Download;
      except
        if DownloadPage.AbortedByUser then
        begin
          Log('用户取消了 .NET 10 运行环境下载。');
        end
        else
        begin
          MsgBox(
            '自动下载 .NET 10 Desktop Runtime (x64) 失败：' + #13#10 +
            GetExceptionMessage + #13#10#13#10 +
            '请检查网络连接后重试，或手动访问微软官网下载安装：' + #13#10 +
            'https://dotnet.microsoft.com/download/dotnet/10.0',
            mbError, MB_OK
          );
        end;
        Result := False;
        Exit;
      end;
    finally
      DownloadPage.Hide;
    end;

    InstallerPath := ExpandConstant('{tmp}\' + DotNetDesktopInstallerName);
    if not Exec(InstallerPath, '/install /passive /norestart', '', SW_SHOWNORMAL, ewWaitUntilTerminated, ResultCode) then
    begin
      MsgBox('无法启动 .NET 10 Desktop Runtime 安装程序（错误码：' + IntToStr(ResultCode) + '）。', mbError, MB_OK);
      Result := False;
      Exit;
    end;

    if (ResultCode <> 0) and (ResultCode <> 3010) and (not IsDotNet10DesktopInstalled()) then
    begin
      MsgBox(
        '.NET 10 Desktop Runtime 未完成安装（返回码：' + IntToStr(ResultCode) + '）。' + #13#10 +
        '请完成后重试，或改用便携独立单文件版 PurePaste。',
        mbError, MB_OK
      );
      Result := False;
      Exit;
    end;
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): string;
var
  ResultCode: Integer;
begin
  // 覆盖升级前确保托盘驻留进程已退出，避免主程序文件被占用
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM PurePaste.exe', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Sleep(300);
  Result := '';
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
  begin
    // 写入安装版标记，供应用内自动更新精准匹配轻量 setup.exe 通道
    SaveStringToFile(ExpandConstant('{app}\.installed'), '{#MyAppVersion}', False);
  end;
end;
