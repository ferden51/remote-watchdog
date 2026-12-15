#Requires -Version 5.1
<#
    RemoteWatchdogPanel - RemoteWatchdog icin modern kontrol paneli (WPF, koyu tema)

    Durum, bekleyen isler, ayarlar, gunluk sekmeleri; sistem tepsisi simgesi; balloon bildirimleri.
    Mantik host/RemoteHostWatchdog.ps1 ve client/RemoteClientWatchdog.ps1 ile paylasir; onlarin
    last-run.json ve config.json dosyalarini okur, ayarlari oraya yazar.

    .\RemoteWatchdogPanel.ps1              pencereyi acar
    .\RemoteWatchdogPanel.ps1 -TrayOnly    sadece tepside calisir
    .\RemoteWatchdogPanel.ps1 -Install     oturum acilinda otomatik baslatir
    .\RemoteWatchdogPanel.ps1 -Uninstall
    .\RemoteWatchdogPanel.ps1 -SelfTest    arayuzu kurar, PNG onizleme uretir, cikar
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$SelfTest,
    [switch]$TrayOnly,
    [switch]$NoBalloon,
    [switch]$Background,
    [string]$PreviewPage = 'conn',
    [string]$PreviewPath = '',
    [switch]$ShowWindow,
    [switch]$ClickTest,
    [switch]$RepairTest,
    [switch]$Version
)

$ErrorActionPreference = 'Continue'

$LibDir = Join-Path (Split-Path -Parent (Split-Path -Parent $PSCommandPath)) 'lib'
foreach ($lib in @('Common.ps1', 'Contract.ps1', 'Settings.ps1')) {
    $libPath = Join-Path $LibDir $lib
    if (-not (Test-Path -LiteralPath $libPath)) { Write-Host ("KRITIK: kitaplik eksik: " + $libPath); exit 2 }
    . $libPath
}
$ScriptPath = $PSCommandPath
$UiDir = Split-Path -Parent $ScriptPath
$Root = Split-Path -Parent $UiDir
$SfxDir = Join-Path $UiDir 'sounds'
$HostScript = Join-Path $Root 'host\RemoteHostWatchdog.ps1'
$HostDiag = Join-Path $Root 'host\Collect-Diagnostics.ps1'
$HostDocs = Join-Path $Root 'host\Protect-OpenDocuments.ps1'
$ClientScript = Join-Path $Root 'client\RemoteClientWatchdog.ps1'
$HostData = Join-Path $env:ProgramData 'RemoteWatchdog'
$HostJson = Join-Path $HostData 'last-run.json'
$HostConfig = Join-Path $HostData 'config.json'
$HostLog = Join-Path $HostData 'host-watchdog.log'
$ClientData = Join-Path $env:LOCALAPPDATA 'RemoteClientWatchdog'
$ClientJson = Join-Path $ClientData 'last-run.json'
$ClientConfig = Join-Path $ClientData 'config.json'
$ClientLog = Join-Path $ClientData 'client-watchdog.log'
$RebootPendingFile = Join-Path $HostData 'reboot-pending.json'
$RebootCancelFile = Join-Path $HostData 'reboot-cancel.flag'
$RebootAckFile = Join-Path $HostData 'reboot-ack.json'
$VoiceDir = Join-Path $env:LOCALAPPDATA 'RemoteWatchdog\voice'
$RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$RunName = 'RemoteWatchdogTray'
$ShowRequest = Join-Path $env:TEMP 'RemoteWatchdog-show.flag'
$VersionFile = Join-Path $Root 'VERSION'

<#
    Write-Trace EN TEPEYE koyulur: asagidaki anons onbellegi blogu (dosya yuklenirken)
    hata olursa catch icinde cagirir. Fonksiyon daha asagida tanimliydi; o zamana
    kadar tanimsiz oldugu icin "Write-Trace komutu bulunamadi" hatasi veriyordu ve
    ASIL hata panel.log'a hic yazilmadan kayboluyordu. Sadece $HostData'ya bagli
    oldugu icin burada guvenle tanimlanabilir.
#>
function Write-Trace {
    param([string]$Text)
    try {
        if (-not (Test-Path -LiteralPath $HostData)) { New-Item -ItemType Directory -Force -Path $HostData | Out-Null }
        Add-Content -LiteralPath (Join-Path $HostData 'panel.log') -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' ' + $Text) -Encoding UTF8
    } catch { }
}
$script:AppVersion = '0.0.0'
if (Test-Path -LiteralPath $VersionFile) { try { $script:AppVersion = ([System.IO.File]::ReadAllText($VersionFile)).Trim() } catch { } }
if ($Version) { Write-Host ('RemoteWatchdogPanel ' + $script:AppVersion); exit 0 }

# Bayrak degerleri kayit defterinde metin olarak durur ('0' / '1'). PowerShell'de [bool]'0' TRUE
# oldugu icin dogrudan cast yapilirsa panel sessiz modda acilirdi (her yeniden baslatmada ses yok).
function Get-FlagBool {
    param($Value)
    $s = ([string]$Value).Trim().ToLowerInvariant()
    if (-not $s) { return $false }
    return ($s -eq '1' -or $s -eq 'true' -or $s -eq 'evet' -or $s -eq 'acik' -or $s -eq 'açık')
}

$script:Win = $null
$script:Icon = $null
$script:Silent = Get-FlagBool ((Get-ItemProperty -Path $RunKey -Name ($RunName + 'Silent') -ErrorAction SilentlyContinue).($RunName + 'Silent'))
$script:BalloonMode = 'off'
$script:Background = [bool]$Background
$script:LastState = ''
$script:LastColor = $null
$script:HIcon = [IntPtr]::Zero
$script:ExitRequested = $false
$script:WinClosed = $false
$script:RoleCache = $null
$script:RoleCacheUntil = [datetime]::MinValue
$script:Mutex = New-Object System.Threading.Mutex($false, 'Local\RemoteWatchdogPanel')
$script:Page = 'overview'
$script:CheckBusy = $false
$script:CheckBusySince = $null
$script:CheckProcs = @()
$script:IntervalCacheMin = 0
$script:IntervalCacheSrc = ''
$script:IntervalCacheUntil = [datetime]::MinValue
$script:ConnSummary = @{ Ok = 0; Bad = 0; Info = 0; LastRun = $null }
$script:JsonLastWrite = [datetime]::MinValue
$script:SpeechBusy = $false
$script:SpeechPlayer = $null
$script:SpeechMp3 = ''
$script:SpeechTxt = ''
$script:SpeechDeadline = [datetime]::MinValue
$script:SpeechTimer = $null
$script:DiagProc = $null
$script:EdgeOk = $null
$script:PyExe = ''
$script:PiperOk = $null
$script:PiperExe = ''
$script:PiperModel = ''
# Kontrol adlari last-run.json'dan ASCII gelir; anonda Turkce yazilirsa telaffuz duzgun olur
$script:TtsFix = @{
    'Internet erisimi'                = 'İnternet erişimi'
    'DNS cozumlemesi'                 = 'DNS çözümlemesi'
    'Google istemci hizmetleri'       = 'Google istemci hizmetleri'
    'Google Remote Desktop kaydi'     = 'Google Remote Desktop kaydı'
    'CRD canli baglantisi'            = 'CRD canlı bağlantısı'
    'CRD kaydi'                       = 'CRD kaydı'
    'Windows RDP'                     = 'Windows RDP'
    'Saat senkronu'                   = 'Saat senkronu'
    'Uyku modu'                       = 'Uyku modu'
    'Ag onarimi'                      = 'Ağ onarımı'
    'Uzak masaustu'                   = 'Uzak masaüstü'
    'Tunel'                           = 'Tünel'
    'Belge kaydetme'                  = 'Belge kaydetme'
    'Sistem yeniden baslatildi'       = 'Sistem yeniden başlatıldı'
}
function Show-PanelWindow {
    <#
        Ana pencereyi guvenli sekilde one getirir. WPF'te pencere bir kez Close()
        cagrildiktan sonra Show() her zaman "Pencere kapatildi" hatasi verir; o
        durumda panel zombie olur (tepside kalir, pencere hic acilmaz). Bu yuzden
        once $script:WinClosed bayragina bakilir.

        NOT: IsLoaded burada kullanilmaz - arka planda baslayan panelde pencere
        hic gosterilmedigi icin IsLoaded her zaman false kalir ve gosterim
        istekleri reddedilir (teyide var).
    #>
    $w = $script:Win
    if (-not $w) { return $false }
    # Cikan panel artik gosterilemez ("Pencere kapatildi..." hatasi verip YAKALANAMAYAN
    # HATA olarak log'a duserdi). Cikar istegi gelmis demektir; bayragi birakmadan cik.
    # NOT: $script:Win.IsLoaded kapanma sonrasi de True kaliyor, guvenilir degil;
    # asil bayrak add_Closed icinde $script:WinClosed olarak tutuluyor.
    if ($script:ExitRequested -or $script:WinClosed) {
        Write-Trace 'goster istegi geldi ama panel kapali; acik kalmayan ornek kapatiliyor'
        try { $w.Dispatcher.InvokeShutdown() } catch { try { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown() } catch { } }
        return $false
    }
    try {
        $w.Show()
        $w.WindowState = 'Normal'
        $w.Activate()
        return $true
    } catch {
        Write-Trace ('pencere gosterilemedi: ' + $_.Exception.Message)
        return $false
    }
}

$script:SpeechProc = $null
$script:SpeechText = ''
$script:SpeechEngine = ''
$script:SpeechQueue = New-Object System.Collections.ArrayList
$script:VoiceLast = $null
$script:LastSpokenKey = ''
$script:LastSpokenAt = $null
$script:VoiceNoTr = $false
# --- Uzay filmi tarzi hazir ses efektleri (ui\sounds\*.wav); on yuklenir, aninda calar ---
$script:SfxNames = @('online', 'ok', 'warn', 'alert', 'repair', 'recover', 'reboot', 'scan')
$script:SfxPlayers = @{}
$script:SfxMissing = @{}
# MediaPlayer.Open asenkron: ilk calma istegi dosya hazir olmadan gelebilir. Bu iki tablo,
# her oynatici icin son calma sirasini ve bekleyen "hazir olunca cal" denemesini tutar.
$script:SfxPlaySeq = @{}
$script:SfxRetry = @{}
# Ayarlar panelden de degisebiliyor; calisma anindaki secim (tepsi anahtari) ustun tutulur,
# boylece "kapattim ama ses geliyor" durumu olusmaz.
$script:SfxOn = $true
$script:VoiceOn = $true
# Onceden uretilmis KADIN sesli anons onbellegi (internetsiz calisir).
# edge-tts bulutta oldugu icin internet giderken anons susuyordu; sabit cumleler
# tools\Build-VoiceCache.ps1 ile mp3'e cevrilir, panel onleri dogrudan oynatir.
# tools\VoiceLines.ps1 tek kaynak (yeni cumle eklenince onbellek yeniden uretilmeli).
$script:VoiceCacheDir = Join-Path $VoiceDir 'cache'
$script:VoiceCache = $null
try {
    $vl = Join-Path $Root 'tools\VoiceLines.ps1'
    if (Test-Path -LiteralPath $vl) {
        . $vl
        $script:VoiceCache = $script:VwVoiceLines
    } else { Write-Trace 'tools\VoiceLines.ps1 yok; onbellekli anons kullanilamaz' }
} catch { Write-Trace ('anons cumle listesi yuklenemedi: ' + $_.Exception.Message) }
# --- Canli ag onarim izleme (basliktaki "Agi / interneti onar" dugmesi) ---
$script:RepairRunning = $false
$script:RepairSawDone = $false
# Host gercekten basladi mi? Zaman asiminda "baslamadi" demek icin pencereye
# yazilan panel satirlari DEGIL, host gunlugunden gelen ilk onarim satiri esas alinir.
$script:RepairHostSeen = $false
$script:RepairShown = @{}
$script:RepairStart = $null
$script:RepairLiveText = ''
$script:RepairStatusText = ''
$script:RepairTaskUsed = ''
$script:RepairWin = $null
$script:RepairCancelButton = $null
$script:RepairTimer = $null
# Geri sayacli restart modali (reboot-pending.json -> saniye sayaci + iptal butonu)
$script:RebootWin = $null
$script:RebootTimer = $null
$script:RebootCountBox = $null
$script:RebootHintBox = $null
$script:RebootCancelBtn = $null
$script:RebootSoonBtn = $null
$script:RebootDeadline = $null
$script:RebootSeenAt = $null
# Son restart anonsunun zamani: host pending-voice + modal + gecis anonsu ayni olayi
# UC kanaldan duyurup efekti iki kez caliyordu. Bu damga ayni olayin tekrarini engeller.
$script:RebootAnnouncedAt = $null
# Iptal istegi (butona basildi) ve basildigi an: UI thread'i BLOKLAMADAN, sonucu
# 1 sn'lik RebootTimer tick'i isler (ack / bekleyen dosyanin silinmesi / zaman asimi).
$script:RebootCancelRequested = $false
$script:RebootCancelAt = $null
# Zaman asimi UI'i bir kez gosterilsin diye; istek CANLI kalir (asagiya bak).
$script:RebootCancelTimeoutFired = $false
$script:RepairLiveBox = $null
$script:RepairStatusBox = $null
$script:RepairElapsedBox = $null
$script:RepairRequestPath = ''
$script:RepairWatch = $false
$script:RepairTickCount = 0

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:MutexAcquired = $false
$script:OtherInstance = $null
$script:WinClosed = $false
# Kurulum/kaldirma her zaman calismali: panel zaten acikken de -Install/-Uninstall islesin
# (aksi halde mutex'te cikip hicbir sey yapmiyordu - kisayol olusmuyordu).
if ($Install -or $Uninstall) {
    & (Join-Path $PSScriptRoot 'Panel-Setup.ps1') -Action $(if ($Uninstall) { 'Uninstall' } else { 'Install' })
    exit 0
}
try {
    $script:MutexAcquired = $script:Mutex.WaitOne(0)
} catch { $script:MutexAcquired = $true }
if (-not $script:MutexAcquired -and -not $SelfTest) {
    $script:OtherInstance = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine -match ('-File\s+"?[^"]*' + [regex]::Escape([string]$ScriptPath)) -and $_.ProcessId -ne $PID })
    # Kullanici kisa yola (masaustu/Baslat menusu) bastiginda ORnek -Background DEGILDIR
    # (Start-Panel.vbs "show" argumani) ve calisan ornekten "penceremi goster" ister.
    # Arka plan tetikleyicisi (RemoteHostPanel gorevi, her 5 dk) -Background ile gelir ve
    # BAYRAK YAZMAZ: yoksa her 5 dakikada pencere kendiliginden one atardi.
    if (-not $Background -and -not $SelfTest) {
        try { Set-Content -LiteralPath $ShowRequest -Value (Get-Date).ToString('o') -Encoding UTF8 -ErrorAction SilentlyContinue } catch { }
        foreach ($o in $script:OtherInstance) {
            try {
                $pr = Get-Process -Id $o.ProcessId -ErrorAction SilentlyContinue
                if (-not $pr) { continue }
                $pr.Refresh()
                if ($pr.MainWindowHandle -ne 0) {
                    if (-not ('PanelWinFocus' -as [type])) {
                        Add-Type -Name PanelWinFocus -Namespace Native -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h); [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int n);'
                    }
                    [void][Native.PanelWinFocus]::ShowWindow($pr.MainWindowHandle, 9)
                    [void][Native.PanelWinFocus]::SetForegroundWindow($pr.MainWindowHandle)
                }
            } catch { }
        }
    }
    exit 0
}

$script:C = @{
    Bg = '#0F1114'
    Side = '#14161A'
    Card = '#1A1D22'
    Card2 = '#21252B'
    Line = '#2A2F36'
    Text = '#E8EAED'
    Muted = '#98A0AA'
    Accent = '#4C8DFF'
    Ok = '#3FB950'
    Warn = '#E3B341'
    Bad = '#F85149'
    Info = '#58A6FF'
}

function Bx { param([string]$Hex) if ($script:C.ContainsKey($Hex)) { $Hex = $script:C[$Hex] } return [System.Windows.Media.BrushConverter]::new().ConvertFromString($Hex) }
function El { param($Window, [string]$Name) return $Window.FindName($Name) }

# --- Otomatik denetim sayaci yardimcilari (kalan sure, sn) ---
function Format-ShortSpan {
    param([double]$Seconds)
    if ($Seconds -lt 0) { $Seconds = 0 }
    $s = [int][math]::Ceiling($Seconds)
    if ($s -ge 3600) { return ([string][int][math]::Floor($s / 3600) + ' sa ' + [string][int](($s % 3600) / 60) + ' dk') }
    if ($s -ge 60) { return (([int][math]::Floor($s / 60)).ToString('00') + ':' + ($s % 60).ToString('00')) }
    return ([string]$s + ' sn')
}

function Resolve-CheckInterval {
    param([switch]$Force)
    if (-not $Force -and $script:IntervalCacheMin -ge 1 -and $script:IntervalCacheUntil -gt (Get-Date)) { return $script:IntervalCacheMin }
    $min = 0
    $src = ''
    $hj = Get-Json $HostJson
    if ($hj -and $hj.config -and $hj.config.intervalMinutes) { $min = [double]$hj.config.intervalMinutes; $src = 'zamanlanmis gorev' }
    if ($min -lt 1) {
        $cfg = Get-HostConfig
        if ([double]$cfg.IntervalMinutes -ge 1) { $min = [double]$cfg.IntervalMinutes; $src = 'panel ayari (config.json)' }
    }
    if ($min -lt 1) {
        $ccfg = Get-Json $ClientConfig
        if ($ccfg -and $ccfg.IntervalMinutes) { $min = [double]$ccfg.IntervalMinutes; $src = 'istemci gorevi' }
    }
    if ($min -lt 1) { $min = 5; $src = 'varsayilan 5 dk' }
    $script:IntervalCacheMin = $min
    $script:IntervalCacheSrc = $src
    $script:IntervalCacheUntil = (Get-Date).AddSeconds(90)
    return $min
}

function Get-NextCheck {
    $st = Get-StatusInfo
    $mins = Resolve-CheckInterval
    $last = $null
    $src = ''
    foreach ($pair in @(@{ J = $st.Host; N = 'host' }, @{ J = $st.Client; N = 'istemci' })) {
        if ($last -or -not $pair.J -or -not $pair.J.generated) { continue }
        try {
            $last = [datetime]::Parse([string]$pair.J.generated, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
            $src = [string]$pair.N
        } catch { }
    }
    if (-not $last -and (Test-Path -LiteralPath $HostJson)) {
        try { $last = (Get-Item -LiteralPath $HostJson).LastWriteTime; $src = 'host (dosya)' } catch { }
    }
    if (-not $last) {
        return [pscustomobject]@{
            Known = $false; Last = $null; Next = $null; Source = ''; IntervalMinutes = $mins; IntervalSource = $script:IntervalCacheSrc
            RemainingSeconds = 0; OverdueSeconds = 0; AgeSeconds = 0
        }
    }
    $now = Get-Date
    $next = $last.AddMinutes($mins)
    return [pscustomobject]@{
        Known = $true; Last = $last; Next = $next; Source = $src; IntervalMinutes = $mins; IntervalSource = $script:IntervalCacheSrc
        RemainingSeconds = [double]($next - $now).TotalSeconds
        OverdueSeconds = [double]($now - $next).TotalSeconds
        AgeSeconds = [double]($now - $last).TotalSeconds
    }
}

function Get-RoleInfo {
    try {
        if ((Get-Date) -lt $script:RoleCacheUntil) { return $script:RoleCache }
        $hj = Get-Json $HostJson
        $cj = Get-Json $ClientJson
        $clientData = [ordered]@{}
        if ($ClientConfig -and (Test-Path -LiteralPath $ClientConfig)) { $clientData = Read-ConfigFile $ClientConfig }
        $hostInstalled = $false
        if ($hj -and $hj.generated) {
            try { $hostInstalled = (((Get-Date) - [datetime]::Parse([string]$hj.generated, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).TotalMinutes -lt 30) } catch { }
        }
        if (-not $hostInstalled -and $hj -and $null -ne $hj.taskInstalled) { $hostInstalled = [bool]$hj.taskInstalled }
        if (-not $hostInstalled) { $hostInstalled = [bool](Get-ScheduledTask -TaskName 'RemoteHostWatchdog' -ErrorAction SilentlyContinue) }
        $clientTask = Get-ScheduledTask -TaskName 'RemoteClientWatchdog' -ErrorAction SilentlyContinue
        $clientFresh = $false
        if ($cj -and $cj.generated) {
            try { $clientFresh = (((Get-Date) - [datetime]::Parse([string]$cj.generated, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).TotalMinutes -lt 30) } catch { }
        }
        $clientInstalled = ([bool]$clientTask) -or $clientFresh -or $clientData.Contains('Targets')
        $targets = @()
        if ($clientData.Contains('Targets')) { $targets = @($clientData['Targets']) }
        $remoteName = 'uzak makine'
        if ($clientData.Contains('RemoteName') -and $clientData['RemoteName']) { $remoteName = [string]$clientData['RemoteName'] }
        $role = 'none'
        if ($hostInstalled -and $clientInstalled) { $role = 'both' }
        elseif ($hostInstalled) { $role = 'host' }
        elseif ($clientInstalled) { $role = 'client' }
        else { $role = 'manual' }
        $text = switch ($role) { 'host' { 'UZAK HOST' } 'client' { 'ISTEMCI' } 'both' { 'HOST + ISTEMCI' } default { 'KURULU DEGIL' } }
        $tip = switch ($role) {
            'host' { 'Bu makine uzaktan erisilen host. CRD, RDP ve ag burada izleniyor; zorla kapatma bu makinede uygulanir.' }
            'client' { 'Bu makine uzak makineye baglanan istemci. Hedef: ' + $remoteName + ' | ' + (@($targets) -join ', ') + ' | Restart bu makineye uygulanmaz, uzak makine kendi politikasina gore karar verir.' }
            'both' { 'Bu makine hem host hem istemci olarak calisiyor.' }
            default { 'Ne host ne istemci gorevi kurulu. Install-Host.ps1 veya Install-Client.ps1 calistirin.' }
        }
        $script:RoleCache = [pscustomobject]@{ Role = $role; RoleText = $text; Tip = $tip; HostTask = $hostInstalled; ClientTask = $clientInstalled; Targets = $targets; RemoteName = $remoteName }
        $script:RoleCacheUntil = (Get-Date).AddMinutes(5)
        return $script:RoleCache
    } catch {
        return [pscustomobject]@{ Role = 'none'; RoleText = 'KURULU DEGIL'; Tip = 'Rol bilgisi alinamadi.'; HostTask = $false; ClientTask = $false; Targets = @(); RemoteName = 'uzak makine' }
    }
}

function Get-Json {
    <#  last-run.json sozlesme katmanindan (geriye donuk uyumlu), diger JSON dosyalari dogrudan. #>
    param([string]$Path)
    if (-not $Path) { return $null }
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    if ([System.IO.Path]::GetFileName($Path) -eq 'last-run.json') { return (Read-Status -Path $Path) }
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-ReportFiles {
    <#  diag klasorundeki gecmis rapor dosyalari. Sadece TAM adli dosyalar
        alinir; "daily-2026-10-17.md.pre-1.3.16" gibi yedekler listeye girmez.
        En yeni dosya basta olacak sekilde ada gore ters siralanir (tarih
        formatli adlar sozluk sirasinda da dogru siralanir). #>
    param([ValidateSet('daily', 'monthly')][string]$Kind)
    $dir = Join-Path $HostData 'diag'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $pattern = $(if ($Kind -eq 'daily') { '^daily-\d{4}-\d{2}-\d{2}\.md$' } else { '^monthly-\d{4}-\d{2}\.md$' })
    return @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match $pattern } |
        Sort-Object Name -Descending)
}

function Get-ReportLabel {
    <#  Acilir listede dosya adi yerine okunur tarih gosterir. #>
    param([System.IO.FileInfo]$File, [ValidateSet('daily', 'monthly')][string]$Kind)
    $name = [string]$File.Name
    if ($Kind -eq 'daily' -and $name -match '^daily-(\d{4})-(\d{2})-(\d{2})\.md$') {
        return ($Matches[3] + '.' + $Matches[2] + '.' + $Matches[1])
    }
    if ($Kind -eq 'monthly' -and $name -match '^monthly-(\d{4})-(\d{2})\.md$') {
        $months = @('Ocak', 'Şubat', 'Mart', 'Nisan', 'Mayıs', 'Haziran', 'Temmuz', 'Ağustos', 'Eylül', 'Ekim', 'Kasım', 'Aralık')
        $mi = [int]$Matches[2] - 1
        if ($mi -ge 0 -and $mi -lt $months.Count) { return ($months[$mi] + ' ' + $Matches[1]) }
        return ($Matches[2] + '.' + $Matches[1])
    }
    return $name
}

function Get-ComboReportPath {
    <#  WPF'te SelectedValue bazi durumlarda nesne dondurebilir; once secili
        ogenin Path alanini, sonra SelectedValue'yu dener. #>
    param($Combo)
    if (-not $Combo) { return '' }
    try {
        $item = $Combo.SelectedItem
        if ($item -and $item.PSObject.Properties['Path']) { return [string]$item.Path }
    } catch { }
    try { return [string]$Combo.SelectedValue } catch { return '' }
}

function Sync-ReportCombo {
    <#  Gecmis rapor listesini acilir kutuya doldurur. Liste degismediyse
        dokunmaz; boylece 20 saniyelik yenileme kullanicinin sectigi eski
        raporu sifirlamaz. Yeni dosya geldiginde secim korunur. #>
    param($Combo, [object[]]$Files, [ValidateSet('daily', 'monthly')][string]$Kind)
    if (-not $Combo) { return }
    $paths = @($Files | ForEach-Object { [string]$_.FullName })
    $sig = $paths -join '|'
    if ([string]$Combo.Tag -eq $sig) { return }
    $selected = Get-ComboReportPath $Combo
    $items = @($Files | ForEach-Object { [pscustomobject]@{ Label = (Get-ReportLabel $_ $Kind); Path = [string]$_.FullName } })
    try { $Combo.ItemsSource = $null } catch { }
    try { $Combo.DisplayMemberPath = 'Label'; $Combo.SelectedValuePath = 'Path' } catch { }
    $Combo.ItemsSource = $items
    $Combo.Tag = $sig
    if ($selected) {
        foreach ($it in $items) {
            if ([string]$it.Path -eq $selected) { $Combo.SelectedValue = $selected; return }
        }
    }
    if ($items.Count -gt 0) { $Combo.SelectedIndex = 0 }
}

function Get-SelectedReportPath {
    <#  Once acilir listedeki secimi, yoksa dugmenin Tag'indeki son raporu
        dondurur. Boylece eski surumlerde oldugu gibi son rapor da acilabilir. #>
    param($Combo, [string]$Fallback)
    $p = Get-ComboReportPath $Combo
    if ($p -and (Test-Path -LiteralPath $p)) { return $p }
    if ($Fallback -and (Test-Path -LiteralPath $Fallback)) { return $Fallback }
    return ''
}

function Get-ReportJson {
    <#  Raporun yanindaki .json kardesini okur (eski raporlarda olmayabilir). #>
    param([string]$ReportPath)
    if (-not $ReportPath) { return $null }
    return (Get-Json ([System.IO.Path]::ChangeExtension($ReportPath, '.json')))
}

function Format-ReportMoment {
    <#  JSON'daki ISO zaman damgasini yerel "dd.MM HH:mm" metnine cevirir. #>
    param($Value)
    if (-not $Value) { return '' }
    try {
        return ([datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime().ToString('dd.MM HH:mm'))
    } catch { return [string]$Value }
}

function Get-ReportDateText {
    <#  JSON yoksa dosya adindan okunur tarih (yedek gosterim). #>
    param([string]$ReportPath)
    $name = [System.IO.Path]::GetFileNameWithoutExtension([string]$ReportPath)
    if ($name -match '^daily-(\d{4})-(\d{2})-(\d{2})$') { return ($Matches[3] + '.' + $Matches[2] + '.' + $Matches[1]) }
    if ($name -match '^monthly-(\d{4})-(\d{2})$') { return ($Matches[2] + '.' + $Matches[1]) }
    return $name
}

function Get-HostConfig {
    $cfg = [ordered]@{
        IntervalMinutes = 5;         RestartPolicy = 'blackout'; BlackoutEnabled = $true; BlackoutStart = 18; BlackoutEnd = 8
        MaxRestartsPerDay = 3; RebootCooldownMinutes = 2; HealthyMinutesToReset = 30
        BlackoutFullDays = @('Cmt', 'Paz'); BlackoutNights = @('Pzt', 'Sal', 'Car', 'Per', 'Cum', 'Cmt', 'Paz')
        HolidayMode = 'full'; Holidays = @(); HolidaysFile = ''
        RebootAfterFailedCycles = 1; RebootDelaySeconds = 30; MinUptimeMinutes = 3; MinOutageMinutes = 0; RebootSkipIfUnregistered = $true
        ForceRestartAlways = $false; ForceRestartUntil = ''
        FixNetwork = $true; NetMaxRepairRung = 4; FixRdp = $true; FixCrd = $true; FixClock = $true
        CrdNoConnRestartCycles = 3; CrdRestartAfterHours = 0; CrdSignalPorts = @(443, 5222, 5223, 19302, 19303, 8443, 4433)
        ServiceAutoStart = $true; ServiceCrashRecovery = $true
        TunnelRepair = $false; TunnelName = 'uzak-pc'
        ServerMode = $true; DisableFastStartup = $true; DisableHibernation = $true; OfficeSaveBeforeReboot = $true
        OfficeSaveTimeoutSeconds = 60; OfficeAbortRebootIfStillOpen = $true; OfficeAbortRebootIfUnsaved = $true
        TelegramToken = ''; TelegramChatId = ''; HeartbeatUrl = ''; AlertRepeatHours = 12; NotifyRepeatHours = 4
        SesliBildirim = $true; SesliBildirimEdge = $true; EkranMesaji = $true; LogGunDays = 30; LogDosyaMB = 2
        DiskUyariMB = 500; PanelRepair = $true; PanelScriptName = 'RemoteWatchdogPanel.ps1'
        SesEfektleri = $true; SesEfektleriVolume = 80
    }
    if (Test-Path -LiteralPath $HostConfig) {
        try {
            $s = Get-Content -LiteralPath $HostConfig -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($k in @($cfg.Keys)) { if ($s.PSObject.Properties.Name -contains $k) { $cfg[$k] = $s.$k } }
        } catch { }
    }
    # Gizli alanlari COZ (DPAPI, bkz. lib\Common.ps1): ekranda duz metin gorunur,
    # dosyada "dpapi:..." olarak durur. Duz metin kayitli eski config degismez.
    $null = Unprotect-RwSecretInObject -Obj $cfg
    return $cfg
}

function Save-HostConfig {
    param($Values)
    if (-not (Test-Path -LiteralPath $HostData)) { New-Item -ItemType Directory -Force -Path $HostData | Out-Null }
    $obj = [ordered]@{}
    if (Test-Path -LiteralPath $HostConfig) {
        try {
            $raw = Get-Content -LiteralPath $HostConfig -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $raw.PSObject.Properties) { $obj[$p.Name] = $p.Value }
        } catch { }
    }
    foreach ($k in $Values.Keys) { $obj[$k] = $Values[$k] }
    # GIZLI: yazmadan once sifrele. Aksi halde panel bir sonraki "Kaydet"te token'i
    # duz metin geri yazardi ve koruma sessizce kaybolurdu.
    $null = Protect-RwSecretInObject -Obj $obj
    $obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $HostConfig -Encoding UTF8
}

function Invoke-Script {
    param([string]$Path, [Alias('Args')][string[]]$ScriptArgs = @(), [switch]$Wait, [switch]$WindowStyle)
    if (-not (Test-Path -LiteralPath $Path)) { [System.Windows.MessageBox]::Show('Dosya bulunamadi: ' + $Path) | Out-Null; return }
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $Path + '"')) + $ScriptArgs
    if ($Wait) { return (Start-Process -FilePath 'powershell.exe' -ArgumentList $a -Wait -PassThru -WindowStyle Hidden).ExitCode }
    if ($WindowStyle) {
        $a = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $Path + '"')) + $ScriptArgs
        Start-Process -FilePath 'powershell.exe' -ArgumentList $a -WindowStyle Normal | Out-Null
    } else {
        Start-Process -FilePath 'powershell.exe' -ArgumentList $a -WindowStyle Hidden | Out-Null
    }
}

function Get-StatusInfo {
    $hj = Get-Json $HostJson
    $cj = Get-Json $ClientJson
    $crit = 0
    if ($hj) { $crit = @($hj.checks | Where-Object { -not $_.ok }).Count }
    $cjCrit = 0
    if ($cj) { $cjCrit = @($cj.checks | Where-Object { -not $_.ok }).Count }
    $total = $crit + $cjCrit
    $age = $null
    if ($hj -and $hj.generated) {
        try { $age = (Get-Date) - [datetime]::Parse([string]$hj.generated, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind) } catch { }
    }
    return [pscustomobject]@{ Host = $hj; Client = $cj; Bad = $total; Age = $age }
}

function Get-Actions {
    $st = Get-StatusInfo
    $hj = $st.Host
    $cfg = Get-HostConfig
    $a = New-Object System.Collections.ArrayList
    if (-not $hj) {
        [void]$a.Add([pscustomobject]@{ Level = 'warn'; Title = 'Uzak makine verisi yok'; Detail = 'Watchdog kurulu degil veya hic calismadi.'; Key = 'host'; Action = 'Kur' })
        return $a
    }
    # Ikinci okuma: ilk null kontrolunden sonra dosya yeniden yaziliyor veya bozulmus
    # olabilir. Write-Status artik atomik yaziyor, ama guvenli tarafta kalalim:
    # null'a dusulurse ASLA "Bekleyen is yok" (yesil) kartina inmek yok. Daha once
    # buradaki atama null dondugu tum kartlari (checks, docs-block, netResetPendingReboot,
    # consecutiveFailures) sessizce yutuyor ve kullaniciya SAHTE "Her sey yolunda"
    # gosteriyordu - bir watchdog icin en tehlikeli hata sinifi.
    $hj2 = Get-Json $HostJson
    if (-not $hj2) {
        [void]$a.Add([pscustomobject]@{ Level = 'warn'; Title = 'Uzak makine verisi okunamadi'; Detail = 'last-run.json su anda yaziliyor veya okunamadi. Bir sonraki kontrolde netlesir; bu bir arıza bildirimi degildir.'; Key = ''; Action = '' })
        return $a
    }
    $hj = $hj2
    $st = Get-WatchdogTaskState
    if ($st.Installed -and $st.Disabled) {
        # TEK ve NET kart. Once iki kart birden cikiyordu ("Zamanlanmis gorev kurulu"
        # basligi + ayri "DEVRE DISI" karti); ilki yanilticiydi.
        [void]$a.Add([pscustomobject]@{ Level = 'bad'; Title = 'Zamanlanmis gorev DEVRE DISI birakildi'; Detail = 'Gorev kurulu ama kapatilmis: kontrol, alarm ve otomatik onarim CALISMIYOR. Ayarlar sayfasindaki "Gorevi yeniden ac" dugmesiyle ya da "Watchdog kur" ile geri acin.'; Key = 'host'; Action = 'Yeniden kur' })
    } elseif ($st.Installed) {
        # Kartin rengi artik gorevin GERCEK durumundan geliyor. Once sabit 'ok' idi:
        # takilmis gorev de "kurulu" yesil kartini gosteriyordu.
        $lvl = ([string]$st.Color).ToLowerInvariant()
        if ($st.Visible) {
            [void]$a.Add([pscustomobject]@{ Level = $lvl; Title = 'Zamanlanmış görev kurulu'; Detail = $st.Text + '.'; Key = ''; Action = '' })
        } else {
            [void]$a.Add([pscustomobject]@{ Level = $lvl; Title = 'Zamanlanmış görev çalışıyor'; Detail = $st.Text + '. Sistem kendi kendine yeniden başlatmıyor; veriler taze olduğu için görev düzenli çalışıyor.'; Key = ''; Action = '' })
        }
    } else {
        [void]$a.Add([pscustomobject]@{ Level = 'bad'; Title = 'Watchdog kurulu değil'; Detail = 'RemoteHostWatchdog görevi yok. Bu görev olmadan kontrol, onarım, alarm ve restart politikası çalışmaz. Kurulum: install\Install-Host.ps1 (yönetici) ya da aşağıdaki Kur işlemi.'; Key = 'host'; Action = 'Kur' })
    }
    # Esik en az 10 dk: IntervalMinutes okunamazsa 0'a dustugu icin kart her zaman
    # gorunuyordu. $st.Age, Get-StatusTaskState cikisinda YENI eklendi; daha once
    # $st bu satira geldiginde Get-WatchdogTaskState sonucuydu ve Age alani hic yoktu,
    # yani bu kart hicbir zaman cikmiyordu (oluk kod).
    $donmeEsik = [math]::Max(10, [double]$cfg.IntervalMinutes * 3)
    if ($st.Age -and $st.Age.TotalMinutes -gt $donmeEsik) {
        [void]$a.Add([pscustomobject]@{ Level = 'warn'; Title = ('Watchdog donmuyor (' + [math]::Round($st.Age.TotalMinutes) + ' dk once)'); Detail = 'Gorev durmus olabilir veya makine uyuyor.'; Key = 'run'; Action = 'Şimdi denetle' })
    }
    foreach ($c in @($hj.checks)) {
        if ($c.ok -or $c.skipped) { continue }
        $key = 'run'
        $act = 'Logları aç'
        if ($c.name -eq 'CRD servisi' -and [string]$c.detail -match 'host_id=YOK') { $key = 'crd'; $act = 'CRD sayfası'; $lvl = 'bad' } else { $lvl = 'warn' }
        if ($c.name -match 'Ag katmani') { $key = 'repair'; $act = 'Ağı onar' }
        [void]$a.Add([pscustomobject]@{ Level = $lvl; Title = $c.name; Detail = [string]$c.detail; Key = $key; Action = $act })
    }
    $docsState = Join-Path $env:windir 'Temp\RemoteWatchdog-docs.json'
    <#
        CRD KAYIT HATIRLATMASI. Kurulumun en kritik MANUEL adimi budur ve watchdog
        yapamaz; ancak panelde yalnizca "host_id=YOK" kontrolu kirmizi gosteriyordu,
        kullanici yesil mesajlar arasinda kaybediyordu. Artik "Bekleyen isler" listesinde
        acik bir kart olarak durur ve tıklanınca kayıt sayfasını açar.
    #>
    $crdC = @($hj.checks | Where-Object { $_.name -eq 'CRD servisi' }) | Select-Object -First 1
    if ($crdC) {
        $hid = ''
        try { if ($crdC.metrics -and ($crdC.metrics.PSObject.Properties.Name -contains 'hostId')) { $hid = [string]$crdC.metrics.hostId } } catch { }
        if ($hid -ne 'var') {
            [void]$a.Add([pscustomobject]@{
                Level  = 'warn'
                Title  = 'Google Remote Desktop KAYITLI DEĞİL'
                Detail = 'Bu adım yalnızca siz yapabilirsiniz: remotedesktop.google.com/headless → "Set up remote access" → PIN alın, sonra kendi cihazınızda Machines → + ile ekleyin. Kayıt olmadan uzak erişim çalışmaz.'
                Key    = 'crd'
                Action = 'Kayıt sayfasını aç'
            })
        }
    }
    <#
        BELGE KORUMA ÇIKMAZI. Host reboot'u belge kaydedilemeden iptal edince
        docs-block.json yazar. Bu dosya varsa restart KALICI olarak engellidir
        (belge koruma ayari acik oldugu icin) ve kullanici uzaktan mudahale edemezse
        makine erisilemez kalabilir. Kart EN USTTE ve kirmizi: iki yol sunulur
        (Kaydet ve kapat / Yine de kapat).
    #>
    $docsBlock = Join-Path $HostData 'docs-block.json'
    if (Test-Path -LiteralPath $docsBlock) {
        try {
            $db = Get-Content -LiteralPath $docsBlock -Raw -Encoding UTF8 | ConvertFrom-Json
            $det = [string]$db.reason
            if (@($db.names).Count -gt 0) { $det = (@($db.names) -join ', ') }
            elseif (-not $det) { $det = 'Word/Excel kaydedilemedi' }
            [void]$a.Add([pscustomobject]@{
                Level  = 'bad'
                Title  = 'BELGE KORUYUCU YENİDEN BAŞLATMAYI ENGELLİYOR'
                Detail = ($det + ' — kaydedip kapatın ya da bilinçli olarak veriden vazgeçin')
                Key    = 'docs'
                Action = 'Kaydet ve kapat'
            })
            [void]$a.Add([pscustomobject]@{
                Level  = 'warn'
                Title  = 'Yine de yeniden başlat (kaydedilmemiş veri kaybolabilir)'
                Detail = 'Belge koruma ayarını atlayarak kapatır. Yalnızca veriyi kaybetmeyi göze alıyorsanız.'
                Key    = 'docsforce'
                Action = 'Yine de kapat'
            })
        } catch { }
    }
    if (Test-Path -LiteralPath $docsState) {
        try {
            $ds = Get-Content -LiteralPath $docsState -Raw -Encoding UTF8 | ConvertFrom-Json
            if ([int]$ds.unsaved -gt 0) { [void]$a.Add([pscustomobject]@{ Level = 'warn'; Title = ($ds.unsaved + ' kaydedilmemiş belge'); Detail = (@($ds.names) -join ', '); Key = 'docs'; Action = 'Kaydet ve kapat' }) }
        } catch { }
    }
    if ($hj.state -and [int]$hj.state.netResetPendingReboot -eq 1 -and -not (Test-Path -LiteralPath $RebootPendingFile)) { [void]$a.Add([pscustomobject]@{ Level = 'warn'; Title = 'Ağ onarım kademeleri tükendi'; Detail = 'DNS/ARP, fiziksel adaptör, ağ servisleri ve DHCP yenilemesi denendi. Otomatik reboot yalnızca kesinti eşiği ve başarısız deneme koşulları da sağlanırsa son çare olarak yapılır.'; Key = ''; Action = '' }) }
    if ($hj.state -and [int]$hj.state.consecutiveFailures -gt 0) { [void]$a.Add([pscustomobject]@{ Level = 'warn'; Title = ('Ardisik basarisiz deneme: ' + $hj.state.consecutiveFailures); Detail = 'Önce yeniden başlatmasız ağ onarımı denenir. Restart için başarısız döngü ve minimum kesinti süresi eşikleri de dolmalıdır.'; Key = 'reboot'; Action = 'Yeniden başlat' }) }
    if ($a.Count -eq 0) { [void]$a.Add([pscustomobject]@{ Level = 'ok'; Title = 'Bekleyen is yok'; Detail = 'Her sey yolunda.'; Key = ''; Action = '' }) }
    return $a
}

$Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="RemoteWatchdog" Height="720" Width="1080" MinHeight="600" MinWidth="900"
        Background="#0F1114" WindowStartupLocation="CenterScreen" FontFamily="Segoe UI" FontSize="13"
        TextOptions.TextFormattingMode="Display" UseLayoutRounding="True">
  <Window.Resources>
    <SolidColorBrush x:Key="Bgc" Color="#0F1114"/>
    <SolidColorBrush x:Key="Side" Color="#14161A"/>
    <SolidColorBrush x:Key="Card" Color="#1A1D22"/>
    <SolidColorBrush x:Key="Card2" Color="#21252B"/>
    <SolidColorBrush x:Key="Line" Color="#2A2F36"/>
    <SolidColorBrush x:Key="Tx" Color="#E8EAED"/>
    <SolidColorBrush x:Key="Mut" Color="#98A0AA"/>
    <SolidColorBrush x:Key="Acc" Color="#4C8DFF"/>
    <SolidColorBrush x:Key="Ok" Color="#3FB950"/>
    <SolidColorBrush x:Key="Warn" Color="#E3B341"/>
    <SolidColorBrush x:Key="Bad" Color="#F85149"/>

    <Style x:Key="CardStyle" TargetType="Border">
      <Setter Property="Background" Value="{StaticResource Card}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Line}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="9"/>
      <Setter Property="Padding" Value="11"/>
    </Style>

    <Style x:Key="H1" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{StaticResource Tx}"/>
      <Setter Property="FontSize" Value="17"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style x:Key="H2" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{StaticResource Tx}"/>
      <Setter Property="FontSize" Value="13.5"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style x:Key="H3" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{StaticResource Mut}"/>
      <Setter Property="FontSize" Value="11"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style x:Key="Body" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{StaticResource Tx}"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>
    <Style x:Key="Small" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{StaticResource Mut}"/>
      <Setter Property="FontSize" Value="11.5"/>
    </Style>
    <Style x:Key="Mono" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#C9D1D9"/>
      <Setter Property="FontFamily" Value="Cascadia Mono, Consolas"/>
      <Setter Property="FontSize" Value="11.5"/>
    </Style>

    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Background" Value="{StaticResource Card2}"/>
      <Setter Property="Foreground" Value="{StaticResource Tx}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Line}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="12,5"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="7" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#2B313A"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#0E1115"/>
                <Setter TargetName="bd" Property="BorderBrush" Value="#4C8DFF"/>
                <Setter TargetName="bd" Property="Opacity" Value="0.92"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="BtnAccent" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="{StaticResource Acc}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Acc}"/>
      <Setter Property="Foreground" Value="#0B1220"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style x:Key="BtnDanger" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="{StaticResource Bad}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Bad}"/>
      <Setter Property="Foreground" Value="#1A0B0B"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>

    <Style x:Key="ToggleBtn" TargetType="Button">
      <Setter Property="Foreground" Value="{StaticResource Tx}"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Padding" Value="16,6"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="1" CornerRadius="7" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Opacity" Value="0.85"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Nav" TargetType="Button">
      <Setter Property="Foreground" Value="{StaticResource Mut}"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="Transparent" CornerRadius="8" Padding="10,7">
              <ContentPresenter HorizontalAlignment="Left" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#1D2127"/>
                <Setter Property="Foreground" Value="{StaticResource Tx}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Input" TargetType="TextBox">
      <Setter Property="Background" Value="#0E1013"/>
      <Setter Property="Foreground" Value="{StaticResource Tx}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Line}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="9,6"/>
      <Setter Property="CaretBrush" Value="{StaticResource Tx}"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>
    <Style x:Key="Combo" TargetType="ComboBox">
      <Setter Property="Background" Value="#0E1013"/>
      <Setter Property="Foreground" Value="{StaticResource Tx}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Line}"/>
      <Setter Property="Padding" Value="8,5"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>

    <DataTemplate x:Key="StatusCard">
      <Border Style="{StaticResource CardStyle}" Width="228" Margin="0,0,12,12">
        <Grid>
          <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
          <Ellipse Width="10" Height="10" Margin="0,0,10,0" VerticalAlignment="Top" Fill="{Binding Brush}"/>
          <StackPanel Grid.Column="1">
            <TextBlock Text="{Binding Title}" Style="{StaticResource H2}" TextTrimming="CharacterEllipsis"/>
            <TextBlock Text="{Binding Detail}" Style="{StaticResource Small}" Margin="0,5,0,0" TextWrapping="Wrap" MaxHeight="46"/>
            <TextBlock Text="{Binding Repair}" Foreground="{StaticResource Acc}" FontSize="11" Margin="0,6,0,0" TextWrapping="Wrap" MaxHeight="34"/>
          </StackPanel>
        </Grid>
      </Border>
    </DataTemplate>

    <DataTemplate x:Key="ActionRow">
      <Border Style="{StaticResource CardStyle}" Margin="0,0,0,5" Padding="12,6" ToolTip="{Binding Sub}">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="4"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <Border Grid.Column="0" Background="{Binding Brush}" CornerRadius="2"/>
          <StackPanel Grid.Column="1" Margin="14,0,14,0" VerticalAlignment="Center">
            <TextBlock Text="{Binding Title}" Style="{StaticResource H2}"/>
            <TextBlock Text="{Binding Detail}" Style="{StaticResource Small}" Margin="0,4,0,0" TextWrapping="Wrap"/>
          </StackPanel>
          <Button Grid.Column="2" Content="{Binding Action}" VerticalAlignment="Center"
                  HorizontalAlignment="Right" Tag="{Binding Key}" MinWidth="120">
            <Button.Style>
              <Style TargetType="Button" BasedOn="{StaticResource Btn}">
                <Style.Triggers>
                  <DataTrigger Binding="{Binding Action}" Value="">
                    <Setter Property="Visibility" Value="Collapsed"/>
                  </DataTrigger>
                  <DataTrigger Binding="{Binding Action}" Value="{x:Null}">
                    <Setter Property="Visibility" Value="Collapsed"/>
                  </DataTrigger>
                </Style.Triggers>
              </Style>
            </Button.Style>
          </Button>
        </Grid>
      </Border>
    </DataTemplate>

    <DataTemplate x:Key="ConnRow">
      <Border Style="{StaticResource CardStyle}" Margin="0,0,0,5" Padding="12,6" ToolTip="{Binding Sub}">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/><ColumnDefinition Width="300"/><ColumnDefinition Width="104"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>

          <Border Grid.Column="0" Width="4" CornerRadius="2" Background="{Binding Brush}" Margin="0,1,11,1"/>

          <StackPanel Grid.Column="1" VerticalAlignment="Center" Orientation="Horizontal">
            <TextBlock Text="{Binding Name}" Style="{StaticResource H2}" TextTrimming="CharacterEllipsis"/>
            <TextBlock Text="{Binding Sub}" Style="{StaticResource Small}" Margin="8,0,0,0" TextTrimming="CharacterEllipsis" VerticalAlignment="Center"/>
          </StackPanel>

          <Border Grid.Column="2" VerticalAlignment="Center" HorizontalAlignment="Left" CornerRadius="6" Padding="9,3" Background="{Binding PillBg}">
            <TextBlock Text="{Binding StateText}" Foreground="{Binding StateFg}" FontWeight="SemiBold" FontSize="12"/>
          </Border>

          <TextBlock Grid.Column="3" Text="{Binding Measure}" Style="{StaticResource Mono}" VerticalAlignment="Center" Margin="11,0,11,0" TextTrimming="CharacterEllipsis" ToolTip="{Binding Measure}"/>

          <Button Grid.Column="4" Tag="{Binding Key}" MinWidth="104" VerticalAlignment="Center" Content="{Binding Action}">
            <Button.Style>
              <Style TargetType="Button" BasedOn="{StaticResource Btn}">
                <Style.Triggers>
                  <DataTrigger Binding="{Binding Action}" Value="">
                    <Setter Property="Visibility" Value="Collapsed"/>
                  </DataTrigger>
                </Style.Triggers>
              </Style>
            </Button.Style>
          </Button>
        </Grid>
      </Border>
    </DataTemplate>

    <DataTemplate x:Key="SettingRow">
      <Grid Margin="0,0,0,11">
        <Grid.ColumnDefinitions><ColumnDefinition Width="250"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
        <TextBlock Text="{Binding Title}" Style="{StaticResource Body}" VerticalAlignment="Center" TextWrapping="Wrap" Margin="0,0,14,0"/>
        <ContentPresenter Grid.Column="1" Content="{Binding Control}" VerticalAlignment="Center"/>
      </Grid>
    </DataTemplate>
  </Window.Resources>

  <Grid Background="{StaticResource Bgc}">
    <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>

    <!-- UST BAR -->
    <Border Grid.Row="0" Background="{StaticResource Side}" BorderBrush="{StaticResource Line}" BorderThickness="0,0,0,1" Padding="16,10">
      <Grid>
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <StackPanel Grid.Row="0" Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
          <Border Width="28" Height="28" CornerRadius="8" Background="#1D2733" Margin="0,0,10,0">
            <Ellipse x:Name="StatusDot" Width="10" Height="10" Fill="#98A0AA" HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <StackPanel VerticalAlignment="Center">
            <TextBlock Text="RemoteWatchdog" Style="{StaticResource H1}" FontSize="15"/>
            <TextBlock x:Name="TxtSubtitle" Text=" kontrol yükleniyor…" Style="{StaticResource Small}" TextTrimming="CharacterEllipsis"/>
          </StackPanel>
        </StackPanel>

        <StackPanel Grid.Row="0" Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center" HorizontalAlignment="Right" Margin="8,0,0,0">
          <Border x:Name="RoleBadge" Background="#1D2733" CornerRadius="12" Padding="10,3" Margin="0,0,8,0">
            <TextBlock x:Name="TxtRole" Text="" Foreground="{StaticResource Ok}" FontWeight="SemiBold" FontSize="11"/>
          </Border>
          <Border x:Name="Pill" Background="#1D2733" CornerRadius="12" Padding="11,3">
            <TextBlock x:Name="TxtPill" Text="..." Foreground="{StaticResource Mut}" FontWeight="SemiBold" FontSize="12"/>
          </Border>
          <Border x:Name="NextBadge" Background="#1D2733" CornerRadius="12" Padding="10,3" Margin="8,0,0,0">
            <TextBlock x:Name="TxtNext" Text="Otomatik: -" Foreground="{StaticResource Mut}" FontWeight="SemiBold" FontSize="11"/>
          </Border>
        </StackPanel>
        <WrapPanel Grid.Row="1" Grid.Column="0" Grid.ColumnSpan="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,8,0,0">
          <Button x:Name="BtnCheck" Content="Şimdi denetle" Style="{StaticResource BtnAccent}" Margin="0,0,6,0"/>
          <Button x:Name="BtnRepairNet" Content="Ağı onar" Style="{StaticResource Btn}" Margin="0,0,6,0" ToolTip="Ağı yeniden başlatmadan sırayla onarır: DNS/ARP önbelleği → varsayılan fiziksel bağdaştırıcı → ağ hizmetleri → DHCP yenileme. Sorun çözülünce durur; IP yapılandırmasını sıfırlamaz. Yeniden başlatma son çaredir."/>
          <Button x:Name="BtnReboot" Content="Bu bilgisayarı yeniden başlat" Style="{StaticResource BtnDanger}" ToolTip="Bu makineyi yeniden başlatır. Açık belgeler önce kaydedilmeye çalışılır."/>
        </WrapPanel>
      </Grid>
    </Border>

    <!-- GOVDE -->
    <Grid Grid.Row="1">
      <Grid.ColumnDefinitions><ColumnDefinition Width="180"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>

      <!-- KENAR CUBUGU -->
      <Border Grid.Column="0" Background="{StaticResource Side}" BorderBrush="{StaticResource Line}" BorderThickness="0,0,1,0" Padding="12,14">
        <Grid>
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
          <StackPanel Grid.Row="0">
            <Button x:Name="NavOverview" Content="Genel durum" Style="{StaticResource Nav}" Tag="overview" Margin="0,0,0,4"/>
            <Button x:Name="NavConn" Content="Bağlantılar" Style="{StaticResource Nav}" Tag="conn" Margin="0,0,0,4"/>
            <Button x:Name="NavActions" Content="Bekleyen işler" Style="{StaticResource Nav}" Tag="actions" Margin="0,0,0,4"/>
            <Button x:Name="NavSettings" Content="Ayarlar" Style="{StaticResource Nav}" Tag="settings" Margin="0,0,0,4"/>
            <Button x:Name="NavLog" Content="Günlük" Style="{StaticResource Nav}" Tag="log" Margin="0,0,0,4"/>
          </StackPanel>
          <StackPanel Grid.Row="2">
            <Border Style="{StaticResource CardStyle}" Padding="8,8" Margin="0,0,0,8" ToolTip="Sayaçlar son günlük rapordaki bağlantı kesintisi olaylarını ve doğrulanmış gerçek yeniden başlatmaları gösterir.">
              <StackPanel>
                <TextBlock Text="GÜNLÜK ÖZET" Foreground="{StaticResource Mut}" FontSize="10" FontWeight="SemiBold" Margin="0,0,0,6"/>
                <Grid>
                  <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                  <StackPanel Grid.Column="0" Margin="0,0,4,0">
                    <TextBlock x:Name="TxtDailyIncidentCount" Text="—" Foreground="{StaticResource Bad}" FontSize="22" FontWeight="Bold" HorizontalAlignment="Center"/>
                    <TextBlock Text="Kesinti" Style="{StaticResource Small}" FontSize="10" TextAlignment="Center" TextWrapping="Wrap"/>
                  </StackPanel>
                  <StackPanel Grid.Column="1" Margin="4,0,0,0">
                    <TextBlock x:Name="TxtDailyRebootCount" Text="—" Foreground="{StaticResource Warn}" FontSize="22" FontWeight="Bold" HorizontalAlignment="Center"/>
                    <TextBlock Text="Gerçek yeniden başlatma" Style="{StaticResource Small}" FontSize="10" TextAlignment="Center" TextWrapping="Wrap"/>
                  </StackPanel>
                </Grid>
                <TextBlock x:Name="TxtDailyStatsPeriod" Text="Rapor dönemi: —" Foreground="{StaticResource Mut}" FontSize="10" TextWrapping="Wrap" Margin="0,5,0,0" TextAlignment="Center"/>
                <TextBlock x:Name="TxtDailyStatsUpdated" Text="Güncelleme: —" Foreground="{StaticResource Mut}" FontSize="10" TextWrapping="Wrap" Margin="0,2,0,0" TextAlignment="Center"/>
              </StackPanel>
            </Border>
            <Border Style="{StaticResource CardStyle}" Padding="8,8" Margin="0,0,0,8" ToolTip="Sayaçlar bu ayın aylık istatistik raporundaki arıza ve yeniden başlatma sayılarını gösterir.">
              <StackPanel>
                <TextBlock Text="AYLIK İSTATİSTİK" Foreground="{StaticResource Mut}" FontSize="10" FontWeight="SemiBold" Margin="0,0,0,6"/>
                <Grid>
                  <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="*"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                  <StackPanel Grid.Column="0" Margin="0,0,2,0">
                    <TextBlock x:Name="TxtMonthlyIncidentCount" Text="—" Foreground="{StaticResource Bad}" FontSize="17" FontWeight="Bold" HorizontalAlignment="Center"/>
                    <TextBlock Text="Arıza" Style="{StaticResource Small}" FontSize="10" TextAlignment="Center" TextWrapping="Wrap"/>
                  </StackPanel>
                  <StackPanel Grid.Column="1" Margin="2,0,2,0">
                    <TextBlock x:Name="TxtMonthlyAutoRebootCount" Text="—" Foreground="{StaticResource Warn}" FontSize="17" FontWeight="Bold" HorizontalAlignment="Center"/>
                    <TextBlock Text="Otomatik restart" Style="{StaticResource Small}" FontSize="10" TextAlignment="Center" TextWrapping="Wrap"/>
                  </StackPanel>
                  <StackPanel Grid.Column="2" Margin="2,0,0,0">
                    <TextBlock x:Name="TxtMonthlyManualRebootCount" Text="—" Foreground="{StaticResource Warn}" FontSize="17" FontWeight="Bold" HorizontalAlignment="Center"/>
                    <TextBlock Text="Elle aç-kapa" Style="{StaticResource Small}" FontSize="10" TextAlignment="Center" TextWrapping="Wrap"/>
                  </StackPanel>
                </Grid>
                <TextBlock x:Name="TxtMonthlyStatsPeriod" Text="Bu ay: —" Foreground="{StaticResource Mut}" FontSize="10" TextWrapping="Wrap" Margin="0,5,0,0" TextAlignment="Center"/>
                <TextBlock x:Name="TxtMonthlyStatsUpdated" Text="Güncelleme: —" Foreground="{StaticResource Mut}" FontSize="10" TextWrapping="Wrap" Margin="0,2,0,0" TextAlignment="Center"/>
              </StackPanel>
            </Border>
            <Border Style="{StaticResource CardStyle}" Padding="12,10">
              <StackPanel>
                <TextBlock x:Name="TxtBlackout" Text="Zorla kapatma aralığı: —" Style="{StaticResource Small}" TextWrapping="Wrap"/>
                <TextBlock x:Name="TxtTaskState" Text="Görev: —" Style="{StaticResource Small}" Margin="0,4,0,0"/>
                <TextBlock x:Name="TxtUptime" Text="Çalışma süresi: —" Style="{StaticResource Small}" Margin="0,4,0,0"/>
              </StackPanel>
            </Border>
            <Button x:Name="BtnDiag" Content="Teşhis raporu üret" Style="{StaticResource Btn}" Margin="0,10,0,0"/>
            <Button x:Name="BtnInstall" Content="Watchdog kur" Style="{StaticResource Btn}" Margin="0,8,0,0"/>
          </StackPanel>
        </Grid>
      </Border>

      <!-- ICERIK -->
      <Grid Grid.Column="1">
        <!-- BAGLANTILAR -->
        <ScrollViewer x:Name="PageConn" VerticalScrollBarVisibility="Auto" Padding="14,6">
          <StackPanel>
            <TextBlock Text="Bağlantılar" Style="{StaticResource H1}" Margin="0,0,0,4"/>
            <TextBlock x:Name="TxtConnSub" Text="" Style="{StaticResource Small}" Margin="0,0,0,6"/>
            <ItemsControl x:Name="ConnList"/>
          </StackPanel>
        </ScrollViewer>

        <!-- GENEL -->
        <ScrollViewer x:Name="PageOverview" VerticalScrollBarVisibility="Auto" Padding="14,6">
          <StackPanel>
            <TextBlock Text="Genel durum" Style="{StaticResource H1}" Margin="0,0,0,4"/>
            <TextBlock x:Name="TxtOverviewSub" Text="" Style="{StaticResource Small}" Margin="0,0,0,16"/>
            <ItemsControl x:Name="Cards">
              <ItemsControl.ItemsPanel>
                <ItemsPanelTemplate><WrapPanel/></ItemsPanelTemplate>
              </ItemsControl.ItemsPanel>
            </ItemsControl>
            <Border x:Name="DailyReportCard" Style="{StaticResource CardStyle}" Margin="0,4,0,10">
              <StackPanel>
                <Grid Margin="0,0,0,6">
                  <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="150"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                  <TextBlock Grid.Column="0" Text="Günlük özet" Style="{StaticResource H2}" VerticalAlignment="Center"/>
                  <ComboBox x:Name="CmbDailyReport" Grid.Column="1" Margin="8,0" MinWidth="130" FontSize="11" Padding="4,2"
                            VerticalAlignment="Center" ToolTip="Geçmiş günlük raporlardan birini seçin"/>
                  <Button x:Name="BtnOpenDailyReport" Grid.Column="2" Content="Raporu aç" Style="{StaticResource Btn}" Padding="12,5"/>
                </Grid>
                <TextBlock x:Name="TxtDailySummary" Text="İlk günlük özet, her gün saat 08:00 sonrasında otomatik hazırlanır." Style="{StaticResource Small}" TextWrapping="Wrap" LineHeight="18" LineStackingStrategy="BlockLineHeight"/>
                <TextBlock x:Name="TxtDailyReportAt" Text="" Style="{StaticResource Small}" Margin="0,6,0,0" Foreground="{StaticResource Mut}"/>
              </StackPanel>
            </Border>
            <Border x:Name="MonthlyReportCard" Style="{StaticResource CardStyle}" Margin="0,4,0,10">
              <StackPanel>
                <Grid Margin="0,0,0,6">
                  <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="150"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                  <TextBlock Grid.Column="0" Text="Aylık istatistik" Style="{StaticResource H2}" VerticalAlignment="Center"/>
                  <ComboBox x:Name="CmbMonthlyReport" Grid.Column="1" Margin="8,0" MinWidth="130" FontSize="11" Padding="4,2"
                            VerticalAlignment="Center" ToolTip="Geçmiş aylık raporlardan birini seçin"/>
                  <Button x:Name="BtnOpenMonthlyReport" Grid.Column="2" Content="Raporu aç" Style="{StaticResource Btn}" Padding="12,5"/>
                </Grid>
                <TextBlock x:Name="TxtMonthlySummary" Text="İlk aylık istatistik, ayın başından itibaren otomatik hazırlanır." Style="{StaticResource Small}" TextWrapping="Wrap" LineHeight="18" LineStackingStrategy="BlockLineHeight"/>
                <TextBlock x:Name="TxtMonthlyReportAt" Text="" Style="{StaticResource Small}" Margin="0,6,0,0" Foreground="{StaticResource Mut}"/>
              </StackPanel>
            </Border>
            <Border Style="{StaticResource CardStyle}" Margin="0,4,0,0">
              <StackPanel>
                <TextBlock Text="Ortam" Style="{StaticResource H2}" Margin="0,0,0,10"/>
                <TextBlock x:Name="TxtEnv" Style="{StaticResource Mono}" TextWrapping="Wrap"/>
              </StackPanel>
            </Border>
          </StackPanel>
        </ScrollViewer>

        <!-- BEKLEYEN ISLER -->
        <ScrollViewer x:Name="PageActions" VerticalScrollBarVisibility="Auto" Padding="22,20" Visibility="Collapsed">
          <StackPanel>
            <TextBlock Text="Bekleyen işler" Style="{StaticResource H1}" Margin="0,0,0,4"/>
            <TextBlock x:Name="TxtActionsSub" Text="" Style="{StaticResource Small}" Margin="0,0,0,16"/>
            <ItemsControl x:Name="ActionList"/>
            <Border Style="{StaticResource CardStyle}" Background="#1A1512" BorderBrush="#4A3410">
              <StackPanel>
                <TextBlock Text="Zorla kapatma" Style="{StaticResource H2}" Foreground="{StaticResource Warn}" Margin="0,0,0,6"/>
                <TextBlock Style="{StaticResource Small}" TextWrapping="Wrap"
                           Text="Zorla kapatma aralığında (varsayılan 18:00–08:00 ve hafta sonu) Word, Excel ve PowerPoint zorla kapatılıp bilgisayar yeniden başlatılır. Diğer saatlerde yalnızca bilgilendirilir ve karar size kalır."/>
                <Button x:Name="BtnForceNow" Content="Daima zorla kapatmayı aç ve yeniden başlat" Style="{StaticResource BtnDanger}" HorizontalAlignment="Left" Margin="0,12,0,0" ToolTip="Kalıcı zorla kapatma ayarını açar ve bu bilgisayarı geri sayımlı yeniden başlatmaya alır."/>
              </StackPanel>
            </Border>
          </StackPanel>
        </ScrollViewer>

        <!-- AYARLAR -->
        <ScrollViewer x:Name="PageSettings" VerticalScrollBarVisibility="Auto" Padding="14,6" Visibility="Collapsed">
          <StackPanel>
              <TextBlock Text="Ayarlar" Style="{StaticResource H1}" Margin="0,0,0,4"/>
              <TextBlock Text="Kaydettiginizde config.json guncellenir; bir sonraki denetimde gecerli olur." Style="{StaticResource Small}" Margin="0,0,0,6"/>
              <Border Background="#16191E" CornerRadius="8" Padding="12,8" Margin="0,0,0,12" BorderBrush="#2A2F36" BorderThickness="1">
                <TextBlock x:Name="TxtSettingsStatus" Text="Watchdog durumu yukleniyor..." Style="{StaticResource Small}" TextWrapping="Wrap"/>
              </Border>
            <!-- AYAR ARAMA: 60+ ayar tek duz listedeydi; deneyimsiz kullanici kaydirip
                 aramak zorunda kaliyordu. Baslik/anahtar yazilirsa yalnizca eslesenler
                 gosterilir, eslesme yoksa baslik gosterilir. Bos birakilirsa hepsi. -->
            <Grid Margin="0,0,0,10">
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>
              <TextBox x:Name="TxtSettingsFilter" Grid.Column="0" Padding="8,6" FontSize="13"
                       Background="#16191E" Foreground="{StaticResource Tx}" BorderBrush="#2A2F36" BorderThickness="1"
                       ToolTip="Ayar ara (ornek: telegram, blackout, RDP, ses)"/>
              <Button x:Name="BtnSettingsFilterClear" Grid.Column="1" Content="Temizle" Style="{StaticResource Btn}"
                      Margin="8,0,0,0" Padding="12,6" ToolTip="Arama kutusunu temizle ve tum ayarlari goster"/>
            </Grid>
            <TextBlock x:Name="TxtSettingsFilterInfo" Style="{StaticResource Small}" Margin="0,0,0,6" Text=""/>
            <StackPanel x:Name="SettingsPanel"/>
            <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
              <Button x:Name="BtnSave" Content="Ayarları kaydet" Style="{StaticResource BtnAccent}" Margin="0,0,10,0"/>
              <Button x:Name="BtnReload" Content="Formu yenile" Style="{StaticResource Btn}"/>
              <TextBlock x:Name="TxtSaved" Text="" Style="{StaticResource Small}" VerticalAlignment="Center" Margin="14,0,0,0" Foreground="{StaticResource Ok}"/>
            </StackPanel>
            <TextBlock x:Name="TxtVersion" Text="" Style="{StaticResource Small}" Margin="0,14,0,0" Foreground="{StaticResource Mut}"/>
          </StackPanel>
        </ScrollViewer>

        <!-- GUNLUK -->
        <Grid x:Name="PageLog" Visibility="Collapsed" Margin="16,12">
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
          <StackPanel Grid.Row="0" Orientation="Horizontal" Margin="0,0,0,12">
            <TextBlock Text="Günlük" Style="{StaticResource H1}" Margin="0,0,16,0" VerticalAlignment="Center"/>
            <Button x:Name="BtnLogRefresh" Content="Yenile" Style="{StaticResource Btn}" Margin="0,0,8,0"/>
            <Button x:Name="BtnLogCopy" Content="Kopyala" Style="{StaticResource Btn}" Margin="0,0,8,0"/>
            <Button x:Name="BtnLogOpen" Content="Dosyayı aç" Style="{StaticResource Btn}"/>
          </StackPanel>
          <Border Grid.Row="1" Style="{StaticResource CardStyle}" Background="#0C0E11">
            <RichTextBox x:Name="TxtLog" Background="Transparent" Foreground="#C9D1D9" BorderThickness="0"
                     FontFamily="Cascadia Mono, Consolas" FontSize="11.5" IsReadOnly="True"
                     VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto">
              <RichTextBox.Document>
                <FlowDocument PageWidth="6000" />
              </RichTextBox.Document>
            </RichTextBox>
          </Border>
        </Grid>
      </Grid>
    </Grid>
  </Grid>
</Window>
'@


function Start-HelpTour {
    param([switch]$Restart)
    $topics = @(Get-HelpBalloonTopics)
    if ($topics.Count -eq 0) { return 0 }
    if (-not $Restart -and $script:HelpIndex -ge 0) { return $script:HelpIndex }
    $script:HelpTopics = $topics
    $script:HelpIndex = 0
    if ($script:HelpTimer) { try { $script:HelpTimer.Stop() } catch { } }
    $script:HelpTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:HelpTimer.Interval = [TimeSpan]::FromSeconds(9)
    $script:HelpTimer.Add_Tick({
            if ($null -eq $script:HelpTopics -or $script:HelpIndex -ge $script:HelpTopics.Count) {
                try { $script:HelpTimer.Stop() } catch { }
                $script:HelpIndex = -1
                New-ItemProperty -Path $RunKey -Name ($RunName + 'Help') -Value (Get-Date).ToString('yyyy-MM-dd') -PropertyType String -Force -ErrorAction SilentlyContinue | Out-Null
                Write-Trace 'ayarlar yardım turu tamamlandi'
                return
            }
            $t = $script:HelpTopics[$script:HelpIndex]
            $script:HelpIndex = $script:HelpIndex + 1
            Show-Balloon -Title $t.Title -Text $t.Text -Icon 'Info' -Always
        })
    $script:HelpTimer.Start()
    Write-Trace ('ayarlar yardım turu başladı: ' + $topics.Count + ' konu')
    return 0
}

function Get-RepairReport {
    <#  last-run.json icindeki son ag onarim sonucunu ozetler. #>
    $hj = Get-Json $HostJson
    if (-not $hj) { return 'Henüz onarım çalıştırılmadı.' }
    $lr = $hj.lastRepair
    if (-not $lr) { return 'Henüz onarım çalıştırılmadı.' }
    $when = ''
    try { $when = ([datetime]::Parse([string]$lr.at, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).ToString('dd.MM HH:mm') } catch { }
    $lines = New-Object System.Collections.ArrayList
    $verdict = $(if ($lr.busy) { 'ATLANDI (başka onarım sürüyordu)' } elseif ($lr.cancelled) { 'İPTAL EDİLDİ' } elseif ($lr.ok) { 'BAŞARILI' } else { 'KISMİ / BAŞARISIZ' })
    [void]$lines.Add(('Son ağ onarımı: ' + $when + ' | ' + $verdict + ' | ' + [int]$lr.elapsedSec + ' sn'))
    [void]$lines.Add(('  uygulanan kademe: ' + $(if (@($lr.rungs).Count) { (@($lr.rungs) -join ' → ') } else { 'gerekmedi (ağ sağlıklıydı)' })))
    if (@($lr.actions).Count) { [void]$lines.Add('  yapılanlar: ' + ((@($lr.actions)) -join '; ')) }
    if (@($lr.stillBad).Count) { [void]$lines.Add('  kalan sorun: ' + ((@($lr.stillBad)) -join ', ') + '  (5. kademe restart önerir)') }
    if ($hj.lastOutageReport) { [void]$lines.Add(('  kesinti raporu (detayli diagnostik): ' + [string]$hj.lastOutageReport)) }
    return ($lines -join "`n")
}

function Format-RepairLogLine {
    <#  Gunluk satirini panel gorunumune cevirir: zaman damgasi atilir, seviye etiketi korunur. #>
    param([string]$Line)
    $t = [string]$Line
    $t = ($t -replace '^\s*\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}\s+', '').Trim()
    return $t
}

function Read-RepairLiveLines {
    <#  Host gunlugundeki yeni onarim satirlarini dondurur (tekrar edenleri atar). #>
    $out = @()
    if (-not $script:RepairShown) { return $out }
    if (-not (Test-Path -LiteralPath $HostLog)) { return $out }
    foreach ($l in @(Get-Content -LiteralPath $HostLog -Tail 80 -ErrorAction SilentlyContinue)) {
        $raw = [string]$l
        if ($raw -notmatch 'panel onarim istegi alindi|elle ag onarimi basladi|ag saglikli, hicbir kademe|ag onarimi atlandi|kademe \d+(/\d+)? (basliyor|uygulandi|sonrasi)|ag onarimi bitti') { continue }
        if ($script:RepairShown.ContainsKey($raw)) { continue }
        $script:RepairShown[$raw] = $true
        if ($raw -match 'ag onarimi (bitti|atlandi)') { $script:RepairSawDone = $true }
        $out += (Format-RepairLogLine $raw)
    }
    return $out
}

function Set-RepairLiveText {
    param([string]$Text, [string]$Color = 'Text', [bool]$Bold = $false)
    if (-not $script:RepairWin) { return }
    try {
        if ($script:RepairLiveBox) { $script:RepairLiveBox.Text = $Text; $script:RepairLiveBox.ScrollToEnd() }
        if ($script:RepairStatusBox) {
            $script:RepairStatusBox.Text = $script:RepairStatusText
            $script:RepairStatusBox.Foreground = Bx $Color
            $script:RepairStatusBox.FontWeight = $(if ($Bold) { 'Bold' } else { 'Normal' })
        }
        if ($script:RepairElapsedBox) { $script:RepairElapsedBox.Text = ('geçen: ' + [int]((Get-Date) - $script:RepairStart).TotalSeconds + ' sn') }
    } catch { }
}

function Wait-Dispatcher {
    <#  Test icin: arayuz döngüsünü belirtilen sure boyunca isletir (timer'lar calissin). #>
    param([int]$Ms = 500)
    $f = New-Object System.Windows.Threading.DispatcherFrame
    $t = New-Object System.Windows.Threading.DispatcherTimer
    $t.Interval = [TimeSpan]::FromMilliseconds($Ms)
    $t.Add_Tick({ $f.Continue = $false })
    $t.Start()
    [System.Windows.Threading.Dispatcher]::PushFrame($f)
    $t.Stop()
}

function Clear-StaleRebootFiles {
    <#
        BAYAT restart dosyalarini temizler. Canli olay (07.10 11:52): sayac sureci olup
        reboot-pending.json SILINMEDI; panel 12:00'de acilinca bu olu dosyayi gordu, geri
        sayimli restart modali acti ve "baglanti sorunu var, yeniden baslatilacak" dedi.
        Deadline 13 saat once gecmisti ve HICBIR restart planlanmamisti.

        Dosyalar yalnizca sayac dongusunun kendi bitisinde silindigi icin, surec olunca
        kalici olarak yalan "restart planlanmis" sinyali uretiyorlardi. Burada deadline
        gecmisse HEPSI (iptal bayragi dahil) silinir; boylece panel hemen toparlanir.
        60 sn tolerans: saat yuvarlamasi nedeniyle yanlis temizlik yapmayalim.
    #>
    if (-not (Test-Path -LiteralPath $RebootPendingFile)) {
        # Pending yoksa iptal bayragi + ack da artiktir (onaylayacak sayac kalmadi).
        if ((Test-Path -LiteralPath $RebootCancelFile) -and -not (Test-Path -LiteralPath $RebootAckFile)) {
            try { Remove-Item -LiteralPath $RebootCancelFile -Force -ErrorAction SilentlyContinue } catch { }
            Write-Trace 'bayat reboot iptal bayragi temizlendi (ack yok)'
        }
        return
    }
    $deadline = $null
    try {
        $pj = Get-Content -LiteralPath $RebootPendingFile -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($pj.PSObject.Properties.Name -contains 'deadline') { $deadline = $pj.deadline }
    } catch { }
    if (-not $deadline) { return }
    $gecmis = $false
    try {
        $dl = [datetime]::Parse([string]$deadline, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
        $gecmis = ((Get-Date) - $dl).TotalSeconds -ge 60
    } catch { return }
    if (-not $gecmis) { return }
    Write-Trace ('BAYAT reboot dosyalari temizlendi (deadline ' + $deadline + ' gecmis); restart modal acilmayacak')
    foreach ($sf in @($RebootPendingFile, $RebootCancelFile, $RebootAckFile)) {
        try { Remove-Item -LiteralPath $sf -Force -ErrorAction SilentlyContinue } catch { }
    }
    $script:RebootSeenAt = $null
    $script:RebootAnnouncedAt = $null
}

function Close-RebootModal {
    <#  Restart modalini kapatir; geri sayac durur. #>
    if ($script:RebootTimer) { try { $script:RebootTimer.Stop() } catch { } }
    $script:RebootTimer = $null
    $w = $script:RebootWin
    $script:RebootWin = $null
    $script:RebootCountBox = $null
    $script:RebootHintBox = $null
    $script:RebootCancelBtn = $null
    $script:RebootSoonBtn = $null
    $script:RebootDeadline = $null
    $script:RebootCancelRequested = $false
    $script:RebootCancelAt = $null
    $script:RebootCancelTimeoutFired = $false
    if ($w) { try { $w.Close() } catch { } }
}

function Show-RebootModal {
    <#
        Onarilamayan baglanti sorunu icin GERI SAYACLI restart modali.
        Host once reboot-pending.json yazar; panel burada saniye saniye geri sayar
        ve kullanici "Iptal et" diyebilir. Iptal, shutdown /a + reboot-cancel.flag
        yazar; host geri sayim sonunda bu dosyayi gorup restart etmez.
    #>
    $data = $null
    try { $data = Get-Content -LiteralPath $RebootPendingFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $data = $null }
    if (-not $data) { return }

    if ($script:RebootWin) {
        $alive = $false
        try { $alive = ($script:RebootWin.IsLoaded -and -not $script:RebootWin.IsClosed) } catch { $alive = $false }
        if ($alive) { return }
        $script:RebootWin = $null
    }

    $deadline = $null
    try { $deadline = [datetime]::Parse([string]$data.deadline, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime() } catch { $deadline = (Get-Date).AddSeconds(60) }
    <#
        BAYAT DOSYAYLA MODAL ACILMAZ. Canli olay (07.10 11:52): sayac sureci olup
        reboot-pending.json silinmedi; panel 12:00'de acilinca bu olu dosyayi gordu ve
        "baglanti sorunu var, yeniden baslatilacak" diye modal acti - deadline 13 saat
        once gecmisti, hicbir restart planlanmamisti. Kullanici "Iptal" dediginde de
        onaylayacak sayac yoktu, 8 sn sonra "iptal onaylanmadi" diyordu.

        Deadline gecmis bir dosya RESTART PLANI DEGIL, ARTIKTIR. Silinir ve modal acilmaz.
        60 sn tolerans: saat yuvarlamasi nedeniyle yanlis temizlik yapmayalim.
    #>
    if (((Get-Date) - $deadline).TotalSeconds -ge 60) {
        Write-Trace ('BAYAT reboot-pending.json (deadline ' + $deadline + ' gecmis) silindi; modal acilmiyor')
        foreach ($sf in @($RebootPendingFile, $RebootCancelFile, $RebootAckFile)) {
            try { Remove-Item -LiteralPath $sf -Force -ErrorAction SilentlyContinue } catch { }
        }
        $script:RebootSeenAt = $null
        $script:RebootAnnouncedAt = $null
        try { Update-Actions } catch { }
        return
    }
    $script:RebootDeadline = $deadline

    $w = New-Object System.Windows.Window
    $w.Title = 'Yeniden başlatma'
    $w.Width = 560
    $w.Height = 380
    $w.ResizeMode = 'NoResize'
    $w.WindowStartupLocation = 'CenterScreen'
    $w.Background = Bx '#15181D'
    $w.Foreground = Bx 'Text'
    $w.FontFamily = 'Segoe UI'
    $w.Topmost = $true
    $w.ShowInTaskbar = $true

    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Margin = New-Object System.Windows.Thickness(24, 20, 24, 16)

    $h1 = New-Object System.Windows.Controls.TextBlock
    $h1.Text = 'Uzaktan erişim onarılamıyor'
    $h1.FontSize = 19
    $h1.FontWeight = 'Bold'
    $h1.Foreground = Bx 'Bad'
    [void]$sp.Children.Add($h1)

    $h2 = New-Object System.Windows.Controls.TextBlock
    $h2.Text = 'Cihazınız yeniden başlatılacak. İsterseniz şimdi iptal edebilirsiniz.'
    $h2.FontSize = 13
    $h2.Foreground = Bx 'Text'
    $h2.TextWrapping = 'Wrap'
    $h2.Margin = New-Object System.Windows.Thickness(0, 6, 0, 12)
    [void]$sp.Children.Add($h2)
    $script:RebootHintBox = $h2

    $h3 = New-Object System.Windows.Controls.TextBlock
    $h3.Text = 'Kalan süre'
    $h3.FontSize = 12
    $h3.Foreground = Bx 'Muted'
    [void]$sp.Children.Add($h3)

    $big = New-Object System.Windows.Controls.TextBlock
    $big.Name = 'TxtRebootCount'
    $big.FontSize = 60
    $big.FontWeight = 'Bold'
    $big.Foreground = Bx 'Warn'
    $big.HorizontalAlignment = 'Center'
    $big.Margin = New-Object System.Windows.Thickness(0, 2, 0, 10)
    $big.Text = '--'
    [void]$sp.Children.Add($big)

    $h4 = New-Object System.Windows.Controls.TextBlock
    $h4.Name = 'TxtRebootInfo'
    $h4.Text = ''
    $h4.FontSize = 12
    $h4.Foreground = Bx 'Muted'
    $h4.TextWrapping = 'Wrap'
    $h4.TextAlignment = 'Center'
    $h4.Margin = New-Object System.Windows.Thickness(0, 0, 0, 14)
    if ($data.problems) { $h4.Text = ('Sorun: ' + [string]$data.problems) }
    [void]$sp.Children.Add($h4)

    $row = New-Object System.Windows.Controls.StackPanel
    $row.Orientation = 'Horizontal'
    $row.HorizontalAlignment = 'Center'

    $cancel = New-Object System.Windows.Controls.Button
    $cancel.Name = 'BtnRebootCancel'
    $cancel.Content = 'İptal et — şimdi yeniden başlatma'
    $cancel.FontSize = 13
    $cancel.Padding = New-Object System.Windows.Thickness(18, 9, 18, 9)
    $cancel.Margin = New-Object System.Windows.Thickness(0, 0, 10, 0)
    $cancel.Background = Bx '#21252B'
    $cancel.Foreground = Bx 'Text'
    $cancel.BorderBrush = Bx 'Line'
    $cancel.BorderThickness = New-Object System.Windows.Thickness(1)
    $cancel.Cursor = [System.Windows.Input.Cursors]::Hand
    $cancel.ToolTip = 'Yeniden başlatmayı iptal eder. Bağlantı sorunu düzelmezse bir sonraki denemede tekrar sorulur.'
    [void]$row.Children.Add($cancel)

    $soon = New-Object System.Windows.Controls.Button
    $soon.Name = 'BtnRebootSoon'
    $soon.Content = 'Devam et'
    $soon.FontSize = 13
    $soon.Padding = New-Object System.Windows.Thickness(18, 9, 18, 9)
    $soon.Background = Bx '#5A2020'
    $soon.Foreground = Bx 'Text'
    $soon.BorderBrush = Bx '#5A2020'
    $soon.BorderThickness = New-Object System.Windows.Thickness(1)
    $soon.Cursor = [System.Windows.Input.Cursors]::Hand
    $soon.ToolTip = 'Modalı kapatır; sistemin geri sayımı sürer ve süre sonunda yeniden başlatılır.'
    [void]$row.Children.Add($soon)

    # Dinamik pencerede ana panelin Btn stili kapsam disinda kalir. Varsayilan
    # WPF Button sablonu tiklama/odak durumunda acik renkli chrome cizebildigi
    # icin modal dugmelerine koyu temali, durumlari acikca tanimlanmis sablon ver.
    $modalButtonStyle = [System.Windows.Markup.XamlReader]::Parse(@'
<Style xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
       xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
       TargetType="{x:Type Button}">
  <Setter Property="OverridesDefaultStyle" Value="True"/>
  <Setter Property="Template">
    <Setter.Value>
      <ControlTemplate TargetType="{x:Type Button}">
        <Border x:Name="Chrome" Background="{TemplateBinding Background}"
                BorderBrush="{TemplateBinding BorderBrush}"
                BorderThickness="{TemplateBinding BorderThickness}"
                CornerRadius="6" Padding="{TemplateBinding Padding}">
          <ContentPresenter Content="{TemplateBinding Content}"
                            ContentTemplate="{TemplateBinding ContentTemplate}"
                            HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True">
            <Setter TargetName="Chrome" Property="Background" Value="#303640"/>
          </Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="Chrome" Property="Background" Value="#11151A"/>
            <Setter TargetName="Chrome" Property="BorderBrush" Value="#6B9FFF"/>
          </Trigger>
          <Trigger Property="IsKeyboardFocused" Value="True">
            <Setter TargetName="Chrome" Property="BorderBrush" Value="#6B9FFF"/>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False">
            <Setter TargetName="Chrome" Property="Opacity" Value="0.55"/>
          </Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate>
    </Setter.Value>
  </Setter>
</Style>
'@)
    $cancel.Style = $modalButtonStyle
    $soon.Style = $modalButtonStyle

    [void]$sp.Children.Add($row)
    $w.Content = $sp

    # Buton referanslari script seviyesine alinir: add_Click scriptblock'lari
    # fonksiyon kapsamini yakalayamaz, $cancel/$soon null kalir ve
    # "IsEnabled" hatasi verir (tum handler bu yuzden script degiskeni kullanir).
    $script:RebootCancelBtn = $cancel
    $script:RebootSoonBtn = $soon

    $cancel.add_Click({
            try {
                Write-Trace 'restart iptal istegi (kullanicidan)'
                # Butonu kilitle: cift tiklamayi ve "Iptal ediliyor" goruntusunu onle.
                if ($script:RebootCancelBtn) {
                    $script:RebootCancelBtn.IsEnabled = $false
                    $script:RebootCancelBtn.Content = 'İptal ediliyor…'
                }
                if ($script:RebootSoonBtn) { $script:RebootSoonBtn.IsEnabled = $false }
                $script:RebootCancelRequested = $true
                $script:RebootCancelAt = Get-Date
                # Yeniden basista zaman asimi bayragi sifirlanir (tekrar deneme calisir).
                $script:RebootCancelTimeoutFired = $false
                if ($script:RebootHintBox) { $script:RebootHintBox.Text = 'İptal isteği gönderildi. Host onayı bekleniyor; bu sırada geri sayım durmayabilir.' }
                # Dosya yazilamazsa (ACL/disk) istek HICbir yere gitmemistir; ama biz
                # istegi isaretlemis ve butonlari kilitlemis olurduk. O zaman kullanici
                # onay beklerken "istek iletildi" yalanini gorur ve hicbir sey olmaz.
                # Bu yuzden: yazma basarisiz -> durumu geri al, butonlari ac, hatasi goster.
                $yazildi = $true
                try { Set-Content -LiteralPath $RebootCancelFile -Value (Get-Date).ToString('o') -Encoding UTF8 -ErrorAction Stop } catch { $yazildi = $false; Write-Trace ('iptal dosyasi yazilamadi: ' + $_.Exception.Message) }
                if (-not $yazildi) {
                    $script:RebootCancelRequested = $false
                    $script:RebootCancelAt = $null
                    if ($script:RebootCancelBtn) {
                        $script:RebootCancelBtn.IsEnabled = $true
                        $script:RebootCancelBtn.Content = 'İptal et — şimdi yeniden başlatma'
                    }
                    if ($script:RebootSoonBtn) { $script:RebootSoonBtn.IsEnabled = $true }
                    if ($script:RebootHintBox) { $script:RebootHintBox.Text = 'İptal isteği gönderilemedi. Sistem yeniden başlatmayı sürdürebilir. Bir kez daha deneyin.' }
                    try { Speak-Text 'İptal isteği gönderilemedi.' -Sfx 'warn' -Force } catch { }
                    try { Show-Balloon -Title 'İptal gönderilemedi' -Text 'İptal dosyası yazılamadı; yeniden başlatma sürebilir.' -Icon 'Warning' -Always } catch { }
                    return
                }
                # Panel normal kullanici da olabilir; shutdown /a yetkisi yoksa sorun degil:
                # SYSTEM'deki watchdog 0,5 sn'de bir iptal dosyasina bakip geri sayimi
                # KENDISI durdurur. Asil dogrulama reboot-ack.json dosyasidir.
                try { & shutdown.exe /a 2>&1 | Out-Null } catch { }
                <#
                    UI THREAD BLOKLANMAZ. Onceki surum burada 20 x 500 ms (10 sn) Start-Sleep
                    ile ack bekliyordu; bu, arayuzu DONDURUYORDU ("iptal deyince tepki
                    vermiyor" hissi). Artik sonucu 1 sn'lik RebootTimer tick'i isler:
                      - host reboot-pending.json'u silince (iptal onaylandi) modal ANINDA kapanir,
                      - 8 sn icinde onay gelmezse butonlar geri acilir.
                #>
            } catch {
                # Bu handler'da istisna atilirsa panel HATA KUTUSU gosterip coktu oluyor;
                # restart akisi sessizce bozulmasin diye yutuyoruz.
                Write-Trace ('iptal isleyici hatasi: ' + $_.Exception.Message)
            }
        })
    $soon.add_Click({
            try {
                Write-Trace 'restart modalinde devam secildi; watchdog geri sayimi suruyor'
                Close-RebootModal
                try { Show-Balloon -Title 'Yeniden başlatma sürüyor' -Text 'Geri sayım devam ediyor. Süre dolunca bilgisayar yeniden başlatılacak.' -Icon 'Warning' -Always } catch { }
            } catch { Write-Trace ('restart devam isleyici hatasi: ' + $_.Exception.Message) }
        })

    $script:RebootWin = $w
    $script:RebootCountBox = $big
    $script:RebootTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:RebootTimer.Interval = [TimeSpan]::FromSeconds(1)
    $script:RebootSpoken = @{}
    $script:RebootTimer.Add_Tick({
            $box = $script:RebootCountBox
            if (-not $box) { return }

            <#
                (A) IPTAL / DUZELME TESPITI. Host geri sayimi iptal ederse reboot-pending.json'u
                siler. Panel iptali, internetin donmesi ve deadline nobetcisinin iptali hepsi
                bu dosyayi siler. ONCEDEN modal yalnizca sure dolunca kapaniyordu; erken iptal
                GORUNMUYORDU -> kullanici "internet geldi ama hala sayiyor" / "iptal ettim ama
                hicbir sey olmadi" diyordu. Artik bekleyen dosya kaybolunca modal ANINDA kapanir.
            #>
            if (-not (Test-Path -LiteralPath $RebootPendingFile)) {
                # Olay bitti (iptal/duzelme): yeni bir restart olayi yeniden anons edilebilsin.
                $script:RebootAnnouncedAt = $null
                if ($script:RebootCancelRequested) {
                    Write-Trace 'restart iptali host tarafindan onaylandi (bekleyen dosya kaldirildi)'
                    try { Speak-Text 'Yeniden başlatma iptal edildi. Bilgisayar açık kalıyor.' -Sfx 'recover' -Force } catch { }
                    try { Show-Balloon -Title 'Yeniden başlatma iptal edildi' -Text 'Bilgisayar yeniden başlatılmadı. Bağlantı sorunu sürerse bir sonraki denemede tekrar sorulacak.' -Icon 'Info' -Always } catch { }
                } else {
                    Write-Trace 'restart bildirimi kaldirildi (host iptal/duzelme) -> modal kapatiliyor'
                    # Host "Baglanti geri geldi, yeniden baslatma iptal edildi" anonsunu
                    # pending-voice.json ile birakir; 20 sn'lik sayaci beklemeden HEMEN konus.
                    try { Speak-PendingVoice } catch { }
                }
                try { Update-Actions } catch { }
                Close-RebootModal
                return
            }

            # (B) Onay dosyasi: bekleyen hala dururken iptal onaylandiysa (kucuk yaris) kapat.
            #     BAYAT ack KABUL EDILMEZ. reboot-ack.json onceki bir reboot'tan diskte
            #     kalabilir (host onu countdown BASINDA siler ama panel icerik-uyaran
            #     onarim suresi boyunca once acabliyor). Zaman damgasi istekten ESKI ise
            #     bu bizim iptalimiz degildir; yalan "onaylandi" uretmemek icin yok sayilir.
            if ($script:RebootCancelRequested -and (Test-Path -LiteralPath $RebootAckFile)) {
                $ackFresh = $false
                try {
                    $aj = Get-Content -LiteralPath $RebootAckFile -Raw -ErrorAction Stop | ConvertFrom-Json
                    if ($aj -and $aj.cancelled -and $aj.at -and $script:RebootCancelAt) {
                        $ackAt = [datetime]::Parse([string]$aj.at, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
                        $ackFresh = ($ackAt -ge $script:RebootCancelAt.AddSeconds(-5))
                    }
                } catch { $ackFresh = $false }
                if ($ackFresh) {
                    Write-Trace 'restart iptali watchdog tarafindan onaylandi (ack)'
                    try { Speak-Text 'Yeniden başlatma iptal edildi. Bilgisayar açık kalıyor.' -Sfx 'recover' -Force } catch { }
                    try { Show-Balloon -Title 'Yeniden başlatma iptal edildi' -Text 'Bilgisayar yeniden başlatılmadı.' -Icon 'Info' -Always } catch { }
                    try { Update-Actions } catch { }
                    Close-RebootModal
                    return
                }
            }

            # (C) Iptal isteyip makul sure icinde onay gelmediyse butonlari geri ac AMA
            # istegi DUSURME. Onceki surum 8. saniyede istegi siliyordu; host GEC ack
            # yazinca (nöbetçi deadline'da gordu) onaylanacak modal kalmiyordu ve kullanici
            # "iptal hicbir sey yapmadi" saniyordu (13:45 vakasi: ack 24. sn'de geldi).
            # Istek canli kalir; gec ack (A)/(B) ile yine onaylanir. Zaman asimi UI'i
            # yalnizca BIR kez gosterilir (bayrak); kullanici tekrar basarsa sifirlanir.
            if ($script:RebootCancelRequested -and $script:RebootCancelAt -and -not $script:RebootCancelTimeoutFired) {
                if (((Get-Date) - $script:RebootCancelAt).TotalSeconds -ge 8) {
                    $script:RebootCancelTimeoutFired = $true
                    Write-Trace 'restart iptali henuz onaylanmadi; butonlar geri acildi, istek canli (gec ack beklenir)'
                    if ($script:RebootCancelBtn) {
                        $script:RebootCancelBtn.IsEnabled = $true
                        $script:RebootCancelBtn.Content = 'İptal et — şimdi yeniden başlatma'
                    }
                    if ($script:RebootSoonBtn) { $script:RebootSoonBtn.IsEnabled = $true }
                    if ($script:RebootHintBox) { $script:RebootHintBox.Text = 'İptal isteği iletildi, host onayı bekleniyor. Onay gelmezse tekrar basın.' }
                    try { Speak-Text 'İptal isteği iletildi, onay bekleniyor.' -Sfx 'warn' -Force } catch { }
                }
            }

            $left = [int][math]::Ceiling(($script:RebootDeadline - (Get-Date)).TotalSeconds)
            if ($left -lt 0) { $left = 0 }
            $mm = [int][math]::Floor($left / 60)
            $ss = $left % 60
            $box.Text = if ($mm -gt 0) { ('{0}:{1:00}' -f $mm, $ss) } else { [string]$ss }
            # Asama anonslari: kalan sure her gecildiginde bir kez konusulur.
            foreach ($mark in @(30, 15, 10, 5)) {
                if (($left -le $mark) -and -not $script:RebootSpoken.ContainsKey($mark)) {
                    $script:RebootSpoken[$mark] = $true
                    if ($left -gt 0) {
                        try { Speak-Text ($mark + ' saniye sonra yeniden başlatılıyor. İptal edebilirsiniz.') -Sfx 'alert' } catch { }
                    }
                }
            }
            if ($left -le 0) {
                $box.Text = '0'
                $box.Foreground = Bx 'Bad'
                Close-RebootModal
            } elseif ($left -le 10) {
                $box.Foreground = Bx 'Bad'
            }
        })
    $w.Show()
    $w.Activate() | Out-Null
    $script:RebootTimer.Start()
    # Kalan sureyi hemen goster (timer ilk tick'i 1 sn sonra).
    try {
        $left0 = [int][math]::Ceiling(($script:RebootDeadline - (Get-Date)).TotalSeconds)
        $mm0 = [int][math]::Floor($left0 / 60)
        $ss0 = $left0 % 60
        $big.Text = if ($mm0 -gt 0) { ('{0}:{1:00}' -f $mm0, $ss0) } else { [string]$ss0 }
    } catch { }
    # Sesli anons: ekranda geri sayac varken duyulmasi gerekiyor. Efekt tek kez calar
    # (Speak-Text -Sfx 'reboot'); ayrica 'alert' calmak iki efekti ust uste bindiriyordu.
    $dur = [int][math]::Ceiling(($deadline - (Get-Date)).TotalSeconds)
    $sebep = [string]$data.reason
    if ([string]::IsNullOrWhiteSpace($sebep)) { $sebep = 'Onarılamayan bağlantı sorunu' }
    if ($dur -le 10) {
        $anons = $sebep + '. Bilgisayar şimdi yeniden başlatılıyor.'
    } else {
        $anons = $sebep + '. ' + $dur + ' saniye içinde bilgisayar yeniden açılacak. İptal edebilirsiniz.'
    }
    <#
        TEK ANONS KURALI: Ayni restart olayi icin host pending-voice, gecis anonsu ve modal
        ayri ayri konusuyordu (canli log: 22:51:48 modal, 22:51:55 bekleyen anons). Damga
        tazeyse modal yalnizca sayaci acar; anons/efekt tekrarlanmaz.
    #>
    if (Test-RecentRebootAnnounce) {
        Write-Trace ('restart modali acildi, geri sayim: ' + $dur + ' sn; anons zaten verildi (tekrar edilmedi)')
    } else {
        $script:RebootAnnouncedAt = Get-Date
        $script:LastSpokenKey = $anons
        $script:LastSpokenAt = Get-Date
        Speak-Text $anons -Sfx 'reboot' -Force
        Write-Trace ('restart modali acildi, geri sayim: ' + $dur + ' sn; anons verildi')
    }
}

function Watch-RebootPending {
    <#  reboot-pending.json yeni mi diye bakar; yeni ise geri sayacli modali acar. #>
    if (-not (Test-Path -LiteralPath $RebootPendingFile)) {
        $script:RebootSeenAt = $null
        return
    }
    try { $mt = [System.IO.File]::GetLastWriteTime($RebootPendingFile) } catch { return }
    if ($script:RebootSeenAt -and $mt -le $script:RebootSeenAt) { return }
    $script:RebootSeenAt = $mt
    try { Show-RebootModal } catch { Write-Trace ('restart modali acilamadi: ' + $_.Exception.Message) }
}

function Clear-RepairWindowRefs {
    <#  Pencere referanslarini birakir; onarim durumunu (RepairRunning) DEGISTIRMEZ. #>
    $script:RepairWin = $null
    $script:RepairLiveBox = $null
    $script:RepairStatusBox = $null
    $script:RepairElapsedBox = $null
    $script:RepairCancelButton = $null
}

function Show-RepairWindow {
    <#  Canli onarim penceresi: adimlar anlik gunlukten okunup gosterilir. #>
    if ($script:RepairWin) {
        # Kapatilmis bir pencereye Activate() cagirmak hatayi yutar ve yeni pencere hic acilmaz;
        # bu yuzden once yarisini kontrol ediyoruz.
        $alive = $false
        try { $alive = ($script:RepairWin.IsLoaded -and -not $script:RepairWin.IsClosed) } catch { $alive = $false }
        if ($alive) {
            try { $script:RepairWin.Activate() | Out-Null } catch { }
            return $script:RepairWin
        }
        Clear-RepairWindowRefs
    }
    $w = New-Object System.Windows.Window
    $w.Title = 'Ağ / interneti onarımı'
    $w.Width = 620
    $w.Height = 400
    $w.MinWidth = 460
    $w.WindowStartupLocation = 'CenterScreen'
    $w.Background = Bx '#15181D'
    $w.Foreground = Bx 'Text'
    $w.FontFamily = 'Segoe UI'
    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Margin = New-Object System.Windows.Thickness(18, 16, 18, 12)

    $h1 = New-Object System.Windows.Controls.TextBlock
    $h1.Text = 'Ağ / interneti onarımı'
    $h1.FontSize = 17
    $h1.FontWeight = 'Bold'
    $h1.Foreground = Bx 'Text'
    $h1.Margin = New-Object System.Windows.Thickness(0, 0, 0, 2)
    [void]$sp.Children.Add($h1)

    $h2 = New-Object System.Windows.Controls.TextBlock
    $h2.Name = 'TxtRepairStatus'
    $h2.Text = [string]$script:RepairStatusText
    $h2.Foreground = Bx 'Warn'
    $h2.FontSize = 13
    $h2.TextWrapping = 'Wrap'
    $h2.Margin = New-Object System.Windows.Thickness(0, 0, 0, 10)
    [void]$sp.Children.Add($h2)

    $h3 = New-Object System.Windows.Controls.TextBlock
    $h3.Text = 'Yapılan işlemler (canlı)'
    $h3.FontSize = 12
    $h3.Foreground = Bx 'Muted'
    $h3.Margin = New-Object System.Windows.Thickness(0, 0, 0, 4)
    [void]$sp.Children.Add($h3)

    $tb = New-Object System.Windows.Controls.TextBox
    $tb.Name = 'TxtRepairLive'
    $tb.IsReadOnly = $true
    $tb.IsReadOnlyCaretVisible = $true
    $tb.AcceptsReturn = $true
    $tb.TextWrapping = 'Wrap'
    $tb.VerticalScrollBarVisibility = 'Auto'
    $tb.Background = Bx '#0C0F13'
    $tb.Foreground = Bx 'Text'
    $tb.BorderThickness = New-Object System.Windows.Thickness(1)
    $tb.FontFamily = 'Consolas'
    $tb.FontSize = 12
    $tb.Text = [string]$script:RepairLiveText
    $tb.Height = 200
    [void]$sp.Children.Add($tb)

    $row = New-Object System.Windows.Controls.Grid
    $row.Margin = New-Object System.Windows.Thickness(0, 10, 0, 0)
    $col1 = New-Object System.Windows.Controls.ColumnDefinition
    $col1.Width = New-Object System.Windows.GridLength(1, 'Star')
    $col2 = New-Object System.Windows.Controls.ColumnDefinition
    $col2.Width = [System.Windows.GridLength]::new([System.Windows.GridUnitType]::Auto)
    [void]$row.ColumnDefinitions.Add($col1)
    [void]$row.ColumnDefinitions.Add($col2)

    $el = New-Object System.Windows.Controls.TextBlock
    $el.Name = 'TxtRepairElapsed'
    $el.VerticalAlignment = 'Center'
    $el.Foreground = Bx 'Muted'
    $el.FontSize = 12
    $el.Text = 'geçen: 0 sn'
    [System.Windows.Controls.Grid]::SetColumn($el, 0)
    [void]$row.Children.Add($el)

    $btns = New-Object System.Windows.Controls.StackPanel
    $btns.Orientation = 'Horizontal'
    [System.Windows.Controls.Grid]::SetColumn($btns, 1)

    $hide = New-Object System.Windows.Controls.Button
    $hide.Name = 'BtnRepairHide'
    $hide.Content = 'Gizle'
    $hide.Padding = New-Object System.Windows.Thickness(12, 4, 12, 4)
    $hide.Margin = New-Object System.Windows.Thickness(8, 0, 0, 0)
    $hide.Background = Bx '#21252B'
    $hide.Foreground = Bx 'Text'
    $hide.BorderBrush = Bx 'Line'
    $hide.ToolTip = 'Pencereyi gizler; onarım arka planda sürer ve bitince balon çıkar. İptal etmek için "İptal et" düğmesini kullanın.'
    [void]$btns.Children.Add($hide)

    $close = New-Object System.Windows.Controls.Button
    $close.Name = 'BtnRepairCancel'
    $close.Content = 'İptal et'
    $close.Padding = New-Object System.Windows.Thickness(12, 4, 12, 4)
    $close.Margin = New-Object System.Windows.Thickness(8, 0, 0, 0)
    $close.Background = Bx '#21252B'
    $close.Foreground = Bx 'Text'
    $close.BorderBrush = Bx 'Line'
    $close.ToolTip = 'Onarımı iptal eder (uygulanan kademeler geri alınmaz) ve pencereyi kapatır. Sadece pencereyi gizlemek için "Gizle"yi kullanın.'
    [void]$btns.Children.Add($close)
    [void]$row.Children.Add($btns)
    [void]$sp.Children.Add($row)

    $hint = New-Object System.Windows.Controls.TextBlock
    $hint.Text = 'Yeniden başlatmasız adımlar sistem günlüğünden izlenir: DNS/ARP → varsayılan fiziksel adaptörün miniport yenilemesi (kapalıysa önce açılır, devre dışı bırakılmaz) → DHCP/DNS/NLA/WLAN/802.1X servisleri → fiziksel adaptörde DHCP renew. Sanal/VPN adaptörlerine dokunulmaz. Winsock/IP reseti bu akışta yapılmaz; reboot son çaredir.'
    $hint.Foreground = Bx 'Muted'
    $hint.FontSize = 11
    $hint.TextWrapping = 'Wrap'
    $hint.Margin = New-Object System.Windows.Thickness(0, 8, 0, 0)
    [void]$sp.Children.Add($hint)

    $w.Content = $sp
    $script:RepairWin = $w
    $script:RepairLiveBox = $tb
    $script:RepairStatusBox = $h2
    $script:RepairElapsedBox = $el
    $script:RepairCancelButton = $close
    $close.add_Click({ Cancel-NetworkRepairLive; Close-RepairWindow })
    $hide.add_Click({ Close-RepairWindow })
    $w.add_Closed({ Clear-RepairWindowRefs })
    $w.Show()
    return $w
}

function Cancel-NetworkRepairLive {
    <#
        Kullanici onarim penceresini kapatti. Bu bir "izlemeyi kapat" degil, gercek iptaldir:
        once SYSTEM gorevine bildirilen repair-cancel.json yazilir (kademeler yari birakilmasin),
        bekleyen istek dosyasi silinir, sonra panelin canli izlemesi durdurulur.
    #>
    if (-not $script:RepairRunning) { return }
    if ($script:RepairTimer) { try { $script:RepairTimer.Stop() } catch { } }
    $script:RepairRunning = $false
    $script:RepairSawDone = $false

    # 1) Host tarafina iptal bildir: calisan akis bir sonraki kademede kendini durdurur
    $cancelPath = Join-Path (Split-Path -Parent $HostJson) 'repair-cancel.json'
    $notified = $false
    try {
        $cobj = [ordered]@{ requestedBy = $env:USERNAME; at = (Get-Date).ToString('o') }
        Write-RwJson -Path $cancelPath -Object $cobj
        $notified = $true
    } catch { Write-Trace ('iptal bildirimi yazilamadi: ' + $_.Exception.Message) }
    # 2) Henuz baslamadiysa bekleyen istegi kaldir (izleyici onu alip calistirmasin)
    $droppedReq = $false
    try {
        if ($script:RepairRequestPath -and (Test-Path -LiteralPath $script:RepairRequestPath)) {
            Remove-Item -LiteralPath $script:RepairRequestPath -Force -ErrorAction SilentlyContinue
            $droppedReq = $true
        }
    } catch { }

    $btn = $script:Win.FindName('BtnRepairNet')
    if ($btn) { $btn.Content = 'Ağı / interneti onar'; $btn.IsEnabled = $true }
    $top = $script:Win.FindName('TxtSettingsStatus')
    if ($top) { $top.Text = 'Onarım iptal edildi.'; $top.Foreground = Bx 'Muted' }
    $script:RepairStatusText = 'Onarım iptal edildi.'
    Show-Balloon -Title 'Ağ onarımı' -Text 'Onarım iptal edildi. Uygulanan kademeler geri alınmaz.' -Icon 'Warning' -Critical
    Speak-Text 'Onarım iptal edildi.' -Sfx 'warn'
    if ($script:Page -eq 'log') { Update-Log }
    Write-Trace ('ag onarimi iptal edildi (host bilgilendirildi=' + $notified + ', bekleyen istek silindi=' + $droppedReq + ')')
}

function Close-RepairWindow {
    <#
        Pencereyi kapatir; onarim ARKA PLANDA surer (bitince balon + ayarlar ozeti).
        Onceki surum burada iptal ediyordu; oysa ipucu "arka planda surer" diyordu.
        Iptal artik yalnizca penceredeki "Iptal et" dugmesiyle yapilir.
    #>
    $w = $script:RepairWin
    if ($w) { try { $w.Close() } catch { } }
    Clear-RepairWindowRefs
}

function Complete-NetworkRepairLive {
    <#  Onarim bitti: ozeti hem pencereye hem ayarlar sayfasina yazar. #>
    param([string]$Reason = '')
    if ($script:RepairTimer) { try { $script:RepairTimer.Stop() } catch { } }
    $script:RepairRunning = $false
    Write-Trace ('ag onarimi izi tamam: tick=' + $script:RepairTickCount + ' satir=' + @(($script:RepairLiveText -split "`r`n") | Where-Object { $_ -match '\S' }).Count)
    $el = [int]((Get-Date) - $script:RepairStart).TotalSeconds
    Update-Connections
    Update-Overview
    $report = Get-RepairReport
    <#
        Sonucu metinde 'BASARILI' arayarak cikarmak yanlisti: last-run.json henuz yazilmadiysa
        Get-RepairReport "Henuz onarim calistirilmadi." doner, bu da BASARILI icermedigi icin
        basarisiz sayiliyordu. Gercek sonucu lastRepair.ok alanindan okuyoruz.
    #>
    $hj = Get-Json $HostJson
    $lr = $hj.lastRepair
    $hasResult = [bool]$lr
    $ok = [bool]($lr.ok)
    $wasCancelled = [bool]($lr.cancelled)
    $script:RepairStatusText = $(if ($wasCancelled) { ('Bitti: İPTAL EDİLDİ (' + $el + ' sn)') } elseif ($Reason) { $Reason } elseif (-not $hasResult) { ('Bitti: sonuç kaydedilmedi (' + $el + ' sn)') } elseif ($ok) { ('Bitti: BAŞARILI (' + $el + ' sn)') } else { ('Bitti: KISMİ / BAŞARISIZ (' + $el + ' sn)') })
    Set-RepairLiveText -Text ([string]$script:RepairLiveText) -Color $(if ($ok -and -not $Reason) { 'Ok' } else { 'Warn' }) -Bold $true
    $btn = $script:Win.FindName('BtnRepairNet')
    if ($btn) { $btn.Content = 'Ağı / interneti onar'; $btn.IsEnabled = $true }
    <#  Bitisden sonra "Iptal et" yaniltici: artik iptal edilecek is yok. #>
    $cbtn = $script:RepairCancelButton
    if (-not $cbtn -and $script:RepairWin) { try { $cbtn = $script:RepairWin.FindName('BtnRepairCancel') } catch { } }
    if ($cbtn) { $cbtn.Content = 'Kapat' }
    $top = $script:Win.FindName('TxtSettingsStatus')
    if ($top) { $top.Text = $report; $top.Foreground = $(if ($ok -and -not $Reason) { Bx 'Ok' } elseif ($wasCancelled) { Bx 'Muted' } elseif ($hasResult) { Bx 'Warn' } else { Bx 'Muted' }) }
    Show-Balloon -Title 'Ağ onarımı' -Text $report -Icon $(if ($ok) { 'Info' } else { 'Warning' }) -Critical
    if ($wasCancelled) { Speak-Text 'Onarım iptal edildi.' -Sfx 'warn' }
    elseif ($Reason) { Speak-Text 'Onarım tamamlanmadı.' -Sfx 'warn' }
    elseif (-not $hasResult) { Speak-Text 'Onarım sonucu alınamadı.' -Sfx 'warn' }
    elseif ($ok) { Speak-Text 'Onarım tamamlandı.' -Sfx 'ok' }
    else { Speak-Text 'Onarım başarısız oldu.' -Sfx 'warn' }
    if ($script:Page -eq 'log') { Update-Log }
    Write-Trace ('ag onarimi izi tamam: ' + $script:RepairStatusText)
}

function Update-RepairLive {
    <#  700 ms'lik sayac: yeni gunluk satirlarini pencereye yazar, bitis satirini bekler. #>
    if (-not $script:RepairRunning) { return }
    $script:RepairTickCount = [int]$script:RepairTickCount + 1
    $new = @(Read-RepairLiveLines)
    if ($new.Count -gt 0) { $script:RepairHostSeen = $true }
    foreach ($n in $new) { $script:RepairLiveText += [string]$n + "`r`n" }
    $el = [int]((Get-Date) - $script:RepairStart).TotalSeconds
    $queued = ($script:RepairRequestPath -and (Test-Path -LiteralPath $script:RepairRequestPath))
    if (-not $script:RepairHostSeen) {
        <#
            ILK DENEME BOSA GIDEBILIR: RemoteHostWatchdogUser tam o anda 5 dk'lik
            normal turunu calisiyor olabilir (MultipleInstances IgnoreNew). Istek
            dosyasi hala duruyorsa gorevi periyodik olarak yeniden dene; boylece
            onarim 60 sn'lik SYSTEM izleyicisini veya 5 dk'lik araligi beklemez.
        #>
        if ($queued -and $script:RepairWatch -and ($script:RepairTickCount % 6) -eq 0 -and $el -lt 120) {
            $retry = Start-RepairTaskNow
            if ($retry) {
                $script:RepairTaskUsed = $retry
                Write-Trace ('onarim gorevi yeniden denendi: ' + $retry + ' (' + $el + ' sn)')
            }
        }
        if ($queued -and $script:RepairWatch) {
            $script:RepairStatusText = 'İstek gönderildi; onarım görevi başlatılıyor... (bekleme: ' + $el + ' sn)'
        } elseif ($queued) {
            $script:RepairStatusText = 'İstek kaydedildi; görev bir sonraki kontrolde işleyecek (bekleme: ' + $el + ' sn)...'
        } else {
            $script:RepairStatusText = 'Onarım başladı, sistem günlüğü bekleniyor... (' + $el + ' sn)'
        }
    } else {
        $script:RepairStatusText = 'Çalışıyor... (kademeler sırayla uygulanıyor, ' + $el + ' sn)'
    }
    Set-RepairLiveText -Text ([string]$script:RepairLiveText) -Color 'Warn'
    if ($script:RepairSawDone) { Complete-NetworkRepairLive }
    elseif ($el -gt 1320) {
        # 22 dk. Once 420 sn (7 dk) idi ve RemoteHostRepair'inin 20 dk'lik
        # ExecutionTimeLimit'indan kisaydi: yavas bir onarimda sure dolunca pencere
        # "BASLAMADI" diyordu, halbuki baslamis ve kademeler uygulanmis olabilirdi.
        # "Basladi mi" karari host gunlugunden gelen ilk satira dayanir; panelin
        # kendi yazdigi "istek gonderildi" satiri bunu yanlis pozitif yapmaz.
        $basladi = [bool]$script:RepairHostSeen
        Complete-NetworkRepairLive $(if ($basladi) {
                'Zaman asimi: 22 dk icinde BİTMEDİ. Onarım başlamış ve kademeler uygulanmış olabilir; sistem durumu için "Durum" sekmesine bakın.'
            } else {
                'Zaman asimi: 22 dk icinde baslamadi. "Watchdog kur" ile görevi yeniden kurun.'
            })
    }
}

function Start-RepairTaskNow {
    <#
        Onarim istegini HEMEN isleyecek gorevi baslatir.
        Siralama:
         1) RemoteHostWatchdogUser: ayni kullanicinin gorevi, RunLevel Highest ve
            panelden GORUNUR. -UserFallback istegi dongu basinda isler.
         2) RemoteHostRepair: yonetici baglaminda gorunur, tetikleyicisiz calisir.
        SYSTEM/yonetici gorevleri standart kullaniciya gorunmez ("Erisim
        engellendi") ve sessizce atlanir. RemoteHostPanel ASLA kullanilmaz:
        o yalnizca ikinci bir panel acar, onarim 60 sn'ye kadar gecikir ve
        pencerede ilerleme gorunmez.
    #>
    foreach ($tn in @('RemoteHostWatchdogUser', 'RemoteHostRepair')) {
        $task = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
        if (-not $task) { continue }
        try {
            Start-ScheduledTask -TaskName $tn -ErrorAction Stop
            return $tn
        } catch {
            Write-Trace ('onarim gorevi baslatilamadi: ' + $tn + ' -> ' + $_.Exception.Message)
        }
    }
    return ''
}

function Invoke-NetworkRepair {
    <#  Ag onarimini ister ve adimlari canli gosterir. Gorunur gorev varsa dosya istegi ile tetikler (UAC yok), yoksa dogrudan calistirir. #>
    param([int]$Rung = 0)
    if ($script:RepairRunning) { Show-RepairWindow | Out-Null; return }
    $btn = $script:Win.FindName('BtnRepairNet')
    $top = $script:Win.FindName('TxtSettingsStatus')
    if ($top) { $top.Text = 'Ağ onarımı isteniyor...'; $top.Foreground = Bx 'Warn' }
    if ($btn) { $btn.Content = 'Onarılıyor...'; $btn.IsEnabled = $false }
    $script:RepairRunning = $true
    $script:RepairSawDone = $false
    $script:RepairHostSeen = $false
    $script:RepairShown = @{}
    $script:RepairTaskUsed = ''
    if (Test-Path -LiteralPath $HostLog) {
        foreach ($l0 in @(Get-Content -LiteralPath $HostLog -Tail 80 -ErrorAction SilentlyContinue)) { $script:RepairShown[[string]$l0] = $true }
    }
    $script:RepairStart = Get-Date
    $script:RepairRequestPath = Join-Path (Split-Path -Parent $HostJson) 'repair-request.json'
    # Onceki bir iptal kaydi kalirsa yeni onarim kademeleri hic uygulamadan biter
    try { Remove-Item -LiteralPath (Join-Path (Split-Path -Parent $HostJson) 'repair-cancel.json') -Force -ErrorAction SilentlyContinue } catch { }
    <#
        Izleyici var mi? last-run.json bayragi host tarafindan yazilir ve bu
        kurulumda bos kalabiliyordu (kullanici dongusu SYSTEM gorevini goremiyor).
        Bu yuzden once panelin GERCEKTEN gordugu gorevlere bakilir; JSON yalnizca
        yedek bilgidir.
    #>
    $script:RepairWatch = $false
    foreach ($wn in @('RemoteHostWatchdogUser', 'RemoteHostRepair', 'RemoteHostRepairWatch')) {
        if (Get-ScheduledTask -TaskName $wn -ErrorAction SilentlyContinue) { $script:RepairWatch = $true; break }
    }
    if (-not $script:RepairWatch) {
        $hj0 = Get-Json $HostJson
        # last-run.json'da repairWatch UST SEVIYEDEDIR ("host" alani bilgisayar adidir;
        # onceki kod $hj0.host.repairWatch okuyordu ve her zaman bos donuyordu).
        $script:RepairWatch = [bool]($hj0 -and ([int]$hj0.repairWatch -eq 1))
    }
    $script:RepairLiveText = ''
    $script:RepairStatusText = 'Onarım isteği gönderiliyor...'
    Show-RepairWindow | Out-Null
    $req = [ordered]@{ rung = $Rung; requestedBy = $env:USERNAME; at = (Get-Date).ToString('o') }
    $sentToTask = $false
    $taskUsed = ''
    try {
        $dir = Split-Path -Parent $HostJson
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Write-RwJson -Path (Join-Path $dir 'repair-request.json') -Object $req
        $taskUsed = Start-RepairTaskNow
        if ($taskUsed) {
            $sentToTask = $true
            $script:RepairWatch = $true
        }
    } catch { Write-Trace ('onarim göreve gönderilemedi: ' + $_.Exception.Message) }
    if (-not $sentToTask) {
        $sargs = @('-RepairNetwork')
        if ($Rung -gt 0) { $sargs += @('-Rung', [string]$Rung) }
        Invoke-Script -Path $HostScript -ScriptArgs $sargs
    }
    $script:RepairTaskUsed = $taskUsed
    <#
        Pencere ILK ANDAN itibaren dolu gorunsun: host gunlugu bazen 1-2 sn
        gecikir, ozellikle gorev mesgulse. Kullanici "hicbir sey olmuyor"
        sanmasin diye istek satiri ve bekleme sayaci hemen yazilir.
    #>
    $script:RepairLiveText = '[panel] ' + (Get-Date).ToString('HH:mm:ss') + ' onarım isteği gönderildi' + $(if ($taskUsed) { ' -> ' + $taskUsed + ' (başlatıldı)' } else { ' (görev bulunamadı; doğrudan çalıştırılıyor)' }) + "`r`n"
    if ($script:RepairWatch) {
        $script:RepairStatusText = 'İstek gönderildi; onarım görevi başlatılıyor... (bekleme: 0 sn)'
    } else {
        $script:RepairStatusText = 'İstek kaydedildi; görev bir sonraki kontrolde işleyecek...'
    }
    Set-RepairLiveText -Text ([string]$script:RepairLiveText) -Color 'Warn'
    Write-Trace ('ag onarimi baslatildi (gorev: ' + $taskUsed + ', sistem: ' + $sentToTask + ') - canli iz açildi')
    Speak-Text 'Ağ onarılıyor.' -Sfx 'repair'
    if (-not $script:RepairTimer) { $script:RepairTimer = New-Object System.Windows.Threading.DispatcherTimer }
    $script:RepairTimer.Interval = [TimeSpan]::FromMilliseconds(700)
    $script:RepairTimer.Stop()
    $script:RepairTimer.Add_Tick({ Update-RepairLive })
    $script:RepairTimer.Start()
}

function New-Toggle {
    param([string]$Label = '', [bool]$On)
    $b = New-Object System.Windows.Controls.Button
    $b.Tag = [bool]$On
    $b.Content = $(if ($Label) { $Label } elseif ($On) { 'AÇIK' } else { 'KAPALI' })
    $b.Width = 92
    $b.Margin = New-Object System.Windows.Thickness(0)
    $style = $script:Win.TryFindResource('ToggleBtn')
    if ($style) { $b.Style = $style }
    $b.Background = $(if ($On) { Bx 'Ok' } else { Bx 'Card2' })
    $b.Foreground = $(if ($On) { Bx '#0B1220' } else { Bx 'Muted' })
    $b.BorderBrush = Bx 'Line'
    $tgl = $b
    $tgl.add_Click({
            $btn = $tgl
            $btn.Tag = -not ([bool]$btn.Tag)
            $on = [bool]$btn.Tag
            $tip = [string]$btn.ToolTip
            if ($tip -like 'days|*') { $btn.Content = $tip.Split('|')[2] }
            else { $btn.Content = $(if ($on) { 'AÇIK' } else { 'KAPALI' }) }
            $btn.Background = $(if ($on) { Bx 'Ok' } else { Bx 'Card2' })
            $btn.Foreground = $(if ($on) { Bx '#0B1220' } else { Bx 'Muted' })
        }.GetNewClosure())
    return $b
}

function New-TextBox {
    param([switch]$Multi, [int]$Width = 240, [int]$Height = 60, [string]$Text = '')
    $t = New-Object System.Windows.Controls.TextBox
    $t.Text = $Text
    $t.Width = $Width
    if ($Multi) { $t.Height = $Height; $t.AcceptsReturn = $true; $t.TextWrapping = 'Wrap'; $t.VerticalScrollBarVisibility = 'Auto' } else { $t.Height = 30 }
    $t.Background = Bx '#0E1013'
    $t.Foreground = Bx 'Text'
    $t.BorderBrush = Bx 'Line'
    $t.BorderThickness = New-Object System.Windows.Thickness(1)
    $t.Padding = New-Object System.Windows.Thickness(8, 4, 8, 4)
    $t.FontSize = 12.5
    return $t
}

function New-Combo {
    param([string[]]$Items, [string]$Selected)
    $c = New-Object System.Windows.Controls.ComboBox
    foreach ($i in $Items) { [void]$c.Items.Add($i) }
    $c.Width = 200
    $c.Height = 30
    $c.SelectedItem = $Selected
    $c.Background = Bx '#0E1013'
    $c.Foreground = Bx 'Text'
    $c.BorderBrush = Bx 'Line'
    $c.Padding = New-Object System.Windows.Thickness(8, 4, 8, 4)
    return $c
}

function Get-Connections {
    try {
        $st = Get-StatusInfo
        $hj = $st.Host
        $cj = $st.Client
        $rows = New-Object System.Collections.ArrayList
        $col = @{ ok = $script:C.Ok; warn = $script:C.Warn; bad = $script:C.Bad; none = $script:C.Muted }
        $fg = @{ ok = '#0B1220'; warn = '#1A1206'; bad = '#1A0B0B'; none = '#0F1114' }

        function Add-Conn {
            param([string]$Name, [string]$Sub, [string]$Level, [string]$StateText, [string]$Measure, [string]$Key = '', [string]$Action = '')
            $lvl = $Level
            [void]$rows.Add([pscustomobject]@{
                    Name = $Name; Sub = $Sub; StateText = $StateText; Measure = $Measure; Key = $Key; Action = $Action
                    Brush = Bx $col[$lvl]; PillBg = Bx $col[$lvl]; StateFg = Bx $fg[$lvl]
                })
        }

        if (-not $hj) {
            Add-Conn 'Watchdog' 'hic calismadi' 'none' 'BİLİNMİYOR' 'last-run.json yok' 'host' 'Kur'
            return $rows
        }

        $byName = @{}
        foreach ($c in @($hj.checks)) { $byName[[string]$c.name] = $c }
        $mt = @{}
        $nw = $byName['Ag katmani']
        if ($nw -and $nw.metrics) { foreach ($k in $nw.metrics.PSObject.Properties.Name) { $mt[$k] = $nw.metrics.$k } }
        $inet = $byName['Internet']
        if ($inet -and $inet.metrics) { foreach ($k in $inet.metrics.PSObject.Properties.Name) { $mt[$k] = $inet.metrics.$k } }

        if ($inet) {
            $lvl = if ($inet.ok) { 'ok' } else { 'bad' }
            Add-Conn 'İnternet erişimi' 'genel çıkış (HTTPS 204)' $lvl $(if ($inet.ok) { 'BAGLI' } else { 'YOK' }) ('https ' + [string]$mt['google204ms'] + ' ms, mtalk ' + [string]$mt['mtalk443ms'] + ' ms') 'run' 'Yeniden denetle'
        }
        if ($mt.ContainsKey('ip443state')) {
            $lvl = if ($mt['ip443state'] -eq 'acik') { 'ok' } else { 'bad' }
            $ipHost = 'dogrudan IP'; if ($mt.ContainsKey('iphost') -and [string]$mt['iphost'] -ne '' -and [string]$mt['iphost'] -ne 'yok') { $ipHost = [string]$mt['iphost'] }
            Add-Conn 'IP erişimi' ($ipHost + ':443 (DNS bagimsiz, dogrudan IP)') $lvl $(if ($lvl -eq 'ok') { 'BAGLI' } else { 'YOK' }) ([string]$mt['ip443'] + ' ms')
        }
        if ($mt.ContainsKey('dnsstate')) {
            $lvl = if ($mt['dnsstate'] -eq 'cozuldu') { 'ok' } else { 'bad' }
            Add-Conn 'DNS çözümlemesi' 'remotedesktop.google.com' $lvl $(if ($lvl -eq 'ok') { 'ÇÖZÜLDÜ' } else { 'HATA' }) ([string]$mt['dnsms'] + ' ms')
        }
        if ($mt.ContainsKey('signalstate')) {
            $lvl = if ($mt['signalstate'] -eq 'acik') { 'ok' } else { 'bad' }
            Add-Conn 'Google istemci hizmetleri' 'mtalk.google.com:443 (CRD kaydi icin on kosul)' $lvl $(if ($lvl -eq 'ok') { 'BAGLI' } else { 'KAPALI' }) ([string]$mt['signalms'] + ' ms - CRD ozel ucu degil, kayit/yukseltme on kosulu')
        }
        if ($mt.ContainsKey('link')) {
            Add-Conn 'Ağ adaptörü' ([string]$mt['link']) 'none' 'BİLGİ' ('DHCP=' + $(if ($mt['dhcp']) { 'acik' } else { 'kapali' }) + ', TIME_WAIT=' + [string]$mt['timewait'])
        }

        $crd = $byName['CRD servisi']
        if ($crd) {
            $m = @{}
            if ($crd.metrics) { foreach ($k in $crd.metrics.PSObject.Properties.Name) { $m[$k] = $crd.metrics.$k } }
            $registered = ($m['hostId'] -eq 'var')
            $lvl = if (-not $registered) { 'bad' } elseif ($crd.ok) { 'ok' } else { 'warn' }
            Add-Conn 'Google Remote Desktop kaydı' 'cihaz Google hesabında kayıtlı mı' $lvl $(if ($registered) { 'KAYITLI' } else { 'KAYITSIZ' }) ('host_id=' + $(if ($registered) { 'var' } else { 'YOK' })) 'crd' 'CRD sayfası'
            $gc = [int]($(if ($m.ContainsKey('googleBaglanti')) { $m['googleBaglanti'] } else { 0 }))
            $lvl2 = if ($gc -gt 0) { 'ok' } elseif ($registered) { 'warn' } else { 'none' }
            Add-Conn 'CRD canlı bağlantısı' 'CRD daemon Google bağlantısı' $lvl2 $(if ($gc -gt 0) { 'BAGLI' } else { 'YOK' }) ('baglanti=' + $gc + ', servis=' + [string]$m['servis'] + ', yas=' + [string]$m['yasSaat'] + 'sa') 'run' 'Yeniden denetle'
        }

        $rdp = $byName['Windows RDP']
        if ($rdp) {
            $lvl = if ($rdp.ok) { 'ok' } else { 'bad' }
            $fw = 0
            if ([string]$rdp.detail -match 'firewall kapali=(\d+)') { $fw = [int]$matches[1] }
            Add-Conn 'Windows RDP' '3389 + firewall' $lvl $(if ($rdp.ok) { 'HAZIR' } else { 'KAPALI' }) ('firewall kapali kural=' + $fw) 'log' 'Logları aç'
        }

        $tun = $byName['VS Code Tunnel']
        if ($tun) {
            $tunLvl = if ($tun.skipped -or $tun.ok) { 'ok' } else { 'warn' }
            $tunState = if ($tun.skipped) { 'İZLENMİYOR' } elseif ($tun.ok) { 'ÇALIŞIYOR' } else { 'KAPALI' }
            Add-Conn 'VS Code Tunnel' 'vscode.dev/tunels' $tunLvl $tunState ([string]$tun.detail) 'log' 'Logları aç'
        }

        $cfg = Get-HostConfig
        if ($cfg.HeartbeatUrl) {
            Add-Conn 'Dış izleme (heartbeat)' 'healthchecks.io ping adresi' 'ok' 'TANIMLI' ([string]$cfg.HeartbeatUrl) 'log' 'Logları aç'
        } else {
            $hbMsg = 'Kurulmadı. Makine sessizce kapanırsa dışarıdan fark edilmez. Seçenek 1: healthchecks.io ücretsiz hesabı açın, ping adresini Ayarlar > Bildirim > Healthchecks alanına yazın. Seçenek 2 (üçüncü hesap gerekmez): install\github-action-machine-health.yml dosyasını bir repoya .github\workflows altına kopyalayın; GitHub 15 dakikada bir kontrol eder, erişilemezse e-posta ve Telegram ile haber verir.'
            Add-Conn 'Dış izleme (heartbeat)' 'healthchecks.io veya GitHub Actions' 'none' 'KAPALI - kurun' $hbMsg 'settings' 'Ayarlar'
        }

        $cfg = Get-HostConfig
        $panelChk = $byName['Kontrol paneli']
        if ($panelChk) {
            <#
                Bu arayuzun KENDISI panel oldugu icin yerel olarak kesin olarak
                ayaktadir. Watchdog'in anlik goruntusu 5 dakika eski olabilir ve
                panel yeniden baslatildigi anda "surec=0" yazabilir; o zaman
                "KAPALI" (uyari) gostermek yanilticiydi. Artik:
                  - panel yerelde ayaktaysa  -> CALISIYOR
                  - oturum yoksa (SKIP)      -> IZLENMIYOR (notr)
                  - panel gercekten yoksa   -> KAPALI (uyari)
            #>
            $selfAlive = $true
            try { $selfAlive = ($null -ne [Diagnostics.Process]::GetCurrentProcess()) } catch { $selfAlive = $true }
            $panelOk = ([bool]$panelChk.ok -or $selfAlive)
            $pState = if ($panelOk) { 'ÇALIŞIYOR' } elseif ($panelChk.skipped) { 'İZLENMİYOR' } else { 'KAPALI' }
            $pLevel = if ($panelOk) { 'ok' } else { 'warn' }
            $pDetail = [string]$panelChk.detail
            if ($selfAlive -and -not [bool]$panelChk.ok) { $pDetail = $pDetail + ' | panel ayakta (watchdog anlik görüntüsü eski)' }
            Add-Conn 'Kontrol paneli' 'panel süreci (restart sonrası oturumda)' $pLevel $pState $pDetail 'panelstart' 'Paneli başlat'
        }

        $role = Get-RoleInfo
        if ($role.ClientTask) {
            foreach ($t in @($role.Targets)) {
                $tname = [string]$t
                $found = $false
                foreach ($cc in @($cj.checks)) {
                    if ([string]$cc.name -ne $tname) { continue }
                    $found = $true
                    $lvl = $(if ($cc.ok) { 'ok' } else { 'bad' })
                    $msTxt = ''
                    if ([string]$cc.detail -match '(\d+) ms') { $msTxt = 'gecikme ' + $matches[1] + ' ms' }
                    Add-Conn $role.RemoteName $tname $lvl $(if ($cc.ok) { 'ULAŞILABİLİR' } else { 'ULAŞILAMIYOR' }) $(if ($msTxt) { $msTxt } else { [string]$cc.detail }) 'log' 'Logları aç'
                }
                if (-not $found) { Add-Conn $role.RemoteName $tname 'warn' 'BİLİNMİYOR' 'istemci bir tur calismadi' 'run' 'Şimdi denetle' }
            }
            $cjLvl = $(if ($cj -and $cj.ok) { 'ok' } else { 'bad' })
            Add-Conn 'İstemci kontrol hattı' $(if ($role.HostTask) { 'bu makine (istemci + host)' } else { 'bu makine (istemci)' }) $cjLvl $(if ($cj -and $cj.ok) { 'TAMAM' } else { 'SORUN' }) $(if ($cj) { [string]$cj.summary } else { 'istemci çalışmadı' }) 'log' 'Logları aç'
        } elseif ($cj) {
            Add-Conn 'İstemci kontrol hattı' 'bu makine (host + istemci)' $(if ($cj.ok) { 'ok' } else { 'warn' }) $(if ($cj.ok) { 'TAMAM' } else { 'EK BİLGİ' }) ([string]$cj.summary) 'log' 'Logları aç'
        }
        return $rows
    } catch {
        $rows = New-Object System.Collections.ArrayList
        [void]$rows.Add([pscustomobject]@{ Name = 'Hata'; Sub = 'baglanti listesi'; StateText = 'HATA'; Measure = $_.Exception.Message; Key = ''; Action = ''; Brush = Bx 'Bad'; PillBg = Bx 'Bad'; StateFg = Bx '#1A0B0B' })
        return $rows
    }
}

function Format-ConnSubLine {
    param($Next)
    $s = $script:ConnSummary
    $line = ([string]$s.Ok + ' saglikli') + $(if ($s.Bad -gt 0) { '  |  ' + $s.Bad + ' sorunlu' } else { '' }) + $(if ($s.Info -gt 0) { '  |  ' + $s.Info + ' bilgi' } else { '' })
    if ($s.LastRun) { $line += '   -   olcumler ' + ([datetime]$s.LastRun).ToString('HH:mm:ss') + ' (' + (Format-ShortSpan ((Get-Date) - [datetime]$s.LastRun).TotalSeconds) + ' once)' }
    else { $line += '   -   olcum zamani bilinmiyor' }
    if ($script:CheckBusy) { $line += '   -   DENETLENIYOR' }
    return $line
}

function Update-ConnSub {
    param($Next)
    $w = $script:Win
    if (-not $w) { return }
    $el = El $w 'TxtConnSub'
    if (-not $el) { return }
    $el.Text = (Format-ConnSubLine $Next)
    $el.Foreground = $(if ($script:ConnSummary.Bad -gt 0) { Bx 'Warn' } else { Bx 'Muted' })
}

function Update-Connections {
    try {
        $rows = Get-Connections
        $items = @()
        $okc = 0; $badc = 0; $info = 0
        foreach ($r in $rows) {
            $items += $r
            if ($r.StateText -in @('BİLGİ', 'BİLİNMİYOR')) { $info++ }
            elseif ($r.StateText -in @('YOK', 'KAPALI', 'KAYITSIZ', 'HATA')) { $badc++ }
            else { $okc++ }
        }
        $cl = El $script:Win 'ConnList'
        $cl.ItemsSource = $items
        $cl.ItemTemplate = $script:Win.Resources['ConnRow']
        $nx = Get-NextCheck
        $script:ConnSummary = @{ Ok = $okc; Bad = $badc; Info = $info; LastRun = $(if ($nx.Known) { $nx.Last } else { $null }) }
        Update-ConnSub $nx
    } catch { Write-Trace ('baglanti yenileme hatasi: ' + $_.Exception.Message) }
}

function Update-Countdown {
    try {
        $w = $script:Win
        if (-not $w) { return }
        $txt = El $w 'TxtNext'
        if (-not $txt) { return }
        $badge = El $w 'NextBadge'
        $btn = El $w 'BtnCheck'
        if ($script:CheckBusy) {
            $el = [int]((Get-Date) - $script:CheckBusySince).TotalSeconds
            $txt.Text = 'Denetleniyor: ' + $el + ' sn'
            $txt.Foreground = Bx 'Accent'
            if ($badge) { $badge.ToolTip = 'Elle denetleme suruyor (' + $el + ' sn). Bitince baglantilar, genel durum ve bekleyen isler yenilenir.' }
            if ($btn) { $btn.Content = 'Denetleniyor... ' + $el + ' sn' }
            Update-ConnSub $null
            return
        }
        if ($btn -and ([string]$btn.Content) -ne 'Şimdi denetle') { $btn.Content = 'Şimdi denetle' }
        $n = Get-NextCheck
        $aralik = ([math]::Round([double]$n.IntervalMinutes, 1)).ToString()
        if (-not $n.Known) {
            $txt.Text = 'Otomatik: -'
            $txt.Foreground = Bx 'Muted'
            if ($badge) { $badge.ToolTip = 'Sonraki otomatik denetim bilinmiyor: last-run.json yok. Ayarlar sayfasindan "Watchdog kur" ile baslatin.' }
        } elseif ($n.RemainingSeconds -gt 0) {
            $txt.Text = 'Otomatik: ' + (Format-ShortSpan $n.RemainingSeconds) + ' (' + [int][math]::Ceiling($n.RemainingSeconds) + ' sn)'
            $txt.Foreground = Bx 'Muted'
            if ($badge) { $badge.ToolTip = 'Sonraki otomatik denetim: ' + $n.Next.ToString('HH:mm:ss') + '  (' + [int][math]::Ceiling($n.RemainingSeconds) + ' sn sonra)' + "`r`n" + 'Aralik: ' + $aralik + ' dk (' + $n.IntervalSource + ')   |   son kontrol: ' + $n.Last.ToString('HH:mm:ss') + '  (' + (Format-ShortSpan $n.AgeSeconds) + ' once, kaynak: ' + $n.Source + ')' }
        } elseif ($n.OverdueSeconds -le [math]::Max(90.0, ([double]$n.IntervalMinutes * 30.0))) {
            $txt.Text = 'Otomatik: bekleniyor (' + [int][math]::Ceiling($n.OverdueSeconds) + ' sn)'
            $txt.Foreground = Bx 'Info'
            if ($badge) { $badge.ToolTip = 'Denetim zamani geldi (' + [int][math]::Ceiling($n.OverdueSeconds) + ' sn once): zamanlanmis gorev birazdan calisir. Son kontrol: ' + $n.Last.ToString('HH:mm:ss') + '   |   aralik: ' + $aralik + ' dk (' + $n.IntervalSource + ')' }
        } else {
            $txt.Text = 'Otomatik: gecikti (' + (Format-ShortSpan $n.AgeSeconds) + ')'
            $txt.Foreground = Bx 'Warn'
            $hj = Get-Json $HostJson
            if ($badge) { $badge.ToolTip = 'Zamanlanmis gorev calismiyor olabilir: son kontrol ' + $n.Last.ToString('HH:mm:ss') + ' (' + (Format-ShortSpan $n.AgeSeconds) + ' once), beklenen aralik ' + $aralik + ' dk (' + $n.IntervalSource + '). Gorev durumu: ' + $(if ($hj) { [string]$hj.taskState } else { 'bilinmiyor' }) + '. Cozum: "Şimdi denetle" ile elle calistirin.' }
        }
        Update-ConnSub $n
    } catch { Write-Trace ('sayac yenileme hatasi: ' + $_.Exception.Message) }
}

function Invoke-ConnAction {
    param([string]$Key)
    switch ($Key) {
        'host' { Invoke-Script -Path $HostScript -Args @('-Install'); Start-Sleep 1; Update-Connections; Update-Overview; Update-Actions; Update-ActionBarColors }
        'run' { Start-ManualCheck }
        'repair' { Invoke-NetworkRepair }
        'crd' { Start-Process 'https://remotedesktop.google.com/headless' }
        'docs' { Invoke-Script -Path $HostDocs -Args @('-Force') -Wait }
        'docsforce' {
            <#
                BELGE KORUMAYI BILINCLI OLARAK ATLA. Bu, veri kaybi riski taşir; onay
                metni bunu AÇIKÇA söyler ve kullanıcıdan iki kez onay ister (OnceUse
                yerine 'Evet, kaybedebilirim' butonu). Yalnizca belge koruyucu gercekten
                engelliyorsa gosterilir (docs-block.json).
            #>
            $r = [System.Windows.MessageBox]::Show(
                'Yine de yeniden başlatılacak.' + "`n`n" +
                'KAYDEDİLMEMİŞ BELGELER KAYBOLABİLİR. Bu işlem geri alınamaz.' + "`n`n" +
                'Devam edilsin mi?',
                'Veri kaybı riski - onay gerekli', 'YesNo', 'Exclamation')
            if ($r -ne 'Yes') { return }
            $r2 = [System.Windows.MessageBox]::Show(
                'Son kez doğrulama: kaydedilmemiş değişiklikler kalıcı olarak silinecek.' + "`n" +
                'Emin misiniz?',
                'Emin misiniz?', 'YesNo', 'Stop')
            if ($r2 -ne 'Yes') { return }
            # Belge engelini kaldır ki yeniden başlatma yeniden bloklanmasın.
            try { Remove-Item -LiteralPath (Join-Path $HostData 'docs-block.json') -Force -ErrorAction SilentlyContinue } catch { }
            Announce-Reboot
            Invoke-Script -Path $HostScript -Args @('-ForceReboot') -Wait
        }
        'log' { Show-Page 'log'; Update-Log }
        'settings' { Show-Page 'settings'; Build-Settings }
        'reboot' {
            $r = [System.Windows.MessageBox]::Show('Makine yeniden baslatilsin mi? Kaydedilmemis belge varsa once kaydedilir.', 'RemoteWatchdog', 'YesNo', 'Question')
            if ($r -eq 'Yes') { Announce-Reboot; Invoke-Script -Path $HostScript -Args @('-ForceReboot') -Wait }
        }
        default { }
    }
}

function Start-ManualCheck {
    if ($script:CheckBusy) {
        [System.Windows.MessageBox]::Show(('Denetleme zaten suruyor (' + [int]((Get-Date) - $script:CheckBusySince).TotalSeconds + ' sn). Bitmesini bekleyin; kalan sure sag ustteki sayacta gorunur.'), 'RemoteWatchdog') | Out-Null
        return
    }
    $procs = New-Object System.Collections.ArrayList
    foreach ($p in @($HostScript, $ClientScript)) {
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $p + '"'))
        try { [void]$procs.Add((Start-Process -FilePath 'powershell.exe' -ArgumentList $a -WindowStyle Hidden -PassThru)) }
        catch { Write-Trace ('denetleme baslatilamadi (' + $p + '): ' + $_.Exception.Message) }
    }
    if ($procs.Count -eq 0) { [System.Windows.MessageBox]::Show('Denetleme baslatilamadi: watchdog betigi bulunamadi.', 'RemoteWatchdog') | Out-Null; return }
    $script:CheckBusy = $true
    $script:CheckBusySince = Get-Date
    $script:CheckProcs = @($procs)
    Write-Trace ('elle denetleme basladi (' + $script:CheckProcs.Count + ' surec) - arka planda, arayuz donmaz')
    Play-Sfx 'scan' | Out-Null
    Update-Countdown
}

function Test-ManualCheckRunning {
    if (-not $script:CheckBusy) { return $false }
    if (@($script:CheckProcs).Count -eq 0) { return $true }
    return (@($script:CheckProcs | Where-Object { $_.HasExited -eq $false }).Count -gt 0)
}

function Complete-ManualCheck {
    $el = [int]((Get-Date) - $script:CheckBusySince).TotalSeconds
    $script:CheckBusy = $false
    $script:CheckProcs = @()
    $script:EnumSelect = @{}
    $btn = El $script:Win 'BtnCheck'
    if ($btn) { $btn.Content = 'Şimdi denetle' }
    Resolve-CheckInterval -Force | Out-Null
    Update-Connections
    Update-Overview
    Update-Actions
    Update-ActionBarColors
    if ($script:Page -eq 'log') { Update-Log }
    Refresh-Icon
    Update-Countdown
    Write-Trace ('elle denetleme bitti (' + $el + ' sn) - baglanti/genel durum/bekleyen is/gunluk yenilendi')
    try {
        $stc = Get-StatusInfo
        if ([int]$stc.Bad -gt 0) { Speak-Text 'Denetleme bitti, sorun var.' -Sfx 'warn' } else { Speak-Text 'Denetleme bitti, her şey yolunda.' -Sfx 'ok' }
    } catch { }
}

function Show-Page {
    param([string]$Name)
    $script:Page = $Name
    foreach ($n in @('conn', 'overview', 'actions', 'settings', 'log')) {
        (El $script:Win ('Page' + $n[0].ToString().ToUpper() + $n.Substring(1))).Visibility = $(if ($n -eq $Name) { 'Visible' } else { 'Collapsed' })
    }
    foreach ($n in @('NavConn', 'NavOverview', 'NavActions', 'NavSettings', 'NavLog')) {
        $b = El $script:Win $n
        $on = ($b.Tag -eq $Name)
        $b.Foreground = $(if ($on) { Bx 'Text' } else { Bx 'Muted' })
        $b.Background = $(if ($on) { Bx '#1D2127' } else { 'Transparent' })
    }
    if ($Name -eq 'log') { Update-Log }
}

function Set-SummaryBlock {
    <#
        Ozet metnini satirlara ayirip bicimli gosterir: "Etiket: deger"
        satirlarinda etiket kalin ve soluk, ilk satir parlak, Durum satiri
        saglikliysa yesil / sorun varsa sari olur.
    #>
    param($Block, [string]$Text)
    if (-not $Block) { return }
    $Block.Inlines.Clear()
    $lines = @(([string]$Text) -split "`r?`n")
    $lineNo = 0
    foreach ($line in $lines) {
        if ($lineNo -gt 0) { [void]$Block.Inlines.Add((New-Object System.Windows.Documents.LineBreak)) }
        $label = ''
        $value = [string]$line
        if ($value -match '^([^:]{1,32}):\s*(.*)$') {
            $label = [string]$Matches[1] + ': '
            $value = [string]$Matches[2]
        }
        if ($label) {
            $lr = New-Object System.Windows.Documents.Run($label)
            $lr.FontWeight = [System.Windows.FontWeights]::SemiBold
            $lr.Foreground = Bx 'Muted'
            [void]$Block.Inlines.Add($lr)
        }
        $vr = New-Object System.Windows.Documents.Run($value)
        if ($lineNo -eq 0 -and -not $label) { $vr.Foreground = Bx 'Text' }
        if ($label -eq 'Durum: ') {
            $vr.Foreground = $(if ($value -match '(?i)sağlıklı') { Bx 'Ok' } else { Bx 'Warn' })
        }
        [void]$Block.Inlines.Add($vr)
        $lineNo++
    }
}

function Update-Overview {
    # Acilir liste secimi de bu islevi cagirir; 20 sn'lik zamanlayici ile
    # ust uste binerse iki kez calismasin (ve secim olaylari donguye girmesin).
    if ($script:UpdatingOverview) { return }
    $script:UpdatingOverview = $true
    try {
        $st = Get-StatusInfo
        $hj = $st.Host
        $cj = $st.Client
        $color = if ($null -eq $hj -and $null -eq $cj) { $script:C.Muted } elseif ($st.Bad -gt 0) { $script:C.Bad } else { $script:C.Ok }
        (El $script:Win 'StatusDot').Fill = Bx $color
        (El $script:Win 'Pill').Background = Bx '#1D2733'
        $pill = El $script:Win 'TxtPill'
        $pill.Foreground = Bx $color
        $pill.Text = $(if ($null -eq $hj -and $null -eq $cj) { 'VERI YOK' } elseif ($st.Bad -gt 0) { ([string]$st.Bad + ' SORUN') } else { 'AYAKTA' })
        $last = 'kontrol yok'
        if ($st.Age) { $last = 'son kontrol ' + [math]::Round($st.Age.TotalMinutes) + ' dk once' }
        $role = Get-RoleInfo
        (El $script:Win 'TxtSubtitle').Text = $role.RoleText + '  |  ' + $env:COMPUTERNAME + '  |  ' + $last
        (El $script:Win 'TxtRole').Text = $role.RoleText
        (El $script:Win 'TxtRole').Foreground = $(switch ($role.Role) { 'host' { Bx 'Ok' } 'client' { Bx 'Info' } 'both' { Bx 'Accent' } default { Bx 'Warn' } })
        (El $script:Win 'RoleBadge').ToolTip = $role.Tip
        $hostAvailable = Test-Path -LiteralPath $HostScript
        $rebootButton = El $script:Win 'BtnReboot'
        if ($rebootButton) {
            $rebootButton.IsEnabled = $hostAvailable
            $rebootButton.ToolTip = if ($hostAvailable) { 'Bu bilgisayarı geri sayımlı olarak yeniden başlatır. Açık belgeler önce kaydedilmeye çalışılır.' } else { 'Bu kurulumda host bileşeni yok; bu düğmeyle yeniden başlatma yapılamaz.' }
        }
        $forceButton = El $script:Win 'BtnForceNow'
        if ($forceButton) {
            $forceButton.IsEnabled = $hostAvailable
            if (-not $hostAvailable) { $forceButton.ToolTip = 'Bu kurulumda host bileşeni yok; bu düğme kullanılamaz.' }
        }
        (El $script:Win 'TxtOverviewSub').Text = $(if ($role.ClientTask -and -not $role.HostTask) { 'Izlenen uzak makine: ' + $role.RemoteName + '  (' + (@($role.Targets) -join ', ') + ')' } elseif ($hj) { [string]$hj.summary } else { 'Watchdog hic calismadi. "Watchdog kur" ile baslat.' })

        $cards = New-Object System.Collections.ArrayList
        $labels = @{
            'Internet' = 'İnternet erişimi'
            'Ag katmani' = 'Ağ katmanı (IP/DNS/HTTPS)'
            'CRD servisi' = 'Google Remote Desktop (CRD)'
            'Guc/uyku ayarlari' = 'Güç ve uyku ayarları'
            'Kontrol paneli' = 'Kontrol paneli'
        }
        $hints = @{
            'CRD servisi' = 'Kırmızıysa bu cihaz Google hesabına kayıtlı değil (host.json yok). Kayıt, bağlandığınız cihazdaki eklentiden değil, bu makinede tarayıcıdan yapılır: remotedesktop.google.com/headless -> "Set up remote access" (Brave veya Chrome; seçenek çıkmazsa Chrome kurun). Sonra kendi cihazınızda Machines -> + ile ad ve PIN girin.'
        }
        if ($hj) {
            foreach ($c in @($hj.checks)) {
                $col = if ($c.skipped) { 'Muted' } elseif ($c.ok) { 'Ok' } else { 'Bad' }
                $nm = [string]$c.name
                if ($labels.ContainsKey($nm)) { $nm = $labels[$nm] }
                $rp = [string]$c.repair
                if ($hints.ContainsKey([string]$c.name)) { $rp = $hints[[string]$c.name] }
                [void]$cards.Add([pscustomobject]@{ Title = $nm; Detail = [string]$c.detail; Repair = $rp; Brush = Bx $col })
            }
        }
        if ($cj) {
            foreach ($c in @($cj.checks)) {
                $col = if ($c.ok) { 'Ok' } else { 'Bad' }
                $nm = [string]$c.name
                if ($labels.ContainsKey($nm)) { $nm = $labels[$nm] }
                [void]$cards.Add([pscustomobject]@{ Title = ($nm + ' (istemci)'); Detail = [string]$c.detail; Repair = ''; Brush = Bx $col })
            }
        }
        $ic = El $script:Win 'Cards'
        $ic.ItemsSource = $cards
        $ic.ItemTemplate = $script:Win.Resources['StatusCard']

        # --- GÜNLÜK İSTATİSTİK ---
        # Kart, acilir listede SECILI olan raporu gosterir. Kullanici gecmis bir
        # rapor sectiginde ozet/sayilar/donem de o raporun JSON'undan okunur;
        # boylece kart ile "Raporu ac" hedefi ayni raporu anlatir.
        $dailySummary = ''
        $dailyAt = ''
        $dailyPath = ''
        if ($hj) {
            try { $dailySummary = [string]$hj.dailySummary } catch { }
            try { $dailyAt = [string]$hj.dailyReportAt } catch { }
            try { $dailyPath = [string]$hj.dailyReportPath } catch { }
        }
        $incidentCountBox = El $script:Win 'TxtDailyIncidentCount'
        $rebootCountBox = El $script:Win 'TxtDailyRebootCount'
        $dailyPeriodBox = El $script:Win 'TxtDailyStatsPeriod'
        $dailyUpdatedBox = El $script:Win 'TxtDailyStatsUpdated'
        $dailyBox = El $script:Win 'TxtDailySummary'
        $dailyTimeBox = El $script:Win 'TxtDailyReportAt'
        $dailyButton = El $script:Win 'BtnOpenDailyReport'
        $dailyCombo = El $script:Win 'CmbDailyReport'
        if ($incidentCountBox) { $incidentCountBox.Text = '—' }
        if ($rebootCountBox) { $rebootCountBox.Text = '—' }
        if ($dailyPeriodBox) { $dailyPeriodBox.Text = 'Rapor dönemi: 08:00 sonrasında hazırlanır' }
        if ($dailyUpdatedBox) { $dailyUpdatedBox.Text = 'Güncelleme: —' }
        Sync-ReportCombo -Combo $dailyCombo -Files (Get-ReportFiles 'daily') -Kind 'daily'
        $dailySelected = Get-ComboReportPath $dailyCombo
        $dailyShownPath = $dailyPath
        if ($dailySelected -and (Test-Path -LiteralPath $dailySelected)) { $dailyShownPath = $dailySelected }
        $dailyIsLatest = $true
        if ($dailySelected -and $dailyPath) {
            $dailyIsLatest = [string]::Equals($dailySelected, $dailyPath, [StringComparison]::OrdinalIgnoreCase)
        }
        $dailyReport = Get-ReportJson $dailyShownPath
        # Günlük rapor JSON'u incidentCount olarak ayrı kesinti olaylarını,
        # rebootCount olarak da doğrulanmış gerçek restartları tutar.
        if ($dailyReport) {
            if ($incidentCountBox -and $dailyReport.PSObject.Properties['incidentCount']) { $incidentCountBox.Text = [string][int]$dailyReport.incidentCount }
            if ($rebootCountBox -and $dailyReport.PSObject.Properties['rebootCount']) { $rebootCountBox.Text = [string][int]$dailyReport.rebootCount }
            if ($dailyPeriodBox -and $dailyReport.periodStart -and $dailyReport.periodEnd) {
                try {
                    $periodStart = [datetime]::Parse([string]$dailyReport.periodStart, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
                    $periodEnd = [datetime]::Parse([string]$dailyReport.periodEnd, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
                    $dailyPeriodBox.Text = 'Dönem: ' + $periodStart.ToString('dd.MM HH:mm') + ' – ' + $periodEnd.ToString('dd.MM HH:mm')
                } catch { $dailyPeriodBox.Text = $(if ($dailyIsLatest) { 'Son günlük rapor' } else { 'Seçili günlük rapor' }) }
            } elseif ($dailyPeriodBox) { $dailyPeriodBox.Text = $(if ($dailyIsLatest) { 'Son günlük rapor' } else { 'Seçili günlük rapor' }) }
            if ($dailyUpdatedBox) {
                $dailyGenerated = Format-ReportMoment $dailyReport.generated
                if ($dailyIsLatest -and $dailyAt) { $dailyUpdatedBox.Text = 'Güncelleme: ' + $dailyAt }
                elseif ($dailyGenerated) { $dailyUpdatedBox.Text = 'Güncelleme: ' + $dailyGenerated }
            }
        }
        if ($dailyBox) {
            $dailyText = ''
            if ($dailyReport -and [string]$dailyReport.summary) { $dailyText = [string]$dailyReport.summary }
            elseif ($dailyIsLatest -and $dailySummary) { $dailyText = $dailySummary }
            elseif ($dailyShownPath) { $dailyText = 'Bu rapor için özet bilgisi bulunamadı (rapor JSON eşi yok).' }
            else { $dailyText = 'İlk günlük özet, her gün saat 08:00 sonrasında otomatik hazırlanır.' }
            Set-SummaryBlock -Block $dailyBox -Text $dailyText
        }
        if ($dailyTimeBox) {
            $dailyMoment = ''
            if ($dailyReport) { $dailyMoment = Format-ReportMoment $dailyReport.generated }
            if (-not $dailyMoment) { $dailyMoment = Get-ReportDateText $dailyShownPath }
            if ($dailyIsLatest -and $dailyAt) { $dailyMoment = $dailyAt }
            if ($dailyShownPath) {
                $dailyTimeBox.Text = $(if ($dailyIsLatest) { 'Son rapor: ' } else { 'Seçili rapor: ' }) + $(if ($dailyMoment) { $dailyMoment } else { '—' })
            } else {
                $dailyTimeBox.Text = 'Henüz günlük rapor oluşturulmadı.'
            }
        }
        if ($dailyButton) {
            $dailyOpenPath = Get-SelectedReportPath $dailyCombo $dailyPath
            $dailyButton.Tag = $(if ($dailyOpenPath) { $dailyOpenPath } else { $dailyPath })
            $dailyButton.IsEnabled = [bool]$dailyOpenPath
            $dailyButton.ToolTip = $(if ($dailyOpenPath) { $dailyOpenPath } else { 'Rapor hazır olduğunda burada açılabilir.' })
        }

        # --- AYLIK İSTATİSTİK ---
        # Aylık rapor JSON'u: arıza / yeniden başlatma sayıları ve kaynak dağılımı.
        # Günlükte olduğu gibi secili rapor esastır.
        $monthlySummary = ''
        $monthlyAt = ''
        $monthlyPath = ''
        if ($hj) {
            try { $monthlySummary = [string]$hj.monthlySummary } catch { }
            try { $monthlyAt = [string]$hj.monthlyReportAt } catch { }
            try { $monthlyPath = [string]$hj.monthlyReportPath } catch { }
        }
        $mIncBox = El $script:Win 'TxtMonthlyIncidentCount'
        $mAutoBox = El $script:Win 'TxtMonthlyAutoRebootCount'
        $mManualBox = El $script:Win 'TxtMonthlyManualRebootCount'
        $mPeriodBox = El $script:Win 'TxtMonthlyStatsPeriod'
        $mUpdatedBox = El $script:Win 'TxtMonthlyStatsUpdated'
        $monthlyBox = El $script:Win 'TxtMonthlySummary'
        $monthlyTimeBox = El $script:Win 'TxtMonthlyReportAt'
        $monthlyButton = El $script:Win 'BtnOpenMonthlyReport'
        $monthlyCombo = El $script:Win 'CmbMonthlyReport'
        if ($mIncBox) { $mIncBox.Text = '—' }
        if ($mAutoBox) { $mAutoBox.Text = '—' }
        if ($mManualBox) { $mManualBox.Text = '—' }
        if ($mPeriodBox) { $mPeriodBox.Text = 'Bu ay: 08:00 sonrasında hazırlanır' }
        if ($mUpdatedBox) { $mUpdatedBox.Text = 'Güncelleme: —' }
        Sync-ReportCombo -Combo $monthlyCombo -Files (Get-ReportFiles 'monthly') -Kind 'monthly'
        $monthlySelected = Get-ComboReportPath $monthlyCombo
        $monthlyShownPath = $monthlyPath
        if ($monthlySelected -and (Test-Path -LiteralPath $monthlySelected)) { $monthlyShownPath = $monthlySelected }
        $monthlyIsLatest = $true
        if ($monthlySelected -and $monthlyPath) {
            $monthlyIsLatest = [string]::Equals($monthlySelected, $monthlyPath, [StringComparison]::OrdinalIgnoreCase)
        }
        $monthlyReport = Get-ReportJson $monthlyShownPath
        if ($monthlyReport) {
            if ($mIncBox -and $monthlyReport.PSObject.Properties['incidentCount']) { $mIncBox.Text = [string][int]$monthlyReport.incidentCount }
            if ($mAutoBox -and $monthlyReport.PSObject.Properties['autoRebootCount']) { $mAutoBox.Text = [string][int]$monthlyReport.autoRebootCount }
            if ($mManualBox -and $monthlyReport.PSObject.Properties['manualRebootCount']) { $mManualBox.Text = [string][int]$monthlyReport.manualRebootCount }
            if ($mPeriodBox -and $monthlyReport.month) { $mPeriodBox.Text = $(if ($monthlyIsLatest) { 'Bu ay: ' } else { 'Dönem: ' }) + [string]$monthlyReport.month }
            if ($mUpdatedBox) {
                $monthlyGenerated = Format-ReportMoment $monthlyReport.generated
                if ($monthlyIsLatest -and $monthlyAt) { $mUpdatedBox.Text = 'Güncelleme: ' + $monthlyAt }
                elseif ($monthlyGenerated) { $mUpdatedBox.Text = 'Güncelleme: ' + $monthlyGenerated }
            }
        }
        if ($monthlyBox) {
            $monthlyText = ''
            if ($monthlyReport -and [string]$monthlyReport.summary) { $monthlyText = [string]$monthlyReport.summary }
            elseif ($monthlyIsLatest -and $monthlySummary) { $monthlyText = $monthlySummary }
            elseif ($monthlyShownPath) { $monthlyText = 'Bu rapor için özet bilgisi bulunamadı (rapor JSON eşi yok).' }
            else { $monthlyText = 'İlk aylık istatistik, ayın başından itibaren otomatik hazırlanır.' }
            Set-SummaryBlock -Block $monthlyBox -Text $monthlyText
        }
        if ($monthlyTimeBox) {
            $monthlyMoment = ''
            if ($monthlyReport) { $monthlyMoment = Format-ReportMoment $monthlyReport.generated }
            if (-not $monthlyMoment) { $monthlyMoment = Get-ReportDateText $monthlyShownPath }
            if ($monthlyIsLatest -and $monthlyAt) { $monthlyMoment = $monthlyAt }
            if ($monthlyShownPath) {
                $monthlyTimeBox.Text = $(if ($monthlyIsLatest) { 'Son rapor: ' } else { 'Seçili rapor: ' }) + $(if ($monthlyMoment) { $monthlyMoment } else { '—' })
            } else {
                $monthlyTimeBox.Text = 'Henüz aylık istatistik raporu oluşturulmadı.'
            }
        }
        if ($monthlyButton) {
            $monthlyOpenPath = Get-SelectedReportPath $monthlyCombo $monthlyPath
            $monthlyButton.Tag = $(if ($monthlyOpenPath) { $monthlyOpenPath } else { $monthlyPath })
            $monthlyButton.IsEnabled = [bool]$monthlyOpenPath
            $monthlyButton.ToolTip = $(if ($monthlyOpenPath) { $monthlyOpenPath } else { 'Rapor hazır olduğunda burada açılabilir.' })
        }

        $env = New-Object System.Collections.ArrayList
        if ($hj) {
            [void]$env.Add('Son kontrol                 : ' + $hj.generated)
            [void]$env.Add('Çalışma süresi              : ' + [math]::Round([double]$hj.uptimeMinutes / 60, 1) + ' saat')
            [void]$env.Add('Genel IP adresi             : ' + $(if ($hj.publicIp) { $hj.publicIp } else { '?' }))
            [void]$env.Add('Görev                       : ' + $hj.taskState + $(if ($hj.taskInstalled) { '' } else { '  (kurulu değil)' }))
            [void]$env.Add('Zorla kapatma aralığı       : ' + $(if ($hj.inBlackout) { 'AKTİF - zorla kapatma uygulanabilir' } else { 'etkin değil - yalnızca bilgilendirme' }))
            [void]$env.Add('Tatil                       : ' + $(if ($hj.isHoliday) { 'evet' } else { 'hayır' }) + '  (mod: ' + $hj.config.holidayMode + ')')
            [void]$env.Add('Yeniden başlatma politikası : ' + $hj.config.restartPolicy + '  |  zorla kapatma ' + $hj.config.blackoutStart + ':00-' + $hj.config.blackoutEnd + ':00  |  tam gün: ' + ((@($hj.config.blackoutFullDays)) -join ','))
            [void]$env.Add('Daima zorla kapatma        : ' + $(if ($hj.config.forceRestartAlways) { 'AÇIK' } else { 'kapalı' }) + $(if ($hj.config.forceRestartUntil) { '  (' + $hj.config.forceRestartUntil + ')' } else { '' }))
            [void]$env.Add('Ardışık hata               : ' + $hj.state.consecutiveFailures + '  |  ağ onarım kademesi: ' + $hj.state.netRepairRung)
            [void]$env.Add('Tatil listesi               : ' + ((@($hj.config.holidays)) -join ', '))
            $nx = Get-NextCheck
            if ($nx.Known) { [void]$env.Add('Sonraki denetim             : ' + $nx.Next.ToString('HH:mm:ss') + '  (kalan ' + [int][math]::Ceiling($nx.RemainingSeconds) + ' sn, aralık ' + ([math]::Round([double]$nx.IntervalMinutes, 1)) + ' dk - ' + $nx.IntervalSource + ')') }
            else { [void]$env.Add('Sonraki denetim             : bilinmiyor (son çalışma verisi yok)') }
        } else { [void]$env.Add('Son çalışma verisi bulunamadı: ' + $HostJson) }
        (El $script:Win 'TxtEnv').Text = ($env -join "`n")

        # Blackout: ayar acik mi + su an aktif mi ayri gosterilir ("kapali" belirsizligi olmasin)
        $cfgH = Get-HostConfig
        $boOn = $true
        if (Test-RwConfigKey $cfgH 'BlackoutEnabled') { $boOn = [bool]$cfgH['BlackoutEnabled'] }
        $bs = 18; $be = 8
        if ($hj -and $hj.config) {
            if ($hj.config.PSObject.Properties.Name -contains 'blackoutStart') { $bs = $hj.config.blackoutStart }
            if ($hj.config.PSObject.Properties.Name -contains 'blackoutEnd') { $be = $hj.config.blackoutEnd }
        }
        $haftaSonu = ''
        if ($hj -and $hj.config -and @($hj.config.blackoutFullDays).Count) { $haftaSonu = ' · hafta sonu tam gün' }
        $boTxt = if (-not $boOn) { 'Zorla kapatma aralığı: devre dışı' }
        elseif ($hj -and $hj.inBlackout) { 'Zorla kapatma aralığı: etkin · şu an AKTİF (' + $bs + ':00→' + $be + ':00)' }
        else { 'Zorla kapatma aralığı: etkin · şu an yok (' + $bs + ':00→' + $be + ':00)' + $haftaSonu + ')' }
        (El $script:Win 'TxtBlackout').Text = $boTxt
        (El $script:Win 'TxtBlackout').ToolTip = 'Bu aralıkta zorla kapatma ve yeniden başlatma uygulanabilir. "Şu an AKTİF/yok" bilgisi geçerli zamanı gösterir.'
        $stSide = Get-WatchdogTaskState
        (El $script:Win 'TxtTaskState').Text = [string]$stSide.Short
        (El $script:Win 'TxtTaskState').ToolTip = [string]$stSide.Text
        $up = '-'
        if ($hj) {
            $up = ([math]::Round(([double]$hj.uptimeMinutes) / 60.0, 1)).ToString() + ' sa'
            $bootTxt = ''
            try { $bootTxt = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime.ToString('dd.MM HH:mm') } catch { }
            if ($bootTxt) { $up += ' (açılış ' + $bootTxt + ')' }
        }
        (El $script:Win 'TxtUptime').Text = 'Çalışma süresi: ' + $up

        try { Update-ActionBarColors } catch { Write-Trace ('genel durum renk guncelleme hatasi: ' + $_.Exception.Message) }
    } catch { Write-Trace ('genel durum yenileme hatasi: ' + $_.Exception.Message) }
    finally { $script:UpdatingOverview = $false }
}

function Update-Actions {
    try {
        $list = Get-Actions
        $col = @{ ok = $script:C.Ok; warn = $script:C.Warn; bad = $script:C.Bad; info = $script:C.Muted }
        $items = @()
        foreach ($a in $list) {
            $items += [pscustomobject]@{ Title = [string]$a.Title; Detail = [string]$a.Detail; Action = [string]$a.Action; Key = [string]$a.Key; Brush = Bx $col[[string]$a.Level] }
        }
        $al = El $script:Win 'ActionList'
        $al.ItemsSource = $items
        $al.ItemTemplate = $script:Win.Resources['ActionRow']

        (El $script:Win 'TxtActionsSub').Text = (@($list | Where-Object { $_.Level -ne 'ok' }).Count.ToString() + ' is bekliyor')

        try { Update-ActionBarColors } catch { Write-Trace ('islem renk guncelleme hatasi: ' + $_.Exception.Message) }
    } catch { Write-Trace ('islem yenileme hatasi: ' + $_.Exception.Message) }
}

function Update-TaskCache {
    # Gorev durumu 60 sn cache'leniyor. Durumu DEGISTIREN bir islemden sonra bu cache
    # gecersiz kalmazsa dugmeler ve metin eski durumu gosterir (kullanici islem yapmis
    # olmasina ragmen buton ayni durumda kalir, defalarca basar).
    $script:TaskCache = $null
    $script:TaskCacheUntil = (Get-Date).AddSeconds(-1)
}
function Get-WatchdogTaskState {
    <#  Gorev gorunur durumda dogrudan sorgulanir; gorunmezse sozlesme katmani (JSON) karar verir. #>
    if ((Get-Date) -lt $script:TaskCacheUntil) {
        $task = $script:TaskCache
    } else {
        $task = $null
        try { $task = Get-ScheduledTask -TaskName 'RemoteHostWatchdog' -ErrorAction SilentlyContinue } catch { }
        $script:TaskCache = $task
        $script:TaskCacheUntil = (Get-Date).AddSeconds(60)
    }
    return (Get-StatusTaskState -Status (Get-Json $HostJson) -VisibleTask $task)
}
function Update-ActionBarColors {
    if (-not $script:ActionButtons) { return }
    $st = Get-WatchdogTaskState
    $installed = $st.Installed
    # Daha once $running HIC tanimlanmadiydi: asagida stop/run butonlarinin ikisi de
    # bunu kullaniyordu, yani "durdur" butonu kalici pasif, "calistir" butonu kalici
    # acik kaliyordu. Get-StatusTaskState zaten .Running donuyor.
    $running = $st.Running
    $visible = $st.Visible
    $disabled = $st.Disabled
    $statusText = $st.Text
    $statusColor = $st.Color
    if ($script:TaskStatusText) {
        $script:TaskStatusText.Text = $statusText
        $script:TaskStatusText.Foreground = Bx $statusColor
    }
    $top = $script:Win.FindName('TxtSettingsStatus')
    if ($top) {
        $top.Text = $statusText
        $top.Foreground = Bx $statusColor
    }
    foreach ($bb in $script:ActionButtons) {
        $k = [string]$bb.Tag
        if ($k -eq 'install') {
            # Devre disi birakilmis gorev de "kurulu" sayilir ama yeniden kurulum
            # makul bir cikis yoludur; bu yuzden pasiflestirme kosulu daraltildi.
            if ($installed -and -not $disabled) {
                $bb.Background = Bx 'Ok'
                $bb.Foreground = Bx '#0B1220'
                $bb.BorderBrush = Bx 'Ok'
                $bb.Opacity = 0.55
                $bb.IsEnabled = $false
                $bb.ToolTip = 'Watchdog zaten kurulu ve çalışıyor. Bu düğme pasif durumdadır.'
            } else {
                $bb.Background = Bx 'Bad'
                $bb.Foreground = Bx '#1A0B0B'
                $bb.BorderBrush = Bx 'Bad'
                $bb.Opacity = 1
                $bb.IsEnabled = $true
                $bb.ToolTip = $(if ($installed) { 'Görev DEVRE DIŞI bırakılmış. Yeniden kurmak onu tekrar açar.' } else { 'Watchdog kurulu değil. Bu düğmeye basarak Install-Host.ps1 çalıştırılır.' })
            }
        } elseif ($k -eq 'uninstall') {
            if ($installed) {
                $bb.Background = Bx 'Card2'
                $bb.Foreground = Bx 'Text'
                $bb.BorderBrush = Bx 'Line'
                $bb.Opacity = 1
                $bb.IsEnabled = $true
                $bb.ToolTip = 'Watchdog görevini kaldırır (izleme ve otomatik onarım durur).'
            } else {
                $bb.Background = Bx 'Card2'
                $bb.Foreground = Bx 'Muted'
                $bb.BorderBrush = Bx 'Line'
                $bb.Opacity = 0.55
                $bb.IsEnabled = $false
                $bb.ToolTip = 'Kaldırılacak görev yok.'
            }
        } elseif ($k -eq 'stoptask') {
            # IKI YONLU DUGME. Daha once yalnizca Disable-ScheduledTask vardi ve
            # Enable-ScheduledTask hic cagrilmadi: kullanici bir kez basip gorevi
            # kalici olarak kapattiginda panelden acilacak yol kalmiyordu ("Kur"
            # butonu pasif, "calistir" butonu devre disi gorevde hatali).
            # Artik gorunur ve DEVRE DISI DEGILSE durdurur, DEVRE DISI ISE acar.
            # Gorunur olmayan (yoneticisiz) panelde pasif kalir: bu islem gorevi adiyla
            # degistirir ve sessizce basarisiz olurdu.
            if (-not $installed -or -not $visible) {
                $bb.Background = Bx 'Card2'
                $bb.Foreground = Bx 'Muted'
                $bb.BorderBrush = Bx 'Line'
                $bb.Opacity = 0.55
                $bb.IsEnabled = $false
                $bb.Content = 'Zamanlanmis gorevi durdur'
                $bb.ToolTip = $(if (-not $installed) { 'Durdurulacak görev yok.' } else { 'Görev bu panelden görünmüyor (SYSTEM görevi). Yönetici yetkisiyle açılmalı.' })
            } elseif ($disabled) {
                $bb.Background = Bx 'Ok'
                $bb.Foreground = Bx '#0B1220'
                $bb.BorderBrush = Bx 'Ok'
                $bb.Opacity = 1
                $bb.IsEnabled = $true
                $bb.Content = 'Gorevi yeniden ac'
                $bb.ToolTip = 'Görev DEVRE DIŞI bırakılmış. Bu düğmeye basarak tekrar etkinleştirir.'
            } else {
                $bb.Background = Bx 'Warn'
                $bb.Foreground = Bx '#1A1206'
                $bb.BorderBrush = Bx 'Warn'
                $bb.Opacity = 1
                $bb.IsEnabled = $true
                $bb.Content = 'Zamanlanmis gorevi durdur'
                $bb.ToolTip = 'Görevi devre dışı bırakır (izleme ve otomatik onarım durur). Aynı düğme tekrar açar.'
            }
        } elseif ($k -eq 'runtask') {
            if ($installed -and $visible -and -not $disabled -and -not $running) {
                $bb.Background = Bx 'Ok'
                $bb.Foreground = Bx '#0B1220'
                $bb.BorderBrush = Bx 'Ok'
                $bb.Opacity = 1
                $bb.IsEnabled = $true
                $bb.ToolTip = 'Kontrol döngüsünü şimdi başlatır.'
            } else {
                $bb.Background = Bx 'Card2'
                $bb.Foreground = Bx 'Muted'
                $bb.BorderBrush = Bx 'Line'
                $bb.Opacity = 0.55
                $bb.IsEnabled = $false
                $bb.ToolTip = $(if (-not $installed) { 'Çalıştırılacak görev yok.' } elseif (-not $visible) { 'Görev bu panelden görünmüyor (SYSTEM görevi).' } elseif ($disabled) { 'Görev DEVRE DIŞI; önce "Gorevi yeniden ac" düğmesini kullanın.' } else { 'Görev zaten çalışıyor (veri taze).' })
            }
        } else {
            $bb.Background = Bx 'Card2'
            $bb.Foreground = Bx 'Text'
            $bb.BorderBrush = Bx 'Line'
            $bb.IsEnabled = $true
        }
    }
}

function Get-LogLineColor {
    <#
        Gunluk renk kurali (host konsol ile ayni):
          yesil   = stabil durum    ([CHECK] TAMAM)
          kirmizi = hata / sorun    ([WARN], [ALERT], [ERROR], [CHECK] SORUN)
          mavi    = bilgilendirme   ([INFO], [CHECK] ATLANDI)
    #>
    param([string]$Line)
    $t = [string]$Line
    if ($t -match '\[(WARN|ALERT|ERROR|FAIL)\]') { return [System.Windows.Media.Brushes]::IndianRed }
    if ($t -match '\[CHECK\]\s+SORUN') { return [System.Windows.Media.Brushes]::IndianRed }
    if ($t -match '\[CHECK\]\s+TAMAM') { return [System.Windows.Media.Brushes]::MediumSeaGreen }
    if ($t -match '\[(INFO|CHECK)\]') { return [System.Windows.Media.Brushes]::CornflowerBlue }
    if ($t -match '=====') { return [System.Windows.Media.Brushes]::LightGray }
    return [System.Windows.Media.Brushes]::Gainsboro
}

function Set-LogText {
    <#  Renkli gunlugu RichTextBox'a yazar (satir satir, kelime kelime degil). #>
    param([string[]]$Lines)
    $tb = El $script:Win 'TxtLog'
    if (-not $tb) { return }
    try {
        $tb.Document.Blocks.Clear()
        foreach ($l in @($Lines)) {
            $p = New-Object System.Windows.Documents.Paragraph
            $r = New-Object System.Windows.Documents.Run([string]$l)
            $r.Foreground = Get-LogLineColor $l
            $p.Inlines.Add($r)
            $tb.Document.Blocks.Add($p) | Out-Null
        }
        $tb.ScrollToEnd()
    } catch { Write-Trace ('renkli gunluk yazilamadi: ' + $_.Exception.Message) }
}

function Get-LogText {
    $tb = El $script:Win 'TxtLog'
    if (-not $tb) { return '' }
    try { return ([System.Windows.Documents.TextRange]::new($tb.Document.ContentStart, $tb.Document.ContentEnd)).Text } catch { return '' }
}

function Update-Log {
    <#  Host + istemci gunlukleri TEK listede, zaman damgasi sirali birlestirilir (blok blok degil). #>
    $entries = New-Object System.Collections.ArrayList
    $sources = @(
        @{ Path = $HostLog; Tag = 'host' },
        @{ Path = $ClientLog; Tag = 'istemci' }
    )
    $counts = @{}
    foreach ($src in $sources) {
        if (-not (Test-Path -LiteralPath $src.Path)) { continue }
        $lastTs = [datetime]::MinValue
        $seq = 0
        foreach ($l in @(Get-Content -LiteralPath $src.Path -Tail 300 -ErrorAction SilentlyContinue)) {
            $txt = [string]$l
            $ts = $lastTs
            if ($txt -match '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') {
                try { $ts = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) } catch { $ts = $lastTs }
            }
            if ($ts -gt $lastTs) { $lastTs = $ts }
            [void]$entries.Add([pscustomobject]@{ Ts = $ts; Tag = $src.Tag; Seq = $seq; Text = $txt })
            $seq++
        }
        $counts[$src.Tag] = $seq
    }
    $lines = New-Object System.Collections.ArrayList
    if ($entries.Count -eq 0) {
        [void]$lines.Add('(log dosyasi yok)')
    } else {
        $sorted = @($entries | Sort-Object -Property Ts, Tag, Seq)
        $cap = 400
        $start = [math]::Max(0, $sorted.Count - $cap)
        $shown = @($sorted[$start..($sorted.Count - 1)])
        [void]$lines.Add(('===== ' + (Get-Date).ToString('dd.MM.yyyy HH:mm:ss') + '  |  zaman sıralı birleşik görünüm  |  ' + $shown.Count + ' satır' +
            $(if ($start -gt 0) { ' (son ' + $cap + ')' } else { '' }) +
            '  |  host=' + [int]$counts['host'] + ' istemci=' + [int]$counts['istemci'] + ' ====='))
        foreach ($e in $shown) { [void]$lines.Add('[' + $e.Tag + '] ' + $e.Text) }
    }
    Set-LogText -Lines $lines
}



function Read-ConfigFile {
    param([string]$Path)
    $obj = [ordered]@{}
    if (Test-Path -LiteralPath $Path) {
        try {
            $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $raw.PSObject.Properties) { $obj[$p.Name] = $p.Value }
        } catch { }
    }
    # Gizli alanlari COZ (DPAPI): hem host hem client config'i bu yoldan gecer.
    $null = Unprotect-RwSecretInObject -Obj $obj
    return $obj
}

function Write-ConfigFile {
    param([string]$Path, $Values)
    $obj = Read-ConfigFile $Path
    foreach ($k in $Values.Keys) { $obj[$k] = $Values[$k] }
    if (-not (Test-Path -LiteralPath (Split-Path -Parent $Path))) { New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null }
    # GIZLI: yazmadan once sifrele (bkz. lib\Common.ps1).
    $null = Protect-RwSecretInObject -Obj $obj
    $obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Get-ClientDefaults {
    return [ordered]@{
        Targets = @(); RemoteName = ''; RdpFile = ''; BrowserUrl = 'https://remotedesktop.google.com'
        LaunchOnRecover = $true; KeepAliveMinutes = 0
        TelegramToken = ''; TelegramChatId = ''; HeartbeatUrl = ''; AlertRepeatHours = 3
        LogGunDays = 14; LogDosyaMB = 2
    }
}

function Get-CurrentValues {
    $host_ = Read-ConfigFile $HostConfig
    $client_ = Read-ConfigFile $ClientConfig
    $hDefaults = Get-HostConfig
    $cDefaults = Get-ClientDefaults
    $out = [ordered]@{}
    foreach ($d in $script:Defs) {
        if (-not $d.Key) { continue }
        $isClient = ($d.Target -eq 'client')
        $src = $(if ($isClient) { $client_ } else { $host_ })
        $v = $null
        if ($src.Contains($d.Key)) { $v = $src[$d.Key] }
        elseif ($isClient) { $v = $cDefaults[$d.Key] }
        else { $v = $hDefaults[$d.Key] }
        if ($null -eq $v) { $v = '' }
        $out[$d.Key + $(if ($isClient) { '|client' } else { '' })] = $v
    }
    return $out
}

function ConvertTo-DayNames {
    param($Val)
    $map = @{ 0 = 'Paz'; 1 = 'Pzt'; 2 = 'Sal'; 3 = 'Car'; 4 = 'Per'; 5 = 'Cum'; 6 = 'Cmt' }
    $out = @()
    foreach ($v in @($Val)) {
        if ($null -eq $v) { continue }
        $t = ([string]$v).Trim()
        if ($t -eq '') { continue }
        if ($t -match '^\d+$') { $out += $map[[int]$t] } else { $out += $t }
    }
    return @($out)
}

function New-Segmented {
    param([string[]]$Options, [string]$Selected, [string]$Key)
    if ($null -eq $script:EnumSelect) { $script:EnumSelect = @{} }
    # Gecersiz config degeri (ornegin elle bozulmus "always " veya eski bir secenek)
    # arayuzde secili gorunmuyordu ve kaydederken oldugu gibi geri yaziliyordu.
    $gecerli = @($Options | ForEach-Object { [string]$_ })
    if ([string]::IsNullOrWhiteSpace($Selected) -or ($gecerli -notcontains [string]$Selected)) {
        if ($gecerli.Count -gt 0) { $Selected = $gecerli[0] }
    }
    $script:EnumSelect[$Key] = $Selected
    $store = $script:EnumSelect
    $p = New-Object System.Windows.Controls.StackPanel
    $p.Orientation = 'Horizontal'
    $buttons = New-Object System.Collections.ArrayList
    foreach ($o in $Options) {
        $b = New-Object System.Windows.Controls.Button
        $b.Content = [string]$o
        $b.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
        $b.Padding = New-Object System.Windows.Thickness(14, 6, 14, 6)
        $b.Cursor = [System.Windows.Input.Cursors]::Hand
        $b.FontSize = 12
        $style = $script:Win.TryFindResource('Btn')
        if ($style) { $b.Style = $style }
        $opt = [string]$o
        $kk = [string]$Key
        $grpRef = $p
        $b.add_Click({
                param($s, $e)
                try {
                    $store[$kk] = $opt
                    $grp = $null
                    if ($s -and $s.Source) { $grp = $s.Source }
                    if (-not $grp) { $grp = $grpRef }
                    if ($grp) {
                        foreach ($x in @($grp.Children)) {
                            if (-not ($x -is [System.Windows.Controls.Button])) { continue }
                            if ([string]$x.Content -eq $opt) {
                                $x.Background = Bx 'Accent'
                                $x.Foreground = Bx '#0B1220'
                                $x.BorderBrush = Bx 'Accent'
                            } else {
                                $x.Background = Bx 'Card2'
                                $x.Foreground = Bx 'Muted'
                                $x.BorderBrush = Bx 'Line'
                            }
                        }
                    }
                } catch { Write-Trace ('seçim grubu hatası: ' + $_.Exception.Message) }
            }.GetNewClosure())
        [void]$buttons.Add($b)
        [void]$p.Children.Add($b)
    }
    foreach ($b in $buttons) {
        if ([string]$b.Content -eq [string]$Selected) {
            $b.Background = Bx 'Accent'
            $b.Foreground = Bx '#0B1220'
            $b.BorderBrush = Bx 'Accent'
        } else {
            $b.Background = Bx 'Card2'
            $b.Foreground = Bx 'Muted'
            $b.BorderBrush = Bx 'Line'
        }
    }
    $p.ToolTip = 'enum|' + $Key
    return $p
}

function New-SettingRow {
    param([string]$Title, $Control)
    $dp = New-Object System.Windows.Controls.DockPanel
    $dp.Margin = New-Object System.Windows.Thickness(0, 0, 0, 11)
    $dp.LastChildFill = $true
    $lbl = New-Object System.Windows.Controls.TextBlock
    $lbl.Text = $Title
    $lbl.Foreground = Bx 'Text'
    $lbl.FontSize = 12.5
    $lbl.VerticalAlignment = 'Center'
    $lbl.TextWrapping = 'Wrap'
    $lbl.Width = 250
    $lbl.Margin = New-Object System.Windows.Thickness(0, 0, 14, 0)
    [void]$dp.Children.Add($lbl)
    $Control.VerticalAlignment = 'Center'
    [void]$dp.Children.Add($Control)
    return $dp
}

function Build-Settings {
    try {
        $cur = Get-CurrentValues
        $panel = El $script:Win 'SettingsPanel'
        $panel.Children.Clear()
        # AYAR ARAMA: kutu bos degilse yalnizca eslesen ayarlar (ve basliklari) gosterilir.
        $filtre = ''
        try { $fbox = El $script:Win 'TxtSettingsFilter'; if ($fbox) { $filtre = ([string]$fbox.Text).Trim().ToLowerInvariant() } } catch { }
        $first = $true
        $sayilan = 0
        $toplam = 0
        $defs = @($script:Defs)
        <#  Eslesme: baslik VEYA anahtar VEYA bolum adi icinde arama. Bolum basligi,
            altindaki EN AZ BIR ayar eslesiyorsa da gosterilir; aksi halde sonuclar
            hangi gruba ait oldugu anlasilmadan geliyordu. #>
        $bolumGoster = @{}
        if ($filtre) {
            $aktifBolum = -1
            for ($i = 0; $i -lt $defs.Count; $i++) {
                $d = $defs[$i]
                if ($d.Type -eq 'section') { $aktifBolum = $i; $bolumGoster[$i] = $false; continue }
                $hay = (([string]$d.Title) + ' ' + ([string]$d.Key) + ' ' + ([string]$d.Sec)).ToLowerInvariant()
                if ($hay -like ('*' + $filtre + '*') -and $aktifBolum -ge 0) { $bolumGoster[$aktifBolum] = $true }
            }
        }
        for ($i = 0; $i -lt $defs.Count; $i++) {
            $d = $defs[$i]
            if ($d.Type -ne 'section' -and $d.Type -ne 'actions') { $toplam++ }
            if ($filtre) {
                $hay = (([string]$d.Title) + ' ' + ([string]$d.Key) + ' ' + ([string]$d.Sec)).ToLowerInvariant()
                $uyum = $hay -like ('*' + $filtre + '*')
                if ($d.Type -eq 'section') {
                    if (-not $uyum -and -not $bolumGoster[$i]) { $first = $true; continue }
                } elseif (-not $uyum) { continue }
            }
            if ($d.Type -eq 'section') {
                $hdr = New-Object System.Windows.Controls.TextBlock
                $hdr.Text = [string]$d.Sec
                $hdr.Foreground = Bx 'Accent'
                $hdr.FontSize = 11
                $hdr.FontWeight = 'SemiBold'
                $hdr.Margin = New-Object System.Windows.Thickness(0, $(if ($first) { 0 } else { 20 }), 0, 10)
                [void]$panel.Children.Add($hdr)
                $first = $false
                continue
            }
            if ($d.Type -eq 'actions') {
                $wrap = New-Object System.Windows.Controls.Border
                $style = $script:Win.TryFindResource('CardStyle')
                if ($style) { $wrap.Style = $style }
                Add-ActionBar -Container $wrap
                $wrap.Margin = New-Object System.Windows.Thickness(0, 8, 0, 0)
                [void]$panel.Children.Add($wrap)
                continue
            }
            $ck = [string]$d.Key + $(if ($d.Target -eq 'client') { '|client' } else { '' })
            $val = $cur[$ck]
            $ctrl = $null
            switch ($d.Type) {
                'bool' { $ctrl = New-Toggle -On ([bool]$val); $ctrl.ToolTip = $ck }
                'enum' { $ctrl = New-Segmented -Options $d.Options -Selected ([string]$val) -Key $ck }
                'int' { $ctrl = New-TextBox -Width 130; $ctrl.Text = [string]$val; $ctrl.ToolTip = $ck }
                'text' { $ctrl = New-TextBox -Width 300; $ctrl.Text = [string]$val; $ctrl.ToolTip = $ck }
                'datetime' {
                    $ctrl = New-TextBox -Width 200
                    $t = ''
                    if ($val) { try { $t = ([datetime]::Parse([string]$val)).ToString('yyyy-MM-dd HH:mm') } catch { $t = '' } }
                    $ctrl.Text = $t
                    $ctrl.ToolTip = $ck
                }
                'lines' { $ctrl = New-TextBox -Multi -Width 430 -Height 66 -Text ((@($val)) -join "`n"); $ctrl.ToolTip = $ck }
                'csv' { $ctrl = New-TextBox -Width 300; $ctrl.Text = ((@($val)) -join ', '); $ctrl.ToolTip = $ck }
                'days' {
                    $p = New-Object System.Windows.Controls.StackPanel
                    $p.Orientation = 'Horizontal'
                    $names = ConvertTo-DayNames $val
                    foreach ($day in @('Pzt', 'Sal', 'Car', 'Per', 'Cum', 'Cmt', 'Paz')) {
                        $on = $names -contains $day
                        $t = New-Toggle -Label $day -On $on
                        $t.Width = 50
                        $t.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
                        $t.ToolTip = 'days|' + $ck + '|' + $day
                        [void]$p.Children.Add($t)
                    }
                    $ctrl = $p
                }
            }
            [void]$panel.Children.Add((New-SettingRow -Title ([string]$d.Title) -Control $ctrl))
            $sayilan++
        }
        <#  Filtre ozeti: kac ayar gosteriliyor / toplam. Arama kutusu bosken butun
            ayarlar listelenir; doluyken yalnizca eslesenler. #>
        try {
            $fbox2 = El $script:Win 'TxtSettingsFilterInfo'
            if ($fbox2) {
                if ($filtre) {
                    if ($sayilan -eq 0) {
                        $fbox2.Text = ('"' + $filtre + '" için eşleşen ayar yok. Aramayı temizleyip tüm ayarları görebilirsiniz.')
                        $fbox2.Foreground = Bx 'Warn'
                    } else {
                        $fbox2.Text = ('"' + $filtre + '" için ' + $sayilan + ' / ' + $toplam + ' ayar gösteriliyor.')
                        $fbox2.Foreground = Bx 'Muted'
                    }
                } else {
                    $fbox2.Text = ($toplam + ' ayar. Aramak için yukarıya yazın (ör. telegram, blackout, RDP, ses).')
                    $fbox2.Foreground = Bx 'Muted'
                }
            }
        } catch { }
    } catch {
        Write-Trace ('Build-Settings hata: ' + $_.Exception.Message)
        [System.Windows.MessageBox]::Show('Ayarlar yuklenirken hata olustu: ' + $_.Exception.Message, 'RemoteWatchdog') | Out-Null
    }
}

function Add-ActionBar {
    param($Container)
    $p = New-Object System.Windows.Controls.StackPanel
    $p.Orientation = 'Vertical'
    $status = New-Object System.Windows.Controls.TextBlock
    $status.Name = 'TaskStatusText'
    $status.Text = 'Gorev durumu: yukleniyor...'
    $status.Foreground = Bx 'Muted'
    $status.FontSize = 12
    $status.Margin = New-Object System.Windows.Thickness(0, 0, 0, 10)
    $p.Children.Add($status)
    $r1 = New-Object System.Windows.Controls.StackPanel
    $r1.Orientation = 'Horizontal'
    $r1.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $mk = {
        param([string]$Text, [string]$Key, [switch]$Danger)
        $b = New-Object System.Windows.Controls.Button
        $b.Content = $Text
        $b.Tag = $Key
        $b.Margin = New-Object System.Windows.Thickness(0, 0, 8, 0)
        $b.Padding = New-Object System.Windows.Thickness(14, 7, 14, 7)
        $b.Cursor = [System.Windows.Input.Cursors]::Hand
        $b.FontSize = 12.5
        $style = $script:Win.TryFindResource($(if ($Danger) { 'BtnDanger' } else { 'Btn' }))
        if ($style) { $b.Style = $style }
        $b.Background = Bx 'Card2'
        $b.Foreground = Bx 'Text'
        $b.BorderBrush = Bx 'Line'
        $b.BorderThickness = New-Object System.Windows.Thickness(1)
        return $b
    }
    $b1 = & $mk 'Watchdog kur' 'install'
    $b2 = & $mk 'Watchdog kaldir' 'uninstall'
    $b3 = & $mk 'Zamanlanmis gorevi durdur' 'stoptask'
    $b4 = & $mk 'Gorevi hemen calistir' 'runtask'
    $b5 = & $mk 'Teshis raporu uret' 'diag'
    $r1.Children.Add($b1); $r1.Children.Add($b2); $r1.Children.Add($b3); $r1.Children.Add($b4); $r1.Children.Add($b5)
    $p.Children.Add($r1)
    $r2 = New-Object System.Windows.Controls.StackPanel
    $r2.Orientation = 'Horizontal'
    $r2.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $b6 = & $mk 'Telegram test mesaji' 'testalert'
    $b7 = & $mk 'Sayaclari sifirla' 'resetstate'
    $b8 = & $mk 'Loglari temizle' 'clearlog'
    $b9 = & $mk 'config.json ac' 'openconfig'
    $b10 = & $mk 'Simdi zorla kapat + restart' 'forcereboot'
    $r2.Children.Add($b6); $r2.Children.Add($b7); $r2.Children.Add($b8); $r2.Children.Add($b9); $r2.Children.Add($b10)
    $p.Children.Add($r2)
    $script:ActionButtons = @($b1, $b2, $b3, $b4, $b5, $b6, $b7, $b8, $b9, $b10)
    $script:TaskStatusText = $status
    foreach ($bb in $script:ActionButtons) {
        $bkey = [string]$bb.Tag
        $bb.add_Click({ Invoke-SettingsAction $bkey }.GetNewClosure())
    }
    $Container.Child = $p
    try { Update-ActionBarColors } catch { Write-Trace ('action bar renk guncelleme hatasi: ' + $_.Exception.Message) }
}

function Invoke-SettingsAction {
    param([string]$Key)
    if (-not $script:ActionLog) { $script:ActionLog = @() }
    $script:ActionLog += $Key
    Write-Trace ('islem calistirildi: ' + $Key)
    switch ($Key) {
        'install' {
            Play-Sfx 'online' | Out-Null
            # Aralik argumanini da gonder: -Install parametre varsayilani 5 dk idi ve
            # panelde secilen kontrol araligi (orn. 30 dk) her yeniden kurulumda
            # sessizce 5'e donuyordu.
            $iv = [int](Get-HostConfig).IntervalMinutes
            $ivArgs = @()
            if ($iv -ge 1 -and $iv -le 240) { $ivArgs = @('-IntervalMinutes', [string]$iv) }
            Invoke-Script -Path $HostScript -Args (@('-Install') + $ivArgs)
            [System.Windows.MessageBox]::Show('Kurulum baslatildi (yonetici onayi gerekebilir). Kurulum bitince "Watchdog kur" dugmesi etkinlesir.', 'RemoteWatchdog') | Out-Null
        }
        'uninstall' {
            if ([System.Windows.MessageBox]::Show('Watchdog zamanlanmis gorevleri kaldirilsin mi?', 'RemoteWatchdog', 'YesNo', 'Question') -eq 'Yes') { Invoke-Script -Path $HostScript -Args @('-Uninstall') -Wait }
        }
        'stoptask' {
            # IKI YONLU: aciksa devre disi birak, devre disiysa ac.
            # ONCEDEN yalnizca Disable vardi; Enable-ScheduledTask hic cagrilmadi ve
            # "calistir" dugmesi devre disi gorevde zorunlu olarak basarisiz oldugu icin
            # kullanici gorevi bir kez kapattiginda panelden acilacak yol kalmiyordu.
            $cur = Get-WatchdogTaskState
            if (-not $cur.Visible) {
                [System.Windows.MessageBox]::Show('Bu gorev bu panelden gorunmuyor (SYSTEM gorevi). Islemi yapmak icin yonetici yetkisiyle calisan paneli kullanin.', 'RemoteWatchdog', 'OK', 'Warning') | Out-Null
                break
            }
            try {
                if ($cur.Disabled) {
                    Enable-ScheduledTask -TaskName 'RemoteHostWatchdog' -ErrorAction Stop | Out-Null
                    Write-Trace 'gorev yeniden etkinlestirildi'
                } else {
                    $r = [System.Windows.MessageBox]::Show('Zamanlanmis gorev DEVRE DISI birakilacak. Kontrol, alarm ve otomatik onarim durur. Ayni dugmeye tekrar basinca geri acilir.', 'RemoteWatchdog', 'YesNo', 'Warning')
                    if ($r -ne 'Yes') { break }
                    Disable-ScheduledTask -TaskName 'RemoteHostWatchdog' -ErrorAction Stop | Out-Null
                    Write-Trace 'gorev devre disi birakildi'
                }
                Update-TaskCache
            } catch { [System.Windows.MessageBox]::Show('Gorev durumu degistirilemedi: ' + $_.Exception.Message, 'RemoteWatchdog', 'OK', 'Error') | Out-Null }
        }
        'runtask' {
            $cur = Get-WatchdogTaskState
            if (-not $cur.Visible) {
                [System.Windows.MessageBox]::Show('Bu gorev bu panelden gorunmuyor (SYSTEM gorevi). Islemi yapmak icin yonetici yetkisiyle calisan paneli kullanin.', 'RemoteWatchdog', 'OK', 'Warning') | Out-Null
                break
            }
            if ($cur.Disabled) {
                [System.Windows.MessageBox]::Show('Gorev DEVRE DISI birakilmis. Once "Gorevi yeniden ac" dugmesini kullanin.', 'RemoteWatchdog', 'OK', 'Warning') | Out-Null
                break
            }
            # Hata ONCEDEN -ErrorAction SilentlyContinue ile yutuluyordu: devre disi gorevde
            # veya yetki yokken dugmeye basmak hicbir sey yapmiyordu, kullanici da bilmiyordu.
            try {
                Start-ScheduledTask -TaskName 'RemoteHostWatchdog' -ErrorAction Stop
                Write-Trace 'gorev hemen baslatildi'
                Update-TaskCache
                Start-Sleep 1
                Update-Connections
                Update-Overview
            } catch { [System.Windows.MessageBox]::Show('Gorev baslatilamadi: ' + $_.Exception.Message, 'RemoteWatchdog', 'OK', 'Error') | Out-Null }
        }
        'diag' { $script:DiagProc = Start-Process powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $HostDiag + '"')) -WindowStyle Hidden -PassThru }
        'testalert' {
            $cfg = Get-HostConfig
            Play-Sfx 'alert' | Out-Null
            $msg = 'RemoteWatchdog test bildirimi - ' + $env:COMPUTERNAME + ' - ' + (Get-Date).ToString('HH:mm:ss')
            if (-not $cfg.TelegramToken) { [System.Windows.MessageBox]::Show('Telegram token ayarli degil.', 'RemoteWatchdog') | Out-Null; break }
            $uri = 'https://api.telegram.org/bot' + $cfg.TelegramToken + '/sendMessage'
            $body = @{ chat_id = $cfg.TelegramChatId; text = $msg }
            Start-Job -ScriptBlock { Invoke-RestMethod -Method Post -Uri $using:uri -Body $using:body -TimeoutSec 15 } | Out-Null
            [System.Windows.MessageBox]::Show('Test mesaji arka planda gonderiliyor.', 'RemoteWatchdog') | Out-Null
        }
        'resetstate' {
            Remove-Item -LiteralPath (Join-Path $HostData 'host-state.json') -Force -ErrorAction SilentlyContinue
            (El $script:Win 'TxtSaved').Text = 'Sayaçlar sıfırlandı: ' + (Get-Date).ToString('HH:mm:ss')
        }
        'clearlog' {
            if ([System.Windows.MessageBox]::Show('Log dosyalari silinsin mi?', 'RemoteWatchdog', 'YesNo', 'Question') -eq 'Yes') {
                foreach ($f in @($HostLog, (Join-Path $HostData 'tray.log'), (Join-Path $HostData 'panel.log'), $ClientLog)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
                Update-Log
            }
        }
        'openconfig' { if (Test-Path -LiteralPath $HostConfig) { Start-Process notepad.exe $HostConfig } }
        'forcereboot' {
            $r = [System.Windows.MessageBox]::Show('Daima zorla kapatma ACILIR ve makine yeniden baslatilir. Kaydedilmemis belge varsa once kaydedilir. Devam edilsin mi?', 'RemoteWatchdog', 'YesNo', 'Warning')
            if ($r -eq 'Yes') { Write-ConfigFile -Path $HostConfig -Values @{ ForceRestartAlways = $true }; Announce-Reboot; Invoke-Script -Path $HostScript -Args @('-ForceReboot') -Wait }
        }
        default { }
    }
    # Her durum degistiren islemden sonra cache'i dusur: 60 sn bayat veriyle buton
    # renkleri yanlis gosteriyordu.
    if ($Key -eq 'install' -or $Key -eq 'uninstall' -or $Key -eq 'stoptask' -or $Key -eq 'runtask') { try { Update-TaskCache } catch { } }
    try { Update-ActionBarColors } catch { Write-Trace ('ayarlar eylemi sonrasi renk guncelleme hatasi: ' + $_.Exception.Message) }
}

function Save-Settings {
    param([switch]$Quiet)
    try {
        $hostVals = [ordered]@{}
        $clientVals = [ordered]@{}
        $daysVals = @{}
        $csvVals = @{}
        $clientDaysVals = @{}
        $clientCsvVals = @{}
        $hatalar = New-Object System.Collections.ArrayList
        $eskiInterval = $null
        try { $eskiInterval = [int](Get-HostConfig).IntervalMinutes } catch { }
        foreach ($ctrl in (Find-AllControls $script:Win)) {
            $key = $ctrl.ToolTip
            if ($key -isnot [string] -or $key -eq '') { continue }
            if ($key.StartsWith('enum|')) {
                $ek = $key.Substring(5)
                if ($script:EnumSelect -and $script:EnumSelect.ContainsKey($ek)) {
                    $isClientEnum = $ek.EndsWith('|client')
                    $ckEnum = $(if ($isClientEnum) { $ek.Substring(0, $ek.Length - 7) } else { $ek })
                    $defEnum = $script:Defs | Where-Object { $_.Key -eq $ckEnum -and $_.Type -eq 'enum' -and (($_.Target -eq 'client') -eq $isClientEnum) } | Select-Object -First 1
                    $sec = [string]$script:EnumSelect[$ek]
                    $secenekler = @()
                    if ($defEnum) { $secenekler = @($defEnum.Options | ForEach-Object { [string]$_ }) }
                    if ($secenekler.Count -gt 0 -and $secenekler -notcontains $sec) {
                        Write-Trace ('gecersiz enum degeri duzeltildi: ' + $ckEnum + ' = ' + $sec)
                        $sec = $secenekler[0]
                        $script:EnumSelect[$ek] = $sec
                    }
                    if ($isClientEnum) { $clientVals[$ckEnum] = $sec } else { $hostVals[$ckEnum] = $sec }
                }
                continue
            }
            if ($key.StartsWith('days|')) {
                # ToolTip bicimi: days|Key|Gun  (host)  veya  days|Key|client|Gun  (istemci).
                $parts = $key.Split('|')
                if ($parts.Count -ge 3) {
                    $isClientDays = ($parts.Count -ge 4 -and [string]$parts[2] -eq 'client')
                    $dk = [string]$parts[1]
                    $gun = $(if ($isClientDays) { [string]$parts[3] } else { [string]$parts[2] })
                    $hedef = $(if ($isClientDays) { $clientDaysVals } else { $daysVals })
                    if (-not $hedef.ContainsKey($dk)) { $hedef[$dk] = @() }
                    if ([bool]$ctrl.Tag) { $hedef[$dk] = @($hedef[$dk] + $gun) }
                }
                continue
            }
            $ck = $key
            $isClient = $ck.EndsWith('|client')
            if ($isClient) { $ck = $ck.Substring(0, $ck.Length - 7) }
            $def = $script:Defs | Where-Object { $_.Key -eq $ck -and $_.Type -ne 'section' -and $_.Type -ne 'actions' -and (($_.Target -eq 'client') -eq $isClient) } | Select-Object -First 1
            if (-not $def) { continue }
            $val = $null
            switch ($def.Type) {
                'bool' { $val = [bool]$ctrl.Tag }
                'int' {
                    $n = 0
                    if (-not [int]::TryParse(([string]$ctrl.Text).Trim(), [ref]$n)) {
                        [void]$hatalar.Add(([string]$def.Title) + ' (tam sayı olmalı)')
                    } else {
                        $min = $def.Min; $max = $def.Max
                        if (($null -ne $min -and $n -lt [int]$min) -or ($null -ne $max -and $n -gt [int]$max)) {
                            $sinir = ''
                            if ($null -ne $min -and $null -ne $max) { $sinir = [string]$min + '-' + [string]$max }
                            elseif ($null -ne $min) { $sinir = [string]$min + ' veya üzeri' }
                            else { $sinir = [string]$max + ' veya altı' }
                            [void]$hatalar.Add(([string]$def.Title) + ' (' + $sinir + ')')
                        } else { $val = $n }
                    }
                }
                'text' { $val = ([string]$ctrl.Text).Trim() }
                'datetime' {
                    $t = ([string]$ctrl.Text).Trim()
                    if ($t -eq '') { $val = '' } else {
                        $d = [datetime]::MinValue
                        if ([datetime]::TryParse($t, [ref]$d)) { $val = $d.ToString('yyyy-MM-ddTHH:mm:ss') }
                        else { [void]$hatalar.Add(([string]$def.Title) + ' (tarih/saat biçimi geçersiz)') }
                    }
                }
                'lines' { $val = @((([string]$ctrl.Text) -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
                'csv' {
                    $liste = @((([string]$ctrl.Text) -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                    if ($isClient) { $clientCsvVals[$ck] = $liste } else { $csvVals[$ck] = $liste }
                }
            }
            if ($null -eq $val) { continue }
            if ($isClient) { $clientVals[$ck] = $val } else { $hostVals[$ck] = $val }
        }
        if ($hatalar.Count -gt 0) {
            $ozet = ($hatalar -join '; ')
            (El $script:Win 'TxtSaved').Text = 'Kaydedilmedi: ' + $ozet
            Write-Trace ('ayarlar kaydedilmedi: ' + $ozet)
            if (-not $Quiet) {
                $satirlar = (@($hatalar | ForEach-Object { '• ' + $_ }) -join [Environment]::NewLine)
                [System.Windows.MessageBox]::Show(('Ayarlar kaydedilmedi. Şu alanları düzeltin:' + [Environment]::NewLine + [Environment]::NewLine + $satirlar), 'RemoteWatchdog', 'OK', 'Warning') | Out-Null
            }
            return
        }
        foreach ($k in $daysVals.Keys) { $hostVals[$k] = @($daysVals[$k]) }
        foreach ($k in $clientDaysVals.Keys) { $clientVals[$k] = @($clientDaysVals[$k]) }
        foreach ($k in $csvVals.Keys) { $hostVals[$k] = $csvVals[$k] }
        foreach ($k in $clientCsvVals.Keys) { $clientVals[$k] = $clientCsvVals[$k] }
        $yeniInterval = $null
        if ($hostVals.Contains('IntervalMinutes')) { $yeniInterval = [int]$hostVals['IntervalMinutes'] }
        $aralikDegisti = ($null -ne $yeniInterval -and $null -ne $eskiInterval -and $yeniInterval -ne [int]$eskiInterval)
        Write-ConfigFile -Path $HostConfig -Values $hostVals
        if ($clientVals.Count -gt 0) { Write-ConfigFile -Path $ClientConfig -Values $clientVals }
        (El $script:Win 'TxtSaved').Text = 'Kaydedildi: ' + (Get-Date).ToString('HH:mm:ss') + '  (' + $hostVals.Count + ' host + ' + $clientVals.Count + ' istemci)'
        try { Resolve-CheckInterval -Force | Out-Null } catch { }
        # Ses anahtarlari Ayarlar sayfasindan degistiyse panel yeniden baslatilmadan gecerli olsun.
        try { Sync-AudioRuntime } catch { Write-Trace ('ses anahtarlari uygulanamadi: ' + $_.Exception.Message) }
        if (-not $Quiet) {
            $triggered = $false
            foreach ($tn in @('RemoteHostWatchdogUser', 'RemoteHostWatchdog')) {
                try { Start-ScheduledTask -TaskName $tn -ErrorAction Stop; $triggered = $true; break } catch { }
            }
            if ($triggered) {
                if ($aralikDegisti) { (El $script:Win 'TxtSaved').Text += ' — watchdog tetiklendi; yeni kontrol aralığı ilk döngüde göreve uygulanacak' }
                else { (El $script:Win 'TxtSaved').Text += ' — watchdog tetiklendi, yeni ayarlar hemen uygulaniyor' }
            } else {
                (El $script:Win 'TxtSaved').Text += ' — gorev calismiyor, siradaki dongude gecerli'
            }
            Write-Trace ('ayarlar kaydedildi, watchdog tetikleme: ' + $triggered)
            # Tetikleme durumu degistirdi; 60 sn'lik cache dusurulmazsa butonlar eski
            # durumu gosterir ve kullanici ayarin uygulanmadigini sanir.
            try { Update-TaskCache } catch { }
        }
        if (-not $Quiet) {
            $ekBilgi = $(if ($aralikDegisti) { ' Kontrol aralığı ilk döngüde zamanlanmış göreve uygulanacak.' } else { '' })
            [System.Windows.MessageBox]::Show('Ayarlar kaydedildi: ' + $hostVals.Count + ' host + ' + $clientVals.Count + ' istemci ayari.' + $ekBilgi, 'RemoteWatchdog') | Out-Null
        }
    } catch {
        (El $script:Win 'TxtSaved').Text = 'Hata: ' + $_.Exception.Message
        if (-not $Quiet) { [System.Windows.MessageBox]::Show('Ayarlar kaydedilemedi: ' + $_.Exception.Message, 'RemoteWatchdog') | Out-Null }
        Write-Trace ('ayarlar kaydetme hatasi: ' + $_.Exception.Message)
    }
}

function Find-AllControls {
    param($Root)
    $out = New-Object System.Collections.ArrayList
    $seen = New-Object System.Collections.ArrayList
    function Walk {
        param($c)
        if ($null -eq $c) { return }
        if ($seen.Contains($c)) { return }
        [void]$seen.Add($c)
        $kids = @()
        try {
            if ($c -is [System.Windows.Controls.Panel]) { $kids = @($c.Children) }
            elseif ($c -is [System.Windows.Controls.ContentControl]) { $kids = @($c.Content) }
            elseif ($c -is [System.Windows.Controls.Decorator]) { $kids = @($c.Child) }
            elseif ($c -is [System.Windows.Controls.ItemsControl]) { $kids = @($c.Items) }
        } catch { }
        foreach ($ch in $kids) {
            if ($null -eq $ch) { continue }
            if ($ch -is [System.Windows.UIElement] -or $ch -is [System.Windows.Media.Visual]) { [void]$out.Add($ch) }
            Walk $ch
        }
    }
    Walk $Root
    return $out
}

function Find-ByTag { param($Root, [string]$Tag) foreach ($c in (Find-AllControls $Root)) { if ($c.Tag -is [string] -and $c.Tag -eq $Tag) { return $c } } return $null }

function Refresh-Icon {
    $st = Get-StatusInfo
    $color = if ($null -eq $st.Host -and $null -eq $st.Client) { [System.Drawing.Color]::Gray } elseif ($st.Bad -gt 0) { [System.Drawing.Color]::Firebrick } else { [System.Drawing.Color]::ForestGreen }
    if ($null -eq $script:LastColor -or $script:LastColor.ToArgb() -ne $color.ToArgb()) {
        if (-not ('IconNative' -as [type])) {
            Add-Type -Name IconNative -Namespace Native -MemberDefinition '[DllImport("user32.dll")] public static extern bool DestroyIcon(IntPtr h);'
        }
        $bmp = New-Object System.Drawing.Bitmap(16, 16)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.SmoothingMode = 'AntiAlias'
        $g.Clear([System.Drawing.Color]::Transparent)
        $br = New-Object System.Drawing.SolidBrush($color)
        $g.FillEllipse($br, 1, 1, 14, 14)
        $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 1.5)
        $g.DrawEllipse($pen, 1, 1, 14, 14)
        $g.Dispose(); $br.Dispose(); $pen.Dispose()
        $hIcon = $bmp.GetHicon()
        $bmp.Dispose()
        $ico = [System.Drawing.Icon]::FromHandle($hIcon)
        $oldIcon = $script:Icon.Icon
        $script:Icon.Icon = $ico
        if ($oldIcon) { try { $oldIcon.Dispose() } catch { } }
        if ($script:HIcon -ne [IntPtr]::Zero) { try { [void][Native.IconNative]::DestroyIcon($script:HIcon) } catch { } }
        $script:HIcon = $hIcon
        $script:LastColor = $color
    }
    $state = '' + $(if ($st.Host) { $st.Host.ok } else { 'yok' }) + '|' + $(if ($st.Client) { $st.Client.ok } else { 'yok' })
    if ($state -ne $script:LastState) {
        $wasHealthy = ($script:LastState -eq 'True|True' -or $script:LastState -eq 'True|yok' -or $script:LastState -eq 'yok|True')
        $script:LastState = $state
        if ($st.Host) {
            if ($st.Bad -gt 0) {
                $bad = @($st.Host.checks | Where-Object { -not $_.ok } | ForEach-Object { $_.name }) -join ', '
                Show-Balloon 'Uzak makine sorunlu' $bad 'Warning' -Critical:(-not $wasHealthy)
            } else {
                Show-Balloon 'Uzak makine ayakta' 'Tüm kontroller tamam.' 'Info'
            }
        }
    }
}

function Show-Balloon {
    param([string]$Title, [string]$Text, [System.Windows.Forms.ToolTipIcon]$Icon = 'Info', [switch]$Force, [switch]$Critical, [switch]$Always)
    $mode = $script:BalloonMode
    if ($NoBalloon) { return }
    if (-not $Always) {
        if ($mode -eq 'off') { return }
        if ($mode -eq 'critical' -and -not $Critical) { return }
        if ($script:Silent -and -not $Force) { return }
    }
    try {
        $script:Icon.BalloonTipTitle = $Title
        $script:Icon.BalloonTipText = $Text
        $script:Icon.BalloonTipIcon = $Icon
        $script:Icon.ShowBalloonTip(7000)
    } catch { Write-Trace ('balloon gosterilemedi: ' + $_.Exception.Message) }
}

function Get-PythonExe {
    if ($script:PyExe) { return $script:PyExe }
    $script:PyExe = ''
    try { $script:PyExe = (Get-Command python.exe -ErrorAction Stop | Select-Object -First 1).Source } catch { }
    return $script:PyExe
}

function Test-EdgeTts {
    <# edge-tts (dogal Turkce KADIN ses) kurulu mu; sonuc onbellege alinir. #>
    if ($null -ne $script:EdgeOk) { return [bool]$script:EdgeOk }
    $script:EdgeOk = $false
    $py = Get-PythonExe
    if (-not $py) { Write-Trace 'python bulunamadi; Turkce SAPI sesine donuluyor'; return $false }
    try {
        & $py -c 'import edge_tts' 2>&1 | Out-Null
        $script:EdgeOk = ($LASTEXITCODE -eq 0)
    } catch { }
    if (-not $script:EdgeOk) { Write-Trace 'edge-tts yok (python -m pip install --user edge-tts); Turkce SAPI sesine donuluyor' }
    return [bool]$script:EdgeOk
}

function Test-RecentRebootAnnounce {
    <#
        Ayni restart olayi icin anonsun son 2 dakika icinde verilip verilmedigini soyler.
        Host geri sayimi genelde 10-60 sn oldugu icin 2 dk pencere, erken kapanma ile
        yeni bir gercek olayi birbirinden ayirir.
    #>
    param([int]$Seconds = 120)
    if (-not $script:RebootAnnouncedAt) { return $false }
    try { return (((Get-Date) - $script:RebootAnnouncedAt).TotalSeconds -lt $Seconds) } catch { return $false }
}

function Announce-Reboot {
    <#
        Restart anonsu: konusur VE dosyaya yazar (restart paneli de oldurdugu icin anons
        kaybolmasin; yeni panel acilinda Speak-PendingVoice okuyup konusur).
        Ayni olay icin ikinci kez cagrilirsa (host gecisi + modal + pending) tekrar etmez.
    #>
    param([switch]$NoPending, [switch]$Force)
    $txt = 'Sistem yeniden başlatılıyor.'
    if (-not $Force -and (Test-RecentRebootAnnounce)) {
        Write-Trace 'restart anonsu 2 dk icinde zaten verildi; tekrar edilmedi'
        return
    }
    <#  Host geri sayacli restart icin reboot-pending.json biraktiysa anonsu MODAL yapar
        (sebep + kalan sure + iptal). Burada ayrica konusmak ayni olayi ikinci kez duyurur. #>
    if (-not $Force -and (Test-Path -LiteralPath $RebootPendingFile)) {
        Write-Trace 'restart bildirimi modal tarafindan anons edilecek; gecis anonsu atlandi'
        return
    }
    $script:RebootAnnouncedAt = Get-Date
    <#  Host'un ayrintili pending anonsu (voiceKey'li) varsa EZME: modal/pending yolu onu
        onbellekten okuyabilsin. Yalnizca taze bir restart anonsu yoksa kendimiz yazariz. #>
    $birak = $false
    if (-not $NoPending) {
        $pf = Join-Path $HostData 'pending-voice.json'
        if (Test-Path -LiteralPath $pf) {
            try {
                $pj = Get-Content -LiteralPath $pf -Raw -Encoding UTF8 | ConvertFrom-Json
                if ([string]$pj.sfx -eq 'reboot' -and $pj.at) {
                    $yas = ((Get-Date) - [datetime]::Parse([string]$pj.at, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).TotalMinutes
                    if ($yas -ge 0 -and $yas -lt 5) { $birak = $true }
                }
            } catch { }
        }
        if (-not $birak) { Save-PendingVoice -Text $txt -Sfx 'reboot' }
    }
    $script:LastSpokenKey = $txt
    $script:LastSpokenAt = Get-Date
    Speak-Text $txt -Sfx 'reboot'
}

function Save-PendingVoice {
    <#
        Restart anonsu icin: metin dosyaya yazilir. Restart paneli de oldurdugu icin anons
        kaybolur; yeni panel acilinda dosyadan okunup konusulur (30 dk'dan eskiyse birakilir).
    #>
    param([string]$Text, [string]$Sfx = 'reboot')
    try {
        if (-not (Test-Path -LiteralPath $HostData)) { New-Item -ItemType Directory -Force -Path $HostData | Out-Null }
        ([ordered]@{ text = [string]$Text; sfx = [string]$Sfx; at = (Get-Date).ToString('o') } | ConvertTo-Json) |
            Set-Content -LiteralPath (Join-Path $HostData 'pending-voice.json') -Encoding UTF8
    } catch { Write-Trace ('bekleyen anons yazilamadi: ' + $_.Exception.Message) }
}

function Resolve-VoiceKeyFallback {
    <#
        Bir anahtar icin onbellekte dosya YOKSA ayni aileden var olan ilk klip.
        Neden: host geri sayim suresini ayardan gonderir (10/30/45/60 sn), onbellekte ise
        yalnizca 60/30/10 klipleri uretilmistir. Anahtar denk gelmezse anons internetsiz
        makinede sessizce kayboluyordu (edge-tts calismaz, Turkce SAPI yok). Bu yedek,
        "anons her zaman duyulur" garantisini verir.
    #>
    param([string]$Key)
    if (-not $Key) { return '' }
    $aileler = @{
        reboot60    = @('reboot60', 'reboot30', 'reboot10', 'rebootplan')
        reboot30    = @('reboot30', 'reboot10', 'reboot60', 'rebootplan')
        reboot10    = @('reboot10', 'reboot30', 'reboot60', 'rebootplan')
        reminder    = @('reminder', 'reminder2', 'reboot30', 'rebootplan')
        rebootcancel = @('rebootcancel2', 'rebootcancel', 'rebootskip', 'ok')
        netdown     = @('netdown1', 'netdown2', 'checkbad')
    }
    $sira = $aileler[$Key]
    if (-not $sira) { return '' }
    foreach ($k in $sira) {
        try { if (Test-Path -LiteralPath (Join-Path $script:VoiceCacheDir ($k + '.mp3'))) { return $k } } catch { }
    }
    return ''
}

function Speak-PendingVoice {
    <#
        Panel acilinda/calisirken bekleyen anonslari konusur ve dosyalari siler.
        pending-voice.json  : restart ve genel anonslar
        pending-repair.json : anlik ag sorunu anonsu (ayri dosya; restart anonsu bunu EZMESIN diye)
        TEKRAR BASTIRMA: ayni anons 2 dk icinde ikinci kez konusulmaz. Host tarafi ayni
        metni 10 dk icinde yeniden yazmiyor; bu ikinci koruma, dosya yarim kalmis/elle
        yazilmis kaldiginda konusma kuyrugunun dolmasini engeller. Surec 2 dakikadir ki
        ag flapping'inde (kop-duzel-kop) kullanici ikinci kesintiyi de duysun.
    #>
    foreach ($pair in @(
            @{ File = 'pending-voice.json'; Etiket = 'restart' },
            @{ File = 'pending-repair.json'; Etiket = 'ag sorunu' })) {
        $f = Join-Path $HostData $pair.File
        if (-not (Test-Path -LiteralPath $f)) { continue }
        $j = $null
        try { $j = Get-Json $f } catch { }
        Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
        if (-not $j -or -not $j.text) { continue }
        $ageMin = 999
        try { $ageMin = ((Get-Date) - [datetime]::Parse([string]$j.at, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).TotalMinutes } catch { }
        if ($ageMin -gt 30) { Write-Trace ('bekleyen ' + $pair.Etiket + ' anonsu cok eski (' + [int]$ageMin + ' dk), konusulmadi'); continue }
        $vk = [string]$j.voiceKey
        $sfx = [string]$j.sfx
        $anahtar = $(if ($vk) { $vk } else { [string]$j.text })
        if ($script:LastSpokenKey -eq $anahtar -and $script:LastSpokenAt -and (((Get-Date) - $script:LastSpokenAt).TotalMinutes -lt 2)) {
            Write-Trace ('ayni anons 2 dk icinde konusuldu, tekrar edilmedi: ' + $j.text)
            continue
        }
        <#
            AYNI RESTART OLAYI TEK ANONS: modal veya gecis anonsu az once konustuysa
            host'un bekleyen restart anonsu ikinci kez okunmaz (canli log: 22:51:48 modal,
            22:51:55 bekleyen anons). Sfx de boylece iki kez calmiyor.
        #>
        $isReboot = ($pair.Etiket -eq 'restart' -or $sfx -eq 'reboot')
        if ($isReboot -and (Test-RecentRebootAnnounce)) {
            Write-Trace ('restart anonsu 2 dk icinde verildi; bekleyen ' + $pair.Etiket + ' anonsu tekrar edilmedi')
            continue
        }
        Write-Trace ('bekleyen ' + $pair.Etiket + ' anonsu konusuluyor: ' + $j.text)
        $script:LastSpokenKey = $anahtar
        $script:LastSpokenAt = Get-Date
        if ($isReboot) { $script:RebootAnnouncedAt = Get-Date }
        # Onbellek yolu Speak-Text'i atladigi icin sesli anons anahtarini BURADA da uygula;
        # aksi halde SesliBildirim kapaliyken bekleyen onbellek anonsu yine konusuyordu.
        $voiceOn = [bool]$script:VoiceOn
        try { if ((Get-HostConfig).SesliBildirim -eq $false) { $voiceOn = $false } } catch { }
        # voiceKey: metin kismi dinamik oldugu icin (ornegin "Eksik: IP,DNS") onbellekteki
        # kadin sesli dosyayi DOGRudan bu anahtarla caliyoruz. Sfx burada verilir; onbellek
        # isabetinde Speak-Text'e hic girilmedigi icin efekt ONCEDEN kayboluyordu.
        if ($vk -and $voiceOn) {
            if ($script:SpeechBusy) {
                # Konusma suruyor: anahtari kuyruga tasimaliyiz, yoksa metin eslesmesine
                # duser ve (internetsizken) edge-tts'a giderdi. Dosya yoksa aile yedegini dene.
                if (-not (Test-Path -LiteralPath (Join-Path $script:VoiceCacheDir ($vk + '.mp3')))) { $vk = Resolve-VoiceKeyFallback $vk }
            } else {
                if (Speak-CachedVoice -Key $vk -Sfx $sfx -Force) { continue }
                # Tam anahtar yoksa aile yedegi (reboot60 -> reboot30 -> ...); o da yoksa metin eslesmesi
                $yedeK = Resolve-VoiceKeyFallback $vk
                if ($yedeK) {
                    if (Speak-CachedVoice -Key $yedeK -Sfx $sfx -Force) { continue }
                }
                $vk = ''
            }
        }
        Speak-Text -Text ([string]$j.text) -Sfx $sfx -Force -CacheKey $vk
    }
}

function Stop-Speech {
    if ($script:SpeechTimer) { try { $script:SpeechTimer.Stop() } catch { } }
    if ($script:SpeechPlayer) { try { $script:SpeechPlayer.Stop(); $script:SpeechPlayer.Close() } catch { } }
    if ($script:SpeechProc) { try { if (-not $script:SpeechProc.HasExited) { $script:SpeechProc.Kill() } } catch { } }
    foreach ($f in @($script:SpeechMp3, $script:SpeechTxt)) { if ($f) { try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch { } } }
    $script:SpeechPlayer = $null
    $script:SpeechProc = $null
    $script:SpeechMp3 = ''
    $script:SpeechTxt = ''
    $script:SpeechText = ''
    $script:SpeechEngine = ''
    $script:SpeechBusy = $false
    Show-NextQueued
}

function Add-SpeechQueue {
    <#
        Konusma sirasinda gelen olayi KUYRUGA alir (ses kaybolmaz).
        Ayni metin arka arkaya geliyorsa tekilleştirilir (spam olmaz), kuyruk 8 ile sınırlıdır.
        Sfx/Force da tasinir: efekt, anons GERCEKTEN basladiginda calar (sira beklerken degil).
    #>
    param([string]$Text, [int]$Volume = 100, [string]$CacheKey = '', [string]$Sfx = '', [switch]$Force)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    foreach ($q in $script:SpeechQueue) { if ($q.Text -eq $Text) { return $false } }
    [void]$script:SpeechQueue.Add([pscustomobject]@{ Text = [string]$Text; Volume = $Volume; CacheKey = [string]$CacheKey; Sfx = [string]$Sfx; Force = [bool]$Force; At = (Get-Date) })
    while ($script:SpeechQueue.Count -gt 8) { $script:SpeechQueue.RemoveAt(0) }
    Write-Trace ('anons kuyruga alindi (' + $script:SpeechQueue.Count + ' bekliyor): ' + $Text)
    return $true
}

function Show-NextQueued {
    <#  Konusma bittiğinde sıradaki anonsu okur; kuyruk yoksa çıkar. #>
    if ($script:SpeechBusy) { return }
    if ($script:SpeechQueue.Count -eq 0) { return }
    $item = $script:SpeechQueue[0]
    $script:SpeechQueue.RemoveAt(0)
    Start-Sleep -Milliseconds 250
    Speak-Text -Text $item.Text -Volume $item.Volume -CacheKey ([string]$item.CacheKey) -Sfx ([string]$item.Sfx) -Force:([bool]$item.Force)
}

function Start-SpeechPoller {
    <# Anons dosyasi hazir olana kadar 200 ms'de bir bakar; arayuz bloklanmaz. #>
    if (-not $script:SpeechTimer) {
        $script:SpeechTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:SpeechTimer.Add_Tick({ Update-SpeechPlayback })
    }
    $script:SpeechTimer.Interval = [TimeSpan]::FromMilliseconds(200)
    $script:SpeechTimer.Stop()
    $script:SpeechTimer.Start()
}

function Update-SpeechPlayback {
    <#
        Uretici sureci bitince dosyayi acar ve calar. Dosya hic uretilemezse Turkce SAPI'ya duser
        (yoksa susar). Boylece bozuk/engelli motor sessizce yutmaz.
    #>
    if (-not $script:SpeechBusy) { if ($script:SpeechTimer) { $script:SpeechTimer.Stop() }; return }
    $late = ((Get-Date) -gt $script:SpeechDeadline)
    $procDone = $true
    if ($script:SpeechProc) { try { $procDone = $script:SpeechProc.HasExited } catch { $procDone = $true } }
    $f = $script:SpeechMp3
    $hasFile = $false
    if ($f) { try { $hasFile = (Test-Path -LiteralPath $f) -and ((Get-Item -LiteralPath $f).Length -gt 0) } catch { $hasFile = $false } }

    if (-not $script:SpeechPlayer) {
        if ($hasFile -and $procDone) {
            try {
                $pl = New-Object System.Windows.Media.MediaPlayer
                $pl.Open([uri]$f)
                $pl.Play()
                $script:SpeechPlayer = $pl
                Write-Trace ('anons: ' + $script:SpeechText + ' (' + $script:SpeechEngine + ')')
            } catch { Write-Trace ('anons dosyasi calinamadi: ' + $_.Exception.Message); Stop-Speech; return }
            return
        }
        if (($script:SpeechProc -and $procDone -and -not $hasFile) -or $late) {
            $t = $script:SpeechText
            $eng = $script:SpeechEngine
            Stop-Speech
            if ($t) {
                Write-Trace ('konusma motoru ses uretemedi (' + $eng + '); Turkce SAPI denenecek')
                Speak-SapiText -Text $t
            }
        }
        return
    }
    try {
        if ($script:SpeechPlayer.NaturalDuration.HasTimeSpan) {
            $end = $script:SpeechPlayer.NaturalDuration.TimeSpan.TotalMilliseconds
            if ($script:SpeechPlayer.Position.TotalMilliseconds -ge ($end - 120)) { Stop-Speech }
        } elseif ($late) { Stop-Speech }
    } catch { Stop-Speech }
}

function Speak-CachedVoice {
    <#
        ONCEDEN URETILMIS kadin sesli anonsu calar (internetsiz).
        edge-tts bulutta oldugu icin internet gidince anons susuyordu; sabit cumleler
        tools\Build-VoiceCache.ps1 ile mp3'e cevrilip onbellege alinir, burada oynatilir.
        -Key verilirse dogrudan o dosya; verilmezse metin eslestirmesi yapilir.
        Eslesmezse $false doner (cagiran motorlara duser).
    #>
    param([string]$Text = '', [string]$Key = '', [string]$Sfx = '', [switch]$Force)
    if ($script:SpeechBusy) { return $false }
    $file = ''
    if ($Key) {
        if (-not $script:VoiceCache) { return $false }
        if (-not $script:VoiceCache.Contains($Key)) { return $false }
        $file = Join-Path $script:VoiceCacheDir ($Key + '.mp3')
    } else {
        $t = [string]$Text
        if ([string]::IsNullOrWhiteSpace($t)) { return $false }
        if (-not $script:VoiceCache) { return $false }
        # once tam eslesme (anahtar -> mp3)
        foreach ($k in $script:VoiceCache.Keys) {
            if ([string]$script:VoiceCache[$k] -eq $t) { $file = Join-Path $script:VoiceCacheDir ($k + '.mp3'); break }
        }
        # kayma/whitespace farklarina tolerans
        if (-not $file) {
            $norm = ($t -replace '\s+', ' ').Trim()
            foreach ($k in $script:VoiceCache.Keys) {
                $n2 = ([string]$script:VoiceCache[$k] -replace '\s+', ' ').Trim()
                if ($n2 -eq $norm) { $file = Join-Path $script:VoiceCacheDir ($k + '.mp3'); break }
            }
        }
        # Tam eslesme yoksa KISMI eslesme iki yonlu olur:
        #  a) anons metni cumlenin BASINDAN devam eder ("... 60 saniye icinde. Acik belgeler...")
        #  b) anons metnin ICINDE cumle gecir (host "Ağ sorunu algılandı. Eksik: IP,DNS...
        #     Onarım başlatılıyor." der; sabit kısım ortada kalir)
        if (-not $file) {
            $norm = ($t -replace '\s+', ' ').Trim()
            $best = ''
            $bestLen = 0
            foreach ($k in $script:VoiceCache.Keys) {
                $n2 = ([string]$script:VoiceCache[$k] -replace '\s+', ' ').Trim()
                # Cok kisa cumleler yanlis eslesmesin (12 karakter alti guvenli degil)
                if ($n2.Length -lt 12) { continue }
                if ($norm.StartsWith($n2)) {
                    # basi tutuyor: en uzun eslesmeyi sec
                    if ($n2.Length -gt $bestLen) { $bestLen = $n2.Length; $best = $n2 }
                } elseif ($norm.Contains($n2)) {
                    # metin icinde gecir: host tarafinin ekledigi parcalar tolerans
                    if ($n2.Length -gt $bestLen) { $bestLen = $n2.Length; $best = $n2 }
                }
            }
            if ($best) {
                foreach ($k in $script:VoiceCache.Keys) {
                    $n2 = ([string]$script:VoiceCache[$k] -replace '\s+', ' ').Trim()
                    if ($n2 -eq $best) { $file = Join-Path $script:VoiceCacheDir ($k + '.mp3'); break }
                }
            }
        }
        # Hala bulunamadiysa kisa sabit parcalar icin son deneme: host metni ikiye boler
        # ("Ağ sorunu algılandı." / "Onarım başlatılıyor."), araya dinamik "Eksik: ..." girer.
        if (-not $file) {
            foreach ($k in @('netdown2', 'netdown1')) {
                if (-not $script:VoiceCache.Contains($k)) { continue }
                $n2 = ([string]$script:VoiceCache[$k] -replace '\s+', ' ').Trim()
                if ($n2 -and $norm.Contains($n2)) { $file = Join-Path $script:VoiceCacheDir ($k + '.mp3'); break }
            }
        }
    }
    if (-not $file) { return $false }
    if (-not (Test-Path -LiteralPath $file)) { return $false }
    try { if ((Get-Item -LiteralPath $file -ErrorAction Stop).Length -le 0) { return $false } } catch { return $false }
    try {
        $pl = New-Object System.Windows.Media.MediaPlayer
        $pl.Open([uri]$file)
        # Efekt anonsla AYNI anda baslar; dosya hazir oldugu dogrulandiktan sonra
        # calindigi icin basarisiz bir onbellek denemesinde bosuna ses cikmaz.
        if ($Sfx) { [void](Play-Sfx -Name $Sfx -Force:$Force) }
        $pl.Play()
        $script:SpeechBusy = $true
        $script:SpeechPlayer = $pl
        # Onbellek dosyasi kalici: Stop-Speech bunu SILMEZ (silinirse anons bir daha
        # uretilemez, cunku uretim internet gerektiriyor). Gecici dosyalar ($script:SpeechTxt)
        # temizlenir; onbellek yolu ise SpeechTxt bos birakilir.
        $script:SpeechMp3 = $file
        $script:SpeechTxt = ''
        $script:SpeechProc = $null
        $script:SpeechText = $(if ($Key) { $Key } else { [string]$Text })
        $script:SpeechEngine = 'onbellek (kadin ses, internetsiz)'
        $script:SpeechDeadline = (Get-Date).AddSeconds(30)
        Start-SpeechPoller
        return $true
    } catch { Write-Trace ('onbellek anonsu calinamadi: ' + $_.Exception.Message); return $false }
}

function Get-PiperVoice {
    <#
        Yerel Turkce konusma motoru: %LOCALAPPDATA%\RemoteWatchdog\voice (piper.exe + *.onnx modeli).
        Kurulum: .\tools\Install-Voice.ps1  ->  dogal kadin Turkce ses, internet gerektirmez.
    #>
    if ($null -ne $script:PiperOk) { return $script:PiperOk }
    $script:PiperOk = $false
    $script:PiperExe = ''
    $script:PiperModel = ''
    try {
        $exe = Join-Path $VoiceDir 'piper\piper.exe'
        $model = @(Get-ChildItem -LiteralPath $VoiceDir -Filter '*.onnx' -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -First 1)
        if ((Test-Path -LiteralPath $exe) -and $model.Count -eq 1 -and (Test-Path -LiteralPath ($model[0].FullName + '.json'))) {
            $script:PiperExe = $exe
            $script:PiperModel = $model[0].FullName
            $script:PiperOk = $true
        }
    } catch { }
    if (-not $script:PiperOk) { Write-Trace 'yerel Piper motoru yok; Turkce anons icin .\tools\Install-Voice.ps1 calistirin' }
    return $script:PiperOk
}

function Test-Piper {
    <#  Yerel konusma motoru hazir mi (sonuc onbellege alinir). #>
    return [bool](Get-PiperVoice)
}

function Speak-Piper {
    <#  Metni YEREL Piper ile Turkce sese cevirip wav uretir (internet yok, ~1 sn, dogal kadin sesi). #>
    param([string]$Text)
    if ($script:SpeechBusy) { return $false }
    if (-not (Test-Piper)) { return $false }
    $id = [Guid]::NewGuid().ToString('N')
    $txt = Join-Path $env:TEMP ('rw-voice-' + $id + '.txt')
    $wav = Join-Path $env:TEMP ('rw-voice-' + $id + '.wav')
    try {
        [System.IO.File]::WriteAllText($txt, $Text, (New-Object System.Text.UTF8Encoding($false)))
        $cmd = 'type "' + $txt + '" | "' + $script:PiperExe + '" -m "' + $script:PiperModel + '" -f "' + $wav + '"'
        $proc = Start-Process -FilePath 'cmd.exe' -ArgumentList @('/c', $cmd) -WindowStyle Hidden -PassThru
    } catch { Write-Trace ('Piper baslatilamadi: ' + $_.Exception.Message); return $false }
    $script:SpeechBusy = $true
    $script:SpeechMp3 = $wav
    $script:SpeechTxt = $txt
    $script:SpeechProc = $proc
    $script:SpeechText = $Text
    $script:SpeechEngine = 'piper (yerel)'
    $script:SpeechDeadline = (Get-Date).AddSeconds(20)
    $script:SpeechPlayer = $null
    Start-SpeechPoller
    return $true
}

function Speak-EdgeTts {
    <#  Metni dogal Turkce KADIN sese (tr-TR-EmelNeural) cevirip mp3 olarak calar. #>
    param([string]$Text)
    if ($script:SpeechBusy) { return $false }
    if (-not [System.Net.NetworkInformation.NetworkInterface]::GetIsNetworkAvailable()) { return $false }
    $py = Get-PythonExe
    if (-not $py) { return $false }
    $id = [Guid]::NewGuid().ToString('N')
    $txt = Join-Path $env:TEMP ('rw-tts-' + $id + '.txt')
    $mp3 = Join-Path $env:TEMP ('rw-tts-' + $id + '.mp3')
    $voice = 'tr-TR-EmelNeural'
    $wrap = Join-Path $Root 'tools\edge_tts_win.py'
    try {
        [System.IO.File]::WriteAllText($txt, $Text, (New-Object System.Text.UTF8Encoding($false)))
        # edge-tts 7.x Windows'ta aiodns/Selector hatasi veriyor; sarmalayici politika ayarlar.
        # Sarmalayici yoksa eski yol denenir (diger isletim sistemleri/guncel surumler).
        if (Test-Path -LiteralPath $wrap) {
            $proc = Start-Process -FilePath $py -ArgumentList @($wrap, '--voice', $voice, '--file', $txt, '--write-media', $mp3) -WindowStyle Hidden -PassThru
        } else {
            $proc = Start-Process -FilePath $py -ArgumentList @('-m', 'edge_tts', '--voice', $voice, '--file', $txt, '--write-media', $mp3) -WindowStyle Hidden -PassThru
        }
    } catch { Write-Trace ('edge-tts baslatilamadi: ' + $_.Exception.Message); return $false }
    $script:SpeechBusy = $true
    $script:SpeechMp3 = $mp3
    $script:SpeechTxt = $txt
    $script:SpeechProc = $proc
    $script:SpeechText = $Text
    $script:SpeechEngine = 'edge-tts (dogal kadin Turkce)'
    $script:SpeechDeadline = (Get-Date).AddSeconds(25)
    $script:SpeechPlayer = $null
    Start-SpeechPoller
    return $true
}

function Speak-SapiText {
    <#  Yedek yol: Windows'un kendi Turkce sesi (Tolga). Turkce ses yoksa INGILIZCE okumaz, susar. #>
    param([string]$Text, [int]$Volume = 100)
    $tr = $null
    try {
        Add-Type -AssemblyName System.Speech
        $sp = New-Object System.Speech.Synthesis.SpeechSynthesizer
        foreach ($v in $sp.GetInstalledVoices()) {
            $vi = $v.VoiceInfo
            if ($vi.Enabled -and ([string]$vi.Culture).StartsWith('tr')) { $tr = $vi.Name; break }
        }
        if (-not $tr) {
            if (-not $script:VoiceNoTr) {
                $script:VoiceNoTr = $true
                Write-Trace 'Turkce SAPI sesi yok; sesli bildirim icin yerel Piper motoru kurulmali (.\tools\Install-Voice.ps1)'
            }
            $sp.Dispose()
            return
        }
        $sp.SelectVoice($tr)
        $sp.Volume = [Math]::Max(0, [Math]::Min(100, $Volume))
        $sp.SpeakAsync($Text) | Out-Null
    } catch { Write-Trace ('SAPI sesli bildirim calismadi: ' + $_.Exception.Message) }
}

# --- Uzay filmi tarzi ses efektleri ----------------------------------------------------------
# Panel olaylari iki katmanli duyurur: once NET / KESKIN / PARLAK efekt (ui\sounds\*.wav, hazir
# dosyalar), ardindan Turkce anons. Efektler panel surecinde calar (SYSTEM oturumunda ses cikmaz),
# on yuklendikleri icin gecikmesizdir.

function Get-SfxPack {
    <#  Pakette olmasi gereken efektleri (ve dosya durumunu) doner. #>
    $out = @()
    foreach ($n in @($script:SfxNames)) {
        $f = Join-Path $SfxDir ($n + '.wav')
        $out += [pscustomobject]@{ Name = $n; Path = $f; Exists = (Test-Path -LiteralPath $f) }
    }
    return $out
}

function Get-SfxPath {
    param([string]$Name)
    $safe = [System.IO.Path]::GetFileNameWithoutExtension([string]$Name)
    if ([string]::IsNullOrWhiteSpace($safe)) { return '' }
    $p = Join-Path $SfxDir ($safe + '.wav')
    if (Test-Path -LiteralPath $p) { return $p }
    return ''
}

function Get-SfxVolume {
    <#  Ses seviyesi ayardan (SesEfektleriVolume, 0-100; 0 = efektler kapali); okunamazsa 80. #>
    $v = 80
    try {
        $raw = (Get-HostConfig).SesEfektleriVolume
        if ($null -ne $raw -and ([string]$raw).Trim() -ne '') { $v = [int]$raw }
    } catch { $v = 80 }
    if ($v -le 0) { $v = 0 }
    if ($v -gt 100) { $v = 100 }
    return $v
}

function Get-SfxPlayer {
    <#  MediaPlayer ilk kullanimda yuklenir ve onbellekte kalir: tekrar calarken bekleme olmaz. #>
    param([string]$Path)
    if ($null -eq $script:SfxPlayers) { $script:SfxPlayers = @{} }
    if ($script:SfxPlayers.ContainsKey($Path)) { return $script:SfxPlayers[$Path] }
    try {
        $pl = New-Object System.Windows.Media.MediaPlayer
        $pl.Open([uri]$Path)
        $pl.Volume = ((Get-SfxVolume) / 100.0)
        $script:SfxPlayers[$Path] = $pl
        return $pl
    } catch {
        Write-Trace ('ses efekti yuklenemedi (' + $Path + '): ' + $_.Exception.Message)
        return $null
    }
}

function Start-SfxRetry {
    <#
        MediaPlayer.Open asenkron oldugu icin ilk Play, dosya hazir olmadan yutulabilir
        (ozellikle Ayarlar'dan efekti acip hemen calinan onay sesi). UI'yi bloklamadan
        150 ms'lik araliklarla dosya hazir olunca BIR kez daha dener.
    #>
    param([string]$Path, [int]$Seq)
    try {
        if ($null -eq $script:SfxRetry) { $script:SfxRetry = @{} }
        if ($script:SfxRetry.ContainsKey($Path)) { try { $script:SfxRetry[$Path].Stop() } catch { } }
        $tm = New-Object System.Windows.Threading.DispatcherTimer
        $tm.Interval = [TimeSpan]::FromMilliseconds(150)
        $script:SfxRetry[$Path] = $tm
        $tries = 0
        $tick = {
            try {
                $tm.Stop()
                if (-not $script:SfxOn) { $script:SfxRetry.Remove($Path); return }
                $p = $null
                if ($script:SfxPlayers.ContainsKey($Path)) { $p = $script:SfxPlayers[$Path] }
                if (-not $p) { $script:SfxRetry.Remove($Path); return }
                if ([int]$script:SfxPlaySeq[$Path] -ne $Seq) { $script:SfxRetry.Remove($Path); return }
                if (-not $p.NaturalDuration.HasTimeSpan) {
                    $tries++
                    if ($tries -lt 10) { $tm.Start(); return }
                    $script:SfxRetry.Remove($Path)
                    return
                }
                if ($p.Position.TotalMilliseconds -lt 1) { $p.Play() }
                $script:SfxRetry.Remove($Path)
            } catch { try { $script:SfxRetry.Remove($Path) } catch { } }
        }.GetNewClosure()
        $tm.Add_Tick($tick)
        $tm.Start()
    } catch { }
}

function Play-Sfx {
    <#
        Hazir efekti calar. Susturan durumlar: SesEfektleri=false (Ayarlar -> Bildirim) veya
        tepside Sessiz mod. Paket eksikse Windows'un sistem sesine duser (yine hazir bir ses).
    #>
    param([string]$Name, [switch]$Force)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    # Ustun olan: calisma anindaki anahtar (tepsi/ayar) + config. Ikisi de acik olmali.
    if (-not $script:SfxOn) { return $false }
    try { if ((Get-HostConfig).SesEfektleri -eq $false) { return $false } } catch { }
    if ($script:Silent -and -not $Force) { return $false }
    $vol = Get-SfxVolume
    if ($vol -le 0) { return $false }
    $path = Get-SfxPath -Name $Name
    if (-not $path) {
        if ($null -eq $script:SfxMissing) { $script:SfxMissing = @{} }
        if (-not $script:SfxMissing.ContainsKey($Name)) {
            $script:SfxMissing[$Name] = $true
            Write-Trace ('ses efekti pakette yok: ' + $Name + ' (ui\sounds) - sistem sesine dusuluyor')
        }
        try {
            if ($Name -in @('alert', 'reboot', 'warn')) { [System.Media.SystemSounds]::Hand.Play() }
            elseif ($Name -eq 'ok') { [System.Media.SystemSounds]::Asterisk.Play() }
            else { [System.Media.SystemSounds]::Beep.Play() }
        } catch { }
        return $false
    }
    $pl = Get-SfxPlayer -Path $path
    if (-not $pl) { return $false }
    try {
        $pl.Volume = ($vol / 100.0)
        $pl.Position = [TimeSpan]::Zero
        if ($null -eq $script:SfxPlaySeq) { $script:SfxPlaySeq = @{} }
        $seq = 1 + [int]$(if ($script:SfxPlaySeq.ContainsKey($path)) { $script:SfxPlaySeq[$path] } else { 0 })
        $script:SfxPlaySeq[$path] = $seq
        $pl.Play()
        Write-Trace ('ses efekti: ' + $Name)
        if (-not $pl.NaturalDuration.HasTimeSpan) {
            # Dosya henuz acilmadi: hazir olunca tekrar dene (sessiz ilk efekt olmasin).
            Start-SfxRetry -Path $path -Seq $seq
        } elseif ($script:SfxRetry -and $script:SfxRetry.ContainsKey($path)) {
            try { $script:SfxRetry[$path].Stop() } catch { }
            $script:SfxRetry.Remove($path)
        }
        return $true
    } catch {
        Write-Trace ('ses efekti calinamadi (' + $Name + '): ' + $_.Exception.Message)
        return $false
    }
}

function Stop-Sfx {
    <#  Tum efektleri durdurur ve onbellegi bosaltir (cikista cagrilir). #>
    if ($script:SfxRetry) {
        foreach ($t in @($script:SfxRetry.Values)) { try { $t.Stop() } catch { } }
        $script:SfxRetry = @{}
    }
    $script:SfxPlaySeq = @{}
    foreach ($pl in @($script:SfxPlayers.Values)) { try { $pl.Stop(); $pl.Close() } catch { } }
    $script:SfxPlayers = @{}
}

function Initialize-SfxPlayers {
    <#
        Oynaticilari panel acilirken onden acar. Boylece ilk olaydaki efekt, MediaPlayer
        dosyayi yeni acarken gecikmiyor/sessiz kalmiyor. Ses cikarmaz, yalnizca hazirlar.
    #>
    if (-not $script:SfxOn) { return }
    foreach ($n in @($script:SfxNames)) {
        $p = Get-SfxPath -Name $n
        if ($p) { [void](Get-SfxPlayer -Path $p) }
    }
}

function ConvertTo-TtsText {
    <#
        Anons metnini Turkce telaffuze hazirlar. Kontrol adlari (last-run.json) ASCII gelir
        ("Internet erisimi", "DNS cozumlemesi"); bunlar Turkce yazilirsa seslendirici dogru
        fonemleri uretir ("erisimi" -> "erişimi", "cozumlemesi" -> "çözümlemesi").
        Ancak genel ASCII->diakritik cevirisi YAPILMAZ: "internet" -> "ınternet" gibi hatalara yol acar.
    #>
    param([string]$Text)
    $t = [string]$Text
    if ([string]::IsNullOrWhiteSpace($t)) { return '' }
    foreach ($k in @('Internet erisimi', 'DNS cozumlemesi', 'Google istemci hizmetleri', 'Google Remote Desktop kaydi', 'CRD canli baglantisi', 'CRD kaydi', 'Windows RDP', 'Saat senkronu', 'Uyku modu', 'Ag onarimi', 'Ağ onarımı', 'Uzak masaustu', 'Tunel', 'Belge kaydetme')) {
        if ($script:TtsFix.ContainsKey($k)) { $t = $t.Replace($k, $script:TtsFix[$k]) }
    }
    $t = $t.Trim()
    if ($t -and ($t -notmatch '[.!?…]$')) { $t = $t + '.' }
    return $t
}

function Speak-Text {
    <#
        Turkce sesli anons. Konusma motoru onceligi:
          0) ONBELLEK (tools\Build-VoiceCache.ps1) -> dogal KADIN ses, TAMAMEN INTERNETSIZ.
             Sabit anons cumleleri burada hazir bekler; asagidaki motorlar yalnizca
             onbellekte olmayan/degisken metinler icin devreye girer.
          1) edge-tts -> dogal KADIN Turkce (tr-TR-EmelNeural, bulut, INTERNET GEREKIR)
          2) Piper (yerel, internetsiz ama ERKEK/robotik)
          3) Windows Turkce SAPI sesi (Tolga/Emel)
          4) Turkce ses yoksa SUSAR - Ingilizce okumaz.
        ONEMLI: onceki surumde edge-tts birincildi; internet kesilince (yani tam on
        anonsun duyulmasi gerektiginde) susuyordu. Onbellek bu bosluku kapatir.
        -Sfx ile once hazir film efekti calar (net/keskin/parlak), sonra anons gelir.
        SesliBildirim kapaliysa veya sessiz moddaysa konusmaz (efektin kendi anahtari SesEfektleri).
    #>
    param([string]$Text, [int]$Volume = 100, [string]$Sfx = '', [switch]$Force, [string]$CacheKey = '')
    # Efekt, sesli anonsun anahtarlarindan BAGIMSIZDIR: anons kapaliyken de calar.
    if ([string]::IsNullOrWhiteSpace($Text)) {
        if ($Sfx) { [void](Play-Sfx -Name $Sfx -Force:$Force) }
        return
    }
    if (-not $script:VoiceOn) {
        if ($Sfx) { [void](Play-Sfx -Name $Sfx -Force:$Force) }
        return
    }
    try {
        $cfg = Get-HostConfig
        if ($cfg.SesliBildirim -eq $false) {
            if ($Sfx) { [void](Play-Sfx -Name $Sfx -Force:$Force) }
            return
        }
    } catch { $cfg = $null }
    if ($script:Silent -and -not $Force) {
        if ($Sfx) { [void](Play-Sfx -Name $Sfx -Force:$Force) }
        return
    }
    $t = ConvertTo-TtsText $Text
    if ([string]::IsNullOrWhiteSpace($t)) {
        if ($Sfx) { [void](Play-Sfx -Name $Sfx -Force:$Force) }
        return
    }
    if ($t.Length -gt 160) { $t = $t.Substring(0, 160) }
    # Konusma surerken gelen olay: efekt de anonsla BIRLIKTE kuyruga alinir. ONCEDEN
    # efekt hemen caliyor, anons ise saniyeler sonra geliyordu (senkron bozuktu).
    if ($script:SpeechBusy) { [void](Add-SpeechQueue -Text $t -Volume $Volume -CacheKey $CacheKey -Sfx $Sfx -Force:$Force); return }
    # Konusma gercekten basliyor: efekt simdi calar, anons hemen ardindan gelir.
    if ($Sfx) { [void](Play-Sfx -Name $Sfx -Force:$Force) }
    # 0) Onbellek: internetsiz kadin sesi
    try {
        if ($CacheKey) { if (Speak-CachedVoice -Key $CacheKey) { return } }
        elseif (Speak-CachedVoice -Text $t) { return }
    } catch { Write-Trace ('onbellek yolu hata verdi: ' + $_.Exception.Message) }
    try {
        if ($cfg.SesliBildirimEdge -ne $false -and (Test-EdgeTts)) {
            if (Speak-EdgeTts -Text $t) { return }
        }
    } catch { Write-Trace ('edge-tts yolu hata verdi, yedek motorlara dusuluyor: ' + $_.Exception.Message) }
    try {
        if ((Test-Piper) -and (Speak-Piper -Text $t)) { return }
    } catch { Write-Trace ('yerel Piper yolu hata verdi, SAPI''ya dusuluyor: ' + $_.Exception.Message) }
    Speak-SapiText -Text $t -Volume $Volume
}

function Update-VoiceAlerts {
    <#
        last-run.json + host-state.json gecislerini seslendirir (balon modundan bagimsiz).
        Ilk calismada mevcut durumu sessizce taban alir, sadece gecislerde konusur.
    #>
    try {
        $st = Get-StatusInfo
        $hj = $st.Host
        if (-not $hj) { return }
        $stt = Get-Json (Join-Path $HostData 'host-state.json')
        $snap = [ordered]@{
            Ok = [bool]$hj.ok
            Bad = @(@($hj.checks | Where-Object { -not $_.ok }) | ForEach-Object { [string]$_.name })
            Rung = 0; ResetPending = 0; RebootPending = (Test-Path -LiteralPath $RebootPendingFile); ForceAlways = $false; Reboots = 0; Uptime = -1
        }
        if ($stt) {
            try { $snap.Rung = [int]$stt.NetRepairRung } catch { }
            try { $snap.ResetPending = [int]$stt.NetResetPendingReboot } catch { }
            try { $snap.Reboots = @($stt.RebootsUtc).Count } catch { }
        }
        # GERCEK RESTART DOGRULAMASI: "Sistem yeniden baslatildi" anonsu yalnizca makine
        # gercekten yeniden acildiysa konusur. ONCEDEN sadece RebootsUtc sayacina bakiliyordu;
        # o sayaç uzun sure saglikli kalinca sifirlandigi icin, panel yeniden basladiginda
        # "eskiden 3 vardi, simdi 0" diye YANLISLIKLA "yeniden baslatildi" diyordu.
        # Simdi uptimeMinutes GERCEK ACILIS zamanini verir: kuculmusse restart olmustur.
        try { $snap.Uptime = [double]$hj.uptimeMinutes } catch { $snap.Uptime = -1 }
        try { $snap.ForceAlways = [bool](Get-HostConfig).ForceRestartAlways } catch { }
        if (-not $script:VoiceLast) { $script:VoiceLast = $snap; return }
        $p = $script:VoiceLast
        if ($p.Ok -and -not $snap.Ok) {
            $k = ($snap.Bad | Select-Object -First 2) -join ', '
            Speak-Text ('Bağlantı sorunu var' + $(if ($k) { ': ' + $k } else { '' }) + '.') -Sfx 'alert'
        } elseif (-not $p.Ok -and $snap.Ok) {
            if ([int]$p.Rung -gt 0) { Speak-Text 'Onarım tamamlandı.' -Sfx 'ok' } else { Speak-Text 'Bağlantı düzeldi.' -Sfx 'recover' }
        } elseif (-not $snap.Ok -and [int]$snap.Rung -gt [int]$p.Rung) {
            Speak-Text 'Bağlantı onarılıyor.' -Sfx 'repair'
        }
        if ($snap.RebootPending -and -not $p.RebootPending) { Announce-Reboot }
        elseif ([int]$snap.ResetPending -eq 1 -and [int]$p.ResetPending -ne 1) { Speak-Text 'Ağ onarım kademeleri tükendi. Sistem kesintiyi izliyor; restart yalnızca son çare koşulları sağlanırsa yapılacak.' -Sfx 'warn' }
        elseif ($snap.ForceAlways -and -not $p.ForceAlways) { Announce-Reboot }
        <#
            Gercek restart kontrolu. Iki kosulun bir araya gelmesi gerekir:
              - uptime AZALMIS olmali (makine gercekten yeniden acildi)
              - reboot sayaci ART MIS olmali
            Sayac tek basina yeterli degildir (butce sifirlanmasi ve panelin geci
            baslamasi sahte sinyal uretiyordu).
        #>
        $gercekRestart = $false
        if ($snap.Uptime -ge 0 -and $p.Uptime -ge 0) {
            if ($snap.Uptime -lt ([double]$p.Uptime - 2)) { $gercekRestart = $true }   # tolerans: 2 dk
        } elseif ([int]$snap.Reboots -gt [int]$p.Reboots) { $gercekRestart = $true }
        if ($gercekRestart) { Speak-Text 'Sistem yeniden başlatıldı.' -Sfx 'online' }
        $script:VoiceLast = $snap
    } catch { Write-Trace ('sesli uyari gecisi hatasi: ' + $_.Exception.Message) }
}

function Get-BalloonMode {
    $v = (Get-ItemProperty -Path $RunKey -Name ($RunName + 'Balloon') -ErrorAction SilentlyContinue).($RunName + 'Balloon')
    if ($v -in @('off', 'critical', 'all')) { return [string]$v }
    return 'off'
}

function Set-BalloonMode {
    param([string]$Mode)
    $script:BalloonMode = $Mode
    New-ItemProperty -Path $RunKey -Name ($RunName + 'Balloon') -Value $Mode -PropertyType String -Force -ErrorAction SilentlyContinue | Out-Null
    Write-Trace ('bildirim modu: ' + $Mode)
}

function Set-SilentMode {
    param([switch]$Toggle, [switch]$On, [switch]$Off, [switch]$NoPersist)
    if ($Toggle) { $script:Silent = -not $script:Silent }
    elseif ($On) { $script:Silent = $true }
    elseif ($Off) { $script:Silent = $false }
    $flag = $(if ($script:Silent) { '1' } else { '0' })
    if (-not $NoPersist) {
        try {
            New-ItemProperty -Path $RunKey -Name ($RunName + 'Silent') -Value $flag -PropertyType String -Force -ErrorAction Stop | Out-Null
        } catch {
            Write-Trace ('sessiz mod yazilamadi: ' + $_.Exception.Message)
            [System.Windows.MessageBox]::Show('Sessiz mod ayari kaydedilemedi: ' + $_.Exception.Message, 'RemoteWatchdog') | Out-Null
        }
    }
    if ($script:TrayItems) {
        $found = $false
        foreach ($it in $script:TrayItems) { if ($it.Tag -eq 'silent') { $it.Checked = $script:Silent; $found = $true } }
        if (-not $found) { Write-Trace 'sessiz mod menusu bulunamadi' }
    }
    Show-Balloon -Title 'Sessiz mod' -Text ('TÜM sesler ' + $(if ($script:Silent) { 'KAPATILDI' } else { 'ACILDI' }) + ' (film efektleri + insan sesi)') -Icon 'Info' -Force
    return $script:Silent
}

function Set-SettingToggleValue {
    <#  Ayarlar sayfasindaki bir anahtar dugmesini (ToolTip = ayar anahtari) verilen degere getirir. #>
    param([string]$Key, [bool]$On)
    if (-not $script:Win) { return }
    try {
        foreach ($c in (Find-AllControls $script:Win)) {
            if ($c -isnot [System.Windows.Controls.Button]) { continue }
            if ([string]$c.ToolTip -ne $Key) { continue }
            $c.Tag = [bool]$On
            $c.Content = $(if ($On) { 'AÇIK' } else { 'KAPALI' })
            $c.Background = $(if ($On) { Bx 'Ok' } else { Bx 'Card2' })
            $c.Foreground = $(if ($On) { Bx '#0B1220' } else { Bx 'Muted' })
        }
    } catch { Write-Trace ('ayar anahtari guncellenemedi (' + $Key + '): ' + $_.Exception.Message) }
}

function Update-AudioLabels {
    <#  Tepsi ve Ayarlar sayfasindaki ses anahtarlarini calisma anindaki gercek duruma getirir. #>
    if ($script:TrayItems) {
        $mi = @($script:TrayItems | Where-Object { $_.Tag -eq 'voice' })[0]
        if ($mi) { $mi.Text = 'Sesli anons (insan sesi) - ' + $(if ($script:VoiceOn) { 'açık' } else { 'kapalı' }) }
        $ms = @($script:TrayItems | Where-Object { $_.Tag -eq 'sfx' })[0]
        if ($ms) { $ms.Text = 'Film efektleri (wav) - ' + $(if ($script:SfxOn) { 'açık' } else { 'kapalı' }) }
    }
    Set-SettingToggleValue -Key 'SesliBildirim' -On ([bool]$script:VoiceOn)
    Set-SettingToggleValue -Key 'SesEfektleri' -On ([bool]$script:SfxOn)
}

function Sync-AudioRuntime {
    <#
        Config'teki ses anahtarlarini CALISMA ANINDAKI bayraklara uygular.
        ONCEDEN Save-Settings yalnizca config'i yaziyordu; $script:SfxOn/$script:VoiceOn eski
        kaliyor ve Ayarlar'dan acilan ses panel yeniden baslatilana kadar calismiyordu.
        Tepsi anahtarlari ile Ayarlar anahtarlari da boylece ayni degeri gosterir.
    #>
    $sfx = $true
    $voice = $true
    try {
        $cfg = Get-HostConfig
        if ($null -ne $cfg.SesEfektleri) { $sfx = ([bool]$cfg.SesEfektleri) }
        if ($null -ne $cfg.SesliBildirim) { $voice = ([bool]$cfg.SesliBildirim) }
    } catch { }
    $script:SfxOn = [bool]$sfx
    $script:VoiceOn = [bool]$voice
    if ($script:SfxOn) { try { Initialize-SfxPlayers } catch { } } else { try { Stop-Sfx } catch { } }
    Update-AudioLabels
}

function Set-VoiceMode {
    <#  Turkce anonsu ac/kapat (config: SesliBildirim); film efektlerinden BAGIMSIZ calisir. #>
    param([switch]$Toggle, [switch]$On, [switch]$Off)
    $cur = $true
    try { $cur = ((Get-HostConfig).SesliBildirim -ne $false) } catch { $cur = $true }
    $new = $cur
    if ($Toggle) { $new = -not $cur } elseif ($On) { $new = $true } elseif ($Off) { $new = $false }
    try { Save-HostConfig @{ SesliBildirim = [bool]$new } } catch { Write-Trace ('anons ayari yazilamadi: ' + $_.Exception.Message) }
    # Config'i yazmak yetmiyor: calisma anindaki bayrak + tepsi/ayar etiketleri de aninda guncellenmeli.
    Sync-AudioRuntime
    $new = [bool]$script:VoiceOn
    Show-Balloon -Title 'Sesli anons' -Text ('İnsan sesi (Türkçe konuşma) ' + $(if ($new) { 'ACILDI' } else { 'KAPATILDI' }) + '. Film efektleri ayrı anahtarda; ikisini birlikte kapatmak için Sessiz mod.') -Icon 'Info' -Force
    if ($new) { Speak-Text 'Sesli anons açıldı.' -Sfx 'ok' -Force }
    return $new
}

function Set-SfxMode {
    <#  Uzay filmi efektlerini ac/kapat (config: SesEfektleri) ve tepsi etiketini guncelle. #>
    param([switch]$Toggle, [switch]$On, [switch]$Off)
    $cur = $true
    try { $cur = ((Get-HostConfig).SesEfektleri -ne $false) } catch { $cur = $true }
    $new = $cur
    if ($Toggle) { $new = -not $cur } elseif ($On) { $new = $true } elseif ($Off) { $new = $false }
    try { Save-HostConfig @{ SesEfektleri = [bool]$new } } catch { Write-Trace ('ses efekti ayari yazilamadi: ' + $_.Exception.Message) }
    # Efekt anahtari da calisma aninda + tepsi/ayar etiketlerinde aninda gecerli olmali.
    Sync-AudioRuntime
    $new = [bool]$script:SfxOn
    Show-Balloon -Title 'Film efektleri' -Text ('Uzay filmi efektleri (wav) ' + $(if ($new) { 'ACILDI' } else { 'KAPATILDI - bundan sonra efekt sesi gelmeyecek' }) + '. İnsan sesi ayrı anahtarda; ikisini birlikte kapatmak için Sessiz mod.') -Icon 'Info' -Force
    if ($new) { Play-Sfx 'ok' | Out-Null }
    return $new
}

function Invoke-TrayAction {
    param([string]$Key)
    switch ($Key) {
        'panel' { if (Show-PanelWindow) { Show-Page 'overview'; Update-Overview } }
        'panelstart' {
            # Konsol penceresi acilmasin: Normal yerine Hidden (acik konsol kapatilinca program da kapaniyordu)
            Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-STA', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $ScriptPath + '"')) -WindowStyle Hidden | Out-Null
            Start-Sleep 1
            Update-Connections
        }
        'toggle' { if ($script:Win.IsVisible) { $script:Win.Hide() } else { Show-PanelWindow | Out-Null } }
        'check' { if (Show-PanelWindow) { Show-Page 'conn'; Start-ManualCheck } }
        'silent' { Set-SilentMode -Toggle | Out-Null }
        'voice' { Set-VoiceMode -Toggle | Out-Null }
        'sfx' { Set-SfxMode -Toggle | Out-Null }
        'testses' { Speak-Text 'Uzak makine bağlantısı düzeldi, her şey yolunda.' -Sfx 'recover' -Force }
        'help' { Start-HelpTour -Restart | Out-Null; Show-Balloon -Title 'Ayar yardımı' -Text 'Ayarlar hakkında bilgiler sırayla gösterilecek (10 konu). Kapatmak için balonu tıklayıp geçebilirsiniz.' -Icon 'Info' -Always }
        'balloon' {
            $next = switch ($script:BalloonMode) { 'critical' { 'all' } 'all' { 'off' } default { 'critical' } }
            Set-BalloonMode -Mode $next
            $mi = @($script:TrayItems | Where-Object { $_.Tag -eq 'balloon' })[0]
            if ($mi) { $mi.Text = 'Bildirimler (' + $next + ')' }
            Show-Balloon -Title 'Bildirim modu' -Text ('Yeni mod: ' + $next + $(if ($next -eq 'critical') { ' (sadece kritik)' } elseif ($next -eq 'all') { ' (her durum değişimi)' } else { ' (hiçbiri)' })) -Icon 'Info' -Critical
        }
        'log' {
            $d = Split-Path -Parent $HostLog
            if (Test-Path $d) { Start-Process explorer.exe ('"' + $d + '"') } else { [System.Windows.MessageBox]::Show('Log klasoru yok: ' + $d, 'RemoteWatchdog') | Out-Null }
        }
        'web' { Start-Process 'https://remotedesktop.google.com' }
        'install' { Play-Sfx 'online' | Out-Null; Invoke-Script -Path $HostScript -Args @('-Install'); [System.Windows.MessageBox]::Show('Kurulum baslatildi (yonetici onayi gerekebilir).', 'RemoteWatchdog') | Out-Null; Start-Sleep 1; Update-ActionBarColors }
        'diag' { $script:DiagProc = Start-Process powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $HostDiag + '"')) -WindowStyle Hidden -PassThru }
        'cancelsreboot' {
            # Restart geri sayimi surerken (varsayilan 60 sn) bu dosya olusturulur; host
            # dongusu onu gorup shutdown'u IPTAL EDER. "Adaptoru geri actim ama yine de
            # yeniden baslatildi" durumunu kullanici aninda engelleyebilir.
            $cf = Join-Path $HostData 'reboot-cancel.flag'
            try {
                Set-Content -LiteralPath $cf -Value (Get-Date).ToString('o') -Encoding UTF8 -ErrorAction Stop
                Write-Trace 'restart iptal istegi yazildi (reboot-cancel.flag)'
                Play-Sfx 'ok' | Out-Null
                [System.Windows.MessageBox]::Show('Restart iptal istendi. Geri sayım sürerken internet geri gelirse zaten otomatik iptal olunur.', 'RemoteWatchdog') | Out-Null
            } catch { [System.Windows.MessageBox]::Show('İptal isteği yazılamadı: ' + $_.Exception.Message, 'RemoteWatchdog') | Out-Null }
        }
        'quit' {
            $r = [System.Windows.MessageBox]::Show('Panel kapatilsin mi? Zamanlanmis watchdog gorevi calismaya devam eder.', 'RemoteWatchdog', 'YesNo', 'Question')
            if ($r -eq 'Yes') { Stop-Sfx; $script:ExitRequested = $true; $script:Win.Close(); $script:Icon.Visible = $false; $script:Icon.Dispose() }
        }
        default { Write-Trace ('bilinmeyen tepsi islemi: ' + $Key) }
    }
}

function New-TrayIcon {
    $ctx = New-Object System.Windows.Forms.ContextMenuStrip
    $items = @(
        @{ t = 'Kontrol panelini aç'; k = 'panel' }
        @{ t = 'Şimdi denetle'; k = 'check' }
        @{ t = '-'; k = '' }
        @{ t = 'Sessiz mod (tüm sesler)'; k = 'silent' }
        @{ t = 'Sesli anons (insan sesi)'; k = 'voice' }
        @{ t = 'Film efektleri (wav)'; k = 'sfx' }
        @{ t = 'Ses testi'; k = 'testses' }
        @{ t = 'Bildirimler (kritik)'; k = 'balloon' }
        @{ t = 'Paneli aç / gizle'; k = 'toggle' }
        @{ t = 'Log klasörünü aç'; k = 'log' }
        @{ t = 'Ayarlar hakkında (bilgi balonları)'; k = 'help' }
        @{ t = 'Google Remote Desktop'; k = 'web' }
        @{ t = '-'; k = '' }
        @{ t = 'Watchdog kur'; k = 'install' }
        @{ t = 'Teşhis raporu üret'; k = 'diag' }
        @{ t = '-'; k = '' }
        @{ t = 'Restart iptal et (geri sayım varsa)'; k = 'cancelsreboot' }
        @{ t = 'Çıkış'; k = 'quit' }
    )
    foreach ($spec in $items) {
        $mi = $ctx.Items.Add([string]$spec.t)
        $mi.Tag = [string]$spec.k
        if ($spec.k) {
            $key = [string]$spec.k
            $mi.add_Click({ Invoke-TrayAction $key }.GetNewClosure())
        }
    }
    $script:Icon = New-Object System.Windows.Forms.NotifyIcon
    $script:Icon.ContextMenuStrip = $ctx
    $script:Icon.Visible = $true
    $script:Icon.Text = ('RemoteWatchdog ' + $script:AppVersion)
    Refresh-Icon
    $script:Icon.add_MouseDoubleClick({ Invoke-TrayAction 'panel' })
    $script:TrayItems = $ctx.Items
    $miB = @($ctx.Items | Where-Object { $_.Tag -eq 'balloon' })[0]
    if ($miB) { $miB.Text = 'Bildirimler (kapali)' }
    $miS = @($ctx.Items | Where-Object { $_.Tag -eq 'sfx' })[0]
    if ($miS) {
        $sfxOn = $true
        try { $sfxOn = ((Get-HostConfig).SesEfektleri -ne $false) } catch { $sfxOn = $true }
        $miS.Text = 'Film efektleri (wav) - ' + $(if ($sfxOn) { 'açık' } else { 'kapalı' })
    }
    $miV = @($ctx.Items | Where-Object { $_.Tag -eq 'voice' })[0]
    if ($miV) {
        $voiceOn = $true
        try { $voiceOn = ((Get-HostConfig).SesliBildirim -ne $false) } catch { $voiceOn = $true }
        $miV.Text = 'Sesli anons (insan sesi) - ' + $(if ($voiceOn) { 'açık' } else { 'kapalı' })
    }
}

function Set-WindowIcon {
    <#  Pencere simgesi: PowerShell amblemi yerine proje simgesi (ui\app.ico). Dosya yoksa varsayilan kalir. #>
    $w = $script:Win
    if (-not $w) { return }
    try {
        $ico = Join-Path (Split-Path -Parent $PSCommandPath) 'app.ico'
        if (-not (Test-Path -LiteralPath $ico)) { return }
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.UriSource = New-Object System.Uri($ico)
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.EndInit()
        $bmp.Freeze()
        $w.Icon = $bmp
        $w.Tag = 'icon-ok'
    } catch { Write-Trace ('pencere simgesi yuklenemedi: ' + $_.Exception.Message) }
}

function Wire-UI {
    if (-not $script:Win) { Write-Host 'Wire-UI atlandi: pencere olusmamis (fonksiyon tek basina cagrildi?)'; return }
    $w = $script:Win
    foreach ($n in @('NavConn', 'NavOverview', 'NavActions', 'NavSettings', 'NavLog')) {
        (El $w $n).Add_Click({ Show-Page ([string]$this.Tag) }.GetNewClosure())
    }
    (El $script:Win 'ConnList').Add_PreviewMouseLeftButtonUp({
            param($s, $e)
            $btn = $e.OriginalSource
            while ($btn -and -not ($btn -is [System.Windows.Controls.Button])) { $btn = $btn.Parent }
            if (-not $btn) { return }
            Invoke-ConnAction ([string]$btn.Tag)
        })
    (El $script:Win 'ActionList').Add_PreviewMouseLeftButtonUp({
            param($s, $e)
            $btn = $e.OriginalSource
            while ($btn -and -not ($btn -is [System.Windows.Controls.Button])) { $btn = $btn.Parent }
            if (-not $btn) { return }
            Invoke-ConnAction ([string]$btn.Tag)
        })
    (El $script:Win 'BtnCheck').Add_Click({ Start-ManualCheck })
    (El $script:Win 'BtnRepairNet').Add_Click({ Invoke-NetworkRepair })
    (El $script:Win 'BtnOpenDailyReport').Add_Click({
            $btn = El $script:Win 'BtnOpenDailyReport'
            $path = Get-SelectedReportPath (El $script:Win 'CmbDailyReport') ([string]$btn.Tag)
            if ($path) { Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $path + '"') }
        })
    (El $script:Win 'BtnOpenMonthlyReport').Add_Click({
            $btn = El $script:Win 'BtnOpenMonthlyReport'
            $path = Get-SelectedReportPath (El $script:Win 'CmbMonthlyReport') ([string]$btn.Tag)
            if ($path) { Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $path + '"') }
        })
    <#  Acilir listede baska bir rapor secilirse karttaki ozet, sayilar, donem
        ve dugmenin hedefi hemen o rapora gore guncellenir; 20 saniyelik
        yenilemeyi beklemez. #>
    (El $script:Win 'CmbDailyReport').Add_SelectionChanged({
            $p = Get-ComboReportPath (El $script:Win 'CmbDailyReport')
            if (-not $p) { return }
            $b = El $script:Win 'BtnOpenDailyReport'
            if ($b) { $b.Tag = $p; $b.ToolTip = $p; $b.IsEnabled = (Test-Path -LiteralPath $p) }
            Update-Overview
        })
    (El $script:Win 'CmbMonthlyReport').Add_SelectionChanged({
            $p = Get-ComboReportPath (El $script:Win 'CmbMonthlyReport')
            if (-not $p) { return }
            $b = El $script:Win 'BtnOpenMonthlyReport'
            if ($b) { $b.Tag = $p; $b.ToolTip = $p; $b.IsEnabled = (Test-Path -LiteralPath $p) }
            Update-Overview
        })
    (El $script:Win 'BtnDiag').Add_Click({
            $r = [System.Windows.MessageBox]::Show('Collect-Diagnostics calisacak (okuma modunda, ~40 sn). Devam edilsin mi?', 'RemoteWatchdog', 'YesNo', 'Question')
            if ($r -eq 'Yes') { $script:DiagProc = Start-Process powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $HostDiag + '"')) -WindowStyle Hidden -PassThru }
        })
    (El $script:Win 'BtnInstall').Add_Click({ Invoke-Script -Path $HostScript -Args @('-Install'); [System.Windows.MessageBox]::Show('Kurulum baslatildi (yonetici onayi gerekebilir).', 'RemoteWatchdog') | Out-Null })
    (El $script:Win 'BtnReboot').Add_Click({
            $st = Get-StatusInfo
            $delay = 30
            if ($st.Host -and $st.Host.config -and $st.Host.config.rebootDelaySeconds) { $delay = [int]$st.Host.config.rebootDelaySeconds }
            $prompt = 'Bu bilgisayar (' + $env:COMPUTERNAME + ') yaklaşık ' + $delay + ' saniyelik geri sayımdan sonra yeniden başlatılacak.' + "`n`n" +
                'Açık belgeler önce kaydedilmeye çalışılır. Devam edilsin mi?'
            $r = [System.Windows.MessageBox]::Show($prompt, 'Yeniden başlatma onayı', 'YesNo', 'Warning')
            if ($r -eq 'Yes') { Announce-Reboot; Invoke-Script -Path $HostScript -Args @('-ForceReboot') -Wait }
        })
    (El $script:Win 'BtnForceNow').Add_Click({
            $r = [System.Windows.MessageBox]::Show('Bu bilgisayarda "Daima zorla kapatma" ayarı kalıcı olarak AÇILACAK ve bilgisayar geri sayımlı olarak yeniden başlatılacak.' + "`n`n" + 'Açık belgeler önce kaydedilmeye çalışılır. Devam edilsin mi?', 'Zorla kapatma ve yeniden başlatma', 'YesNo', 'Warning')
            if ($r -ne 'Yes') { return }
            Save-HostConfig @{ ForceRestartAlways = $true }
            Announce-Reboot
            Invoke-Script -Path $HostScript -Args @('-ForceReboot') -Wait
        })
    (El $script:Win 'BtnSave').Add_Click({ Save-Settings })
    (El $script:Win 'BtnReload').Add_Click({
            $btnReload = $script:Win.FindName('BtnReload')
            $statusBox = $script:Win.FindName('TxtSaved')
            try { $btnReload.Content = 'Yenileniyor...'; $btnReload.IsEnabled = $false } catch { }
            try {
Build-Settings
try { Speak-PendingVoice } catch { Write-Trace ('bekleyen anons hatasi: ' + $_.Exception.Message) }
                $cnt = @((El $script:Win 'SettingsPanel').Children).Count
                if ($cnt -lt 10) { Write-Trace ('Formu yenile: ayar satiri az (' + $cnt + ')') }
                $top = $script:Win.FindName('TxtSettingsStatus')
                if ($top) { $top.Text = 'Form yenilendi: ' + (Get-Date).ToString('HH:mm:ss') + ' (' + $cnt + ' ayar)'; $top.Foreground = Bx 'Ok' }
                if ($statusBox) { $statusBox.Text = 'Form yenilendi: ' + (Get-Date).ToString('HH:mm:ss') + ' (' + $cnt + ' ayar)' }
            } catch {
                Write-Trace ('Formu yenile HATASI: ' + $_.Exception.Message + ' | iz: ' + (($_.ScriptStackTrace -split "`r?`n" | Select-Object -First 3) -join ' <- '))
                $top = $script:Win.FindName('TxtSettingsStatus')
                if ($top) { $top.Text = 'Yenileme hatası: ' + $_.Exception.Message; $top.Foreground = Bx 'Bad' }
                if ($statusBox) { $statusBox.Text = 'Yenileme hatası: ' + $_.Exception.Message; $statusBox.Foreground = Bx 'Bad' }
            }
            try { $btnReload.Content = 'Formu yenile'; $btnReload.IsEnabled = $true; if ($statusBox) { $statusBox.Foreground = Bx 'Ok' } } catch { }
        })
    <#
        AYAR ARAMA olaylari. TextChanged her tus vurusunda formu yeniden kurar; 60+ ayar
        icin bu birkac on milisaniye (kabul edilebilir) ve kullanicinin aninda sonuc
        gormesini saglar. "Temizle" dugmesi kutuya odaklanip sifirlar.
    #>
    try {
        $fbox = El $script:Win 'TxtSettingsFilter'
        if ($fbox) {
            $script:SettingsFilterTimer = New-Object System.Windows.Threading.DispatcherTimer
            $script:SettingsFilterTimer.Interval = [TimeSpan]::FromMilliseconds(220)
            $script:SettingsFilterTimer.Add_Tick({
                    if ($script:SettingsFilterTimer) { $script:SettingsFilterTimer.Stop() }
                    try { Build-Settings } catch { Write-Trace ('ayar filtresi hatasi: ' + $_.Exception.Message) }
                })
            $fbox.add_TextChanged({ if ($script:SettingsFilterTimer) { $script:SettingsFilterTimer.Stop(); $script:SettingsFilterTimer.Start() } })
        }
        $fclear = El $script:Win 'BtnSettingsFilterClear'
        if ($fclear) {
            $fclear.Add_Click({
                    try {
                        $fb = El $script:Win 'TxtSettingsFilter'
                        if ($fb) { $fb.Text = ''; $fb.Focus() | Out-Null }
                        Build-Settings
                    } catch { Write-Trace ('ayar filtresi temizleme hatasi: ' + $_.Exception.Message) }
                })
        }
    } catch { Write-Trace ('ayar arama baglantisi kurulamadi: ' + $_.Exception.Message) }

    (El $script:Win 'BtnLogRefresh').Add_Click({ Update-Log })
    (El $script:Win 'BtnLogCopy').Add_Click({ try { [System.Windows.Clipboard]::SetText((Get-LogText)) } catch { } })
    (El $script:Win 'BtnLogOpen').Add_Click({ if (Test-Path $HostLog) { Start-Process notepad.exe $HostLog } })
    $w.add_Closing({
            param($s, $e)
            if ($script:ExitRequested) { return }
            $e.Cancel = $true
            $script:Win.Hide()
            Write-Trace 'pencere kapatma istegi yoksayildi (trayde kalindi)'
        })
    $w.add_Closed({
            # Pencere kapandi: artik Show() cagirmak "Pencere kapatildi..." hatasi verir.
            $script:WinClosed = $true
            # Dispatcher'i kapat ki [Dispatcher]::Run() donup betik bitsin. ONCEDEN statik
            # "[System.Windows.Threading.Dispatcher]::Shutdown" cagriliyordu; WPF'te boyle bir
            # statik metot YOKTUR (statikler: Run/PushFrame/ExitAllFrames/Yield), cagri
            # MethodNotFound ile hata verip `catch {}` ile yutuluyor, dispatcher hic kapanmiyor,
            # surec sonsuza kadar ayakta kaliyor ve mutex'i tutmaya devam ediyordu.
            if ($script:ExitRequested) {
                Write-Trace 'cikis onaylandi: dispatcher kapatiliyor'
            } else {
                # Cikis istenmediyse bu bir hata durumu: tray'de gorunmez bir zombie surec
                # birakmak yerine kendini kapatiyoruz; RemoteHostPanel gorevi 1-2 dk icinde
                # temiz bir paneli geri getirir (RestartCount 3).
                Write-Trace 'pencere kapanmis ama cikis istenmemisti; surec kapatiliyor (gorev yeniden baslatacak)'
            }
            try { $script:Win.Dispatcher.InvokeShutdown() } catch { try { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown() } catch { } }
        })
    $script:Timer = New-Object System.Windows.Threading.DispatcherTimer
    $script:Timer.Interval = [TimeSpan]::FromSeconds(20)
    $script:Timer.Add_Tick({
            try {
                Update-Connections
                Update-Overview
                Update-Actions
                Update-VoiceAlerts
                # Restart/onarim anonslari host tarafindan pending-voice.json ile birakilir.
                # ONCEDEN bu dosya yalnizca panel ACILISINDA okunuyordu; panel zaten acikken
                # yazilirsa anons HIC duyulmuyordu. Artik her dongude kontrol edilir.
                # AYNI SEKILDE bayat restart dosyalari temizlenir: sayac sureci olup
                # reboot-pending.json silinmisse panel her acilista yanlis modal acardi.
                Clear-StaleRebootFiles
                Speak-PendingVoice
                Refresh-Icon
            } catch { Write-Trace ('zamanlayici hatasi: ' + $_.Exception.Message) }
        })
    $script:Timer.Start()

    # last-run.json damgasi: 1 sn sayaci degisince aninda yeniler (FileSystemWatcher thread
    # havuzunda runspace'siz calisip sureci olduruyordu - PSInvalidOperation - o yuzden yoklama).

    # 1 sn'lik sayac: sonraki otomatik denetimin kalan suresini (sn) gosterir, elle denetleme bitisini yakalar
    $script:Tick = New-Object System.Windows.Threading.DispatcherTimer
    $script:Tick.Interval = [TimeSpan]::FromSeconds(1)
    $script:Tick.Add_Tick({
            try {
                if ($script:DiagProc -and $script:DiagProc.HasExited) {
                    $script:DiagProc = $null
                    [System.Windows.MessageBox]::Show('Rapor Masaüstüne yazıldı.', 'RemoteWatchdog') | Out-Null
                }
                if ($script:CheckBusy) {
                    if (Test-ManualCheckRunning) { Update-Countdown } else { Complete-ManualCheck }
                } else { Update-Countdown }
                try {
                    $lw = [System.IO.File]::GetLastWriteTime($HostJson)
                    if ($lw -gt $script:JsonLastWrite) {
                        $script:JsonLastWrite = $lw
                        Update-Connections
                        Update-Overview
                        Update-Actions
                        Update-VoiceAlerts
                        Refresh-Icon
                    }
                } catch { Write-Trace ('damga yoklama hatasi: ' + $_.Exception.Message) }
                # Onarilamayan baglanti sorunu -> geri sayacli restart modali
                try { Watch-RebootPending } catch { Write-Trace ('restart yoklama hatasi: ' + $_.Exception.Message) }
            } catch { Write-Trace ('sayac hatasi: ' + $_.Exception.Message) }
        })
    $script:Tick.Start()

    $script:ShowTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:ShowTimer.Interval = [TimeSpan]::FromSeconds(3)
    $script:ShowTimer.Add_Tick({
            if (-not (Test-Path -LiteralPath $ShowRequest)) { return }
            if (((Get-Date) - $script:StartedAt).TotalSeconds -lt 10) { return }
            try { Remove-Item -LiteralPath $ShowRequest -Force -ErrorAction SilentlyContinue } catch { }
            if (Show-PanelWindow) { Write-Trace 'goster istegi islendi (pencere one getirildi)' }
        })
    # Dispatcher uzerinde tek merkezî hata yakalayici (Window'da add_DispatcherUnhandledException
    # metodu YOKTUR; Dispatcher.UnhandledException kullanilir). Dosya sonunda tekrar KAYDEDILMEZ.
    try {
        $handler = [System.Windows.Threading.DispatcherUnhandledExceptionEventHandler] {
            param($s, $e)
            Write-Trace ('YAKALANAMAYAN HATA: ' + $e.Exception.GetType().Name + ' - ' + $e.Exception.Message + ' | iz: ' + (($e.Exception.StackTrace -split "`r?`n" | Select-Object -First 3) -join ' <- '))
            try { [System.Windows.MessageBox]::Show('Panelde bir hata olustu: ' + $e.Exception.Message + "`n`nAyrinti: C:\ProgramData\RemoteWatchdog\panel.log", 'RemoteWatchdog') | Out-Null } catch { }
            $e.Handled = $true
        }
        $script:Win.Dispatcher.add_UnhandledException($handler)
    } catch { Write-Trace ('dispatcher hata yakalayici kurulamadi: ' + $_.Exception.Message) }
    $script:ShowTimer.Start()
    $script:HelpTimer = $null
    $script:HelpIndex = -1
    $script:HelpTopics = $null
    # Otomatik yardim turu kaldirildi: program ozelliklerini kendiliginden gostermiyor.
    # Istediginde tepsi menusunden "Ayar yardimi" ile elle baslatilabilir.
    Write-Trace 'otomatik yardim turu kapali (tepsi menusu > Ayar yardimi ile elle acilir)'

    Update-ActionBarColors
}

function New-PanelShortcuts {
    <#
        Baslat menusu + masaustu kisayolu. Hedef wscript + Start-Panel.vbs: konsol penceresi
        acilmaz (Windows Terminal -WindowStyle Hidden'i yok sayiyor), tiklaninca panel acar.
        "show" argumani sart: Start-Panel.vbs argumansiz cagrildiginda -Background ile baslar ve
        pencere gizli kalir; kisa yoldan beklenen davranis panelin gorunur acilmasi.
    #>
    $vbs = Join-Path $UiDir 'Start-Panel.vbs'
    if (-not (Test-Path -LiteralPath $vbs)) { return @() }
    $ico = Join-Path $UiDir 'app.ico'
    $targets = @(
        (Join-Path ([Environment]::GetFolderPath('Programs')) 'RemoteWatchdog Kontrol Paneli.lnk'),
        (Join-Path ([Environment]::GetFolderPath('Desktop')) 'RemoteWatchdog Kontrol Paneli.lnk')
    )
    $made = @()
    try {
        $ws = New-Object -ComObject WScript.Shell
        foreach ($p in $targets) {
            try {
                if (-not (Test-Path -LiteralPath (Split-Path -Parent $p))) { New-Item -ItemType Directory -Force -Path (Split-Path -Parent $p) | Out-Null }
                $lnk = $ws.CreateShortcut($p)
                $lnk.TargetPath = (Join-Path $env:SystemRoot 'System32\wscript.exe')
                $lnk.Arguments = '"' + $vbs + '" show'
                $lnk.WorkingDirectory = $UiDir
                if (Test-Path -LiteralPath $ico) { $lnk.IconLocation = $ico + ',0' }
                $lnk.Description = 'RemoteWatchdog kontrol paneli (tepsi simgesi)'
                $lnk.WindowStyle = 7
                $lnk.Save()
                $made += $p
            } catch { Write-Trace ('kisayol olusturulamadi (' + $p + '): ' + $_.Exception.Message) }
        }
    } catch { Write-Trace ('kisayol hatasi: ' + $_.Exception.Message) }
    return $made
}

function Remove-PanelShortcuts {
    $paths = @(
        (Join-Path ([Environment]::GetFolderPath('Programs')) 'RemoteWatchdog Kontrol Paneli.lnk'),
        (Join-Path ([Environment]::GetFolderPath('Desktop')) 'RemoteWatchdog Kontrol Paneli.lnk')
    )
    foreach ($p in $paths) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
}

if ($Install) {
    $cmd = 'powershell.exe -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ScriptPath + '"'
    New-ItemProperty -Path $RunKey -Name $RunName -Value $cmd -PropertyType String -Force | Out-Null
    Write-Host 'Panel oturum acilinda otomatik baslayacak.'
    try {
        $vbs = Join-Path $UiDir 'Start-Panel.vbs'
        # Parametresiz cagri: panel yalnizca tepside calisir. Kisayollar "show" ile ayri.
        $pa = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $vbs + '"')
        $pp = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
        $ps = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -Hidden
        $pt1 = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        $pt2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes 5)
        Register-ScheduledTask -TaskName 'RemoteHostPanel' -Action $pa -Trigger @($pt1, $pt2) -Principal $pp -Settings $ps -Force -ErrorAction Stop | Out-Null
        Write-Host 'Gorev kuruldu: RemoteHostPanel (oturum acilinda + her 5 dk, pencere gostermeden)'
    } catch { Write-Host ('Panel gorevi kurulamadi: ' + $_.Exception.Message) -ForegroundColor Yellow }
    $made = @(New-PanelShortcuts)
    if ($made.Count -gt 0) { Write-Host ('Kisayol olusturuldu: ' + ($made -join ', ')) } else { Write-Host 'Kisayol olusturulamadi.' -ForegroundColor Yellow }
    Write-Host ('Panelin restart sonrasi da acik gelmesi icin konsolda otomatik giris gerekir: host\Enable-ConsoleAutoLogon.ps1')
    exit 0
}
if ($Uninstall) {
    Remove-PanelShortcuts
    Write-Host 'Kisayollar kaldirildi (kurulum isleri icin: Panel-Setup.ps1 -Action Uninstall)'
    exit 0
}

$script:Win = [Windows.Markup.XamlReader]::Parse($Xaml)
$script:StartedAt = Get-Date
try { Remove-Item -LiteralPath $ShowRequest -Force -ErrorAction SilentlyContinue } catch { }
$script:BalloonMode = Get-BalloonMode
Write-Trace ('bildirim modu: ' + $script:BalloonMode + ' | sessiz: ' + $script:Silent)
$sfxMissing = @(Get-SfxPack | Where-Object { -not $_.Exists } | ForEach-Object { [string]$_.Name })
Write-Trace ('ses efektleri: ' + $(if ($sfxMissing.Count) { 'EKSIK -> ' + ($sfxMissing -join ', ') + ' (ui\sounds)' } else { 'paket tam (' + @($script:SfxNames).Count + ' efekt)' }) + ' | seviye: ' + (Get-SfxVolume))
try { $script:SfxOn = ((Get-HostConfig).SesEfektleri -ne $false) } catch { $script:SfxOn = $true }
try { $script:VoiceOn = ((Get-HostConfig).SesliBildirim -ne $false) } catch { $script:VoiceOn = $true }
Write-Trace ('ses anahtarlari -> film efektleri (wav): ' + $(if ($script:SfxOn) { 'ACIK' } else { 'KAPALI' }) + ' | insan sesi: ' + $(if ($script:VoiceOn) { 'ACIK' } else { 'KAPALI' }))
# Medya oynaticilari simdiden ac: ilk olaydaki efekt gecikmesin/sessiz kalmasin.
try { Initialize-SfxPlayers } catch { Write-Trace ('ses efektleri on yuklenemedi: ' + $_.Exception.Message) }
Write-Trace ('konusma motoru: ' + $(if (Test-EdgeTts) { 'edge-tts dogal KADIN Turkce (bulut) + yerel Piper yedegi' } elseif (Test-Piper) { 'Piper (yerel, internetsiz yedek)' } else { 'kurulu Turkce konusma motoru yok' }))
<# Onbellek durumu: internet gittiginde konusabilmek icin onceden uretilmis kadin sesli
   anonslar. Sayisini burada yaz ki panel acilirken "internetsiz konusur" net gorunsun. #>
try {
    $cacheN = 0
    if ($script:VoiceCache) { foreach ($k in $script:VoiceCache.Keys) { if (Test-Path -LiteralPath (Join-Path $script:VoiceCacheDir ($k + '.mp3'))) { $cacheN++ } } }
    Write-Trace ('anons onbellegi: ' + $cacheN + '/' + $(if ($script:VoiceCache) { $script:VoiceCache.Count } else { 0 }) + ' kadin sesli anons hazir (internetsiz; uretmek icin tools\Build-VoiceCache.ps1)')
} catch { }
New-TrayIcon
Set-WindowIcon
Wire-UI
$vt = El $script:Win 'TxtVersion'
if ($vt) { $vt.Text = ('RemoteWatchdog ' + $script:AppVersion + '  -  panel/host surumu ayni olmali; guncellemede kurulumu da yenileyin') }
Show-Page 'overview'
Update-Connections
Update-Overview
Update-Actions
Update-Countdown
Build-Settings

if ($SelfTest) {
    if (-not $PreviewPath) { $PreviewPath = Join-Path $UiDir ('preview-' + $PreviewPage + '.png') }
    $w = $script:Win
    if ($ShowWindow) { $w.Show() } else { $w.Opacity = 0; $w.Show(); $w.Hide(); $w.Opacity = 1 }
    Start-Sleep -Milliseconds 900
    Show-Page $PreviewPage
    Start-Sleep -Milliseconds 400
    Update-Connections
    Update-Overview
    $w.UpdateLayout()
    Start-Sleep -Milliseconds 500
    $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap(1080, 720, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $root = $w.Content
    $rtb.Render($root)
    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
    $fs = [System.IO.File]::Create($PreviewPath)
    $enc.Save($fs)
    $fs.Close()
    Write-Host ('Onizleme yazildi: ' + $PreviewPath)
    try {
        Update-Countdown
        $nx = Get-NextCheck
        $ntext = [string](El $script:Win 'TxtNext').Text
        Write-Host ('Otomatik denetim sayaci: "' + $ntext + '" | aralik=' + ([math]::Round([double]$nx.IntervalMinutes, 1)) + ' dk (' + $nx.IntervalSource + ') | kaynak=' + $(if ($nx.Source) { $nx.Source } else { '-' }) + ' | son=' + $(if ($nx.Last) { $nx.Last.ToString('HH:mm:ss') } else { '-' }) + ' | sonraki=' + $(if ($nx.Next) { $nx.Next.ToString('HH:mm:ss') } else { '-' }) + ' | kalan=' + [int][math]::Ceiling($nx.RemainingSeconds) + ' sn')
        if (-not $nx.Known) {
            Write-Host 'Sayac: last-run.json yok - bekleme durumu gosteriliyor (beklenen)' -ForegroundColor DarkGray
        } elseif ($ntext -notmatch '\d') {
            Write-Host 'SELFTEST UYARI: sayac metninde saniye/kalan sure yok!' -ForegroundColor Red
        } else {
            Write-Host 'Sayac dogrulandi: kalan sure saniye cinsinden gosteriliyor' -ForegroundColor Green
        }
        if ([string](El $script:Win 'TxtConnSub').Text -notmatch 'saglikli' -or [string](El $script:Win 'TxtConnSub').Text -match 'sonraki otomatik denetim|otomatik denetim zamani geldi') {
            Write-Host 'SELFTEST UYARI: baglanti sayfasi alt satiri beklenen formatta degil!' -ForegroundColor Red
        } else {
            Write-Host ('Baglanti alt satiri: ' + [string](El $script:Win 'TxtConnSub').Text) -ForegroundColor Green
        }
        # Sayfa kaydirma olcumu: baglantilar sayfasi dikey kaydirma cubugu gostermemeli (kullanici istegi)
        try {
            $w.UpdateLayout()
            Start-Sleep -Milliseconds 250
            $sv = El $script:Win 'PageConn'
            $sh = [int][math]::Ceiling($sv.ScrollableHeight)
            Write-Host ('Sayfa kaydirma (1080x720): baglantilar dikey=' + $sh + ' px | yatay=' + [int][math]::Ceiling($sv.ScrollableWidth) + ' px')
            if ($sh -gt 0) { Write-Host ('SELFTEST UYARI: baglantilar sayfasi ' + $sh + ' px tasma -> dikey kaydirma cubugu cikiyor') -ForegroundColor Red }
            else { Write-Host 'Baglantilar sayfasi dikey kaydirma cubugu yok (tam sigdi)' -ForegroundColor Green }
            if ([math]::Ceiling($sv.ScrollableWidth) -gt 0) { Write-Host 'SELFTEST UYARI: ust bar yatay tasma yapiyor (dugme kisiyor olabilir)' -ForegroundColor Red }
            $hdr = $script:Win.FindName('BtnReboot')
            if ($hdr) {
                $r = $hdr.PointToScreen((New-Object System.Windows.Point(0, 0)))
                $right = [System.Windows.SystemParameters]::PrimaryScreenWidth
                Write-Host ('Ust bar sag kenar: yeniden baslat dugmesi x=' + [int]$r.X + ' / ekran ' + [int]$right + ' -> ' + $(if ($r.X -lt $right) { 'ekran icinde' } else { 'KIRPILDI' }))
                if ($r.X -ge $right) { Write-Host 'SELFTEST UYARI: ust bar ekrandan tasma yapiyor' -ForegroundColor Red }
            }
            Write-Host ('Pencere simgesi: ' + $(if ([string]$script:Win.Tag -eq 'icon-ok') { 'proje simgesi (PowerShell amblemi degil)' } else { 'varsayilan' }))
        } catch { Write-Host ('Sayfa kaydirma olcumu hatasi: ' + $_.Exception.Message) -ForegroundColor Red }
        $bx = $script:CheckBusy
        $bs = $script:CheckBusySince
        $script:CheckBusy = $true
        $script:CheckBusySince = (Get-Date).AddSeconds(-7)
        Update-Countdown
        $busyText = [string](El $script:Win 'TxtNext').Text
        $busyBtn = [string](El $script:Win 'BtnCheck').Content
        $busySub = [string](El $script:Win 'TxtConnSub').Text
        $script:CheckBusy = $bx
        $script:CheckBusySince = $bs
        Update-Countdown
        Write-Host ('Elle denetleme durumu (kuru test, surec baslatilmadi): sayac="' + $busyText + '" | dugme="' + $busyBtn + '" | alt satir="' + $busySub + '"')
        if ($busyText -match 'Denetleniyor' -and $busyBtn -match 'Denetleniyor' -and $busySub -match 'DENETLENIYOR') { Write-Host 'Elle denetleme durumu dogrulandi (sayac + dugme + alt satir)' -ForegroundColor Green }
        else { Write-Host 'SELFTEST UYARI: elle denetleme sirasinda sayac/dugme guncellenmiyor!' -ForegroundColor Red }
        # surec bitisini yakalama (1 sn'lik sayac): zararsiz kisa omurlu surec ile dogrulanir
        $noop = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-Command', 'exit 0') -WindowStyle Hidden -PassThru
        $script:CheckBusy = $true
        $script:CheckBusySince = Get-Date
        $script:CheckProcs = @($noop)
        $waited = 0
        while ((Test-ManualCheckRunning) -and $waited -lt 20000) { Start-Sleep -Milliseconds 250; $waited += 250 }
        $detected = -not (Test-ManualCheckRunning)
        Write-Host ('Denetleme bitis yakalama testi: bitti=' + $detected + ' (' + $waited + ' ms, surec PID ' + $noop.Id + ')')
        if ($detected) { Complete-ManualCheck; Write-Host ('Elle denetleme bitisi dogrulandi: dugme="' + [string](El $script:Win 'BtnCheck').Content + '" | sayac="' + [string](El $script:Win 'TxtNext').Text + '"') -ForegroundColor Green }
        else { $script:CheckBusy = $false; $script:CheckProcs = @(); Write-Host 'SELFTEST UYARI: surec bitisi yakalanamadi (sayac islevi calismiyor olabilir)!' -ForegroundColor Red }
    } catch { Write-Host ('Sayac testi hata: ' + $_.Exception.Message) -ForegroundColor Red }
    Write-Host ('Baglanti satiri: ' + (El $script:Win 'ConnList').Items.Count + ' | kart: ' + (El $script:Win 'Cards').Items.Count + ' | bekleyen is: ' + (El $script:Win 'ActionList').Items.Count + ' | ayar satiri: ' + (El $script:Win 'SettingsPanel').Children.Count)
    try {
        $found = @(Find-AllControls $w)
        $keys = @($found | Where-Object { $_.ToolTip -is [string] -and ([string]$_.ToolTip) -ne '' })
        $enums = @($found | Where-Object { $_.ToolTip -is [string] -and ([string]$_.ToolTip).StartsWith('enum|') })
        $days = @($found | Where-Object { $_.ToolTip -is [string] -and ([string]$_.ToolTip).StartsWith('days|') })
        Write-Host ('Find-AllControls: toplam=' + $found.Count + ' | ayar anahtarli=' + $keys.Count + ' | enum=' + $enums.Count + ' | gun dugmeleri=' + $days.Count + ' (B2 olcumu: 0 olmamali)')
        if ($keys.Count -lt 10) { Write-Host 'SELFTEST UYARI: Save-Settings ayar alanlarini goremiyor!' -ForegroundColor Red } else { Write-Host 'Ayarlar sayfasi kontrolleri kaydedilebilir durumda' -ForegroundColor Green }
    } catch { Write-Host ('Find-AllControls testi hata: ' + $_.Exception.Message) -ForegroundColor Red }
    $menuCount = 0
    if ($script:TrayItems) { $menuCount = $script:TrayItems.Count }
    Write-Host ('Tepsi menusu ogeleri: ' + $menuCount)
    try {
        $ctrls = @(Find-AllControls $w)
        $buttons = @($ctrls | Where-Object { $_ -is [System.Windows.Controls.Button] })
        $toggles = @($buttons | Where-Object { $_.ToolTip -is [string] -and $_.ToolTip -ne '' -and ($_.ToolTip -notlike 'days|*') -and ($_.ToolTip -notlike 'enum|*') -and ($_.Content -eq 'AÇIK' -or $_.Content -eq 'KAPALI' -or $_.Content -eq 'ACIK' -or $_.Content -eq 'KAPALI') })
        $dayBtns = @($buttons | Where-Object { $_.ToolTip -is [string] -and $_.ToolTip -like 'days|*' })
        $enums = @($ctrls | Where-Object { $_.ToolTip -is [string] -and $_.ToolTip -like 'enum|*' })
        $xamlNamed = @($ctrls | Where-Object { $_.Name -match '^Btn' })
        $actionBtns = @($script:ActionButtons)
        Write-Host ('ARAYUZ DENETIMI: dugme=' + $buttons.Count + ' | islem dugmesi=' + $actionBtns.Count + ' | acik/kapali anahtar=' + $toggles.Count + ' | gun dugmesi=' + $dayBtns.Count + ' | secim grubu=' + $enums.Count + ' | adlandirilmis dugme=' + $xamlNamed.Count)
        $unwired = @()
        if ($actionBtns.Count -ne 10) { $unwired += 'islem dugmesi sayisi 10 degil (' + $actionBtns.Count + ')' }
        if ($toggles.Count -lt 10) { $unwired += 'acik/kapali anahtar sayisi dusuk (' + $toggles.Count + ')' }
        if ($dayBtns.Count -lt 7) { $unwired += 'gun dugmesi eksik (' + $dayBtns.Count + ')' }
        if ($enums.Count -lt 2) { $unwired += 'secim grubu eksik (' + $enums.Count + ')' }
        $xamlNamed | ForEach-Object { Write-Host ('   dugme: ' + $_.Name + ' = "' + $_.Content + '"') }
        if ($unwired.Count -eq 0) { Write-Host 'ARAYUZ: buton/toggle/menu eksigi yok' -ForegroundColor Green }
        else { $unwired | ForEach-Object { Write-Host ('SELFTEST UYARI: ' + $_) -ForegroundColor Red } }
        if ($ClickTest) {
        $probe = @($actionBtns | Where-Object { $_.Tag -eq 'resetstate' })[0]
        if ($probe) {
            $script:ActionLog = @()
            $probe.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
            Start-Sleep -Milliseconds 400
            $hit = (@($script:ActionLog) -contains 'resetstate')
            Write-Host ('Dugme tiklamasi testi (resetstate calisti mi): ' + $hit)
            if (-not $hit) { Write-Host 'SELFTEST UYARI: dugme tiklamasi isleyiciye ulasmadi!' -ForegroundColor Red } else { Write-Host 'Dugme baglantisi dogrulandi' -ForegroundColor Green }
        }
        $t0 = @($toggles)[0]
        if ($t0) {
            $before = [bool]$t0.Tag
            $t0.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
            Start-Sleep -Milliseconds 300
            $after = [bool]$t0.Tag
            Write-Host ('Anahtar (toggle) testi: ' + $before + ' -> ' + $after)
            if ($before -eq $after) { Write-Host 'SELFTEST UYARI: anahtar degismiyor!' -ForegroundColor Red } else { Write-Host 'Anahtar baglantisi dogrulandi' -ForegroundColor Green }
        }
        $nav = El $w 'NavSettings'
        $nav.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
        Start-Sleep -Milliseconds 400
        $vis = (El $script:Win 'PageSettings').Visibility
        Write-Host ('Menu (nav) testi: Ayarlar sayfasi gorunur=' + $vis)
        if ($vis -ne 'Visible') { Write-Host 'SELFTEST UYARI: menu sayfayi acmadi!' -ForegroundColor Red } else { Write-Host 'Menu baglantisi dogrulandi' -ForegroundColor Green }

        $reload = El $w 'BtnReload'
        $settingsPanel = El $w 'SettingsPanel'
        $before = @($settingsPanel.Children).Count
        $reload.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
        Start-Sleep -Milliseconds 700
        $after = @($settingsPanel.Children).Count
        Write-Host ('Dugme (Formu yenile) testi: ayar satiri ' + $before + ' -> ' + $after)
        if ($after -lt 10) { Write-Host 'SELFTEST UYARI: Formu yenile butonu calismadi!' -ForegroundColor Red } else { Write-Host 'Formu yenile butonu dogrulandi' -ForegroundColor Green }

        $ctrls = @(Find-AllControls $w)
        $tbInterval = @($ctrls | Where-Object { $_.ToolTip -is [string] -and $_.ToolTip -eq 'IntervalMinutes' })[0]
        if ($tbInterval) {
            $orig = $tbInterval.Text
            $cfgPath = Join-Path $env:ProgramData 'RemoteWatchdog\config.json'
            $before2 = (Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json).IntervalMinutes
            $tbInterval.Text = '7'
            Save-Settings -Quiet
            Start-Sleep -Milliseconds 300
            $after2 = (Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json).IntervalMinutes
            Write-Host ('Input + kaydetme testi: IntervalMinutes ' + $before2 + ' -> ' + $after2 + ' (formda ' + $tbInterval.Text + ')')
            if ([string]$after2 -ne '7') {
                Write-Host 'SELFTEST UYARI: input degeri config.json dosyasina yazilmadi!' -ForegroundColor Red
            } else {
                Write-Host 'Input degeri aliniyor ve config.json dosyasina yaziliyor' -ForegroundColor Green
                $tbInterval.Text = [string]$before2
                Save-Settings -Quiet
                $back = (Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json).IntervalMinutes
                Write-Host ('Eski deger geri yuklendi: ' + $back)
            }
        } else { Write-Host 'SELFTEST UYARI: IntervalMinutes input alani bulunamadi' -ForegroundColor Red }
        } else { Write-Host 'TIKLAMA TESTLERI ATLANDI (-ClickTest verilmedi; panelde hicbir butona basilmadi)' -ForegroundColor DarkGray }
    } catch { Write-Host ('Arayuz denetimi hata: ' + $_.Exception.Message) -ForegroundColor Red }
    $before = $script:Silent
    $silentItem = $null
    if ($script:TrayItems) { $silentItem = @($script:TrayItems | Where-Object { $_.Text -eq 'Sessiz mod' })[0] }
    if ($silentItem -and $ClickTest) {
        try {
            $silentItem.PerformClick()
            $after = $script:Silent
            Write-Host ('Sessiz mod testi: ' + $before + ' -> ' + $after + ' | isaretli=' + $silentItem.Checked + ' | registry=' + ((Get-ItemProperty -Path $RunKey -Name ($RunName + 'Silent') -ErrorAction SilentlyContinue).($RunName + 'Silent')))
            if ($after -eq $before) { Write-Host 'SELFTEST UYARI: sessiz mod degismedi!' -ForegroundColor Red } else { Write-Host 'Sessiz mod calisiyor' -ForegroundColor Green }
        } catch { Write-Host ('Sessiz mod testi hata: ' + $_.Exception.Message) -ForegroundColor Red }
    } else { Write-Host 'Sessiz mod menusu bulunamadi!' -ForegroundColor Red }

    if ($RepairTest) {
        $script:RepairTestLast = ''
        $script:RepairTickCount = 0
        try {
            Write-Host '--- CANLI AG ONARIM IZI TESTI (gercek onarim calisir; ag sagliysa kademe uygulanmaz) ---'
            $rb = El $w 'BtnRepairNet'
            if (-not $rb) {
                Write-Host 'SELFTEST UYARI: BtnRepairNet bulunamadi!' -ForegroundColor Red
            } else {
                $rb.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
                $deadline = (Get-Date).AddSeconds(200)
                $sawWin = $false
                while ((Get-Date) -lt $deadline) {
                    Wait-Dispatcher -Ms 500
                    if ($script:RepairWin -and -not $sawWin) {
                        $sawWin = $true
                        Write-Host ('Canli pencere acildi: baslik="' + $script:RepairWin.Title + '" | canli metin kutusu=' + [bool]$script:RepairLiveBox)
                    }
                    $tbx = $script:RepairLiveBox
                    if ($tbx) {
                        $t = [string]$tbx.Text
                        if ($t -and $t -ne $script:RepairTestLast) {
                            $script:RepairTestLast = $t
                            Write-Host ('  canli: ' + (@($t -split "`r`n" | Where-Object { $_ -match '\S' })[-1]))
                        }
                    }
                    if (-not $script:RepairRunning) { break }
                }
                $txt = ''
                $stat = ''
                if ($script:RepairWin) {
                    if ($script:RepairLiveBox) { $txt = [string]$script:RepairLiveBox.Text }
                    if ($script:RepairStatusBox) { $stat = [string]$script:RepairStatusBox.Text }
                }
                $lc = @($txt -split "`r`n" | Where-Object { $_ -match '\S' }).Count
                Write-Host ('Canli iz sonucu: pencere=' + $sawWin + ' | satir=' + $lc + ' | durum="' + $stat + '"')
                foreach ($l in @($txt -split "`r`n")) { if ($l -match '\S') { Write-Host ('   iz | ' + $l) } }
                if ($PreviewPath -and $script:RepairWin) {
                    try {
                        $rp = [System.IO.Path]::ChangeExtension($PreviewPath, '.repair.png')
                        $script:RepairWin.UpdateLayout()
                        Wait-Dispatcher -Ms 300
                        $r2 = New-Object System.Windows.Media.Imaging.RenderTargetBitmap(640, 420, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
                        $r2.Render($script:RepairWin.Content)
                        $e2 = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
                        $e2.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($r2))
                        $f2 = [System.IO.File]::Create($rp)
                        $e2.Save($f2)
                        $f2.Close()
                        Write-Host ('Canli onarim penceresi onizlemesi yazildi: ' + $rp)
                    } catch { Write-Host ('Onizleme hatasi: ' + $_.Exception.Message) }
                }
                if (-not $sawWin) { Write-Host 'SELFTEST UYARI: canli onarim penceresi acilmadi!' -ForegroundColor Red }
                elseif ($lc -lt 2) { Write-Host 'SELFTEST UYARI: canli izde satir gorunmuyor!' -ForegroundColor Red }
                elseif ($txt -notmatch 'elle ag onarimi basladi') { Write-Host 'SELFTEST UYARI: canli izde baslangic satiri yok!' -ForegroundColor Red }
                elseif ($txt -notmatch 'ag onarimi bitti') { Write-Host 'SELFTEST UYARI: canli izde bitis satiri yok (zaman asimi?)!' -ForegroundColor Red }
                else { Write-Host 'Canli ag onarim izi dogrulandi (baslangic + bitis satirlari ekranda)' -ForegroundColor Green }
                Close-RepairWindow
            }
        } catch { Write-Host ('Canli onarim izi testi hata: ' + $_.Exception.Message) -ForegroundColor Red }
    }

    try {
        $w.Show()
        Start-Sleep -Milliseconds 400
        $w.Close()
        Start-Sleep -Milliseconds 400
        $stillHere = (-not $w.IsLoaded) -or ($w.IsVisible -eq $false)
        Write-Host ('X ile kapatma testi: pencere gorunur=' + $w.IsVisible + ' | iptal edildi=' + $stillHere + ' | tray simgesi=' + $(if ($script:Icon.Visible) { 'VAR' } else { 'YOK' }))
        if ($w.IsVisible) { Write-Host 'SELFTEST UYARI: pencere kapanmadi!' -ForegroundColor Red } else { Write-Host 'X kapatma davranisi dogru ( pencere gizlendi, tray ayakta)' -ForegroundColor Green }
        $w.Show()
      } catch { Write-Host ('Kapatma testi hata: ' + $_.Exception.Message + ' | iz: ' + ($_.ScriptStackTrace -replace "`r?`n", ' <- ')) -ForegroundColor Red }
    $script:ExitRequested = $true
    $script:Icon.Visible = $false
    $script:Icon.Dispose()
    $w.Hide()
    $w.Close()
    exit 0
}

if ($TrayOnly -or $script:Background) { $script:Win.Hide() } else { Show-PanelWindow | Out-Null }
# Panel acilirken host'un biraktigi bekleyen anonsu 20 sn'lik sayaci beklemeden konus.
# (SelfTest yukarida exit eder; onizleme/test sirasinda ses cikmaz.)
try { Speak-PendingVoice } catch { Write-Trace ('bekleyen anons hatasi: ' + $_.Exception.Message) }
# Son pencere kapansa bile tepsi/izleme ayakta kalsin (kapalisa program kapanirdi)
try { $script:Win.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown } catch { }
try { [System.Windows.Threading.Dispatcher]::Run() }
catch { Write-Trace ('dispatcher durdu: ' + $_.Exception.Message) }
finally { try { $script:Mutex.ReleaseMutex() } catch { } }
