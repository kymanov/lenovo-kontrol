# Python bulucu ve kurucu (kur-sunucu.ps1 ve BASLAT.bat kullanır).
#   python-kur.ps1 -Bul : çalışan bir Python 3.7+ yolunu yazar (yoksa hiçbir şey yazmaz)
#   python-kur.ps1 -Kur : Program Files altında Python yoksa python.org'dan indirip "tüm kullanıcılar için" kurar
# Sunucu Python 3.7 ve sonrası her sürümle çalışır, ek paket gerekmez.
# Windows 11'deki "python" kısayolu (Microsoft Store'a yönlendiren sahte python.exe) Python sayılmaz.
param([switch]$Bul, [switch]$Kur)

$script:MinPython = [version]'3.7'

function Get-PythonVersion([string]$exe) {
    $ErrorActionPreference = 'Continue'
    try {
        $v = & $exe -I -c "import sys; print('%d.%d.%d' % sys.version_info[:3])" 2>$null | Select-Object -First 1
        if ($LASTEXITCODE -eq 0 -and "$v" -match '^\d+\.\d+\.\d+$') { return [version]"$v" }
    } catch { }
    return $null
}

# -AnyLocation yoksa kullanıcının değiştirebildiği kaynaklara (HKCU, PATH, py başlatıcısı) hiç bakılmaz:
# yönetici olarak çalışırken oradaki bir program çalıştırılmamalı.
function Get-PythonCandidates([switch]$AnyLocation) {
    $ErrorActionPreference = 'Continue'
    $list = New-Object System.Collections.Generic.List[string]
    # Resmi kurulumların kaydı (PEP 514)
    $roots = @('HKLM:\SOFTWARE\Python\PythonCore', 'HKLM:\SOFTWARE\WOW6432Node\Python\PythonCore')
    if ($AnyLocation) { $roots += 'HKCU:\SOFTWARE\Python\PythonCore' }
    foreach ($root in $roots) {
        foreach ($k in @(Get-ChildItem -Path $root -ErrorAction SilentlyContinue)) {
            $ip = Get-ItemProperty -Path (Join-Path $k.PSPath 'InstallPath') -ErrorAction SilentlyContinue
            if (-not $ip) { continue }
            if ($ip.ExecutablePath) { $list.Add([string]$ip.ExecutablePath) }
            if ($ip.'(default)') { $list.Add((Join-Path ([string]$ip.'(default)') 'python.exe')) }
        }
    }
    # Bilinen kurulum klasörleri
    $dirs = @($env:ProgramFiles, $env:ProgramW6432, ${env:ProgramFiles(x86)})
    if ($AnyLocation) { $dirs += Join-Path $env:LOCALAPPDATA 'Programs\Python' }
    $dirs = @($dirs | Where-Object { $_ })
    foreach ($d in $dirs) {
        foreach ($sub in @(Get-ChildItem -Path $d -Directory -Filter 'Python*' -ErrorAction SilentlyContinue)) {
            $list.Add((Join-Path $sub.FullName 'python.exe'))
        }
    }
    # py başlatıcısının bildiği sürümler ve PATH
    if ($AnyLocation -and (Get-Command py -ErrorAction SilentlyContinue)) {
        try {
            foreach ($line in @(& py -0p 2>$null)) {
                if ("$line" -match '([A-Za-z]:\\.*?python[w]?\.exe)\s*$') { $list.Add($Matches[1]) }
            }
        } catch { }
    }
    if ($AnyLocation) {
        foreach ($c in @(Get-Command python, python3 -CommandType Application -All -ErrorAction SilentlyContinue)) { $list.Add([string]$c.Path) }
    }

    $seen = @{}
    foreach ($p in $list) {
        if (-not $p) { continue }
        try { $full = [IO.Path]::GetFullPath($p) } catch { continue }
        if ($seen.ContainsKey($full.ToLowerInvariant())) { continue }
        $seen[$full.ToLowerInvariant()] = $true
        if (Test-Path -LiteralPath $full -PathType Leaf) { $full }
    }
}

# Yalnızca yöneticilerin yazabildiği Program Files altında mı?
function Test-ProtectedPath([string]$p) {
    foreach ($r in @($env:ProgramFiles, $env:ProgramW6432, ${env:ProgramFiles(x86)}) | Where-Object { $_ }) {
        if ($p.StartsWith($r.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

# En yeni uygun Python'u döndürür. -AnyLocation yoksa yalnızca Program Files altındakiler kabul edilir:
# sunucu servis hesabıyla çalıştığı için kullanıcı klasöründeki bir Python yetki yükseltmeye kapı açar.
function Find-Python([switch]$AnyLocation) {
    $best = $null; $bestV = $null
    foreach ($c in @(Get-PythonCandidates -AnyLocation:$AnyLocation)) {
        if ($c -match '\\WindowsApps\\' -and -not $AnyLocation) { continue }
        if (-not $AnyLocation -and -not (Test-ProtectedPath $c)) { continue }
        $v = Get-PythonVersion $c
        if ($v -and $v -ge $script:MinPython -and (-not $bestV -or $v -gt $bestV)) { $best = $c; $bestV = $v }
    }
    return $best
}

# python.org'daki en yeni kararlı Windows kurulum dosyasının adresi
function Get-PythonInstallerUrl {
    $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    $suffix = switch ($arch) { 'ARM64' { '-arm64' } 'AMD64' { '-amd64' } default { '' } }
    $versions = @()
    try {
        $html = (Invoke-WebRequest -UseBasicParsing -Uri 'https://www.python.org/ftp/python/' -TimeoutSec 60).Content
        $versions = @([regex]::Matches($html, 'href="(3\.\d+\.\d+)/"') | ForEach-Object { [version]$_.Groups[1].Value } |
            Sort-Object -Descending -Unique)
    } catch { }
    if (-not $versions.Count) { $versions = @([version]'3.13.5', [version]'3.12.10') }
    # En yeni klasörde henüz yalnızca deneme sürümü olabilir: kurulum dosyası gerçekten olan ilk sürümü al
    foreach ($v in ($versions | Select-Object -First 25)) {
        $url = "https://www.python.org/ftp/python/$v/python-$v$suffix.exe"
        try {
            $r = Invoke-WebRequest -UseBasicParsing -Uri $url -Method Head -TimeoutSec 30
            if ($r.StatusCode -eq 200) { return $url }
        } catch { }
    }
    return $null
}

function Install-Python {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'   # Windows PowerShell'de ilerleme çubuğu indirmeyi çok yavaşlatır
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Write-Host 'Python, python.org''dan indiriliyor...' -ForegroundColor Yellow
    $url = Get-PythonInstallerUrl
    if (-not $url) { Write-Host 'python.org''a ulaşılamadı; internet bağlantısını kontrol edin.' -ForegroundColor Red; return $false }
    # Yalnızca SYSTEM ve yöneticilerin erişebildiği klasöre indir: imza denetimi ile çalıştırma arasında dosya değiştirilemesin
    $dir = Join-Path $env:ProgramFiles ('lk-python-' + [guid]::NewGuid().ToString('N'))
    $file = Join-Path $dir ([IO.Path]::GetFileName($url))
    try {
        $acl = New-Object Security.AccessControl.DirectorySecurity
        $acl.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
        [void][IO.Directory]::CreateDirectory($dir, $acl)
        Write-Host "  $url"
        Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $file -TimeoutSec 900
        # Yalnızca Python Software Foundation imzalı dosyayı çalıştır
        $sig = Get-AuthenticodeSignature -FilePath $file
        $subject = if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject } else { '' }
        if ($sig.Status -ne 'Valid' -or $subject -notmatch '(^|,\s*)O="?Python Software Foundation"?(,|$)') {
            Write-Host "İndirilen dosyanın imzası doğrulanamadı ($($sig.Status)); kurulmadı." -ForegroundColor Red
            return $false
        }
        Write-Host 'Python kuruluyor (tüm kullanıcılar için, 1-3 dakika sürer)...' -ForegroundColor Yellow
        $p = Start-Process -FilePath $file -Wait -PassThru -ArgumentList '/quiet', 'InstallAllUsers=1', 'PrependPath=1',
            'Include_test=0', 'Include_launcher=1', 'InstallLauncherAllUsers=1'
        if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) {
            Write-Host "Python kurulumu başarısız oldu (çıkış kodu $($p.ExitCode))." -ForegroundColor Red
            return $false
        }
        Write-Host 'Python kuruldu.' -ForegroundColor Green
        return $true
    } catch {
        Write-Host "Python indirilemedi ya da kurulamadı: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    } finally {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Sunucu için: Program Files altındaki Python, yoksa indirip kurar. Bulamazsa $null.
function Get-SafePython {
    $p = Find-Python
    if ($p) { return $p }
    Write-Host 'Program Files altında Python 3.7+ bulunamadı.' -ForegroundColor Yellow
    if (Install-Python) { return (Find-Python) }
    return $null
}

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Dosya doğrudan çalıştırıldıysa (". python-kur.ps1" ile içeri alınmadıysa)
if ($MyInvocation.InvocationName -ne '.') {
    if ($Bul) {
        $p = Find-Python -AnyLocation
        if ($p) { $p }
        exit 0
    }
    if ($Kur) {
        if (Find-Python) { exit 0 }
        if (-not (Test-Admin)) {
            Write-Host 'Python kurmak için yönetici izni isteniyor...'
            try {
                $pr = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass',
                    '-File', "`"$PSCommandPath`"", '-Kur'
                exit $pr.ExitCode
            } catch {
                Write-Host 'Yönetici izni verilmedi.' -ForegroundColor Red
                exit 1
            }
        }
        if ((Install-Python) -and (Find-Python)) { exit 0 }
        Read-Host 'Kapatmak için Enter''a basın'
        exit 1
    }
}
