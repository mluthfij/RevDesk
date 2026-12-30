#ifndef MyAppVersion
  #error MyAppVersion must be supplied
#endif
#ifndef PublishDir
  #error PublishDir must be supplied
#endif

[Setup]
AppId={{2FCE4D10-655A-4D4D-9025-5E896A38848C}
AppName=RevDesk Windows Host
AppVersion={#MyAppVersion}
AppPublisher=RevDesk
DefaultDirName={localappdata}\Programs\RevDesk
DefaultGroupName=RevDesk
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.19044
OutputBaseFilename=RevDesk-Windows-x64-Setup-{#MyAppVersion}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
UninstallDisplayIcon={app}\tabmon-host.exe

[Files]
Source: "{#PublishDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\RevDesk\RevDesk Host"; Filename: "{app}\tabmon-host.exe"; WorkingDir: "{app}"; Comment: "Start the RevDesk Windows host in a terminal"
Name: "{autoprograms}\RevDesk\Uninstall RevDesk"; Filename: "{uninstallexe}"

[Run]
Filename: "{app}\tabmon-host.exe"; Description: "Start RevDesk Host (opens a terminal)"; Flags: postinstall nowait skipifsilent
