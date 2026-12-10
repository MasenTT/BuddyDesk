#ifndef Payload
#error Payload must point to unpacked portable directory
#endif
[Setup]
AppId=BuddyDesk.Windows
AppName=BuddyDesk
AppVersion=0.6.24
VersionInfoVersion=0.6.24.0
VersionInfoProductVersion=0.6.24
DefaultDirName={localappdata}\Programs\BuddyDesk
DefaultGroupName=BuddyDesk
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputBaseFilename=BuddyDesk-Windows-0.6.24-x64-Setup
Compression=lzma2/fast
SolidCompression=yes
SetupIconFile=assets\tray.ico
UninstallDisplayIcon={app}\BuddyDesk.exe
[Files]
Source: "{#Payload}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
[Icons]
Name: "{userprograms}\BuddyDesk"; Filename: "{app}\BuddyDesk.exe"; WorkingDir: "{app}"; IconFilename: "{app}\resources\app\assets\tray.ico"
