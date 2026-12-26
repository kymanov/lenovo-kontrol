# ThinkPad Test Aracı — TEST.bat ile yönetici olarak çalıştırın.
# Soru sormadan (yalnız otomatik testler): thinkpad-test.ps1 -Otomatik [-YukSuresi 2] [-Etiket "stok 12"]
param([switch]$Otomatik, [int]$YukSuresi = -1, [string]$Etiket = '')

$ErrorActionPreference = 'Continue'
$Here = $PSScriptRoot
$Inv = [Globalization.CultureInfo]::InvariantCulture
$TR = [Globalization.CultureInfo]::GetCultureInfo('tr-TR')
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$Results = New-Object System.Collections.ArrayList
$G = @{}

function Step([string]$m) { Write-Host ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $m) -ForegroundColor Cyan }
function Add-Result([string]$Grup, [string]$Ad, [string]$Durum, [string]$Detay) {
    [void]$Results.Add([pscustomobject]@{ Grup = $Grup; Ad = $Ad; Durum = $Durum; Detay = $Detay })
    $c = @{ OK = 'Green'; WARN = 'Yellow'; FAIL = 'Red'; INFO = 'Gray'; SKIP = 'DarkGray' }[$Durum]
    Write-Host ('   {0,-4} {1}: {2}' -f $Durum, $Ad, $Detay) -ForegroundColor $c
}
function Q([string]$Class, [string]$Ns = 'root\cimv2', [string]$Filter = '') {
    try { if ($Filter) { @(Get-CimInstance -Namespace $Ns -ClassName $Class -Filter $Filter -ErrorAction Stop) } else { @(Get-CimInstance -Namespace $Ns -ClassName $Class -ErrorAction Stop) } } catch { @() }
}
function Section([string]$Name, [scriptblock]$Body) {
    Step $Name
    try { & $Body | Out-Null } catch { Add-Result 'Araç' $Name 'INFO' ('Bölüm hatası: ' + $_.Exception.Message) }
}
function Fmt($v, [int]$d = 0) { if ($null -eq $v -or "$v" -eq '') { '-' } else { ([double]$v).ToString('N' + $d, $TR) } }
function H([string]$s) { [System.Net.WebUtility]::HtmlEncode($s) }

if (-not $IsAdmin) { Write-Host 'UYARI: Yönetici değil; SSD, BIOS ve güvenlik bilgileri eksik kalabilir.' -ForegroundColor Yellow }

$cs = @(Q 'Win32_ComputerSystem') | Select-Object -First 1
$csp = @(Q 'Win32_ComputerSystemProduct') | Select-Object -First 1
$bios = @(Q 'Win32_BIOS') | Select-Object -First 1
$os = @(Q 'Win32_OperatingSystem') | Select-Object -First 1
$Model = if ($cs.Manufacturer -match 'LENOVO' -and $csp.Version) { "$($csp.Version)".Trim() } else { "$($cs.Manufacturer) $($cs.Model)".Trim() }
$Serial = "$($bios.SerialNumber)".Trim()

# Yerel yardımcı bileşen (test pencereleri, NVMe ömrü, RAM ve yük testi)
$Native = $false
try {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing -ErrorAction Stop
    if (-not ('TPTest.Stress' -as [type])) {
        Add-Type -Path (Join-Path $Here 'TPTest.cs') -ReferencedAssemblies System.Windows.Forms, System.Drawing, System.Management -IgnoreWarnings -ErrorAction Stop
    }
    $Native = $true
} catch {
    Write-Host 'UYARI: Yardımcı bileşen derlenemedi; etkileşimli testler, RAM testi ve NVMe ayrıntıları atlanacak.' -ForegroundColor Yellow
    Write-Host $_.Exception.Message -ForegroundColor DarkYellow
}

# Test seçimi
$Sel = @{}
$StressMin = 3
if ($Otomatik -or -not $Native) {
    foreach ($k in 'disk', 'ram', 'stress') { $Sel[$k] = $true }
    $StressMin = 2
} else {
    [System.Windows.Forms.Application]::EnableVisualStyles()
    $lf = [TPTest.LauncherForm]::new($Model, $Serial, [bool]$IsAdmin)
    [void]$lf.ShowDialog()
    if (-not $lf.Started) { Write-Host 'İptal edildi.'; exit 0 }
    foreach ($k in $lf.Selected) { $Sel[$k] = $true }
    $StressMin = $lf.StressMinutes
    if ($lf.DeviceLabel) { $Etiket = $lf.DeviceLabel }
    $lf.Dispose()
}
if ($YukSuresi -ge 0) { $StressMin = $YukSuresi }
if ($StressMin -le 0) { $Sel.Remove('stress') }
$Interactive = $Native -and -not $Otomatik

# Rapor klasörü
$Base = $null
foreach ($b in @((Join-Path $Here 'Raporlar'), (Join-Path ([Environment]::GetFolderPath('Desktop')) 'ThinkPad-Raporlar'))) {
    try { New-Item -ItemType Directory -Force -Path $b -ErrorAction Stop | Out-Null; [IO.File]::WriteAllText((Join-Path $b '.t'), 'x'); Remove-Item (Join-Path $b '.t'); $Base = $b; break } catch {}
}
if (-not $Base) { $Base = $env:TEMP }
$safe = { param($s) (("$s" -replace '[^\w\-]+', '_').Trim('_')) }
$Out = Join-Path $Base ('{0}_{1}_{2}' -f (Get-Date -Format 'yyyy-MM-dd_HHmm'), (& $safe $Model), (& $safe $Serial))
New-Item -ItemType Directory -Force -Path $Out | Out-Null

Section 'Sistem' {
    $cpu = @(Q 'Win32_Processor')
    $mem = @(Q 'Win32_PhysicalMemory')
    $slots = (@(Q 'Win32_PhysicalMemoryArray') | Measure-Object -Property MemoryDevices -Sum).Sum
    $G.RamGB = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
    Add-Result 'Sistem' 'Model' 'INFO' "$Model ($($cs.Model)), seri $Serial, BIOS $($bios.SMBIOSBIOSVersion)"
    Add-Result 'Sistem' 'İşlemci' 'INFO' ("$($cpu[0].Name)".Trim() + ", $(($cpu | Measure-Object NumberOfCores -Sum).Sum) çekirdek")
    Add-Result 'Sistem' 'RAM' 'INFO' "$($G.RamGB) GB, $($mem.Count) modül / $slots yuva"
    Add-Result 'Sistem' 'Windows' 'INFO' "$($os.Caption) build $($os.BuildNumber), kurulum $(([datetime]$os.InstallDate).ToString('dd.MM.yyyy'))"
}

Section 'Güvenlik ve sahiplik' {
    $pw = @(Q 'Lenovo_BiosPasswordSettings' 'root\wmi') | Select-Object -First 1
    if ($pw) {
        $st = [int]$pw.PasswordState; $l = @()
        if ($st -band 1) { $l += 'açılış' }; if ($st -band 2) { $l += 'yönetici (supervisor)' }; if ($st -band 4) { $l += 'disk' }
        if ($st -band 2) { Add-Result 'Güvenlik' 'BIOS şifresi' 'FAIL' ("Şifre var: " + ($l -join ', ') + '. Satıcıdan şifreyi kaldırmasını isteyin.') }
        elseif ($st) { Add-Result 'Güvenlik' 'BIOS şifresi' 'WARN' ("Şifre var: " + ($l -join ', ')) }
        else { Add-Result 'Güvenlik' 'BIOS şifresi' 'OK' 'Şifre yok' }
    } else { Add-Result 'Güvenlik' 'BIOS şifresi' 'SKIP' 'Lenovo BIOS arayüzü okunamadı' }
    foreach ($s in @(Q 'Lenovo_BiosSetting' 'root\wmi' | Where-Object { $_.CurrentSetting -match '^(Computrace|Absolute)' })) {
        $v = (("$($s.CurrentSetting)" -split ';')[0] -split ',', 2)[1]
        Add-Result 'Güvenlik' 'Computrace/Absolute' $(if ($v -match '^Enable') { 'WARN' } else { 'OK' }) "$v$(if ($v -match '^Enable') { ' — önceki sahibin takibine kayıtlı olabilir' })"
    }
    $ap = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Provisioning\Diagnostics\Autopilot' -ErrorAction SilentlyContinue
    if ($ap -and $ap.CloudAssignedTenantDomain) { Add-Result 'Güvenlik' 'Autopilot' 'FAIL' "Kuruluşa kayıtlı: $($ap.CloudAssignedTenantDomain) — sıfırlamada şirket girişi ister" }
    else { Add-Result 'Güvenlik' 'Autopilot' 'OK' 'Kayıt bulunamadı (kesin değildir)' }
    $ds = (& dsregcmd.exe /status 2>$null) -join "`n"
    if ($cs.PartOfDomain -or $ds -match 'AzureAdJoined\s*:\s*YES') { Add-Result 'Güvenlik' 'Kurumsal yönetim' 'WARN' 'Etki alanına veya Azure AD''ye bağlı' } else { Add-Result 'Güvenlik' 'Kurumsal yönetim' 'OK' 'Bağlı değil' }
    $tpm = @(Q 'Win32_Tpm' 'root\cimv2\Security\MicrosoftTpm') | Select-Object -First 1
    if ($tpm) { Add-Result 'Güvenlik' 'TPM' 'OK' ("Sürüm " + ("$($tpm.SpecVersion)" -split ',')[0]) } else { Add-Result 'Güvenlik' 'TPM' 'WARN' 'Bulunamadı veya kapalı' }
    $bl = @(Q 'Win32_EncryptableVolume' 'root\cimv2\Security\MicrosoftVolumeEncryption') | Where-Object { $_.DriveLetter -eq $env:SystemDrive } | Select-Object -First 1
    if ($bl) { Add-Result 'Güvenlik' 'BitLocker' 'INFO' $(if ($bl.ProtectionStatus -eq 1) { 'Açık — kurtarma anahtarı gerekebilir' } else { 'Kapalı' }) }
    $lic = @(Q 'SoftwareLicensingProduct' 'root\cimv2' "ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL") | Select-Object -First 1
    if ($lic -and $lic.LicenseStatus -eq 1) { Add-Result 'Güvenlik' 'Windows lisansı' 'OK' 'Etkin' } else { Add-Result 'Güvenlik' 'Windows lisansı' 'WARN' 'Etkin değil' }
}

Section 'Depolama' {
    foreach ($pd in @(Get-PhysicalDisk -ErrorAction SilentlyContinue)) {
        if ("$($pd.BusType)" -match '^(USB|7)$') { continue }
        $rel = $null; try { $rel = $pd | Get-StorageReliabilityCounter -ErrorAction Stop } catch {}
        $st = if ("$($pd.HealthStatus)" -match '^(Healthy|0)$') { 'OK' } else { 'FAIL' }
        $d = @("$($pd.FriendlyName)".Trim(), "$([math]::Round($pd.Size / 1e9)) GB $($pd.BusType) $($pd.MediaType)", "durum $($pd.HealthStatus)")
        $nv = $null
        if ("$($pd.BusType)" -match '^(NVMe|17)$' -and $Native) { try { $nv = [TPTest.Nvme]::ReadHealth([int]$pd.DeviceId) } catch {} }
        $smart = $null
        if (-not $nv -and "$($pd.BusType)" -notmatch '^(NVMe|17)$') {
            $drv = @(Q 'Win32_DiskDrive') | Where-Object { $_.Index -eq [int]$pd.DeviceId } | Select-Object -First 1
            $pnp = "$($drv.PNPDeviceID)".ToUpper()
            if ($pnp) { $smart = @(Q 'MSStorageDriver_FailurePredictData' 'root\wmi') | Where-Object { "$($_.InstanceName)".ToUpper().StartsWith($pnp) } | Select-Object -First 1 }
        }
        if ($nv) {
            $life = [math]::Max(0, 100 - $nv.PercentUsed); $G.SsdLife = $life
            $d += "ömür %$life"
            $d += "$(Fmt $nv.WrittenTB 1) TB yazılmış"
            $d += "$($nv.PowerOnHours) saat çalışmış, $($nv.PowerCycles) açılış, $($nv.UnsafeShutdowns) beklenmeyen kapanma"
            $d += "$($nv.TemperatureC) °C"
            if ($nv.CriticalWarning -ne 0) { $st = 'FAIL'; $d += "SSD kritik uyarı veriyor (kod $($nv.CriticalWarning))" }
            if ($nv.AvailableSpare -lt $nv.SpareThreshold) { $st = 'FAIL'; $d += 'yedek alan eşiğin altında' }
            if ($nv.MediaErrors -gt 0) { if ($st -eq 'OK') { $st = 'WARN' }; $d += "$($nv.MediaErrors) medya hatası" }
            if ($life -le 10) { $st = 'FAIL' } elseif ($life -le 30 -and $st -eq 'OK') { $st = 'WARN' }
            $rel = $null
        } elseif ($smart -and $smart.VendorSpecific.Count -ge 362) {
            # ATA SMART: 30 kayıt x 12 bayt (kimlik, bayrak, güncel, en kötü, 6 bayt ham değer)
            $v = $smart.VendorSpecific; $a = @{}
            for ($i = 2; $i -le 350; $i += 12) {
                if ($v[$i] -eq 0) { continue }
                [double]$raw = 0; for ($b = 5; $b -ge 0; $b--) { $raw = $raw * 256 + [int]$v[$i + 5 + $b] }
                $a[[int]$v[$i]] = @{ Cur = [int]$v[$i + 3]; Raw = $raw }
            }
            if ($a[9]) { $d += "$($a[9].Raw % 4294967296) saat çalışmış" }
            if ($a[12]) { $d += "$($a[12].Raw) açılış" }
            if ($a[241]) { $d += "~$(Fmt ($a[241].Raw * 512 / 1e12) 1) TB yazılmış" }
            foreach ($lid in 231, 169, 233, 177, 202) { if ($a[$lid] -and $a[$lid].Cur -gt 0 -and $a[$lid].Cur -le 100) { $G.SsdLife = $a[$lid].Cur; $d += "ömür ~%$($a[$lid].Cur)"; if ($a[$lid].Cur -le 10) { $st = 'FAIL' } elseif ($a[$lid].Cur -le 30 -and $st -eq 'OK') { $st = 'WARN' }; break } }
            $pend = 0; foreach ($bid in 197, 198) { if ($a[$bid]) { $pend += $a[$bid].Raw } }
            if ($pend -gt 0) { $st = 'FAIL'; $d += "$pend okunamayan/bekleyen sektör" }
            if ($a[5] -and $a[5].Raw -gt 0) { if ($st -eq 'OK') { $st = 'WARN' }; $d += "$($a[5].Raw) yeniden atanmış sektör" }
            $rel = $null
        }
        if ($rel) {
            if ("$($pd.BusType)" -match 'NVMe|17' -and $null -ne $rel.Wear) {
                $life = 100 - [int]$rel.Wear; $G.SsdLife = $life; $d += "ömür %$life"
                if ($life -le 10) { $st = 'FAIL' } elseif ($life -le 30 -and $st -eq 'OK') { $st = 'WARN' }
            }
            if ($rel.PowerOnHours) { $d += "$($rel.PowerOnHours) saat çalışmış" }
            if ($rel.Temperature) { $d += "$($rel.Temperature) °C" }
            if ($rel.ReadErrorsUncorrected -gt 0) { $st = 'FAIL'; $d += "$($rel.ReadErrorsUncorrected) düzeltilemeyen okuma hatası" }
        }
        if ("$($pd.MediaType)" -match '^(HDD|3)$') { if ($st -eq 'OK') { $st = 'WARN' }; $d += 'mekanik disk (HDD)' }
        $G.DiskText = "$([math]::Round($pd.Size / 1e9)) GB $($pd.BusType)"; $G.SysBus = "$($pd.BusType)"
        Add-Result 'Depolama' "Disk $($pd.DeviceId)" $st ($d -join ', ')
    }
}

Section 'Batarya ve pil geçmişi' {
    $x = Join-Path $Out 'pil-raporu.xml'
    & powercfg.exe /batteryreport /output (Join-Path $Out 'pil-raporu.html') | Out-Null
    & powercfg.exe /batteryreport /xml /output $x | Out-Null
    $found = $false
    if (Test-Path $x) {
        $doc = New-Object System.Xml.XmlDocument; $doc.Load($x)
        foreach ($b in @($doc.DocumentElement.Batteries.Battery)) {
            if (-not $b) { continue }
            $found = $true
            $dc = [double]$b.DesignCapacity; $fc = [double]$b.FullChargeCapacity
            $hp = if ($dc -gt 0) { [math]::Round($fc / $dc * 100) } else { 0 }
            $G.BatHealth = $hp
            $st = if ($hp -ge 80) { 'OK' } elseif ($hp -ge 60) { 'WARN' } else { 'FAIL' }
            Add-Result 'Batarya' "Pil $($b.Id)" $st ("sağlık %$hp ($(Fmt ($fc / 1000) 1) / $(Fmt ($dc / 1000) 1) Wh), döngü $($b.CycleCount), üretici $($b.Manufacturer)")
        }
        $hist = @($doc.DocumentElement.History.HistoryEntry | Where-Object { $_ })
        if ($hist.Count -ge 2) {
            $f = $hist[0]; $l = $hist[-1]
            Add-Result 'Batarya' 'Kapasite geçmişi' 'INFO' ("$("$($f.LocalStartDate)".Substring(0,10)): $(Fmt ($f.FullChargeCapacity / 1000) 1) Wh → $("$($l.LocalStartDate)".Substring(0,10)): $(Fmt ($l.FullChargeCapacity / 1000) 1) Wh (ayrıntı: pil-raporu.html)")
        }
    }
    if (-not $found) { Add-Result 'Batarya' 'Pil' 'FAIL' 'Pil algılanmadı' }
}

Section 'Ağ' {
    $nics = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)
    $wifi = $nics | Where-Object { "$($_.PhysicalMediaType)" -match '802\.11' } | Select-Object -First 1
    if ($wifi) {
        $n = ([regex]::Matches(((& netsh.exe wlan show networks 2>$null) -join "`n"), '(?m)^SSID\s+\d+')).Count
        Add-Result 'Ağ' 'Wi-Fi' $(if ($wifi.Status -eq 'Disabled') { 'WARN' } elseif ($n -gt 0 -or $wifi.Status -eq 'Up') { 'OK' } else { 'WARN' }) "$($wifi.InterfaceDescription), durum $($wifi.Status), $n ağ görüldü"
    } else { Add-Result 'Ağ' 'Wi-Fi' 'FAIL' 'Wi-Fi kartı bulunamadı' }
    foreach ($e in @($nics | Where-Object { "$($_.PhysicalMediaType)" -match '802\.3' })) { Add-Result 'Ağ' 'Ethernet' 'INFO' "$($e.InterfaceDescription): $($e.Status) $($e.LinkSpeed)" }
    $bt = @(Get-PnpDevice -Class Bluetooth -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match '^(USB|PCI)\\' })
    Add-Result 'Ağ' 'Bluetooth' $(if ($bt.Count -and -not ($bt | Where-Object Status -ne 'OK')) { 'OK' } else { 'WARN' }) $(if ($bt.Count) { ($bt.FriendlyName -join ', ') } else { 'Bulunamadı' })
    $p = New-Object System.Net.NetworkInformation.Ping; $ok = 0
    1..3 | ForEach-Object { try { if ($p.Send('1.1.1.1', 2000).Status -eq 'Success') { $ok++ } } catch {} }
    Add-Result 'Ağ' 'İnternet' $(if ($ok) { 'OK' } else { 'INFO' }) "$ok/3 ping yanıtı"
}

Section 'Aygıtlar' {
    $pnp = @(Q 'Win32_PnPEntity')
    $bad = @($pnp | Where-Object { $_.ConfigManagerErrorCode -and @(0, 45) -notcontains [int]$_.ConfigManagerErrorCode })
    Add-Result 'Aygıtlar' 'Sürücüler' $(if ($bad.Count) { 'WARN' } else { 'OK' }) $(if ($bad.Count) { ($bad | Select-Object -First 8 | ForEach-Object { "$($_.Name) [kod $($_.ConfigManagerErrorCode)]" }) -join '; ' } else { 'Tüm aygıtlar çalışıyor' })
    $cam = @($pnp | Where-Object { @('Camera', 'Image') -contains $_.PNPClass })
    $G.Cams = ($cam.Name -join ', ')
    $mic = @($pnp | Where-Object { $_.PNPClass -eq 'AudioEndpoint' -and $_.Name -match 'Mikrofon|Microphone' })
    Add-Result 'Aygıtlar' 'Kamera' $(if ($cam.Count) { 'OK' } else { 'WARN' }) $(if ($cam.Count) { $cam.Name -join ', ' } else { 'Algılanmadı' })
    Add-Result 'Aygıtlar' 'Mikrofon' $(if ($mic.Count) { 'OK' } else { 'WARN' }) $(if ($mic.Count) { $mic.Name -join ', ' } else { 'Algılanmadı' })
}

Section 'Olay günlüğü (30 gün)' {
    $since = (Get-Date).AddDays(-30)
    $c = { param($prov, $ids) try { $f = @{ LogName = 'System'; ProviderName = $prov; StartTime = $since }; if ($ids) { $f.Id = $ids }; @(Get-WinEvent -FilterHashtable $f -MaxEvents 999 -ErrorAction Stop).Count } catch { 0 } }
    $whea = & $c 'Microsoft-Windows-WHEA-Logger' $null
    $bsod = & $c 'Microsoft-Windows-WER-SystemErrorReporting' 1001
    $kp = & $c 'Microsoft-Windows-Kernel-Power' 41
    $disk = & $c 'disk' @(7, 11, 51, 153)
    Add-Result 'Olay günlüğü' 'Donanım hataları (WHEA)' $(if ($whea) { 'WARN' } else { 'OK' }) "$whea kayıt"
    Add-Result 'Olay günlüğü' 'Mavi ekran' $(if ($bsod) { 'WARN' } else { 'OK' }) "$bsod kez"
    Add-Result 'Olay günlüğü' 'Beklenmeyen kapanma' $(if ($kp -gt 2) { 'WARN' } else { 'OK' }) "$kp kez"
    Add-Result 'Olay günlüğü' 'Disk hataları' $(if ($disk) { 'WARN' } else { 'OK' }) "$disk kayıt"
}

# ---------------- Etkileşimli testler ----------------
function Show-Test([scriptblock]$Make, [string]$Ad) {
    Step "$Ad testi"
    $f = $null
    try {
        $f = & $Make
        [void]$f.ShowDialog()
        $st = $f.Result; $det = $f.Note
        if (-not $det) { $det = @{ OK = 'Çalışıyor'; FAIL = 'Sorunlu'; SKIP = 'Test edilmedi' }[$st] }
        if ($st -eq 'OK' -and $det -match 'İşaretlenen sorunlar|duyulmadı|cızırtı') { $st = 'WARN' }
        Add-Result 'Etkileşimli' $Ad $st $det
    } catch { Add-Result 'Etkileşimli' $Ad 'SKIP' ('Test açılamadı: ' + $_.Exception.Message) }
    finally { if ($f) { try { $f.Dispose() } catch {} } }
}

$Checklist = @(
    @('Kasa: çatlak, kırık, eksik vida veya lastik ayak', 'WARN'),
    @('Menteşeler: gevşeklik, ses, ekranın kendiliğinden kapanması', 'WARN'),
    @('Ekran kablosu: ekranı açıp kaparken titreme veya kararma', 'FAIL'),
    @('Pil şişmesi: touchpad/klavye kabarmış, kasa bombeli', 'FAIL'),
    @('Klavye ışığı (Fn+Boşluk)', 'WARN'),
    @('Parmak izi okuyucu (varsa): Ayarlar > Hesaplar > Oturum açma seçenekleri', 'WARN'),
    @('Kulaklık / mikrofon girişi', 'WARN'),
    @('Ethernet portu: kablo takınca bağlanıyor', 'WARN'),
    @('HDMI / harici ekran çıkışı', 'WARN'),
    @('SD / akıllı kart okuyucu (varsa)', 'WARN'),
    @('Fan: yük altında tıkırtı, sürtünme veya hiç dönmeme', 'FAIL'),
    @('Şarj adaptörü orijinal ve watt değeri modele uygun', 'WARN'),
    @('Alt kapak: zorlanmış vida, açılma izi, eksik parça', 'WARN'),
    @('Sıvı teması izi: yapışkan tuş, leke, oksitlenme', 'FAIL'),
    @('Klavye ve avuç içi: aşınma, parlama (yoğun kullanım)', 'WARN'),
    @('Ekran yüzeyi: çizik, klavye izi', 'WARN'),
    @('TrackPoint başlığı, tuş kapakları, logo ışığı', 'WARN')
)
function Show-Checklist {
    Step 'Fiziksel kontrol listesi'
    try {
        $f = [TPTest.ChecklistForm]::new([string[]]@($Checklist | ForEach-Object { $_[0] }))
        [void]$f.ShowDialog()
        $ans = $f.GetAnswers()
        for ($i = 0; $i -lt $Checklist.Count; $i++) {
            $st = switch ($ans[$i]) { 'OK' { 'OK' } 'FAIL' { $Checklist[$i][1] } default { 'SKIP' } }
            $det = switch ($ans[$i]) { 'OK' { 'Sorun yok' } 'FAIL' { 'Sorun var' } default { 'Bakılmadı' } }
            Add-Result 'Fiziksel kontrol' $Checklist[$i][0] $st $det
        }
        if ($f.Note) { Add-Result 'Fiziksel kontrol' 'Not' 'INFO' $f.Note }
        $f.Dispose()
    } catch { Add-Result 'Fiziksel kontrol' 'Liste' 'SKIP' ('Açılamadı: ' + $_.Exception.Message) }
}

if ($Interactive) {
    if ($Sel.display) {
        Show-Test { [TPTest.CheckForm]::new('Ekran testi', "Düğmeye basınca ekran sırayla tam ekran renklerle dolar. Siyah ekranda ışık sızması ve parlak noktalara, beyaz ve renkli ekranlarda ölü piksellere ve lekelere bakın. Parlaklığı en yükseğe alın.`nBulduğunuz sorunları işaretleyin.", [string[]]@('Ölü veya takılı piksel', 'Leke, basınç izi veya parlak bölge', 'Kenarlardan ışık sızması', 'Renk bozukluğu, sararma veya bantlanma', 'Titreme veya kararma'), 'Ekran testini başlat', 'display') } 'Ekran'
    }
    if ($Sel.keyboard) { Show-Test { [TPTest.KeyboardForm]::new() } 'Klavye' }
    if ($Sel.pointer) { Show-Test { [TPTest.PointerForm]::new() } 'Touchpad / TrackPoint' }
    if ($Sel.speaker) { Show-Test { [TPTest.SpeakerForm]::new() } 'Hoparlör' }
    if ($Sel.mic) { Show-Test { [TPTest.MicForm]::new() } 'Mikrofon' }
    if ($Sel.camera) {
        $camTxt = if ($G.Cams) { "Algılanan kamera: $($G.Cams)." } else { 'UYARI: Windows bir kamera algılamadı (kapalı, sürücüsüz veya arızalı olabilir).' }
        Show-Test { [TPTest.CheckForm]::new('Kamera testi', "$camTxt`nDüğmeyle Kamera uygulamasını açın. Görüntü siyahsa kameranın üstündeki ThinkShutter kapağını kaydırın; bazı modellerde kamera tuşu (F8/F9) da vardır.", [string[]]@('Görüntü gelmiyor', 'Görüntü bulanık, lekeli veya renkleri bozuk', 'ThinkShutter kapağı takılıyor veya yok'), 'Kamera uygulamasını aç', 'camera') } 'Kamera'
    }
    if ($Sel.usb) { Show-Test { [TPTest.UsbForm]::new() } 'USB portları' }
    if ($Sel.charger) { Show-Test { [TPTest.ChargerForm]::new() } 'Şarj adaptörü ve portu' }
}

# ---------------- Disk hızı ----------------
if ($Sel.disk) {
    Section 'Disk hız testi' {
        $ws = Join-Path $env:windir 'System32\winsat.exe'
        if (-not $IsAdmin -or -not (Test-Path $ws)) { Add-Result 'Performans' 'Disk hızı' 'SKIP' 'winsat/yönetici izni yok'; return }
        $L = $env:SystemDrive.TrimEnd(':')
        $get = { param($a) $o = & $ws disk @a 2>&1 | Out-String; $m = [regex]::Match($o, '(\d+(?:[.,]\d+)?)\s*MB/s'); if ($m.Success) { [double]::Parse($m.Groups[1].Value.Replace(',', '.'), $Inv) } }
        $rd = & $get @('-seq', '-read', '-drive', $L); $wr = & $get @('-seq', '-write', '-drive', $L); $rr = & $get @('-ran', '-read', '-drive', $L)
        if ($null -eq $rd) { Add-Result 'Performans' 'Disk hızı' 'SKIP' 'Sonuç alınamadı (adaptör takılı olmalı)'; return }
        $lim = if ("$($G.SysBus)" -match 'NVMe|17') { 800 } else { 300 }
        Add-Result 'Performans' 'Disk hızı' $(if ($rd -lt $lim) { 'WARN' } else { 'OK' }) "sıralı okuma $(Fmt $rd) MB/s, yazma $(Fmt $wr) MB/s, 4K rastgele okuma $(Fmt $rr) MB/s"
    }
}

# ---------------- RAM ----------------
if ($Sel.ram -and $Native) {
    Section 'RAM testi' {
        $osNow = @(Q 'Win32_OperatingSystem') | Select-Object -First 1
        $target = [int][math]::Min($osNow.FreePhysicalMemory / 1024 * 0.6, 32768)
        if ($target -lt 256) { Add-Result 'Performans' 'RAM testi' 'SKIP' 'Yeterli boş bellek yok'; return }
        [TPTest.MemTest]::Start($target)
        while (-not [TPTest.MemTest]::Done) { Write-Progress -Activity 'RAM testi' -Status "$target MB yazılıp doğrulanıyor" -PercentComplete ([TPTest.MemTest]::Progress); Start-Sleep -Milliseconds 400 }
        Write-Progress -Activity 'RAM testi' -Completed
        $err = [TPTest.MemTest]::Errors; $mb = [TPTest.MemTest]::TestedMB
        if ([TPTest.MemTest]::Error) { Add-Result 'Performans' 'RAM testi' 'SKIP' ([TPTest.MemTest]::Error) }
        elseif ($err -gt 0) { Add-Result 'Performans' 'RAM testi' 'FAIL' "$mb MB içinde $err hatalı değer! Bellek arızalı olabilir; MemTest86 ile doğrulayın." }
        else { Add-Result 'Performans' 'RAM testi' 'OK' "$mb MB, 3 desen, hata yok (kısa test; kesin sonuç için Windows Bellek Tanılama veya MemTest86)" }
    }
}

# ---------------- Yük testi (+ bu sırada fiziksel kontrol listesi) ----------------
if ($Sel.stress) {
    Section "İşlemci yük testi ($StressMin dk)" {
        if ($Native) {
            [TPTest.Stress]::Start([Environment]::ProcessorCount, $StressMin * 60)
            if ($Interactive -and $Sel.checklist) { Show-Checklist; $Sel.Remove('checklist') }
            while ([TPTest.Stress]::Running) {
                $l = [TPTest.Stress]::Last()
                $txt = if ($l) { "iş/sn $(Fmt $l.Ops)  frekans $(Fmt $l.FreqMHz) MHz  sıcaklık $(Fmt $l.TempC) °C" } else { 'başlıyor' }
                Write-Progress -Activity 'İşlemci yük testi (fan sesini dinleyin)' -Status $txt -PercentComplete ([math]::Min(100, [TPTest.Stress]::Elapsed * 100 / [TPTest.Stress]::Duration))
                Start-Sleep -Seconds 1
            }
            Write-Progress -Activity 'İşlemci yük testi (fan sesini dinleyin)' -Completed
            [TPTest.Stress]::Stop()
            $smp = @([TPTest.Stress]::GetSamples() | Where-Object { $_.T -ge 4 })
            if ($smp.Count -lt 4) { Add-Result 'Performans' 'Yük testi' 'SKIP' 'Yeterli ölçüm yok'; return }
            $head = @($smp | Where-Object { $_.T -le 24 }); if ($head.Count -lt 2) { $head = @($smp | Select-Object -First 2) }
            $tail = @($smp | Select-Object -Last ([math]::Max(3, [int]($smp.Count / 4))))
            $o1 = ($head | Measure-Object Ops -Average).Average; $o2 = ($tail | Measure-Object Ops -Average).Average
            $drop = if ($o1 -gt 0) { [math]::Round((1 - $o2 / $o1) * 100) } else { 0 }
            $temps = @($smp | Where-Object { $_.TempC -gt 0 } | ForEach-Object { $_.TempC })
            $maxT = if ($temps.Count) { ($temps | Measure-Object -Maximum).Maximum } else { $null }
            $fr = @($tail | Where-Object { $_.FreqMHz -gt 0 } | ForEach-Object { $_.FreqMHz })
            $fEnd = if ($fr.Count) { ($fr | Measure-Object -Average).Average } else { $null }
            $G.CpuScore = [math]::Round(($smp | Measure-Object Ops -Average).Average); $G.MaxTemp = $maxT
            $onBat = @($smp | Where-Object { -not $_.OnAC }).Count -gt ($smp.Count / 2)
            $st = 'OK'; $d = @("puan $($G.CpuScore) (aynı modellerle karşılaştırın)", "performans düşüşü %$drop", "en yüksek sıcaklık $(Fmt $maxT) °C", "sondaki frekans $(Fmt $fEnd) MHz")
            if ($drop -ge 35) { $st = 'WARN'; $d += 'belirgin ısıl kısma: fan temizliği / termal macun gerekebilir' }
            if ($maxT -ge 98) { $st = 'WARN'; $d += 'çok yüksek sıcaklık' }
            if ($onBat) {
                $w = @($smp | Where-Object { $_.DischargeW -gt 0 } | ForEach-Object { $_.DischargeW })
                if ($w.Count) { $d += "pilde yük altında $(Fmt (($w | Measure-Object -Average).Average) 1) W tüketim" }
                $d += 'pilde çalıştı (sonuç adaptörde farklı olabilir)'
            }
            if ([TPTest.Stress]::Elapsed -lt $StressMin * 60 * 0.9) { $d += 'erken durduruldu' }
            Add-Result 'Performans' 'Yük testi' $st ($d -join ', ')
        } else {
            $end = (Get-Date).AddMinutes($StressMin)
            $jobs = 1..[Environment]::ProcessorCount | ForEach-Object { Start-Job -ScriptBlock { param($e) $n = 0; $x = 1.0; while ((Get-Date) -lt $e) { for ($i = 0; $i -lt 20000; $i++) { $x = [math]::Sqrt($x + $i) }; $n++ }; $n } -ArgumentList $end }
            $maxT = $null
            while ((Get-Date) -lt $end) {
                $t = @(Q 'MSAcpi_ThermalZoneTemperature' 'root\wmi' | ForEach-Object { $_.CurrentTemperature / 10 - 273.15 } | Where-Object { $_ -gt 0 -and $_ -lt 150 })
                if ($t.Count) { $m = ($t | Measure-Object -Maximum).Maximum; if ($null -eq $maxT -or $m -gt $maxT) { $maxT = $m } }
                Write-Progress -Activity 'Yük testi' -Status "En yüksek sıcaklık: $(Fmt $maxT) °C" -SecondsRemaining ([int]($end - (Get-Date)).TotalSeconds)
                Start-Sleep -Seconds 3
            }
            Write-Progress -Activity 'Yük testi' -Completed
            $score = ($jobs | Wait-Job | Receive-Job | Measure-Object -Sum).Sum; $jobs | Remove-Job -Force
            $G.CpuScore = [math]::Round($score / $StressMin); $G.MaxTemp = $maxT
            Add-Result 'Performans' 'Yük testi' $(if ($maxT -ge 98) { 'WARN' } else { 'OK' }) "puan $($G.CpuScore), en yüksek sıcaklık $(Fmt $maxT) °C"
        }
    }
}
if ($Interactive -and $Sel.checklist) { Show-Checklist }

# Rapor
$fails = @($Results | Where-Object Durum -eq 'FAIL'); $warns = @($Results | Where-Object Durum -eq 'WARN')
$verdict = if ($fails.Count) { 'SORUNLU' } elseif ($warns.Count) { 'DİKKAT' } else { 'TEMİZ' }
$vc = @{ 'SORUNLU' = '#b91c1c'; 'DİKKAT' = '#b45309'; 'TEMİZ' = '#15803d' }[$verdict]
$lbl = @{ OK = 'Geçti'; WARN = 'Dikkat'; FAIL = 'Sorun'; INFO = 'Bilgi'; SKIP = 'Atlandı' }
$rows = ($Results | ForEach-Object { "<tr><td>$(H $_.Grup)</td><td>$(H $_.Ad)</td><td><span class='b $($_.Durum)'>$($lbl[$_.Durum])</span></td><td>$(H $_.Detay)</td></tr>" }) -join "`n"
$html = @"
<!DOCTYPE html><html lang="tr"><head><meta charset="utf-8"><title>$(H $Model) test raporu</title><style>
body{font-family:'Segoe UI',sans-serif;max-width:1000px;margin:24px auto;color:#1f2937}h1{margin:0}.v{background:$vc;color:#fff;padding:14px 20px;border-radius:10px;font-size:24px;font-weight:700;margin:14px 0}
table{width:100%;border-collapse:collapse}td,th{padding:6px 8px;border-bottom:1px solid #eee;text-align:left;vertical-align:top}.b{padding:1px 8px;border-radius:9px;font-size:12px;font-weight:600}
.OK{background:#dcfce7}.WARN{background:#fef3c7}.FAIL{background:#fee2e2}.INFO,.SKIP{background:#eee}</style></head><body>
<h1>$(H $Model)</h1><div>MTM $(H $cs.Model) · Seri $(H $Serial) · $(Get-Date -Format 'dd.MM.yyyy HH:mm') $(if ($Etiket) { '· ' + (H $Etiket) })</div>
<div class="v">$verdict — $($fails.Count) sorun, $($warns.Count) uyarı</div>
<table><tr><th>Grup</th><th>Test</th><th>Durum</th><th>Ayrıntı</th></tr>$rows</table>
<p><a href="pil-raporu.html">Windows pil raporu (tüm pil geçmişi)</a></p></body></html>
"@
$htmlPath = Join-Path $Out 'rapor.html'
[IO.File]::WriteAllText($htmlPath, $html, (New-Object Text.UTF8Encoding $true))

$csv = Join-Path $Base 'envanter.csv'
# Excel formül enjeksiyonunu önle: = + - @ ile başlayan alanlar metin olarak kalsın, kontrol karakterleri atılsın
$q = { param($v) $s = ("$v" -replace '[\x00-\x1F\x7F]', ' '); if ($s -match '^\s*[=+\-@]') { $s = "'" + $s }; '"' + ($s -replace '"', '""') + '"' }
if (-not (Test-Path $csv)) { [IO.File]::WriteAllText($csv, "Tarih;Etiket;Model;SeriNo;Sonuc;RAM_GB;Disk;SSD_Omur;Pil_Saglik;CPU_Puan;Max_Sicaklik;Sorunlar`r`n", (New-Object Text.UTF8Encoding $true)) }
$line = @((Get-Date -Format 'yyyy-MM-dd HH:mm'), $Etiket, $Model, $Serial, $verdict, $G.RamGB, $G.DiskText, $G.SsdLife, $G.BatHealth, $G.CpuScore, $G.MaxTemp, (($fails + $warns | ForEach-Object { $_.Ad }) -join ', ')) | ForEach-Object { & $q $_ }
[IO.File]::AppendAllText($csv, ($line -join ';') + "`r`n", (New-Object Text.UTF8Encoding $false))

Write-Host "`nSONUÇ: $verdict ($($fails.Count) sorun, $($warns.Count) uyarı)" -ForegroundColor $(if ($fails.Count) { 'Red' } elseif ($warns.Count) { 'Yellow' } else { 'Green' })
Write-Host "Rapor: $htmlPath"
Start-Process explorer.exe $htmlPath
