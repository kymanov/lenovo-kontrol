' Lenovo Kontrol: kullanici oturumu izleyicisini pencere gostermeden baslatir.
Set sh = CreateObject("WScript.Shell")
dir = CreateObject("Scripting.FileSystemObject").GetParentFolderName(WScript.ScriptFullName)
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & dir & "\run.ps1"" -Mode Tracker", 0, False
