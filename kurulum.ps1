# Lenovo Kontrol kurulum penceresi (KURULUM.bat ile açılır).
# Kurulumu kendisi yapmaz; server\kur-sunucu.ps1, agent\install.ps1 ve agent\uninstall.ps1 betiklerini
# arka planda çalıştırıp çıktılarını pencerede gösterir.
$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

function Show-Message([string]$text, [string]$icon = 'Information', [string]$buttons = 'OK') {
    [Windows.Forms.MessageBox]::Show($text, 'Lenovo Kontrol Kurulum', $buttons, $icon)
}

# --- yönetici izni
$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    try {
        Start-Process powershell.exe -Verb RunAs -ErrorAction Stop -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`""
    } catch {
        [void](Show-Message 'Kurulum için yönetici izni gerekiyor. KURULUM.bat dosyasını yeniden açıp izin penceresinde "Evet" deyin.' 'Warning')
    }
    exit
}

$ServerScript = Join-Path $PSScriptRoot 'server\kur-sunucu.ps1'
$AgentInstall = Join-Path $PSScriptRoot 'agent\install.ps1'
$AgentRemove = Join-Path $PSScriptRoot 'agent\uninstall.ps1'
$AgentPackageCfg = Join-Path $PSScriptRoot 'agent\config.json'
$TestBat = Join-Path $PSScriptRoot 'test-araci\TEST.bat'
$ServerCfg = Join-Path $env:ProgramFiles 'LenovoKontrol\data\config.json'
$AgentCfg = Join-Path $env:ProgramData 'LenovoControl\config.json'

$script:job = $null          # çalışan betik
$script:panelUrl = ''
$script:panelPassword = ''

# ---------------------------------------------------------------- yardımcılar

function Read-JsonFile([string]$path) {
    try {
        if (Test-Path -LiteralPath $path) { return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json) }
    } catch { }
    return $null
}

function Get-LanIP {
    Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and $_.PrefixOrigin -ne 'WellKnown' } |
        Select-Object -First 1 -ExpandProperty IPAddress
}

# Windows komut satırı kurallarına göre tırnakla
function Format-Argument([string]$a) {
    $a = [regex]::Replace($a, '(\\*)"', '$1$1\"')
    $a = [regex]::Replace($a, '(\\+)$', '$1$1')
    return '"' + $a + '"'
}

function Test-Url([string]$url, [int]$timeout = 4) {
    $url = $url -replace '//localhost', '//127.0.0.1'   # localhost önce IPv6 dener, gecikir
    try {
        $null = Invoke-RestMethod -Uri "$url/agent/ping" -TimeoutSec $timeout -UseBasicParsing -ErrorAction Stop
        return $true
    } catch { return $false }
}

# ---------------------------------------------------------------- pencere

[Windows.Forms.Application]::EnableVisualStyles()
$navy = [Drawing.Color]::FromArgb(22, 30, 46)
$teal = [Drawing.Color]::FromArgb(0, 140, 160)
$fontBase = New-Object Drawing.Font 'Segoe UI', 9.5
$fontBold = New-Object Drawing.Font 'Segoe UI', 10, ([Drawing.FontStyle]::Bold)

$form = New-Object Windows.Forms.Form
$form.Text = 'Lenovo Kontrol Kurulum'
$form.ClientSize = New-Object Drawing.Size 760, 630
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.Font = $fontBase

# logo (pencere simgesi ve başlıkta aynı çizim)
$logo = New-Object Drawing.Bitmap 48, 48
$g = [Drawing.Graphics]::FromImage($logo)
$g.SmoothingMode = 'AntiAlias'
$g.TextRenderingHint = 'AntiAlias'
$g.Clear($teal)
$logoFont = New-Object Drawing.Font 'Segoe UI', 24, ([Drawing.FontStyle]::Bold), ([Drawing.GraphicsUnit]::Pixel)
$fmt = New-Object Drawing.StringFormat
$fmt.Alignment = 'Center'
$fmt.LineAlignment = 'Center'
$g.DrawString('LK', $logoFont, [Drawing.Brushes]::White, (New-Object Drawing.RectangleF 0, 0, 48, 48), $fmt)
$g.Dispose()
$form.Icon = [Drawing.Icon]::FromHandle($logo.GetHicon())

$header = New-Object Windows.Forms.Panel
$header.SetBounds(0, 0, 760, 72)
$header.BackColor = $navy
$form.Controls.Add($header)
$pic = New-Object Windows.Forms.PictureBox
$pic.SetBounds(16, 12, 48, 48)
$pic.Image = $logo
$header.Controls.Add($pic)

function Add-Label($parent, [string]$text, [int]$x, [int]$y, [int]$w, [int]$h, $font = $null, $color = $null) {
    $l = New-Object Windows.Forms.Label
    $l.Text = $text
    $l.SetBounds($x, $y, $w, $h)
    if ($font) { $l.Font = $font }
    if ($color) { $l.ForeColor = $color }
    $parent.Controls.Add($l)
    return $l
}

function Add-Button($parent, [string]$text, [int]$x, [int]$y, [int]$w, [bool]$primary = $false) {
    $b = New-Object Windows.Forms.Button
    $b.Text = $text
    $b.SetBounds($x, $y, $w, 32)
    if ($primary) {
        $b.FlatStyle = 'Flat'
        $b.FlatAppearance.BorderSize = 0
        $b.BackColor = $teal
        $b.ForeColor = [Drawing.Color]::White
    }
    $parent.Controls.Add($b)
    return $b
}

function Add-TextBox($parent, [int]$x, [int]$y, [int]$w) {
    $t = New-Object Windows.Forms.TextBox
    $t.SetBounds($x, $y, $w, 26)
    $parent.Controls.Add($t)
    return $t
}

$titleFont = New-Object Drawing.Font 'Segoe UI', 15, ([Drawing.FontStyle]::Bold)
$null = Add-Label $header 'Lenovo Kontrol Kurulum' 78 10 600 30 $titleFont ([Drawing.Color]::White)
$null = Add-Label $header 'Bu bilgisayarın görevine uygun sekmeyi seçin.' 80 42 600 22 $null ([Drawing.Color]::Gainsboro)

$tabs = New-Object Windows.Forms.TabControl
$tabs.SetBounds(12, 84, 736, 256)
$form.Controls.Add($tabs)
$pages = @{}
foreach ($p in @(@('server', 'Ana bilgisayar'), @('agent', 'İzlenecek bilgisayar'), @('test', 'ThinkPad testi'))) {
    $page = New-Object Windows.Forms.TabPage $p[1]
    $page.UseVisualStyleBackColor = $true
    $tabs.TabPages.Add($page)
    $pages[$p[0]] = $page
}

# --- 1. sekme: sunucu
$pg = $pages.server
$lblServer = Add-Label $pg '' 14 12 700 22 $fontBold
$null = Add-Label $pg ('Paneli göreceğiniz ana bilgisayara bir kez kurun; bilgisayar açılınca kendiliğinden başlar. ' +
    'Python yoksa python.org''dan indirilip kurulur (internet gerekir). Güncellemek için yeniden kurun; şifre ve veriler korunur.') 14 38 700 40
$null = Add-Label $pg 'Port' 14 92 36 22
$numPort = New-Object Windows.Forms.NumericUpDown
$numPort.SetBounds(52, 89, 80, 26)
$numPort.Minimum = 1
$numPort.Maximum = 65535
$numPort.Value = 8765
$pg.Controls.Add($numPort)
$btnServer = Add-Button $pg 'Sunucuyu kur / güncelle' 150 86 210 $true
$btnPanel = Add-Button $pg 'Paneli aç' 372 86 120
$btnCopy = Add-Button $pg 'Şifreyi kopyala' 504 86 150
$txtInfo = New-Object Windows.Forms.TextBox
$txtInfo.Multiline = $true
$txtInfo.ReadOnly = $true
$txtInfo.SetBounds(14, 132, 700, 84)
$pg.Controls.Add($txtInfo)

# --- 2. sekme: ajan
$pg = $pages.agent
$lblAgent = Add-Label $pg '' 14 12 700 22 $fontBold
$null = Add-Label $pg 'Adres ve anahtar, ana bilgisayardaki panelin Kurulum sekmesinde yazar.' 14 38 700 22
$null = Add-Label $pg 'Sunucu adresi' 14 72 150 22
$txtUrl = Add-TextBox $pg 170 69 360
$null = Add-Label $pg 'Ajan anahtarı' 14 104 150 22
$txtToken = Add-TextBox $pg 170 101 360
$null = Add-Label $pg 'TeamViewer parolası' 14 136 150 22
$txtTv = Add-TextBox $pg 170 133 360
$txtTv.UseSystemPasswordChar = $true
$null = Add-Label $pg '(isteğe bağlı)' 540 136 150 22 $null ([Drawing.Color]::Gray)
$btnTry = Add-Button $pg 'Bağlantıyı dene' 14 176 150
$btnAgent = Add-Button $pg 'Ajanı kur / güncelle' 176 176 200 $true
$btnRemove = Add-Button $pg 'Ajanı kaldır' 388 176 140

# --- 3. sekme: test aracı
$pg = $pages.test
$null = Add-Label $pg 'ThinkPad donanım testi' 14 12 700 22 $fontBold
$null = Add-Label $pg ('Ekran, klavye, ses, kamera, SSD ömrü, batarya geçmişi, ağ ve yük testi. Test ayrı bir pencerede açılır; ' +
    'şarj adaptörünü takılı tutun. Hiçbir şey kurmaz.') 14 38 700 44
$btnTest = Add-Button $pg 'Testi başlat' 14 92 160 $true
$btnReports = Add-Button $pg 'Raporlar klasörünü aç' 186 92 200

# --- alt bölüm: durum, ilerleme, çıktı
$lblStatus = Add-Label $form 'Hazır.' 14 350 500 22
$bar = New-Object Windows.Forms.ProgressBar
$bar.SetBounds(528, 351, 220, 16)
$bar.Style = 'Marquee'
$bar.Visible = $false
$form.Controls.Add($bar)
$txtLog = New-Object Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.BackColor = $navy
$txtLog.ForeColor = [Drawing.Color]::Gainsboro
$txtLog.Font = New-Object Drawing.Font 'Consolas', 9.5
$txtLog.SetBounds(12, 376, 736, 242)
$form.Controls.Add($txtLog)

function Write-Log([string]$text) { $txtLog.AppendText($text + "`r`n") }

# ---------------------------------------------------------------- durum

function Update-ServerStatus {
    $task = Get-ScheduledTask -TaskName 'LenovoKontrol Sunucu' -ErrorAction SilentlyContinue
    $cfg = Read-JsonFile $ServerCfg
    $script:panelUrl = ''
    $script:panelPassword = ''
    if (-not $task) {
        $lblServer.Text = 'Sunucu bu bilgisayarda kurulu değil.'
        $lblServer.ForeColor = [Drawing.Color]::DimGray
        $txtInfo.Text = 'Kurulumdan sonra panel adresi ve şifresi burada görünür.'
    } else {
        $port = 8765
        if ("$($task.Actions[0].Arguments)" -match '--port (\d+)') { $port = [int]$Matches[1] }
        $numPort.Value = $port
        $script:panelUrl = "http://localhost:$port"
        if (Test-Url $script:panelUrl) {
            $lblServer.Text = 'Sunucu kurulu ve çalışıyor.'
            $lblServer.ForeColor = [Drawing.Color]::Green
        } else {
            $lblServer.Text = 'Sunucu kurulu ama yanıt vermiyor.'
            $lblServer.ForeColor = [Drawing.Color]::Firebrick
        }
        $lines = @("Panel (bu bilgisayar)   : $($script:panelUrl)/")
        $ip = Get-LanIP
        if ($ip) { $lines += "Panel (ağdaki diğerleri): http://${ip}:$port/" }
        if ($cfg) {
            $script:panelPassword = [string]$cfg.admin_password
            $lines += "Kullanıcı: $($cfg.admin_user)     Şifre: $($cfg.admin_password)"
        }
        $txtInfo.Text = $lines -join "`r`n"
    }
    $btnPanel.Enabled = [bool]$script:panelUrl
    $btnCopy.Enabled = [bool]$script:panelPassword
}

function Update-AgentStatus {
    $installed = Read-JsonFile $AgentCfg
    if (Get-ScheduledTask -TaskName 'LenovoControl Agent' -ErrorAction SilentlyContinue) {
        $lblAgent.Text = "Ajan kurulu. Bağlandığı sunucu: $($installed.server)"
        $lblAgent.ForeColor = [Drawing.Color]::Green
        $btnRemove.Enabled = $true
    } else {
        $lblAgent.Text = 'Ajan bu bilgisayarda kurulu değil.'
        $lblAgent.ForeColor = [Drawing.Color]::DimGray
        $btnRemove.Enabled = $false
    }
    # Boş alanları bilinen ayarlarla doldur: panelden inen paket > kurulu ajan > bu bilgisayardaki sunucu
    if (-not $txtUrl.Text -and -not $txtToken.Text) {
        $known = Read-JsonFile $AgentPackageCfg
        if (-not $known) { $known = $installed }
        if ($known -and $known.server) {
            $txtUrl.Text = [string]$known.server
            $txtToken.Text = [string]$known.token
        } else {
            $srv = Read-JsonFile $ServerCfg
            $ip = Get-LanIP
            if ($srv -and $ip) {
                $txtUrl.Text = "http://${ip}:$([int]$numPort.Value)"
                $txtToken.Text = [string]$srv.agent_token
            }
        }
    }
}

function Set-Busy([bool]$busy, [string]$text) {
    $tabs.Enabled = -not $busy
    $bar.Visible = $busy
    $lblStatus.Text = $text
}

# ---------------------------------------------------------------- betik çalıştırma

function Start-Script([string]$title, [string]$file, [string[]]$arguments, [scriptblock]$onDone, [hashtable]$secrets = @{}) {
    if ($script:job) { return }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $PSHOME 'powershell.exe'
    $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ' + (Format-Argument $file) + ' ' + ($arguments -join ' ')
    $psi.WorkingDirectory = Split-Path -Parent $file
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    # Gizli değerler komut satırında (işlem listesinde) görünmesin: yalnızca alt işlemin ortamına yazılır
    foreach ($k in $secrets.Keys) { $psi.EnvironmentVariables[$k] = [string]$secrets[$k] }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $enc = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::InstalledUICulture.TextInfo.OEMCodePage)
    try { $enc = [Text.Encoding]::GetEncoding([int](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\CodePage').OEMCP) } catch { }
    $psi.StandardOutputEncoding = $enc
    $psi.StandardErrorEncoding = $enc
    $txtLog.Clear()
    Write-Log "== $title =="
    try { $proc = [Diagnostics.Process]::Start($psi) }
    catch { Write-Log "Başlatılamadı: $($_.Exception.Message)"; return }
    $streams = foreach ($r in $proc.StandardOutput, $proc.StandardError) {
        @{ Reader = $r; Task = $r.ReadLineAsync(); Done = $false }
    }
    $script:job = @{ Title = $title; Proc = $proc; Streams = @($streams); OnDone = $onDone; ExitedAt = $null }
    Set-Busy $true "$title sürüyor, pencereyi kapatmayın..."
}

$timer = New-Object Windows.Forms.Timer
$timer.Interval = 150
$timer.Add_Tick({
    $j = $script:job
    if (-not $j) { return }
    for ($i = 0; $i -lt 100; $i++) {
        $moved = $false
        foreach ($s in $j.Streams) {
            if ($s.Done -or -not $s.Task.IsCompleted) { continue }
            $moved = $true
            $line = $null
            if (-not $s.Task.IsFaulted) { $line = $s.Task.Result }
            if ($null -eq $line) { $s.Done = $true }
            else { Write-Log $line; $s.Task = $s.Reader.ReadLineAsync() }
        }
        if (-not $moved) { break }
    }
    if (-not $j.Proc.HasExited) { return }
    if (-not $j.ExitedAt) { $j.ExitedAt = Get-Date }
    $open = @($j.Streams | Where-Object { -not $_.Done }).Count
    if ($open -and ((Get-Date) - $j.ExitedAt).TotalSeconds -lt 3) { return }
    $code = $j.Proc.ExitCode
    $script:job = $null
    if ($code -eq 0) { Set-Busy $false "$($j.Title) bitti." }
    else {
        Set-Busy $false "$($j.Title) başarısız oldu (kod $code). Ayrıntı aşağıda."
        Write-Log "`r`nİşlem başarısız oldu (çıkış kodu $code)."
    }
    & $j.OnDone $code
})

# ---------------------------------------------------------------- düğmeler

$btnServer.Add_Click({
    Start-Script 'Sunucu kurulumu' $ServerScript @('-Port', [string][int]$numPort.Value) {
        param($code)
        Update-ServerStatus
        if ($code -eq 0 -and $script:panelUrl -and (Test-Url $script:panelUrl)) {
            [void](Show-Message "Sunucu kuruldu ve çalışıyor.`n`nPanel adresi ve şifresi pencerede yazıyor. Diğer bilgisayarlara ajan kurmak için panelin Kurulum sekmesini açın.")
        } else {
            [void](Show-Message 'Sunucu kurulamadı ya da başlamadı. Alttaki çıktıda nedenini görebilirsiniz.' 'Warning')
        }
    }
})
$btnPanel.Add_Click({ if ($script:panelUrl) { Start-Process explorer.exe "$($script:panelUrl)/" } })
$btnCopy.Add_Click({
    if ($script:panelPassword) {
        [Windows.Forms.Clipboard]::SetText($script:panelPassword)
        $lblStatus.Text = 'Panel şifresi panoya kopyalandı.'
    }
})

function Get-AgentInput {
    $url = $txtUrl.Text.Trim().TrimEnd('/')
    $token = $txtToken.Text.Trim()
    if ($url -and $url -notmatch '^https?://') { $url = "http://$url" }
    if ($url -notmatch '^https?://[A-Za-z0-9.\-]+(:\d{1,5})?$') {
        [void](Show-Message "Sunucu adresi hatalı. Örnek: http://192.168.1.115:8765" 'Warning')
        return $null
    }
    if ($token -notmatch '^[A-Za-z0-9_\-]+$') {
        [void](Show-Message 'Ajan anahtarı boş ya da hatalı. Paneldeki Kurulum sekmesinden kopyalayın.' 'Warning')
        return $null
    }
    $txtUrl.Text = $url
    return @{ Url = $url; Token = $token }
}

$btnTry.Add_Click({
    $a = Get-AgentInput
    if (-not $a) { return }
    $form.Cursor = [Windows.Forms.Cursors]::WaitCursor
    $lblStatus.Text = 'Sunucu deneniyor...'
    $form.Refresh()
    $code = 0
    # Boş rapor: anahtar doğruysa sunucu "geçersiz id" (400), yanlışsa 401 döner; hiçbir şey kaydedilmez.
    try {
        $null = Invoke-WebRequest -Uri "$($a.Url)/agent/report" -Method Post -Body '{}' -ContentType 'application/json' `
            -Headers @{ 'X-Agent-Token' = $a.Token } -TimeoutSec 8 -UseBasicParsing -ErrorAction Stop
        $code = 200
    } catch { if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode } }
    $form.Cursor = [Windows.Forms.Cursors]::Default
    $lblStatus.Text = 'Hazır.'
    if ($code -eq 400 -or $code -eq 200) { [void](Show-Message 'Bağlantı tamam: sunucuya erişildi, anahtar doğru.') }
    elseif ($code -eq 401) { [void](Show-Message 'Sunucuya erişildi ama ajan anahtarı yanlış.' 'Warning') }
    elseif ($code) { [void](Show-Message "Adres yanıt verdi ama beklenen sunucu değil (kod $code)." 'Warning') }
    else { [void](Show-Message "Sunucuya erişilemedi. Ana bilgisayar açık mı, iki bilgisayar aynı ağda mı ve ağ profili 'Özel' mi, kontrol edin." 'Warning') }
})

$btnAgent.Add_Click({
    $a = Get-AgentInput
    if (-not $a) { return }
    $arguments = @('-Server', (Format-Argument $a.Url), '-SecretsFromEnv')
    $secrets = @{ LK_AGENT_TOKEN = $a.Token }
    if ($txtTv.Text) { $secrets.LK_TV_PASSWORD = $txtTv.Text }
    Start-Script -title 'Ajan kurulumu' -file $AgentInstall -arguments $arguments -secrets $secrets -onDone {
        param($code)
        $txtTv.Clear()
        Update-AgentStatus
        if ($code -eq 0) { [void](Show-Message "Ajan kuruldu. Bilgisayar 1 dakika içinde panelde görünür.`n`nProgram kullanım ölçümü için oturumu bir kez kapatıp açın.") }
        else { [void](Show-Message 'Ajan kurulamadı. Alttaki çıktıda nedenini görebilirsiniz.' 'Warning') }
    }
})

$btnRemove.Add_Click({
    $answer = Show-Message 'Ajan bu bilgisayardan kaldırılsın mı? TeamViewer ve UltraViewer''a dokunulmaz.' 'Question' 'YesNo'
    if ("$answer" -ne 'Yes') { return }
    Start-Script 'Ajanı kaldırma' $AgentRemove @() { param($code) Update-AgentStatus }
})

$btnTest.Add_Click({
    Start-Process -FilePath $TestBat -WorkingDirectory (Split-Path -Parent $TestBat)
    $lblStatus.Text = 'ThinkPad testi ayrı pencerede açıldı.'
})
$btnReports.Add_Click({
    $dir = @((Join-Path $PSScriptRoot 'test-araci\Raporlar'), (Join-Path ([Environment]::GetFolderPath('Desktop')) 'ThinkPad-Raporlar')) |
        Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if ($dir) { Start-Process explorer.exe "`"$dir`"" } else { [void](Show-Message 'Henüz rapor yok. Önce bir test çalıştırın.') }
})

# Klasörü eksik olan bölümleri kapat (dosyalar eksik kopyalanmışsa)
$btnServer.Enabled = Test-Path -LiteralPath $ServerScript
$btnAgent.Enabled = Test-Path -LiteralPath $AgentInstall
$btnTest.Enabled = Test-Path -LiteralPath $TestBat

$form.Add_FormClosing({
    param($s, $e)
    if ($script:job) {
        $e.Cancel = $true
        [void](Show-Message 'Kurulum sürüyor; bitmesini bekleyin.' 'Warning')
    }
})
$form.Add_Shown({
    $form.Activate()
    $form.Refresh()
    Update-ServerStatus
    Update-AgentStatus
    $timer.Start()
})

try { [void]$form.ShowDialog() }
catch { [void](Show-Message "Beklenmeyen hata: $($_.Exception.Message)" 'Error') }
finally { $timer.Dispose(); $form.Dispose() }
