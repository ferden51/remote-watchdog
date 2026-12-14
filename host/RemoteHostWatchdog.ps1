#Requires -Version 5.1
<#
    RemoteHostWatchdog - UZAK MAKINE tarafi (host)
    Kendini periyodik test eder, bozulan parcalari onarir, olculmezse makineyi yeniden baslatir,
    disariya nabiz (heartbeat) ve Telegram uyarisi gonderir. Sunucu gibi calisacak sekilde ayarlar.

    .\RemoteHostWatchdog.ps1 -Check     sadece rapor, hicbir sey degistirmez
    .\RemoteHostWatchdog.ps1            bir onarim dongusu
    .\RemoteHostWatchdog.ps1 -UserFallback  SYSTEM gorevi saglamsa cikis, yoksa/eskise tam dongu (kullanici yedegi)
    .\RemoteHostWatchdog.ps1 -FastProbe     hafif 60 sn yoklamasi: sorun varsa tam donguyu hemen tetikler
    .\RemoteHostWatchdog.ps1 -NetListen    surekli ag olay dinleyicisi (kablo/adaptor/IP degisimi ANLIK)
    .\RemoteHostWatchdog.ps1 -Install   zamanlanmis gorev + servis ayarlari (admin)
    .\RemoteHostWatchdog.ps1 -Uninstall
    .\RemoteHostWatchdog.ps1 -Status
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Check,
    [switch]$Status,
    [int]$IntervalMinutes = 5,
    [string]$HeartbeatUrl = '',
    [string]$TelegramToken = '',
    [string]$TelegramChatId = '',
    <#  GUVENLI TOKEN KANALI: token'i gecici bir dosyadan okur (kurulum betigi
        komut satirinda gecirmemesi icin). Dosya okunduktan sonra SILINIR.
        Eski kullanim (-TelegramToken) geriye donuk uyum icin duruyor. #>
    [string]$TelegramTokenFile = '',
    [string]$TunnelName = '',
    [switch]$EnableTunnelRepair,
    [switch]$KeepSleep,
    [string]$AddHoliday = '',
    [string]$RemoveHoliday = '',
    [switch]$ListHolidays,
    [switch]$Json,
    [switch]$NoJson,
    [switch]$ForceReboot,
    [switch]$RepairNetwork,
    [switch]$RepairWatch,
    [switch]$UserFallback,
    [switch]$FastProbe,
    [switch]$NetListen,
    [switch]$NetTestEvent,
    [switch]$DeadlineReboot,
    [switch]$CancelOnRecovery,
    [switch]$Version,
    [int]$Rung = 0
)

$ErrorActionPreference = 'Continue'

$LibDir = Join-Path (Split-Path -Parent (Split-Path -Parent $PSCommandPath)) 'lib'
foreach ($lib in @('Common.ps1', 'Contract.ps1')) {
    $libPath = Join-Path $LibDir $lib
    if (-not (Test-Path -LiteralPath $libPath)) { Write-Host ("KRITIK: kitaplik eksik: " + $libPath); exit 2 }
    . $libPath
}
$ScriptPath = $PSCommandPath
$VersionFile = Join-Path (Split-Path -Parent (Split-Path -Parent $ScriptPath)) 'VERSION'
$script:AppVersion = '0.0.0'
if (Test-Path -LiteralPath $VersionFile) { try { $script:AppVersion = ([System.IO.File]::ReadAllText($VersionFile)).Trim() } catch { } }
$BaseDir = Join-Path $env:ProgramData 'RemoteWatchdog'
$LogFile = Join-Path $BaseDir 'host-watchdog.log'
$LogDir = Join-Path $BaseDir 'log'
$StateFile = Join-Path $BaseDir 'host-state.json'
$ConfigFile = Join-Path $BaseDir 'config.json'
$RebootPendingFile = Join-Path $BaseDir 'reboot-pending.json'
$RebootCancelFile = Join-Path $BaseDir 'reboot-cancel.flag'
$RebootAckFile = Join-Path $BaseDir 'reboot-ack.json'
# Belge koruyucu ENGELINI bildiren dosya: reboot belge kaydedilemeden iptal edildiginde
# yazilir; panel okuyup "yine de kapat" yolunu sunar (bkz. Write-DocsBlockNotice).
$DocsBlockFile = Join-Path $BaseDir 'docs-block.json'
# Restart'i sayac surecinden bagimsiz yapan tek seferlik gorev (bkz. Start-DeadlineRebootGuard).
$DeadlineTaskName = 'RemoteHostDeadlineReboot'
$TaskName = 'RemoteHostWatchdog'
$script:Results = New-Object System.Collections.ArrayList
$script:PublicIp = $null
$global:cfg = $null
$RebootableProblems = @('Internet', 'Saat senkronu', 'Ag katmani', 'Windows RDP', 'Guc/uyku ayarlari')

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-LogColor {
    <#
        Konsol renk kurali (ayarlar sayfasinda da ayni kural):
          yesil  = stabil durum   (CHECK TAMAM)
          kirmizi= hata / sorun   (WARN, ALERT, ERROR, CHECK SORUN)
          mavi   = bilgilendirme (INFO, CHECK ATLANDI)
    #>
    param([string]$Level = 'INFO', [string]$Text = '')
    $l = ([string]$Level).ToUpperInvariant()
    if ($l -in @('WARN', 'ALERT', 'ERROR', 'FAIL')) { return 'Red' }
    if ($l -eq 'CHECK') {
        if ($Text -match 'TAMAM') { return 'Green' }
        if ($Text -match 'SORUN') { return 'Red' }
        return 'Cyan'
    }
    return 'Blue'
}

function Remove-OldLogFiles {
    <#  LogGunDays gunden eski arsivleri siler (sadece rotasyonda calisir, maliyeti dusuk). #>
    $days = 30
    try { $days = [int]$global:cfg.LogGunDays } catch { }
    if ($days -le 0) { return }
    try {
        $cut = (Get-Date).AddDays(-$days)
        foreach ($f in @(Get-ChildItem -LiteralPath $LogDir -Filter 'host-watchdog-*.log' -ErrorAction SilentlyContinue)) {
            if ($f.LastWriteTime -lt $cut) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
        }
    } catch { }
}

function Rotate-LogIfNeeded {
    <#
        Gunluk + boyut tabanli rotasyon. Eskiden her satir yaziminda TUM dosya okunup 5000
        satirda son 4000'e kirpiliyordu: 4400 satir/gun ile yalnizca ~1 gun saklaniyordu.
        Simdi dosya LogDosyaMB'yi asinca log/ klasorune gun-tarihli arsiv tasinir ve
        LogGunDays gun eskisi silinir (ayni zamanda her yazimda dosya okunmaz, log ucuzlar).
    #>
    $maxBytes = 2MB
    try { $maxBytes = [int]$global:cfg.LogDosyaMB * 1MB } catch { }
    if ($maxBytes -lt 256KB) { $maxBytes = 2MB }
    try {
        if (-not (Test-Path -LiteralPath $LogFile)) { return }
        if ((Get-Item -LiteralPath $LogFile).Length -lt $maxBytes) { return }
        if (-not (Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Force -Path $LogDir | Out-Null }
        $arch = Join-Path $LogDir ('host-watchdog-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.log')
        Move-Item -LiteralPath $LogFile -Destination $arch -Force -ErrorAction Stop
        Remove-OldLogFiles
    } catch { }
}

function Test-DiskSpace {
    <#
        DISK DOLULUK KORUMASI. Log rotasyonu var ama ana diskin bos alani HICBIR denetlenmiyordu.
        Disk %100 doldugunda Add-Content / Set-Content sessizce basarisiz olur: log yazimi,
        last-run.json ve host-state.json yazilamaz -> watchdog "sessizce olu" hale gelir
        (bulgular state'e yazilamaz, panel veri gormez) ve restart butcesi bozulur.
        Yalnizca UYARI uretir, hicbir seyi SILLMEZ (veri kaybi riski olmasin diye).
        Esik: Varsayilan 500 MB altinda "kritik", 2000 MB altinda "uyari".
    #>
    $minCritical = 500MB
    $diskAyar = 500
    try { if (Test-RwConfigKey $global:cfg 'DiskUyariMB') { $diskAyar = [int]$global:cfg['DiskUyariMB'] } } catch { }
    # 0 = kontrol tamamen kapali (panel basligiyla ayni davranis). Pozitif ama cok
    # kucuk degerler yanlislikla her dongude uyari uretmesin diye 50 MB taban.
    if ($diskAyar -le 0) { return }
    $minCritical = [int64]$diskAyar * 1MB
    if ($minCritical -lt 50MB) { $minCritical = 50MB }
    try {
        $root = [IO.Path]::GetPathRoot($BaseDir)
        if (-not $root) { $root = 'C:\' }
        $s = Get-CimInstance -ClassName Win32_LogicalDisk -Filter ("DeviceID='" + $root.TrimEnd('\') + "'") -ErrorAction Stop
        if (-not $s -or $null -eq $s.FreeSpace) { return }
        $free = [int64]$s.FreeSpace
        if ($free -ge $minCritical) { $script:DiskUyariAt = ''; return }
        # Disk gercekten dolu: bir kez uyari ver, her dongude spam yapma.
        # NOT: $free bayt cinsindendir; esik de bayt olmali (eski kod MB degerini
        # baytla karsilastirdigi icin uyari neredeyse hic tetiklenmiyordu).
        $uyariBytes = [int64]$minCritical * 4
        if ($free -ge $uyariBytes) { return }
        $anahtar = 'disk-dolu'
        if ($script:DiskUyariAt -ne $anahtar) {
            $script:DiskUyariAt = $anahtar
            Write-Log 'ALERT' ('DISK ALANI YETERSIZ: ' + [int][math]::Round(($free / 1MB)) + ' MB bos. Log/state yazimi basarisiz olabilir; butce ve gecmis kayitlar kaybolur. En eski log arsivlerini silin.')
        }
    } catch { }
}

function Write-Log {
    param([string]$Level = 'INFO', [string]$Message)
    $line = '{0} [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level.ToUpperInvariant(), $Message
    try {
        if (-not (Test-Path -LiteralPath $BaseDir)) { New-Item -ItemType Directory -Force -Path $BaseDir | Out-Null }
        Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
        Rotate-LogIfNeeded
    } catch { }
    # Konsol yazimi AYRI korumali: gizli SYSTEM gorevinde konsol/host destegi kesilirse
    # Write-Host firlatir ve cagiran (orn. geri sayim dongusu) sessizce cokup giderdi.
    # Dosya satiri zaten yazildi; konsol basarisizsa sorun degil. Dosya yazimi
    # basarisiz olsa bile konsol gosterilmeli -> AYRI try (tek try'da ilk hata ikisini de
    # dusururdu).
    try { Write-Host $line -ForegroundColor (Get-LogColor -Level $Level -Text $Message) } catch { }
}

function Get-Config {
    $cfg = [ordered]@{
        FixRdp = $true
        FixCrd = $true
        FixClock = $true
        FixNetwork = $true
        NetMaxRepairRung = 4
        ServerMode = $true
        DisableHibernation = $true
        DisableFastStartup = $true
        ServiceAutoStart = $true
        ServiceCrashRecovery = $true
        <# HIZLI TESPIT, SON CARE RESTART: ilk tam dongude reboot'siz merdiven 1-4
           (DNS/ARP -> fiziksel NIC -> servisler -> DHCP renew) tamamlanir; yalnizca
           kurtulmazsa son kontrol + cift dogrulama + geri sayimdan sonra reboot edilir.
           0 dk minimum, karar vermeyi bekletmez; onarim kademelerini atlamaz. #>
        RebootAfterFailedCycles = 1
        RebootDelaySeconds = 30
        MaxRestartsPerDay = 3
        RebootCooldownMinutes = 2
        HealthyMinutesToReset = 30
        RebootSkipIfUnregistered = $true
        MinUptimeMinutes = 3
        MinOutageMinutes = 0
        OfficeSaveBeforeReboot = $true
        OfficeSaveTimeoutSeconds = 60
        OfficeAbortRebootIfStillOpen = $true
        OfficeAbortRebootIfUnsaved = $true
        RestartPolicy = 'blackout'
        BlackoutEnabled = $true
        BlackoutStart = 18
        BlackoutEnd = 8
        BlackoutNights = @('Pzt', 'Sal', 'Car', 'Per', 'Cum', 'Cmt', 'Paz')
        BlackoutFullDays = @('Cmt', 'Paz')
        HolidayMode = 'full'
        Holidays = @()
        HolidaysFile = ''
        NotifyRepeatHours = 4
        <#  Zamanlanmis gorevin calisma araligi. Daha once Get-Config'de YER ALMIYORDU;
            Install-Watchdog yalnizca tetikleyiciye yaziyordu, bu yuzden burasi bos/null
            kaliyordu ve ayar degeri config.json'da duruyorsa ancak o zaman goruluyordu.
            Artik varsayilan burada ve Install-Watchdog karari buraya da yaziyor; boylece
            Test-SystemWatchdogActive esigi ve Get-FullCycleBackoffMinutes null'a dusmuyor. #>
        IntervalMinutes = 5
        SesliBildirim = $true
        SesliBildirimEdge = $true
        EkranMesaji = $true
        LogGunDays = 30
        LogDosyaMB = 2
        DiskUyariMB = 500
        SesEfektleri = $true
        SesEfektleriVolume = 80
        ForceRestartAlways = $false
        ForceRestartUntil = ''
        CrdRestartAfterHours = 0
        CrdSignalPorts = @(443, 5222, 5223, 19302, 19303, 8443, 4433)
        CrdNoConnRestartCycles = 3
        PanelRepair = $true
        PanelScriptName = 'RemoteWatchdogPanel.ps1'
        TunnelRepair = $false
        TunnelName = 'uzak-pc'
        HeartbeatUrl = ''
        HeartbeatFailPath = '/fail'
        TelegramToken = ''
        TelegramChatId = ''
        AlertRepeatHours = 12
    }
    if (Test-Path -LiteralPath $ConfigFile) {
        try {
            $saved = Get-Content -LiteralPath $ConfigFile -Raw | ConvertFrom-Json
            foreach ($k in @($cfg.Keys)) { if ($saved.PSObject.Properties.Name -contains $k) { $cfg[$k] = $saved.$k } }
        } catch { }
    }
    # Winsock/IP catalog reset reboot gerektirir; reboot'siz onarim akisi yalnizca
    # 1-4 kademelerini destekler. Eski config'ten 5 veya ustu gelirse kes.
    try { $cfg.NetMaxRepairRung = [math]::Min(4, [math]::Max(1, [int]$cfg.NetMaxRepairRung)) } catch { $cfg.NetMaxRepairRung = 4 }
    # Gizli alanlari COZ: config.json'da "dpapi:..." olarak saklanir, ama cagiran kod
    # ($cfg.TelegramToken) duz metin gorur -> Telegram cagrisi hic degismez.
    $null = Unprotect-RwSecretInObject -Obj $cfg
    return $cfg
}

function Save-Config {
    param($Cfg)
    if (-not (Test-Path -LiteralPath $BaseDir)) { New-Item -ItemType Directory -Force -Path $BaseDir | Out-Null }
    # GIZLI: yazmadan once sifrele. Kopyala-yapistir ile duz metin sizmasin.
    $kopye = [ordered]@{}
    foreach ($k in @($Cfg.Keys)) { $kopye[$k] = $Cfg[$k] }
    $null = Protect-RwSecretInObject -Obj $kopye
    $kopye | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $ConfigFile -Encoding UTF8
}

function Get-State {
    $s = [pscustomobject]@{
        ConsecutiveFailures = 0
        CrdNoConnCycles = 0
        NetRepairRung = 0
        NetResetPendingReboot = 0
        RebootsUtc = @()
        LastBootUtc = ''
        PendingRebootUtc = ''
        LastHealthyUtc = ''
        AlertKey = ''
        AlertUtc = ''
        LastOkUtc = ''
        LastUserNotifyUtc = ''
        LastNotifyKey = ''
        LastRebootAnnounceUtc = ''
        OutageStartUtc = ''
        BreakerKey = ''
        LastOutageReport = ''
        LastDailyReport = ''
        LastDailyReportAt = ''
        LastDailyReportEnd = ''
        LastDailySummary = ''
        LastMonthlyReport = ''
        LastMonthlyReportAt = ''
        LastMonthlySummary = ''
    }
    if (Test-Path -LiteralPath $StateFile) {
        try {
            $raw = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
            foreach ($p in $raw.PSObject.Properties) { if ($s.PSObject.Properties.Name -contains $p.Name) { $s.($p.Name) = $p.Value } }
        } catch { }
    }
    return $s
}

function Save-State {
    param($State)
    for ($i = 1; $i -le 3; $i++) {
        try {
            $State | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $StateFile -Encoding UTF8
            break
        } catch {
            if ($i -lt 3) { Start-Sleep -Milliseconds 200 }
        }
    }
}

function Invoke-StateUpdate {
    <#
        Durumu "oku -> degistir -> yaz" tek seferde yapar.
        Neden sart: daha once fonksiyonlar $state = Get-State ile bir kopya alip sonra
        Save-State $state ile geri yaziyordu. Arada baska bir fonksiyon (orn. kullanici
        bildirimi) LastUserNotifyUtc'yi kaydediyorsa, elde tutulan ESKI kopya onu
        geri aliyordu; "4 saatte bir tekrar et" kisiti bu yuzden hic calismiyor ve
        mesaj kutusu her dongude yeniden basiliyordu.
    #>
    param([scriptblock]$Mutate)
    $s = Get-State
    if ($Mutate) { $null = & $Mutate $s }
    Save-State $s
    return $s
}

$script:HostLockDepth = @{}
$script:HostLockStream = @{}

function Open-HostLock {
    <#
        Kilit dosyasini PAYLASIMSIZ acar: ayni anda sadece bir surec yazabilir.
        Neden mutex degil: 'Global\' adli mutex'i acmak yetkiye baglidir ve acilamazsa
        hata yutulur; o durumda iki dongu AYNI ANDA calisir. 21.10 21:43'te uc dongu
        ayni anda kostu: ayni acilis iki kez "makine yeniden acildi" olarak yazildi
        (gunluk raporda tek restart iki gorunuyordu), durum sayaci iki kez artti ve
        onarim kademeleri iki kez uygulandi. Dosya kilidi (FileShare.None) yetkiden
        bagimsizdir ve oturumlar arasi gecerlidir.
        Doner: @{ Locked=<bool>; Held=<bool>; Stream=<FileStream> }
          Locked  -> kilit alindi (Stream'i kapatmak borcunuz)
          Held   -> baska bir surec kilidi tutuyor
          Locked=false, Held=false -> kilit acilamadi (izin vb.): kilitsiz devam et
    #>
    param([string]$Name = 'host')
    $path = Join-Path $BaseDir ('.lock-' + $Name)
    $fs = $null
    try {
        if (-not (Test-Path -LiteralPath $BaseDir)) { New-Item -ItemType Directory -Force -Path $BaseDir | Out-Null }
        $fs = New-Object System.IO.FileStream($path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        return [pscustomobject]@{ Locked = $true; Held = $false; Stream = $fs }
    } catch {
        if ($fs) { try { $fs.Dispose() } catch { } }
        # Paylasim ihlali (ERROR_SHARING_VIOLATION = 32) -> baska bir surec tutuyor.
        # New-Object ctor hatasini MethodInvocationException'a sarar; gercek Win32
        # kodu ic hatanin HResult'inde durur.
        $code = 0
        $ex = $_.Exception
        while ($ex -and $code -ne 32) {
            try { $code = ([int]$ex.HResult) -band 0xFFFF } catch { $code = 0 }
            $ex = $ex.InnerException
        }
        if ($code -eq 32) { return [pscustomobject]@{ Locked = $false; Held = $true; Stream = $null } }
        return [pscustomobject]@{ Locked = $false; Held = $false; Stream = $null }
    }
}

function Enter-HostLock {
    <#
        Kilidi al; baska bir surecte tutuluyorsa TimeoutMs kadar bekler.
        $true donerse kilit sende (Exit-HostLock ile birak), $false ise baska yerde.
        Ayni surec icinde yeniden girilebilir (her ada ayri sayac).
    #>
    param([string]$Name = 'host', [int]$TimeoutMs = 0)
    if (-not $script:HostLockDepth) { $script:HostLockDepth = @{} }
    if (-not $script:HostLockStream) { $script:HostLockStream = @{} }
    if ($script:HostLockDepth.ContainsKey($Name)) {
        $script:HostLockDepth[$Name] = [int]$script:HostLockDepth[$Name] + 1
        return $true
    }
    $deadline = (Get-Date).AddMilliseconds([Math]::Max(0, $TimeoutMs))
    while ($true) {
        $r = Open-HostLock -Name $Name
        if ($r.Locked) {
            $script:HostLockDepth[$Name] = 1
            $script:HostLockStream[$Name] = $r.Stream
            return $true
        }
        # Kilit dosyasi acilamadi ama baskasi de tutmuyor (izin vb.): kilitsiz devam et.
        # Yoksa watchdog tamamen durur; bu durumda tekillik rapor tarafinda korunur.
        if (-not $r.Held) { return $true }
        if ((Get-Date) -ge $deadline) { return $false }
        Start-Sleep -Milliseconds 100
    }
}

function Exit-HostLock {
    param([string]$Name = 'host')
    if (-not $script:HostLockDepth) { $script:HostLockDepth = @{} }
    if (-not $script:HostLockStream) { $script:HostLockStream = @{} }
    if ($script:HostLockDepth.ContainsKey($Name)) {
        $d = [int]$script:HostLockDepth[$Name]
        if ($d -gt 1) { $script:HostLockDepth[$Name] = $d - 1; return }
        $script:HostLockDepth.Remove($Name)
    }
    if ($script:HostLockStream.ContainsKey($Name)) {
        $s = $script:HostLockStream[$Name]
        $script:HostLockStream.Remove($Name)
        try { $s.Dispose() } catch { }
    }
}

function Add-Result {
    param([string]$Name, [bool]$Ok, [string]$Detail = '', [string]$Repair = '', [bool]$Skipped = $false, [hashtable]$Metrics = @{})
    [void]$script:Results.Add([pscustomobject]@{ Name = $Name; Ok = $Ok; Skipped = $Skipped; Detail = $Detail; Repair = $Repair; Metrics = $Metrics })
    $tag = if ($Skipped) { 'ATLANDI ' } elseif ($Ok) { 'TAMAM    ' } else { 'SORUN    ' }
    Write-Log 'CHECK' ('{0} {1} | {2}{3}' -f $tag, $Name, $Detail, $(if ($Repair) { ' | onarim: ' + $Repair } else { '' }))
}

function Invoke-Probe {
    param([string]$Url, [int]$TimeoutSec = 10, [string]$Method = 'GET')
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $r = Invoke-WebRequest -Uri $Url -Method $Method -TimeoutSec $TimeoutSec -UseBasicParsing -ErrorAction Stop
        $sw.Stop()
        return [pscustomobject]@{ Ok = $true; Status = [int]$r.StatusCode; Raw = $r; Error = ''; Ms = [int]$sw.ElapsedMilliseconds }
    } catch {
        $sw.Stop()
        $code = $null
        if ($_.Exception.Response) { try { $code = [int]$_.Exception.Response.StatusCode } catch { } }
        return [pscustomobject]@{ Ok = $false; Status = $code; Raw = $null; Error = $_.Exception.Message; Ms = [int]$sw.ElapsedMilliseconds }
    }
}

function Get-TcpMs {
    param([string]$HostName, [int]$Port = 443, [int]$TimeoutMs = 3000)
    $c = New-Object System.Net.Sockets.TcpClient
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $iar = $c.BeginConnect($HostName, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return -1 }
        $c.EndConnect($iar)
        $sw.Stop()
        return [int]$sw.ElapsedMilliseconds
    } catch { return -1 } finally { try { $c.Close() } catch { } }
}

function Test-InternetFast {
    <#
        DETERMINISTIK ve HIZLI internet kontrolu. Neden ayri fonksiyon:
        Invoke-Probe (Invoke-WebRequest) asilir zaman asiminda DNS cozumlemesinde
        takilabiliyor; bu da restart geri sayim dongusunu olduruyordu (dongu yarida
        kayboluyor, shutdown.exe hic cagrilmamiyor oluyordu).
        Burada yalnizca TCP/443 dogrudan IP adresine ve mtalk.google.com'a bakilir;
        Get-TcpMs sert zaman asimi koyar, yani islem ASLA takilmaz.
    #>
    param([int]$TimeoutMs = 3500)
    foreach ($hedef in @(@('1.1.1.1', 443), @('8.8.8.8', 443), @('mtalk.google.com', 443))) {
        if ((Get-TcpMs -HostName $hedef[0] -Port $hedef[1] -TimeoutMs $TimeoutMs) -ge 0) { return $true }
    }
    return $false
}

function Get-PowerSettingAcIndex {
    param([string[]]$AliasPath)
    $out = (powercfg /query SCHEME_CURRENT @AliasPath 2>&1 | Out-String)
    $m = [regex]::Match($out, '(?i)0x([0-9a-f]{8})')
    if ($m.Success) { return [convert]::ToInt32($m.Groups[1].Value, 16) }
    return $null
}

function Get-UptimeMinutes {
    $boot = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime
    if (-not $boot) { return 999999 }
    return [math]::Round(((Get-Date) - $boot).TotalMinutes, 0)
}

function Get-CrdHostConfigPath {
    $fallback = 'C:\ProgramData\Google\Chrome Remote Desktop\host.json'
    try {
        $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='chromoting'" -ErrorAction Stop
        if ($svc -and $svc.PathName -match '--host-config="?([^";]+)"?') { return $matches[1].Trim() }
    } catch { }
    return $fallback
}

function Get-CrdDaemon {
    return @(Get-Process -Name 'remoting_host', 'remoting_start_host' -ErrorAction SilentlyContinue)
}

function Get-CrdActiveSession {
    return @(Get-Process -Name 'remoting_desktop' -ErrorAction SilentlyContinue).Count -gt 0
}

function Get-CrdSignalConnections {
    param([int[]]$Ports)
    $pids = @((Get-Process -Name 'remoting_host', 'remoting_start_host', 'remoting_desktop' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id))
    if ($pids.Count -eq 0) { return 0 }
    $count = 0
    try { $ns = netstat -ano -p tcp 2>&1 } catch { return 0 }
    foreach ($line in $ns) {
        if ($line -match '^\s*TCP\s+\S+\s+(\S+):(\d+)\s+(\S+)\s+(\d+)\s*$') {
            if ($matches[3] -eq 'ESTABLISHED' -and ($Ports -contains [int]$matches[2]) -and ($pids -contains [int]$matches[4])) { $count++ }
        }
    }
    return $count
}

function Test-Internet {
    $r = Invoke-Probe -Url 'https://www.google.com/generate_204' -TimeoutSec 8
    $mtalkMs = Get-TcpMs -HostName 'mtalk.google.com' -Port 443
    $mtalk = ($mtalkMs -ge 0)
    $ok = $r.Ok -and $mtalk
    $m = [ordered]@{ google204 = $(if ($r.Ok) { $r.Status } else { 'hata' }); google204ms = $r.Ms; mtalk443 = $(if ($mtalk) { 'acik' } else { 'kapali' }); mtalk443ms = $mtalkMs }
    Add-Result 'Internet' $ok ('google204=' + $(if ($r.Ok) { $r.Status } else { 'HATA' }) + ' (' + $r.Ms + 'ms), mtalk:443=' + $(if ($mtalk) { 'acik/' + $mtalkMs + 'ms' } else { 'KAPALI' })) $(if ($ok) { '' } else { 'ag yok; CRD kayit olamaz' }) $false $m
    return $ok
}

function Test-Clock {
    $r = Invoke-Probe -Url 'https://www.google.com/generate_204' -TimeoutSec 8
    $offset = $null
    if ($r.Ok -and $r.Raw) {
        try { $offset = [math]::Round(([DateTimeOffset]::UtcNow - [DateTimeOffset]::Parse([string]$r.Raw.Headers['Date']).ToUniversalTime()).TotalSeconds) } catch { }
    }
    if ($null -eq $offset) { Add-Result 'Saat senkronu' $true 'sunucu saati okunamadi' '' $true; return }
    $ok = [math]::Abs($offset) -le 120
    $repair = ''
    if (-not $ok -and $global:cfg.FixClock -and (Test-Admin) -and -not $Check) {
        w32tm /resync /force 2>&1 | Out-Null
        Start-Sleep -Seconds 2
        $repair = 'w32tm /resync'
    }
    Add-Result 'Saat senkronu' $ok ('ofset=' + $offset + 'sn') $repair
}

function Test-TcpPortFast {
    param([string]$HostName, [int]$Port = 443, [int]$TimeoutMs = 3000)
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $c.BeginConnect($HostName, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $c.EndConnect($iar)
        return $true
    } catch { return $false } finally { try { $c.Close() } catch { } }
}

function Get-NetworkHealth {
    $h = [ordered]@{ Ip = $false; Dns = $false; Https = $false; Signal = $false; Dhcp = $false; TimeWait = 0; Link = ''; IpMs = -1; IpHost = ''; SignalMs = -1; HttpsMs = -1; DnsMs = -1 }
    foreach ($probeIp in @('9.9.9.9', '1.1.1.1', '8.8.8.8')) {
        $ms = Get-TcpMs -HostName $probeIp -Port 443 -TimeoutMs 3000
        if ($ms -ge 0) { $h.IpMs = $ms; $h.IpHost = $probeIp; break }
    }
    $h.Ip = ($h.IpMs -ge 0)
    $h.SignalMs = Get-TcpMs -HostName 'mtalk.google.com' -Port 443 -TimeoutMs 3000
    $h.Signal = ($h.SignalMs -ge 0)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { $h.Dns = [bool](Resolve-DnsName -Name 'remotedesktop.google.com' -Type A -DnsOnly -QuickTimeout -ErrorAction Stop | Where-Object { $_.IPAddress }) } catch { }
    $sw.Stop(); $h.DnsMs = [int]$sw.ElapsedMilliseconds
    $r = Invoke-Probe -Url 'https://www.google.com/generate_204' -TimeoutSec 6
    $h.Https = $r.Ok
    $h.HttpsMs = $r.Ms
    try { $h.Dhcp = @((Get-NetIPInterface -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.ConnectionState -eq 'Connected' -and $_.Dhcp -eq 'Enabled' })).Count -gt 0 } catch { }
    try {
        $ano = @(netstat -ano -p tcp 2>&1)
        $h.TimeWait = @($ano | Where-Object { $_ -match '(?i)\bTIME_WAIT\b' }).Count
    } catch { }
    try { $h.Link = (@(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' } | ForEach-Object { $_.Name }) -join ',') } catch { }
    return [pscustomobject]$h
}

function Get-DefaultGatewayIp {
    <#  Varsayilan IPv4 gateway (hizli, yalnizca yerel sorgu). #>
    try {
        $r = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Where-Object { $_.NextHop -and $_.NextHop -ne '0.0.0.0' } | Sort-Object RouteMetric | Select-Object -First 1
        if ($r) { return [string]$r.NextHop }
    } catch { }
    try {
        $c = Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.IPv4DefaultGateway } | Select-Object -First 1
        if ($c) { return [string]@($c.IPv4DefaultGateway.NextHop)[0] }
    } catch { }
    return ''
}

function Get-NetworkInfoSnapshot {
    <#
        Gunluk raporun "Ag bilgileri" bolumu icin ANLIK ag envanteri.
        Yalnizca YEREL ve UCUZ sorgular yapar (internet probe YOK); dis hat
        durumu zaten kontrol dongusunde olculuyor.
        Amac: raporun "bu makine hangi agda?" sorusunu tek bakista cevaplamak.
    #>
    $snap = [ordered]@{
        collectedAt = (Get-Date).ToString('o')
        publicIp = ''; localIp = ''; localAlias = ''; localMac = ''; linkSpeed = ''
        gateway = ''; dnsServers = @(); adapters = @(); activeAdapter = ''
        dhcpEnabled = $false; dhcpServer = ''; leaseObtained = ''; leaseExpires = ''
    }
    try { if ($script:PublicIp) { $snap.publicIp = [string]$script:PublicIp } } catch { }
    try { $snap.gateway = [string](Get-DefaultGatewayIp) } catch { }
    $adapters = @()
    try {
        foreach ($a in @(Get-NetAdapter -ErrorAction SilentlyContinue)) {
            $adapters += [ordered]@{
                name = [string]$a.Name; status = [string]$a.Status; speed = [string]$a.LinkSpeed
                mac = [string]$a.MacAddress; ifIndex = [int]$a.ifIndex; physical = [bool]$a.HardwareInterface
            }
        }
    } catch { }
    $snap.adapters = @($adapters)
    # Varsayilan rotanin arayuzu: once fiziksel default route, yoksa ilk "Up" adaptor.
    $ifIndex = 0
    try { $ifIndex = [int](Get-DefaultRouteIfIndex) } catch { }
    if ($ifIndex -le 0) {
        try {
            $up = @($adapters | Where-Object { $_.status -eq 'Up' -and $_.ifIndex -gt 0 })
            if ($up.Count) { $ifIndex = [int]$up[0].ifIndex }
        } catch { }
    }
    $local = $null
    try {
        $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -and $_.IPAddress -notlike '169.254.*' })
        if ($ifIndex -gt 0) {
            $hit = @($ips | Where-Object { [int]$_.InterfaceIndex -eq $ifIndex })
            if ($hit.Count) { $local = $hit[0] }
        }
        if (-not $local -and $ips.Count) { $local = $ips[0] }
    } catch { }
    if ($local) {
        try { $snap.localIp = [string]$local.IPAddress } catch { }
        try { $snap.localAlias = [string]$local.InterfaceAlias } catch { }
        try { $snap.localMac = [string]$local.LinkLayerAddress } catch { }
    }
    try {
        $act = @($adapters | Where-Object { [int]$_.ifIndex -eq $ifIndex -and $_.status -eq 'Up' })
        if ($act.Count) {
            $snap.activeAdapter = [string]$act[0].name
            $snap.linkSpeed = [string]$act[0].speed
            if (-not $snap.localMac) { $snap.localMac = [string]$act[0].mac }
        }
    } catch { }
    try {
        $snap.dnsServers = @((Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                ForEach-Object { $_.ServerAddresses } | Where-Object { $_ }) | Select-Object -Unique)
    } catch { }
    try {
        $snap.dhcpEnabled = @((Get-NetIPInterface -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                    Where-Object { $_.ConnectionState -eq 'Connected' -and $_.Dhcp -eq 'Enabled' })).Count -gt 0
    } catch { }
    try {
        $nc = Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=True and DHCPEnabled=True' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($nc) {
            $snap.dhcpServer = [string]$nc.DHCPServer
            $snap.leaseObtained = [string]$nc.DHCPLeaseObtained
            $snap.leaseExpires = [string]$nc.DHCPLeaseExpires
        }
    } catch { }
    # WMI tarihleri yerel/ABD biciminde gelir; raporda dd.MM.yyyy HH:mm gorunmesi icin duzelt.
    foreach ($k in @('leaseObtained', 'leaseExpires')) {
        $raw = [string]$snap[$k]
        if (-not $raw) { continue }
        try {
            $parsed = [datetime]::Parse($raw, [Globalization.CultureInfo]::InvariantCulture)
            $snap[$k] = $parsed.ToString('dd.MM.yyyy HH:mm')
        } catch { }
    }
    return [pscustomobject]$snap
}

function Get-DefaultRouteIfIndex {
    <#
        Varsayilan rotanin FIZIKSEL arayuz indexi. Sanal/VPN adaptoru default route
        olarak gorunse bile sadece fiziksel NIC'lere ait rotalardan secim yapilir.
        Fiziksel default interface saptanamazsa 0 doner; rastgele NIC kapatilmaz.
    #>
    try {
        $physical = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.HardwareInterface -and $_.Status -eq 'Up' })
        if ($physical.Count -eq 0) { return 0 }
        $physicalIndices = @($physical | ForEach-Object { [int]$_.ifIndex })
        $routes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
                Where-Object { $_.NextHop -and $_.NextHop -ne '0.0.0.0' } | Sort-Object RouteMetric, InterfaceMetric)
        foreach ($r in $routes) {
            if ($physicalIndices -contains [int]$r.InterfaceIndex) { return [int]$r.InterfaceIndex }
        }
    } catch { }
    return 0
}

function Get-DefaultPhysicalAdapter {
    <#
        Varsayilan FIZIKSEL adaptör (basitçe yenilenecek olan). Önce default route'a
        sahip 'Up' adaptörü döner. Yoksa — NIC disabled/down iken ag var ama route
        yoktur — herhangi bir fiziksel adaptörü döner ki böylece onu YENIDEN ACABILIRIZ.
        Sanal/VPN adaptorleri asla hedeflenmez. Bulunamazsa $null.
    #>
    try {
        $physical = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.HardwareInterface })
        if ($physical.Count -eq 0) { return $null }
        $up = @($physical | Where-Object { $_.Status -eq 'Up' })
        if ($up.Count -gt 0) {
            $idx = Get-DefaultRouteIfIndex
            if ($idx -gt 0) { $hit = @($up | Where-Object { [int]$_.ifIndex -eq $idx } | Select-Object -First 1); if ($hit) { return ($hit | Select-Object -First 1) } }
            return ($up | Select-Object -First 1)
        }
        return ($physical | Select-Object -First 1)
    } catch { return $null }
}

function Test-FastPing {
    <#  Tek paket, sert zaman asimli ping (kurumsal gateway'ler ICMP kapatabilir; yokluk tek basina hukumsuzdur, ARP ile birlikte okunur). #>
    param([string]$Ip, [int]$TimeoutMs = 1000)
    if (-not $Ip) { return $false }
    try {
        $p = New-Object System.Net.NetworkInformation.Ping
        try { $r = $p.Send($Ip, $TimeoutMs); return ($r.Status -eq 'Success') } catch { return $false } finally { try { $p.Dispose() } catch { } }
    } catch { return $false }
}

function Get-OutageClass {
    <#
        Kesintiyi YEREL / YUKARI olarak hizli siniflar. Yalnizca YEREL ve HIZLI sorgu
        kullanir; dis internete prob YOK (disarinin kopuk oldugu zaten biliniyor).
        Donus: local-link | local-dhcp | local-segment | upstream | unknown.
        Amac: "lokal servis mi, ag mi?" sorusunu rapora ve onarim sirasina yazmak.
    #>
    param([bool]$ExternalDown = $true)
    $linkUp = $false
    $ifNames = @()
    try {
        $ups = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
        if ($ups.Count -gt 0) { $linkUp = $true; $ifNames = @($ups | ForEach-Object { $_.Name }) }
    } catch { }
    if (-not $linkUp) { return [pscustomobject]@{ Class = 'local-link'; Detail = 'hicbir adaptor Up degil (kablo/adaptor/surucu)'; Link = ''; Dhcp = $false; Gateway = ''; GatewayAlive = $false } }
    $dhcpOk = $false
    try { $dhcpOk = @((Get-NetIPInterface -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.ConnectionState -eq 'Connected' -and $_.Dhcp -eq 'Enabled' })).Count -gt 0 } catch { }
    if (-not $dhcpOk) { return [pscustomobject]@{ Class = 'local-dhcp'; Detail = 'bagli DHCP arayuzu yok (DHCP sunucusu/adaptor)'; Link = ($ifNames -join ','); Dhcp = $false; Gateway = ''; GatewayAlive = $false } }
    $gw = ''
    try { $gw = Get-DefaultGatewayIp } catch { }
    if (-not $gw) { return [pscustomobject]@{ Class = 'local-segment'; Detail = 'varsayilan gateway yok (rota kayip)'; Link = ($ifNames -join ','); Dhcp = $true; Gateway = ''; GatewayAlive = $false } }
    # Gateway canli mi? ARP + 1 sn ping. (Kurumsal gateway'ler ICMP kapatabilir; o yuzden ARP da sayilir.)
    $gwAlive = $false
    try { if ([bool](Get-NetNeighbor -IPAddress $gw -ErrorAction SilentlyContinue)) { $gwAlive = $true } } catch { }
    if (-not $gwAlive) {
        try {
            $pg = New-Object System.Net.NetworkInformation.Ping
            try { $pr = $pg.Send($gw, 1000); if ($pr.Status -eq 'Success') { $gwAlive = $true } } catch { }
            try { $pg.Dispose() } catch { }
        } catch { }
    }
    if (-not $gwAlive) { return [pscustomobject]@{ Class = 'local-segment'; Detail = ('gateway (' + $gw + ') ARP/ping yanitsiz; yerel segment, switch portu ya da NAC'); Link = ($ifNames -join ','); Dhcp = $true; Gateway = $gw; GatewayAlive = $false } }
    if ($ExternalDown) { return [pscustomobject]@{ Class = 'upstream'; Detail = ('gateway (' + $gw + ') canli ama dis hat kopuk; firewall/ISS/yukari ag ya da kurumsal bakim'); Link = ($ifNames -join ','); Dhcp = $true; Gateway = $gw; GatewayAlive = $true } }
    return [pscustomobject]@{ Class = 'unknown'; Detail = 'yerel segment saglikli, dis durum belirsiz'; Link = ($ifNames -join ','); Dhcp = $true; Gateway = $gw; GatewayAlive = $true }
}

function Write-OutageReport {
    <#
        Kesinti sonrasi detayli diagnostik raporu. HIZLI ve REBOOT'U GECIKTIRMEZ:
        dongude ZATEN olculmus sonuclari ($script:Results) + yalnizca YEREL/ucuz sorgulari
        kullanir; dis internete TEK hizli dogrulama (1.1.1.1:443, 1.2 sn) disinda prob YOK.
        Cikti: diag\outage-<ts>.json + .md (insan ozeti, BT ile paylasilabilir).
        En fazla 20 rapor tutulur, eskiler budanir. Yolu host-state.json'a
        (LastOutageReport) yazar; last-run.json'a da tasinir, panel gosterir.
    #>
    param([string]$Phase = 'pre-reboot', $Burst = $null)
    try {
        $cfg = $global:cfg
        $state = Get-State
        $dir = Join-Path $BaseDir 'diag'
        try { if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null } } catch { return '' }
        $ts = (Get-Date).ToString('yyyyMMdd-HHmmss')
        <#
            TEKRAR ONLEME: ayni kesintide her reboot degerlendirmesi yeni rapor acmasin
            (13 Eki 01:39-01:50 arasi 11 dk'da 12 rapor birikti). Acik (kurtulusu
            islenmemis) ve 15 dk'dan taze bir rapor varsa YENISINI acmak yerine onu
            GUNCELLE (en guncel olcumlerle uzerine yazilir).
        #>
        $reuseBase = ''
        $updateCount = 0
        try {
            $openRep = @(Get-ChildItem -LiteralPath $dir -Filter 'outage-*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
            if ($openRep -and $openRep.Count -gt 0) {
                $oj = $null
                try { $oj = Get-Content -LiteralPath $openRep[0].FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
                if ($oj -and -not ([string]$oj.recoveredAt)) {
                    $ageMin = 999
                    try { $ageMin = ((Get-Date) - $openRep[0].LastWriteTime).TotalMinutes } catch { }
                    # AYNI kesinti mi? Anahtar OutageStartUtc: farkli bir kesinti yanlislikla
                    # eski (kapanmamis, orn. reboot sirasinda orphan kalan) rapora baglanmasin.
                    # OutageStartUtc bilinmiyorsa yalnizca 15 dk penceresi yeter.
                    $sameOutage = $true
                    $cur = [string]$state.OutageStartUtc
                    $old = [string]$oj.outageStartUtc
                    if ($cur -and $old) { $sameOutage = ($cur -eq $old) }
                    if ($sameOutage -and $ageMin -lt 15) {
                        $reuseBase = [System.IO.Path]::Combine($dir, [System.IO.Path]::GetFileNameWithoutExtension($openRep[0].FullName))
                        try { $updateCount = [int]$oj.updateCount + 1 } catch { $updateCount = 1 }
                    }
                }
            }
        } catch { }
        $cls = $null
        try { $cls = Get-OutageClass -ExternalDown $true } catch { $cls = $null }
        $extMs = -1
        try { $extMs = Get-TcpMs -HostName '1.1.1.1' -Port 443 -TimeoutMs 1200 } catch { }
        $ifaces = @()
        try {
            foreach ($a in @(Get-NetAdapter -ErrorAction SilentlyContinue)) {
                $ifaces += [ordered]@{ name = [string]$a.Name; status = [string]$a.Status; speed = [string]$a.LinkSpeed; mac = [string]$a.MacAddress; ifIndex = [int]$a.ifIndex }
            }
        } catch { }
        $dnsSrv = @()
        try { $dnsSrv = @((Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.ServerAddresses } | Where-Object { $_ }) | Select-Object -Unique) } catch { }
        $gw = ''
        try { $gw = Get-DefaultGatewayIp } catch { }
        $lease = [ordered]@{ obtained = ''; expires = '' }
        try {
            $nc = Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=True' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($nc) { $lease.obtained = [string]$nc.DHCPLeaseObtained; $lease.expires = [string]$nc.DHCPLeaseExpires }
        } catch { }
        <#
            Adli kanit (kesinti ANINDA, reboot oncesi): DHCP sunucusuna ve kurum DNS'ine
            erisim + ilk birkac hop. Amac: "firewall oturumu mu dustu, ISS mi, modem mi?"
            sorusunu reboot'tan once cevaplamak. Hepsi kisa zaman asimli (ping 1 sn,
            traceroute hop basi 0.8 sn, en fazla 3 hop); toplam ~5 sn'yi gecmez.
        #>
        $dhcpSrv = ''
        try {
            $nc2 = Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=True and DHCPEnabled=True' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($nc2 -and $nc2.DHCPServer) { $dhcpSrv = [string]$nc2.DHCPServer }
        } catch { }
        $dhcpAlive = $false
        if ($dhcpSrv) { try { $dhcpAlive = Test-FastPing -Ip $dhcpSrv -TimeoutMs 1000 } catch { } }
        $corpDns = ''
        try {
            $priv = @((Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.ServerAddresses } | Where-Object { $_ }) | Select-Object -Unique | Where-Object { $_ -match '^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)' } | Select-Object -First 1)
            if ($priv) { $corpDns = [string]$priv }
        } catch { }
        $corpDnsAlive = $false
        if ($corpDns) { try { $corpDnsAlive = Test-FastPing -Ip $corpDns -TimeoutMs 1000 } catch { } }
        $hops = @()
        try {
            $hops = @(tracert -d -h 3 -w 800 1.1.1.1 2>&1 | ForEach-Object { [string]$_ } | Where-Object { $_ -match '\S' } | Select-Object -First 6)
        } catch { }
        # Son ag olaylari (Sistem gunlugu, sinirli; yavaslatmamak icin en fazla ~50 kayit taranir).
        $evts = @()
        try {
            $evts = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = (Get-Date).AddMinutes(-45) } -MaxEvents 50 -ErrorAction SilentlyContinue | Where-Object { $_.ProviderName -match 'Dhcp|DNS|NDIS|Netwtw|e1i|Realtek|Tcpip|WLAN|wlan|dot3|Wired|Eap|Ndis|BFE|NetAdapter|NetSetup|Kernel-PnP|WdFilter|WdNis' } | Select-Object -First 25 | ForEach-Object { [ordered]@{ at = ([datetime]$_.TimeCreated).ToString('o'); id = [int]$_.Id; provider = [string]$_.ProviderName; level = [string]$_.LevelDisplayName; msg = (([string]$_.Message -replace '\s+',' ').Substring(0, [Math]::Min(220, (([string]$_.Message -replace '\s+',' ').Length)))) } })
        } catch { }
        $checks = @()
        try { foreach ($r in @($script:Results)) { $checks += [ordered]@{ name = [string]$r.Name; ok = [bool]$r.Ok; skipped = [bool]$r.Skipped; detail = [string]$r.Detail; repair = [string]$r.Repair } } } catch { }
        $rep = [ordered]@{
            generated = (Get-Date).ToString('o'); phase = $Phase; host = $env:COMPUTERNAME; version = $script:AppVersion
            outageStartUtc = [string]$state.OutageStartUtc; consecutiveFailures = [int]$state.ConsecutiveFailures; netRepairRung = [int]$state.NetRepairRung
            class = $(if ($cls) { [string]$cls.Class } else { 'unknown' }); classDetail = $(if ($cls) { [string]$cls.Detail } else { '' })
            externalConfirmMs = $extMs; gateway = $gw
            interfaces = $ifaces; dnsServers = $dnsSrv; dhcpLease = $lease
            dhcpServer = $dhcpSrv; dhcpServerAlive = $dhcpAlive
            corpDns = $corpDns; corpDnsAlive = $corpDnsAlive; traceHops = @($hops)
            updateCount = $updateCount
            checks = $checks; recentEvents = $evts
            burst = $(if ($Burst) { [ordered]@{ recovered = [bool]$Burst.Recovered; rungs = @($Burst.Rungs); actions = @($Burst.Actions); elapsedSec = [int]$Burst.ElapsedSec } } else { $null })
            budget24h = @($state.RebootsUtc).Count; maxPerDay = [int]$cfg.MaxRestartsPerDay
            inBlackout = (Test-InBlackout)
            recoveredAt = ''; outcome = ''
        }
        $base = $(if ($reuseBase) { $reuseBase } else { Join-Path $dir ('outage-' + $ts) })
        $json = ($rep | ConvertTo-Json -Depth 7)
        # Atomik yaz (Write-Status ile ayni desen; okuyan yari dosya gormez).
        $tmp = $base + '.json.tmp'
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($true)))
        try {
            if (Test-Path -LiteralPath ($base + '.json')) { [System.IO.File]::Replace($tmp, ($base + '.json'), $null) }
            else { [System.IO.File]::Move($tmp, ($base + '.json')) }
        } catch {
            try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }
            [System.IO.File]::WriteAllText(($base + '.json'), $json, (New-Object System.Text.UTF8Encoding($true)))
        }
        # Insan ozeti (.md) - BT ile paylasilabilir.
        try {
            $md = New-Object System.Collections.ArrayList
            [void]$md.Add(('# Kesinti raporu — ' + $env:COMPUTERNAME + ' — ' + (Get-Date).ToString('yyyy-MM-dd HH:mm')))
            [void]$md.Add('')
            [void]$md.Add(('- Faz: ' + $Phase))
            [void]$md.Add(('- Sinif: **' + $rep.class + '** — ' + $rep.classDetail))
            [void]$md.Add(('- Kesinti baslangici: ' + $rep.outageStartUtc + ' | ardisik basarisizlik: ' + $rep.consecutiveFailures))
            [void]$md.Add(('- Dis hat dogrulama (1.1.1.1:443): ' + $(if ($extMs -ge 0) { $extMs.ToString() + ' ms (ACIK)' } else { 'kapali' })))
            [void]$md.Add(('- Gateway: ' + $(if ($gw) { $gw } else { 'yok' })))
            [void]$md.Add(('- DNS sunuculari: ' + $(if (@($dnsSrv).Count) { (@($dnsSrv) -join ', ') } else { 'yok' })))
            [void]$md.Add(('- DHCP lease: alindi=' + $lease.obtained + ' bitiyor=' + $lease.expires))
            [void]$md.Add(('- Butce 24s: ' + $rep.budget24h + '/' + $rep.maxPerDay + ' | blackout: ' + $rep.inBlackout))
            [void]$md.Add(('- DHCP sunucusu: ' + $(if ($dhcpSrv) { $dhcpSrv + ' (' + $(if ($dhcpAlive) { 'erisilebilir' } else { 'ERISILEMIYOR' }) + ')' } else { 'bilinmiyor' })))
            [void]$md.Add(('- Kurum DNS: ' + $(if ($corpDns) { $corpDns + ' (' + $(if ($corpDnsAlive) { 'erisilebilir' } else { 'ERISILEMIYOR' }) + ')' } else { 'yok' })))
            if (@($hops).Count) { [void]$md.Add('- Ilk hop izleri (tracert 1.1.1.1, max 3 hop):'); foreach ($hh in @($hops)) { [void]$md.Add(('    ' + $hh)) } }
            if ($Burst) { [void]$md.Add(('- Restart oncesi hizli onarim: ' + $(if ($Burst.Recovered) { 'KURTARDI' } else { 'yetmedi' }) + ' (kademe: ' + (($Burst.Rungs -join ',')) + ')')) }
            [void]$md.Add('')
            [void]$md.Add('## Kontroller')
            foreach ($c in $checks) { [void]$md.Add(('- [' + $(if ($c.ok) { 'OK' } elseif ($c.skipped) { 'ATLANDI' } else { 'SORUN' }) + '] ' + $c.name + ' — ' + $c.detail)) }
            [void]$md.Add('')
            [void]$md.Add('## Son ag olaylari (Sistem gunlugu)')
            if (@($evts).Count) { foreach ($e in $evts) { [void]$md.Add(('- ' + $e.at + ' [' + $e.id + '] ' + $e.provider + ': ' + $e.msg)) } } else { [void]$md.Add('- (ilgili olay yok)') }
            [void]$md.Add('')
            [void]$md.Add('## BT icin soru')
            [void]$md.Add('- Bu saatlerde firewall politika basimi / oturum zaman asimi / NAC yeniden dogrulama var mi?')
            [void]$md.Add('- WORKGROUP (domain-disi) cihazlar icin gece kisitlamasi uygulaniyor mu?')
            [System.IO.File]::WriteAllText(($base + '.md'), (($md -join "`r`n")), (New-Object System.Text.UTF8Encoding($true)))
        } catch { }
        # Budama: en fazla 20 rapor tutulur.
        try {
            $all = @(Get-ChildItem -LiteralPath $dir -Filter 'outage-*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
            if ($all.Count -gt 20) {
                foreach ($old in @($all | Select-Object -Skip 20)) {
                    try {
                        Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue
                        $mdb = [System.IO.Path]::ChangeExtension($old.FullName, '.md')
                        if (Test-Path -LiteralPath $mdb) { Remove-Item -LiteralPath $mdb -Force -ErrorAction SilentlyContinue }
                    } catch { }
                }
            }
        } catch { }
        try { $null = Invoke-StateUpdate { param($st) $st.LastOutageReport = ($base + '.json') } } catch { }
        $script:LastOutageReport = ($base + '.json')
        Write-Log 'INFO' ('kesinti raporu ' + $(if ($reuseBase) { 'guncellendi' } else { 'yazildi' }) + ': ' + ($base + '.json') + ' (sinif: ' + $rep.class + ')')
        return ($base + '.json')
    } catch { Write-Log 'WARN' ('kesinti raporu yazilamadi: ' + $_.Exception.Message); return '' }
}

function Complete-OutageReport {
    <#
        Acik (kurtulusu islenmemis) en yeni kesinti raporunu kapatir. Rapor yoksa
        sessizce cikar (saglikli her dongude cagrilabilir).
    #>
    param([string]$Outcome = 'recovered')
    try {
        $dir = Join-Path $BaseDir 'diag'
        if (-not (Test-Path -LiteralPath $dir)) { return }
        $open = @(Get-ChildItem -LiteralPath $dir -Filter 'outage-*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
        if (-not $open -or $open.Count -eq 0) { return }
        $p = $open[0].FullName
        $raw = $null
        try { $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return }
        if (-not $raw) { return }
        if (($raw.PSObject.Properties.Name -contains 'recoveredAt') -and [string]$raw.recoveredAt -ne '') { return }
        $raw | Add-Member -NotePropertyName 'recoveredAt' -NotePropertyValue (Get-Date).ToString('o') -Force
        $raw | Add-Member -NotePropertyName 'outcome' -NotePropertyValue $Outcome -Force
        $j = ($raw | ConvertTo-Json -Depth 7)
        $tmp = $p + '.tmp'
        [System.IO.File]::WriteAllText($tmp, $j, (New-Object System.Text.UTF8Encoding($true)))
        try {
            [System.IO.File]::Replace($tmp, $p, $null)
        } catch {
            try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }
            [System.IO.File]::WriteAllText($p, $j, (New-Object System.Text.UTF8Encoding($true)))
        }
        Write-Log 'INFO' ('kesinti raporu kapatildi (kurtulus): ' + $p)
    } catch { }
}

function ConvertTo-DailyLocalDateTime {
    param($Value)
    if ($null -eq $Value -or [string]$Value -eq '') { return $null }
    if ($Value -is [datetimeoffset]) { return $Value.LocalDateTime }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [DateTimeKind]::Utc) { return $Value.ToLocalTime() }
        if ($Value.Kind -eq [DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Value, [DateTimeKind]::Local) }
        return $Value
    }
    try {
        $text = [string]$Value
        if ($text -match '(?i)(Z|[+-]\d{2}:\d{2})$') { return ([datetimeoffset]::Parse($text, [Globalization.CultureInfo]::InvariantCulture)).LocalDateTime }
        return [datetime]::SpecifyKind([datetime]::Parse($text, [Globalization.CultureInfo]::InvariantCulture), [DateTimeKind]::Local)
    } catch { return $null }
}

function Get-DailySortTime {
    <#
        Gunluk rapor listelerini KRONOLOJIK siralamak icin tek bir zaman anahtari.
        ConvertFrom-Json bazi ortamlarda ISO degeri DateTime nesnesine cevirir; bu
        yuzden deger hem DateTime hem string olabilir. [string]'e cevirip yerel
        kulturle parse etmek "01.12.2026" gibi degerleri ay/gun karistirabilir;
        ConvertTo-DailyLocalDateTime iki tipi de dogru ele alir.
    #>
    param($Value, [datetime]$Fallback = [datetime]::MaxValue)
    $t = ConvertTo-DailyLocalDateTime $Value
    if ($t) { return $t }
    return $Fallback
}

function Get-DailyDigest {
    <#
        Gunluk insan-dili ozetini mevcut host gunlugu + kesinti raporlarindan kurar.
        Saf/yan etkisiz kisim ayri tutulur ki sentetik gece olaylariyla test edilebilsin.
    #>
    param(
        [string[]]$LogLines = @(),
        [object[]]$OutageReports = @(),
        [datetime]$PeriodStart = (Get-Date).AddDays(-1),
        [datetime]$PeriodEnd = (Get-Date),
        [bool]$CurrentOk = $true,
        [string]$CurrentSummary = '',
        [string]$HostName = $env:COMPUTERNAME,
        [string]$Version = $script:AppVersion,
        [object]$NetworkInfo = $null
    )
    $entries = New-Object System.Collections.ArrayList
    $lineSequence = 0
    <#
        RESTART TALEBI / IPTALI IZLERI (kaynak etiketi olmayan eski loglar icin).
        "yeniden başlatma istendi", "geri sayimi basladi", "deadline nöbetçisi tetiklendi"
        satirlari watchdog'un acilisi TALEBI ettiğini kanitlar. Talep sonrasi 15 dk icinde
        acilis varsa otomatik; talep YOKSA acilis kullanici/dış kaynak tarafindan
        yapilmistir (elle kapatma-acma, Windows Update, guc kesintisi).

        DÖNEM SINIRI: talep/iptal izi dönem FILTRESINDEN ONCE tutulur. Aksi halde
        "31 Ekim 23:58'de talep edilen restart, 1 Kasım 00:03'te gerceklesti" senaryosunda
        talep satiri onceki donemde kaldigi icin acilis yanlislikla "elle" sayilirdi.
        Dönem başından önceki SON talep/iptal, döngüye tohum olarak verilir.
    #>
    $sonTalep = $null
    $sonIptal = $null
    # Ayni metin farkli yazimlarla yazilmis olabilir (ş/s, ö/o): toleransli desen.
    $talepDeseni = 'yeniden ba[sş]latma istendi|yeniden baslatma geri sayimi basladi|deadline n[öo]bet[cç]isi tetiklendi|zorla t[iı]rmanma yolu restart iletildi|ZORLA yeniden baslatma|restart iletildi'
    $iptalDeseni = 'restart iptal|yeniden ba[sş]latma.*iptal|restart GERCEKLESMEDI|shutdown reddedildi'
    foreach ($line in @($LogLines)) {
        if ([string]$line -notmatch '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') { continue }
        $when = $null
        try { $when = [datetime]::SpecifyKind([datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture), [DateTimeKind]::Local) } catch { continue }
        if ($when -lt $PeriodStart) {
            # Dönem öncesi: yalnızca tohum güncellenir, olay listesine girmez.
            if ([string]$line -match $talepDeseni) { if (-not $sonTalep -or $when -gt $sonTalep) { $sonTalep = $when } }
            if ([string]$line -match $iptalDeseni) { if (-not $sonIptal -or $when -gt $sonIptal) { $sonIptal = $when } }
            continue
        }
        if ($when -gt $PeriodEnd) { continue }
        [void]$entries.Add([pscustomobject]@{ At = $when; Sequence = $lineSequence; Text = [string]$line })
        $lineSequence++
    }

    $incidents = New-Object System.Collections.ArrayList
    $active = $null
    $reboots = New-Object System.Collections.ArrayList
    $rebootKeys = @{}
    # Ayni saniyedeki reboot ve [DUZELDI] satirlarinda dosya sirasini koru;
    # aksi halde PS 5 Sort-Object onlari ters cevirip reboot'u olaya baglamayabilir.
    foreach ($entry in @($entries | Sort-Object At, Sequence)) {
        $text = [string]$entry.Text
        # Talebin/iptalin ZAMANI kaydedilir (kaynak etiketi olan satirlarda bunlar
        # kullanilmaz; yalnizca eski loglar icin devreye girer).
        if ($text -match $talepDeseni) { $sonTalep = $entry.At }
        if ($text -match $iptalDeseni) { $sonIptal = $entry.At }
        if ($text -match 'ANLIK AG SORUNU:') {
            $missing = ''
            if ($text -match 'Eksik:\s*([^\.]+)\.') { $missing = [string]$Matches[1] }
            if (-not $active) {
                $active = [pscustomobject]@{
                    startedAt = $entry.At.ToString('o'); endedAt = ''; missing = $missing
                    recovered = $false; rebooted = $false; rebootAt = ''; rebootSource = ''; diagnosis = ''; class = ''; reportOutcome = ''; net = $null
                }
                [void]$incidents.Add($active)
            } elseif ($missing -and $active.missing -notmatch [regex]::Escape($missing)) {
                $active.missing = (@(@($active.missing -split ',') + @($missing -split ',')) | Where-Object { $_ } | Select-Object -Unique) -join ','
            }
        } elseif (-not $active -and $text -match 'SONUC:\s*[1-9]\d*\s*sorun') {
            <#
                BAŞLANGIÇ SINIRI GENİŞLETİLDİ. Rapor daha önce yalnız "ANLIK AG SORUNU"
                satırlarını sayıyordu; uzun bir kesinti boyunca "ANLIK AG SORUNU" yazılmayıp
                her 5 dk'da "SONUC: N sorun" yazıldığı için rapor 0 olay gösteriyordu
                (18 Eki gecesi: NIC kapalı, 12 saate yakın 0 olay). Artık başarısız kontrol
                döngüsü de olay başlangıcı sayılır.
            #>
            $missing = 'Internet'
            if ($text -match 'SONUC:\s*\d+\s*sorun\s*->\s*(.+)$') { $missing = ([string]$Matches[1]).Trim() }
            $active = [pscustomobject]@{
                startedAt = $entry.At.ToString('o'); endedAt = ''; missing = $missing
                recovered = $false; rebooted = $false; rebootAt = ''; rebootSource = ''; diagnosis = ''; class = ''; reportOutcome = ''; net = $null
            }
            [void]$incidents.Add($active)
        }
        if ($text -match 'makine yeniden acildi') {
            <#
                AYNI ACILIS BIR KEZ SAYILIR. Es zamanli iki dongu ayni acilisi iki kez
                "makine yeniden acildi" diye yazabiliyor (21.10 21:43) ve rapor tek
                restart'i "2 gercek yeniden baslatma" olarak sayiyordu. Anahtar: log
                satırındaki acilis damgası (acilis=...); damga yoksa tam zaman damgasi.

                KAYNAK: yeni satirlarda kaynak=otomatik|elle yazar.
                ESKI SATIRLARDA KAYNAK CIKARILIR. Once "bilinmiyor" sayiliyordu
                ("her acilis ayni metinle yazildigi icin ayirt edilemez") - ama bu
                YANLISDI: log'da restart TALEBININ izi ayri bir satir olarak duruyor
                ("yeniden başlatma istendi", "geri sayimi basladi", "deadline nöbetçisi
                tetiklendi"). Talep sonrasi 15 dk icinde acilis varsa otomatik, talep
                YOKSA elle/dış kaynak (kullanici kapatip acmis / Windows Update /
                guc kesintisi). Aksi halde "aylik raporda elle ac-kapa 0 kez" cikiyor
                ve gercek elle yapilan restartlar sayilamiyordu.
            #>
            $bootKey = ''
            if ($text -match 'acilis=([^\s|]+)') { $bootKey = [string]$Matches[1] }
            if (-not $bootKey) { $bootKey = $entry.At.ToString('yyyy-MM-dd HH:mm:ss') }
            $kaynak = 'bilinmiyor'
            $tahmin = $false
            if ($text -match 'kaynak=(otomatik|elle)') {
                $kaynak = [string]$Matches[1]
            } else {
                $tahmin = $true
                if ($sonIptal -and (-not $sonTalep -or $sonIptal -gt $sonTalep)) {
                    # Son talep IPTAL EDILMIS: watchdog bu acilisi yapmadi -> elle/dış kaynak.
                    $kaynak = 'elle'
                } elseif ($sonTalep -and ($entry.At - $sonTalep).TotalMinutes -le 15) {
                    $kaynak = 'otomatik'
                } else {
                    # Talep YOK: watchdog bu acilisi istemedi -> kullanici/dış kaynak.
                    $kaynak = 'elle'
                }
            }
            $yeni = $true
            if ($rebootKeys.ContainsKey($bootKey)) { $yeni = $false } else { $rebootKeys[$bootKey] = $true }
            if ($yeni) {
                [void]$reboots.Add([pscustomobject]@{ at = $entry.At.ToString('o'); source = $kaynak; sourceInferred = $tahmin; text = $text })
                if ($active) {
                    $active.rebooted = $true; $active.rebootAt = $entry.At.ToString('o'); $active.rebootSource = $kaynak
                    $active | Add-Member -NotePropertyName 'rebootSourceInferred' -NotePropertyValue $tahmin -Force
                }
            }
        }
        if ($text -match '\[DUZELDI\]') {
            if ($active) {
                $active.endedAt = $entry.At.ToString('o')
                $active.recovered = $true
                $active = $null
            }
        } elseif ($active -and $text -match 'SONUC: tum kontroller tamam') {
            # Bazi tek-prob (IP) alarmlari tam kontrolde zaten saglikli cikabilir ve
            # Invoke-Alerts [DUZELDI] anonsu basmaz. Tamamen saglikli dongu olayi kapatir;
            # saatler sonraki yeni kesinti onceki olaya yanlis eklenmesin.
            $active.endedAt = $entry.At.ToString('o')
            $active.recovered = $true
            $active = $null
        }
    }

    foreach ($report in @($OutageReports)) {
        if (-not $report) { continue }
        $reportAt = ConvertTo-DailyLocalDateTime $report.generated
        $recoveredAt = ConvertTo-DailyLocalDateTime $report.recoveredAt
        $outageAt = ConvertTo-DailyLocalDateTime $report.outageStartUtc
        $isInPeriod = (($reportAt -and $reportAt -ge $PeriodStart -and $reportAt -le $PeriodEnd) -or ($recoveredAt -and $recoveredAt -ge $PeriodStart -and $recoveredAt -le $PeriodEnd))
        if (-not $isInPeriod) { continue }
        $anchor = if ($outageAt) { $outageAt } elseif ($reportAt) { $reportAt } else { $PeriodStart }
        $match = $null
        $best = [double]::MaxValue
        foreach ($i in $incidents) {
            $started = $null
            try { $started = [datetime]::Parse([string]$i.startedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime() } catch { }
            if (-not $started) { continue }
            $distance = [Math]::Abs(($started - $anchor).TotalMinutes)
            if ($distance -lt $best -and $distance -le 180) { $best = $distance; $match = $i }
        }
        if (-not $match) {
            $startAt = if ($anchor -lt $PeriodStart) { $PeriodStart } else { $anchor }
            $match = [pscustomobject]@{
                startedAt = $startAt.ToString('o'); endedAt = ''; missing = ''
                recovered = $false; rebooted = $false; rebootAt = ''; rebootSource = ''; diagnosis = ''; class = ''; reportOutcome = ''; net = $null
            }
            [void]$incidents.Add($match)
        }
        $match.class = [string]$report.class
        $match.reportOutcome = [string]$report.outcome
        <#
            Kesinti ANINDA olculen ag bilgileri; gunluk raporun "Ag bilgileri" bolumunde
            "Kesinti anindaki ag olcumleri" altinda gosterilir.
        #>
        $extMs = -1
        try { if ($null -ne $report.externalConfirmMs) { $extMs = [int]$report.externalConfirmMs } } catch { }
        $match | Add-Member -NotePropertyName 'net' -Force -NotePropertyValue ([ordered]@{
                class = [string]$report.class; classDetail = [string]$report.classDetail
                gateway = [string]$report.gateway
                dnsServers = @(@($report.dnsServers) | Where-Object { $_ })
                dhcpServer = [string]$report.dhcpServer
                dhcpServerAlive = [bool]$report.dhcpServerAlive
                corpDns = [string]$report.corpDns
                corpDnsAlive = [bool]$report.corpDnsAlive
                externalMs = $extMs
            })
        switch ([string]$report.class) {
            'upstream' {
                $match.diagnosis = 'Ağ geçidi yanıt veriyordu, ancak dış bağlantı başarısızdı. Olası yön üst ağ/firewall veya ISS. DHCP/DNS ping ve traceroute yanıt vermemiş; ICMP engeli olabileceği için tek başına kesin cihaz teşhisi sayılmaz.'
            }
            'local-link' { $match.diagnosis = 'Sorun bilgisayarın yerel ağ bağlantısı/adaptör katmanında görünüyordu.' }
            'local-dhcp' { $match.diagnosis = 'Sorun IP adresi/DHCP alma veya yenileme katmanında görünüyordu.' }
            'local-segment' { $match.diagnosis = 'Bilgisayar ile ağ geçidi arasındaki yerel ağ bölümünde sorun görünüyordu.' }
            default { $match.diagnosis = 'Olay için kesin ağ katmanı sınıflandırılamadı.' }
        }
        if ($recoveredAt) {
            $match.endedAt = $recoveredAt.ToString('o')
            $match.recovered = $true
        }
    }

    # Host reboot kaydini, ayni saniyede [DUZELDI] satiri once yazilmis olsa bile
    # en yakin son kesintiye bagla. (Gercek reboot'ta acilis/iyilesme satirlari ayni saniye.)
    foreach ($reboot in $reboots) {
        $rebootAt = ConvertTo-DailyLocalDateTime $reboot.at
        if (-not $rebootAt) { continue }
        $match = $null
        $best = [double]::MaxValue
        foreach ($i in $incidents) {
            $started = ConvertTo-DailyLocalDateTime $i.startedAt
            if (-not $started -or $started -gt $rebootAt) { continue }
            $ended = ConvertTo-DailyLocalDateTime $i.endedAt
            if ($ended -and $ended -lt $rebootAt.AddMinutes(-10)) { continue }
            $distance = [Math]::Abs(($rebootAt - $started).TotalMinutes)
            if ($distance -lt $best) { $best = $distance; $match = $i }
        }
        if ($match) {
            <#  rebootSourceInferred da tasınır: aksi halde outage raporundan eslesen
                olayin madde satirinda "log analizinden cikarildi" notu eksik kalirdi. #>
            $match.rebooted = $true; $match.rebootAt = $rebootAt.ToString('o'); $match.rebootSource = [string]$reboot.source
            $match | Add-Member -NotePropertyName 'rebootSourceInferred' -NotePropertyValue ([bool]$reboot.sourceInferred) -Force
        }
    }

    <#
        KRONOLOJIK SIRA (eskiden yeniye). Yalnizca baslangic zamani esas alinir;
        ayni saniyede baslayan iki olay bitis zamanina gore siralanir. Boylece
        rapor her zaman "geçmişten bugüne" okunur, sayisal bir buyukluge gore degil.
    #>
    $incidents = @($incidents | Sort-Object `
        { Get-DailySortTime $_.startedAt }, `
        { Get-DailySortTime $_.endedAt })
    $reboots = @($reboots | Sort-Object { Get-DailySortTime $_.at })
    <#
        KESINTI SURE ETIKETI: "Ag bilgileri" ve "Onemli olaylar" bolumleri ayni
        etiketi kullanir; bir kez hesaplanip olaya yazilir.
    #>
    foreach ($i in $incidents) {
        $startAt = ConvertTo-DailyLocalDateTime $i.startedAt
        $endAt = ConvertTo-DailyLocalDateTime $i.endedAt
        $span = if ($startAt) { $startAt.ToString('dd.MM HH:mm') } else { 'saat bilinmiyor' }
        if ($endAt) {
            $endLabel = if ($startAt -and $startAt.Date -eq $endAt.Date) { $endAt.ToString('HH:mm') } else { $endAt.ToString('dd.MM HH:mm') }
            $minutes = [Math]::Max(1, [int][Math]::Ceiling(($endAt - $startAt).TotalMinutes))
            $span += '–' + $endLabel + ' (yaklaşık ' + $minutes + ' dk)'
        } else { $span += '–devam ediyor' }
        $i | Add-Member -NotePropertyName 'span' -NotePropertyValue $span -Force
    }
    $incidentCount = $incidents.Count
    $rebootCount = $reboots.Count
    <#
        KAYNAK DAGILIMI. "gercek yeniden baslatma" sayisi tek basina, elle yapilan
        bir restart'i watchdog'un otomatik onarimi gibi gosteriyordu. Otomatik /
        elle / kaynagi bilinmeyen (eski loglar) ayrimi baslikta ve bolumlerde yazilir.
    #>
    $autoRebootCount = @($reboots | Where-Object { [string]$_.source -eq 'otomatik' }).Count
    $manualRebootCount = @($reboots | Where-Object { [string]$_.source -eq 'elle' }).Count
    $unknownRebootCount = $rebootCount - $autoRebootCount - $manualRebootCount
    $inferredRebootCount = 0
    foreach ($r in $reboots) { try { if ([bool]$r.sourceInferred) { $inferredRebootCount++ } } catch { } }
    $rebootBreakdown = ''
    if ($rebootCount -gt 0) {
        $parts = @()
        if ($autoRebootCount -gt 0) { $parts += "$autoRebootCount otomatik" }
        if ($manualRebootCount -gt 0) { $parts += "$manualRebootCount elle/dış kaynak" }
        if ($unknownRebootCount -gt 0) { $parts += "$unknownRebootCount kaynağı bilinmeyen" }
        if ($inferredRebootCount -gt 0) { $parts += "$inferredRebootCount'i log analizinden çıkarıldı" }
        $rebootBreakdown = ' (' + ($parts -join ', ') + ')'
    }
    <#
        REBOOT SAATLERI OZETTE. Sayi tek basina "ne zaman oldu?" sorusunu
        cevaplamiyor; paneldeki gunluk ozet metninde de saatler gorunsun.
        Ayni gun icindeki reboot'lar "HH:mm", onceki gune sarkanlar
        "dd.MM HH:mm" olarak yazilir; kaynak kisa etiketle belirtilir.
    #>
    $rebootTimes = ''
    if ($rebootCount -gt 0) {
        $timeLabels = @()
        foreach ($r in $reboots) {
            $rt = ConvertTo-DailyLocalDateTime $r.at
            if (-not $rt) { continue }
            $fmt = if ($rt.Date -eq $PeriodEnd.Date) { $rt.ToString('HH:mm') } else { $rt.ToString('dd.MM HH:mm') }
            $srcLabel = switch ([string]$r.source) {
                'otomatik' { 'otomatik' }
                'elle' { 'elle' }
                default { 'kaynağı bilinmiyor' }
            }
            $timeLabels += ($fmt + ' (' + $srcLabel + ')')
        }
        if ($timeLabels.Count -gt 0) { $rebootTimes = 'Yeniden başlatma saatleri: ' + ($timeLabels -join ', ') + '.' }
    }
    <#
        KAPSAM / DURUM SATIRLARI. Ozet metni tek uzun cumle olarak panelde
        okunmuyordu; satirlara ayrilir. Panel her satiri "Etiket: deger"
        biciminde kalin etiketle gosterir.
    #>
    $periodLine = ''
    try { $periodLine = 'Dönem: ' + $PeriodStart.ToString('dd.MM HH:mm') + ' – ' + $PeriodEnd.ToString('dd.MM HH:mm') } catch { }
    $openIncidentCount = @($incidents | Where-Object { -not $_.recovered }).Count
    $healthyNow = ($CurrentOk -and $openIncidentCount -eq 0)
    if ($incidentCount -eq 0 -and $rebootCount -eq 0) {
        $summaryLine = 'Rapor döneminde kayda değer ağ kesintisi veya gerçek yeniden başlatma görülmedi.'
    } elseif ($healthyNow) {
        $summaryLine = "$incidentCount ağ olayı görüldü; $rebootCount gerçek yeniden başlatma oldu$rebootBreakdown."
    } else {
        $summaryLine = "$incidentCount ağ olayı ve $rebootCount gerçek yeniden başlatma kaydedildi$rebootBreakdown."
    }
    $statusLine = $(if ($healthyNow) {
            'Durum: Bağlantı ve kontroller sağlıklı.'
        } else {
            'Durum: Sistemde hâlâ kontrol edilmesi gereken durum var.'
        })
    $headlineLines = @($summaryLine)
    if ($periodLine) { $headlineLines += $periodLine }
    if ($rebootTimes) { $headlineLines += $rebootTimes }
    $headlineLines += $statusLine
    $headline = $headlineLines -join "`r`n"

    $md = New-Object System.Collections.ArrayList
    [void]$md.Add("# Günlük durum özeti — $HostName")
    [void]$md.Add('')
    [void]$md.Add(('- Dönem: **' + $PeriodStart.ToString('dd.MM.yyyy HH:mm') + ' – ' + $PeriodEnd.ToString('dd.MM.yyyy HH:mm') + '**'))
    [void]$md.Add(('- Üretildi: ' + $PeriodEnd.ToString('dd.MM.yyyy HH:mm') + ' | sürüm: ' + $Version))
    [void]$md.Add('')
    [void]$md.Add('## Kısa özet')
    [void]$md.Add('')
    [void]$md.Add(([string]$headline -replace "`r?`n", "  `r`n"))
    [void]$md.Add('')
    if ($CurrentSummary) { [void]$md.Add(('Son kontrol: ' + $CurrentSummary)) }
    [void]$md.Add('')
    <#
        AG BILGILERI BOLUMU: "bu makine hangi agda?" sorusunu tek bakista cevaplar.
        Anlik envanter (ag gecidi/DNS/adaptor/DHC) + kesinti aninda olculen degerler.
    #>
    [void]$md.Add('## Ağ bilgileri')
    [void]$md.Add('')
    $netMd = New-Object System.Collections.ArrayList
    if ($NetworkInfo) {
        $pubIp = [string]$NetworkInfo.publicIp
        if ($pubIp) { [void]$netMd.Add('- Genel (dış) IP: ' + $pubIp) }
        $localIp = [string]$NetworkInfo.localIp
        if ($localIp) {
            $localLine = '- Yerel IPv4: ' + $localIp
            if ([string]$NetworkInfo.localAlias) { $localLine += ' (' + $NetworkInfo.localAlias + ')' }
            [void]$netMd.Add($localLine)
        }
        $gw = [string]$NetworkInfo.gateway
        [void]$netMd.Add('- Varsayılan ağ geçidi: ' + $(if ($gw) { $gw } else { 'yok' }))
        $dnsList = @(@($NetworkInfo.dnsServers) | Where-Object { $_ })
        [void]$netMd.Add('- DNS sunucuları: ' + $(if ($dnsList.Count) { ($dnsList -join ', ') } else { 'yok' }))
        $dhcpLine = '- DHCP: ' + $(if ([bool]$NetworkInfo.dhcpEnabled) { 'etkin' } else { 'kapalı (sabit IP)' })
        if ([string]$NetworkInfo.dhcpServer) { $dhcpLine += ' — sunucu ' + $NetworkInfo.dhcpServer }
        if ([string]$NetworkInfo.leaseExpires) { $dhcpLine += ', kiralama bitiş ' + $NetworkInfo.leaseExpires }
        [void]$netMd.Add($dhcpLine)
        $activeAdapter = [string]$NetworkInfo.activeAdapter
        if ($activeAdapter) {
            $activeLine = '- Aktif bağlantı: ' + $activeAdapter
            if ([string]$NetworkInfo.linkSpeed) { $activeLine += ' (' + $NetworkInfo.linkSpeed + ')' }
            [void]$netMd.Add($activeLine)
        }
        $adapterList = @(@($NetworkInfo.adapters) | Where-Object { $_ })
        if ($adapterList.Count) {
            $parts = @()
            foreach ($ad in $adapterList) {
                $t = [string]$ad.name + '=' + [string]$ad.status
                if ([string]$ad.speed -and [string]$ad.status -eq 'Up') { $t += ' (' + $ad.speed + ')' }
                $parts += $t
            }
            [void]$netMd.Add('- Adaptörler: ' + ($parts -join ', '))
        }
        $collectedAt = ConvertTo-DailyLocalDateTime $NetworkInfo.collectedAt
        if ($collectedAt) { [void]$netMd.Add('- Ölçüm zamanı: ' + $collectedAt.ToString('dd.MM.yyyy HH:mm')) }
    } else {
        [void]$netMd.Add('- Rapor anında ağ bilgisi toplanamadı.')
    }
    $netIncidents = @($incidents | Where-Object { $_.net })
    if ($netIncidents.Count -gt 0) {
        [void]$netMd.Add('')
        [void]$netMd.Add('### Kesinti anındaki ağ ölçümleri')
        [void]$netMd.Add('')
        foreach ($i in $netIncidents) {
            $n = $i.net
            $parts = @()
            if ([string]$n.gateway) { $parts += 'ağ geçidi ' + $n.gateway }
            $dnsList = @(@($n.dnsServers) | Where-Object { $_ })
            if ($dnsList.Count) { $parts += 'DNS ' + ($dnsList -join ', ') }
            if ([string]$n.dhcpServer) {
                $parts += 'DHCP sunucusu ' + $n.dhcpServer + ' (' + $(if ([bool]$n.dhcpServerAlive) { 'erişilebilir' } else { 'ERİŞİLEMEZ' }) + ')'
            }
            if ([string]$n.corpDns) {
                $parts += 'kurum DNS ' + $n.corpDns + ' (' + $(if ([bool]$n.corpDnsAlive) { 'erişilebilir' } else { 'ERİŞİLEMEZ' }) + ')'
            }
            $extMs = -1
            try { $extMs = [int]$n.externalMs } catch { }
            $parts += 'dış hat (1.1.1.1:443) ' + $(if ($extMs -ge 0) { 'açık (' + $extMs + ' ms)' } else { 'kapalı' })
            $head = '- ' + [string]$i.span
            if ([string]$n.class) { $head += ' — sınıf ' + [string]$n.class }
            [void]$netMd.Add($head + ': ' + ($parts -join '; ') + '.')
        }
    }
    foreach ($netLine in @($netMd)) { [void]$md.Add($netLine) }
    [void]$md.Add('')
    [void]$md.Add('## Önemli olaylar')
    [void]$md.Add('')
    if ($incidentCount -eq 0) { [void]$md.Add('- Ağ kesintisi kaydı yok.') }
    foreach ($i in $incidents) {
        $span = [string]$i.span
        $line = '- **' + $span + '** — Ağ erişim sorunu'
        if ($i.missing) { $line += ' (başarısız kontroller: ' + $i.missing + ')' }
        $line += '.'
        [void]$md.Add($line)
        if ($i.diagnosis) { [void]$md.Add(('  - Teşhis: ' + $i.diagnosis)) }
        if ($i.rebooted) {
            $rt = $i.rebootAt
            try { $rt = ([datetime]::Parse([string]$i.rebootAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).ToLocalTime().ToString('HH:mm') } catch { }
            $tahminNotu = ''
            try { if ([bool]$i.rebootSourceInferred) { $tahminNotu = ' (kaynak log analizinden çıkarıldı)' } } catch { }
            switch ([string]$i.rebootSource) {
                'otomatik' { [void]$md.Add(('  - Makine ' + $rt + ' civarında watchdog tarafından otomatik olarak yeniden başlatıldı' + $tahminNotu + '.')) }
                'elle' { [void]$md.Add(('  - Makine ' + $rt + ' civarında elle veya dış kaynak tarafından yeniden başlatıldı (watchdog restart başlatmadı)' + $tahminNotu + '.')) }
                default { [void]$md.Add(('  - Makine ' + $rt + ' civarında yeniden başlatıldı (kaynağı bilinmiyor).')) }
            }
        } elseif ($i.recovered) {
            [void]$md.Add('  - Bağlantı geri geldi; reboot gerekmedi.')
        } else {
            [void]$md.Add('  - Rapor hazırlanırken bu olay için kurtuluş kaydı yoktu.')
        }
    }
    [void]$md.Add('')
    [void]$md.Add('## Gerçek yeniden başlatmalar')
    [void]$md.Add('')
    if ($rebootCount -eq 0) { [void]$md.Add('- Bu dönemde gerçek reboot olmadı.') }
    foreach ($r in $reboots) {
        $rt = $r.at
        try { $rt = ([datetime]::Parse([string]$r.at, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).ToLocalTime().ToString('dd.MM.yyyy HH:mm') } catch { }
        $kaynakEtiket = switch ([string]$r.source) {
            'otomatik' { 'otomatik — watchdog' }
            'elle' { 'elle/dış kaynak — watchdog değil' }
            default { 'kaynak bilinmiyor' }
        }
        try { if ([bool]$r.sourceInferred) { $kaynakEtiket += ' (log analizinden çıkarıldı)' } } catch { }
        [void]$md.Add(('- ' + $rt + ' — reboot tamamlandı ve makine yeniden açıldı (' + $kaynakEtiket + ').'))
    }
    [void]$md.Add('')
    [void]$md.Add('## Rapor hazırlanırken')
    [void]$md.Add('')
    [void]$md.Add($(if ($CurrentOk) { '- Son watchdog kontrolü sağlıklı.' } else { '- Son watchdog kontrolünde sorun vardı: ' + $CurrentSummary }))
    [void]$md.Add('')
    [void]$md.Add('Not: Sınıflandırma mevcut ağ ölçümlerine dayanır. Ping/traceroute yanıt vermemesi, kurum ağında ICMP engelliyse tek başına arızalı cihazı kanıtlamaz.')
    return [pscustomobject]@{ Summary = $headline; Incidents = @($incidents); Reboots = @($reboots); Markdown = ($md -join "`r`n"); IncidentCount = $incidentCount; RebootCount = $rebootCount }
}

function Get-DailyLogLines {
    <#
        Gunluk rapor icin gunluk satirlari: AKTIF LOG + ARSIVLER.

        NEDEN ARSIV DE OKUNUR: Aktif gunluk 2 MB'yi asinca log/host-watchdog-<damga>.log
        arsivine TASINIR. Bu rotasyon makine bos oldugunda, yani GECE olur. Rapor
        yalnizca aktif logu okudugu icin rotasyondan sonraki gecenin olaylari
        (kesinti, reboot) HICBIR raporda gorunmezdi: 17.10 06:39 "Ag katmani FAIL"
        ve 17.10 20:24 / 21:14 olaylari arsivde kaldi, raporlarda hic yoktu.
        Arsivler yalnizca aktif log donemin basindan eskiye geliyorsa okunur
        (rotasyon olmadiysa hic okunmaz).
    #>
    param([datetime]$PeriodStart = (Get-Date).Date)
    $lines = New-Object System.Collections.ArrayList
    try {
        if (Test-Path -LiteralPath $LogFile) {
            foreach ($l in @(Get-Content -LiteralPath $LogFile -Encoding UTF8 -ErrorAction SilentlyContinue)) { [void]$lines.Add($l) }
        }
    } catch { }
    $firstActive = $null
    foreach ($l in @($lines)) {
        if ([string]$l -match '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') {
            try { $firstActive = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture); break } catch { }
        }
    }
    if ($firstActive -and $firstActive -le $PeriodStart) { return @($lines) }
    # Arsivler: en eskiden yeniye (ayni saniye siralamasi bozulmasin).
    $arch = New-Object System.Collections.ArrayList
    try {
        foreach ($f in @(Get-ChildItem -LiteralPath $LogDir -Filter 'host-watchdog-*.log' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $stamp = $null
            if ($f.Name -match 'host-watchdog-(\d{8})-(\d{6})\.log$') {
                try { $stamp = [datetime]::ParseExact($Matches[1] + $Matches[2], 'yyyyMMddHHmmss', [Globalization.CultureInfo]::InvariantCulture) } catch { }
            }
            # Arsin icindeki satirlar rotasyon damgasindan eskidir; donemden cok
            # eski arsivler ilgisizdir (okunmaz).
            if ($stamp -and $stamp -lt $PeriodStart.AddDays(-1)) { continue }
            try { foreach ($l in @(Get-Content -LiteralPath $f.FullName -Encoding UTF8 -ErrorAction SilentlyContinue)) { [void]$arch.Add($l) } } catch { }
        }
    } catch { }
    foreach ($l in @($arch)) { [void]$lines.Add($l) }
    return @($lines)
}

function Write-DailyReportFile {
    <#  Bir gunun gunluk rapor dosyalarini (md + json) yazar; olay/kesinti sayimini
        JSON'a da koyar. Write-DailyReport bunu hem bugunun hem de onceki gunun
        raporu icin cagirir. #>
    param(
        [datetime]$Day = (Get-Date),
        [datetime]$PeriodStart = (Get-Date).Date,
        [datetime]$PeriodEnd = (Get-Date),
        [bool]$CurrentOk = $true,
        [string]$CurrentSummary = '',
        [string[]]$LogLines = @(),
        [object[]]$OutageReports = @(),
        [object]$NetworkInfo = $null
    )
    $dir = Join-Path $BaseDir 'diag'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $base = Join-Path $dir ('daily-' + $Day.ToString('yyyy-MM-dd'))
    $jsonPath = $base + '.json'
    $mdPath = $base + '.md'
    $digest = Get-DailyDigest -LogLines $LogLines -OutageReports $OutageReports -PeriodStart $PeriodStart -PeriodEnd $PeriodEnd -CurrentOk $CurrentOk -CurrentSummary $CurrentSummary -HostName $env:COMPUTERNAME -Version $script:AppVersion -NetworkInfo $NetworkInfo
    $report = [ordered]@{
        generated = $PeriodEnd.ToString('o'); periodStart = $PeriodStart.ToString('o'); periodEnd = $PeriodEnd.ToString('o')
        host = $env:COMPUTERNAME; version = $script:AppVersion; summary = $digest.Summary
        currentOk = $CurrentOk; currentSummary = $CurrentSummary
        incidentCount = $digest.IncidentCount; rebootCount = $digest.RebootCount
        incidents = @($digest.Incidents); reboots = @($digest.Reboots); networkInfo = $NetworkInfo
        markdownPath = $mdPath; markdown = $digest.Markdown
    }
    $json = $report | ConvertTo-Json -Depth 8
    foreach ($item in @(@{ Path = $jsonPath; Content = $json }, @{ Path = $mdPath; Content = $digest.Markdown })) {
        $tmp = $item.Path + '.tmp.' + [guid]::NewGuid().ToString('N')
        [System.IO.File]::WriteAllText($tmp, [string]$item.Content, (New-Object System.Text.UTF8Encoding($true)))
        try { if (Test-Path -LiteralPath $item.Path) { [System.IO.File]::Replace($tmp, $item.Path, $null) } else { [System.IO.File]::Move($tmp, $item.Path) } }
        catch { try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }; [System.IO.File]::WriteAllText($item.Path, [string]$item.Content, (New-Object System.Text.UTF8Encoding($true))) }
    }
    return $mdPath
}

function Write-DailyReport {
    <# Her gün yerel saatle 08:00 sonrasında, günün insan-dili özetini üretir. #>
    param([datetime]$At = (Get-Date), [bool]$CurrentOk = $true, [string]$CurrentSummary = '')
    if ($At.TimeOfDay -lt [TimeSpan]::FromHours(8)) { return '' }
    $dir = Join-Path $BaseDir 'diag'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $day = $At.ToString('yyyy-MM-dd')
    $base = Join-Path $dir ('daily-' + $day)
    $jsonPath = $base + '.json'
    $mdPath = $base + '.md'
    $state = Get-State
    <#
        DÖNEM = DÜN 00:00 -> ŞİMDİ (yaklaşık 32-40 saat).
        ÖNEMLİ: PENCERE DÜN 00:00'DAN BAŞLAR. Takvim günü (bugün 00:00) idi;
        o zaman sabah açılan rapor ve paneldeki "Günlük özet" SADECE bugünkü
        08:00'i kapsiyordu, dün geceki (21:48, 22:00, 00:06) kesintiler
        HİÇBİR YERDE görünmüyordu ("gece kesintileri raporda yok" şikayeti).
        Artık akşamın ve gecenin olayları hem raporda hem özette görünür.
        Eski "son rapordan bu ana" dönemi, reboot nedeniyle rapor silinip yeniden
        üretildiğinde her üretimde daralıyor ve geç reboot'ları kaçırıyordu
        (18 Eki: 5 reboot'un çoğu raporda görünmedi).
        Aynı günün raporu varsa ve 1 saatten taze ise yeniden üretme (reboot silinmesi durumunda
        60 dk beklenmez; dosya zaten silinmiştir).
    #>
    $periodStart = $At.Date.AddDays(-1)
    if (Test-Path -LiteralPath $jsonPath) {
        $fresh = $false
        try { $ageMin = ((Get-Date) - (Get-Item -LiteralPath $jsonPath).LastWriteTime).TotalMinutes; $fresh = ($ageMin -le 60) } catch { }
        if ($fresh) {
            try {
                $existing = Get-Content -LiteralPath $jsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if (-not (Test-Path -LiteralPath $mdPath) -and $existing.markdown) {
                    [System.IO.File]::WriteAllText($mdPath, [string]$existing.markdown, (New-Object System.Text.UTF8Encoding($true)))
                }
                $null = Invoke-StateUpdate {
                    param($st)
                    $st.LastDailyReport = $mdPath
                    $st.LastDailyReportAt = $existing.generated
                    $st.LastDailyReportEnd = $existing.periodEnd
                    $st.LastDailySummary = [string]$existing.summary
                }
                return $mdPath
            } catch { }
        }
    }
    <#  Onceki gunun raporu da bu satirlardan beslendigi icin en eski donem
        (dun 00:00) esas alinir; boylece gece rotasyonunda arsive tasinan
        satirlar da rapora girer. #>
    $logLines = @(Get-DailyLogLines -PeriodStart $periodStart)
    $reports = @()
    try {
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter 'outage-*.json' -File -ErrorAction SilentlyContinue)) {
            try { $reports += (Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { }
        }
    } catch { }
    <#  Anlik ag envanteri: raporun "Ag bilgileri" bolumu icin. Olcum basarisiz olsa
        bile raporun geri kalani uretilir (netInfo null kalir). #>
    $netInfo = $null
    try { $netInfo = Get-NetworkInfoSnapshot } catch { $netInfo = $null }
    <#
        ONCEKI GUNUN RAPORUNU TAMAMLA. Gunun raporu 00:00'da degil 08:00'da
        yazildigi icin, bir gunun raporu gun bitimine kadar tamamlanmazsa o
        gunun sonundaki olaylar hicbir rapora girmiyordu: 19.10 23:36-24:00 ve
        20.10 23:06-24:00 araligi hicbir raporda yoktu. Gece yarisi sonrasi ilk
        dongude (08:00) onceki gun kendi takvim gunuyle (00:00-24:00) kapatilir.
    #>
    $yesterday = $periodStart.Date
    $yJson = (Join-Path $dir ('daily-' + $yesterday.ToString('yyyy-MM-dd'))) + '.json'
    if (Test-Path -LiteralPath $yJson) {
        try {
            $yOld = Get-Content -LiteralPath $yJson -Raw -Encoding UTF8 | ConvertFrom-Json
            $yEnd = ConvertTo-DailyLocalDateTime $yOld.periodEnd
            if (-not $yEnd -or $yEnd -lt $At.Date) {
                $ySummary = ''
                try { $ySummary = [string]$yOld.currentSummary } catch { }
                $yOk = $true
                try { $yOk = [bool]$yOld.currentOk } catch { }
                $yNet = $null
                try { if ($yOld.PSObject.Properties.Name -contains 'networkInfo') { $yNet = $yOld.networkInfo } } catch { }
                $null = Write-DailyReportFile -Day $yesterday -PeriodStart $yesterday -PeriodEnd $At.Date -CurrentOk $yOk -CurrentSummary $ySummary -LogLines $logLines -OutageReports $reports -NetworkInfo $yNet
                Write-Log 'INFO' ('onceki gunun raporu tamamlandi: ' + (Join-Path $dir ('daily-' + $yesterday.ToString('yyyy-MM-dd') + '.md')))
            }
        } catch { }
    }
    <#  Dosya adi BUGUNUN gunu (pencere dundan baslar ama dosya her gun bir tane). #>
    $mdPath = Write-DailyReportFile -Day $At.Date -PeriodStart $periodStart -PeriodEnd $At -CurrentOk $CurrentOk -CurrentSummary $CurrentSummary -LogLines $logLines -OutageReports $reports -NetworkInfo $netInfo
    $digest = Get-DailyDigest -LogLines $logLines -OutageReports $reports -PeriodStart $periodStart -PeriodEnd $At -CurrentOk $CurrentOk -CurrentSummary $CurrentSummary -HostName $env:COMPUTERNAME -Version $script:AppVersion -NetworkInfo $netInfo
    try {
        $null = Invoke-StateUpdate {
            param($st)
            $st.LastDailyReport = $mdPath
            $st.LastDailyReportAt = $At.ToString('o')
            $st.LastDailyReportEnd = $At.ToString('o')
            $st.LastDailySummary = [string]$digest.Summary
        }
    } catch { }
    try {
        $old = @(Get-ChildItem -LiteralPath $dir -Filter 'daily-*.md' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -Skip 90)
        foreach ($f in $old) { try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue; Remove-Item -LiteralPath ([System.IO.Path]::ChangeExtension($f.FullName, '.json')) -Force -ErrorAction SilentlyContinue } catch { } }
    } catch { }
    Write-Log 'INFO' ('gunluk durum raporu hazir: ' + $mdPath + ' | ' + $digest.Summary)
    return $mdPath
}

function New-MonthlyDayRow {
    <#  Aylik raporun "gun bazli dagilim" tablosunun tek satiri. #>
    param([string]$DateKey = '', [string]$Label = '')
    return [pscustomobject]@{
        date = $DateKey; label = $Label; incidents = 0
        autoReboots = 0; manualReboots = 0; unknownReboots = 0
        reboots = 0; downtimeMinutes = 0
    }
}

function Merge-MonthlyEventList {
    <#
        Iki olay listesi birlestirilir; ayni BASLANGIC zamanini tasiyan kayitlar TEK
        sayilir (ikinci kopya eklenmez).

        NEDEN: Ay raporu iki kaynaktan beslenebilir: (a) o an gunluk loglardan yeniden
        hesaplanan liste, (b) onceki gun yazilmis aylik raporun JSON'unda saklanan
        liste. Log rotasyonu (LogGunDays) ilk gunlerin loglarini sildiginde (b) o
        gunleri kurtarir; ama ikisi birlikte kullanilirsa ayni kesinti iki kez
        sayilir. Tekillestirme anahtari: olayin baslangic zamani (yerel, saniye).
    #>
    param([object[]]$Base = @(), [object[]]$Add = @())
    $result = New-Object System.Collections.ArrayList
    $index = @{}
    foreach ($src in @(@($Base), @($Add))) {
        foreach ($e in @($src)) {
            if (-not $e) { continue }
            $t = ConvertTo-DailyLocalDateTime $e.startedAt
            if (-not $t) { $t = ConvertTo-DailyLocalDateTime $e.at }
            if (-not $t) { [void]$result.Add($e); continue }
            $key = $t.ToString('yyyy-MM-dd HH:mm:ss')
            if (-not $index.ContainsKey($key)) {
                $index[$key] = @{ pos = $result.Count; item = $e }
                [void]$result.Add($e)
                continue
            }
            # Ayni olay: daha cok bilgi tasiyan kopyayi tercih et (bitis zamani olan).
            $cur = $index[$key].item
            $curEnded = ConvertTo-DailyLocalDateTime $cur.endedAt
            $newEnded = ConvertTo-DailyLocalDateTime $e.endedAt
            if ((-not $curEnded) -and $newEnded) {
                $result[$index[$key].pos] = $e
                $index[$key].item = $e
            }
        }
    }
    return @($result)
}

function Get-MonthlyStats {
    <#
        AYLIK ISTATISTIK HESABI (saf / yan etkisiz; test edilebilir).

        Gunluk raporun "bugun" odakli karsiligi: bir ay icindeki ariza (kesinti),
        yeniden baslatma (otomatik / elle) ve elle baslatilan onarim sayilarini
        uretir.

        AYRIK BIR AYRISTIRICI YAZILMADI: olay listeleri gunluk raporun AYNI kodu
        (Get-DailyDigest) ile uretilir. Aksi halde "gunluk 3 kesinti / aylik 11
        kesinti" gibi birbirini tutmayan sayilar cikardi.
    #>
    param(
        [object[]]$Incidents = @(),
        [object[]]$Reboots = @(),
        [int]$ManualRepairCount = 0,
        [int]$PanelRestartCount = 0,
        [datetime]$PeriodStart = (Get-Date).Date,
        [datetime]$PeriodEnd = (Get-Date),
        [string]$HostName = $env:COMPUTERNAME,
        [string]$Version = $script:AppVersion
    )
    $incidents = @(@($Incidents) | Where-Object { $_ })
    $reboots = @(@($Reboots) | Where-Object { $_ })

    # ---------- YENIDEN BASLATMA KAYNAKLARI ----------
    $rebootCount = $reboots.Count
    $autoRebootCount = 0
    $manualRebootCount = 0
    $unknownRebootCount = 0
    $inferredRebootCount = 0
    foreach ($r in $reboots) {
        switch ([string]$r.source) {
            'otomatik' { $autoRebootCount++ }
            'elle' { $manualRebootCount++ }
            default { $unknownRebootCount++ }
        }
        try { if ([bool]$r.sourceInferred) { $inferredRebootCount++ } } catch { }
    }

    # ---------- KESINTI SURELERI ----------
    $incidentCount = $incidents.Count
    $recoveredCount = 0
    $unresolvedCount = 0
    $measuredCount = 0
    $totalDowntimeMinutes = 0
    $maxDowntimeMinutes = 0
    $maxDowntimeSpan = ''
    foreach ($i in $incidents) {
        if ([bool]$i.recovered) { $recoveredCount++ } else { $unresolvedCount++ }
        $s = ConvertTo-DailyLocalDateTime $i.startedAt
        $e = ConvertTo-DailyLocalDateTime $i.endedAt
        if ($s -and $e) {
            $m = [Math]::Max(1, [int][Math]::Ceiling(($e - $s).TotalMinutes))
            $measuredCount++
            $totalDowntimeMinutes += $m
            if ($m -gt $maxDowntimeMinutes) { $maxDowntimeMinutes = $m; $maxDowntimeSpan = [string]$i.span }
        }
    }
    $avgDowntimeMinutes = 0
    if ($measuredCount -gt 0) { $avgDowntimeMinutes = [int][Math]::Round(($totalDowntimeMinutes / $measuredCount)) }

    # ---------- GUN BAZLI DAGILIM ----------
    $dayRows = New-Object System.Collections.ArrayList
    $dayMap = @{}
    $dayCount = 1
    <#
        GUN SAYISI: donemin gercek uzunlugu. ONCEDEN ($PeriodEnd.Date -
        $PeriodStart.Date) + 1 kullaniliyordu; ay kapanisi tam 00:00 oldugunda
        (01.11 00:00) bir sonraki ayin ilk gunu de tabloya ekleniyordu
        (Ekim raporunda 2026-11-01 satiri). Ceil farki, tam gun sinirinda
        fazladan gun uretmez.
    #>
    try { $dayCount = [int][Math]::Ceiling(($PeriodEnd - $PeriodStart).TotalDays) } catch { $dayCount = 1 }
    if ($dayCount -lt 1) { $dayCount = 1 }
    if ($dayCount -gt 400) { $dayCount = 400 }
    for ($d = 0; $d -lt $dayCount; $d++) {
        $date = $PeriodStart.Date.AddDays($d)
        $key = $date.ToString('yyyy-MM-dd')
        $row = New-MonthlyDayRow -DateKey $key -Label $date.ToString('dd.MM')
        $dayMap[$key] = $row
        [void]$dayRows.Add($row)
    }
    foreach ($i in $incidents) {
        $s = ConvertTo-DailyLocalDateTime $i.startedAt
        if (-not $s) { continue }
        $key = $s.ToString('yyyy-MM-dd')
        if (-not $dayMap.ContainsKey($key)) {
            $row = New-MonthlyDayRow -DateKey $key -Label $s.ToString('dd.MM')
            $dayMap[$key] = $row
            [void]$dayRows.Add($row)
        }
        $r2 = $dayMap[$key]
        $r2.incidents = [int]$r2.incidents + 1
        $se = ConvertTo-DailyLocalDateTime $i.endedAt
        if ($se) {
            $m = [Math]::Max(1, [int][Math]::Ceiling(($se - $s).TotalMinutes))
            $r2.downtimeMinutes = [int]$r2.downtimeMinutes + $m
        }
    }
    foreach ($r in $reboots) {
        $s = ConvertTo-DailyLocalDateTime $r.at
        if (-not $s) { continue }
        $key = $s.ToString('yyyy-MM-dd')
        if (-not $dayMap.ContainsKey($key)) {
            $row = New-MonthlyDayRow -DateKey $key -Label $s.ToString('dd.MM')
            $dayMap[$key] = $row
            [void]$dayRows.Add($row)
        }
        $r2 = $dayMap[$key]
        $r2.reboots = [int]$r2.reboots + 1
        switch ([string]$r.source) {
            'otomatik' { $r2.autoReboots = [int]$r2.autoReboots + 1 }
            'elle' { $r2.manualReboots = [int]$r2.manualReboots + 1 }
            default { $r2.unknownReboots = [int]$r2.unknownReboots + 1 }
        }
    }
    $daysWithIncident = @($dayRows | Where-Object { [int]$_.incidents -gt 0 }).Count
    $healthyDays = $dayCount - $daysWithIncident

    # ---------- ARIZA SINIFI / BASARISIZ KONTROL DAGILIMI ----------
    $classCounts = @{}
    foreach ($i in $incidents) {
        $c = [string]$i.class
        if (-not $c) { $c = 'siniflandirilamadi' }
        if (-not $classCounts.ContainsKey($c)) { $classCounts[$c] = 0 }
        $classCounts[$c] = [int]$classCounts[$c] + 1
    }
    $missingCounts = @{}
    foreach ($i in $incidents) {
        $m = [string]$i.missing
        if (-not $m) { continue }
        foreach ($part in @($m -split ',')) {
            $p = ([string]$part).Trim()
            if (-not $p) { continue }
            if (-not $missingCounts.ContainsKey($p)) { $missingCounts[$p] = 0 }
            $missingCounts[$p] = [int]$missingCounts[$p] + 1
        }
    }

    # ---------- OZET ----------
    <#  Panelde tek uzun cumle yerine satirlar halinde gosterilir; UI "Etiket:"
        kismini kalin yazar. Markdown tarafinda da satir sonlari korunur. #>
    $summaryLine = "$incidentCount arıza, $rebootCount yeniden başlatma"
    if ($rebootCount -gt 0) {
        $parts = @()
        if ($autoRebootCount -gt 0) { $parts += "$autoRebootCount otomatik" }
        if ($manualRebootCount -gt 0) { $parts += "$manualRebootCount elle/dış kaynak" }
        if ($unknownRebootCount -gt 0) { $parts += "$unknownRebootCount kaynağı bilinmiyor" }
        $summaryLine += ' (' + ($parts -join ', ') + ')'
    }
    $summaryLines = @($summaryLine + '.')
    $summaryLines += ('Elle kapatma/açma: ' + $manualRebootCount + ' kez.')
    if ($inferredRebootCount -gt 0) { $summaryLines += "($inferredRebootCount restart kaynağı log analizinden çıkarıldı)." }
    if ($ManualRepairCount -gt 0) { $summaryLines += ('Elle ağ onarımı: ' + $ManualRepairCount + ' kez.') }
    $summary = $summaryLines -join "`r`n"

    # ---------- MARKDOWN ----------
    $classLabels = @{
        'upstream' = 'yön üst ağ / firewall / ISS'
        'local-link' = 'yerel bağlantı (adaptör)'
        'local-dhcp' = 'IP / DHCP'
        'local-segment' = 'yerel ağ bölümü'
        'siniflandirilamadi' = 'sınıflandırılamadı'
    }
    $md = New-Object System.Collections.ArrayList
    [void]$md.Add("# Aylık istatistik raporu — $HostName")
    [void]$md.Add('')
    [void]$md.Add(('- Dönem: **' + $PeriodStart.ToString('dd.MM.yyyy HH:mm') + ' – ' + $PeriodEnd.ToString('dd.MM.yyyy HH:mm') + '**'))
    [void]$md.Add(('- Üretildi: ' + $PeriodEnd.ToString('dd.MM.yyyy HH:mm') + ' | sürüm: ' + $Version))
    [void]$md.Add('')
    [void]$md.Add('## Kısa özet')
    [void]$md.Add('')
    [void]$md.Add(([string]$summary -replace "`r?`n", "  `r`n"))
    [void]$md.Add('')
    [void]$md.Add('## Sayaçlar')
    [void]$md.Add('')
    [void]$md.Add('| Ölçüt | Değer |')
    [void]$md.Add('| --- | --- |')
    [void]$md.Add('| Arıza (ağ kesintisi) | ' + $incidentCount + ' |')
    [void]$md.Add('| Gerçek yeniden başlatma | ' + $rebootCount + ' |')
    [void]$md.Add('| ↳ otomatik (watchdog) | ' + $autoRebootCount + ' |')
    [void]$md.Add('| ↳ elle kapatma/açma (dış kaynak) | ' + $manualRebootCount + ' |')
    [void]$md.Add('| ↳ kaynağı bilinmiyor | ' + $unknownRebootCount + ' |')
    if ($inferredRebootCount -gt 0) {
        [void]$md.Add('| ↳ bunlardan log analizinden çıkarılan | ' + $inferredRebootCount + ' |')
    }
    [void]$md.Add('| Elle başlatılan ağ onarımı | ' + $ManualRepairCount + ' |')
    [void]$md.Add('| Panel düğmesiyle istenen restart | ' + $PanelRestartCount + ' |')
    [void]$md.Add('| Kurtarılan arıza | ' + $recoveredCount + ' |')
    [void]$md.Add('| Devam eden arıza | ' + $unresolvedCount + ' |')
    [void]$md.Add('| Toplam kesinti süresi | ' + $totalDowntimeMinutes + ' dk |')
    [void]$md.Add('| Ortalama kesinti süresi | ' + $avgDowntimeMinutes + ' dk |')
    [void]$md.Add('| En uzun kesinti | ' + $maxDowntimeMinutes + ' dk |')
    [void]$md.Add('| Arıza görülen gün | ' + $daysWithIncident + ' / ' + $dayCount + ' |')
    [void]$md.Add('| Arızasız gün | ' + $healthyDays + ' / ' + $dayCount + ' |')
    [void]$md.Add('')
    [void]$md.Add('## Günlük dağılım')
    [void]$md.Add('')
    [void]$md.Add('| Gün | Arıza | Kesinti süresi | Otomatik restart | Elle aç-kapa | Kaynağı bilinmiyor |')
    [void]$md.Add('| --- | --- | --- | --- | --- | --- |')
    foreach ($row in $dayRows) {
        [void]$md.Add(('| ' + $row.date + ' | ' + $row.incidents + ' | ' + $row.downtimeMinutes + ' dk | ' + $row.autoReboots + ' | ' + $row.manualReboots + ' | ' + $row.unknownReboots + ' |'))
    }
    [void]$md.Add('')
    [void]$md.Add('## Arıza sınıfı dağılımı')
    [void]$md.Add('')
    if ($classCounts.Count -eq 0) {
        [void]$md.Add('- Sınıflandırılmış arıza yok.')
    } else {
        [void]$md.Add('| Sınıf | Adet |')
        [void]$md.Add('| --- | --- |')
        foreach ($k in @($classCounts.Keys | Sort-Object)) {
            $label = $k
            if ($classLabels.ContainsKey($k)) { $label = $classLabels[$k] }
            [void]$md.Add(('| ' + $label + ' | ' + $classCounts[$k] + ' |'))
        }
    }
    [void]$md.Add('')
    [void]$md.Add('## Başarısız kontroller')
    [void]$md.Add('')
    if ($missingCounts.Count -eq 0) {
        [void]$md.Add('- Kayıtlı başarısız kontrol yok.')
    } else {
        [void]$md.Add('| Kontrol | Adet |')
        [void]$md.Add('| --- | --- |')
        foreach ($k in @($missingCounts.Keys | Sort-Object)) {
            [void]$md.Add(('| ' + $k + ' | ' + $missingCounts[$k] + ' |'))
        }
    }
    [void]$md.Add('')
    [void]$md.Add('## En sorunlu günler')
    [void]$md.Add('')
    <#
        EN SORUNLU GUNLER: once sayiya gore en kotu 5 gun secilir, sonra liste
        ESKIDEN YENIYE siralanir. ONCEDEN dogrudan sayiya gore yaziliyordu
        (30, 21, 18, 13...) ve rapor "geçmişten bugüne" okunmuyordu.
    #>
    $top = @($dayRows | Where-Object { [int]$_.incidents -gt 0 } | Sort-Object incidents, reboots -Descending | Select-Object -First 5)
    $top = @($top | Sort-Object { [string]$_.date })
    if ($top.Count -eq 0) {
        [void]$md.Add('- Arıza kaydı olmayan dönem.')
    } else {
        foreach ($row in $top) {
            [void]$md.Add(('- ' + $row.date + ' — ' + $row.incidents + ' arıza, ' + $row.downtimeMinutes + ' dk kesinti, ' + $row.reboots + ' yeniden başlatma (' + $row.autoReboots + ' otomatik, ' + $row.manualReboots + ' elle).'))
        }
    }
    [void]$md.Add('')
    [void]$md.Add('## Yeniden başlatma kaynakları')
    [void]$md.Add('')
    if ($rebootCount -eq 0) {
        [void]$md.Add('- Bu dönemde gerçek yeniden başlatma olmadı.')
    } else {
        foreach ($r in $reboots) {
            $rt = [string]$r.at
            try { $rt = ([datetime]::Parse([string]$r.at, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).ToLocalTime().ToString('dd.MM.yyyy HH:mm') } catch { }
            $kaynakEtiket = switch ([string]$r.source) {
                'otomatik' { 'otomatik — watchdog' }
                'elle' { 'elle/dış kaynak — watchdog değil' }
                default { 'kaynak bilinmiyor' }
            }
            try { if ([bool]$r.sourceInferred) { $kaynakEtiket += ' (log analizinden çıkarıldı)' } } catch { }
            [void]$md.Add(('- ' + $rt + ' — yeniden başlatma (' + $kaynakEtiket + ').'))
        }
    }
    [void]$md.Add('')
    [void]$md.Add('Not: "Elle kapatma/açma" sayısı, watchdog dışında gerçekleşen açılışları (elle kapatma-açma, elle restart, Windows Update, güç kesintisi) kapsar; panel düğmesiyle istenen restartlar bu sayıya dahildir ve ayrıca listelenir.')
    [void]$md.Add('Not: İstatistikler watchdog günlüğünden ve kesinti raporlarından hesaplanır. Log saklama süresi (LogGunDays) kısa tutulursa ayın ilk günlerine ait kayıtlar arşivden silinmiş olabilir.')

    return [pscustomobject]@{
        Summary = $summary
        Markdown = ($md -join "`r`n")
        PeriodStart = $PeriodStart; PeriodEnd = $PeriodEnd
        IncidentCount = $incidentCount; RebootCount = $rebootCount
        AutoRebootCount = $autoRebootCount; ManualRebootCount = $manualRebootCount; UnknownRebootCount = $unknownRebootCount
        InferredRebootCount = $inferredRebootCount
        ManualRepairCount = $ManualRepairCount; PanelRestartCount = $PanelRestartCount
        RecoveredCount = $recoveredCount; UnresolvedCount = $unresolvedCount
        TotalDowntimeMinutes = $totalDowntimeMinutes; AvgDowntimeMinutes = $avgDowntimeMinutes
        MaxDowntimeMinutes = $maxDowntimeMinutes; MaxDowntimeSpan = $maxDowntimeSpan
        DayCount = $dayCount; DaysWithIncident = $daysWithIncident; HealthyDays = $healthyDays
        ByDay = @($dayRows); ByClass = $classCounts; ByMissing = $missingCounts
        Incidents = @($incidents); Reboots = @($reboots)
    }
}

function Get-MonthlyDigest {
    <#
        Aylik raporun veri toplama kismi: ham gunluk + kesinti raporlarindan olay
        listelerini cikarir ve elle yapilan islemleri sayar.

        ELLE SAYIMLARI:
          - "elle ag onarimi basladi"  -> kullanici/panelin bastlattigi ağ onarimi
          - "elle restart istendi"      -> panel dugmesiyle istenen restart
        (Elle kapatma/acma sayisi ise reboot listesindeki kaynak=elle kayitlarindan gelir.)
    #>
    param(
        [string[]]$LogLines = @(),
        [object[]]$OutageReports = @(),
        [datetime]$PeriodStart = (Get-Date).Date,
        [datetime]$PeriodEnd = (Get-Date),
        [string]$HostName = $env:COMPUTERNAME,
        [string]$Version = $script:AppVersion
    )
    $daily = Get-DailyDigest -LogLines $LogLines -OutageReports $OutageReports -PeriodStart $PeriodStart -PeriodEnd $PeriodEnd -CurrentOk $true -CurrentSummary '' -HostName $HostName -Version $Version -NetworkInfo $null
    $manualRepairCount = 0
    $panelRestartCount = 0
    foreach ($line in @($LogLines)) {
        $text = [string]$line
        if ($text -notmatch '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') { continue }
        $when = $null
        try { $when = [datetime]::SpecifyKind([datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture), [DateTimeKind]::Local) } catch { continue }
        if ($when -lt $PeriodStart -or $when -gt $PeriodEnd) { continue }
        if ($text -match 'elle ag onarimi basladi') { $manualRepairCount++ }
        if ($text -match 'elle restart istendi') { $panelRestartCount++ }
    }
    return Get-MonthlyStats -Incidents @($daily.Incidents) -Reboots @($daily.Reboots) -ManualRepairCount $manualRepairCount -PanelRestartCount $panelRestartCount -PeriodStart $PeriodStart -PeriodEnd $PeriodEnd -HostName $HostName -Version $Version
}

function Write-MonthlyReportFile {
    <#  Aylik istatistik raporunun dosyalarini (md + json) yazar. #>
    param(
        [datetime]$Month = (Get-Date),
        [object]$Digest = $null
    )
    if (-not $Digest) { return '' }
    $dir = Join-Path $BaseDir 'diag'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $base = Join-Path $dir ('monthly-' + $Month.ToString('yyyy-MM'))
    $jsonPath = $base + '.json'
    $mdPath = $base + '.md'
    $report = [ordered]@{
        generated = $Digest.PeriodEnd.ToString('o')
        periodStart = $Digest.PeriodStart.ToString('o')
        periodEnd = $Digest.PeriodEnd.ToString('o')
        month = $Month.ToString('yyyy-MM')
        host = $env:COMPUTERNAME
        version = $script:AppVersion
        summary = $Digest.Summary
        incidentCount = $Digest.IncidentCount
        rebootCount = $Digest.RebootCount
        autoRebootCount = $Digest.AutoRebootCount
        manualRebootCount = $Digest.ManualRebootCount
        unknownRebootCount = $Digest.UnknownRebootCount
        inferredRebootCount = $Digest.InferredRebootCount
        manualRepairCount = $Digest.ManualRepairCount
        panelRestartCount = $Digest.PanelRestartCount
        recoveredCount = $Digest.RecoveredCount
        unresolvedCount = $Digest.UnresolvedCount
        totalDowntimeMinutes = $Digest.TotalDowntimeMinutes
        avgDowntimeMinutes = $Digest.AvgDowntimeMinutes
        maxDowntimeMinutes = $Digest.MaxDowntimeMinutes
        dayCount = $Digest.DayCount
        daysWithIncident = $Digest.DaysWithIncident
        healthyDays = $Digest.HealthyDays
        byDay = @($Digest.ByDay)
        byClass = $Digest.ByClass
        byMissing = $Digest.ByMissing
        incidents = @($Digest.Incidents)
        reboots = @($Digest.Reboots)
        markdownPath = $mdPath
        markdown = $Digest.Markdown
    }
    $json = $report | ConvertTo-Json -Depth 8
    foreach ($item in @(@{ Path = $jsonPath; Content = $json }, @{ Path = $mdPath; Content = $Digest.Markdown })) {
        $tmp = $item.Path + '.tmp.' + [guid]::NewGuid().ToString('N')
        [System.IO.File]::WriteAllText($tmp, [string]$item.Content, (New-Object System.Text.UTF8Encoding($true)))
        try { if (Test-Path -LiteralPath $item.Path) { [System.IO.File]::Replace($tmp, $item.Path, $null) } else { [System.IO.File]::Move($tmp, $item.Path) } }
        catch { try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }; [System.IO.File]::WriteAllText($item.Path, [string]$item.Content, (New-Object System.Text.UTF8Encoding($true))) }
    }
    return $mdPath
}

function Write-MonthlyReport {
    <#
        Aylik istatistik raporu.

        - Her gun 08:00 sonrasi BU AYIN raporu yenilenir (donem: ayin 1'i 00:00 -> simdi).
        - Ay degistiginde ONCEKI AY KAPATILIR: donem ay sonuna sabitlenir ve o ayin
          sayilari dondurulur.
        - Kapatma sirasinda log rotasyonu ilk gunleri silmisse, onceki gun yazilmis
          raporun JSON'undaki kayitlar (Merge-MonthlyEventList) birestirilerek kurtarilir.

        Gunluk raporla ayni mantik: 08:00 oncesi uretilmez, 60 dk icinde tekrar
        uretilmez (aylik hesap butce/log okuma maliyeti).
    #>
    param([datetime]$At = (Get-Date))
    if ($At.TimeOfDay -lt [TimeSpan]::FromHours(8)) { return '' }
    $dir = Join-Path $BaseDir 'diag'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }

    $monthStart = $At.Date.AddDays(-($At.Day - 1))
    $prevStart = $monthStart.AddMonths(-1)

    $logLines = @(Get-DailyLogLines -PeriodStart $prevStart)
    $reports = @()
    try {
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter 'outage-*.json' -File -ErrorAction SilentlyContinue)) {
            try { $reports += (Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { }
        }
    } catch { }

    # ---------- ONCEKI AYI KAPAT ----------
    $prevBase = Join-Path $dir ('monthly-' + $prevStart.ToString('yyyy-MM'))
    $prevJson = $prevBase + '.json'
    $prevClosed = $false
    $cachedIncidents = @()
    $cachedReboots = @()
    $cachedManual = 0
    $cachedPanel = 0
    if (Test-Path -LiteralPath $prevJson) {
        try {
            $old = Get-Content -LiteralPath $prevJson -Raw -Encoding UTF8 | ConvertFrom-Json
            $pe = ConvertTo-DailyLocalDateTime $old.periodEnd
            if ($pe -and $pe -ge $monthStart) { $prevClosed = $true }
            if ($old.PSObject.Properties.Name -contains 'incidents') { $cachedIncidents = @($old.incidents | Where-Object { $_ }) }
            if ($old.PSObject.Properties.Name -contains 'reboots') { $cachedReboots = @($old.reboots | Where-Object { $_ }) }
            try { $cachedManual = [int]$old.manualRepairCount } catch { }
            try { $cachedPanel = [int]$old.panelRestartCount } catch { }
        } catch { }
    }
    if (-not $prevClosed) {
        <#
            BOS AY ICIN KALICI ISARET. Ay kapandiktan SONRA o donemin log kayitlari
            ARTAMAZ (yalnizca rotasyonla azalir). Bu yuzden "kayit yok" tespiti bir kez
            yapildiysa tekrar denenmez: aksi halde her 5 dakikalik dongude ay-sonu
            istatistigi bastan hesaplanir ve log'a ayni INFO satiri yazilirdi. Isaret
            dosyasi ay bazli isimlidir (new month -> yeni isim); o ay icin bir rapor
            JSON'u sonradan ortaya cikarsa (yedek geri yukleme) isaret gecsersizlesir.
        #>
        $prevNoDataMarker = $prevBase + '.nodata'
        $prevNoDataSkip = $false
        if ((Test-Path -LiteralPath $prevNoDataMarker) -and (-not $cachedIncidents.Count) -and (-not $cachedReboots.Count)) {
            # Kayit yok tespit edilmisti; diges'i bastan hesaplamadan gec. (Fonksiyon
            # SONRAKI bolume devam etmeli: bu ayin raporu yine yenilenmeli.)
            $prevNoDataSkip = $true
        }
        if (-not $prevNoDataSkip) {
            $prevFresh = Get-MonthlyDigest -LogLines $logLines -OutageReports $reports -PeriodStart $prevStart -PeriodEnd $monthStart -HostName $env:COMPUTERNAME -Version $script:AppVersion
            $mergedIncidents = Merge-MonthlyEventList -Base $cachedIncidents -Add @($prevFresh.Incidents)
            $mergedReboots = Merge-MonthlyEventList -Base $cachedReboots -Add @($prevFresh.Reboots)
            $prevDigest = Get-MonthlyStats -Incidents $mergedIncidents -Reboots $mergedReboots -ManualRepairCount ([Math]::Max($cachedManual, $prevFresh.ManualRepairCount)) -PanelRestartCount ([Math]::Max($cachedPanel, $prevFresh.PanelRestartCount)) -PeriodStart $prevStart -PeriodEnd $monthStart -HostName $env:COMPUTERNAME -Version $script:AppVersion
            <#
                BOS AY RAPORU YAZILMAZ. Watchdog ayin tamaminda calismadiysa (ilk kurulum,
                makine kapali) o ay icin "0 arıza" yazan bir rapor YANILTICI olur: kayit
                yoktur, arıza yoktur demek degildir. Veri varsa (veya o ay icin daha once
                rapor yazildiysa) rapor uretilir.
            #>
            $prevHasData = ($prevDigest.IncidentCount -gt 0) -or ($prevDigest.RebootCount -gt 0) -or ($prevDigest.ManualRepairCount -gt 0) -or ($cachedIncidents.Count -gt 0) -or ($cachedReboots.Count -gt 0)
            if ($prevHasData) {
                $null = Write-MonthlyReportFile -Month $prevStart -Digest $prevDigest
                try { Remove-Item -LiteralPath $prevNoDataMarker -Force -ErrorAction SilentlyContinue } catch { }
                Write-Log 'INFO' ('onceki ayin istatistik raporu kapatildi: ' + ($prevBase + '.md') + ' | ' + $prevDigest.Summary)
            } else {
                try { [System.IO.File]::WriteAllText($prevNoDataMarker, ('kayit yok; isaret zamanı: ' + (Get-Date).ToString('o')), (New-Object System.Text.UTF8Encoding($true))) } catch { }
                Write-Log 'INFO' ('onceki ay icin kayit bulunamadi; aylik rapor uretilmedi: ' + $prevStart.ToString('yyyy-MM'))
            }
        }
    }

    # ---------- BU AYIN RAPORU ----------
    $monthBase = Join-Path $dir ('monthly-' + $At.ToString('yyyy-MM'))
    $monthJson = $monthBase + '.json'
    $monthMd = $monthBase + '.md'
    if (Test-Path -LiteralPath $monthJson) {
        try {
            $ageMin = ((Get-Date) - (Get-Item -LiteralPath $monthJson).LastWriteTime).TotalMinutes
            if ($ageMin -le 60) {
                $existing = Get-Content -LiteralPath $monthJson -Raw -Encoding UTF8 | ConvertFrom-Json
                if (-not (Test-Path -LiteralPath $monthMd) -and $existing.markdown) {
                    [System.IO.File]::WriteAllText($monthMd, [string]$existing.markdown, (New-Object System.Text.UTF8Encoding($true)))
                }
                $null = Invoke-StateUpdate {
                    param($st)
                    $st.LastMonthlyReport = $monthMd
                    $st.LastMonthlyReportAt = [string]$existing.generated
                    $st.LastMonthlySummary = [string]$existing.summary
                }
                return $monthMd
            }
        } catch { }
    }
    $digest = Get-MonthlyDigest -LogLines $logLines -OutageReports $reports -PeriodStart $monthStart -PeriodEnd $At -HostName $env:COMPUTERNAME -Version $script:AppVersion
    $mdPath = Write-MonthlyReportFile -Month $At -Digest $digest
    $null = Invoke-StateUpdate {
        param($st)
        $st.LastMonthlyReport = $mdPath
        $st.LastMonthlyReportAt = $At.ToString('o')
        $st.LastMonthlySummary = [string]$digest.Summary
    }
    <#  Eski aylik raporlari temizle (24 ay sakla). Bos-ay isaretleri de ay ismiyle
        eskir; raporla birlikte temizlenir ki diag klasoru birikmesin. #>
    try {
        $oldFiles = @(Get-ChildItem -LiteralPath $dir -Filter 'monthly-*.md' -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -Skip 24)
        foreach ($f in $oldFiles) {
            try {
                Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath ([System.IO.Path]::ChangeExtension($f.FullName, '.json')) -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath ([System.IO.Path]::ChangeExtension($f.FullName, '.nodata')) -Force -ErrorAction SilentlyContinue
            } catch { }
        }
    } catch { }
    Write-Log 'INFO' ('aylik istatistik raporu hazir: ' + $mdPath + ' | ' + $digest.Summary)
    return $mdPath
}

function Invoke-PreRebootRepair {
    <#
        SON CARE reboot'tan ONCE reboot'siz kademeler 1-4'ü (DNS/ARP, varsayilan fiziksel
        NIC, servisler, DHCP renew) tek sefer daha hizli yoklar; cift dogrulamali kurtulus
        gorurse reboot iptal edilir. Winsock/IP catalog reseti burada YOKTUR; reboot gerektirir.
        Repair kilidi (Invoke-RepairRungLocked) kullanilir: baska bir reboot-siz onarim
        suruyorsa bu son-care denemesi ertelenir; onarim bitince sonraki dongu tekrar dener.
        Iptal dosyasi KONTROL EDILMEZ (bu otomatik
        bir girisimdir; eski bir iptal kaydi reboot oncesi sansi oldurmemelidir).
    #>
    param([string[]]$BadNames = @())
    $t0 = Get-Date
    $rungs = @()
    $actions = @()
    try {
        foreach ($r in @(1, 2, 3, 4)) {
            # Sure tavani (180 sn): DHCP yenileme gibi adimlar yanitsiz agda takilabilir;
            # reboot'u gereksiz yere geciktirmemek icin asilirsa birakilir.
            if ([int]((Get-Date) - $t0).TotalSeconds -gt 180) { Write-Log 'WARN' 'restart oncesi hizli onarim sure sinirina takildi (180 sn); reboot yoluna devam ediliyor'; break }
            Write-Log 'INFO' ('restart oncesi kademe ' + $r + ': ' + (Get-RepairRungName $r))
            $steps = @(Invoke-RepairRungLocked -Rung $r)
            if (@($steps | Where-Object { [string]$_ -match 'baska bir onarim suruyor' }).Count -gt 0) {
                $el = [int]((Get-Date) - $t0).TotalSeconds
                Write-Log 'INFO' 'restart ertelendi: baska bir reboot-siz ag onarimi halen calisiyor; once onun bitmesi beklenecek'
                return [pscustomobject]@{ Recovered = $false; Rungs = $rungs; Actions = $actions; ElapsedSec = $el; Skipped = $true }
            }
            $rungs += $r
            $actions += $steps
            Write-Log 'INFO' ('restart oncesi kademe ' + $r + ' uygulandi: ' + $(if ($steps.Count) { $steps -join '; ' } else { 'islem yok' }))
            Start-Sleep -Seconds 2
            $q = $null
            try { $q = Get-QuickNetState -TimeoutMs 1200 } catch { }
            if ($q -and $q.Ip -and $q.Dns -and $q.Signal) {
                <#
                    CIFT DOGRULAMA. Tek yoklama, onarim sirasinda adaptor acilip kapanirken
                    olusan gecici "up" anini yakalayip YANLIS kurtulus ilan edebiliyordu
                    (12 Eki 00:40:34: "KURTARDI" denildi ama sonraki tam dongu hala bozuktu;
                    reboot 1 dongu gecikti). Test-RecoveryBeforeReboot ile ayni kural:
                    iki ust uste saglikli yoklama gerekir.
                #>
                Start-Sleep -Seconds 2
                $q2 = $null
                try { $q2 = Get-QuickNetState -TimeoutMs 1200 } catch { }
                if ($q2 -and $q2.Ip -and $q2.Dns -and $q2.Signal) {
                    $el = [int]((Get-Date) - $t0).TotalSeconds
                    Write-Log 'INFO' ('restart oncesi hizli onarim KURTARDI (kademe ' + ($rungs -join ',') + ', ' + $el + ' sn; cift dogrulamali)')
                    return [pscustomobject]@{ Recovered = $true; Rungs = $rungs; Actions = $actions; ElapsedSec = $el; Skipped = $false }
                }
                Write-Log 'INFO' ('restart oncesi kademe ' + $r + ' sonrasi ilk yoklama saglikli ama ikincisi bozuk (ag dalgalaniyor); devam ediliyor')
            }
        }
    } catch { }
    $el = [int]((Get-Date) - $t0).TotalSeconds
    return [pscustomobject]@{ Recovered = $false; Rungs = $rungs; Actions = $actions; ElapsedSec = $el; Skipped = $false }
}

function Get-RepairRungName {
    <#  Onarim kademesinin adlari (panel canli izinde gosterir). #>
    param([int]$Rung)
    switch ($Rung) {
        1 { return 'DNS ve ARP/neighbor onbellegini temizleme' }
        2 { return 'varsayilan fiziksel adaptoru AC (kapalıysa) ve miniportu yeniden baslat' }
        3 { return 'DHCP/DNS/NLA/WLAN/802.1X servislerini tazeleme' }
        4 { return 'yalnizca varsayilan fiziksel adaptorde DHCP adresini yenileme' }
        5 { return 'Winsock/IP catalog reseti (reboot gerektirir; reboot-siz onarim disinda)' }
        default { return 'bilinmeyen kademe' }
    }
}

function Invoke-NetworkRepair {
    param([int]$Rung)
    $done = @()
    switch ($Rung) {
        1 {
            try { ipconfig /flushdns 2>&1 | Out-Null; $done += 'DNS onbellegi temizlendi' } catch { }
            try {
                try { arp -d * 2>&1 | Out-Null } catch { }
                try { Get-NetNeighbor -ErrorAction SilentlyContinue | Where-Object { $_.State -ne 'Permanent' } | ForEach-Object { try { Remove-NetNeighbor -IPAddress $_.IPAddress -Confirm:$false -ErrorAction SilentlyContinue } catch { } } } catch { }
                $done += 'ARP/neighbor onbellegi temizlendi'
            } catch { }
        }
        2 {
            <#
                ADAPTOR YENILEME — GÜVENLI. KESINLIKLE PnP DISABLE KULLANMAZ: 18 Eki
                22:24'te Disable-PnpDevice adaptörü kapatti, Enable-PnpDevice ya
                gerceklesmedi ya da adaptör tekrar 'Disabled' olarak kaldi (18 Eki gecesi
                NIC kapis kald; sabah elle acildi, 5 ardisik reboot dongusu). Disabled
                durum bir acilis sürücüsü değildir, dolayisiyla REBOOT'TA BILE GERI GELMEZ.
                Yeni kural:
                  1) Fiziksel adaptörü bul (Up değilse bile — kapalı adaptörü bulabilmek gerekir).
                  2) Up değilse önce AC (Enable-NetAdapter, yedek Enable-PnpDevice).
                  3) Up ise miniport'u yeniden baslat (Restart-NetAdapter). Bu kismi
                     DISABLE ETMEZ, kalici devre disi birakmaz.
            #>
            try {
                $a = Get-DefaultPhysicalAdapter
                if (-not $a) {
                    $done += 'fiziksel adaptor bulunamadi; adaptor islemi atlandi'
                } else {
                    if ([string]$a.Status -ne 'Up') {
                        $pnpId = [string]$a.PnPDeviceID
                        # PnP Device ID validasyonu - sadece bilinen prefix'ler kabul et
                        if ($pnpId -and $pnpId -notmatch '^(PCI|USB|ROOT|ACPI)\\') {
                            Write-Log 'WARN' ("Geçersiz PnP Device ID: $pnpId — Enable-PnpDevice atlanıyor")
                            $pnpId = $null
                        }
                        $opened = $false
                        try { Enable-NetAdapter -Name $a.Name -Confirm:$false -ErrorAction Stop; $opened = $true; $done += ($a.Name + ' özellikle yeniden açıldı (Up değildi)') }
                        catch {
                            if ($pnpId) { try { Enable-PnpDevice -InstanceId $pnpId -Confirm:$false -ErrorAction Stop | Out-Null; $opened = $true; $done += ($a.Name + ' PnP enable ile yeniden açıldı') } catch { } }
                        }
                        if ($opened) { Write-Log 'INFO' ('fiziksel adaptor yeniden açıldı: ' + $a.Name) }
                        else { $done += ($a.Name + ' açılamadı; miniport restart atlandı') }
                        Start-Sleep -Seconds 3
                    }
                    $a2 = Get-NetAdapter -Name $a.Name -ErrorAction SilentlyContinue
                    if (-not $a2) {
                        Write-Log 'ALERT' ($a.Name + ' adaptör bulunamadı (NotPresent?). Kablo/Donanım kontrolü gerekir.')
                        $done += ($a.Name + ' NotPresent — miniport restart atlandı, manuel müdahale gerekir')
                    } elseif ([string]$a2.Status -eq 'NotPresent') {
                        Write-Log 'ALERT' ($a.Name + ' fiziksel olarak mevcut değil (NotPresent). Kablo/Donanım kontrolü gerekir.')
                        $done += ($a.Name + ' NotPresent — miniport restart atlandı, manuel müdahale gerekir')
                    } elseif ([string]$a2.Status -eq 'Disabled' -or [string]$a2.Status -eq 'LowerLayerDown') {
                        Write-Log 'ALERT' ($a.Name + ' hala devre dışı (' + $a2.Status + '). Reboot bu durumu düzeltmez; elle açın.')
                        $done += ($a.Name + ' ' + $a2.Status + ' — miniport restart atlandı, manuel müdahale gerekir')
                    } elseif ([string]$a2.Status -eq 'Up') {
                        try { Restart-NetAdapter -Name $a2.Name -Confirm:$false -ErrorAction Stop; $done += ($a2.Name + ' miniport yenilendi (güvenli)') }
                        catch { $done += ($a2.Name + ' miniport yenilenemedi: ' + $_.Exception.Message) }
                    } else {
                        $done += ($a2.Name + ' hala Up değil (' + $a2.Status + '); miniport restart atlandı')
                    }
                }
            } catch { }
        }
        3 {
            # Servis yok/devre disi ise atla; DNS istemcisi ve Wi-Fi servisi de dahildir.
            foreach ($s in @('Dhcp', 'Dnscache', 'NlaSvc', 'WlanSvc', 'dot3svc')) {
                try {
                    $svc = Get-Service -Name $s -ErrorAction SilentlyContinue
                    if (-not $svc) { continue }
                    if ($svc.Status -eq 'Running') {
                        Restart-Service -Name $s -Force -ErrorAction Stop
                        $done += ($s + ' servisi yeniden baslatildi')
                    } elseif ($svc.Status -eq 'Stopped') {
                        $svcCfg = Get-CimInstance Win32_Service -Filter ("Name='" + $s + "'") -ErrorAction SilentlyContinue
                        if ($svcCfg -and [string]$svcCfg.StartMode -ne 'Disabled') {
                            Start-Service -Name $s -ErrorAction Stop
                            $done += ($s + ' servisi baslatildi')
                        } else { $done += ($s + ' devre disi/servis yok, atlandi') }
                    }
                } catch { $done += ($s + ' servisi atlandi: ' + $_.Exception.Message) }
            }
        }
        4 {
            # DHCP islemi de yalnizca secilmis varsayilan fiziksel adaptore yoneltilir.
            $ifIdx = Get-DefaultRouteIfIndex
            $a = $null
            if ($ifIdx -gt 0) { $a = Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.ifIndex -eq $ifIdx -and $_.HardwareInterface } | Select-Object -First 1 }
            if (-not $a) {
                $done += 'varsayilan fiziksel adaptor bulunamadi; DHCP release/renew atlandi'
            } else {
                try {
                    ipconfig /release "$($a.Name)" 2>&1 | Out-Null
                    Start-Sleep -Seconds 2
                    ipconfig /renew "$($a.Name)" 2>&1 | Out-Null
                    $done += ($a.Name + ' fiziksel adaptorde DHCP adresi yenilendi')
                } catch { $done += ($a.Name + ' adaptorde DHCP yenileme basarisiz: ' + $_.Exception.Message) }
            }
        }
        5 {
            $done += 'Winsock/IP reset reboot gerektirir; reboot-siz onarim akisi bunu calistirmadi'
        }
    }
    return $done
}

function Test-NetworkHealthy {
    <#  Ag katmani saglikli mi: IP, DNS, HTTPS ve sinyal yolu ayni anda. #>
    $h = Get-NetworkHealth
    return [bool]($h.Ip -and $h.Dns -and $h.Https -and $h.Signal)
}

function Invoke-NetworkRepairFlow {
    <#
        Kullanicinin (ya da panelin) istedigi elle onarim.
        Kademeleri sirayla uygular, her kademeden sonra tekrar olcer ve saglikli olunca durur.
        Sonucu $script:LastRepair olarak JSON'a yazar; panel bunu okuyup kullaniciya gosterir.

        AYNI ANDA TEK ONARIM: Global\RemoteWatchdogRepair kilidi.
        Neden sart: Global\RemoteWatchdogCycle yalnizca TAM DONGUYU koruyor, bu akisi
        degil. Uc ayri tuketici repair-request.json okuyor (Test-NetworkLayer,
        Invoke-Watchdog, -RepairWatch) ve panel istegi yazdiktan sonra
        RemoteHostRepair'i de baslatiyor. Kilit olmadan iki onarim akisi paralel
        kademe uyguluyordu (ikisi de PnP adaptor/servis durumunu degistiriyor, ikisi de
        LastRepair yaziyor -> panel sonucu hangisine ait oldugunu bilemiyor).
        Kilit mesgulse kademe UYGULANMAZ, sonuc "baska bir onarim suruyor" olur.
    #>
    param([int]$MaxRung = 0, [string]$Reason = 'kullanici istedi')
    $repMutex = $null
    $repOwns = $true
    try {
        $repMutex = New-Object System.Threading.Mutex($false, 'Global\RemoteWatchdogRepair')
        $repOwns = $repMutex.WaitOne(0)
    } catch { $repOwns = $true }
    if (-not $repOwns) {
        if ($repMutex) { try { $repMutex.Dispose() } catch { } }
        Write-Log 'WARN' ('ag onarimi atlandi: baska bir onarim suruyor (' + $Reason + ')')
        $script:LastRepair = [ordered]@{
            at = (Get-Date).ToString('o')
            reason = $Reason
            healthyAtStart = $false
            ok = $false
            cancelled = $false
            busy = $true
            rungs = @()
            actions = @()
            stillBad = @('baska bir onarim suruyor')
            elapsedSec = 0
        }
        return $script:LastRepair
    }
    try {
        $cfg = $global:cfg
        if ($MaxRung -le 0) { $MaxRung = [int]$cfg.NetMaxRepairRung }
        if ($MaxRung -gt 4) { Write-Log 'WARN' ('reboot-siz onarim en fazla 4 kademe destekler; istenen ' + $MaxRung + ' -> 4 olarak sinirlandi'); $MaxRung = 4 }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $applied = @()
        $rungs = @()
        $cancelled = $false
        $healthy = Test-NetworkHealthy
        Write-Log 'WARN' ('elle ag onarimi basladi: ' + $Reason + ' (saatlim: ' + $healthy + ')')
        if ($healthy) {
            Write-Log 'INFO' 'ag saglikli, hicbir kademe uygulanmadi'
        } else {
            $cancelled = $false
            for ($r = 1; $r -le $MaxRung; $r++) {
                <# Kullanici paneli kapattiysa burada dururuz; kademeler yari birakilmasin. #>
                if (Test-RepairCancelled) {
                    $cancelled = $true
                    Write-Log 'WARN' ('ag onarimi iptal edildi (kullanici istedi), kademe ' + $r + ' uygulanmadi')
                    break
                }
                Write-Log 'INFO' ('kademe ' + $r + '/' + $MaxRung + ' basliyor: ' + (Get-RepairRungName $r))
                $steps = @(Invoke-NetworkRepair -Rung $r)
                $rungs += $r
                $applied += $steps
                Write-Log 'INFO' ('kademe ' + $r + ' uygulandi: ' + $(if ($steps.Count) { $steps -join '; ' } else { 'islem yok' }))
                Start-Sleep -Seconds 3
                $healthy = Test-NetworkHealthy
                if ($healthy) { Write-Log 'INFO' ('kademe ' + $r + ' sonrasi ag saglikli, onarim durduruldu'); break }
                Write-Log 'WARN' ('kademe ' + $r + ' sonrasi hâlâ sorun var, devam ediliyor')
            }
        }
        $sw.Stop()
        $h = Get-NetworkHealth
        $still = @()
        if (-not $h.Ip) { $still += 'IP erisimi yok' }
        if (-not $h.Dns) { $still += 'DNS cozumlemiyor' }
        if (-not $h.Https) { $still += 'HTTPS erisimi yok' }
        if (-not $h.Signal) { $still += 'Google sinyal yolu kapali' }
        $script:LastRepair = [ordered]@{
            at = (Get-Date).ToString('o')
            reason = $Reason
            healthyAtStart = $healthy
            ok = ($still.Count -eq 0)
            cancelled = $cancelled
            busy = $false
            rungs = $rungs
            actions = $applied
            stillBad = $still
            elapsedSec = [int]$sw.Elapsed.TotalSeconds
        }
        Write-Log $(if ($cancelled) { 'WARN' } elseif ($script:LastRepair.ok) { 'INFO' } else { 'WARN' }) $(if ($cancelled) { ('ag onarimi iptal edildi (kullanici kapatti), uygulanan kademe=' + ($rungs -join ',') + ', sure=' + $script:LastRepair.elapsedSec + ' sn') } else { ('ag onarimi bitti: basarili=' + $script:LastRepair.ok + ', kademe=' + ($rungs -join ',') + ', sure=' + $script:LastRepair.elapsedSec + ' sn' + $(if ($still.Count) { ', kalan sorun: ' + ($still -join ', ') } else { '' })) })
        # Iptal kaydi kalmasin: sonraki otomatik onarimlar da iptal sayilmasin
        Clear-RepairCancelIfIdle
        return $script:LastRepair
    } finally {
        if ($repMutex) { try { if ($repOwns) { $repMutex.ReleaseMutex() } } catch { }; try { $repMutex.Dispose() } catch { } }
    }
}

function Read-RepairRequest {
    <#  Panelin bir dosya birakerek istedigi onarim: panel, görevi SYSTEM olarak çalıştırır, UAC gerekmez. #>
    $reqPath = Join-Path $BaseDir 'repair-request.json'
    if (-not (Test-Path -LiteralPath $reqPath)) { return $null }
    $req = $null
    $parseOk = $true
    try { $req = Get-Content -LiteralPath $reqPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $parseOk = $false }
    <#
        Dosya YALNIZCA basarili okundugunda silinir. Once catch bos gecmisti ve dosya
        yine de siliniyordu: panel isteği yazarken yarim dosya okunursa istek sessizce
        YOK OLURDU, kullanici "Ağı onar" dediğinde hicbir sey olmazdi. Simdi dosya
        yerinde kalir ve 60 sn'lik izleyici bir sonraki turda tekrar dener.
    #>
    if (-not $parseOk -or $null -eq $req) {
        Write-Log 'WARN' 'repair-request.json okunamadi (yarim yazilmis olabilir); dosya birakildi, sonraki turda tekrar denenecek'
        return $null
    }
    try { Remove-Item -LiteralPath $reqPath -Force -ErrorAction SilentlyContinue } catch { }
    # Yeni istek geldi: onceki iptal kaydini temizle (yoksa bu istek de iptal sayilir)
    Clear-RepairCancel
    $rung = 0
    if ($req -and $req.PSObject.Properties.Name -contains 'rung') { try { $rung = [int]$req.rung } catch { } }
    $who = 'panel'
    if ($req -and $req.PSObject.Properties.Name -contains 'requestedBy') { $who = [string]$req.requestedBy }
    return [pscustomobject]@{ Rung = $rung; RequestedBy = $who; At = (Get-Date).ToString('o') }
}

function Test-RepairRequestPending {
    <#  Panelin biraktigi onarim istegi dosyasi var mi (bu calisma icinde mi geldi)? #>
    return (Test-Path -LiteralPath (Join-Path $BaseDir 'repair-request.json'))
}

function Test-RepairCancelled {
    <#
        Panelde kullanici onarim penceresini kapattiysa repair-cancel.json yazilir.
        Akis burada kontrol edip kalan kademeleri uygulamadan durur; boylece kullanici
        "iptal" dediginde onarim gercekten yari birakilmaz.
    #>
    return (Test-Path -LiteralPath (Join-Path $BaseDir 'repair-cancel.json'))
}

function Clear-RepairCancel {
    <#  Yeni onarim istegi geldiginde eski iptal kaydini temizle, yoksa onarim hic baslamaz. #>
    try { Remove-Item -LiteralPath (Join-Path $BaseDir 'repair-cancel.json') -Force -ErrorAction SilentlyContinue } catch { }
}

function Clear-RepairCancelIfIdle {
    <#
        Onarim akisi bittiginde iptal kaydini kaldir. Kaydi kalici birakirsak, sonraki
        otomatik (izleyici) onarimlar da kullanici kapatmadi haliyle iptal sayilir.
    #>
    if (Test-RepairCancelled) {
        try { Remove-Item -LiteralPath (Join-Path $BaseDir 'repair-cancel.json') -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Invoke-RepairRungLocked {
    <#
        OTOMATIK tek-kademe onarimini ayni Global\RemoteWatchdogRepair kilidiyle sarar.
        Neden: Invoke-NetworkRepairFlow kilidi aliyor, ama Test-NetworkLayer icindeki
        OTOMATIK kademe dogrudan Invoke-NetworkRepair'i cagiriyordu. Dongu (cycle) ile
        60 sn'lik izleyicinin onarim akisi AYNI ANDA kosabildigi icin, iki surec paralel
        fiziksel adaptor/servisleri degistirebiliyordu. Kilit mesgulse kademe ATLANIR (bir sonraki
        dongude tekrar denenir).
    #>
    param([int]$Rung)
    $m = $null
    $owns = $true
    try {
        $m = New-Object System.Threading.Mutex($false, 'Global\RemoteWatchdogRepair')
        $owns = $m.WaitOne(0)
    } catch { $owns = $true }
    if (-not $owns) {
        if ($m) { try { $m.Dispose() } catch { } }
        return @('baska bir onarim suruyor, kademe atlandi')
    }
    try { return @(Invoke-NetworkRepair -Rung $Rung) }
    finally { if ($m) { try { if ($owns) { $m.ReleaseMutex() } } catch { }; try { $m.Dispose() } catch { } } }
}

function Test-NetworkLayer {
    $cfg = $global:cfg
    $script:LastRepair = $null
    $repairReq = Read-RepairRequest
    if ($RepairNetwork -or $repairReq) {
        $why = $(if ($repairReq) { 'panel istedi (' + $repairReq.RequestedBy + ')' } else { 'kullanici istedi' })
        $mr = $(if ($repairReq) { $repairReq.Rung } else { $Rung })
        $null = Invoke-NetworkRepairFlow -MaxRung $mr -Reason $why
    }
    $state = Get-State
    $h = Get-NetworkHealth
    $detail = 'ip=' + $h.Ip + ', dns=' + $h.Dns + ', https=' + $h.Https + ', sinyal=' + $h.Signal + ', dhcp=' + $h.Dhcp + ', timewait=' + $h.TimeWait + ', link=' + $h.Link
    if ($h.TimeWait -gt 15000) { Write-Log 'WARN' ('TCP TIME_WAIT sayisi yuksek: ' + $h.TimeWait + ' -> soket yigini sizmis olabilir') }
    $ok = ($h.Ip -and $h.Dns -and $h.Https)
    $metrics = [ordered]@{ ip443 = $(if ($h.Ip) { $h.IpMs } else { -1 }); iphost = $(if ($h.IpHost) { $h.IpHost } else { 'yok' }); ip443state = $(if ($h.Ip) { 'acik' } else { 'kapali' }); dnsms = $h.DnsMs; dnsstate = $(if ($h.Dns) { 'cozuldu' } else { 'cozulemedi' }); httpsms = $h.HttpsMs; httpsstate = $(if ($h.Https) { 'acik' } else { 'kapali' }); signalms = $h.SignalMs; signalstate = $(if ($h.Signal) { 'acik' } else { 'kapali' }); timewait = $h.TimeWait; dhcp = $h.Dhcp; link = $h.Link }
    $repair = @()
    if ($ok) {
        if ([int]$state.NetRepairRung -gt 0) { $repair += 'saga likli, onarim merdiveni sifirlandi (son: ' + $state.NetRepairRung + '. kademe)' }
        $null = Invoke-StateUpdate { param($st) $st.NetRepairRung = 0 }
    } else {
        $maxRung = [math]::Min(4, [math]::Max(1, [int]$cfg.NetMaxRepairRung))
        $rung = [int]$state.NetRepairRung + 1
        if ($rung -gt $maxRung) { $rung = $maxRung }
        $repair += ('bozuk: eksik=' + (@(if (-not $h.Ip) { 'IP' }) + @(if (-not $h.Dns) { 'DNS' }) + @(if (-not $h.Https) { 'HTTPS' }) -join ','))
        $resetPending = 0
        if ($cfg.FixNetwork -and (Test-Admin) -and -not $Check) {
            $rungSteps = @(Invoke-RepairRungLocked -Rung $rung)
            $repair += ($rungSteps -join '; ')
            if ($rung -ge $maxRung) { $resetPending = 1; $repair += 'reboot-siz onarim kademeleri tukendi; restart yalnizca son care olarak degerlendirilecek' }
        } else {
            $repair += 'kademe ' + $rung + ' uygulanmadi (admin gerekir)'
        }
        <#  Onarim merdiveni tek seferde yazilir: aradaki baska sureclerin (bildirim
            throttle'u gibi) degistirdigi alanlar ezilmez. #>
        $null = Invoke-StateUpdate {
            param($st)
            $st.NetRepairRung = $rung
            $st.NetResetPendingReboot = $resetPending
        }
    }
    Add-Result 'Ag katmani' $ok $detail ($repair -join '; ') $false $metrics
}

function Get-PanelProcesses {
    $name = [string]$global:cfg.PanelScriptName
    if (-not $name) { $name = 'RemoteWatchdogPanel.ps1' }
    $pattern = '-File\s+"?[^"]*' + [regex]::Escape($name)
    return @(Get-CimInstance -ClassName Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine -match $pattern })
}

function Test-Panel {
    $cfg = $global:cfg
    $procs = @(Get-PanelProcesses)
    $task = Get-ScheduledTask -TaskName 'RemoteHostPanel' -ErrorAction SilentlyContinue
    $ok = ($procs.Count -gt 0)
    $repair = @()
    $m = [ordered]@{ procCount = $procs.Count; taskInstalled = [bool]$task; taskState = $(if ($task) { [string]$task.State } else { 'yok' }) }
    if (-not $ok) {
        if ($cfg.PanelRepair -and -not $Check) {
            if ($task) {
                try { Start-ScheduledTask -TaskName 'RemoteHostPanel' -ErrorAction Stop; $repair += 'panel gorevi tetiklendi (yeniden baslayacak)' } catch { $repair += 'panel gorevi calistirilamadi: ' + $_.Exception.Message }
            } else {
                $panelScript = $null
                try { $panelScript = Join-Path (Split-Path -Parent $ScriptPath) '..\ui\RemoteWatchdogPanel.ps1' } catch { }
                if ($panelScript -and (Test-Path -LiteralPath $panelScript)) {
                    $u = $env:USERNAME
                    try {
                        $vbs = Join-Path (Split-Path -Parent (Resolve-Path $panelScript).Path) 'Start-Panel.vbs'
                        if (Test-Path -LiteralPath $vbs) {
                            $pa = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $vbs + '"')
                        } else {
                            $pa = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + (Resolve-Path $panelScript).Path + '" -Background')
                        }
                        $pp = New-ScheduledTaskPrincipal -UserId $u -LogonType Interactive -RunLevel Limited
                        $ps = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -Hidden
                        Register-ScheduledTask -TaskName 'RemoteHostPanel' -Action $pa -Principal $pp -Settings $ps -Trigger (New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)) -Force | Out-Null
                        Start-ScheduledTask -TaskName 'RemoteHostPanel'
                        $repair += 'panel gorevi olusturuldu ve calistirildi'
                    } catch { $repair += 'panel baslatilamadi (kullanici oturumu gerekli): ' + $_.Exception.Message }
                } else { $repair += 'panel betigi bulunamadi' }
            }
        } else { $repair += 'panel calismiyor' }
    }
    <#
        "Kontrol paneli" kontrolu bir KULLANICI oturumu uygulamasini olcer.
        Once her zaman ATLANDI (SKIP) isaretleniyordu; bu hem raporda
        "Kontrol paneli=SKIP" (gorunurde sorun) hem panel arayuzunde
        "KAPALI" yaziyordu, oysa panel calisiyordu. Kural:
          - etkilesimli oturum yoksa      -> ATLANDI (kullanici giris yapmamis, hata degil)
          - panel ayaktaysa              -> TAMAM (OK)
          - panel yoksa ve yeni baslatildiysa -> ATLANDI (onarim tetiklendi, bekleniyor)
          - panel yoksa                  -> SORUN (FAIL), onarim panel gorevini tetikler
    #>
    $interactive = $false
    try { $interactive = (@(Get-Process -Name 'explorer' -ErrorAction SilentlyContinue).Count -gt 0) } catch { }
    $m.interactiveSession = $interactive
    $skipped = (-not $interactive)
    if ($interactive -and -not $ok) {
        $startedRecently = $false
        try { if ($task -and $task.LastRunTime) { $startedRecently = (((Get-Date) - $task.LastRunTime).TotalMinutes -lt 3) } } catch { }
        if ($startedRecently) { $skipped = $true; $repair += 'panel yeni baslatildi (bekleniyor)' }
    }
    Add-Result 'Kontrol paneli' $ok ('surec=' + $procs.Count + ', gorev=' + $m.taskState) ($repair -join '; ') $skipped $m
}

function Test-CrdService {
    $cfg = $global:cfg
    $svc = Get-Service -Name 'chromoting' -ErrorAction SilentlyContinue
    if (-not $svc) {
        $installed = (Test-Path 'C:\Program Files (x86)\Google\Chrome Remote Desktop') -or (Test-Path 'C:\Program Files\Google\Chrome Remote Desktop')
        Add-Result 'CRD servisi' $false $(if ($installed) { 'chromoting servisi kayit degil -> CRD host yeniden kurulmali' } else { 'CRD host kurulu degil' })
        return
    }
    $cfgPath = Get-CrdHostConfigPath
    $hostId = $null
    $registered = $false
    $readError = ''
    $hostIdFile = ''
    # host.json SYSTEM/Administrator ile kisitli olabilir: ayni klasordeki host_unprivileged.json normal kullanici icin okunabilir
    $crdCandidates = @($cfgPath)
    $crdDir = Split-Path -Parent $cfgPath
    if ($crdDir) { $crdCandidates += (Join-Path $crdDir 'host_unprivileged.json') }
    foreach ($cand in @($crdCandidates | Where-Object { $_ } | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $cand)) { continue }
        try {
            $hid = (Get-Content -LiteralPath $cand -Raw -ErrorAction Stop | ConvertFrom-Json).host_id
            if ($hid) { $hostId = $hid; $registered = $true; $hostIdFile = $cand; break }
        } catch { if (-not $readError) { $readError = ($_.Exception.Message + ' [' + (Split-Path -Leaf $cand) + ']') } }
    }
    $ok = $true
    $repair = @()
    $detail = 'start=' + $svc.StartType + ', durum=' + $svc.Status
    if ($svc.Status -ne 'Running') {
        if ($cfg.FixCrd -and (Test-Admin) -and -not $Check) {
            try { Start-Service -Name 'chromoting' -ErrorAction Stop; (Get-Service -Name 'chromoting').WaitForStatus('Running', [TimeSpan]::FromSeconds(30)); $repair += 'servis baslatildi' }
            catch { $ok = $false; $repair += 'baslatilamadi: ' + $_.Exception.Message }
        } else { $ok = $false; $repair += 'servis durmus' }
    }
    $daemon = @(Get-CrdDaemon)
    $ageH = 0
    if ($daemon.Count -gt 0) { $ageH = ((Get-Date) - ($daemon | Sort-Object StartTime | Select-Object -First 1).StartTime).TotalHours }
    $conns = Get-CrdSignalConnections -Ports $cfg.CrdSignalPorts
    $detail = 'start=' + $svc.StartType + ', durum=' + $svc.Status + ', daemon=' + $daemon.Count + ', yas=' + [math]::Round($ageH, 1) + 'sa, host_id=' + $(if ($registered) { 'var' } else { 'YOK' }) + ', googleBaglanti=' + $conns
    if ($daemon.Count -eq 0) {
        $ok = $false
        if ($cfg.FixCrd -and (Test-Admin) -and -not $Check -and (Get-CrdActiveSession)) {
            try {
                Stop-Service -Name 'chromoting' -Force -ErrorAction SilentlyContinue
                Get-Process -Name 'remoting_host', 'remoting_start_host' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                Start-Sleep 2
                Start-Service -Name 'chromoting' -ErrorAction Stop
                $repair += 'daemon yeniden baslatildi'
            } catch { $repair += 'yeniden baslatma basarisiz: ' + $_.Exception.Message }
        } else {
            $repair += 'daemon yok'
        }
    } elseif ($registered -and $conns -eq 0) {
        $yeniSayac = [int](Get-State).CrdNoConnCycles + 1
        # CRD baglantisi olmamasi bir hata veya reboot nedeni degildir, sadece bos durum / sinyal bilgisi olarak kaydedilir
        $detail += ' (bosta veya baglanti yok)'
        if ($yeniSayac -ge [int]$cfg.CrdNoConnRestartCycles -and $cfg.FixCrd -and (Test-Admin) -and -not $Check -and -not (Get-CrdActiveSession)) {
            try {
                Stop-Service -Name 'chromoting' -Force -ErrorAction Stop
                Get-Process -Name 'remoting_host', 'remoting_start_host' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                Start-Sleep 2
                Start-Service -Name 'chromoting' -ErrorAction Stop
                $yeniSayac = 0
                $repair += 'uzun sure baglanti olmadi, chromoting servisi tazelendi'
            } catch { $repair += 'servis tazeleme basarisiz: ' + $_.Exception.Message }
        }
        $null = Invoke-StateUpdate { param($st) $st.CrdNoConnCycles = $yeniSayac }
    } else {
        $null = Invoke-StateUpdate { param($st) $st.CrdNoConnCycles = 0 }
        if ($cfg.CrdRestartAfterHours -gt 0 -and $ageH -gt [double]$cfg.CrdRestartAfterHours -and -not (Get-CrdActiveSession) -and -not $Check) {
            try { Stop-Service -Name 'chromoting' -Force -ErrorAction Stop; Start-Sleep 2; Start-Service -Name 'chromoting' -ErrorAction Stop; $repair += 'onleyici yeniden baslatma' } catch { }
        }
    }
    if ($cfg.ServiceAutoStart -and (Test-Admin) -and -not $Check -and $svc.StartType -ne 'Automatic') {
        try { Set-Service -Name 'chromoting' -StartupType Automatic; $repair += 'servis Automatic yapildi' } catch { }
    }
    if (-not $registered) { $ok = $false; $detail += ' -> cihaz Google listesinde gorunmez' }
    $m = [ordered]@{ servis = [string]$svc.Status; startType = [string]$svc.StartType; hostId = $(if ($registered) { 'var' } else { 'yok' }); hostIdFile = $(if ($hostIdFile) { Split-Path -Leaf $hostIdFile } else { '' }); googleBaglanti = $conns; daemon = $daemon.Count; yasSaat = [math]::Round($ageH, 1) }
    if (-not $registered) {
        $chrome = (Test-Path 'C:\Program Files\Google\Chrome\Application\chrome.exe') -or (Test-Path 'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe')
        if ($readError) {
            $repair = 'host.json ve host_unprivileged.json okunamadi (' + $readError + '). Yonetici olarak calistirip tekrar deneyin.'
            $m['readError'] = $readError
        } else {
            $repair = 'Cihaz Google hesabina kayitli degil (host.json ve host_unprivileged.json yok) ve bu yuzden CRD servisi calisamaz. Tek seferlik kurulum: bu makinede once Google Chrome kurun, sonra https://remotedesktop.google.com/headless adresinde "Set up remote access" deyip alinan PIN ile kendi cihazinizdan "+" ile ekleyin. Tarayicida acik olan Google oturumu bu kaydi olusturmaz.'
            if (-not $chrome) { $repair = 'Once Google Chrome kurulu degil (CRD host buna bagli), ardindan https://remotedesktop.google.com/headless -> "Set up remote access" ile cihazi kaydedin. Tarayicida acik olan Google oturumu bu kaydi olusturmaz.' }
        }
        $m['chromeInstalled'] = $chrome
        $m['setupRequired'] = $true
    }
    Add-Result 'CRD servisi' $ok $detail ($repair -join '; ') $false $m
}

function Test-Rdp {
    $cfg = $global:cfg
    $repair = @()
    $ts = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -ErrorAction SilentlyContinue
    $deny = $ts.fDenyTSConnections
    $ok = ($deny -eq 0)
    if (-not $ok -and $cfg.FixRdp -and (Test-Admin) -and -not $Check) {
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -Name 'fDenyTSConnections' -Value 0
        $repair += 'fDenyTSConnections=0'
        $ok = $true
    }
    $rules = @(Get-NetFirewallRule -Name 'RemoteDesktop*' -ErrorAction SilentlyContinue | Sort-Object Name -Unique)
    $disabled = @($rules | Where-Object { $_.Enabled -ne 'True' })
    if ($disabled.Count -gt 0) {
        if ($cfg.FixRdp -and (Test-Admin) -and -not $Check) {
            foreach ($n in @($disabled | Select-Object -ExpandProperty Name -Unique)) { try { Enable-NetFirewallRule -Name $n -ErrorAction Stop } catch { } }
            $repair += "$($disabled.Count) firewall kurali acildi"
        } else { $ok = $false; $repair += "$($disabled.Count) firewall kurali kapali (admin gerekir)" }
    }
    foreach ($s in @('TermService', 'UmRdpService')) {
        $sv = Get-Service -Name $s -ErrorAction SilentlyContinue
        if (-not $sv) { continue }
        if ($cfg.ServiceAutoStart -and (Test-Admin) -and -not $Check -and $sv.StartType -eq 'Manual') { try { Set-Service -Name $s -StartupType Automatic; $repair += ($s + ' Automatic') } catch { } }
        if ($sv.Status -ne 'Running') { if ((Test-Admin) -and -not $Check) { try { Start-Service -Name $s -ErrorAction Stop; $repair += ($s + ' baslatildi') } catch { } } }
    }
    $listening = $false
    try { $listening = @([System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | Where-Object { $_.Port -eq 3389 }).Count -gt 0 } catch { }
    Add-Result 'Windows RDP' $ok ('fDenyTSConnections=' + $deny + ', firewall kapali=' + $disabled.Count + ', 3389=' + $(if ($listening) { 'dinliyor' } else { 'yok' })) ($repair -join '; ')
}

function Test-ServerPower {
    $cfg = $global:cfg
    $repair = @()
    $standby = Get-PowerSettingAcIndex -AliasPath @('SUB_SLEEP', 'STANDBYIDLE')
    $hibIdle = Get-PowerSettingAcIndex -AliasPath @('SUB_SLEEP', 'HIBERNATEIDLE')
    $hibAfter = Get-PowerSettingAcIndex -AliasPath @('SUB_SLEEP', 'HIBERNATEAFTER')
    $disk = Get-PowerSettingAcIndex -AliasPath @('SUB_DISK', 'DISKIDLE')
    $ok = $true
    <#  HIBERNASYON: "powercfg /h off" ayari daha once yalnizca Fast Startup
        kapatilirken dolayli calisiyordu; DisableHibernation toggle'i hicbir yerde
        okunmuyordu. Burada ServerMode'dan bagimsiz uygulanir; boylece dizustu
        profilinde de yalnizca bu ayar aciksa hibernasyon kapatilir. #>
    $hibAyar = $null
    try { $hibAyar = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' -Name 'HibernateEnabled' -ErrorAction Stop).HibernateEnabled } catch { }
    $hibDurum = $(if ($hibAyar -eq 1) { 'acik' } else { 'kapali' })
    $disableHib = $true
    try {
        if (Test-RwConfigKey $global:cfg 'DisableHibernation') { $disableHib = [bool]$global:cfg['DisableHibernation'] }
    } catch { $disableHib = $true }
    if ($disableHib -and $hibAyar -eq 1) {
        if ((Test-Admin) -and -not $Check) {
            try {
                powercfg /h off 2>&1 | Out-Null
                if ($LASTEXITCODE -ne 0) { throw ('powercfg çıkış kodu ' + $LASTEXITCODE) }
                $hibAyar = 0
                $hibDurum = 'kapali'
                $repair += 'hibernasyon kapatildi (powercfg /h off)'
            } catch { $ok = $false; $repair += 'hibernasyon kapatilamadi' }
        } else { $ok = $false; $repair += 'hibernasyon ACIK (admin gerekir)' }
    }
    $detail = 'sleep=' + $(if ($null -eq $standby) { '?' } else { $standby }) + 's, hibIdle=' + $(if ($null -eq $hibIdle) { '?' } else { $hibIdle }) + 's, hibAfter=' + $(if ($null -eq $hibAfter) { '?' } else { $hibAfter }) + 's, disk=' + $(if ($null -eq $disk) { '?' } else { $disk }) + 's, hibernation=' + $hibDurum
    $needFix = ($null -ne $standby -and $standby -ne 0) -or ($null -ne $hibIdle -and $hibIdle -ne 0) -or ($null -ne $hibAfter -and $hibAfter -ne 0) -or ($null -ne $disk -and $disk -ne 0)
    if ($needFix) {
        if ($cfg.ServerMode -and (Test-Admin) -and -not $Check) {
            powercfg /change standby-timeout-ac 0 2>&1 | Out-Null
            powercfg /change standby-timeout-dc 0 2>&1 | Out-Null
            powercfg /change hibernate-timeout-ac 0 2>&1 | Out-Null
            powercfg /change hibernate-timeout-dc 0 2>&1 | Out-Null
            powercfg /change disk-timeout-ac 0 2>&1 | Out-Null
            $repair += 'uyku/hibernasyon/disk zaman asimi kapatildi'
        } else { $ok = $false; $repair += 'uyku zaman asimlari acik (admin gerekir)' }
    }
    $fastStartup = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name 'HiberbootEnabled' -ErrorAction SilentlyContinue).HiberbootEnabled
    if ($cfg.DisableFastStartup -and $fastStartup -ne 0) {
        if ((Test-Admin) -and -not $Check) {
            try { powercfg /h off 2>&1 | Out-Null; Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name 'HiberbootEnabled' -Value 0 -ErrorAction SilentlyContinue; $repair += 'Fast Startup kapatildi (powercfg /h off)' }
            catch { $ok = $false; $repair += 'Fast Startup kapatilamadi' }
        } else { $ok = $false; $repair += 'Fast Startup ACIK' }
    }
    $nicOff = @()
    try {
        foreach ($a in @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })) {
            $pm = Get-NetAdapterPowerManagement -Name $a.Name -ErrorAction SilentlyContinue
            if ($pm -and $pm.AllowComputerToTurnOffDevice -eq 'Enabled') { $nicOff += $a.Name }
        }
    } catch { }
    if ($nicOff.Count -gt 0) {
        if ($cfg.ServerMode -and (Test-Admin) -and -not $Check) {
            foreach ($n in $nicOff) { try { Set-NetAdapterPowerManagement -Name $n -AllowComputerToTurnOffDevice Disabled -WakeOnMagicPacket Enabled -ErrorAction Stop; $repair += ($n + ' guc yonetimi duzeltildi') } catch { } }
        } else { $ok = $false; $repair += 'NIC uyku acik: ' + ($nicOff -join ',') }
    }
    $onBattery = $false
    try { $bat = Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue; if ($bat) { $onBattery = ($bat.BatteryStatus -eq 1) } } catch { }
    if ($onBattery) { $ok = $false; $repair += 'CIKTAKILAR (pil) - sunucu modu icin AC besleme gerekli' }
    if (-not $cfg.ServerMode) {
        Write-Log 'INFO' 'ServerMode kapali (dizustu profili): uyku/disk zaman asimlarina dokunulmadi; DisableHibernation yine uygulanir'
        Add-Result 'Guc/uyku ayarlari' $true ($detail + ', fastStartup=' + $(if ($fastStartup) { 'acik' } else { 'kapali' })) 'ServerMode kapali - kontrol atlandi' $true
        return
    }
    Add-Result 'Guc/uyku ayarlari' $ok ($detail + ', fastStartup=' + $(if ($fastStartup) { 'acik' } else { 'kapali' }) + ', pil=' + $(if ($onBattery) { 'VAR/ciktaki' } else { 'yok' })) ($repair -join '; ')
}

function Test-ServiceRecovery {
    $cfg = $global:cfg
    if (-not $cfg.ServiceCrashRecovery -or -not (Test-Admin) -or $Check) { return }
    $repair = @()
    foreach ($s in @('chromoting', 'TermService')) {
        if (-not (Get-Service -Name $s -ErrorAction SilentlyContinue)) { continue }
        sc.exe failure $s actions= restart/5000/restart/15000/restart/60000 reset= 86400 2>&1 | Out-Null
        sc.exe failureflag $s 1 2>&1 | Out-Null
        $repair += $s
    }
    if ($repair.Count -gt 0) { Write-Log 'INFO' ('servis cokmeleri icin kendini yeniden baslatma etkin: ' + ($repair -join ', ')) }
}

function Test-Tunnel {
    $cfg = $global:cfg
    $codeCmd = Get-Command 'code' -ErrorAction SilentlyContinue
    if (-not $codeCmd) { Add-Result 'VS Code Tunnel' $true 'code CLI yok' '' $true; return }
    $procs = @(Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine -match 'tunnel' -and $_.CommandLine -match 'code' })
    $running = $procs.Count -gt 0
    if ($running) { Add-Result 'VS Code Tunnel' $true ('surec=' + $procs.Count) ''; return }
    if (-not $cfg.TunnelRepair) {
        Add-Result 'VS Code Tunnel' $true 'tunnel izlenmiyor (istege bagli, kapali)' 'Ayarlar > VS CODE TUNNEL > "Tunnel yoksa yeniden baslat" kapali oldugu icin atlandi' $true
        return
    }
    $ok = $false
    $repair = 'calisan tunnel yok'
    if (-not $Check) {
        if ([Environment]::UserInteractive) {
            Start-Process -FilePath $codeCmd.Source -ArgumentList @('tunnel', '--name', $cfg.TunnelName) -ErrorAction SilentlyContinue
            $repair = 'code tunnel baslatildi'
            $ok = $true
        } else { $repair = 'tunnel yok; SYSTEM altinda baslatilamaz' }
    }
    Add-Result 'VS Code Tunnel' $ok ('surec=' + $procs.Count) $repair
}

function Send-Heartbeat {
    param([bool]$Ok, [string]$Summary)
    $cfg = $global:cfg
    if (-not $cfg.HeartbeatUrl) { return }
    $url = $cfg.HeartbeatUrl
    if (-not $Ok) { $url = $url.TrimEnd('/') + $cfg.HeartbeatFailPath }
    $payload = [pscustomobject]@{
        host = $env:COMPUTERNAME
        time = (Get-Date).ToString('s')
        ok = $Ok
        public_ip = $script:PublicIp
        uptime_min = (Get-UptimeMinutes)
        summary = $Summary
        checks = $script:Results
    } | ConvertTo-Json -Depth 5
    try {
        $r = Invoke-WebRequest -Uri $url -Method Post -Body $payload -ContentType 'application/json' -TimeoutSec 5 -UseBasicParsing -ErrorAction Stop
        Write-Log 'INFO' ('heartbeat OK (' + $r.StatusCode + ') -> ' + $url)
    } catch { Write-Log 'WARN' ('heartbeat basarisiz: ' + $_.Exception.Message) }
}

function Send-Telegram {
    param([string]$Text)
    $cfg = $global:cfg
    if (-not $cfg.TelegramToken -or -not $cfg.TelegramChatId) { return }
    <#
        BLOKLAYAN CAGRI AZALTILDI. Telegram gonderimi watchdog dongusunu senkron
        bekletiyordu (-TimeoutSec 15). Ustelik TAM DA ag koptugunda cagriliyor; yani
        beklenecek en cok durumda 15 sn donuyordu. Iki onlem:
          1) Zaman asimi 8 sn'ye indirildi (normal API cagrisi ~1 sn).
          2) DEVRE KESICI: bu surecte bir kez basarisiz olursa sonraki cagrilar ATLANIR
             (surec 5-10 kez Send-Telegram cagirabilir; her biri ayri ayri 8 sn beklemesin).
        Is-kritik yollar (restart geri sayimi, belgeleri kaydetme) mesaj gonderimini
        ASLA beklemez; bu yuzden bekleme burada sinirli kalmalidir.
    #>
    if ($script:TelegramKacti) { return }
    try {
        Invoke-RestMethod -Method Post -Uri ('https://api.telegram.org/bot' + $cfg.TelegramToken + '/sendMessage') -Body @{ chat_id = $cfg.TelegramChatId; text = $Text } -TimeoutSec 8 -ErrorAction Stop | Out-Null
    } catch {
        $script:TelegramKacti = $true
        Write-Log 'WARN' ('telegram gonderilemedi (bu dongude tekrar denenmeyecek): ' + $_.Exception.Message)
    }
}

function Invoke-Alerts {
    param([bool]$AllOk, [string]$Summary)
    $cfg = $global:cfg
    $now = Get-Date
    $bad = @($script:Results | Where-Object { -not $_.Ok -and -not $_.Skipped })
    $key = if ($AllOk) { 'OK' } else { (($bad | ForEach-Object { $_.Name }) -join '|') }
    $sonuc = [ordered]@{ Send = $false; Recovered = $false }
    $null = Invoke-StateUpdate {
        param($st)
        $sonuc.Send = $false
        if ($st.AlertKey -ne $key) {
            $sonuc.Send = $true
            $sonuc.Recovered = ($key -eq 'OK' -and $st.AlertKey -ne '' -and $st.AlertKey -ne 'OK')
        } elseif ($st.AlertUtc) {
            try {
                $last = [datetime]::Parse([string]$st.AlertUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
                if (($now - $last).TotalHours -ge [double]$cfg.AlertRepeatHours) { $sonuc.Send = $true }
            } catch { }
        }
        if ($sonuc.Send) {
            $st.AlertKey = $key
            $st.AlertUtc = $now.ToString('o')
            if ($key -eq 'OK') { $st.LastOkUtc = $now.ToString('o') }
        }
    }
    if ($sonuc.Send) {
        $head = if ($sonuc.Recovered) { '[DUZELDI] ' } elseif ($key -eq 'OK') { '[BİLGİ] ' } else { '[UYARI] ' }
        $text = $head + $env:COMPUTERNAME + ' | ' + $Summary
        Write-Log 'ALERT' $text
        Send-Telegram $text
    }
}

function Get-HolidayList {
    $cfg = $global:cfg
    $list = @()
    foreach ($d in @($cfg.Holidays)) {
        if ($null -ne $d -and ([string]$d).Trim() -ne '') { $list += ([string]$d).Trim() }
    }
    $file = [string]$cfg.HolidaysFile
    if ([string]::IsNullOrEmpty($file)) { $file = Join-Path (Split-Path -Parent $ScriptPath) 'holidays.txt' }
    if (Test-Path -LiteralPath $file) {
        foreach ($line in @(Get-Content -LiteralPath $file -ErrorAction SilentlyContinue)) {
            $t = ([string]$line).Trim()
            if ($t -and -not $t.StartsWith('#')) { $list += $t }
        }
    }
    return @($list | Sort-Object -Unique)
}

function Test-IsHoliday {
    param([datetime]$At = (Get-Date))
    $cfg = $global:cfg
    if ([string]$cfg.HolidayMode -eq 'none') { return $false }
    return (@(Get-HolidayList) -contains $At.ToString('yyyy-MM-dd'))
}

function Add-HolidayToFile {
    param([string[]]$Dates)
    $cfg = $global:cfg
    $file = [string]$cfg.HolidaysFile
    if ([string]::IsNullOrEmpty($file)) { $file = Join-Path (Split-Path -Parent $ScriptPath) 'holidays.txt' }
    $existing = @()
    if (Test-Path -LiteralPath $file) { $existing = @(Get-Content -LiteralPath $file -ErrorAction SilentlyContinue) }
    foreach ($d in $Dates) {
        $t = $d.Trim()
        if ($t -notmatch '^\d{4}-\d{2}-\d{2}$') { Write-Host ('Hatali tarih (YYYY-AA-GG olmali): ' + $d) -ForegroundColor Red; continue }
        if ($existing -notcontains $t) { $existing += $t; Write-Host ('Eklendi: ' + $t) }
    }
    try {
        $dir = Split-Path -Parent $file
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Set-Content -LiteralPath $file -Value (@('# RemoteWatchdog tatil listesi - her satir YYYY-AA-GG') + ($existing | Where-Object { $_ })) -Encoding UTF8
        Write-Host ('Dosya: ' + $file)
    } catch { Write-Host ('Yazilamadi (yonetici yetkisi gerekebilir): ' + $_.Exception.Message) -ForegroundColor Red }
}

function Remove-HolidayFromFile {
    param([string[]]$Dates)
    $cfg = $global:cfg
    $file = [string]$cfg.HolidaysFile
    if ([string]::IsNullOrEmpty($file)) { $file = Join-Path (Split-Path -Parent $ScriptPath) 'holidays.txt' }
    if (-not (Test-Path -LiteralPath $file)) { Write-Host 'Tatil dosyasi yok'; return }
    $existing = @(Get-Content -LiteralPath $file -ErrorAction SilentlyContinue | Where-Object { $_ -and -not $_.StartsWith('#') })
    foreach ($d in $Dates) {
        $t = $d.Trim()
        if ($existing -contains $t) { $existing = @($existing | Where-Object { $_ -ne $t }); Write-Host ('Silindi: ' + $t) } else { Write-Host ('Bulunamadi: ' + $t) }
    }
    Set-Content -LiteralPath $file -Value (@('# RemoteWatchdog tatil listesi - her satir YYYY-AA-GG') + $existing) -Encoding UTF8
}

function ConvertTo-DotNetDays {
    param($Spec)
    $map = @{
        'pzt' = 1; 'pazartesi' = 1; 'mon' = 1; 'monday' = 1
        'sal' = 2; 'sali' = 2; 'tue' = 2; 'tuesday' = 2
        'car' = 3; 'carsamba' = 3; 'wed' = 3; 'wednesday' = 3
        'per' = 4; 'persembe' = 4; 'thu' = 4; 'thursday' = 4
        'cum' = 5; 'cuma' = 5; 'fri' = 5; 'friday' = 5
        'cmt' = 6; 'cumartesi' = 6; 'sat' = 6; 'saturday' = 6
        'paz' = 0; 'pazar' = 0; 'sun' = 0; 'sunday' = 0
    }
    $out = @()
    foreach ($s in @($Spec)) {
        if ($null -eq $s -or ([string]$s).Trim() -eq '') { continue }
        $t = ([string]$s).Trim().ToLowerInvariant()
        if ($t -match '^\d+$') { $out += [int]$t; continue }
        if ($map.ContainsKey($t)) { $out += $map[$t]; continue }
        Write-Log 'WARN' ('bilinmeyen gun tanimi yok sayildi: ' + $s + ' (ornek: Pzt, Sal, Car, Per, Cum, Cmt, Paz)')
    }
    return @($out | Sort-Object -Unique)
}

function Test-InBlackout {
    param([datetime]$At = (Get-Date))
    $cfg = $global:cfg
    $forceUntil = $null
    if ($cfg.ForceRestartUntil) { try { $forceUntil = [datetime]::Parse([string]$cfg.ForceRestartUntil, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind) } catch { } }
    $forceActive = [bool]$cfg.ForceRestartAlways -and (($null -eq $forceUntil) -or ($forceUntil -gt $At))
    if ($forceActive) { return $true }
    if ($null -ne $forceUntil -and $forceUntil -le $At -and [bool]$cfg.ForceRestartAlways) { Write-Log 'INFO' ('daima zorla kapatma suresi doldu (' + $forceUntil.ToString('yyyy-MM-dd HH:mm') + '); normal blackoutu kuralina donuluyor') }
    if (-not $cfg.BlackoutEnabled) { return $true }
    $dow = [int]$At.DayOfWeek
    $h = $At.Hour + ($At.Minute / 60.0)
    $fullDays = ConvertTo-DotNetDays $cfg.BlackoutFullDays
    $nights = ConvertTo-DotNetDays $cfg.BlackoutNights
    if ($fullDays -contains $dow) { return $true }
    if (Test-IsHoliday -At $At) {
        $mode = ([string]$cfg.HolidayMode).ToLowerInvariant()
        if ($mode -eq 'full') { return $true }
        Write-Log 'INFO' ($At.ToString('yyyy-MM-dd') + ' resmi/dini tatil, normal mesai kurali uygulandi')
    }
    $s = [double]$cfg.BlackoutStart
    $e = [double]$cfg.BlackoutEnd
    if ($e -gt $s) { return ($nights -contains $dow -and $h -ge $s -and $h -lt $e) }
    $prevDow = ($dow + 6) % 7
    if ($nights -contains $dow -and $h -ge $s) { return $true }
    if ($nights -contains $prevDow -and $h -lt $e) { return $true }
    return $false
}

function Write-VoicePending {
    <#
        Panelin okuyup KONUSACAGI bekleyen anonsu yazar.
        BIRIKIM ENGELI: ayni metin dosyada 10 dk'dan tazeyse YENIDEN YAZILMAZ. Onceki
        surumde her dongude ayni dosya ezildigi icin panel ayni cumleyi arka arkaya
        kuyruga alip tekrar tekrar konusuyordu.
    #>
    param([string]$Text, [string]$Sfx = 'ok', [string]$VoiceKey = '')
    $f = Join-Path $BaseDir 'pending-voice.json'
    try {
        if (-not (Test-Path -LiteralPath $BaseDir)) { New-Item -ItemType Directory -Force -Path $BaseDir | Out-Null }
        if (Test-Path -LiteralPath $f) {
            try {
                $eski = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($eski -and ([string]$eski.text -eq [string]$Text)) {
                    $yas = 999
                    try { $yas = ((Get-Date) - [datetime]::Parse([string]$eski.at, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).TotalMinutes } catch { }
                    if ($yas -lt 10) { return $false }
                }
            } catch { }
        }
        ([ordered]@{ text = [string]$Text; sfx = [string]$Sfx; voiceKey = [string]$VoiceKey; at = (Get-Date).ToString('o') } | ConvertTo-Json) |
            Set-Content -LiteralPath $f -Encoding UTF8
        return $true
    } catch { Write-Log 'WARN' ('bekleyen anons dosyasi yazilamadi: ' + $_.Exception.Message); return $false }
}

function Write-RebootAnnounce {
    <#
        Restart ONCESI sesli/ekran anonsu. Iki kanaldan birden gider:
          1) pending-voice.json -> panel dosyayi okuyup TURKCE KONUSUR (kullanici duyar).
             Panel acik degilse dosya kalir; panel acilinca 30 dk'ya kadar konusur.
          2) msg.exe + Telegram -> ekran/telefon bildirimi.
        Amac: kullanici bilgisayarin kendiliginden kapanacagini ANLASIN.
        ZAMANLAMA: ayni anons 10 dk icinde TEKRAR EDILMEZ (LastRebootAnnounceUtc), boylece
        art arda gelen denemelerde kutu/ses birikmez; gerekirse 10 dk sonra yeniden soylenir.
        -VoiceKey verilirse panel onbellekteki hazir kadin sesli dosyayi calar.
    #>
    param(
        [string]$Text = 'Ağ sorunları çözülemedi, bilgisayar yeniden başlatılacak.',
        [int]$CountdownSeconds = 60,
        [switch]$Force,
        [string]$VoiceKey = ''
    )
    if (-not $Force) {
        <#  DİKKAT: scriptblock icinde $gonder = $false yazmak cocuk kapsamda kalir ve
            ana akisi ETKILEMEZ (kisiT calismaz). Bu yuzden sonucu bir OrderedDictionary
            ile tasiyoruz; eski kodda 1 saatlik kisit bu yuzden hic uygulanmiyordu. #>
        $kisit = [ordered]@{ Gonder = $true; BekleDk = 0 }
        $null = Invoke-StateUpdate {
            param($st)
            if ($st.LastRebootAnnounceUtc) {
                try {
                    $son = [datetime]::Parse([string]$st.LastRebootAnnounceUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
                    $fark = ((Get-Date) - $son).TotalMinutes
                    if ($fark -lt 10) { $kisit.Gonder = $false; $kisit.BekleDk = [int][math]::Round(10 - $fark) }
                } catch { }
            }
            if ($kisit.Gonder) { $st.LastRebootAnnounceUtc = (Get-Date).ToString('o') }
        }
        if (-not $kisit.Gonder) {
            Write-Log 'INFO' ('restart anonsu bastan sona gonderildi, ayni anons icin tekrar icin ' + $kisit.BekleDk + ' dk')
            return $false
        }
    }
    $kalan = [math]::Max(0, [int]$CountdownSeconds)
    $metin = $Text
    if ($kalan -gt 0) { $metin += (' ' + $kalan + ' saniye içinde.') }
    $metin += ' Açık belgeler varsa kaydediliyor.'
    Write-Log 'ALERT' ('RESTART ANNOSU: ' + $metin)
    # voiceKey: onbellekteki kadin sesli varyant.
    <#
        Geri sayim suresi ayardan gelir (10/30/45/60 sn...) ama onbellekte YALNIZCA
        60/30/10 klipleri vardir. Anahtar tam denk gelmezse sesli anons internetsiz makinede
        sessizce kaliyordu (edge-tts calismaz, Turkce SAPI yok). Bu yuzden en YAKIN hazir
        sure secilir: gercek kapanma suresi degismez, sadece anons metni yuvarlanir.
    #>
    $vkey = $VoiceKey
    if (-not $vkey) {
        <#  Yuvarlama KISAYA dogru: "45 saniye icinde" derken 30/60 demekten iyidir, cunku
            makine soylendiginden ERKEN kapanir (kullanici "60 dedi, 30'da kapandi" yaşamaz). #>
        if ($kalan -ge 46) { $vkey = 'reboot60'; $hazirSn = 60 }
        elseif ($kalan -ge 21) { $vkey = 'reboot30'; $hazirSn = 30 }
        elseif ($kalan -ge 1) { $vkey = 'reboot10'; $hazirSn = 10 }
        else { $vkey = 'rebootplan'; $hazirSn = 0 }
        if ($kalan -gt 0 -and $kalan -ne $hazirSn) {
            Write-Log 'INFO' ('geri sayim ' + $kalan + ' sn icin hazir ' + $vkey + ' sesi kullanilacak (once uretilmis klipler 60/30/10 sn)')
        }
    }
    # 1) Panel icin bekleyen anons (dosya; panel okuyup konusur)
    $null = Write-VoicePending -Text $metin -Sfx 'reboot' -VoiceKey $vkey
    # 2) Ekran + Telegram
    Show-ScreenMessage -Text $metin
    try { Send-Telegram ('[KRITIK] ' + $env:COMPUTERNAME + ': ' + $metin) } catch { }
    return $true
}

function Show-ScreenMessage {
    <#
        Ekran mesaj kutusu (msg.exe). Ayarlardan KAPATILABILIR (config: EkranMesaji).
        Neden ayri fonksiyon: bu cagri uc yerde (restart anonsu, kullanici bildirimi, anlik
        ag sorunu) tekrarlaniyordu ve hepsi tek bir anahtardan yonetilmiyordu; kullanici
        "mesaj kutularini istemiyorum" dediginde tumunu kapatabilmek gerekiyor.
        Sesli anons (SesliBildirim) ve Telegram bu anahtardan BAGIMSIZ calismaya devam eder.
    #>
    param([string]$Text, [int]$Seconds = 600)
    <#  DİKKAT: Get-Config bir OrderedDictionary döner; onun anahtarları .PSObject.Properties
        ile GÖRÜNMEZ (o üyeler adapter üyeleridir). Bu yüzden IDictionary ise Contains, aksi
        halde PSObject.Properties kullanılır; ilk sürümde kapı bu yüzden hiç çalışmıyordu. #>
    $ekran = $true
    if ($null -ne $global:cfg) {
        $v = $null
        if ($global:cfg -is [System.Collections.IDictionary]) {
            if ($global:cfg.Contains('EkranMesaji')) { $v = $global:cfg['EkranMesaji'] }
        } elseif (@($global:cfg.PSObject.Properties.Name) -contains 'EkranMesaji') {
            $v = $global:cfg.EkranMesaji
        }
        if ($null -ne $v) { $ekran = [bool]$v }
    }
    if (-not $ekran) { return $false }
    try { msg.exe * /TIME:$Seconds ('[' + $env:COMPUTERNAME + '] ' + $Text) 2>&1 | Out-Null; return $true } catch { return $false }
}

function Send-UserNotification {
    param([string]$Text, [string]$Title = 'Uzak Makine Uyarisi', [string]$Key = '')
    $cfg = $global:cfg
    <#
        ANAHTAR BAZLI KISIT: ayni konu icin mesaj NotifyRepeatHours icinde bir kez gider.
        Onceki surumde throttle calismiyordu (bkz. Invoke-StateUpdate aciklamasi) ve ayni
        uyari 8 saat boyunca 276 kez basildi. FARKLI bir konu (yeni hata turu) hicbir zaman
        bastirilmaz - yalnizca ayni mesaj tekrarlanmaz.
    #>
    if (-not $Key) { $Key = $Title }
    $repeat = [double]$cfg.NotifyRepeatHours
    $sonuc = [ordered]@{ Gonder = $true; BekleDk = 0 }
    $null = Invoke-StateUpdate {
        param($st)
        if (([string]$st.LastNotifyKey -eq [string]$Key) -and $st.LastUserNotifyUtc) {
            try {
                $fark = ((Get-Date) - [datetime]::Parse([string]$st.LastUserNotifyUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).TotalHours
                if ($fark -lt $repeat) { $sonuc.Gonder = $false; $sonuc.BekleDk = [int][math]::Round(($repeat - $fark) * 60) }
            } catch { }
        }
        if ($sonuc.Gonder) {
            $st.LastNotifyKey = [string]$Key
            $st.LastUserNotifyUtc = (Get-Date).ToString('o')
        }
    }
    if (-not $sonuc.Gonder) {
        Write-Log 'INFO' ('kullanici bildirimi bastan sona gonderildi (ayni konu: ' + $Title + '), tekrar icin ' + $sonuc.BekleDk + ' dk')
        return $false
    }
    Write-Log 'ALERT' ('KULLANICI BILDIRIMI: ' + $Text)
    Send-Telegram ('[BILDIRIM] ' + $env:COMPUTERNAME + ' - ' + $Title + ': ' + $Text)
    if (Show-ScreenMessage -Text ($Title + ': ' + $Text)) { Write-Log 'INFO' 'ekran bildirimi gosterildi (msg.exe, 10 dk)' }
    return $true
}

function Stop-OfficeForced {
    $killed = @()
    foreach ($p in @('WINWORD', 'EXCEL', 'POWERPNT')) {
        $procs = @(Get-Process -Name $p -ErrorAction SilentlyContinue)
        if ($procs.Count -gt 0) {
            $procs | Stop-Process -Force -ErrorAction SilentlyContinue
            $killed += ($p + ' x' + $procs.Count)
        }
    }
    if ($killed.Count -gt 0) { Start-Sleep -Seconds 5 }
    return $killed
}

function Write-DocsBlockNotice {
    <#
        BELGE KORUMA ÇIKMAZI. OfficeAbortRebootIfStillOpen/IfUnsaved acikken reboot
        belge kaydedilemedigi iptal EDILIR; bu bilincli bir veri kaybi korumasidir ama
        uzaktan müdahale edemeyen bir kullanici icin sistem erisilemez hale gelebilir
        (restart SONSUZA kadar iptal). Burada durumu bir dosyaya yaziyoruz; panel
        "BELGE KORUYUCU ENGELLIYOR" diye gosterip iki secenek sunuyor:
          - Belgeleri kaydet/kapat (guvenli, varsayilan)
          - Yine de yeniden baslat (veri kaybi riski, bilincli kabul)
        Dosya yalnizca ENGEL varken yazilir; engel kalkinca temizlenir.
    #>
    param([string]$Sebep = '')
    try {
        $unsaved = 0; $names = @(); $failed = @()
        $stateFile = Join-Path ($env:windir + '\Temp') 'RemoteWatchdog-docs.json'
        if (Test-Path -LiteralPath $stateFile) {
            try {
                $ds = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
                $unsaved = [int]$ds.unsaved
                $names = @($ds.names)
                $failed = @($ds.failed)
            } catch { }
        }
        $ofis = @(Get-Process -Name 'WINWORD', 'EXCEL' -ErrorAction SilentlyContinue | ForEach-Object { $_.ProcessName })
        $j = [ordered]@{
            at        = (Get-Date).ToString('o')
            reason    = $Sebep
            unsaved   = $unsaved
            names     = @($names)
            failed    = @($failed)
            office    = @($ofis)
            canForce  = $true
        }
        [System.IO.File]::WriteAllText($DocsBlockFile, ($j | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding $true))
    } catch { }
}

function Clear-DocsBlockNotice {
    try { Remove-Item -LiteralPath $DocsBlockFile -Force -ErrorAction SilentlyContinue } catch { }
}

function Request-OfficeSave {
    param([int]$TimeoutSeconds)
    $cfg = $global:cfg
    $tempDir = $env:windir + '\Temp'
    $requestFile = Join-Path $tempDir 'RemoteWatchdog-reboot.flag'
    $resultFile = Join-Path $tempDir 'RemoteWatchdog-office-result.txt'
    $saver = Join-Path (Split-Path -Parent $ScriptPath) 'Protect-OpenDocuments.ps1'
    if (-not $cfg.OfficeSaveBeforeReboot) { return $true }
    if (Test-InBlackout) {
        $killed = Stop-OfficeForced
        $msg = 'blackout saatleri (' + (Get-Date).ToString('dddd HH:mm') + '): zorla yeniden baslatma' + $(if ($killed.Count) { ' - kapatilan: ' + ($killed -join ', ') + ' (kaydedilmemiş belge olabilir)' } else { ' - acik ofis uygulamasi yok' })
        Write-Log 'ALERT' $msg
        Send-Telegram ('[UYARI] ' + $env:COMPUTERNAME + ' ' + $msg)
        return $true
    }
    if (-not (Test-Path -LiteralPath $saver)) { Write-Log 'WARN' ('belge kaydetme betigi bulunamadi: ' + $saver); return $true }
    $stateFile = Join-Path $tempDir 'RemoteWatchdog-docs.json'
    if (Test-Path -LiteralPath $stateFile) {
        try {
            $ds = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
            if ([int]$ds.unsaved -gt 0) {
                Write-Log 'ALERT' ('belge koruyucu ' + $ds.unsaved + ' kaydedilmemiş belge bildiriyor (' + ((@($ds.names)) -join ', ') + '); reboot yapilmiyor')
                if ([bool]$cfg.OfficeAbortRebootIfUnsaved) {
                    Write-DocsBlockNotice -Sebep ('kaydedilmemiş belge: ' + ((@($ds.names)) -join ', '))
                    return $false
                }
            }
        } catch { }
    }
    $officeRunning = @(Get-Process -Name 'WINWORD', 'EXCEL' -ErrorAction SilentlyContinue).Count -gt 0
    if (-not $officeRunning) { Write-Log 'INFO' 'Word/Excel sistemde calismiyor, kaydedilecek belge yok - beklemeden devam'; return $true }
    try { Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue } catch { }
    Set-Content -LiteralPath $requestFile -Value ((Get-Date).ToString('o')) -Encoding UTF8
    Write-Log 'ALERT' ('yeniden baslatma oncesi Word/Excel kaydetme istegi yazildi; ' + $TimeoutSeconds + ' sn bekleniyor')
    $waited = 0
    $done = $false
    $cleared = $false
    while ($waited -lt $TimeoutSeconds) {
        Start-Sleep -Seconds 5
        $waited += 5
        $done = $false
        if (Test-Path -LiteralPath $resultFile) {
            $txt = ''
            try { $txt = Get-Content -LiteralPath $resultFile -Raw } catch { }
            if ($txt -match 'TIMEOUT|HATA') { $done = $true; $cleared = $false; Write-Log 'ERR' ('belge kaydetme sonucu: ' + $txt.Trim()) }
            elseif ($txt.Trim()) { $done = $true; $cleared = $true; Write-Log 'INFO' ('belge kaydetme sonucu: ' + ($txt.Trim() -replace "`r?`n", ' | ')) }
        }
        if ($done) { break }
    }
    try { Remove-Item -LiteralPath $requestFile -Force -ErrorAction SilentlyContinue } catch { }
    if (-not $done -and $waited -ge $TimeoutSeconds) {
        Write-Log 'ERR' ('belge kaydetme zaman asimina ugradi (' + $TimeoutSeconds + ' sn); Word/Excel acik olabilir')
        if ([bool]$cfg.OfficeAbortRebootIfStillOpen) {
            Write-DocsBlockNotice -Sebep ('belge kaydetme zaman aşımı (' + $TimeoutSeconds + ' sn); Word/Excel kapanmadı'
        )
            return $false
        }
        return $true
    }
    # Engel yok: onceki turdan kalan uyariyi temizle.
    Clear-DocsBlockNotice
    return $cleared
}

function Get-RebootBudget {
    param($State, [datetime]$Now = (Get-Date))
    $cfg = $global:cfg
    $list = @()
    if ($State -and $State.PSObject.Properties.Name -contains 'RebootsUtc') {
        foreach ($r in @($State.RebootsUtc)) {
            if (-not $r) { continue }
            try { $list += [datetime]::Parse([string]$r, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind) } catch { }
        }
    }
    $cutoff = $Now.AddHours(-24)
    $recent = @($list | Where-Object { $_ -gt $cutoff } | Sort-Object)
    $max = [int]$cfg.MaxRestartsPerDay
    $cooldown = [double]$cfg.RebootCooldownMinutes
    $lastGap = [double]::MaxValue
    if ($recent.Count -gt 0) { $lastGap = ($Now - $recent[-1]).TotalMinutes }
    return [pscustomobject]@{
        Count24h = $recent.Count
        Max = $max
        LastUtc = $(if ($recent.Count -gt 0) { $recent[-1] } else { $null })
        MinutesSinceLast = $lastGap
        CooldownMinutes = $cooldown
        BudgetExhausted = ($max -gt 0 -and $recent.Count -ge $max)
        InCooldown = ($cooldown -gt 0 -and $lastGap -lt $cooldown)
    }
}

function Get-RebootDecision {
    param($State, [datetime]$Now = (Get-Date), [string[]]$BadNames = @())
    $cfg = $global:cfg
    $b = Get-RebootBudget -State $State -Now $Now
    if ($b.BudgetExhausted) {
        return [pscustomobject]@{ Allowed = $false; Reason = 'daily-budget'; Text = ('24 saat icinde ' + $b.Count24h + ' restart yapildi (sinir ' + $b.Max + '); otomatik restart durduruldu, elle mudahale gerek'); Budget = $b }
    }
    if ($b.InCooldown) {
        return [pscustomobject]@{ Allowed = $false; Reason = 'cooldown'; Text = ('son restartan ' + [math]::Round($b.MinutesSinceLast) + ' dk oldu, bekleme suresi ' + $b.CooldownMinutes + ' dk'); Budget = $b }
    }
    $policy = [string]$cfg.RestartPolicy
    if ($policy -eq 'never') { return [pscustomobject]@{ Allowed = $false; Reason = 'policy-never'; Text = 'RestartPolicy = never'; Budget = $b } }
    if ($policy -eq 'blackout' -and -not (Test-InBlackout -At $Now)) {
        return [pscustomobject]@{ Allowed = $false; Reason = 'outside-blackout'; Text = 'blackout penceresi disinda restart yapilmaz, sadece bilgilendirilir'; Budget = $b }
    }
    return [pscustomobject]@{ Allowed = $true; Reason = 'ok'; Text = ('siyaha girildi; 24 saatte ' + $b.Count24h + '/' + $b.Max + ' restart kullanildi'); Budget = $b }
}

function Get-BootStamp {
    <#
        Makinin GERCEK acilis zamani (ISO). Bir restart'in olup olmadiginin tek
        guvenilir kaniti budur; "restart istedim" degil, "makine yeniden acildi".
    #>
    try {
        $b = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime
        if ($b) { return $b.ToUniversalTime().ToString('o') }
    } catch { }
    return ''
}

function Sync-RebootAccounting {
    <#
        Restart BUTCESINI gercekle mutabakat eder. Sorun: butce "restart istendi" aninda
        artiyordu; shutdown.exe sessizce basarisiz olsa ya da surec geri sayimda kaybolsa
        bile kayit kaliyordu. Uc sahte kayit -> 24 saatlik butce tukendi -> gercek bir
        kesintide sistem hicbir sey yapamaz hale geliyordu (gercekte hic restart olmamisti).
        Simdi: restart istendiginde PendingRebootUtc damgalanir, sonraki dongude
          - acilis zamani DEGISTIYSE  -> gercek restart, butceye yazilir
          - acilis zamani ayni KALIYORSA -> sahte istem, kayit SILINIR, butceye yazilmaz
    #>
    $boot = Get-BootStamp
    if (-not $boot) { return (Get-State) }
    <#
        TEKIL MUHASEBE. Ayni anda iki dongu calisirsa ikisi de "acilis zamani
        degisti" gorur ve ayni satiri iki kez yazar: gunluk raporda tek restart
        iki gorunuyordu (21.10 21:43) ve butce iki kez islenirdi. Dosya kilidi
        (yetkiden bagimsiz) ile tekil hale getirilir.
    #>
    if (-not (Enter-HostLock -Name 'boot' -TimeoutMs 5000)) {
        Write-Log 'INFO' 'boot muhasebesi baska bir dongude yapiliyor; bu calisma atlandi'
        return (Get-State)
    }
    try {
        return Invoke-StateUpdate {
            param($st)
            if (-not $st.LastBootUtc) { $st.LastBootUtc = $boot; return }
            if ($st.LastBootUtc -ne $boot) {
                $gercek = [string]$st.PendingRebootUtc
                <#
                    KAYNAK AYRIMI. PendingRebootUtc yalnizca watchdog restart istediginde
                    yazilir. Dolu ise bu acilis otomatik restart'tir; bos ise makine
                    watchdog disinda (elle kapatma/acma, elle restart, Windows Update,
                    guc kesintisi) yeniden baslamistir. Rapor bu ayrimi gostermeli ki
                    elle yapilan islem "otomatik onarim" gibi okunmasin.
                #>
                $kaynak = if ($gercek) { 'otomatik' } else { 'elle' }
                $liste = @(@($st.RebootsUtc) | Where-Object { $_ })
                if ($gercek -and ($liste -notcontains $gercek)) { $liste += $gercek }
                $st.RebootsUtc = @($liste)
                $st.PendingRebootUtc = ''
                $st.LastBootUtc = $boot
                $st.ConsecutiveFailures = 0
                $st.BreakerKey = ''
                <#
                    Saglikli seri REBOOT ILE yeniden baslar. Aksi halde LastHealthyUtc eski
                    kalir ve sonraki saglikli dongu, reboot'tan hemen sonra butceyi ANINDA
                    sifirlar. (AllOk'daki $oncekiSagliksiz kontrolu tek basina yetmedi:
                    Sync once ConsecutiveFailures/PendingRebootUtc'yi temizliyor ve OutageStartUtc
                    bir iptal/onay yolunda bosaltilmissa dort sinyal de temiz gorunuyordu -
                    14 Eki gecesi LastHealthyUtc 13 Ekim'de kaldi.)
                #>
                $st.LastHealthyUtc = (Get-Date).ToString('o')
                if ($kaynak -eq 'otomatik') {
                    Write-Log 'INFO' ('makine yeniden acildi; restart butceye yazildi (' + $liste.Count + '/' + $cfg.MaxRestartsPerDay + ') | acilis=' + $boot + ' | kaynak=otomatik')
                } else {
                    <#
                        Elle/dış kaynak reboot'unda butce ARTMAZ; eski mesaj her acilista
                        "restart butceye yazildi" dedigi icin rapor/servis kaydi yaniltiyordu.
                    #>
                    Write-Log 'INFO' ('makine yeniden acildi; otomatik restart degil, butceye yazilmadi | acilis=' + $boot + ' | kaynak=elle')
                }
                <#
                    GUNLUK RAPORU YENILE. Rapor gun basina bir kez uretilir (08:00 sonrasi ilk
                    dongude) ve reboot'tan SONRAKIN olaylari icermez; kullanici eski raporda
                    "gecici kesinti" gorur cunku yeni reboot henuz eklenmemis. Kullanici "her
                    gun sormak istemiyor" dedigi icin gercek reboot olunca bugunun raporu
                    silinir; ayni dongunun Write-DailyReport'i onu yeniden uretir.

                    AYLIK RAPOR DA SILINIR. Aylik rapor 60 dk tazelik korumasiyla saatte bir
                    yenilenir; kapa-ac sonrasi aylik "elle ac-kapa" sayisi 1 saate kadar
                    eski kalirdi (kullanici "aylik sayi artmadi" diye sordu). Gunluk raporla
                    ayni desen: dosya silinir, ayni dongunun Write-MonthlyReport'i
                    yeniden uretir. Onceki ayin kapanmis raporuna dokunulmaz.
                #>
                try {
                    $diagDir = Join-Path $BaseDir 'diag'
                    $todayStamp = (Get-Date).ToString('yyyy-MM-dd')
                    foreach ($ext in @('.json', '.md')) {
                        $oldReport = Join-Path $diagDir ('daily-' + $todayStamp + $ext)
                        if (Test-Path -LiteralPath $oldReport) { Remove-Item -LiteralPath $oldReport -Force -ErrorAction SilentlyContinue }
                        $monthStamp = (Get-Date).ToString('yyyy-MM')
                        $oldMonthly = Join-Path $diagDir ('monthly-' + $monthStamp + $ext)
                        if (Test-Path -LiteralPath $oldMonthly) { Remove-Item -LiteralPath $oldMonthly -Force -ErrorAction SilentlyContinue }
                    }
                } catch { }
                return
            }
            if ($st.PendingRebootUtc) {
                <#
                    ERKEN HUKUM VERME. Bekleyen reboot henuz suruyor olabilir (geri sayim +
                    nobetci + kapanma + acilis). Acilis degismedi diye ANINDA "olmadi" deyip
                    damgayi silmek, gerceklesen reboot'un butceye YAZILMAMASINA yol acar
                    (14 Eki 21:59:56'da, 30 sn'lik sayacin 6. saniyesinde yapildi).
                    Kural: damga, reboot penceresinden (gecikme + 180 sn, en az 120 sn) eskiyse
                    sahte sayilir; daha gencse "hala suruyor olabilir" denip birakilir.
                #>
                $bekleyenYasSn = -1
                try { $bekleyenYasSn = [int](((Get-Date) - [datetime]::Parse([string]$st.PendingRebootUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).TotalSeconds) } catch { }
                $pencere = ([int]$global:cfg.RebootDelaySeconds + 180)
                if ($pencere -lt 120) { $pencere = 120 }
                if ($pencere -gt 900) { $pencere = 900 }
                if ($bekleyenYasSn -ge 0 -and $bekleyenYasSn -lt $pencere) {
                    Write-Log 'INFO' ('bekleyen restart henuz suruyor olabilir (' + $bekleyenYasSn + ' sn, pencere ' + $pencere + ' sn); sahte kayit temizlenmedi')
                } else {
                    $sahte = [string]$st.PendingRebootUtc
                    $st.RebootsUtc = @(@($st.RebootsUtc) | Where-Object { $_ -and ([string]$_ -ne $sahte) })
                    $st.PendingRebootUtc = ''
                    Write-Log 'WARN' ('restart GERCEKLESMEDI (acilis zamani degismedi, shutdown reddedilmis olabilir); sahte butce kaydi temizlendi')
                }
            }
        }
    } finally {
        Exit-HostLock -Name 'boot'
    }
}

function Test-AdminForReboot {
    <#
        Zorla restart zincirinde hangi kademelerin kullanilabilecegini belirler.
        Neden ayri fonksiyon: yonetici olmayan bir FastProbe dongusu (RunLevel=Limited)
        WMI Reboot / Restart-Computer cagiramaz; hatayi loglamak yerine o yontemleri
        denememesi daha acik ve gurultusuz.
    #>
    return (Test-Admin)
}

function Confirm-Reboot {
    <#
        -ForceOnly: shutdown.exe yollarini ATLA, dogrudan WMI/RASD/bcdedit kademelerine
        gec. Deadline nöbetçisi "iletildi ama makine açılmadı" dogrulamasini basarisiz
        buldugunda tırmanma icin kullanilir; ayni yollari tekrar denemek zaman kaybidir.
    #>
    param([switch]$ForceOnly)
    <#
        Restart'i GERCEKTE yaptirir, ve YUMUSAK yol kapanirsa ZORLA bir kademeye gecer.

        Neden zincir: shutdown.exe tek basina sessizce basarisiz olabilir (yetki, baska
        bir kapatma islemi, bekleyen servis). Gecede oldugu gibi: shutdown.exe hic
        cagrilmadi bile. Ayrica bir yontem "basarili" donse de makine KAPANMAYABILIR
        (uygulama kapatmayi engelliyor). Bu yuzden sirasiyla:
          1) shutdown.exe /r /t 5       -> yumusak, belgeler zaten kaydedildi
          2) shutdown.exe /r /f /t 0     -> ZORLA, uygulamalari kapatir
          3) WMI Reboot                  -> yumusak, yonetici gerekir
          4) Restart-Computer -Force      -> zorla, yonetici gerekir
          5) bcdedit bootstatuspolicy + shutdown /f
                                       -> Acemi kurtarma kilidi takiliysa son care
        Her kademede nedeni ve sonucu loglanir; hicbiri calismazsa ERR yazilir.
    #>
    $secilen = ''
    $secilenZorla = $false

    <#
        ARGUMAN TIRNAK HATASI (KRITIK, canli testte kanitlandi):
        shutdown.exe'ye argumanlar DIZI olarak verilirken Start-Process bunları
        TIRNAKSIZ birlestirir. "/c RemoteHostWatchdog: onarilamayan baglanti sorunu"
        -> "/r /t 5 /c RemoteHostWatchdog: onarilamayan baglanti sorunu"
        shutdown.exe 8 ayri arguman gorur; /c yalnizca "RemoteHostWatchdog:" metnini alir,
        kalan "onarilamayan baglanti sorunu" GECERSIZ parametre olur ve komut CIKIS KODU 1
        ile basarisiz olur. 09:51:08 testinde goruldu: "shutdown.exe basarisiz (cikis kodu 1)".
        Yani YUMUSAK restart hicbir zaman calismamis; ayni hata zorla (/f) yolunda da vardi.
        COZUM: argumani TEK tirnakli string olarak ver, /c metnini ic tirnakla sar.
        Dogrulama: $p.ExitCode her iki komutta da KONTROL EDILIR; 0 degilse "basarili"
        denmez (onceki /f yolunda cikis kodu hic kontrol edilmiyordu).
    #>
    function Invoke-Shutdown {
        param([string]$ArgLine, [string]$Etiket)
        try {
            $p = Start-Process -FilePath 'shutdown.exe' -ArgumentList $ArgLine -Wait -PassThru -WindowStyle Hidden -ErrorAction Stop
            if ($p.ExitCode -eq 0) { return $true }
            Write-Log 'WARN' ($Etiket + ' basarisiz (cikis kodu ' + $p.ExitCode + '): "' + $ArgLine + '"')
            return $false
        } catch {
            Write-Log 'WARN' ($Etiket + ' calistirilamadi: ' + $_.Exception.Message)
            return $false
        }
    }

    # --- 1) Yumusak restart (yalnizca tam zincir calistiginda) ---
    # /t 5: log ve durum dosyasinin yazilmasi icin kucuk bir pay (gorunmez), /f yok:
    # belgeler kaydedildi, once uygulamalari zorla kapatmayi denemiyoruz.
    if ($ForceOnly) {
        Write-Log 'WARN' 'zorla tırmanma: yumusak yol atlandı, doğrudan zorla yöntemler'
    } elseif (Invoke-Shutdown -ArgLine '/r /t 5 /c "RemoteHostWatchdog: onarilamayan baglanti sorunu"' -Etiket 'shutdown.exe (/r /t 5)') {
        $secilen = 'shutdown.exe /r /t 5'
    } else { Write-Log 'WARN' 'yumusak restart basarisiz; zorla yeniden baslatma deneniyor' }

    # --- 2) Zorla restart (/f) ---
    # Neden ayri kademe: /t 5 yumusak takvimde "basarili" gorunur ama bir uygulama
    # kapatmayi engellerse makine HIC kapanmaz. /f /t 0 bunu atlar.
    # -ForceOnly modunda bu da atlanir: dogrudan WMI/RASD'ye gecilir (tirmanma).
    if (-not $secilen -and $ForceOnly) {
        Write-Log 'WARN' 'shutdown.exe yollari tırmanmada atlandı; WMI / Restart-Computer deneniyor'
    }
    if (-not $secilen -and -not $ForceOnly) {
        if (Invoke-Shutdown -ArgLine '/r /f /t 0 /c "RemoteHostWatchdog: zorla yeniden baslatma"' -Etiket 'shutdown.exe (/r /f /t 0)') {
            $secilen = 'shutdown.exe /r /f /t 0 (zorla)'
            $secilenZorla = $true
            Write-Log 'ALERT' 'yumusak restart yolu kapandi; ZORLA yeniden baslatma (/f) uygulandi'
        }
    }

    # --- 3) WMI Reboot ---
    if (-not $secilen) {
        if (Test-AdminForReboot) {
            try { Invoke-CimMethod -ClassName Win32_OperatingSystem -MethodName Reboot -ErrorAction Stop | Out-Null; $secilen = 'WMI Reboot' }
            catch { Write-Log 'WARN' ('WMI Reboot basarisiz: ' + $_.Exception.Message) }
        } else { Write-Log 'WARN' 'WMI Reboot atlandi: yonetici yetkisi yok (RunLevel=Limited); zorla yontemlere geciliyor' }
    }

    # --- 4) Restart-Computer -Force ---
    if (-not $secilen) {
        if (Test-AdminForReboot) {
            try { Restart-Computer -Force -ErrorAction Stop; $secilen = 'Restart-Computer -Force' }
            catch { Write-Log 'WARN' ('Restart-Computer basarisiz: ' + $_.Exception.Message) }
        } else { Write-Log 'WARN' 'Restart-Computer atlandi: yonetici yetkisi yok (RunLevel=Limited)' }
    }

    # --- 5) Son care: Windows Onarim kilidini kaldirip tekrar dene ---
    # Acemi kurtarma moduna dusmus bir makine yumusak/zorla kapatmayi reddeder;
    # bootstatuspolicy ile bu kilit kaldirilir.
    if (-not $secilen) {
        if (Test-AdminForReboot) {
            try {
                bcdedit /set '{default}' bootstatuspolicy ignoreallfailures 2>&1 | Out-Null
                bcdedit /set '{current}' bootstatuspolicy ignoreallfailures 2>&1 | Out-Null
                Write-Log 'WARN' 'Windows Onarim kilidi (bootstatuspolicy) kaldirildi; tekrar kapatma deneniyor'
                if (Invoke-Shutdown -ArgLine '/r /f /t 0 /c "RemoteHostWatchdog: son care"' -Etiket 'son care shutdown (/f)') {
                    $secilen = 'bcdedit bootstatuspolicy + shutdown /f (son care)'
                    $secilenZorla = $true
                }
            } catch { Write-Log 'WARN' ('son care kapatma basarisiz: ' + $_.Exception.Message) }
        }
    }

    if ($secilen) {
        $ek = if ($secilenZorla) { ' [ZORLA]' } else { '' }
        Write-Log 'ALERT' ('yeniden başlatma Windows''a iletildi: ' + $secilen + $ek + '; 5 sn içinde kapanacak')
    } else {
        Write-Log 'ERR' 'yeniden başlatma HICBIR YONTEMLE baslatilamadi (5 kademe denendi); elle mudahale gerekli'
    }
    return [bool]$secilen
}

function Test-RecoveryBeforeReboot {
    <#
        Yeniden baslatma TETIKLENMEDEN once son bir taze kontrol.
        Gerekce: adaptor elle kapatilip geri acildiginda (veya kablo cekilip geri takildiginda)
        ag saniyeler icinde toparlanir, ama dongu bunu gormeden karar verir ve kullanici
        "ben adaptoru geri actim ama yine de restart etti" durumunda kalir.
        Iki deneme yapilir; ikisi de basariliysa RESTART IPTAL EDILIR.
        DETERMINISTIK: Invoke-Probe yerine Test-InternetFast (sert zaman asimli soket
        kontrolu) kullanilir; DNS takilip kaldiginda onceki surumde bu kontrol donguyu
        olduruyor, shutdown.exe hic cagrilmiyordu.
    #>
    <#
        Yeniden baslatma TETIKLENMEDEN once son bir taze kontrol.
        Gerekce: adaptor elle kapatilip geri acildiginda (veya kablo cekilip geri takildiginda)
        ag saniyeler icinde toparlanir, ama dongu bunu gormeden karar verir ve kullanici
        "ben adaptoru geri actim ama yine de restart etti" durumunda kalir.

        HIZ: bu kontrol karar ile restart arasindaki SON beklemedir; asagida agda her hedef
        kendi zaman asimini bekledigi icin 3 hedef x 4 sn x 2 deneme = ~16 sn yiyordu. Artik
        TEK hedef (1.1.1.1) ve kisa zaman asimi (1.2 sn) ile iki deneme, arada 1 sn => kotu
        yolda en fazla ~3.5 sn. Burada "internet geri geldi mi" sorusunu yanitlamak yeterli;
        asil teshis zaten tam dongude yapildi.
    #>
    for ($deneme = 1; $deneme -le 2; $deneme++) {
        if ((Get-TcpMs -HostName '1.1.1.1' -Port 443 -TimeoutMs 1200) -ge 0) {
            Write-Log 'INFO' ('restart iptal: yeniden baslatma oncesi taze kontrolde internet SAGLIKLI (deneme ' + $deneme + ') - adaptor geri acilmis, restart yapilmadi')
            return $true
        }
        if ($deneme -lt 2) { Start-Sleep -Seconds 1 }
    }
    Write-Log 'INFO' 'restart oncesi taze kontrol de basarisiz (internet hala kopuk) - restart devam ediyor'
    return $false
}

function Invoke-RebootIfNeeded {
    param([bool]$AllOk)
    $cfg = $global:cfg
    if ($Check) { Write-Log 'INFO' 'rapor modu (-Check): yeniden baslatma degerlendirmesi ve durum sayaci degistirilmedi'; return }
    $null = Sync-RebootAccounting
    if ($AllOk) {
        $null = Invoke-StateUpdate {
            param($st)
            <#
                SAGLIKLI SERI BURADA BASLAR. Hata (reboot sonrasi) tam olarak soyleydi:
                LastHealthyUtc BIR KEZ yazilip bir daha GUNCELLENMIYORDU; bu yuzden
                degeri haftalar oncesine sabitleniyor ve makineye reboot sonrasi ILK
                saglikli dongude "uzun sure saglikli kaldi" dedirtip restart butcesini
                ANINDA sifirliyordu. Sonuc: "24 saatte en fazla N restart" butcesi
                fiilen etkisizdi.
                Cozum: bu dongu SAGLIKSIZ durumdan SAGLIKLI duruma gecis mi? (kesinti
                sayaci > 0, kesinti baslangici var, bekleyen reboot var ya da reboot-siz
                onarim merdiveni tukenmis). Oyleyse LastHealthyUtc = simdi (seri sifirdan baslar);
                yalnizca seri HealthyMinutesToReset dk'ya ulasirsa butce sifirlanir.
            #>
            $oncekiSagliksiz = (([int]$st.ConsecutiveFailures) -gt 0) -or (([string]$st.OutageStartUtc) -ne '') -or ([bool]$st.PendingRebootUtc) -or (([int]$st.NetResetPendingReboot) -eq 1)
            $st.ConsecutiveFailures = 0
            $st.NetResetPendingReboot = 0
            $st.OutageStartUtc = ''
            $st.BreakerKey = ''
            if ($oncekiSagliksiz -or -not $st.LastHealthyUtc) {
                $st.LastHealthyUtc = (Get-Date).ToString('o')
            } else {
                try {
                    $lh = [datetime]::Parse([string]$st.LastHealthyUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
                    if (((Get-Date) - $lh).TotalMinutes -ge [double]$cfg.HealthyMinutesToReset) {
                        if (@($st.RebootsUtc).Count -gt 0) { Write-Log 'INFO' ('uzun sure saglikli kaldi, restart butcesi sifirlandi (' + [int]$cfg.HealthyMinutesToReset + ' dk)') }
                        $st.RebootsUtc = @()
                    }
                } catch { $st.LastHealthyUtc = (Get-Date).ToString('o') }
            }
            $st.LastOkUtc = (Get-Date).ToString('o')
        }
        # Kurtulus: acik bir kesinti raporu varsa sonucuyla kapat (rapor yoksa sessizce
        # cikar; saglikli her dongude cagrilabilir).
        try { $null = Complete-OutageReport -Outcome 'recovered' } catch { }
        return
    }
    <#
        YETKISIZ DONGU ZORLA RESTART KARARI VERMESIN.
        Guvenilir restart yolu deadline nöbetçisidir ve o SYSTEM + admin gerektirir.
        Normal kullanici baglaminda calisan bir dongu (NetListen/FastProbe'in tetikledigi
        -UserFallback veya Start-FullCycle) nöbetçiyi KURAMAZ -> kirilgan geri sayim
        dongusune duser. Oysa SYSTEM dongusu zaten duzenli calisiyor ve AYNI kesintiyi
        gorup admin olarak nöbetçiyle restart eder. Bu yuzden: admin degilsek ve SYSTEM
        dongusu saglam gorunuyorsa karari ONA birakiriz; burada ne sayac artiririz ne de
        restart baslatiriz. Boylece gece gorulen "ikinci dongu de restart karari verdi /
        nöbetçi KURULAMADI" durumu olusmaz.
        NOT: SYSTEM gorevi yoksa (saf kullanici kurulumu) nabiz bayat olur ->
        Test-SystemWatchdogActive false doner ve kirilgan geri sayim devreye girer; bu
        tek secenek oldugu icin korunur.
    #>
    if (-not (Test-Admin) -and (Test-SystemWatchdogActive)) {
        Write-Log 'INFO' 'restart degerlendirmesi SYSTEM dongusune birakildi (bu dongu yonetici degil; nöbetçi kurulamaz, sistem saglam gorunuyor)'
        return
    }
    $bad = @($script:Results | Where-Object { -not $_.Ok -and -not $_.Skipped })
    $unregistered = @($bad | Where-Object { $_.Name -eq 'CRD servisi' -and $_.Detail -match 'host_id=YOK' }).Count -gt 0
    $onlyUnregistered = $unregistered -and ($bad | Where-Object { $_.Name -ne 'CRD servisi' }).Count -eq 0
    if ($onlyUnregistered -and $cfg.RebootSkipIfUnregistered) {
        Write-Log 'INFO' 'yeniden baslatma atlandi: host.json yok, restart ile duzelmez (host yeniden kaydedilmeli)'
        return
    }
    $rebootable = @($bad | Where-Object { $RebootableProblems -contains $_.Name }).Count -gt 0
    if (-not $rebootable) { return }
    $state = Invoke-StateUpdate {
        param($st)
        $st.ConsecutiveFailures = [int]$st.ConsecutiveFailures + 1
        if (-not $st.OutageStartUtc) { $st.OutageStartUtc = (Get-Date).ToString('o') }
    }
    $limit = [int]$cfg.RebootAfterFailedCycles
    if ([int]$state.NetResetPendingReboot -eq 1) { $limit = [math]::Min($limit, 1); Write-Log 'INFO' 'reboot-siz ag onarim kademeleri tukenmisti; restart son care olarak degerlendiriliyor' }
    Write-Log 'INFO' ('basarisiz dongu ' + $state.ConsecutiveFailures + '/' + $limit)
    if ($limit -le 0 -or $state.ConsecutiveFailures -lt $limit) { return }
    $uptime = Get-UptimeMinutes
    if ($uptime -lt [int]$cfg.MinUptimeMinutes) {
        Write-Log 'INFO' ('restart ertelendi: makine sadece ' + $uptime + ' dk acik (esik ' + [int]$cfg.MinUptimeMinutes + ' dk)')
        return
    }
    <#
        KESINTI SURESI ESIGI: canli yoklamalar her dakika calistigi icin 2 saniyelik bir
        kopyalanma bile "1/1 basarisiz dongu" sayilip restart karari uretiyordu. Onarim
        gercekten denenmis ve kesinti MinOutageMinutes kadar surmus olmali.
    #>
    $minKesinti = [int]$cfg.MinOutageMinutes
    if ($minKesinti -gt 0) {
        $kesintiDk = 0
        try { $kesintiDk = ((Get-Date) - [datetime]::Parse([string]$state.OutageStartUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).TotalMinutes } catch { $kesintiDk = 0 }
        if ($kesintiDk -lt $minKesinti) {
            Write-Log 'INFO' ('restart degerlendirmesi bekliyor: kesinti ' + [math]::Round($kesintiDk) + ' dk suruyor (esik ' + $minKesinti + ' dk)')
            return
        }
    }
    $badNames = ($bad | ForEach-Object { $_.Name }) -join ', '
    $decision = Get-RebootDecision -State $state -Now (Get-Date) -BadNames @($bad | ForEach-Object { $_.Name })
    if (-not $decision.Allowed) {
        # Bu iki yolde restart YAPILMAZ ama sorun devam ediyor. Onceki mesaj
        # "durduruldu" diyordu ve kullanici bunu "restart iptal edildi" saniyordu;
        # aslinda hic restart denenmemisti. Metin artik bunu acikca soyluyor.
        if ($decision.Reason -eq 'outside-blackout' -or $decision.Reason -eq 'policy-never') {
            Write-Log 'INFO' ('yeniden başlatma yapılmayacak (' + $decision.Text + '); kullanıcıya bildiriliyor')
            $txt = ('Uzaktan erişim onarılamadı (' + $state.ConsecutiveFailures + ' deneme). Sorun: ' + $badNames + '. Şu anda yeniden başlatma yapılmayacak: ' + $decision.Text + '. Bilgisayarı istediğiniz zaman elle yeniden başlatabilirsiniz.')
            $null = Send-UserNotification -Key ('policy-' + $decision.Reason) -Title 'Bağlantı sorunu - restart yapılmayacak' -Text $txt
        } else {
            <#
                AYNI DEVRE KESICI DURUMUNDA ALERT/MESAJ TEKRARLANMAZ. Onceki surumde bu iki
                satiri her dongude (dakikada bir, iki es zamanli surecle) yaziyor, msg.exe
                ile 8 saat boyunca 276 kutu birikiyordu.
            #>
            $txt = ('Uzaktan erişim onarılamadı. Sorun: ' + $badNames + '. Yeniden başlatma bu turda yapılmayacak: ' + $decision.Text + '. Elle müdahale gerekiyor; bütçe veya bekleme süresi dolunca yeniden değerlendirilecek.')
            if ([string]$state.BreakerKey -ne [string]$decision.Reason) {
                Write-Log 'ALERT' ('yeniden başlatma yapılmayacak (devre kesici): ' + $decision.Text)
                $null = Send-UserNotification -Key ('kesici-' + $decision.Reason) -Title 'Otomatik restart yapılmayacak' -Text $txt
            } else {
                Write-Log 'INFO' ('devre kesici ayni durumda, tekrar edilmedi: ' + $decision.Text)
                $null = Send-UserNotification -Key ('kesici-' + $decision.Reason) -Title 'Otomatik restart yapılmayacak' -Text $txt
            }
        }
        $null = Invoke-StateUpdate {
            param($st)
            $st.ConsecutiveFailures = 0
            $st.BreakerKey = [string]$decision.Reason
        }
        return
    }
    Write-Log 'INFO' ('restart kararı: ' + $decision.Text)
    $null = Invoke-StateUpdate { param($st) $st.BreakerKey = '' }
    <#
        SON KONTROL: karar verildi ama henuz hicbir sey yapilmadi. Burada interneti TAZE
        tekrar yoklariz; kullanici adaptoru (ya da kabloyu) geri acmissa RESTART IPTAL EDILIR.
        Boylece "adaptoru geri actim ama yine de restart etti" durumu olmaz.
        Not: iptal edilirse ConsecutiveFailures ve NetResetPendingReboot sifirlanir; boylece
        eski onarim/restart-son-care isareti temizlenir.
    #>
    if (Test-RecoveryBeforeReboot) {
        $null = Invoke-StateUpdate {
            param($st)
            $st.ConsecutiveFailures = 0
            $st.NetResetPendingReboot = 0
            $st.OutageStartUtc = ''
            $st.LastOkUtc = (Get-Date).ToString('o')
        }
        return
    }
    if (-not (Request-OfficeSave -TimeoutSeconds ([int]$cfg.OfficeSaveTimeoutSeconds))) {
        Write-Log 'ALERT' 'yeniden başlatma iptal edildi: Word/Excel belgeleri kaydedilemedi (kayıp olmaması için durduruldu)'
        <#
            Kullaniciya ACIK yol sun: mesaj "restart yapilmayacak" deyip bitmemeli.
            Panel docs-block.json'u okuyup "Kaydet ve kapat / Yine de kapat" kartini
            gosteriyor; Telegram'da da ayni secenek yazilir. Aksi halde kullanici
            uzaktan ne yapacagini bilemez ve makine erisilemez kalir.
        #>
        Send-Telegram ('[UYARI] ' + $env:COMPUTERNAME + ' yeniden başlatma iptal: kaydedilmemiş Word/Excel belgesi var. Panelden "Kaydet ve kapat" ya da bilinçli olarak "Yine de kapat" seçeneğini kullanın; aksi halde makine yeniden başlamayacak.')
        # Sesli anons: panel pending-voice.json'u okuyup konuşur (host'ta Speak-Text yok).
        $null = Write-RebootAnnounce -Text 'Yeniden başlatma iptal edildi. Kaydedilmemiş belge var. Lütfen belgeleri kaydedin.' -CountdownSeconds 0 -Force -VoiceKey 'docsblock'
        return
    }
    <#
        RESTART SON CARE + KESINTI RAPORU.
        Hızlı tespiti geciktirme: ilk failed dongude karar verilebilir, ancak bu fonksiyon
        restart bildiriminden once reboot'siz 1-4 merdivenini hizli yoklamayla calistirir.
        Iki ardışık saglikli probe gorurse restart iptal edilir; duzelmezse reboot son care.
        Winsock/IP catalog reset bu onarimda yoktur; calistirilirsa Windows reboot borcu olur.
        Kosullar: sorun AG ile ilgili olmali (Internet/Ag katmani), FixNetwork acik,
        admin olunmali. Degilse eski yoldan devam edilir.
    #>
    $agSorunu = (@($bad | Where-Object { $_.Name -eq 'Internet' -or $_.Name -eq 'Ag katmani' }).Count -gt 0)
    $burst = $null
    if ($agSorunu -and $cfg.FixNetwork -and (Test-Admin) -and -not $Check) {
        $burst = Invoke-PreRebootRepair -BadNames @($bad | ForEach-Object { $_.Name })
        if ($burst.Recovered) {
            $null = Invoke-StateUpdate {
                param($st)
                $st.ConsecutiveFailures = 0
                $st.NetResetPendingReboot = 0
                $st.OutageStartUtc = ''
                $st.LastOkUtc = (Get-Date).ToString('o')
            }
            Send-Telegram ('[BILDIRIM] ' + $env:COMPUTERNAME + ' restart oncesi hizli onarim agi duzeltti (kademe ' + ($burst.Rungs -join ',') + ', ' + $burst.ElapsedSec + ' sn); yeniden baslatma YAPILMADI')
            Write-Log 'INFO' ('restart iptal edildi: restart oncesi hizli onarim agi duzeltti (kademe ' + ($burst.Rungs -join ',') + ')')
            $null = Complete-OutageReport -Outcome 'recovered-by-prereboot-repair'
            return
        }
        if ($burst.Skipped) {
            Write-Log 'WARN' 'restart ertelendi: paralel reboot-siz onarim bitmeden reboot son-care karari verilmeyecek'
            return
        }
        Write-Log 'WARN' ('restart oncesi hizli onarim yetmedi (kademe ' + ($burst.Rungs -join ',') + ', ' + $burst.ElapsedSec + ' sn); restart devam ediyor')
    }
    $lastResortReason = 'otomatik onarım ve son sağlık kontrolleri restartı önleyemedi'
    if ($burst -and -not $burst.Skipped) { $lastResortReason = 'reboot-siz ağ onarım kademeleri yetmedi' }
    Send-Telegram ('[KRİTİK] ' + $env:COMPUTERNAME + ' ' + $state.ConsecutiveFailures + ' kez onarılamadı; ' + $lastResortReason + '. ' + $cfg.RebootDelaySeconds + ' sn sonra yeniden başlatılıyor')
    # Kesinti raporu (burst sonucu dahil). Reboot karari kesinlesti; rapor, reboot'u
    # geciktirmez (hizli yerel sorgular + tek 1.2 sn dis dogrulama).
    if ($agSorunu) { $null = Write-OutageReport -Phase 'pre-reboot' -Burst $burst }
    $hist = @()
    if ($state.PSObject.Properties.Name -contains 'RebootsUtc') { $hist = @($state.RebootsUtc) }
    $cutoff = (Get-Date).AddHours(-24)
    $kept = @()
    foreach ($r in $hist) {
        if (-not $r) { continue }
        try { if ([datetime]::Parse([string]$r, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind) -gt $cutoff) { $kept += [string]$r } } catch { }
    }
    <#
        "RESTART ISTEME" damgasi. Butceye YAZILMAZ; yalnizca PendingRebootUtc isaretlenir.
        Butce kaydi ancak makine gercekten yeniden acildiginda (Sync-RebootAccounting) yazilir.
        Boylece "24 saatte 3 restart" iddiasi, olmayan restart'lar icin butce yakmaz.
    #>
    <#
        DISABLED ADAPTOR KORUMASI. 18 Eki: PnP disable NIC'i kapatti ve NIC reboot'ta da
        geri gelmeyerek acik kaldi (5 ardisik reboot dongusu). Disabled/NotPresent durum
        bir acilis sürücüsü olmadigi icin REBOOT BU DURUMU DÜZELTMEZ; reboot bosuna
        atar ve agi kapali birakir. Bu yuzden fiziksel adaptör devre disi ise restart
        BASLATILMAZ — elle acilmasi (veya onarimda tekrar denenmesi) gerekir.
    #>
    $phys = Get-DefaultPhysicalAdapter
    if ($phys) {
        $st = [string]$phys.Status
        if ($st -eq 'Disabled' -or $st -eq 'NotPresent' -or $st -eq 'LowerLayerDown') {
            Write-Log 'ALERT' ('yeniden başlatma BASLATILMADI: fiziksel adaptör ' + $phys.Name + ' durumda (' + $st + '). Reboot bu durumu düzeltmez (devre dışı kalıcıdır); adaptörü elle açın ya da onarımı tekrar deneyin.')
            return
        }
    }
    $null = Invoke-StateUpdate { param($st) $st.PendingRebootUtc = (Get-Date).ToString('o') }
    Write-Log 'ALERT' ('yeniden başlatma istendi: ' + [int]$cfg.RebootDelaySeconds + ' sn sonra (onaylanan restart ' + $kept.Count + '/' + [int]$cfg.MaxRestartsPerDay + '; bu restart gerçekten olunca sayılacak)')
    $null = Start-CountdownReboot -Reason 'onarilamayan baglanti sorunu' -Problems $badNames -CancelOnRecovery
}

function Stop-DeadlineRebootGuard {
    <#
        Neden var: geri sayimi yapan surec OLURSE restart de olmamaliydi. Gecede tam
        olarak boyle oldu (325 kez sayac basladi, 0 kez bitti, shutdown.exe hic
        cagrilmadi). Sayac dongusu artik DNS'e girmiyor, ama bir dongu sureci
        her zaman olabilir (gorev zaman asimina takilir, oturum kapanir, surec
        cokutulur). Bu yuzden restart, sayac surecinden TAMAMEN BAGIMSIZ bir
        SYSTEM gorevine devredilir: o gorev deadline'da kendisi kapatir.

        Iptal/duzelme durumunda bu gorev kaldirilir; kalan durumda kendini siler.
    #>
    try {
        if (Get-ScheduledTask -TaskName $DeadlineTaskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $DeadlineTaskName -Confirm:$false -ErrorAction SilentlyContinue
            Write-Log 'INFO' ('deadline restart nöbetçisi kaldirildi: ' + $DeadlineTaskName)
        }
    } catch { }
}

function Confirm-DeadlineCancel {
    <#
        Deadline nöbetçisi için iptal işlemini TEK yerde yapar:
          - reboot-ack.json yazar (panel ancak bu dosyayı görünce "gerçekten durdu" der),
          - iptal/bekleyen/anons dosyalarını temizler,
          - nöbetçi görevini kaldırır.
        Neden nöbetçi de ack yazmalı: nöbetçinin var oluş sebebi "sayaç süreci ölmüş
        olabilir" halidir. Sayaç süreci öldüyse ack'ı yazacak başka aktör YOKTUR; panel
        10 sn bekleyip "İptal onaylanmadı, geri sayım sürüyor" der ve kullanıcıya
        yanlış bilgi gider (oysa makine kapanmayacak). Döner: $true = iptal edildi.
    #>
    if (-not (Test-Path -LiteralPath $RebootCancelFile)) { return $false }
    Write-Log 'ALERT' 'deadline nöbetçisi: kullanici iptal bayrağı bulundu, restart yapılmıyor'
    # Sebebi bekleyen dosyadan al (varsa); yoksa genel metin.
    $sebep = 'onarilamayan baglanti sorunu'
    try {
        if (Test-Path -LiteralPath $RebootPendingFile) {
            $pj = Get-Content -LiteralPath $RebootPendingFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if (($pj.PSObject.Properties.Name -contains 'reason') -and $pj.reason) { $sebep = [string]$pj.reason }
        }
    } catch { }
    try {
        $ack = [ordered]@{ cancelled = $true; at = (Get-Date).ToString('o'); reason = $sebep } | ConvertTo-Json
        [System.IO.File]::WriteAllText($RebootAckFile, $ack, (New-Object System.Text.UTF8Encoding $true))
    } catch { }
    foreach ($f in @($RebootCancelFile, $RebootPendingFile, (Join-Path $BaseDir 'pending-voice.json'))) {
        try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch { }
    }
    try {
        $null = Invoke-StateUpdate {
            param($st)
            $st.ConsecutiveFailures = 0
            $st.PendingRebootUtc = ''
            $st.OutageStartUtc = ''
            $st.RebootCancelledUtc = (Get-Date).ToString('o')
        }
    } catch { }
    Stop-DeadlineRebootGuard
    return $true
}

function Test-DeadlineRebootGuardArmed {
    <#
        Deadline nöbetçisi gerçekten kuruldu mu? Neden sorgu: yönetici değilsek
        kurulum başarısız olur ve kararın hâlâ bu süreçte kalması gerekir. Yanlış
        "evet" dönmek restart'ın hiç tetiklenmemesine yol açar.
    #>
    try {
        if (-not (Test-Admin)) { return $false }
        return [bool](Get-ScheduledTask -TaskName $DeadlineTaskName -ErrorAction SilentlyContinue)
    } catch { return $false }
}

function Start-DeadlineRebootGuard {
    <#
        Restart'i sayac surecinden bagimsiz bir SYSTEM gorevine devreder.
        Neden: sayac sureci olurse kaybolabilir; gorev kaybolmaz. Gorev, deadline
        gelince once sagligi TEKRAR kontrol eder (internet donmus olabilir -> iptal),
        sonra zorla restart zincirini cagirir. Boylece "internet dondu, iptal et"
        davranisi korunurken, sayac sureci olmasa bile makine KAPANIR.

        Gorev SYSTEM + RunLevel=Highest oldugu icin kullanici oturumu kapali
        olsa da calisir ve zorla yontemlerin hepsini kullanabilir.
    #>
    param(
        [int]$DelaySeconds = 30,
        [string]$Reason = 'onarilamayan baglanti sorunu',
        [switch]$CancelOnRecovery
    )
    if (-not (Test-Admin)) {
        # Yonetici degilsek gorev kuramayiz; bu durumda asagidaki normal yol
        # (zamanlayici dongusu) calisir. Sessizce gec, ama logla ki gorulebilsin.
        Write-Log 'WARN' 'deadline restart nöbetçisi KURULAMADI (yonetici yetkisi yok); geri sayim dongusu kullanilacak (daha kirilgan)'
        return $false
    }
    try {
        # -CancelOnRecovery GOREVE ARGUMAN olarak gecilir: sayac sureci olup pending
        # dosyasi silinse bile nobetci dogru karari verir (toparlanma iptali YALNIZCA
        # kesinti kaynakli restart'ta gecerli; kullanici/panel zorla restart'inda degil).
        $guardArgs = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ScriptPath + '" -DeadlineReboot'
        if ($CancelOnRecovery) { $guardArgs += ' -CancelOnRecovery' }
        $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $guardArgs
        $prn = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        # StartWhenAvailable: deadline gecmis olsa bile (makine acilmis, sonra
        # tetiklenmis) hemen calisir. ExecutionTimeLimit 0 = kisit yok.
        $stg = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
        $trg = New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds($DelaySeconds)
        Register-ScheduledTask -TaskName $DeadlineTaskName -Action $act -Principal $prn -Settings $stg -Trigger $trg -Force | Out-Null
        Write-Log 'INFO' ('deadline restart nöbetçisi kuruldu: ' + $DeadlineTaskName + ' (SYSTEM, ' + $DelaySeconds + ' sn sonra; sayac sureci olsa bile restart gerceklesir)')
        return $true
    } catch {
        Write-Log 'WARN' ('deadline restart nöbetçisi kurulamadi: ' + $_.Exception.Message + '; geri sayim dongusuna devam')
        return $false
    }
}

function Start-CountdownReboot {
    <#
        Geri sayacli, IPTAL EDILEBILIR yeniden baslatma. Tum restart yollari buradan gecer
        (otomatik karar, paneldeki "Simdi zorla kapat", CRD) ki tek davranis olsun.

        Iki ayri iptal yolu var:
          1) Panelden "Iptal et" -> reboot-cancel.flag. 0,5 sn'de bir kontrol edilir;
             reboot-ack.json yazilir (panelin "gercekten durdu" demesinin tek yolu).
          2) CancelOnRecovery ISE geri sayim sirasinda internet kendiliginden SAGLIKLI
             cikarsa iptal edilir (kullanici adaptoru/kablonu geri acmis olabilir,
             gereksiz restart olmasin). Kullanici/panel zorla restart'inda bu yol
             KAPALIDIR; internet saglikli olsa bile istenen restart uygulanir.

        Panel hic acilmadiysa da ayni dosyalar yazilir; kullanici yoksa cihaz yine kapanir
        (uzaktan kurtarma davranisi korunur).
    #>
    param(
        [string]$Reason = 'onarilamayan baglanti sorunu',
        [string]$Problems = '',
        [int]$DelaySeconds = 0,
        [switch]$CancelOnRecovery
    )
    $cfg = Get-Config
    $delay = $DelaySeconds
    if ($delay -le 0) { $delay = [int]$cfg.RebootDelaySeconds }
    if ($delay -lt 30) { $delay = 30 }
    if ($delay -gt 600) { $delay = 600 }

    # Onceki turdan kalan isaretleri temizle: yeni sayac sifirdan baslasin.
    foreach ($f in @($RebootCancelFile, $RebootAckFile)) { try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch { } }

    $pending = [ordered]@{
        generated = (Get-Date).ToString('o')
        deadline  = (Get-Date).AddSeconds($delay).ToString('o')
        delaySec  = $delay
        reason    = $Reason
        problems  = $Problems
        cancelOnRecovery = [bool]$CancelOnRecovery
    }
    try {
        [System.IO.File]::WriteAllText($RebootPendingFile, ($pending | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding $true))
    } catch { Write-Log 'WARN' ('restart bildirim dosyasi yazilamadi: ' + $_.Exception.Message) }

    # KULLANICI ANNOSU: panel dosyadan Turkce konusur (ses onbellegi tercih edilir);
    # panel kapaliysa dosya kalir ve 30 dk'ya kadar acilinca konusulur.
    # CountdownSeconds verildigi icin Write-RebootAnnounce klibi sure gore secer (60/30/10).
    $null = Write-RebootAnnounce -Text ('Onarılamayan bağlantı sorunu. Bilgisayar ' + $delay + ' saniye içinde yeniden açılacak.') -CountdownSeconds $delay -Force

    Write-Log 'ALERT' ('yeniden baslatma geri sayimi basladi: ' + $delay + ' sn (iptal edilebilir; sebep: ' + $Reason + ')')

    <#
        NÖBETÇI: restart bu surecten bagimsiz bir SYSTEM gorevine devredilir. Gerekce:
        gecede sayac dongusu hic bitmedi (DNS'te takildi) ve 325 denemeden sifiri
        gerceklesmedi. Artik sayac sureci olsa bile gorev deadline'da kapatir. Iptal
        veya internetin donmesi halinde nöbetçi kaldirilir (asagida).
    #>
    $null = Start-DeadlineRebootGuard -DelaySeconds $delay -Reason $Reason -CancelOnRecovery:$CancelOnRecovery

    $end = (Get-Date).AddSeconds($delay)
    $tick = 0
    while ((Get-Date) -lt $end) {
        # 1) Panelden iptal
        if (Test-Path -LiteralPath $RebootCancelFile) {
            Write-Log 'ALERT' 'yeniden baslatma kullanici tarafindan iptal edildi'
            Stop-DeadlineRebootGuard
            shutdown.exe /a 2>&1 | Out-Null
            try {
                $ack = [ordered]@{ cancelled = $true; at = (Get-Date).ToString('o'); reason = $Reason } | ConvertTo-Json
                [System.IO.File]::WriteAllText($RebootAckFile, $ack, (New-Object System.Text.UTF8Encoding $true))
            } catch { }
            foreach ($f in @($RebootCancelFile, $RebootPendingFile, (Join-Path $BaseDir 'pending-voice.json'))) {
                try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch { }
            }
            # Ayni soruyu 5 dk sonra tekrar sorma: sayaci sifirla.
            # Butce kaydi zaten yazilmadi (yalnizca PendingRebootUtc vardi), o yuzden
            # burada butceden kayit silinmez; PendingRebootUtc temizlenir.
            try {
                $null = Invoke-StateUpdate {
                    param($st)
                    $st.ConsecutiveFailures = 0
                    $st.PendingRebootUtc = ''
                    $st.OutageStartUtc = ''
                    $st.RebootCancelledUtc = (Get-Date).ToString('o')
                }
            } catch { }
            Send-Telegram ('[BILDIRIM] ' + $env:COMPUTERNAME + ' yeniden baslatma iptal edildi (sistem acik kaldi)')
            # msg.exe KULLANILMAZ: panel zaten ekranda anons + balon gosteriyor ve
            # msg.exe 10 dk acik kalan bir pencere oldugu icin kullaniciya iki kutu cikiyordu.
            Write-Log 'ALERT' ('KULLANICI BILDIRIMI: yeniden baslatma iptal edildi - ' + $Reason)
            return $false
        }
        # 2) Geri sayim sirasinda internet toparlandi mi?
        $tick += 1
        # Toparlanma iptali YALNIZCA kesinti kaynakli restart'ta yapilir. Kullanici
        # panelden "zorla yeniden baslat" dediyse (CancelOnRecovery yok) internet
        # saglikli olsa bile iptal EDILMEZ; aksi halde cevrimici makinede bu dugme
        # hicbir zaman restart etmezdi.
        if ($CancelOnRecovery -and (($tick % 12) -eq 0)) {
            <#
                IPTAL HIZLI ALGILANSIN. Bu blok en fazla ~3,6 sn surer (3 x 1,2 sn
                zaman asimi). Onceki surumde iptal bayragi yalnizca while basinda
                kontrol ediliyordu; kullanici tam bu blok sirasinda "Iptal" derse
                watchdog ~3,6 sn gec onay (ack) yaziyordu -> panel "tepki vermiyor"
                gibi gorunuyordu. Artik bloktan ONCE ve her denemeden once bakilir.
            #>
            if (Test-Path -LiteralPath $RebootCancelFile) { continue }
            try {
                <#
                    HIZLI YOKLAMA: YALNIZCA sert zaman asimli TCP (Get-TcpMs, dogrudan IP).
                    Neden hostname/Invoke-Probe YOK: bu dongunun cani kritik. Invoke-Probe ->
                    Invoke-WebRequest once DNS cozer; -TimeoutSec DNS BEKLEMESINI KAPSAMAZ.
                    Yonlendirici/DNS asili kaldiginda tek cagri 11-30 sn bloklar (bu makinede
                    olculdu), 30 sn'lik sayac 50 sn'ye uzar, mutex birakilinir ve FastProbe
                    "calismiyor" deyip yeni dongu acar. Gece olayinda sonuc: geri sayim 325 kez
                    basladi, 0 kez bitti, shutdown.exe HIC cagrilmadi; makineyi ancak Windows
                    Update kapatti. Ayni hata Test-RecoveryBeforeReboot'ta zaten duzeltilmisti,
                    burada uygulanmamisti. Simdi: yalnizca Get-TcpMs, asla DNS'e girmez.
                #>
                $ok = $false
                foreach ($probeIp in @('1.1.1.1', '8.8.8.8', '9.9.9.9')) {
                    if (Test-Path -LiteralPath $RebootCancelFile) { break }
                    if ((Get-TcpMs -HostName $probeIp -Port 443 -TimeoutMs 1200) -ge 0) { $ok = $true; break }
                }
                if (Test-Path -LiteralPath $RebootCancelFile) { continue }
                if ($ok) {
                    Write-Log 'INFO' 'restart iptal edildi: geri sayim sirasinda internet SAGLIKLI cikti'
                    Stop-DeadlineRebootGuard
                    shutdown.exe /a 2>&1 | Out-Null
                    foreach ($f in @($RebootCancelFile, $RebootPendingFile)) { try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch { } }
                    $null = Invoke-StateUpdate {
                        param($st)
                        $st.ConsecutiveFailures = 0
                        $st.NetResetPendingReboot = 0
                        $st.PendingRebootUtc = ''
                        $st.OutageStartUtc = ''
                        $st.LastOkUtc = (Get-Date).ToString('o')
                    }
                    $null = Write-RebootAnnounce -Text 'Bağlantı geri geldi, yeniden başlatma iptal edildi.' -CountdownSeconds 0 -Force -VoiceKey 'rebootcancel'
                    return $false
                }
            } catch { }
            # Hatirlatma anonsu: kullanici baska isle mesgulse duysun.
            $left = [int][math]::Ceiling(($end - (Get-Date)).TotalSeconds)
            if ($left -le 30 -and $left -gt 10) {
                $null = Write-RebootAnnounce -Text ('Bilgisayar ' + $left + ' saniye içinde yeniden açılacak. İptal edebilirsiniz.') -CountdownSeconds 0 -Force -VoiceKey 'reminder'
            }
        } catch {
            <#  Geri sayim ortasinda hata olsa bile restart yapilir: kullaniciyi asla acikta birakmayalim. #>
            Write-Log 'ERR' ('restart geri sayiminda hata: ' + $_.Exception.Message + ' - yine de yeniden baslatma deneniyor')
        }
        Start-Sleep -Milliseconds 500
    }

    # Son kontrol: kullanici tam sayi bittiginde tikladiysa yine de yakalayalim.
    Start-Sleep -Seconds 2
    if (Test-Path -LiteralPath $RebootCancelFile) {
        Write-Log 'ALERT' 'yeniden baslatma son anda iptal edildi'
        Stop-DeadlineRebootGuard
        shutdown.exe /a 2>&1 | Out-Null
        try {
            $ack = [ordered]@{ cancelled = $true; at = (Get-Date).ToString('o'); reason = $Reason } | ConvertTo-Json
            [System.IO.File]::WriteAllText($RebootAckFile, $ack, (New-Object System.Text.UTF8Encoding $true))
        } catch { }
        foreach ($f in @($RebootCancelFile, $RebootPendingFile, (Join-Path $BaseDir 'pending-voice.json'))) {
            try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch { }
        }
        try {
            $null = Invoke-StateUpdate {
                param($st)
                $st.ConsecutiveFailures = 0
                $st.PendingRebootUtc = ''
            }
        } catch { }
        return $false
    }

    Write-Log 'ALERT' 'geri sayim bitti'
    try { Remove-Item -LiteralPath $RebootPendingFile -Force -ErrorAction SilentlyContinue } catch { }
    <#
        CIFT TETIKLEME YARISI ONLENDI. Canli testte (09:51) sayaç süreci ile deadline
        nöbetçisi aynı anda Confirm-Reboot'a girdi: nöbetçinin shutdown.exe cagrisi
        "cikis kodu 1" aldi (cift zamanlama), gunluk iki kere ayni karari yazdi ve
        hangisinin gercekten calistigi belirsizlesti.
        KURAL: nöbetçi KURULDUYSA karar ve eylem ONUNDUR; burada HICbir sey yapilmaz.
        Sayaç yalnizca kullaniciyi bilgilendiren bir geri sayim gorunumudur.
        Nöbetçi kurulAMADIGISA (yonetici yok) eski yol devreye girer.
    #>
    if (Test-DeadlineRebootGuardArmed) {
        Write-Log 'INFO' 'geri sayim bitti; restart KARARI deadline nöbetçisinde (burada tekrar tetiklenmiyor)'
        return $true
    }
    <#
        DOGRULANABILIR RESTART. Dogrudan "shutdown.exe /r /t 0" CAGRILMAZ: cikis kodu
        2>&1 | Out-Null ile atiliyordu, tek log yoktu ve geri sayim bitse bile restart
        gerceklesmeyince (digeri oturum, komut reddi) sistem sessizce acik kaliyordu;
        gunluk butce ise "restart gerceklesmis" sayiyordu. Confirm-Reboot sirasiyla
        shutdown.exe -> zorla /f -> WMI -> Restart-Computer -> bcdedit dener ve hangisinin
        restart ilettigini yazar. Butce kaydi ancak gercekten yeniden acilinda
        (Sync-RebootAccounting) yazilir; PendingRebootUtc o ana kadar durur.
    #>
    Write-Log 'WARN' 'deadline nöbetçisi yok; restart bu süreçten tetikleniyor (daha kırılgan yol)'
    if (-not (Confirm-Reboot)) {
        Write-Log 'ERR' 'restart iletilemedi: butce yazilmadi, PendingRebootUtc duruyor (bir sonraki dongude yeniden denenecek)'
        return $false
    }
    return $true
}

function Show-Results {
    $bad = @($script:Results | Where-Object { -not $_.Ok -and -not $_.Skipped })
    foreach ($r in $script:Results) {
        $tag = if ($r.Skipped) { 'ATLANDI' } elseif ($r.Ok) { 'TAMAM   ' } else { 'SORUN   ' }
        Write-Host ('  [{0}] {1,-24} {2}' -f $tag, $r.Name, $r.Detail)
        if ($r.Repair) { Write-Host ('            onarim: ' + $r.Repair) }
    }
    if ($bad.Count -eq 0) { Write-Log 'INFO' 'SONUC: tum kontroller tamam.' } else { Write-Log 'WARN' ('SONUC: ' + $bad.Count + ' sorun -> ' + (($bad | ForEach-Object { $_.Name }) -join ', ')) }
    return $bad.Count
}

function Write-RepairStatusPatch {
    <#
        Onarim sonrasi last-run.json'u YERINDE gunceller: mevcut kontroller (checks), state ve config
        korunur, sadece zaman damgasi / onarim sonucu / ozet degisir.
        Boylece 60 sn'lik izleyici, panelin kontrol listesini 5 dakika boyunca bosaltmaz.
    #>
    param([bool]$Ok, [string]$Summary, [int]$BadCount = 0)
    $path = Join-Path $BaseDir 'last-run.json'
    $cur = $null
    if (Test-Path -LiteralPath $path) { try { $cur = Read-Status -Path $path } catch { } }
    if (-not $cur) { $null = Write-JsonStatus -AllOk $Ok -Summary $Summary -BadCount $BadCount; return }
    $cur.generated = (Get-Date).ToString('o')
    $cur.ok = $Ok
    $cur.summary = $Summary
    $cur.badCount = $BadCount
    $cur.lastRepair = $script:LastRepair
    $null = Write-Status -Path $path -Object $cur
}

function Write-JsonStatus {
    param([bool]$AllOk, [string]$Summary, [int]$BadCount)
    $cfg = $global:cfg
    $state = Get-State
    $lastRepair = $null
    if ($script:LastRepair) { $lastRepair = $script:LastRepair }
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $taskKnown = $true
    if (-not $task -and -not (Test-Admin)) { $taskKnown = $false }
    $checks = @()
    foreach ($r in $script:Results) {
        $checks += [ordered]@{ name = $r.Name; ok = [bool]$r.Ok; skipped = [bool]$r.Skipped; detail = $r.Detail; repair = $r.Repair; metrics = $(if ($r.Metrics) { $r.Metrics } else { @{} }) }
    }
    $obj = [ordered]@{
        generated = (Get-Date).ToString('o')
        host = $env:COMPUTERNAME
        user = $env:USERNAME
        version = $script:AppVersion
        role = 'host'
        ok = $AllOk
        badCount = $BadCount
        summary = $Summary
        uptimeMinutes = (Get-UptimeMinutes)
        publicIp = $script:PublicIp
        lastRepair = $lastRepair
        lastOutageReport = [string]$state.LastOutageReport
        dailyReportPath = [string]$state.LastDailyReport
        dailyReportAt = $(if ($state.LastDailyReportAt) { (ConvertTo-DailyLocalDateTime $state.LastDailyReportAt).ToString('dd.MM.yyyy HH:mm') } else { '' })
        dailySummary = [string]$state.LastDailySummary
        monthlyReportPath = [string]$state.LastMonthlyReport
        monthlyReportAt = $(if ($state.LastMonthlyReportAt) { (ConvertTo-DailyLocalDateTime $state.LastMonthlyReportAt).ToString('dd.MM.yyyy HH:mm') } else { '' })
        monthlySummary = [string]$state.LastMonthlySummary
        <#  repairWatch: panelin istegini ANINDA isleyecek gorunur bir gorev var mi?
            RemoteHostRepairWatch bir SYSTEM gorevidir ve standart kullaniciya
            gorunmez (schtasks "Erisim engellendi" doner). Bu yuzden kullanici
            yedegi (RemoteHostWatchdogUser) de sayilir: Highest yetkiyle calisir ve
            istegi dongu basinda, 60 sn'lik izleyiciyi beklemeden isler. #>
        repairWatch = $(if ((Get-ScheduledTask -TaskName 'RemoteHostRepairWatch' -ErrorAction SilentlyContinue) -or (Get-ScheduledTask -TaskName 'RemoteHostWatchdogUser' -ErrorAction SilentlyContinue)) { 1 } else { 0 })
        taskInstalled = $(if ($task) { $true } elseif ($taskKnown) { $false } else { 'unknown' })
        taskVisible = $taskKnown
        taskState = $(if ($task) { [string]$task.State } else { 'yok' })
        inBlackout = (Test-InBlackout)
        isHoliday = (Test-IsHoliday)
        checks = $checks
        state = [ordered]@{
            consecutiveFailures = [int]$state.ConsecutiveFailures
            netRepairRung = [int]$state.NetRepairRung
            netResetPendingReboot = [int]$state.NetResetPendingReboot
            crdNoConnCycles = [int]$state.CrdNoConnCycles
            alertKey = [string]$state.AlertKey
            lastOkUtc = [string]$state.LastOkUtc
            lastUserNotifyUtc = [string]$state.LastUserNotifyUtc
            <#  RebootsUtc artik YALNIZCA gercek restartlari icerir (dogrulama:
            PendingRebootUtc damgasi, makine yeniden acilinca butceye yazilir). #>
            reboots24h = @($state.RebootsUtc).Count
            pendingRebootUtc = [string]$state.PendingRebootUtc
            lastBootUtc = [string]$state.LastBootUtc
            outageStartUtc = [string]$state.OutageStartUtc
        }
        config = [ordered]@{
            intervalMinutes = $(if ($task) {
                    $iv = @(foreach ($tg in @($task.Triggers)) { $tg.Repetition.Interval }) | Where-Object { $_ } | Select-Object -First 1
                    $ivn = 0
                    if ($iv -and [int]::TryParse((([string]$iv) -replace '^PT', '' -replace 'M$', ''), [ref]$ivn)) { $ivn } else { 0 }
                } else { 0 })
            restartPolicy = [string]$cfg.RestartPolicy
            minOutageMinutes = [int]$cfg.MinOutageMinutes
            blackoutStart = $cfg.BlackoutStart
            blackoutEnd = $cfg.BlackoutEnd
            blackoutFullDays = @($cfg.BlackoutFullDays)
            holidayMode = [string]$cfg.HolidayMode
            holidays = @(Get-HolidayList)
        }
    }
    $json = $obj | ConvertTo-Json -Depth 6
    $null = Write-Status -Path (Join-Path $BaseDir 'last-run.json') -Object $obj -NoSkip:$NoJson
    if ($Json) { Write-Output $json }
    return $json
}

function Clear-StaleRebootPending {
    <#
        BAYAT reboot-pending.json TEMIZLIGI. Canli olay (07.10 11:52): bir geri sayim
        basladi, sayac SURECI olup dosya SILINMEDI. Panel 12:00'de acilinca bu olu dosyayi
        gordu, geri sayimli restart modali acti ve "baglanti sorunu var, bilgisayar
        yeniden baslatilacak" dedi - oysa deadline 13 saat once gecmisti ve hicbir restart
        planlanmamisti. Kullanici "Iptal" dediginde de onaylayacak sayac yoktu.

        Neden oldu: pending dosyasi yalnizca sayac dongusunun KENDI bitisinde
        (Remove-Item) siliniyor. Surec olurse/killed olursa/oturum kapanirsa dosya kalir
        ve sonsuza kadar yalan bir "restart planlanmis" sinyali uretir.

        KURAL: deadline gecmistir, o halde bu bir RESTART PLANI DEGIL, artiktir. Silinir
        (ack varsa o da), nöbetçi kaldirilir ve state sifirlanir. Yeni sayac zaten
        gerektiginde yeniden yazilir.
    #>
    if (-not (Test-Path -LiteralPath $RebootPendingFile)) {
        # Iptal bayragi tek basina da bir artiktir: deadline gecmis bir sayactan kaldiysa
        # kimse onaylamayacak. Ancak YENI bir sayac baslamis olabilir; o zaman dokunma.
        if (Test-Path -LiteralPath $RebootCancelFile) {
            if (-not (Test-Path -LiteralPath $RebootAckFile)) {
                try { Remove-Item -LiteralPath $RebootCancelFile -Force -ErrorAction SilentlyContinue } catch { }
                Write-Log 'INFO' 'bayat reboot iptal bayragi temizlendi (ack yok, sayac yok)'
            }
        }
        return
    }
    $deadline = $null
    try {
        $pj = Get-Content -LiteralPath $RebootPendingFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($pj.PSObject.Properties.Name -contains 'deadline') { $deadline = $pj.deadline }
    } catch { }
    if (-not $deadline) {
        Write-Log 'WARN' 'reboot-pending.json okunamadi; guvenli tarafta temizleniyor'
    } else {
        try {
            $dl = [datetime]::Parse([string]$deadline, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
            # 60 sn tolerans: saat yuvarlama/yavas dosya yazimi nedeniyle yanlis temizlik yapmayalim.
            if (((Get-Date) - $dl).TotalSeconds -lt 60) { return }
        } catch { return }
    }
    Write-Log 'WARN' ('BAYAT reboot-pending.json temizlendi (deadline ' + $deadline + ' gecmis; sayac sureci olmus). Panel uyandirilmayacak.')
    try { Remove-Item -LiteralPath $RebootPendingFile -Force -ErrorAction SilentlyContinue } catch { }
    try { Remove-Item -LiteralPath $RebootCancelFile -Force -ErrorAction SilentlyContinue } catch { }
    try { Remove-Item -LiteralPath $RebootAckFile -Force -ErrorAction SilentlyContinue } catch { }
    Stop-DeadlineRebootGuard
    try {
        $null = Invoke-StateUpdate {
            param($st)
            $st.PendingRebootUtc = ''
            $st.OutageStartUtc = ''
        }
    } catch { }
}

function Sync-ScheduledTaskInterval {
    <#
        Panelden kaydedilen IntervalMinutes yalnizca config.json'a yaziliyordu;
        gorevin tekrar araligi bir sonraki "Watchdog kur" islemine kadar eski
        kaliyordu. SYSTEM dongusu her calistiginda gercek araligi karsilastirir
        ve yalnizca farkliysa gunceller.
    #>
    param([int]$Minutes)
    if ($Minutes -lt 1) { $Minutes = 5 }
    if ($Minutes -gt 240) { $Minutes = 240 }
    $hedefler = @()
    if (Test-Admin) { $hedefler += $TaskName }
    $hedefler += 'RemoteHostWatchdogUser'
    foreach ($tn in $hedefler) {
        try {
            $task = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
            if (-not $task) { continue }
            $degisti = $false
            $yeniTetikler = @()
            foreach ($t in @($task.Triggers)) {
                if ($t.Repetition -and -not [string]::IsNullOrWhiteSpace([string]$t.Repetition.Interval)) {
                    $mevcut = -1
                    try { $mevcut = [System.Xml.XmlConvert]::ToTimeSpan([string]$t.Repetition.Interval).TotalMinutes } catch { }
                    if ($mevcut -lt 0 -or [math]::Abs($mevcut - $Minutes) -ge 0.01) {
                        $baslangic = Get-Date
                        try { $baslangic = [datetime]::Parse([string]$t.StartBoundary) } catch { }
                        if ($baslangic -lt (Get-Date).AddMinutes(-1)) { $baslangic = (Get-Date).AddMinutes(1) }
                        $yeniTetikler += (New-ScheduledTaskTrigger -Once -At $baslangic -RepetitionInterval (New-TimeSpan -Minutes $Minutes))
                        $degisti = $true
                        continue
                    }
                }
                $yeniTetikler += $t
            }
            if ($degisti) {
                Set-ScheduledTask -TaskName $tn -Trigger $yeniTetikler -ErrorAction Stop | Out-Null
                Write-Log 'INFO' ('zamanlanmis gorev araligi guncellendi: ' + $tn + ' -> ' + $Minutes + ' dk')
            }
        } catch {
            Write-Log 'WARN' ('zamanlanmis gorev araligi guncellenemedi (' + $tn + '): ' + $_.Exception.Message)
        }
    }
}

function Invoke-Watchdog {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $global:cfg = Get-Config
    Write-Log 'INFO' ('dongu basladi | admin=' + (Test-Admin) + ' | rapor=' + $Check.IsPresent + ' | uptime=' + (Get-UptimeMinutes) + 'dk')
    # ONCE bayat restart bildirimini temizle: panel bu dosyayi gorup yanlis modal acmasin.
    if (-not $Check) { try { Clear-StaleRebootPending } catch { Write-Log 'WARN' ('bayat pending temizligi hatasi: ' + $_.Exception.Message) } }
    # Disk bos alani denetimi: dolu diskte state/log yazimi sessizce basarisiz olur ve
    # watchdog "sessizce olu" hale gelir. Yalnizca uyari uretir, hicbir sey silmez.
    if (-not $Check) { try { Test-DiskSpace } catch { } }
    # Panelden degistirilen kontrol araligini zamanlanmis goreve uygula (yalnizca
    # yetkili dongude; -Check hicbir seyi degistirmez). SYSTEM gorevi yalnizca
    # yoneticiyse, kullanici yedek gorevi ise her zaman denenir.
    if (-not $Check) {
        try { Sync-ScheduledTaskInterval -Minutes ([int]$global:cfg.IntervalMinutes) } catch { Write-Log 'WARN' ('gorev araligi esitleme hatasi: ' + $_.Exception.Message) }
    }
    <#
        ANA SYSTEM GÖREVİ KENDİNİ ONARIR. Gerekçe: bu görev silinirse (kurulum
        sırasında, güncellemede veya elle) watchdog yalnızca açık oturuma bağımlı
        kalır; gece o oturum yokken hiçbir kontrol yapılmaz. Kontrol ucuzdur
        (Get-ScheduledTask) ve yalnızca gerçekten yöneticiyse çalışır.
    #>
    try {
        if ((Test-Admin) -and -not (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) {
            $iv = [int]$global:cfg.IntervalMinutes; if ($iv -le 0) { $iv = 5 }
            $a2 = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ScriptPath + '"')
            $t2 = @((New-ScheduledTaskTrigger -AtStartup), (New-ScheduledTaskTrigger -AtLogOn), (New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $iv)))
            $p2 = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
            $s2 = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 5 -RestartInterval (New-TimeSpan -Minutes 1)
            Register-ScheduledTask -TaskName $TaskName -Action $a2 -Trigger $t2 -Principal $p2 -Settings $s2 -Force | Out-Null
            Write-Log 'WARN' ('ANA SYSTEM görevi EKSİKTİ, döngü içinde yeniden kuruldu: ' + $TaskName)
        }
    } catch { }
    $internetOk = Test-Internet
    if ($internetOk) {
        # Genel IP yalnizca internet VARKEN sorulur: dusuk agda bu cagri 8 sn zaman asimini
        # bekleyip karari/eylemi geciktiriyordu (internet yokken zaten ise yaramaz).
        try { $ip = Invoke-Probe -Url 'https://api.ipify.org' -TimeoutSec 5; if ($ip.Ok) { $script:PublicIp = [string]$ip.Raw.Content } } catch { }
        Test-Clock
        Test-NetworkLayer
        Test-CrdService
        Test-Rdp
        Test-Tunnel
        Test-ServiceRecovery
    } else {
        Write-Log 'WARN' 'internet yok, ag kontrolleri atlaniyor'
    }
    Test-Panel
    Test-ServerPower
    # Onarim istegi bu calisma sirasinda gelmisse (panelden tiklandi) beklemeden uygula
    if (Test-RepairRequestPending) {
        $req2 = Read-RepairRequest
        if ($req2) {
            $null = Invoke-NetworkRepairFlow -MaxRung $req2.Rung -Reason ('panel istedi (' + $req2.RequestedBy + ')')
            Test-NetworkLayer
        }
    }
    $badCount = Show-Results
    $allOk = ($badCount -eq 0)
    $summary = @($script:Results | ForEach-Object { $_.Name + '=' + $(if ($_.Skipped) { 'SKIP' } elseif ($_.Ok) { 'OK' } else { 'FAIL' }) }) -join '; '
    if ($script:PublicIp) { $summary += ' | ip=' + $script:PublicIp }
    Send-Heartbeat -Ok $allOk -Summary $summary
    Invoke-Alerts -AllOk $allOk -Summary $summary
    Invoke-RebootIfNeeded -AllOk $allOk
    if (-not $Check) {
        try { $null = Write-DailyReport -At (Get-Date) -CurrentOk $allOk -CurrentSummary $summary }
        catch { Write-Log 'WARN' ('gunluk rapor uretilemedi: ' + $_.Exception.Message) }
        try { $null = Write-MonthlyReport -At (Get-Date) }
        catch { Write-Log 'WARN' ('aylik istatistik raporu uretilemedi: ' + $_.Exception.Message) }
    }
    $null = Write-JsonStatus -AllOk $allOk -Summary $summary -BadCount $badCount
    return $badCount
}

function Install-Watchdog {
    <#
        Guvenli token kanali: -TelegramTokenFile verildiyse dosyadan okunur ve dosya
        ANINDA silinir.

        YETKI KONTROLU EN BASTA. Daha once once token dosyasi okunup SILINIYOR, sonra
        yonetici degilsek $forward icine -TelegramToken acikca konuluyordu: yani token
        once guvenli kanaldan gelip sonra komut satirina siziyordu. Artik yetki
        kontrolu once yapilir ve yukseltilen surece TOKEN DOSYASININ YOLU gecirilir
        (Start-Process -Verb RunAs ayni kullaniciyi yukseltir, DPAPI ayni hesaba
        bagli oldugu icin dosya yine cozulebilir). -TelegramToken'in geriye uyumlu
        yolu yalnizca cagiran zaten komut satirinda kullandiginda one cikar.
    #>
    # IntervalMinutes: 0 = "belirtilmedi" (sentinel). Script parametresi DEGIL, yerel
    # parametre: cunku ic fonksiyonda $PSBoundParameters BOS doner ve "acikca verildi mi"
    # sorusu orada cevaplanamazdi. Karar script kapsaminda (dispatcher) verilip buraya
    # gecirilir. 0 ise config.json daki deger (yoksa 5) kullanilir.
    param([int]$IntervalMinutes = 0)
    if (-not (Test-Admin)) {
        $forward = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $ScriptPath + '"'), '-Install')
        # Aralik YALNIZCA acikca verildiyse gecirilir; verilmediyse cocuk surec
        # config.json'daki degeri okur (yoksa 5). Aksi halde burada parametre
        # varsayilani ZORLA gecirilir ve yukseltme yolunda ayar sifirlanirdi.
        if ($IntervalMinutes -gt 0) { $forward += @('-IntervalMinutes', [string]$IntervalMinutes) }
        if ($HeartbeatUrl) { $forward += @('-HeartbeatUrl', ('"' + $HeartbeatUrl + '"')) }
        if ($TelegramTokenFile) { $forward += @('-TelegramTokenFile', ('"' + $TelegramTokenFile + '"')) }
        elseif ($TelegramToken) { $forward += @('-TelegramToken', ('"' + $TelegramToken + '"')); Write-Host 'UYARI: token komut satirinda gorunuyor; guvenli icin kurulumu -TelegramTokenFile ile calistirin.' }
        if ($TelegramChatId) { $forward += @('-TelegramChatId', ('"' + $TelegramChatId + '"')) }
        if ($TunnelName) { $forward += @('-TunnelName', ('"' + $TunnelName + '"')) }
        if ($EnableTunnelRepair) { $forward += '-EnableTunnelRepair' }
        if ($KeepSleep) { $forward += '-KeepSleep' }
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $forward
        Write-Host 'Yonetici yetkisiyle yeniden baslatildi.'
        return
    }
    if ($TelegramTokenFile -and (Test-Path -LiteralPath $TelegramTokenFile)) {
        try {
            $blob = Get-Content -LiteralPath $TelegramTokenFile -Raw -ErrorAction Stop
            $TelegramToken = [Net.NetworkCredential]::new('', (ConvertTo-SecureString -String $blob.Trim())).Password
        } catch { Write-Log 'WARN' ('token dosyasi okunamadi: ' + $_.Exception.Message) }
        try { Remove-Item -LiteralPath $TelegramTokenFile -Force -ErrorAction SilentlyContinue } catch { }
    }
    $global:cfg = Get-Config
    <#
        Aralik kaynagi ve config senkronizasyonu.
        Daha once aralik YALNIZCA gorev tetikleyicisine yaziliyordu, config'e degil.
        Iki sonuc doguyordu:
          1) Panelden "Watchdog kur" denildiginde -IntervalMinutes ARGUMANI gonderilmiyordu,
             gorev parametre varsayilani 5 dk'ya donuyor, kullanici ayari sessizce kayboluyordu.
          2) Install-Host.ps1 de varsayilan 5 ile geliyor; ayar 30 ise her yeniden
             kurulumda 5'e donuyordu (Uninstall config'i koruyor, Install degistiriyordu -
             tutarsiz).
        Artik: komut satirinda ACIKCA verilen deger > config'teki deger > 5.
        Karar verilen deger hem goreve hem config'e yazilir; boylece
        Test-SystemWatchdogActive esigi, Get-FullCycleBackoffMinutes ve panelin geri
        sayimi hepsi ayni degere bakiyor.
    #>
    $ivInstall = [int]$IntervalMinutes
    if ($ivInstall -le 0) { try { $ivInstall = [int]$global:cfg.IntervalMinutes } catch { } }
    if ($ivInstall -lt 1) { $ivInstall = 5 }
    if ($ivInstall -gt 240) { $ivInstall = 240 }
    if ([int]$global:cfg.IntervalMinutes -ne $ivInstall) {
        Write-Log 'INFO' ('kontrol araligi guncellendi: ' + [int]$global:cfg.IntervalMinutes + ' -> ' + $ivInstall + ' dk')
        $global:cfg.IntervalMinutes = $ivInstall
    }
    $IntervalMinutes = $ivInstall
    if ($HeartbeatUrl) { $global:cfg.HeartbeatUrl = $HeartbeatUrl }
    if ($TelegramToken) { $global:cfg.TelegramToken = $TelegramToken }
    if ($TelegramChatId) { $global:cfg.TelegramChatId = $TelegramChatId }
    if ($TunnelName) { $global:cfg.TunnelName = $TunnelName }
    if ($EnableTunnelRepair) { $global:cfg.TunnelRepair = $true }
    if ($KeepSleep) {
        $global:cfg.ServerMode = $false
        $global:cfg.DisableHibernation = $false
        $global:cfg.DisableFastStartup = $false
        Write-Log 'INFO' ' profil: dizustu (uyku ve Fast Startup oldugu gibi birakildi)'
    }
    Save-Config $global:cfg
    $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ScriptPath + '"')
    $trgStartup = New-ScheduledTaskTrigger -AtStartup
    $trgLogon = New-ScheduledTaskTrigger -AtLogOn
    $trgRep = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
    $prn = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $stg = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 5 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $TaskName -Action $act -Trigger @($trgStartup, $trgLogon, $trgRep) -Principal $prn -Settings $stg -Force | Out-Null
    Write-Log 'INFO' ('zamanlanmış görev kuruldu: ' + $TaskName + ' (acilista + oturum acilista + her ' + $IntervalMinutes + ' dk)')
    <#
        KENDINI ONARMA: bu gorev olmadan, kullanici oturumu kapaliyken HICBIR sey
        calismaz (sadece FastProbe/UserFallback, ikisi de Interactive). Gecede
        kurulum "KAYIT-TAMAM" demisine ragmen bu SYSTEM gorevi kayitli degildi;
        watchdog yalnizca oturum acikken devam edebildi.

        DOGRULAMA: yalnizca "var mi" diye bakmak YETMEZ. Bu blok hemen bir ust satirdaki
        Register-ScheduledTask tan sonra kostigi icin once yalnizca varlik kontrolu
        yapiliyordu ve teorik olarak HIC tetiklenemiyordu (oluk kod, yaniltici guvence).
        Simdi DEVRE DISI BIRAKILMIS olma durumu da onarilir: paneldeki "Durdur" dugmesi
        ya da kurum politikasi gorevi kapatabiliyor; o durumda kurulum "KAYIT-TAMAM"
        dese bile watchdog sessizce calismiyordu.
    #>
    try {
        $anaGorev = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($anaGorev -and [string]$anaGorev.State -eq 'Disabled') {
            Register-ScheduledTask -TaskName $TaskName -Action $act -Trigger @($trgStartup, $trgLogon, $trgRep) -Principal $prn -Settings $stg -Force | Out-Null
            Write-Log 'WARN' ('ANA SYSTEM görevi DEVRE DISI bulundu, yeniden etkinlestirildi: ' + $TaskName)
        }
    } catch { Write-Log 'WARN' ('ana SYSTEM görevi dogrulanamadi: ' + $_.Exception.Message) }
    # Panelden "Agi / interneti onar" icin ayri, tetikleyicisiz (on-demand) gorev.
    # Ana gorev MultipleInstances=IgnoreNew oldugu icin calisirken baslatilamiyor; bu gorev her zaman aninda baslar.
    try {
        $rAct = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ScriptPath + '" -RepairNetwork')
        $rPrn = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $rStg = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::FromMinutes(20)) -Hidden
        Register-ScheduledTask -TaskName 'RemoteHostRepair' -Action $rAct -Principal $rPrn -Settings $rStg -Force | Out-Null
        Write-Log 'INFO' '-panel onarim gorevi kuruldu: RemoteHostRepair (SYSTEM, sadece panelden tetiklenir, beklemez)'
    } catch { Write-Log 'WARN' ('panel onarim gorevi kurulamadi: ' + $_.Exception.Message) }
    # Normal kullanici SYSTEM gorevlerini adıyla baslatamaz; bu yuzden istek dosyasi 60 sn'de bir kontrol edilir.
    try {
        $wAct = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ScriptPath + '" -RepairWatch')
        $wTrg = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Seconds 60)
        # ExecutionTimeLimit 0 = KISIT YOK. ONCEDEN 5 dk'ti ve bu bir is mantigi hatasidi:
        # Invoke-NetworkRepairFlow kademeleri uygulayip ancak bitince $script:LastRepair'i
        # ve "ag onarimi bitti" ozet satirini yaziyor. 5 dk'ta oldurulen akis yarida
        # kalirdi -> ozet yazilmaz -> panelin canli penceresi bitisi hic gormez, 7 dk
        # bekleyip "Zaman asimi: 7 dk icinde BASLAMADI" der (halbuki baslamisti ve
        # belki kismi onarim uygulanmisti), LastRepair yazilmadigi icin
        # Write-RepairStatusPatch ve Send-Telegram de calismaz, yani kimse bilgilendirilmez.
        # 60 sn'de bir acilan bu izleyici icin kisit uygulamak anlamsiz.
        $wStg = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -Hidden
        Register-ScheduledTask -TaskName 'RemoteHostRepairWatch' -Action $wAct -Trigger $wTrg -Principal $rPrn -Settings $wStg -Force | Out-Null
        Write-Log 'INFO' 'panel onarim izleyicisi kuruldu: RemoteHostRepairWatch (SYSTEM, her 60 sn; istek yoksa aninda cikar)'
    } catch { Write-Log 'WARN' ('panel onarim izleyicisi kurulamadi: ' + $_.Exception.Message) }
    $saver = Join-Path (Split-Path -Parent $ScriptPath) 'Protect-OpenDocuments.ps1'
    if (Test-Path -LiteralPath $saver) {
    $officeTask = 'RemoteHostOfficeSaver'
    $officeVbs = Join-Path (Split-Path -Parent $ScriptPath) 'Start-OfficeSaver.vbs'
    if (Test-Path -LiteralPath $officeVbs) {
        $act2 = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $officeVbs + '"')
    } else {
        $act2 = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $saver + '"')
    }
        $trg2 = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        $trg2b = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes 2)
        $prn2 = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
        $stg2 = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -RestartCount 2 -RestartInterval (New-TimeSpan -Minutes 1)
        try {
            Register-ScheduledTask -TaskName $officeTask -Action $act2 -Trigger @($trg2, $trg2b) -Principal $prn2 -Settings $stg2 -Force | Out-Null
            Write-Log 'INFO' ('belge kaydetme gorevi kuruldu: ' + $officeTask + ' (kullanici ' + $env:USERNAME + ', her 2 dk)')
        } catch { Write-Log 'WARN' ('belge kaydetme gorevi kurulamadi: ' + $_.Exception.Message) }
    } else { Write-Log 'WARN' ('bulge kaydetme betigi yok, reboot oncesi belge koruma devre disi: ' + $saver) }
    # Konsol penceresi olmasin diye wscript ile baslatma: Windows Terminal varsayilan terminal
    # oldugunda -WindowStyle Hidden yok sayilir ve siyah/mavi ekranlar bir gelip bir gider.
    $hiddenVbs = Join-Path (Split-Path -Parent $ScriptPath) 'Start-Hidden.vbs'
    $userTask = 'RemoteHostWatchdogUser'
    try {
        if (Test-Path -LiteralPath $hiddenVbs) {
            $uAct = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $hiddenVbs + '" "' + $ScriptPath + '" -UserFallback')
        } else {
            $uAct = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ScriptPath + '" -UserFallback')
        }
        $uTrg1 = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        $uTrg2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
        $uPrn = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest
        <#  SURE 20 DK: panel "agi onar" dediginde istek bu gorevde isleniyor.
            Onarim 4 kademeye kadar surebilir (her kademede servis/adaptor islemi +
            3 sn bekleme); 10 dk'lik sinir uzun bir onarimi yarida kesebilirdi. #>
        $uStg = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 20) -RestartCount 2 -RestartInterval (New-TimeSpan -Minutes 1)
        Register-ScheduledTask -TaskName $userTask -Action $uAct -Trigger @($uTrg1, $uTrg2) -Principal $uPrn -Settings $uStg -Force | Out-Null
        Write-Log 'INFO' ('kullanici yedek gorevi kuruldu: ' + $userTask + ' (kullanici ' + $env:USERNAME + ', her ' + $IntervalMinutes + ' dk; SYSTEM gorevi saglamsa bekler, silinirse devreye girer)')
    } catch { Write-Log 'WARN' ('kullanici yedek gorevi kurulamadi: ' + $_.Exception.Message) }
    $probeTask = 'RemoteHostFastProbe'
    try {
        if (Test-Path -LiteralPath $hiddenVbs) {
            $fAct = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $hiddenVbs + '" "' + $ScriptPath + '" -FastProbe')
        } else {
            $fAct = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ScriptPath + '" -FastProbe')
        }
        $fTrg = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
        <#
            RunLevel EN ONEMLI DEGISIKLIK: Limited -> Highest.
            Neden: FastProbe sorun gordugunde Start-FullCycle ile tam donguyu BASLATIR.
            Limitli yetkiyle baslatilan dongu admin=False idi; log'da 325 restart
            denemesinin cogu admin=False ile kostu. Admin olmayan dongu WMI Reboot /
            Restart-Computer / adaptor kapat-ac / winsock sifirlama yapamaz (log'da
            "kademe N uygulanmadi (admin gerekir)"). Yani asil kurtarma yetenekleri
            tam da restart'e ihtiyac duydugu anda elinin altinda degildi.
            Highest, gorevi tetikleyen FastProbe surecini de yukseltir; tetikleyen
            kullanici yonetici degilse gorev yine de kurulamaz ve eski seyilde
            calisir (bu durumda aşağıdaki uyari loglanir).
        #>
        $fPrn = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest
        $fStg = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 3)
        Register-ScheduledTask -TaskName $probeTask -Action $fAct -Trigger @($fTrg) -Principal $fPrn -Settings $fStg -Force | Out-Null
        Write-Log 'INFO' ('hizli yoklama gorevi kuruldu: ' + $probeTask + ' (kullanici ' + $env:USERNAME + ', her 1 dk, YUKSELTILMIS yetki; sorun gorurse tam donguyu tetikler)')
    } catch { Write-Log 'WARN' ('hizli yoklama gorevi kurulamadi: ' + $_.Exception.Message) }
    <#
        SUREKLI ag olay dinleyicisi: 60 sn'lik gorev kapanip acildigi icin kablo cekilmesi
        gibi ANLIK olaylari yakalayamaz. Bu gorev surekli calisir ve Windows'un NetworkChange
        olaylarini dinler. 1 dk'lik FastProbe gorevi YEDEK olarak calismaya devam eder
        (yonlendirici/ISP tarafi sorunlarda olay gelmez, 1 dk'de bir yakalanir).
    #>
    $listenTask = 'RemoteHostNetListen'
    try {
        if (Test-Path -LiteralPath $hiddenVbs) {
            $lAct = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $hiddenVbs + '" "' + $ScriptPath + '" -NetListen')
        } else {
            $lAct = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ScriptPath + '" -NetListen')
        }
        $lTrg = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        $lPrn = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
        # -Once TEKRAR YOK: surekli calisir, olayinda kendini yeniden baslatir
        $lStg = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -RestartCount 99 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero)
        Register-ScheduledTask -TaskName $listenTask -Action $lAct -Trigger @($lTrg) -Principal $lPrn -Settings $lStg -Force | Out-Null
        Write-Log 'INFO' ('ag olay dinleyici gorevi kuruldu: ' + $listenTask + ' (kullanici ' + $env:USERNAME + ', surekli; kablo/adaptor/IP degisimi anlik yakalanir)')
    } catch { Write-Log 'WARN' ('ag olay dinleyici gorevi kurulamadi: ' + $_.Exception.Message) }
    Write-Host ('Kuruldu. Elle calistirmak icin: Start-ScheduledTask -TaskName ' + $TaskName)
    Write-Host 'Sunucu modu: BIOS icinde "Restore on AC Power Loss = Power On" ve "Wake on LAN" acik olmali.'
}

function Uninstall-Watchdog {
    if (-not (Test-Admin)) { Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $ScriptPath + '"'), '-Uninstall'); return }
    Write-Log 'WARN' ('Uninstall-Watchdog CALISTIRILDI (PID ' + $PID + ') - zamanlanmis gorevler kaldiriliyor')
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false; Write-Host ('Zamanlanmis gorev kaldirildi: ' + $TaskName) }
    if (Get-ScheduledTask -TaskName 'RemoteHostRepair' -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName 'RemoteHostRepair' -Confirm:$false; Write-Host 'Zamanlanmis gorev kaldirildi: RemoteHostRepair' }
    if (Get-ScheduledTask -TaskName 'RemoteHostRepairWatch' -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName 'RemoteHostRepairWatch' -Confirm:$false; Write-Host 'Zamanlanmis gorev kaldirildi: RemoteHostRepairWatch' }
    if (Get-ScheduledTask -TaskName 'RemoteHostOfficeSaver' -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName 'RemoteHostOfficeSaver' -Confirm:$false; Write-Host 'Zamanlanmis gorev kaldirildi: RemoteHostOfficeSaver' }
    if (Get-ScheduledTask -TaskName 'RemoteHostWatchdogUser' -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName 'RemoteHostWatchdogUser' -Confirm:$false; Write-Host 'Zamanlanmis gorev kaldirildi: RemoteHostWatchdogUser' }
    if (Get-ScheduledTask -TaskName 'RemoteHostFastProbe' -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName 'RemoteHostFastProbe' -Confirm:$false; Write-Host 'Zamanlanmis gorev kaldirildi: RemoteHostFastProbe' }
    if (Get-ScheduledTask -TaskName 'RemoteHostNetListen' -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName 'RemoteHostNetListen' -Confirm:$false; Write-Host 'Zamanlanmis gorev kaldirildi: RemoteHostNetListen' }
    # Tek seferlik deadline nöbetçisi de kalmasin: kaldirilmazsa yeni bir restart
    # kararindan sonra eski deadline'da bekleyip yanlis zamanda kapatabilir.
    if (Get-ScheduledTask -TaskName $DeadlineTaskName -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $DeadlineTaskName -Confirm:$false; Write-Host ('Zamanlanmis gorev kaldirildi: ' + $DeadlineTaskName) }
    Write-Host ('Config/loglar korundu: ' + $BaseDir)
}

function Test-SystemWatchdogActive {
    <#
        SYSTEM (varsayilan) dongu saglam mi?
        BELIRLEYICI: system-heartbeat.json. Dosyayi SADECE varsayilan yol (zamanlanmis
        SYSTEM gorevi) yazar; kullanici yedegi (-UserFallback) ve canli yoklama YAZMAZ.
        Onceki surum iki seyden birine bakiyordu:
          - Get-ScheduledTask: bu makinede SYSTEM gorevi kurulu DEGIL, hep bos donuyordu
          - last-run.json'in "user" alani: bu alani herkes yazabiliyor, guvenilmez
        Sonuc: kullanici yedegi "SYSTEM saglam" sanip kendini kapatiyor, ortada HIC dongu
        kalmiyordu. Isaret dosyasi 2 dongu + 2 dk'de bir tazelenmezse yedek devreye girer.
    #>
    param([int]$StaleMinutes = 0)
    <#
        Esik kaynagi: once last-run.json'daki GERCEK gorev araligi (zamanlanmis gorevin
        tetikleyicisinden okunur), yoksa config.json'daki aralik, yoksa 5 dk.
        ONCEDEN yalnizca $IntervalMinutes (script parametresi, varsayilan 5) kullaniliyordu.
        -UserFallback gorevi yalnizca "-UserFallback" argumaniyla cagrildigi icin parametre
        HER ZAMAN 5 geliyor; ayarlanan aralik (orn. 30 dk) hic dikkate alinmiyordu.
        Sonuc: aralik buyutuldugunde esik 12 dk kalirken SYSTEM gorevi 30 dk'da bir
        kosuyor -> kullanici yedegi surekli "SYSTEM olu" sanip devreye giriyor ve
        admin olmayan tam donguler aciliyordu (onarim kademeleri ve zorla restart
        calismiyor, restart butcesi sahte sayimlarla doluyordu).
        NOT: "$PSBoundParameters.ContainsKey('IntervalMinutes')" BURADA ise YARAMAZ -
        ic fonksiyonda $PSBoundParameters BOS doner (yalnizca kendi parametresini tutar).
        Bu yuzden once GOREVIN gercekten kullandigi araliga (last-run.json) bakilir;
        bu, eski kurulumlarda config eksik olsa bile dogru sonucu verir.

        TAVAN 45 dk: iv*2+2 degeri buyuk araliklarda (iv=30 -> 62 dk) asiri uzun
        beklemeye yol acar; SYSTEM gorevi olse bile kullanici yedegi saatlerce
        beklerdi. 5 dk'da eski davranis (12 dk) aynen korunur.
    #>
    if ($StaleMinutes -le 0) {
        $iv = 0
        try {
            $lrPath = Join-Path $BaseDir 'last-run.json'
            if (Test-Path -LiteralPath $lrPath) {
                $lrj = Get-Content -LiteralPath $lrPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($lrj.config -and ($lrj.config.PSObject.Properties.Name -contains 'intervalMinutes')) { $iv = [int]$lrj.config.intervalMinutes }
            }
        } catch { }
        if ($iv -le 0) { try { $iv = [int](Get-Config).IntervalMinutes } catch { } }
        if ($iv -le 0) { $iv = 5 }
        $StaleMinutes = [math]::Min(($iv * 2 + 2), 45)
    }
    $hb = Join-Path $BaseDir 'system-heartbeat.json'
    if (Test-Path -LiteralPath $hb) {
        try { return (((Get-Date) - (Get-Item -LiteralPath $hb).LastWriteTime).TotalMinutes -lt $StaleMinutes) } catch { return $false }
    }
    <#  Isaret dosyasi yok (ilk kurulum / eski surum): gorev + rapor tazeligi ile devam et. #>
    if (-not (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) { return $false }
    $lr = Join-Path $BaseDir 'last-run.json'
    if (-not (Test-Path -LiteralPath $lr)) { return $false }
    try { return (((Get-Date) - (Get-Item -LiteralPath $lr).LastWriteTime).TotalMinutes -lt $StaleMinutes) } catch { return $false }
}

function Get-ProbeStateInfo {
    <#  probe-state.json icerigi (nesne veya $null). #>
    $f = Join-Path $BaseDir 'probe-state.json'
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    try { return (Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-ProbeState {
    <#  Hizli yoklamanin sonucu: 'ok' | 'bad' | '' (hic calismadi). #>
    $j = Get-ProbeStateInfo
    if (-not $j) { return '' }
    return [string]$j.last
}

function Send-NetDownAnnounce {
    <#
        ANLIK ag sorunu algilandiginda sesli anons. Iki kanaldan birden gider:
          1) pending-voice.json -> panel dosyayi okuyup TURKCE KONUSUR (kullanici duyar).
          2) msg.exe + Telegram -> ekran/telefon bildirimi.
        Bastirma (throttle): kablo takilip cikarildiginda saniyeler icinde arka arkaya olay
        gelir; kullanici her seferinde duymasin diye ayni sorun icin kisa surede tekrar
        anons yapilmaz. "Saglandi" anonsu bastirmadan gecmeli, cunku her seferinde degil,
        sadece gercekten toparlanma aninda soylenmeli.
    #>
    param([string]$Detay = '', [bool]$YeniSorun = $true)
    $cfg = $global:cfg
    # Ayni kesintinin tekrari: onceki durum da 'bad' ise bu yeni olay degil, ayni sorun.
    if (-not $YeniSorun) { return $false }

    $eksik = ([string]$Detay).Trim()
    if (-not $eksik) { $eksik = 'baglanti' }
    $metin = 'Ağ sorunu algılandı. Eksik: ' + $eksik + '. Onarım başlatılıyor.'
    Write-Log 'ALERT' ('ANLIK AG SORUNU: ' + $metin)
    <#
        SES = EKRAN. voiceKey sabit 'netdown' idi; panel hazir klibi caldig icin
        "Eksik: ..." kismi HIC konusulmuyordu (ekranda IP yazarken ses genel cumleyi
        soyluyordu -> "bu bozuk mu?" hissi). Artik eksik katmana gore AYRI onbellekli
        cumle seciliyor; ses de ekranla ayni bilgiyi veriyor. Bilinmeyen katman
        varsa genel 'netdown' dusulur.
    #>
    $vk = 'netdown'
    $e = $eksik.ToLowerInvariant()
    if ($e -match 'ip') { $vk = 'eksikip' }
    elseif ($e -match 'dns|cozum') { $vk = 'eksikdns' }
    elseif ($e -match 'sinyal|mtalk') { $vk = 'eksiksinyal' }
    elseif ($e -match 'tumu|hepsi') { $vk = 'eksiktumu' }
    elseif ($e -match 'baglanti|internet') { $vk = 'eksikbaglanti' }

    # 1) Panel icin bekleyen anons (dosya; panel okuyup konusur)
    # NOT: pending-voice.json TEK dosya ve restart anonsu da onu yazar. Buraya yazdigimiz
    # anonsu bir restart bildirimi ezebilirdi (canli testte boyle oldu), bu yuzden onarim
    # anonsunu KALICI (kuyruk) dosyasina yaziyoruz; panel her iki dosyayi da okur.
    # voiceKey: sabit cumlenin onbellekteki adi. 'Eksik: ...' kismi DINAMIK oldugu icin
    # metin birebir eslesmez; panel bu anahtarla kismi eslesme yapar ve internetsiz
    # kadin sesli anonsu onceden uretilmis dosyadan calar.
    try {
        if (-not (Test-Path -LiteralPath $BaseDir)) { New-Item -ItemType Directory -Force -Path $BaseDir | Out-Null }
        $vfRepair = Join-Path $BaseDir 'pending-repair.json'
        <#  Ayni metin 10 dk'dan tazeyse tekrar yazma: panel ayni cumleyi kuyruga almasin. #>
        $yazilsin = $true
        if (Test-Path -LiteralPath $vfRepair) {
            try {
                $eski = Get-Content -LiteralPath $vfRepair -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($eski -and ([string]$eski.text -eq [string]$metin)) {
                    $yas = 999
                    try { $yas = ((Get-Date) - [datetime]::Parse([string]$eski.at, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).TotalMinutes } catch { }
                    if ($yas -lt 10) { $yazilsin = $false }
                }
            } catch { }
        }
        if ($yazilsin) {
            ([ordered]@{ text = [string]$metin; sfx = 'warn'; voiceKey = $vk; at = (Get-Date).ToString('o') } | ConvertTo-Json) |
                Set-Content -LiteralPath $vfRepair -Encoding UTF8
        }
    } catch { Write-Log 'WARN' ('anlik sorun anonsu dosyasi yazilamadi: ' + $_.Exception.Message) }
    # 2) Ekran + Telegram (kullanici basinda oturum yoksa Telegram devrede kalir)
    $null = Show-ScreenMessage -Text $metin -Seconds 300
    try { Send-Telegram ('[UYARI] ' + $env:COMPUTERNAME + ': ' + $metin) } catch { }
    return $true
}

function Save-ProbeState {
    <#
        Sonucu ve zamani yazar; -Beat ile "yoklama calisiyor" log zamani da guncellenir.
        -Full ile "tam dongu tetiklendi" zamani (fullAt) damgalanir; canli yoklamanin
        geri sayimini (bkz. Test-FullCycleDue) bu deger belirler.
        Dogrudan yazar; es zamanli yoklamalarda nadiren olusabilen yazma hatasinda birkac kez
        tekrar dener ve sonunda gunluk satirina yazar (sessizce yutmaz).
    #>
    param([string]$Last, [switch]$Beat, [switch]$Full)
    $f = Join-Path $BaseDir 'probe-state.json'
    $old = Get-ProbeStateInfo
    # DİKKAT: değişken adı $beatDeger olmalı; PowerShell 5.1'de $beat/$Beat farkı yok sayılır
    # ("-not $Beat" ifadesi yerel $beat değişkenine bağlanıp hata veriyordu).
    $beatDeger = (Get-Date).ToString('o')
    if ($old -and ($old.PSObject.Properties.Name -contains 'beat') -and $old.beat -and (-not $Beat)) { $beatDeger = [string]$old.beat }
    $fullDeger = ''
    if ($old -and ($old.PSObject.Properties.Name -contains 'fullAt') -and $old.fullAt) { $fullDeger = [string]$old.fullAt }
    <#  fullAt YALNIZCA gercekten tam dongu tetiklendiginde (/ -Full) guncellenir. Saglam
        durumda damgalamak yanlisti: ag 1 dk once saglikliyken 2 dk once de tetiklenmis bir
        dongunun ardindan koptsa yeni kesinti geri sayimda kalip sessizce gecikmis olurdu. #>
    if ($Full) { $fullDeger = (Get-Date).ToString('o') }
    $json = [ordered]@{ last = $Last; at = (Get-Date).ToString('o'); beat = $beatDeger; fullAt = $fullDeger } | ConvertTo-Json
    for ($i = 0; $i -lt 3; $i++) {
        try {
            Set-Content -LiteralPath $f -Value $json -Encoding UTF8 -ErrorAction Stop
            return
        } catch {
            Start-Sleep -Milliseconds (150 * ($i + 1))
        }
    }
    Write-Log 'WARN' 'probe-state.json yazilamadi (dosya kilitli olabilir)'
}

function Get-FullCycleBackoffMinutes {
    <#
        Kesinti surerken iki tam dongu arasinda gecmesi gereken en az dakika.
        AMAC GERI SAYIM DEGIL, SADECE FIRTINA KORUMASI: ayni saniyede birden fazla surecin
        tam dongu acmasini engellemek. Bu yuzden SIKI tutulur (varsayilan 1 dk): karar
        gecikmesin. Cifte calismayi zaten Global\RemoteWatchdogCycle kilidi engelliyor.
    #>
    $iv = 0
    try { $iv = [int]$IntervalMinutes } catch { }
    if ($iv -le 0) { try { $iv = [int]$global:cfg.IntervalMinutes } catch { } }
    if ($iv -le 0) { return 1 }
    return [math]::Max(1, [math]::Min(3, [int][math]::Round($iv / 5)))
}

function Test-FullCycleDue {
    <#  Canli yoklama icin tam dongu tetikleme zamani geldi mi? (ilk tespit her zaman) #>
    $j = Get-ProbeStateInfo
    if (-not $j -or -not ($j.PSObject.Properties.Name -contains 'fullAt') -or -not $j.fullAt) { return $true }
    try {
        $son = [datetime]::Parse([string]$j.fullAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        return (((Get-Date) - $son).TotalMinutes -ge (Get-FullCycleBackoffMinutes))
    } catch { return $true }
}

function Test-ProbeBeatDue {
    <#  "Yoklama calisiyor" logu 30 dakikada bir yazilsin mi? (gunluk kirliligini onler) #>
    $j = Get-ProbeStateInfo
    if (-not $j -or -not ($j.PSObject.Properties.Name -contains 'beat') -or -not $j.beat) { return $true }
    try { return (((Get-Date) - [datetime]::Parse([string]$j.beat, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).TotalMinutes -ge 30) } catch { return $true }
}

function Test-CycleRunning {
    <#
        Su an baska bir tam dongu calisiyor mu? (ayni anda tek dongu kurali)
        Kilit iki katmandir: dosya kilidi (yetkiden bagimsiz) ve Global\ mutex.
        Dosya kilidi tutuluyorsa ya da mutex baska bir surecte kilitliyse "calisiyor".
    #>
    $r = Open-HostLock -Name 'cycle'
    if ($r.Locked) {
        try { $r.Stream.Dispose() } catch { }
    } elseif ($r.Held) {
        return $true
    }
    try {
        $m = New-Object System.Threading.Mutex($false, 'Global\RemoteWatchdogCycle')
        $got = $m.WaitOne(0)
        if ($got) { $m.ReleaseMutex() }
        $m.Dispose()
        return (-not $got)
    } catch { return $false }
}

function Invoke-CycleLocked {
    <#
        Tam donguyu kilitle sarar: ayni anda ikinci bir dongu CALISMAZ.
        Neden sart: -UserFallback yolu (canli yoklamanin tetikledigi yol) onceki surumde
        kilidi hic almadan Invoke-Watchdog cagiriyordu. Bu yuzden Test-CycleRunning her
        zaman "calismiyor" diyor ve 1 dakikalik FastProbe her seferinde YENI bir dongu
        baslatiyordu. Sonuc: saniyede bir tam dongu, cift sayimlar, restart butcesinin
        sahte kayitlarla dolmasi ve msg.exe kutu birikimi.
        Kilit iki katmanli: (1) dosya kilidi - yetkiden bagimsiz, oturumlar arasi;
        (2) Global\RemoteWatchdogCycle mutex - dosya kilidinin acilamadigi durumda yedek.
        21.10 21:43'te uc dongu ayni anda kostu: ayni acilis iki kez "makine yeniden
        acildi" olarak yazildi (raporda tek restart iki gorunuyordu) ve durum sayaci
        iki kez artti. Dosya kilidi bu yaris durumu yetkiden bagimsiz olarak bitirir.
        Döner: $true ise iş yapıldı, $false ise başka bir döngü çalışıyordu (atlandı).
    #>
    param([scriptblock]$Action)
    $dosyaKilidi = Enter-HostLock -Name 'cycle' -TimeoutMs 0
    $m = $null
    $owns = $false
    $mutexOk = $true
    try {
        try {
            $m = New-Object System.Threading.Mutex($false, 'Global\RemoteWatchdogCycle')
            $owns = $m.WaitOne(0)
        } catch {
            # Mutex acilamadi (yetki/oturum): dosya kilidi tek basina yeter.
            $mutexOk = $false
            $m = $null
        }
        if (-not $dosyaKilidi -or ($mutexOk -and -not $owns)) { return $false }
        $null = & $Action
        return $true
    } finally {
        if ($m) { try { if ($owns) { $m.ReleaseMutex() } } catch { }; try { $m.Dispose() } catch { } }
        Exit-HostLock -Name 'cycle'
    }
}

function Start-FullCycle {
    <#
        Tam donguyu baslatir (canli yoklama/olay dinleyicisi bir sorun veya duzelme gorunce).
        Zamanlanmis gorev yerine gizli ayri surec kullanilir: gorev icinden Start-ScheduledTask
        cagrisi bu ortamda takilip dongunun hic baslamamasina yol aciyordu.

        ONEMLI: burada -UserFallback GONDERILMEZ. O bayrak "SYSTEM gorevi saglamsa hemen cik"
        demektir; tetiklenen dongunun amaci tam da KONTROLU HEMEN YAPIP KARAR VERMEK oldugu
        icin onu kullanmak yanlisti: canli yoklama sorunu goruyor, tetikliyor, ama dongu
        "SYSTEM saglam" diyip hicbir sey yapmadan cikiyor ve karar bir sonraki 5 dakikalik
        SYSTEM dongusune kaliyordu (12:21'de tetiklendi, karar 12:25'te verildi).
        Varsayilan yol ayni kilidi (Invoke-CycleLocked) kullandigi icin cifte calisma olmaz;
        yonetici olmadigimizdan system-heartbeat.json da yazilmaz.

        Geri sayim damgasi (fullAt) YALNIZCA dongu gercekten baslatildiginda vurulur; kilit
        mesgulse (baska bir dongu zaten kontrolleri yapiyor) damga vurulmaz ki sonraki yoklama
        bosa beklemesin, bir dakika sonra yeniden denesin.
    #>
    if (Test-CycleRunning) { return 'zaten calisiyor' }
    $hiddenVbs = Join-Path (Split-Path -Parent $ScriptPath) 'Start-Hidden.vbs'
    try {
        if (Test-Path -LiteralPath $hiddenVbs) {
            Start-Process -FilePath 'wscript.exe' -ArgumentList ('"' + $hiddenVbs + '" "' + $ScriptPath + '"') -WindowStyle Hidden | Out-Null
        } else {
            Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) -WindowStyle Hidden | Out-Null
        }
        # Tetikleme damgasi: canli yoklamanin geri sayimi bu andan isler.
        Save-ProbeState (Get-ProbeState) -Full
        return 'baslatildi'
    } catch { return ('hata: ' + $_.Exception.Message) }
}

function Get-QuickNetState {
    <#
        CANLI YOKLAMA icin HAFIF ag olcumu. Neden ayri: Get-NetworkHealth tam teshis
        yapar (3 IP denemesi + mtalk + DNS cozumlemesi + https + netstat) ve DUSUK agda
        her adim kendi zaman asimini bekledigi icin 20 saniyeye kadar surabilir. Canli
        yoklama saniyede karar vermeli; burada yalnizca 3 kisa TCP denemesi var (her biri
        1,2 sn). Gercek teshis zaten tetiklenen tam dongude yapilir.
        Donus: [pscustomobject]@{ Ip; Dns; Https; Signal; Detail }
    #>
    param([int]$TimeoutMs = 1200)
    <#
        KISA YOL: ilk IP dener. IP aciliyorsa internet vardir (DNS/HTTPS da dolayli olarak
        calisir) - isim cozumleme yapan iki ek probu atlayarak saglikli tespiti ~0.1 sn'ye
        indiririz (duzelme/duzelme anonsinin gecikmesin diye). Yalnizca IP KAPALIYSA isim
        tabanli proba gideriz ki "DNS mi sorun" ayrimi yapilabilsin.
    #>
    $ip = $false
    foreach ($adr in @('1.1.1.1', '8.8.8.8', '9.9.9.9')) {
        if ((Get-TcpMs -HostName $adr -Port 443 -TimeoutMs $TimeoutMs) -ge 0) { $ip = $true; break }
    }
    if ($ip) {
        return [pscustomobject]@{ Ip = $true; Dns = $true; Https = $true; Signal = $true; Detail = '' }
    }
    # IP yok: DNS cozumlemeyi ve sinyal yolunu ayri ayri olc (akis burada zaten kotudur)
    $dns = ((Get-TcpMs -HostName 'google.com' -Port 443 -TimeoutMs $TimeoutMs) -ge 0)
    $signal = ((Get-TcpMs -HostName 'mtalk.google.com' -Port 443 -TimeoutMs $TimeoutMs) -ge 0)
    $eksik = @(@(if (-not $ip) { 'IP' }) + @(if (-not $dns) { 'DNS' }) + @(if (-not $dns) { 'HTTPS' }) + @(if (-not $signal) { 'sinyal' }) -join ',')
    return [pscustomobject]@{ Ip = $ip; Dns = $dns; Https = $dns; Signal = $signal; Detail = $eksik }
}

function Get-FastProbeDecision {
    <#
        Hafif ag sagligi olcer ve NE YAPILACAGINI dondurur. exit CAGIRMAZ, cunku hem 60 sn
        gorevi hem de surekli olay dinleyicisi ayni karar mantigini kullanir.
        Donus: [pscustomobject]@{ Action='ok'|'full'; Detay='...' }
    #>
    $global:cfg = Get-Config
    $q = Get-QuickNetState
    $bad = -not ($q.Ip -and $q.Dns -and $q.Signal)
    $prev = Get-ProbeState
    $raporBozuk = $false
    $lr = Join-Path $BaseDir 'last-run.json'
    if (Test-Path -LiteralPath $lr) { try { $raporBozuk = (-not [bool](Get-Content -LiteralPath $lr -Raw -Encoding UTF8 | ConvertFrom-Json).ok) } catch { } }
    $duzeldi = (-not $bad) -and (($prev -eq 'bad') -or $raporBozuk)
    if (-not $bad -and -not $duzeldi) {
        $beat = Test-ProbeBeatDue
        Save-ProbeState 'ok' -Beat:$beat
        if ($beat) { Write-Log 'INFO' 'hizli yoklama calisiyor (olay dinleyici + 1 dk yedegi) - ag saglikli' }
        return [pscustomobject]@{ Action = 'ok'; Detay = ''; YeniSorun = $false }
    }
    if ($bad) {
        Save-ProbeState 'bad'
        $eksik = [string]$q.Detail
        <#
            GERI SAYIM (backoff): kesinti surerken her dakika YENI tam dongu baslatmak
            anlamsizdi (internet yokken onarim kademeleri de calisamaz) ama gunlugu, durum
            dosyasini ve restart kararini dakikada bir bozuyordu.
            ONEMLI: geri sayim YALNIZCA kesinti zaten surerken ($prev -eq 'bad') gecerli.
            Yeni bir kesinti (once saglikliyken) HER ZAMAN beklemez: yoksa ag 2 dakika
            once saglikliyken 1 dakika once de tetiklenmis bir dongunun ardindan koparsa
            kesinti sessizce 3 dakika gecikmeli kalir ve "ag sorunu" anonsu hic duyulmaz.
        #>
        $kesintiSuruyor = ($prev -eq 'bad')
        if ($kesintiSuruyor -and -not (Test-FullCycleDue)) {
            $beat = Test-ProbeBeatDue
            Save-ProbeState 'bad' -Beat:$beat
            if ($beat) { Write-Log 'INFO' ('hizli yoklama sorun gordu (' + $eksik + ') - kesinti suruyor, tam dongu kisa surede tekrar calistirilmayacak') }
            return [pscustomobject]@{ Action = 'wait'; Detay = $eksik; YeniSorun = $false }
        }
        <#  Geri sayim damgasini Start-FullCycle vurur (dongu GERCEKTEN baslarsa). Boylece
            kilit mesgul oldugu icin tetikleme yapilamazsa yoklama bosa beklemez. #>
        Save-ProbeState 'bad'
        Write-Log 'WARN' ('hizli yoklama sorun gordu (' + $eksik + ') -> tam dongu tetikleniyor')
        # Yeni kesinti mi? (onceki 'bad' degilse). Anonsu burada yapmiyoruz: Save-ProbeState
        # 'bad' yazdigi icin Send-NetDownAnnounce bastirmaya dusup sessizce cikarirdi.
        return [pscustomobject]@{ Action = 'full'; Detay = $eksik; YeniSorun = (-not $kesintiSuruyor) }
    }
    Save-ProbeState 'ok'
    Write-Log 'INFO' 'hizli yoklama baglanti yeniden geldi -> duzelme kaydi icin tam dongu tetikleniyor'
    return [pscustomobject]@{ Action = 'full'; Detay = 'duzeldi'; YeniSorun = $false }
}

function Invoke-FastProbe {
    <#
        Hafif canli yoklama (60 sn gorevi): sadece ag sagligini olcer (~bir kac sn).
        Saglikliysa sessiz cikar; sorun varsa tam donguyu tetikler. DUSEGECI DE YAKALAR:
        onceki durum kotuydu (veya son rapor hataliysa) ve ag duzeldiyse tam dongu tetiklenir,
        boylece "baglanti duzeldi" kaydi ve sesli anons olusur.
    #>
    $d = Get-FastProbeDecision
    if ($d.Action -eq 'full') {
        # Anlik sorun anonsu: once "duzeldi" gelirse soylenmez, yalnizca yeni kesintide
        if ($d.YeniSorun) { try { $null = Send-NetDownAnnounce -Detay $d.Detay -YeniSorun $true } catch { Write-Log 'WARN' ('anlik sorun anonsu hatasi: ' + $_.Exception.Message) } }
        $gorev = Start-FullCycle
        Write-Log 'INFO' ('tam dongu tetikleme sonucu: ' + $gorev)
    }
    exit 0
}

function Invoke-DeadlineReboot {
    <#
        DEADLINE NÖBETÇISI (SYSTEM gorevi, -DeadlineReboot). Sayac surecinden
        BAGIMSIZ olarak, deadline gelince makineyi kapatir.

        Neden ayri bir görev: gecede sayac yapan surec hic bitmedi (Invoke-Probe ->
        DNS kilitlenmesi) ve 325 restart denemesinin sifiri gerceklesmedi. Artik
        sayac sadece kullaniciyi bilgilendirir; KARAR ve EYLEM bu goreve aittir.
        Sayac sureci cokutulsa/kaybolsa/oturum kapansa bile restart olur.

        Sirasiyla:
          1) Iptal bayragi var mi? -> cikis, hicbir sey yapma (ack yazilir, panel onaylar).
          2) CancelOnRecovery ISE internet toparlandi mi? -> cikis, restart YAPMA
             (kullanici kabloyu geri takmis olabilir). Kullanici/panel zorla
             restart'inda bu adim ATLANIR: cevrimici makinede restart yine olur.
          3) Son and iptal tekrar kontrolu (nobetci basladiktan sonra panelden
             iptal edilmis olabilir).
          4) Hicbiri degilse -> zorla restart zinciri (Confirm-Reboot).
        Gorev bir kez calistiktan sonra kendini siler (tek seferliktir).
    #>
    param([switch]$CancelOnRecovery)
    $global:cfg = Get-Config
    Write-Log 'ALERT' 'deadline nöbetçisi tetiklendi (restart karari bu görevde, sayac sürecinden bağımsız)'

    # 1) Kullanici iptali (panelden veya son andan). Ortak isleyici reboot-ack.json
    #    yazar; sayac sureci olmus olsa bile panel "gercekten durdu" onayini alir.
    if (Confirm-DeadlineCancel) { exit 0 }

    # 2) Internet toparlandi mi? Kullanici kabloyu/adaptoru geri acmis olabilir.
    #    YALNIZCA Get-TcpMs (asla DNS'e girme - sayac dongusunu olduren sey tam olarak bu).
    if ($CancelOnRecovery) {
        <#
            TEK YOKLAMA YETMEZ. Canli olay (01.10 19:04): ag 19:03:54'te toparlanmisti
            ([DUZELTI], her kontrol TAMAM), nöbetçi 27 sn sonra TEK yoklamada basarisiz
            gorunup makineyi yeniden acti. Ag flapping yaparken (DHCP lease sorunu) tek
            anlık olcum yaniltici. Yeniden baslatma isi kesen bir karar oldugu icin
            ARD ARDA 3 basarisiz yoklama istenir; aralarinda 3 sn beklenir.
        #>
        $basarisiz = 0
        $saglikli = $false
        for ($deneme = 1; $deneme -le 3; $deneme++) {
            $ok = $false
            foreach ($probeIp in @('1.1.1.1', '8.8.8.8', '9.9.9.9')) {
                if ((Get-TcpMs -HostName $probeIp -Port 443 -TimeoutMs 1500) -ge 0) { $ok = $true; break }
            }
            if ($ok) {
                <#
                    CIFT DOGRULAMA. Onarim/dalgalanma sirasinda tek "up" gorulebilir ve
                    iptal anonse edilip nobetci kaldirilir; ama ag hala kopuktur ve 1 dk
                    sonra yine reboot gerekir (14 Eki 22:00:26'da oldu: "geri geldi, iptal"
                    denildi, 22:00:28'de hala kopuktu, 22:01'de yine kapatildi).
                    Tam yoklama da saglikliysa GERCEKTEN duzeldi; degilse devam edilir.
                #>
                Start-Sleep -Seconds 2
                $q2 = $null
                try { $q2 = Get-QuickNetState -TimeoutMs 1500 } catch { }
                if ($q2 -and $q2.Ip -and $q2.Dns -and $q2.Signal) { $saglikli = $true; break }
                Write-Log 'INFO' 'deadline nöbetçisi: ilk yoklama saglikli ama dogrulama bozuk (dalgalanma); devam ediliyor'
            }
            $basarisiz++
            Write-Log 'WARN' ('deadline nöbetçisi: internet yok (deneme ' + $deneme + '/3)')
            if ($deneme -lt 3) { Start-Sleep -Seconds 3 }
        }
        if ($saglikli) {
            Write-Log 'INFO' ('deadline nöbetçisi: internet SAGLIKLI cıktı, restart iptal edildi (adaptör/kablo geri açılmış olabilir; deneme ' + (4 - $basarisiz) + ')')
            Stop-DeadlineRebootGuard
            try { Remove-Item -LiteralPath $RebootPendingFile -Force -ErrorAction SilentlyContinue } catch { }
            try {
                $null = Invoke-StateUpdate {
                    param($st)
                    $st.ConsecutiveFailures = 0
                    $st.NetResetPendingReboot = 0
                    $st.PendingRebootUtc = ''
                    $st.OutageStartUtc = ''
                    $st.LastOkUtc = (Get-Date).ToString('o')
                }
            } catch { }
            $null = Write-RebootAnnounce -Text 'Bağlantı geri geldi, yeniden başlatma iptal edildi.' -CountdownSeconds 0 -Force -VoiceKey 'rebootcancel'
            exit 0
        }
    } else {
        Write-Log 'INFO' 'deadline nöbetçisi: kullanici/panel restart''i (toparlanma iptali kapali), dogrudan kapatmaya geciliyor'
    }

    # 2b) SON AND iptal kontrolu: nobetci basladiktan SONRA panelden iptal edilmis
    #     olabilir. Sayac sureci cancel dosyasini kaldirirken bu gorev coktan
    #     baslamissa iptal kaybolmasin diye kapatmadan hemen once TEKRAR bakilir.
    if (Confirm-DeadlineCancel) { exit 0 }

    # 3) Hicbiri degilse: gercekten kapat.
    Write-Log 'ALERT' 'deadline nöbetçisi: internet hâlâ kopuk ve iptal yok -> zorla yeniden başlatma'
    try { Remove-Item -LiteralPath $RebootPendingFile -Force -ErrorAction SilentlyContinue } catch { }

    <#
        BUTCE DAMGASI BURADA VURULUR. Canli olay (01.10 19:04): restart gercekten
        gerceklesmis ama bütçeye "0/5" yazilmis, RebootsUtc bos kalmisti.
        Sebep: "restart istendi" damgasini (PendingRebootUtc) SAYAÇ döngüsü yaziyordu;
        aradaki döngüler Sync-RebootAccounting'te "sahte istem" deyip damgayi
        siliyordu. Damgayi asil restart'i ILETEN süreç (burasi) vurmalı.
        Ayrıca o eski sahte kayıtlar temizlenir: iki gerçek restart aynı anda
        sayılmasın.
    #>
    $null = Invoke-StateUpdate {
        param($st)
        $st.PendingRebootUtc = (Get-Date).ToString('o')
        $st.RebootsUtc = @(@($st.RebootsUtc) | Where-Object { $_ })
    }
    $ok = Confirm-Reboot

    <#
        TESLIM SONRASI DOGRULAMA. Gerekce: shutdown.exe cikis kodu 0 donse bile makine
        KAPANMAYABILIR (oturum kilidi, bekleyen kapatma islemi, guncelleme kilidi).
        09:51 testinde komut "iletildi" denildi ama makine 1 dk sonra hâlâ ayaktaydi.
        Burada acilis zamani gercekten degistiyse is bitti; degismediyse daha sert
        yontemlerle (WMI / Restart-Computer -Force) tekrar denenir.
    #>
    if ($ok) {
        $once = Get-BootStamp
        for ($i = 0; $i -lt 12; $i++) {          # 12 x 2 sn = 24 sn bekle
            Start-Sleep -Seconds 2
            $sonra = Get-BootStamp
            if ($sonra -and $once -and $sonra -ne $once) {
                Write-Log 'ALERT' 'doğrulandı: makine yeniden açıldı, deadline nöbetçisi işini bitirdi'
                Stop-DeadlineRebootGuard
                exit 0
            }
        }
        Write-Log 'WARN' ('restart İLETİLDİ ama 24 sn içinde makine açılmadı (açılış zamanı değişmedi) -> daha sert yöntem deneniyor')
        $ok = Confirm-Reboot -ForceOnly
        if ($ok) {
            Write-Log 'ALERT' 'zorla tırmanma yolu restart iletildi (WMI / Restart-Computer)'
            Start-Sleep -Seconds 10
            $sonra2 = Get-BootStamp
            if ($sonra2 -and $once -and $sonra2 -eq $once) {
                Write-Log 'ERR' 'restart hâlâ gerçekleşmedi; elle müdahale gerekli (makineyi elle yeniden başlatın)'
                Stop-DeadlineRebootGuard
                exit 1
            }
        }
    }
    # Gorev tek seferliktir: calistiktan sonra kendini temizle.
    # (Cikis kodu 0 = restart iletildi veya dogrulandi, 1 = hicbir yontem calismadi)
    Stop-DeadlineRebootGuard
    if ($ok) { exit 0 } else { exit 1 }
}

function Start-NetEventListener {
    <#
        SUREKLI ag olay dinleyicisi. 60 sn'lik gorev kapanip acildigi icin kablo cekilmesi
        gibi ANLIK olaylari yakalayamaz; bu dinleyici Windows'un kendi ag olaylarini dinler
        (System.Net.NetworkInformation.NetworkChange):
            - NetworkAvailabilityChanged : baglanti koptu / geri geldi (kablo, modem, DHCP)
            - NetworkAddressChanged      : IP degisti
        Olay gelince Get-FastProbeDecision calisir; ag sagliysa sessizce cikar, sorunlu/
        duzelmis ise tam donguyu tetikler.

        NEDEN "PORT DINLEME" DEGIL: internet kesildiginde aradaki baglanti kopar, yerel
        soket acik kalir ama yanit gelmez. Kesinti ancak disariya bir baglanti acilip yanit
        alinip alinmadigiyla anlasilir (Get-TcpMs / generate_204) - yani bu olay sadece
        FIZIKSEL katmani (kablo/adaptor/IP) anlik bildirir. Yonlendirici/ISP tarafi sorun
        olursa sinyal gelmez; onun icin 1 dakikalik FastProbe gorevi yedek olarak durur.
    #>
    Write-Log 'INFO' 'ag olay dinleyicisi basliyor (NetworkChange: kablo/adaptor/IP degisimi anlik; 1 dk yedegi devam ediyor)'
    $cs = @'
using System;
using System.Threading;
public class RwNetWatch {
  public static AutoResetEvent Signal = new AutoResetEvent(false);
  public static void Hook() {
    System.Net.NetworkInformation.NetworkChange.NetworkAvailabilityChanged += delegate(object s, System.Net.NetworkInformation.NetworkAvailabilityEventArgs e) {
      Signal.Set();
    };
    System.Net.NetworkInformation.NetworkChange.NetworkAddressChanged += delegate(object s, System.EventArgs e) {
      Signal.Set();
    };
  }
  public static bool Wait(int ms) { return Signal.WaitOne(ms); }
}
'@
    try { Add-Type -TypeDefinition $cs -ErrorAction Stop } catch { Write-Log 'WARN' ('olay dinleyici yuklenemedi: ' + $_.Exception.Message); return 1 }
    try { [RwNetWatch]::Hook() } catch { Write-Log 'WARN' ('olay aboneligi kurulamadi: ' + $_.Exception.Message); return 1 }

    # Baslangicta bir kez yokla (acilista zaten kotu ise hemen yakala)
    $d = Get-FastProbeDecision
    if ($d.Action -eq 'full') { try { $null = Start-FullCycle; Write-Log 'INFO' 'olay dinleyicisi baslangic kontrolu: sorun vardi, tam dongu tetiklendi' } catch { } }
    $son = Get-Date
    while ($true) {
        try {
            # 60 sn'de bir zaman asimi: yedek yoklama (olay gelmezse de calisir)
            if ([RwNetWatch]::Wait(60000)) {
                <#  1 sn: adaptor acilisinda IP/DHCP'nin oturmasina kucak bir pay. Eskiden 3 sn
                    idi ve tespit -> restart zincirine 3 sn saf gecikme ekliyordu. #>
                Start-Sleep -Seconds 1
                Write-Log 'INFO' 'ag olayi geldi (kablo/adaptor/IP degisti) -> anlik yoklama'
                $son = Get-Date
                # Adaptor kapanip acilmasinda birkac deneme: IP/DHCP oturmasini bekle
                for ($i = 1; $i -le 3; $i++) {
                    $dd = Get-FastProbeDecision
                    if ($dd.Action -eq 'full') {
                        if ($dd.YeniSorun) { try { $null = Send-NetDownAnnounce -Detay $dd.Detay -YeniSorun $true } catch { Write-Log 'WARN' ('anlik sorun anonsu hatasi: ' + $_.Exception.Message) } }
                        try { $null = Start-FullCycle; Write-Log 'INFO' 'olay sonrasi tam dongu tetiklendi' } catch { }
                        break
                    }
                    if ($i -lt 3) { Start-Sleep -Seconds 5 }
                }
            } elseif (((Get-Date) - $son).TotalMinutes -ge 1) {
                $dd = Get-FastProbeDecision
                if ($dd.Action -eq 'full') {
                    if ($dd.YeniSorun) { try { $null = Send-NetDownAnnounce -Detay $dd.Detay -YeniSorun $true } catch { Write-Log 'WARN' ('anlik sorun anonsu hatasi: ' + $_.Exception.Message) } }
                    try { $null = Start-FullCycle } catch { }
                    <#  ONCEDEN BURADA 'break' vardi: dinleyici tam donguyu tetikledikten sonra
                        KENDINI KAPATIYORDU ve gorev zamanlayicisinin onu 1 dk sonra yeniden
                        baslatmasina birakiliyordu. Artik durur yok, kesintinin toparlanmasini
                        dinlemeye devam eder. #>
                }
                $son = Get-Date
            }
        } catch { Write-Log 'WARN' ('dinleyici hatasi: ' + $_.Exception.Message); Start-Sleep -Seconds 5 }
    }
}

function Show-Status {
    Write-Host ('=== ' + $TaskName + ' ===')
    <#
        ONEMLI: yonetici OLMAYAN bir oturumdan Get-ScheduledTask, SYSTEM hesabina ait
        gorevleri GOREMEZ (bos doner). Bu yuzden yalnizca gorev tanimlayicisina bakmak
        "zamanlanmis gorev YOK" gibi YANLIS bir sonuc veriyordu. Guvenilir isaret:
        system-heartbeat.json (yalnizca yetkili varsayilan dongu yazar).
    #>
    $systemAktif = Test-SystemWatchdogActive
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($t) {
        $info = Get-ScheduledTaskInfo -TaskName $TaskName
        Write-Host ('durum=' + $t.State + ' | son calisma=' + $info.LastRunTime + ' | son sonuc=' + $info.LastTaskResult + ' | sure=' + $t.Settings.ExecutionTimeLimit)
    } elseif ($systemAktif) {
        Write-Host 'SYSTEM gorevi calisiyor (bu oturumdan tanimlayicisi gorunmuyor; yonetici olmayan oturum SYSTEM gorevlerini goremez)'
    } else {
        Write-Host 'zamanlanmis gorev YOK (-Install calistir)'
    }
    $hb = Join-Path $BaseDir 'system-heartbeat.json'
    if (Test-Path -LiteralPath $hb) {
        try { Write-Host ('SYSTEM nabzi: ' + (Get-Item -LiteralPath $hb).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')) } catch { }
    }
    $state = Get-State
    Write-Host ('ardisik basarisiz dongu: ' + $state.ConsecutiveFailures + ' | son basari: ' + $state.LastOkUtc + ' | son alarm: ' + $state.AlertKey)
    Write-Host ('gercek restart (24s): ' + @($state.RebootsUtc).Count + ' | bekleyen restart: ' + $(if ([string]$state.PendingRebootUtc) { $state.PendingRebootUtc } else { 'yok' }))
    $ut = Get-ScheduledTask -TaskName 'RemoteHostWatchdogUser' -ErrorAction SilentlyContinue
    Write-Host ('kullanici yedegi: ' + $(if ($ut) { $ut.State } else { 'YOK' }) + ' | SYSTEM devrede: ' + (Test-SystemWatchdogActive))
    $ft = Get-ScheduledTask -TaskName 'RemoteHostFastProbe' -ErrorAction SilentlyContinue
    Write-Host ('hizli yoklama: ' + $(if ($ft) { $ft.State } else { 'YOK' }) + ' (her 1 dk, yedek)')
    $lt = Get-ScheduledTask -TaskName 'RemoteHostNetListen' -ErrorAction SilentlyContinue
    Write-Host ('ag olay dinleyici: ' + $(if ($lt) { $lt.State } else { 'YOK' }) + ' (surekli, anlik kablo/adaptor/IP)')
    $dt = Get-ScheduledTask -TaskName $DeadlineTaskName -ErrorAction SilentlyContinue
    Write-Host ('deadline nöbetçisi: ' + $(if ($dt) { $dt.State } else { 'yok (aktif restart beklemiyor)' }) + ' (sayac sürecinden bağımsız zorla restart)')
    $fp = Get-ScheduledTask -TaskName 'RemoteHostFastProbe' -ErrorAction SilentlyContinue
    if ($fp) { Write-Host ('hizli yoklama yetkisi: ' + $(if ($fp.Principal.RunLevel -eq 'Highest') { 'Highest (önerilen)' } else { 'Limited (onarım kademeleri ve zorla restart çalışmaz!)' })) }
    Write-Host ('=== son loglar (' + $LogFile + ') ===')
    if (Test-Path -LiteralPath $LogFile) { Get-Content -LiteralPath $LogFile -Tail 40 | ForEach-Object { Write-Host $_ } } else { Write-Host 'log yok' }
}

if ($Status) { Show-Status; exit 0 }
if ($Version) { Write-Host ('RemoteHostWatchdog ' + $script:AppVersion); exit 0 }
if ($Uninstall) { Uninstall-Watchdog; exit 0 }
if ($AddHoliday) { $global:cfg = Get-Config; Add-HolidayToFile -Dates (@($AddHoliday -split '[,;\s]+' | Where-Object { $_ })); exit 0 }
if ($RemoveHoliday) { $global:cfg = Get-Config; Remove-HolidayFromFile -Dates (@($RemoveHoliday -split '[,;\s]+' | Where-Object { $_ })); exit 0 }
if ($ListHolidays) {
    $global:cfg = Get-Config
    Write-Host ('Tatil modu: ' + $cfg.HolidayMode + ' (full = tatil gunu tamamen blackout, default = normal mesai kurali, none = yok say)')
    Write-Host ('Bugun: ' + (Get-Date).ToString('yyyy-MM-dd dddd') + ' | tatil mi: ' + (Test-IsHoliday))
    $list = Get-HolidayList
    Write-Host ('Kayitli tatil sayisi: ' + $list.Count)
    $list | Sort-Object | ForEach-Object { Write-Host ('  ' + $_) }
    exit 0
}
if ($Install) {
    # Aralik karari BURADA (script kapsami) verilir: ic fonksiyonda $PSBoundParameters
    # bos doner, bu yuzden "acikca verildi mi" ancak burada bilinebilir. Acikca
    # verilmediyse 0 (sentinel) gonderilir; Install-Watchdog config.json'daki degeri
    # korur (yoksa 5).
    Install-Watchdog -IntervalMinutes $(if ($PSBoundParameters.ContainsKey('IntervalMinutes')) { [int]$IntervalMinutes } else { 0 })
    exit 0
}
if ($UserFallback) {
    <#
        PANEL ISTEGI ONCE: panel "Agi/interneti onar" dediginde gorunur ve Highest
        yetkili RemoteHostWatchdogUser gorevini baslatir. Istek burada, SYSTEM
        kontrolunden ve tam donguden ONCE islenmeli; aksi halde istek 60 sn'lik
        SYSTEM izleyicisini (ki panelden gorunmez) bekler ve onarim penceresi
        dakikalarca bos kalir. Onarim akisinin kendi Global\RemoteWatchdogRepair
        kilidi vardir; SYSTEM dongusu ayni istegi almaz (Read-RepairRequest dosyayi
        siler) ve iki akis ayni anda kademe uygulayamaz.
    #>
    $uReq = Read-RepairRequest
    if ($uReq) {
        $global:cfg = Get-Config
        Write-Log 'INFO' ('panel onarim istegi alindi (kullanici gorevi) -> isteme: ' + $uReq.RequestedBy)
        $null = Invoke-NetworkRepairFlow -MaxRung $uReq.Rung -Reason ('panel istedi (' + $uReq.RequestedBy + ')')
        $uH = Get-NetworkHealth
        $uBad = 0
        if (-not ($uH.Ip -and $uH.Dns -and $uH.Https)) { $uBad = 1 }
        Write-RepairStatusPatch -Ok ($uBad -eq 0) -Summary ('ag onarimi (kullanici gorevi): basarili=' + $script:LastRepair.ok) -BadCount $uBad
        Send-Telegram ('[BILDIRIM] ' + $env:COMPUTERNAME + ' ag onarimi bitti (kullanici gorevi): basarili=' + $script:LastRepair.ok)
        exit 0
    }
    if (Test-SystemWatchdogActive) { exit 0 }
    <#  Bilgi seviyesinde: kullanici kurulumunda (SYSTEM gorevi yok) bu normal durumdur.
        Her 5 dakikada bir WARN yazmak gunlugu sisiriyordu. #>
    Write-Log 'INFO' 'varsayilan (SYSTEM) dongu yok veya veri eski -> kullanici yedeği devrede (tam dongu calisiyor)'
    <#  KILIT ONEMLI: bu yol canli yoklamanin tetikledigi yoldur. Kilit alinmazsa her
        yoklama yeni bir dongu acar ve donguler birbirinin durum dosyasini ezer. #>
    if (-not (Invoke-CycleLocked { $null = Invoke-Watchdog })) {
        Write-Log 'INFO' 'baska bir tam dongu calisiyor, bu calisma atlandi'
    }
    exit 0
}
if ($FastProbe) { Invoke-FastProbe; exit 0 }
if ($NetListen) { exit (Start-NetEventListener) }
if ($DeadlineReboot) { exit (Invoke-DeadlineReboot -CancelOnRecovery:$CancelOnRecovery) }
function Invoke-NetEventNow {
    <#
        Dinleyicinin olaydan sonra yaptigi isi elle tetikler (test/deniz aslani icin).
        -NetTestEvent ile cagrilir: "olay geldi" varsayilir ve ayni karar zinciri isler.
    #>
    Write-Log 'INFO' 'olay elle tetiklendi (-NetTestEvent): anlik yoklama baslatiliyor'
    $son = Get-Date
    for ($i = 1; $i -le 3; $i++) {
        $dd = Get-FastProbeDecision
        if ($dd.Action -eq 'full') {
            if ($dd.YeniSorun) { try { $null = Send-NetDownAnnounce -Detay $dd.Detay -YeniSorun $true } catch { Write-Log 'WARN' ('anlik sorun anonsu hatasi: ' + $_.Exception.Message) } }
            try { $null = Start-FullCycle; Write-Log 'INFO' 'olay sonrasi tam dongu tetiklendi (elle test)' } catch { }
            break
        }
        if ($i -lt 3) { Start-Sleep -Seconds 5 }
    }
    exit 0
}

if ($NetTestEvent) { Invoke-NetEventNow }
if ($RepairWatch) {
    # Hafif izleyici: her 60 sn bir kez calisir. Istek dosyasi yoksa aninda cikar (gunluk/JSON dokunulmaz).
    $wReq = Read-RepairRequest
    if (-not $wReq) { exit 0 }
    $global:cfg = Get-Config
    Write-Log 'INFO' ('panel onarim istegi alindi (60 sn izleyici) -> isteme: ' + $wReq.RequestedBy)
    $null = Invoke-NetworkRepairFlow -MaxRung $wReq.Rung -Reason ('panel istedi (' + $wReq.RequestedBy + ')')
    $wH = Get-NetworkHealth
    $wBad = 0
    if (-not ($wH.Ip -and $wH.Dns -and $wH.Https)) { $wBad = 1 }
    Write-RepairStatusPatch -Ok ($wBad -eq 0) -Summary ('ag onarimi (izleyici): basarili=' + $script:LastRepair.ok) -BadCount $wBad
    Send-Telegram ('[BILDIRIM] ' + $env:COMPUTERNAME + ' ag onarimi bitti (izleyici): basarili=' + $script:LastRepair.ok)
    exit 0
}
if ($ForceReboot) {
    $global:cfg = Get-Config
    $state = Get-State
    $state.ConsecutiveFailures = [int]$cfg.RebootAfterFailedCycles
    Save-State $state
    Write-Log 'ALERT' 'elle restart istendi (pano butonu), geri sayimli yeniden baslatma: ' + $cfg.RebootDelaySeconds + ' sn'
    Send-Telegram ('[BILDIRIM] ' + $env:COMPUTERNAME + ' elle restart istendi, ' + $cfg.RebootDelaySeconds + ' sn sonra yeniden baslatilacak')
    if (-not (Request-OfficeSave -TimeoutSeconds ([int]$cfg.OfficeSaveTimeoutSeconds))) {
        Write-Log 'ALERT' 'elle restart iptal: kaydedilmemiş belge var, once kaydedip kapatin'
        Send-Telegram ('[UYARI] ' + $env:COMPUTERNAME + ' restart iptal: kaydedilmemiş Word/Excel belgesi var')
        $null = Invoke-StateUpdate { param($st) $st.PendingRebootUtc = '' }
        exit 1
    }
    # Ayni geri sayimli/iptal edilebilir yol: panel de modal acsin, anons yapsin.
    $null = Start-CountdownReboot -Reason 'siz istediniz (panel butonu)'
    exit 0
}
<#  Varsayilan tam dongu: canli yoklama yoluyla AYNI kilidi kullanir. #>
if (-not (Invoke-CycleLocked {
        $null = Invoke-Watchdog
        <#
            SYSTEM nabzi. Yalnizca GERCEK ve YETKILI bir dongude yazilir:
              - varsayilan (zamanlanmis SYSTEM gorevi, yonetici) yolu yazar
              - kullanici yedegi / canli yoklama YAZMAZ (onlar -UserFallback dalinda cikar)
              - -Check (salt rapor modu) YAZMAZ: "hicbir sey degistirmez" sozu bozulmasin ve
                elle/panelden calistirilan bir rapor, olmayan SYSTEM gorevini "saglikli"
                gostermesin
              - yonetici OLMAYAN elle calistirma da YAZMAZ: aksi halde olmayan SYSTEM
                gorevini taklit edip kullanici yedegini bostan bekletirdi
            Test-SystemWatchdogActive bu dosyaya bakar.
        #>
        if ((-not $Check) -and (Test-Admin)) {
            try { Set-Content -LiteralPath (Join-Path $BaseDir 'system-heartbeat.json') -Value ((Get-Date).ToString('o')) -Encoding UTF8 -ErrorAction Stop } catch { }
        }
    })) {
    Write-Log 'INFO' 'baska bir tam dongu calisiyor, bu calisma atlandi'
}
exit 0
