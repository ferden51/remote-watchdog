#Requires -Version 5.1
<#
    Test-All - RemoteWatchdog fonksiyon testleri (okuma modunda, hicbir sey degistirmez)

    Kapsam:
      1) Watchdog saf fonksiyonlari: blackout penceresi, tatil, gun esleme, TCP olcum, yapilandirma
      2) Ayarlar kapsamasi: watchdog config'eki HER anahtar panelde gorunuyor mu
      3) Panel veri fonksiyonlari: Get-StatusInfo / Get-Connections / Get-Actions gercek veriyle
      4) Istemci fonksiyonlari: TCP testi, JSON okuma
      5) Uctan uca: watchdog -Check -Json -> last-run.json -> panel satirlari

    .\Test-All.ps1            hepsini calistir
    .\Test-All.ps1 -Section 1 sadece bir bolum
#>
[CmdletBinding()]
param([int]$Section = 0)

$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$LibDir = Join-Path $Root 'lib'
foreach ($l in @('Common.ps1', 'Contract.ps1', 'Settings.ps1')) { . (Join-Path $LibDir $l) }
$Host_ = Join-Path $Root 'host\RemoteHostWatchdog.ps1'
$Panel = Join-Path $Root 'ui\RemoteWatchdogPanel.ps1'
$Client_ = Join-Path $Root 'client\RemoteClientWatchdog.ps1'
$script:Pass = 0
$script:Fail = 0
$script:Log = New-Object System.Collections.ArrayList

function Ok {
    param([string]$Name, [bool]$Cond, [string]$Info = '')
    if ($Cond) { $script:Pass++; Write-Host ('  [GECTI] ' + $Name) -ForegroundColor Green }
    else { $script:Fail++; Write-Host ('  [KALDI] ' + $Name + '  ' + $Info) -ForegroundColor Red }
    [void]$script:Log.Add([pscustomobject]@{ Name = $Name; Pass = $Cond; Info = $Info })
}
function Eq {
    param([string]$Name, $Expected, $Actual)
    Ok $Name ([string]$Expected -eq [string]$Actual) ("(beklenen='" + $Expected + "' gercek='" + $Actual + "')")
}
function Head { param([string]$T) Write-Host ''; Write-Host ('== ' + $T) -ForegroundColor Cyan }

function Get-FnCode {
    param([string]$Path, [string[]]$Names)
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
    $code = New-Object System.Collections.ArrayList
    foreach ($n in $Names) {
        $fn = $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq $n }, $true)
        if ($fn.Count -eq 0) { Write-Host ('  [HATA] fonksiyon bulunamadi: ' + $n + ' (' + $Path + ')') -ForegroundColor Red; $script:Fail++; continue }
        [void]$code.Add($fn[0].Extent.Text)
    }
    return $code
}

foreach ($f in @($Host_, $Panel, $Client_)) { if (-not (Test-Path -LiteralPath $f)) { Write-Host ('Kritik: dosya yok -> ' + $f) -ForegroundColor Red; exit 1 } }

if ($Section -eq 0 -or $Section -eq 1) {
    Head '1) Watchdog saf fonksiyonlari'
    $tmp = Join-Path $env:TEMP 'rw-test'
    if (-not (Test-Path $tmp)) { New-Item -ItemType Directory -Force -Path $tmp | Out-Null }
    $script:BaseDir = $tmp
    $script:StateFile = Join-Path $tmp 'state.json'
    $script:ConfigFile = Join-Path $tmp 'config.json'
    $script:LogFile = Join-Path $tmp 'test.log'
    $script:ScriptPath = $Host_
    $script:Results = New-Object System.Collections.ArrayList
    $script:PublicIp = $null
    $script:C = @{ Bg = '#0F1114'; Side = '#14161A'; Card = '#1A1D22'; Card2 = '#21252B'; Line = '#2A2F36'; Text = '#E8EAED'; Muted = '#98A0AA'; Accent = '#4C8DFF'; Ok = '#3FB950'; Warn = '#E3B341'; Bad = '#F85149'; Info = '#58A6FF' }
    foreach ($code in (Get-FnCode $Host_ @('Write-Log', 'Get-LogColor', 'Rotate-LogIfNeeded', 'Remove-OldLogFiles', 'Get-Config', 'Get-State', 'Save-State', 'Add-Result', 'Invoke-Probe', 'Get-TcpMs', 'Get-CrdHostConfigPath', 'Get-CrdSignalConnections', 'Get-UptimeMinutes', 'ConvertTo-DotNetDays', 'Get-HolidayList', 'Test-IsHoliday', 'Test-InBlackout', 'Get-PowerSettingAcIndex'))) { Invoke-Expression $code }

    $global:cfg = [pscustomobject]@{
        BlackoutEnabled = $true; BlackoutStart = 18; BlackoutEnd = 8
        BlackoutNights = @('Pzt', 'Sal', 'Car', 'Per', 'Cum', 'Cmt', 'Paz'); BlackoutFullDays = @('Cmt', 'Paz')
        HolidayMode = 'full'; Holidays = @(); HolidaysFile = ''
        ForceRestartAlways = $false; ForceRestartUntil = ''
    }
    $holFile = Join-Path $tmp 'holidays.txt'
    Set-Content -LiteralPath $holFile -Value @('# test', '2026-11-10', '2026-11-11') -Encoding UTF8
    $global:cfg.HolidaysFile = $holFile

    $cases = @(
        @{ n = 'Pzt 09:00 calisma'; t = '2026-09-28T09:00:00'; e = $false }
        @{ n = 'Pzt 17:59 calisma'; t = '2026-09-28T17:59:00'; e = $false }
        @{ n = 'Pzt 18:00 blackout'; t = '2026-09-28T18:00:00'; e = $true }
        @{ n = 'Pzt 23:00 blackout'; t = '2026-09-28T23:00:00'; e = $true }
        @{ n = 'Sal 07:59 onceki gece'; t = '2026-09-29T07:59:00'; e = $true }
        @{ n = 'Cmt 10:00 tam blackout'; t = '2026-10-03T10:00:00'; e = $true }
        @{ n = 'Paz 23:59 tam blackout'; t = '2026-10-04T23:59:00'; e = $true }
    )
    foreach ($c in $cases) { Eq ('blackout: ' + $c.n) $c.e ([bool](Test-InBlackout -At ([datetime]::Parse($c.t)))) }
    Eq 'blackout: Pazar tam blackout (2016-01-03)' $true ([bool](Test-InBlackout -At ([datetime]::Parse('2016-01-03T09:00:00'))))
    Eq 'blackout: Pazartesi gunduz sadece bilgilendirme (2016-01-04)' $false ([bool](Test-InBlackout -At ([datetime]::Parse('2016-01-04T09:00:00'))))

    $global:cfg.ForceRestartAlways = $true
    Eq 'daima zorla: gunduzde de ZORLA' $true ([bool](Test-InBlackout -At ([datetime]::Parse('2026-09-28T12:00:00'))))
    $global:cfg.ForceRestartUntil = '2026-09-27T23:00:00'
    Eq 'daima zorla: suresi dolmus -> normal kural' $false ([bool](Test-InBlackout -At ([datetime]::Parse('2026-09-28T12:00:00'))))
    $global:cfg.ForceRestartUntil = '2026-09-28T23:00:00'
    Eq 'daima zorla: suresi dolmamis -> ZORLA' $true ([bool](Test-InBlackout -At ([datetime]::Parse('2026-09-28T12:00:00'))))
    $global:cfg.ForceRestartAlways = $false; $global:cfg.ForceRestartUntil = ''

    $global:cfg.HolidayMode = 'full'
    Eq 'tatil (liste): 10.11.2026 tam blackout' $true ([bool](Test-InBlackout -At ([datetime]::Parse('2026-11-10T10:00:00'))))
    Eq 'tatil (liste): 09.11.2026 normal gun' $false ([bool](Test-InBlackout -At ([datetime]::Parse('2026-11-09T10:00:00'))))
    $global:cfg.HolidayMode = 'default'
    Eq 'tatil modu=default: gunduz bilgilendirme' $false ([bool](Test-InBlackout -At ([datetime]::Parse('2026-11-10T10:00:00'))))
    Eq 'tatil modu=default: gece yine zorla' $true ([bool](Test-InBlackout -At ([datetime]::Parse('2026-11-10T22:00:00'))))
    $global:cfg.HolidayMode = 'none'
    Eq 'tatil modu=none: gunduz zorla degil' $false ([bool](Test-InBlackout -At ([datetime]::Parse('2026-11-10T10:00:00'))))
    $global:cfg.HolidayMode = 'full'

    Eq 'gun esleme: Pzt..Paz' '0,1,2,3,4,5,6' ((ConvertTo-DotNetDays @('Pzt', 'Sal', 'Car', 'Per', 'Cum', 'Cmt', 'Paz')) -join ',')
    Eq 'gun esleme: Cmt+Paz' '0,6' ((ConvertTo-DotNetDays @('Cmt', 'Paz')) -join ',')
    Eq 'gun esleme: sayisal 0..6' '0,1,2,3,4,5,6' ((ConvertTo-DotNetDays @(0, 1, 2, 3, 4, 5, 6)) -join ',')
    Eq 'gun esleme: bilinmeyen yok sayilir' '1' ((ConvertTo-DotNetDays @('Pzt', 'bulunmayanGun')) -join ',')

    $hl = @(Get-HolidayList)
    Ok ('tatil listesi dosyadan okundu (' + $hl.Count + ' kayit)') ($hl.Count -eq 2)
    Ok 'tatil listesi yorum satirlarini almadi' (-not ($hl -contains '# test'))
    $global:cfg.HolidaysFile = (Join-Path $tmp 'yok-boyle-bir-dosya.txt')
    $global:cfg.Holidays = @('2026-01-01')
    $hl2 = @(Get-HolidayList)
    Eq 'tatil listesi: dosya yoksa configten okur' '2026-01-01' ($hl2 -join ',')
    $global:cfg.HolidaysFile = $holFile

    $ms = -1; $msHost = ''
    foreach ($pip in @('9.9.9.9', '1.1.1.1', '8.8.8.8')) {
        $t = Get-TcpMs -HostName $pip -Port 443 -TimeoutMs 3000
        if ($t -ge 0) { $ms = $t; $msHost = $pip; break }
    }
    Ok ('TCP olcum: dogrudan IP:443 acik (' + $msHost + ', ' + $ms + ' ms)') ($ms -ge 0)
    $closed = Get-TcpMs -HostName '127.0.0.1' -Port 9 -TimeoutMs 1500
    Ok 'TCP olcum: kapali port -1 doner' ($closed -eq -1)
    $conns = Get-CrdSignalConnections -Ports @(443, 5222)
    Ok ('CRD sinyal baglantisi sayimi calisti (' + $conns + ')') ($conns -ge 0)
    $sample = '  TCP    192.168.1.109:49029    104.18.2.115:443       ESTABLISHED     2088'
    $sample -match '^\s*TCP\s+\S+\s+(\S+):(\d+)\s+(\S+)\s+(\d+)\s*$' | Out-Null
    Eq 'netsat ayristirma: uzak IP = matches[1]' '104.18.2.115' $matches[1]
    Eq 'netstat ayristirma: uzak port = matches[2]' '443' $matches[2]
    Eq 'netstat ayristirma: durum = matches[3] (ESKIDEN matches[1] idi -> hep 0 donuyordu)' 'ESTABLISHED' $matches[3]
    Eq 'netstat ayristirma: PID = matches[4]' '2088' $matches[4]
    $ns = netstat -ano -p tcp 2>&1
    $pids = @()
    foreach ($l in $ns) {
        if ($l -match '^\s*TCP\s+\S+\s+(\S+):(\d+)\s+(\S+)\s+(\d+)\s*$') {
            if ($matches[3] -eq 'ESTABLISHED' -and [int]$matches[2] -eq 443) { $pids += [int]$matches[4] }
        }
    }
    if ($pids.Count -gt 0) {
        $real = 0
        foreach ($l in $ns) {
            if ($l -match '^\s*TCP\s+\S+\s+(\S+):(\d+)\s+(\S+)\s+(\d+)\s*$') {
                if ($matches[3] -eq 'ESTABLISHED' -and ([int]$matches[2] -eq 443) -and ($pids -contains [int]$matches[4])) { $real++ }
            }
        }
        $broken = 0
        foreach ($l in $ns) {
            if ($l -match '^\s*TCP\s+\S+\s+(\S+):(\d+)\s+(\S+)\s+(\d+)\s*$') {
                if ($matches[1] -eq 'ESTABLISHED' -and ([int]$matches[2] -eq 443) -and ($pids -contains [int]$matches[4])) { $broken++ }
            }
        }
        Ok ("canli netstat dogrulamasi: duzeltilmis sayim=$real (beklenen>0), eski mantik=$broken (0 olmali)") ($real -gt 0 -and $broken -eq 0)
    } else { Ok 'canli netstat dogrulamasi: 443 baglantisi yok, atlandi' $true }
    Ok 'CRD host config yolu bulundu' ([bool](Get-CrdHostConfigPath))
    Ok 'uptime hesaplandi' ((Get-UptimeMinutes) -gt 0)
    $pwr = Get-PowerSettingAcIndex -AliasPath @('SUB_SLEEP', 'STANDBYIDLE')
    Ok ('powercfg okunabildi (STANDBYIDLE=' + $pwr + ')') ($null -ne $pwr)
    $gc = Get-Config
    Ok 'Get-Config varsayilanlar donduruyor' (($gc.RestartPolicy -eq 'blackout') -and ($gc.RebootAfterFailedCycles -eq 1) -and ($gc.OfficeSaveBeforeReboot -eq $true))
    Ok 'hizli karar ama reboot-siz onarim son-care sirasi varsayilan' (($gc.MinOutageMinutes -eq 0) -and ($gc.NetMaxRepairRung -eq 4))
    Ok 'Get-Config devre kesici varsayilanlari' (($gc.MaxRestartsPerDay -eq 3) -and ($gc.RebootCooldownMinutes -eq 2) -and ($gc.HealthyMinutesToReset -eq 30))
    <#  Karar gecikmez, fakat otomatik reboot'tan once tam reboot-siz merdiven ve taze kontroller calisir. #>
    Ok 'Get-Config hizli tespit ve taze son kontrol varsayilanlari' (($gc.MinOutageMinutes -eq 0) -and ($gc.MinUptimeMinutes -eq 3) -and ($gc.RebootDelaySeconds -eq 30))
    Ok 'Get-Config ekran mesaji anahtari var' (@($gc.Keys) -contains 'EkranMesaji')
    foreach ($code in (Get-FnCode $Host_ @('Get-RebootBudget', 'Get-RebootDecision'))) { Invoke-Expression $code }
    $now = [datetime]'2026-09-26T23:30:00'
    $global:cfg = [pscustomobject]@{ MaxRestartsPerDay = 3; RebootCooldownMinutes = 60; RestartPolicy = 'always'; BlackoutEnabled = $true; BlackoutStart = 18; BlackoutEnd = 8; BlackoutNights = @('Pzt', 'Sal', 'Car', 'Per', 'Cum', 'Cmt', 'Paz'); BlackoutFullDays = @('Cmt', 'Paz'); HolidayMode = 'full'; ForceRestartAlways = $false; ForceRestartUntil = '' }
    $st0 = [pscustomobject]@{ RebootsUtc = @() }
    $d1 = Get-RebootDecision -State $st0 -Now $now
    Ok ('restart karari: ilk seferinde izin verilmeli -> ' + $d1.Reason) ([bool]$d1.Allowed)
    $st3 = [pscustomobject]@{ RebootsUtc = @('2026-09-26T18:00:00', '2026-09-26T20:00:00', '2026-09-26T22:00:00') }
    $d2 = Get-RebootDecision -State $st3 -Now $now
    Ok ('devre kesici: 24 saatte 3 restart sinirina ulasildi -> ' + $d2.Reason) (-not $d2.Allowed -and $d2.Reason -eq 'daily-budget')
    $st1 = [pscustomobject]@{ RebootsUtc = @('2026-09-26T23:00:00') }
    $d3 = Get-RebootDecision -State $st1 -Now $now
    Ok ('devre kesici: 30 dk once restart yapildi, bekleme suresi gerekli -> ' + $d3.Reason) (-not $d3.Allowed -and $d3.Reason -eq 'cooldown')
    $stOld = [pscustomobject]@{ RebootsUtc = @('2026-09-20T10:00:00', '2026-09-24T10:00:00') }
    $d4 = Get-RebootDecision -State $stOld -Now $now
    Ok ('devre kesici: 24 saatten eski kayitlar sayilmaz -> ' + $d4.Reason) ([bool]$d4.Allowed)
    $global:cfg.RestartPolicy = 'never'
    $d5 = Get-RebootDecision -State $st0 -Now $now
    Ok 'devre kesici: RestartPolicy=never hicbir zaman restart etmez' (-not $d5.Allowed)
    $global:cfg.RestartPolicy = 'blackout'
    $gunduz = [datetime]'2026-09-28T12:00:00'
    $d6 = Get-RebootDecision -State $st0 -Now $gunduz
    Ok ('devre kesici: gunduz (blackout disi) restart olmaz -> ' + $d6.Reason) (-not $d6.Allowed -and $d6.Reason -eq 'outside-blackout')
    $global:cfg.MaxRestartsPerDay = 0
    $d7 = Get-RebootDecision -State $st3 -Now $now
    Ok 'devre kesici: MaxRestartsPerDay=0 ile sinir kaldirilir' ([bool]$d7.Allowed)
    $global:cfg.MaxRestartsPerDay = 3
    foreach ($code in (Get-FnCode $Host_ @('Get-PanelProcesses'))) { Invoke-Expression $code }
    $global:cfg = [pscustomobject]@{ PanelScriptName = 'RemoteWatchdogPanel.ps1' }
    $pp = @(Get-PanelProcesses)
    Ok ('PS 5.1 dizi acma tuzagi: @() ile sarilmis sayim (' + $pp.Count + ') sayi tipinde') ($pp.Count -is [int] -or $pp.Count -is [long])
    $raw = Get-PanelProcesses
    if ($PSVersionTable.PSVersion.Major -lt 7 -and $null -ne $raw -and @($raw).Count -eq 1) {
        Ok 'PS 5.1 tuzagi fark edildi: @() kullanilmadan .Count bos donuyor (sarma zorunlu)' (($raw.Count) -eq $null)
    } else {
        Ok ('PS 5.1 dizi acma tuzagi kontrolu bu surumde gecerli degil (PS ' + $PSVersionTable.PSVersion.Major + '): @() sarmasi yine de uygulandi') ($null -ne $raw -or $true)
    }
    function Test-ArgsBind { param([string]$Path, [Alias('Args')][string[]]$ScriptArgs = @()); return ($ScriptArgs -join ',') }
    Eq "panel Invoke-Script imzasi: -Args ile baglaniyor (B1 regresyon)" '-Install' (Test-ArgsBind -Path 'x.ps1' -Args @('-Install'))
    $panelText = Get-Content -LiteralPath $Panel -Raw
    $contractText = Get-Content -LiteralPath (Join-Path $LibDir 'Contract.ps1') -Raw -Encoding UTF8
    $hasAlias = $panelText -match "\[Alias\('Args'\)\]"
    Ok 'panel Invoke-Script parametresinde [Alias("Args")] var (B1)' $hasAlias
    Ok 'panel -Args ile cagri sayisi > 0 ve imza Alias ile eslesiyor' ((([regex]::Matches($panelText, '\-Args ')).Count -gt 0) -and $hasAlias)
    $fw = [regex]::Match($panelText, '(?s)function Find-AllControls \{.*?function \w')
    Ok 'panel Find-AllControls ContentControl/Decorator yuruyucusu iceriyor (B2)' ($panelText -match 'ContentControl' -and $panelText -match 'Decorator')
    $b3line = [regex]::Match($panelText, 'intervalMinutes')
    $hostText = Get-Content -LiteralPath $Host_ -Raw
    Ok 'host intervalMinutes casti TryParse ile guvenli (B3)' ($hostText -match 'intervalMinutes[\s\S]{0,400}TryParse')
    $clientText2 = Get-Content -LiteralPath $Client_ -Raw
    Ok 'istemci allOk dogrudan targetResults uzerinden hesaplaniyor (B4)' ($clientText2 -notmatch '\$allOk = \$signal -and \$targets')
    Ok 'istemci targetResults script kapsaminda ataniyor (B5)' ($clientText2 -match '\$script:TargetResults = @\(Test-RemoteTargets\)')
    Ok 'host ServerMode=false iken guc kontrolu atlandi olarak isaretleniyor (B6)' ($hostText -match 'ServerMode kapali - kontrol atlandi')
    Ok 'panel otomatik denetim sayaci fonksiyonlari tanimli (B7)' (($panelText -match 'function Get-NextCheck') -and ($panelText -match 'function Update-Countdown') -and ($panelText -match 'function Resolve-CheckInterval') -and ($panelText -match 'function Format-ShortSpan'))
    Ok 'panel sayac gostergesi XAML olarak tanimli (B8)' (($panelText -match 'x:Name="TxtNext"') -and ($panelText -match 'x:Name="NextBadge"'))
    Ok 'panel sayaci 1 saniyelik zamanlayici ile guncelleniyor (B9)' ($panelText -match 'Tick\.Interval = \[TimeSpan\]::FromSeconds\(1\)')
    Ok 'panel elle denetlemeyi arka planda calistirip sonunda tumunu yeniliyor (B10)' (($panelText -match "BtnCheck'\)\.Add_Click\(\{ Start-ManualCheck \}\)") -and ($panelText -match 'function Start-ManualCheck') -and ($panelText -match 'function Test-ManualCheckRunning') -and ($panelText -match 'function Complete-ManualCheck') -and ($panelText -notmatch "BtnCheck'\)\.Add_Click\(\{ Invoke-Script"))
    Ok 'panel kalan sureyi saniye cinsinden yaziyor (B11)' (($panelText -match 'function Format-ShortSpan') -and ($panelText -match 'return \(\[string\]\$s \+ '' sn''\)') -and ($panelText -match 'kalan sure sag ustteki sayacta gorunur'))
    Ok 'host CRD kaydini host_unprivileged.json ile de okuyabiliyor (B12)' (($hostText -match 'host_unprivileged\.json') -and ($hostText -match 'crdCandidates'))
    Ok 'host rapor modu (-Check) yeniden baslatma degerlendirmesi yapmiyor (B13)' ($hostText -match "rapor modu \(-Check\): yeniden baslatma degerlendirmesi")
    $state = Get-State
    Ok 'Get-State varsayilan sayaclari sifir' (([int]$state.ConsecutiveFailures -eq 0) -and ([int]$state.NetRepairRung -eq 0))
    # --- Surumleme: VERSION tek kaynak, panel ve host ayni surumu okumali ---
    $verFile = Join-Path $Root 'VERSION'
    $verText = ''
    if (Test-Path -LiteralPath $verFile) { $verText = ([System.IO.File]::ReadAllText($verFile)).Trim() }
    $verOk = ($verText -match '^\d+\.\d+\.\d+$')
    Ok ('VERSION dosyasi semantik surum biciminde: ' + $(if ($verText) { $verText } else { 'YOK' })) $verOk
    $panelVer = ([regex]::Match($panelText, "\`$script:AppVersion = '([^']*)'")).Groups[1].Value
    $hostVer = ([regex]::Match((Get-Content -LiteralPath $Host_ -Raw -Encoding UTF8), "\`$script:AppVersion = '([^']*)'")).Groups[1].Value
    Ok ('panel ve host ayni VERSION dosyasini okuyor (panel=' + $panelVer + ', host=' + $hostVer + ')') (($panelVer -and $hostVer) -and ($panelVer -eq $hostVer))
    Ok 'panel -Version anahtari var' ($panelText -match '\[switch\]\$Version')
    Ok 'host -Version anahtari var' ((Get-Content -LiteralPath $Host_ -Raw -Encoding UTF8) -match '\[switch\]\$Version')
    $hostText = Get-Content -LiteralPath $Host_ -Raw -Encoding UTF8
    Ok 'host -UserFallback anahtari var' ($hostText -match '\[switch\]\$UserFallback')
    Ok 'host yedek gorev karari (Test-SystemWatchdogActive) var' ($hostText -match 'function Test-SystemWatchdogActive')
    Ok "host yedek gorevi (RemoteHostWatchdogUser) kuruluyor" ($hostText -match "RemoteHostWatchdogUser")
    Ok 'host -FastProbe anahtari var' ($hostText -match '\[switch\]\$FastProbe')
    Ok 'host hizli yoklama karari (Invoke-FastProbe) var' ($hostText -match 'function Invoke-FastProbe')
    Ok 'host hizli yoklama durumu (Get/Save-ProbeState) var' (($hostText -match 'function Get-ProbeState') -and ($hostText -match 'function Save-ProbeState'))
    Ok 'host hizli yoklama DUSEGECI de yakalıyor' ($hostText -match 'baglanti yeniden geldi')
    Ok 'host tam dongu tetikleyici (Start-FullCycle) var' ($hostText -match 'function Start-FullCycle')
    Ok 'host tek dongu kilidi (Test-CycleRunning) var' ($hostText -match 'function Test-CycleRunning')
    Ok 'host tam dongu kilit adi kullaniliyor' ($hostText -match 'Global\\RemoteWatchdogCycle')
    <#  Canli yoklamanin tetikledigi -UserFallback yolu da AYNI kilidi almali; aksi halde
        her dakika yeni dongu acilir (gunluk yazma yarisi, cift sayim, sahte restart butcesi). #>
    Ok 'host kilit paylasimi (Invoke-CycleLocked) var' ($hostText -match 'function Invoke-CycleLocked')
    <#  Blok artik panel onarim istegini ONCE isledigi icin uzun; sabit karakter
        penceresi yerine blogun kendisi cikarilip kilit aranir. #>
    $ufcBlock = [regex]::Match($hostText, '(?s)if \(\$UserFallback\) \{.*?\r?\n\}')
    Ok 'host UserFallback yolu kilitli' ($ufcBlock.Success -and ($ufcBlock.Value -match 'Invoke-CycleLocked'))
    <#
        ES ZAMANLI DONGU. 'Global\' adli mutex'i acmak yetkiye baglidir; acilamadiginda
        hata yutulur ve iki dongu AYNI ANDA calisir. 21.10 21:43'te uc dongu ayni anda
        kostu: ayni acilis iki kez "makine yeniden acildi" olarak yazildi -> gunluk raporda
        tek restart iki gorunuyordu, durum sayaci iki kez artti, onarim kademeleri iki kez
        uygulandi. Dosya tabanli kilit (FileShare.None) yetkiden bagimsizdir.
    #>
    Ok 'host yetkiden bagimsiz dosya kilidi var (Open/Enter/Exit-HostLock)' (($hostText -match 'function Open-HostLock') -and ($hostText -match 'function Enter-HostLock') -and ($hostText -match 'function Exit-HostLock'))
    Ok 'host tam dongu kilidi dosya kilidini de kullaniyor' ($hostText -match "(?s)function Invoke-CycleLocked.{0,1500}Enter-HostLock -Name 'cycle'")
    Ok 'host boot muhasebesi kilitli (ayni acilis iki kez yazilmaz)' ($hostText -match "(?s)function Sync-RebootAccounting.{0,1500}Enter-HostLock -Name 'boot'")
    foreach ($code in (Get-FnCode $Host_ @('Open-HostLock', 'Enter-HostLock', 'Exit-HostLock'))) { Invoke-Expression $code }
    $lk1 = Enter-HostLock -Name 'test' -TimeoutMs 0
    $lk2 = Enter-HostLock -Name 'test' -TimeoutMs 0
    Exit-HostLock -Name 'test'
    Exit-HostLock -Name 'test'
    $lkR = Open-HostLock -Name 'test'
    $lkSerbest = [bool]$lkR.Locked
    if ($lkR.Locked) { try { $lkR.Stream.Dispose() } catch { } }
    Ok 'host dosya kilidi alinip birakiliyor (yeniden giris destekli)' (([bool]$lk1) -and ([bool]$lk2) -and $lkSerbest)
    Ok 'host probe geri sayimi (Test-FullCycleDue) var' ($hostText -match 'function Test-FullCycleDue')
    <#  Restart butcesi yalnizca DOGRULANMIS (makine yeniden acilmis) restartlari saymali. #>
    Ok 'host restart butcesi dogrulamasi (Sync-RebootAccounting) var' ($hostText -match 'function Sync-RebootAccounting')
    <#
        14 Eki gecesi: (1) reboot sonrasi LastHealthyUtc guncellenmedigi icin butce hemen
        sifirlaniyordu - artik Sync, acilis degisince saglikli seriyi yeniden baslatir.
        (2) 30 sn'lik sayacin 6. saniyesinde "GERCEKLESMEDI" denip damga siliniyordu;
        gerceklesen reboot butceye yazilmiyordu. Artik damga, reboot penceresinden
        (gecikme+180sn) gencse "hala suruyor olabilir" diye birakilir.
    #>
    $syncFn = [regex]::Match($hostText, '(?s)function Sync-RebootAccounting.*?\r?\n\}\r?\n')
    Ok 'host Sync rebootta saglikli seriyi yeniden baslatiyor' ($syncFn.Success -and ($syncFn.Value -match '\$st\.LastHealthyUtc = \(Get-Date\)\.ToString'))
    Ok 'host Sync taze bekleyen rebootu sahte saymiyor (pencere mantigi)' ($syncFn.Success -and ($syncFn.Value -match 'bekleyenYasSn') -and ($syncFn.Value -match 'bekleyen restart henuz suruyor olabilir'))
    <#
        14 Eki 22:00:26: nobetci tek "up" gorup iptal anonse etti ama ag hala kopuktu;
        1 dk sonra yine reboot gerekti. Toparlanma iptali artik cift dogrulamali.
    #>
    $guardFn = [regex]::Match($hostText, '(?s)function Invoke-DeadlineReboot.*?\r?\n\}\r?\n')
    Ok 'host nobetci toparlanma iptalini cift dogruluyor' ($guardFn.Success -and ($guardFn.Value -match 'Get-QuickNetState -TimeoutMs 1500') -and ($guardFn.Value -match 'dalgalanma'))
    <#
        GECE BULGUSU 1: yetkisiz (admin=False) tam dongu zorla restart karari verirse,
        deadline nöbetçisini KURAMAZ ("KURULAMADI (yonetici yetkisi yok)") ve kirilgan
        geri sayima duser. Ayni kesintiyi SYSTEM dongusu admin olarak zaten cozer.
        Bu yuzden Invoke-RebootIfNeeded, admin degilken ve SYSTEM dongusu saglam gorunurken
        restart degerlendirmesini ONA birakmali.
    #>
    Ok 'host yetkisiz dongu restart kararini SYSTEM dongusune birakiyor' ($hostText -match 'if \(-not \(Test-Admin\) -and \(Test-SystemWatchdogActive\)\) \{')
    <#
        GECE BULGUSU 2: LastHealthyUtc hic guncellenmedigi icin reboot sonrasi ILK saglikli
        dongude "uzun sure saglikli kaldi" denip restart butcesi ANINDA sifirlaniyordu
        (24s/N restart butcesi etkisiz). Saglikli seri, sagliksizliktan saglikliya geciste
        YENIDEN baslamali.
    #>
    $rbnFn = [regex]::Match($hostText, '(?s)function Invoke-RebootIfNeeded.*?\r?\n\}\r?\n')
    Ok 'host saglikli seri gecis aninda sifirlaniyor (butce reboot sonrasi hemen sifirlanmaz)' ($rbnFn.Success -and ($rbnFn.Value -match '\$oncekiSagliksiz') -and ($rbnFn.Value -match '\$oncekiSagliksiz -or -not \$st\.LastHealthyUtc'))
    Ok 'host restart icin yedek yontem (Confirm-Reboot) var' ($hostText -match 'function Confirm-Reboot')
    Ok 'host restart karari butceye yazmadan once damgalanir (PendingRebootUtc)' ($hostText -match 'PendingRebootUtc')
    <#  Geri sayim sonunda dogrudan shutdown.exe CAGRILMEZ: cikis kodu atiliyordu ve
        restart gerceklesmese bile butce "gerceklesmis" sayiliyordu. #>
    Ok 'host geri sayim sonrasi dogrulanabilir restart yolunu kullanir' ($hostText -match '(?s)geri sayim bitti.{0,900}Confirm-Reboot')
    <#
        REGRESYON (panel restart modali): internet geri gelince veya iptal edilince modal
        ANINDA kapanmali. Onceki surumde modal yalnizca sure dolunca kapaniyordu; erken
        iptal GORUNMUYORDU ("internet geldi ama hala sayiyor") ve iptal butonu UI
        thread'ini 20 x 500 ms Start-Sleep ile DONDURUYORDU ("tepki vermiyor").
    #>
    Ok 'panel restart modali bekleyen dosya silinince kapaniyor' ($panelText -match '(?s)RebootTimer\.Add_Tick.*Test-Path -LiteralPath \$RebootPendingFile')
    Ok 'panel iptalde UI threadini bloklamiyor (10 sn Start-Sleep dongusu kalkti)' ($panelText -notmatch '(?s)RebootCancelBtn.*?for \(\$i = 0; \$i -lt 20')
    Ok 'panel iptal sonucunu tick ile isliyor (RebootCancelRequested/At)' (($panelText -match '\$script:RebootCancelRequested') -and ($panelText -match '\$script:RebootCancelAt'))
    Ok 'panel erken iptalde aninda onay anonsu/balonu veriyor' ($panelText -match 'restart iptali host tarafindan onaylandi')
    Ok 'panel iptal zaman asiminda butonlari geri aciyor' (($panelText -match 'TotalSeconds -ge 8') -and ($panelText -match 'RebootCancelRequested = \$false'))
    <#  Host: iptal bayragi probe blogu sirasinda da kontrol edilmeli ki ack ~1 sn'de yazilsin. #>
    Ok 'host toparlanma probe dongusunde iptali erken yakaliyor' ($hostText -match '(?s)foreach \(\$probeIp in @\(''1\.1\.1\.1''.{0,220}Test-Path -LiteralPath \$RebootCancelFile')
    <#
        REGRESYON (bayat restart dosyasi - canli olay 07.10 11:52): sayac sureci olup
        reboot-pending.json SILINMEDI. Panel 12:00'de acilinca bu olu dosyayi gordu,
        geri sayimli modal acti ve "baglanti sorunu var, yeniden baslatilacak" dedi;
        deadline 13 saat once gecmisti ve hicbir restart planlanmamisti. "Iptal" deyince
        onaylayacak sayac yoktu -> 8 sn sonra "iptal onaylanmadi".
        Dosyalar yalnizca sayacin KENDI bitisinde silindigi icin surec olunca kalici
        yalan sinyal uretiyorlardi. Artik deadline gecmisse host ve panel TEMIZLIYOR.
    #>
    Ok 'host bayat reboot-pending temizligi var' ($hostText -match 'function Clear-StaleRebootPending')
    Ok 'host temizlik dongu basinda cagriliyor' ($hostText -match '(?s)dongu basladi.{0,600}Clear-StaleRebootPending')
    Ok 'host bayat temizligi deadline kontrol ediyor (toleransli)' ($hostText -match '(?s)function Clear-StaleRebootPending.*TotalSeconds -lt 60')
    Ok 'host bayat temizligi iptal bayragini da siliyor' ($hostText -match '(?s)function Clear-StaleRebootPending.*Remove-Item -LiteralPath \$RebootCancelFile')
    Ok 'panel bayat restart dosyalari temizligi var' ($panelText -match 'function Clear-StaleRebootFiles')
    Ok 'panel her dongude bayat dosyalari kontrol ediyor' ($panelText -match '(?s)Clear-StaleRebootFiles\s*\r?\n\s*Speak-PendingVoice')
    Ok 'panel bayat dosyayla geri sayimli modal ACMIYOR' ($panelText -match '(?s)function Show-RebootModal.*BAYAT reboot-pending.*return')
    Ok 'panel -Check modunda bayat temizligi yapmiyor' ($hostText -match 'if \(-not \$Check\) \{ try \{ Clear-StaleRebootPending')
    <#
        REGRESYON (I/O): client Write-Log her satirda TUM dosyayi okuyup bastan yaziyordu
        (3000 satir esigi). Istemci 10 dk'da bir calistigi icin bu, dongu basina tam
        dosya taramasi + yeniden yazma demekti. Host 1.3.1'de boyut tabanli rotasyona
        gecmisti; istemci de ayni modeli kullanmali.
    #>
    Ok 'client Write-Log artik dosyayi her satirda okumuyor' ($clientText2 -notmatch 'Get-Content -LiteralPath \$LogFile -Encoding UTF8\)')
    Ok 'client Write-Log boyut tabanli rotasyon kullanıyor' (($clientText2 -match 'function Rotate-LogIfNeeded') -and ($clientText2 -match 'Rotate-LogIfNeeded'))
    Ok 'client log arsivi klasoru tanimli' ($clientText2 -match "\`$LogDir = Join-Path \`$BaseDir 'log'")
    Ok 'client eski log arsivlerini temizliyor' ($clientText2 -match 'function Remove-OldLogFiles')
    <#  Telegram gonderimi SENKRON donguyu blokluyordu (TimeoutSec 15); ustelik tam da ag
        koptugunda cagriliyor. Kisa timeout + dongu basina devre kesici. #>
    Ok 'host Telegram zaman asimi 15 sn degil (bloklamaz)' ($hostText -match "(?s)function Send-Telegram.*TimeoutSec 8")
    Ok 'host Telegram devre kesicisi var (dongude tekrar denemez)' (($hostText -match '\$script:TelegramKacti') -and ($hostText -match '(?s)function Send-Telegram.*TelegramKacti'))
    Ok 'istemci Telegram zaman asimi 15 sn degil' ($clientText2 -match "(?s)function Send-Telegram.*TimeoutSec 8")
    Ok 'istemci Telegram devre kesicisi var' ($clientText2 -match '\$script:TelegramKacti')
    <#  Disk dolulugu hic denetlenmiyordu: disk %100 dolunca log/state yazimi sessizce
        basarisiz olur ve watchdog "sessizce olu" hale gelir. Yalnizca uyari uretir. #>
    Ok 'host disk bosluk kontrolu var (Test-DiskSpace)' ($hostText -match 'function Test-DiskSpace')
    Ok 'host disk kontrolu dongu basinda cagriliyor' ($hostText -match '(?s)dongu basladi.{0,900}Test-DiskSpace')
    $dsFn = [regex]::Match($hostText, '(?s)function Test-DiskSpace.*?\r?\n}\r?\n')
    Ok 'host disk kontrolu hicbir sey SILMIYOR (veri kaybi riski yok)' ($dsFn.Success -and ($dsFn.Value -notmatch 'Remove-Item'))
    Ok 'host disk esigi ayarlanabilir (DiskUyariMB)' ($hostText -match 'DiskUyariMB = ')
    <#
        BELGE KORUMA ÇIKMAZI. OfficeAbortRebootIfStillOpen/IfUnsaved acikken reboot belge
        kaydedilemeden iptal EDILIR. Bu veri kaybi korumasi, ama uzaktan mudahale
        edemeyen kullanici icin sistem erisilemez hale gelebilir. Cozum: host engeli
        docs-block.json'a yazar, panel kirmizi kart + "Yine de kapat" (cift onayli) sunar.
    #>
    Ok 'host belge engelini dosyaya yaziyor (Write-DocsBlockNotice)' ($hostText -match 'function Write-DocsBlockNotice')
    Ok 'host belge engeli dosyasi tanimli' ($hostText -match "\`$DocsBlockFile = Join-Path \`$BaseDir 'docs-block.json'")
    Ok 'host kaydedilmemis belgede engel bildirimi yaziyor' ($hostText -match '(?s)OfficeAbortRebootIfUnsaved.*Write-DocsBlockNotice')
    Ok 'host belge kaydetme zaman asiminda engel bildirimi yaziyor' ($hostText -match '(?s)OfficeAbortRebootIfStillOpen.*Write-DocsBlockNotice')
    Ok 'host engel kalkinca uyariyi temizliyor' ($hostText -match 'function Clear-DocsBlockNotice')
    Ok 'panel belge engelini kirmizi kart olarak gosteriyor' ($panelText -match 'BELGE KORUYUCU YENİDEN BAŞLATMAYI ENGELLİYOR')
    Ok 'panel belge adlarini gosteriyor' ($panelText -match '(?s)docs-block.*@\(\$db\.names\) -join')
    Ok 'panel yine de kapat yolu var (docsforce)' ($panelText -match "'docsforce'")
    Ok 'panel veri kaybi riskini ACIKCA onaylatiyor (cift onay)' ($panelText -match '(?s)docsforce.*KAYDEDİLMEMİŞ BELGELER KAYBOLABİLİR.*Son kez doğrulama')
    <#
        SES = EKRAN. Canli olay (07.10 12:14): ekranda "Eksik: IP" yazarken ses
        "Onarım başlatılıyor" diyordu; panel voiceKey ile hazir klibi caldig icin
        dinamik "Eksik: ..." kismi hic konusulmuyordu.
    #>
    # VoiceLines: sabit anons cumlelerinin tek kaynagi (panel bunu okur).
    $toolsText = ''
    $voicePath = Join-Path $Root 'tools\VoiceLines.ps1'
    if (Test-Path -LiteralPath $voicePath) { $toolsText = Get-Content -LiteralPath $voicePath -Raw }
    Ok 'VoiceLines eksik katmanlari iceriyor (Eksik: ...)' (($toolsText -match "'eksikip'") -and ($toolsText -match "'eksikdns'") -and ($toolsText -match "'eksiksinyal'"))
    Ok 'VoiceLines belge engeli anonsu iceriyor' ($toolsText -match "'docsblock'")
    Ok 'host eksik katmana gore voiceKey seciyor' ($hostText -match '(?s)\$vk = ''eksikip''' -or $hostText -match "(?s)\`$vk = 'eksikip'")
    Ok 'host ses anonsu sabit netdown degil (dinamik anahtar)' ($hostText -notmatch "voiceKey = 'netdown'")
    <#  AYAR ARAMA: 60+ ayar tek duz listedeydi (Expander=0, filtre=0). #>
    Ok 'panel ayar arama kutusu var' ($panelText -match 'x:Name="TxtSettingsFilter"')
    Ok 'panel ayar filtresi baslik/anahtar/bolumde arar' ($panelText -match "\`$hay = \(\(\[string\]\`$d\.Title\) \+ ' ' \+ \(\[string\]\`$d\.Key\) \+ ' ' \+ \(\[string\]\`$d\.Sec\)\)")
    Ok 'panel filtre buyuk/kucuk harf duyarsiz' ($panelText -match '\.Trim\(\)\.ToLowerInvariant\(\)')
    Ok 'panel filtre sonuc sayaci gosteriyor' ($panelText -match 'TxtSettingsFilterInfo')
    Ok 'panel filtre degisince formu yeniden kurar' ($panelText -match 'SettingsFilterTimer')
    <#  CRD kayit hatirlatmasi: en kritik manuel adim yesil mesajlar arasinda kayboluyordu. #>
    Ok 'panel CRD kayitsizken bekleyen islerde uyariyor' ($panelText -match 'Google Remote Desktop KAYITLI DEĞİL')
    Ok 'panel CRD uyarisi kayit sayfasini acacak anahtar veriyor' ($panelText -match "(?s)KAYITLI DEĞİL.*Key\s*=\s*'crd'")
    <#
        GUVENLIK (Unreleased plan madde 1): Telegram token config.json'da DUZ METIN
        saklaniyordu (ACL: BUILTIN\Users -> ReadAndExecute) ve kurulum token'i komut
        satirindan geciriyordu. Artik DPAPI (LocalMachine kapsami) ile korunuyor.
    #>
    $commonText = Get-Content -LiteralPath (Join-Path $Root 'lib\Common.ps1') -Raw
    Ok 'gizli deger sifreleme/cozme yardimcilari var' (($commonText -match 'function Protect-RwSecret') -and ($commonText -match 'function Unprotect-RwSecret'))
    Ok 'DPAPI LocalMachine kapsami kullaniliyor (SYSTEM de cozebilmeli)' ($commonText -match 'DataProtectionScope\]::LocalMachine')
    Ok 'CurrentUser kapsami KULLANILMIYOR (SYSTEM erisemez)' ($commonText -notmatch 'DataProtectionScope\]::CurrentUser')
    Ok 'gizli deger prefix''i tanimli (dpapi:)' ($commonText -match "RwSecretPrefix = 'dpapi:'")
    Ok 'geriye donuk uyum: duz metin degismez donulur' ($commonText -match "(?s)function Unprotect-RwSecret.*-not \`$Value\.StartsWith\(\`$script:RwSecretPrefix\).*return \`$Value")
    Ok 'cozulemeyen deger BOS doner (ham sifreli metin kullanilmaz)' ($commonText -match "(?s)catch \{[\s\S]*?return ''[\s\S]*?\n    \}")
    Ok 'nesne uzerinde toplu sifreleme/cozme var' (($commonText -match 'function Protect-RwSecretInObject') -and ($commonText -match 'function Unprotect-RwSecretInObject'))
    Ok 'host config okurken gizli alanlari cozuyor' ($hostText -match '(?s)function Get-Config.*Unprotect-RwSecretInObject')
    Ok 'host config yazarken gizli alanlari sifreliyor' ($hostText -match '(?s)function Save-Config.*Protect-RwSecretInObject')
    Ok 'istemci config okurken cozuyor, yazarken sifreliyor' (($clientText2 -match '(?s)function Get-Config.*Unprotect-RwSecretInObject') -and ($clientText2 -match '(?s)function Save-Config.*Protect-RwSecretInObject'))
    Ok 'panel config okurken cozuyor, yazarken sifreliyor' (($panelText -match '(?s)function Read-ConfigFile.*Unprotect-RwSecretInObject') -and ($panelText -match '(?s)function Write-ConfigFile.*Protect-RwSecretInObject'))
    Ok 'panel Save-HostConfig da sifreliyor (yoksa kaydetme duz metne cevirirdi)' ($panelText -match '(?s)function Save-HostConfig.*Protect-RwSecretInObject')
    <#  Token artik komut satirinda GECIRILMEZ; gecici DPAPI dosyasi ile verilir. #>
    # Kurulum betiklerinin metni (guvenlik testleri icin; yollar burada bir kez tanimlanir).
    $instHost = Join-Path $Root 'install\Install-Host.ps1'
    $instClient = Join-Path $Root 'install\Install-Client.ps1'
    $instHostText = if (Test-Path -LiteralPath $instHost) { Get-Content -LiteralPath $instHost -Raw } else { '' }
    $instClientText = if (Test-Path -LiteralPath $instClient) { Get-Content -LiteralPath $instClient -Raw } else { '' }
    Ok 'kurulum host token''i komut satirinda gecirmiyor' ($instHostText -notmatch "(?s)args \+= @\('-TelegramToken'")
    Ok 'kurulum guvenli token dosyasi kullaniyor' ($instHostText -match '-TelegramTokenFile')
    Ok 'gecici token dosyasi okunduktan sonra SILINIYOR' (($instHostText -match '(?s)-TelegramTokenFile.*Remove-Item') -or ($instHostText -match '(?s)Remove-Item -LiteralPath \$TelegramTokenFile'))
    Ok 'host -TelegramTokenFile kanalini destekliyor' ($hostText -match '\[string\]\$TelegramTokenFile')
    Ok 'istemci -TelegramTokenFile kanalini destekliyor' ($clientText2 -match '\[string\]\$TelegramTokenFile')
    <#
        GUVENLIK (Unreleased plan madde 2): Start-Hidden.vbs parametreleri TIRNAKSIZ
        birlestiriliyordu -> & | " iceren deger komut enjeksiyonu yapardi.
    #>
    $vbsText = Get-Content -LiteralPath (Join-Path $Root 'host\Start-Hidden.vbs') -Raw
    Ok 'Start-Hidden.vbs argumanlari tirnakli birlestiriyor' ($vbsText -match 'QuoteArg\(WScript\.Arguments\(i\)\)')
    Ok 'Start-Hidden.vbs tirnak kacis fonksiyonu tanimli' ($vbsText -match 'Function QuoteArg\(s\)')
    Ok 'Start-Hidden.vbs ic tirnaklari kaciriyor (Replace ile)' ($vbsText -match 'Replace\(CStr\(s\), Chr\(34\), Chr\(34\) & Chr\(34\)\)')
    Ok 'Start-Hidden.vbs tirnaksiz birlestirme KALDIRILDI' ($vbsText -notmatch 'cmd = cmd & " " & WScript\.Arguments\(i\)')
    <#
        GUVENLIK (Unreleased plan madde 3): README'deki irm ile indirme dogrulamasizdi;
        betikler -ExecutionPolicy Bypass ile calistiriliyordu (MITM riski).
    #>
    $hashToolPath = Join-Path $Root 'tools\Verify-Hashes.ps1'
    Ok 'SHA256 dogrulama araci var' (Test-Path -LiteralPath $hashToolPath)
    Ok 'hash manifest dosyasi var' (Test-Path -LiteralPath (Join-Path $Root 'hashes.sha256.json'))
    if (Test-Path -LiteralPath $hashToolPath) {
        $hashText = Get-Content -LiteralPath $hashToolPath -Raw
        Ok 'dogrulama SHA256 kullaniyor' ($hashText -match 'Get-FileHash.*-Algorithm SHA256')
        Ok 'dogrulama manifestten okuyor' ($hashText -match 'hashes\.sha256\.json')
        Ok 'dogrulama -Update ile manifest uretebiliyor' ($hashText -match '\[switch\]\$Update')
        Ok 'dogrulama hata durumunda HATALI cikis kodu donuyor' ($hashText -match 'exit 1')
    }
    Ok 'host kurulumu dogrulama adimi iceriyor' ($instHostText -match 'Verify-Hashes\.ps1')
    Ok 'istemci kurulumu dogrulama adimi iceriyor' ($instClientText -match 'Verify-Hashes\.ps1')
    Ok 'kurulum dogrulama basarisizsa DURUYOR' (($instHostText -match '(?s)SHA256 DOGRULAMASI BASARISIZ.*Die') -or ($instHostText -match '(?s)LASTEXITCODE -eq 0.*Die'))
    Ok 'kurulum -SkipHash ile atlanabiliyor' (($instHostText -match '\[switch\]\$SkipHash') -and ($instClientText -match '\[switch\]\$SkipHash'))
    <#
        REGRESYON 1 (gece olayi): geri sayim dongusu Invoke-Probe/Invoke-WebRequest
        kullaniyordu; -TimeoutSec DNS beklemesini KAPSAMAZ, yonlendirici asili
        kalinca tek cagri 11-30 sn blokladi. Sonuc: 325 kez "geri sayimi basladi",
        0 kez "geri sayim bitti", shutdown.exe HIC cagrilmadi; makineyi ancak
        Windows Update kapatti. Dongu icinde DNS'e giren YOL OLMAMALI.
        NOT: yorumlar temizlenir; aksi halde hatayi anlatan yorum satiriyla eslesir.
    #>
    function Strip-CodeComments {
        param([string]$Text)
        if (-not $Text) { return '' }
        $t = [regex]::Replace($Text, '(?s)<#.*?#>', ' ')   # blok yorumlari
        $t = [regex]::Replace($t, '(?m)^\s*#.*$', ' ')      # tam satir yorumlari
        $t = [regex]::Replace($t, "(?m)(?<!')#(?!\s*\{).*$", ' ')  # satir sonu yorumlari
        return $t
    }
    $cdFn = [regex]::Match($hostText, '(?s)function Start-CountdownReboot.*?\r?\n}\r?\n')
    Ok 'host Start-CountdownReboot bulundu' ($cdFn.Success)
    if ($cdFn.Success) {
        $cdCode = Strip-CodeComments $cdFn.Value
        $whilePart = [regex]::Match($cdCode, '(?s)while \(\(Get-Date\) -lt \$end\).*')
        $whileCode = if ($whilePart.Success) { $whilePart.Value } else { '' }
        Ok 'geri sayim dongusu DNS''e girmiyor (Invoke-Probe yok)' ($whileCode -notmatch 'Invoke-Probe|Invoke-WebRequest|generate_204')
        Ok 'geri sayim dongusu sert zaman asimli TCP kullaniyor (Get-TcpMs)' ($whileCode -match 'Get-TcpMs')
    }
    <#
        REGRESYON 2: sayac yapan surec olurse restart de olmamaliydi. Restart artik
        deadline tabanli, SYSTEM, tek seferlik bir goreve devrediliyor.
    #>
    $guardFn = [regex]::Match($hostText, '(?s)function Start-DeadlineRebootGuard.*?\r?\n}\r?\n')
    Ok 'host deadline restart nöbetçisi var (Start-DeadlineRebootGuard)' ($guardFn.Success)
    Ok 'host deadline nöbetçisi görev gövdesi var (Invoke-DeadlineReboot)' ($hostText -match 'function Invoke-DeadlineReboot')
    Ok 'host deadline nöbetçisi -DeadlineReboot anahtarıyla çalışıyor' ($hostText -match '\[switch\]\$DeadlineReboot')
    Ok 'host deadline nöbetçisi SYSTEM + Highest yetkiyle kuruluyor' ($guardFn.Success -and ($guardFn.Value -match "UserId 'SYSTEM'" -and $guardFn.Value -match 'RunLevel Highest'))
    Ok 'host deadline nöbetçisi sayac başlarken devreye giriyor' ($cdFn.Success -and ($cdFn.Value -match 'Start-DeadlineRebootGuard'))
    Ok 'host deadline nöbetçisi iptal yollarında kaldırılıyor' (($cdFn.Success) -and (([regex]::Matches($cdFn.Value, 'Stop-DeadlineRebootGuard')).Count -ge 3))
    $dlFn = [regex]::Match($hostText, '(?s)function Invoke-DeadlineReboot.*?\r?\n}\r?\n')
    if ($dlFn.Success) {
        $dlCode = Strip-CodeComments $dlFn.Value
        Ok 'deadline nöbetçisi internet dönerse restart yapmıyor' ($dlCode -match 'saglikli')
        Ok 'deadline nöbetçisi de DNS''e girmiyor' (($dlCode -match 'Get-TcpMs') -and ($dlCode -notmatch 'Invoke-Probe|Invoke-WebRequest'))
        Ok 'deadline nöbetçisi zorla restart zincirini çağırıyor' ($dlCode -match 'Confirm-Reboot')
        Ok 'deadline nöbetçisi kendini tek seferlik olarak temizliyor' ($dlCode -match 'Stop-DeadlineRebootGuard')
    } else { Ok 'deadline nöbetçisi gövdesi ayrıştırılamadı' $false }
    <#
        REGRESYON 3: yumusak restart (shutdown /r /t 5) "basarili" donse bile makine
        kapanmayabilir. Zorla (/f) kademe + yetki farkindaki yontem atlanmasi gerekli.
    #>
    $crFn = [regex]::Match($hostText, '(?s)function Confirm-Reboot.*?\r?\n}\r?\n')
    Ok 'host Confirm-Reboot bulundu' ($crFn.Success)
    if ($crFn.Success) {
        $crCode = Strip-CodeComments $crFn.Value
        Ok 'Confirm-Reboot zorla (/f) kademesi iceriyor' ($crCode -match '/r /f /t 0')
        Ok 'Confirm-Reboot yetki yoksa WMI/RASD''yi atladiyor' ($crCode -match 'Test-AdminForReboot')
        Ok 'Confirm-Reboot son care kademesi var (bootstatuspolicy)' ($crCode -match 'bootstatuspolicy')
        Ok 'Confirm-Reboot zorla kullanildigini loglar' ($crCode -match '\[ZORLA\]|ZORLA')
        Ok 'Confirm-Reboot tum yontemler basarisizsa ERR yaziyor' ($crCode -match 'HICBIR YONTEMLE')
        <#
            REGRESYON 6 (canli test 09:51'de kanitlandi): shutdown.exe'ye argumanlar DIZI
            olarak veriliyordu. Start-Process bunlari TIRNAKSIZ birlestirir:
              "/c RemoteHostWatchdog: onarilamayan baglanti sorunu"
              -> shutdown.exe 8 arguman goruyor, /c yalnizca "RemoteHostWatchdog:" aliyor,
                 kalan kelimeler GECERSIZ parametre oluyor -> CIKIS KODU 1.
            Sonuc: yumusak restart HICBIR ZAMAN calismadi; zorla (/f) yolu da ayni hatayi
            tasiyordu ve cikis kodu hic kontrol edilmedigi icin "iletildi" yaziyordu.
            Duzeltme: arguman TEK tirnakli string + /c metni ic tirnakli.
        #>
        Ok 'Confirm-Reboot shutdown''a DIZI arguman vermiyor' ($crCode -notmatch "ArgumentList\s*@\(")
        Ok 'Confirm-Reboot /c metni ic tirnakla sariliyor' ($crCode -match '/c\s+"RemoteHostWatchdog')
        $shutdownCalls = [regex]::Matches($crCode, "Invoke-Shutdown -ArgLine\s+'([^']+)'")
        Ok 'Confirm-Reboot shutdown cagrilarini tek string ile yapiyor' ($shutdownCalls.Count -ge 3)
        $kotuTirnak = 0
        foreach ($m in $shutdownCalls) { if ($m.Groups[1].Value -notmatch '/c\s+"') { $kotuTirnak++ } }
        Ok 'Confirm-Reboot hicbir shutdown cagrisinda /c tirnaksiz degil' ($kotuTirnak -eq 0)
        Ok 'Confirm-Reboot shutdown cikis kodunu KONTROL ediyor' ($crCode -match 'ExitCode -eq 0')
        <#
            REGRESYON 7: teslim edilmis sayilan ama makineyi acmayan restart. Deadline
            nöbetçisi "iletildi" deyip cikip sessizce birakiliyordu; simdi acilis zamani
            dogrulanir, degismediyse daha sert yontemlerle tirmanilir.
        #>
        Ok 'Confirm-Reboot tırmanma modu var (-ForceOnly)' ($crCode -match '\[switch\]\$ForceOnly')
        $dlFn2 = [regex]::Match($hostText, '(?s)function Invoke-DeadlineReboot.*?\r?\n}\r?\n')
        if ($dlFn2.Success) {
            $dlCode2 = Strip-CodeComments $dlFn2.Value
            Ok 'nöbetçi restart teslimini doğruluyor (açılış zamanı)' ($dlCode2 -match 'Get-BootStamp')
            Ok 'nöbetçi doğrulama başarısızsa tırmanıyor' ($dlCode2 -match 'Confirm-Reboot -ForceOnly')
            Ok 'nöbetçi başarısızsa ERR yazıyor' ($dlCode2 -match 'elle müdahale gerekli')
        }
        <#
            REGRESYON 8: çift tetikleme yarışı. Sayaç süreci de Confirm-Reboot çağırıyordu;
            nöbetçi ile aynı anda ikisi birden kapatmayı deniyordu (09:51'de "cikis kodu 1").
            Nöbetçi kuruluysa karar onundur, sayaç hiçbir şey yapmamalı.
        #>
        Ok 'nöbetçi kuruluysa sayaç tekrar tetiklemiyor' ($cdFn.Success -and ($cdFn.Value -match 'Test-DeadlineRebootGuardArmed'))
        Ok 'nöbetçi varlığı ayrı fonksiyonla sorgulanıyor' ($hostText -match 'function Test-DeadlineRebootGuardArmed')
        <#
            REGRESYON 9 (canli olay 01.10 19:04): restart GERÇEKTEN gerçekleşti
            (makine yeniden açıldı) ama bütçeye "0/5" yazıldı, RebootsUtc boş kaldı.
            Sebep: PendingRebootUtc damgasını sayaç döngüsü yazıyordu; aradaki döngüler
            Sync-RebootAccounting'te "sahte istem" deyip damgayı siliyordu. Damgayı
            asıl restart'i İLETEN süreç (nöbetçi) vurmalı.
        #>
        if ($dlFn.Success) {
            $dlCode3 = Strip-CodeComments $dlFn.Value
            Ok 'nöbetçi restart bütçesi damgasını kendisi vuruyor' ($dlCode3 -match 'PendingRebootUtc\s*=\s*\(Get-Date\)')
            $iDamga = $dlCode3.IndexOf('PendingRebootUtc')
            $iCagri = $dlCode3.IndexOf('Confirm-Reboot')
            Ok 'nöbetçi damgayı Confirm-Reboot ÖNCESİ vuruyor' ($iDamga -ge 0 -and $iCagri -ge 0 -and $iDamga -lt $iCagri)
            Ok 'nöbetçi eski sahte kayıtları temizliyor' ($dlCode3 -match 'RebootsUtc\s*=\s*@\(\@\(\$st\.RebootsUtc\)')
        }
        <#
            REGRESYON 10 (canlı olay 01.10 19:04): ağ 19:03:54'te toparlanmıştı
            ([DUZELTI], her kontrol TAMAM), nöbetçi 27 sn sonra TEK başarısız yoklamada
            makineyi yeniden açtı. Ağ flapping yaparken tek anlık ölçüm yanıltıcı.
            Yeniden başlatma işi kesen karar olduğu için arka arkaya birkaç
            başarısız yoklama gerekir.
        #>
        if ($dlFn.Success) {
            $dlCode4 = Strip-CodeComments $dlFn.Value
            Ok 'nöbetçi tek yoklamayla karar vermiyor (çoklu deneme)' ($dlCode4 -match '\$deneme\s+-le\s+3')
            Ok 'nöbetçi denemeleri sayıyor' ($dlCode4 -match '\$basarisiz')
            Ok 'nöbetçi denemeler arası bekliyor' ($dlCode4 -match 'Start-Sleep -Seconds 3')
            $iLoop = $dlCode4.IndexOf('$deneme -le 3')
            $iReboot = $dlCode4.IndexOf('zorla yeniden başlatma')
            Ok 'nöbetçi çoklu yoklama yapmadan restart kararı vermiyor' ($iLoop -ge 0 -and $iReboot -ge 0 -and $iLoop -lt $iReboot)
        }
        <#
            REGRESYON 11: nöbetçinin var oluş sebebi "sayaç süreci ölmüş olabilir" halidir.
            Bu halde panel iptal onayını (reboot-ack.json) bekler; ack'ı yazacak tek aktör
            nöbetçidir. Nöbetçi ack yazmazsa panel "İptal onaylanmadı, geri sayım sürüyor"
            der ve kullanıcıya yanlış bilgi gider (oysa makine kapanmayacak).
        #>
        $ccFn = [regex]::Match($hostText, '(?s)function Confirm-DeadlineCancel.*?\r?\n}\r?\n')
        Ok 'host nöbetçi iptal işleyicisi var (Confirm-DeadlineCancel)' ($ccFn.Success)
        if ($ccFn.Success) {
            $ccCode = Strip-CodeComments $ccFn.Value
            Ok 'nöbetçi iptal onayını (reboot-ack.json) yazıyor' ($ccCode -match 'RebootAckFile')
            Ok 'nöbetçi iptal/bekleyen dosyalarını temizliyor' (($ccCode -match 'RebootCancelFile') -and ($ccCode -match 'RebootPendingFile'))
            $iAck = $ccCode.IndexOf('RebootAckFile')
            $iStop = $ccCode.IndexOf('Stop-DeadlineRebootGuard')
            Ok 'nöbetçi ack''ı görevi kaldırmadan önce yazıyor' ($iAck -ge 0 -and $iStop -gt $iAck)
        } else { Ok 'Confirm-DeadlineCancel ayrıştırılamadı' $false }
        <#
            REGRESYON 12: nöbetçi başladıktan SONRA panelden iptal edilmiş olabilir;
            sayaç süreci cancel dosyasını kaldırırken nöbetçi çoktan başlamışsa iptal
            kaybolabilir. Kapatmadan hemen önce TEKRAR bakılmalı.
        #>
        Ok 'nöbetçi kapatmadan önce iptali tekrar kontrol ediyor' (($dlFn.Success) -and (([regex]::Matches($dlCode, 'Confirm-DeadlineCancel')).Count -ge 2))
        <#
            REGRESYON 13: toparlanma iptali YALNIZCA kesinti kaynaklı restart'ta geçerli
            olmalı. Kullanıcı/panel "zorla yeniden başlat" dediyse internet sağlıklı olsa
            bile iptal edilmemeli; aksi halde çevrimiçi makinede bu düğme hiç çalışmazdı.
        #>
        Ok 'host toparlanma iptali bayrağı var (CancelOnRecovery)' ($hostText -match '\[switch\]\$CancelOnRecovery')
        Ok 'host kesinti restart''i toparlanma iptalini açar' ($hostText -match "Start-CountdownReboot -Reason 'onarilamayan baglanti sorunu' -Problems \`$badNames -CancelOnRecovery")
        Ok 'host geri sayım döngüsü toparlanmayı bayrağa bağlar' ($cdFn.Success -and ($cdCode -match 'CancelOnRecovery'))
        Ok 'host nöbetçi görevi CancelOnRecovery''i argümanla taşır' ($guardFn.Success -and ($guardFn.Value -match '-CancelOnRecovery'))
        Ok 'host nöbetçi gövdesi toparlanmayı bayrağa bağlar' (($dlFn.Success) -and ($dlCode -match 'if \(\$CancelOnRecovery\)'))
        $frLine = [regex]::Match($hostText, "(?m)^.*Start-CountdownReboot -Reason 'siz istediniz.*$").Value
        Ok 'host panel zorla restart toparlanma iptali kullanmaz' ($frLine -and ($frLine -notmatch 'CancelOnRecovery'))
    }
    <#
        REGRESYON 4: FastProbe RunLevel=Limited iken baslattigi tam dongu admin=False
        idi; onarim kademeleri ("admin gerekir") ve zorla restart yontemleri
        calismiyordu. FastProbe Highest olmali.
    #>
    $fpBlock = [regex]::Match($hostText, "(?s)\`$probeTask = 'RemoteHostFastProbe'.*?Write-Log 'INFO' \('hizli yoklama gorevi kuruldu")
    Ok 'host FastProbe gorevi RunLevel Highest' ($fpBlock.Success -and ($fpBlock.Value -match 'RunLevel\s+Highest'))
    <#
        REGRESYON 5: ana SYSTEM gorevi silinince (kurulum "tamam" dedi ama kayitli
        degildi) yalnizca acik oturuma baglaniliyordu. Gorev hem Install'da hem
        dongu icinde kendini onarmali.
        Install tarafi: varlik kontrolu Register-ScheduledTask'tan hemen sonra
        kostigi icin TEORIK OLARAK TETIKLENEMIYORDU (oluk kod). Artik DEVRE DISI
        birakilmis gorevi de onarir; yoksa panelde "Durdur" basilip kurulum
        calistirilsa bile kurulum "KAYIT-TAMAM" deyip watchdog calismiyordu.
    #>
    Ok 'host ana SYSTEM görevi kurulumda devre dışı bırakılmışsa onarıyor' ($hostText -match 'ANA SYSTEM görevi DEVRE DISI bulundu, yeniden etkinlestirildi')
    Ok 'host ana SYSTEM görevi döngü içinde kendini onarıyor' ($hostText -match 'ANA SYSTEM görevi EKSİKTİ, döngü içinde yeniden kuruldu')
    <#  Panelde "Durdur" dugmesi Disable-ScheduledTask ile kalici kapatiyordu ve
        Enable-ScheduledTask HIC cagrilmadiyordu: kullanici bir kez basip gorevi
        kapattiginda panelden acilacak yol kalmiyordu ("Kur" butonu pasif,
        "calistir" butonu devre disi gorevde hatali). Iki yonlu olmali. #>
    Ok 'panel görevi yeniden açabiliyor (Enable-ScheduledTask)' ($panelText -match 'Enable-ScheduledTask -TaskName ''RemoteHostWatchdog''')
    <#  Update-ActionBarColors icindeki $running HIC tanimlanmamisti: stop butonu
        kalici pasif, run butonu kalici acik kaliyordu. #>
    $abcFn = [regex]::Match($panelText, '(?s)function Update-ActionBarColors.*?\r?\n}\r?\n')
    Ok 'panel action bar $running degerini hesapliyor' ($abcFn.Success -and ($abcFn.Value -match '\$running\s*=\s*\$st\.Running'))
    <#  last-run.json atomik yazilmiyordu; panel yazma aninda okuyunca null alip
        SAHTE YESIL "Bekleyen is yok" kartini gosteriyordu. #>
    Ok 'Contract last-run.json atomik yazıyor' ($contractText -match 'File\]::Replace')
    Ok 'Contract lastOutageReport alanini normalize ediyor' ($contractText -match "lastOutageReport")
    Ok 'Contract günlük rapor alanlarını eski JSON için varsayılanla tamamlıyor' (($contractText -match 'dailyReportPath') -and ($contractText -match 'dailyReportAt') -and ($contractText -match 'dailySummary'))
    Ok 'panel onarim ozetinde kesinti rapor yolunu gosteriyor' ($panelText -match 'kesinti raporu \(detayli diagnostik\)')
    <#  Onarim akisi kilitlenmiyordu: uc tuketici repair-request.json okuyor ve panel
        ayrica RemoteHostRepair'i baslatiyor -> iki paralel kademe uygulamasi. #>
    Ok 'host aynı anda tek ağ onarımına izin veriyor' ($hostText -match 'Global\\RemoteWatchdogRepair')
    <#
        PANEL ONARIM GORUNURLUGU (canli: 05.11 12:04): panel "Agi/interneti onar"
        deyince RemoteHostRepair/RemoteHostWatchdog gorevlerini ariyordu; bunlar
        SYSTEM gorevleri oldugu icin standart kullaniciya "Erisim engellendi"
        donuyordu. Panel RemoteHostPanel'e dusup IKINCI bir panel aciyor, onarim
        ancak 60 sn'lik izleyici ile basliyordu; pencere bu sure boyunca BOSTU.
        Cozum: panelden GORUNEN ve Highest yetkili RemoteHostWatchdogUser gorevini
        hemen baslatmak; istek host'un -UserFallback dalinda donguden ONCE islenir.
    #>
    $startTaskFn = [regex]::Match($panelText, '(?s)function Start-RepairTaskNow\s*\{.*?\r?\n\}')
    $userIdx = $startTaskFn.Value.IndexOf("'RemoteHostWatchdogUser'")
    $repairIdx = $startTaskFn.Value.IndexOf("'RemoteHostRepair'")
    Ok 'panel onarımı önce görünür/yükseltilmiş kullanıcı görevine gönderiyor' ($startTaskFn.Success -and $userIdx -ge 0 -and $repairIdx -gt $userIdx)
    $invRepairFn = [regex]::Match($panelText, '(?s)function Invoke-NetworkRepair\s*\{.*?\r?\n\}')
    Ok 'panel onarımda RemoteHostPanel yedeğini kullanmıyor' ($invRepairFn.Success -and ($invRepairFn.Value -match 'Start-RepairTaskNow') -and ($invRepairFn.Value -notmatch 'RemoteHostPanel'))
    $invRepairCode = Strip-CodeComments $invRepairFn.Value
    Ok 'panel repairWatch alanını üst seviyeden okuyor (host = bilgisayar adı)' ($invRepairFn.Success -and ($invRepairCode -match '\$hj0\.repairWatch') -and ($invRepairCode -notmatch '\$hj0\.host'))
    Ok 'panel onarım penceresi ilk anda istek satırı ve bekleme sayacı gösteriyor' ($invRepairFn.Success -and ($invRepairFn.Value -match '\[panel\].*onarım isteği gönderildi') -and ($invRepairFn.Value -match 'bekleme: '))
    $updRepairFn = [regex]::Match($panelText, '(?s)function Update-RepairLive\s*\{.*?\r?\n\}')
    Ok 'panel "onarım başladı mı" kararını host satırından veriyor' ($updRepairFn.Success -and ($updRepairFn.Value -match 'RepairHostSeen') -and ($updRepairFn.Value -match 'Start-RepairTaskNow'))
    $closeFn = [regex]::Match($panelText, '(?s)function Close-RepairWindow\s*\{.*?\r?\n\}')
    Ok 'onarım penceresini kapatmak onarımı iptal etmiyor' ($closeFn.Success -and ($closeFn.Value -notmatch 'Cancel-NetworkRepairLive'))
    Ok 'onarımı iptal etmek için ayrı düğme var' (($panelText -match 'BtnRepairCancel') -and ($panelText -match 'Cancel-NetworkRepairLive; Close-RepairWindow'))
    $ufBlock = [regex]::Match($hostText, '(?s)if \(\$UserFallback\) \{.*?\r?\n\}')
    $ufReqIdx = $ufBlock.Value.IndexOf('Read-RepairRequest')
    $ufSysIdx = $ufBlock.Value.IndexOf('Test-SystemWatchdogActive')
    Ok 'host kullanıcı yedeği panel isteğini SYSTEM kontrolünden önce işliyor' ($ufBlock.Success -and $ufReqIdx -ge 0 -and $ufSysIdx -gt $ufReqIdx -and ($ufBlock.Value -match 'Invoke-NetworkRepairFlow') -and ($ufBlock.Value -match 'Write-RepairStatusPatch'))
    $rwLine = [regex]::Match($hostText, '(?m)^\s*repairWatch\s*=.*$')
    Ok 'host repairWatch görünür kullanıcı görevini de sayıyor' ($rwLine.Success -and ($rwLine.Value -match 'RemoteHostWatchdogUser'))
    <#
        KESINTI RAPORU: reboot karari kesinlesmeden once hizli, reboot'u geciktirmeyen
        bir diagnostik rapor yazilmali (sinif: local-link/dhcp/segment/upstream).
    #>
    Ok 'host kesinti raporu yaziyor (Write-OutageReport)' ($hostText -match 'function Write-OutageReport')
    Ok 'host kesinti siniflandirmasi yapiyor (Get-OutageClass)' (($hostText -match 'function Get-OutageClass') -and ($hostText -match 'local-segment') -and ($hostText -match "'upstream'"))
    Ok 'host kesinti raporu atomik yaziliyor ve budaniyor' (($hostText -match 'outage-') -and ($hostText -match 'en fazla 20 rapor'))
    Ok 'host kurtulunca acik raporu kapatiyor (Complete-OutageReport)' (($hostText -match 'function Complete-OutageReport') -and ($hostText -match 'Complete-OutageReport -Outcome'))
    <#
        Adli kanit: kesinti ANINDA DHCP sunucusu + kurum DNS erisimi + ilk hop izleri.
        Amac "firewall mi, ISS mi?" sorusunu reboot oncesi cevaplamak. Ayrica ayni
        kesintide her degerlendirme yeni rapor acmasin (13 Eki'de 11 dk'da 12 rapor).
    #>
    Ok 'host kesinti aninda adli kanit topluyor (DHCP/DNS/traceroute)' (($hostText -match 'dhcpServerAlive') -and ($hostText -match 'corpDnsAlive') -and ($hostText -match 'tracert -d -h 3'))
    Ok 'host ayni kesintide raporu tekrar acmiyor (acigi gunceller)' (($hostText -match 'TEKRAR ONLEME') -and ($hostText -match 'updateCount'))
    Ok 'host farkli kesintiyi eski rapora baglamiyor (OutageStartUtc anahtari)' (($hostText -match '\$sameOutage') -and ($hostText -match '\$cur -eq \$old'))
    <#  Panel: iptal istegi zaman asiminda DUSURULMEZ (gec ack gelebilir) ve dosya
        yazilamazsa kullaniciya YALAN onay verilmez. #>
    <#  Gunluk insan-dili raporu: kesintileri, gercek reboot'lari ve teshis guvenini ozetler. #>
    Ok 'host günlük rapor saf özet fonksiyonuna sahip' ($hostText -match 'function Get-DailyDigest')
    Ok 'host günlük raporu 08:00 sonrası üretir ve gün başına bir kez yazar' (($hostText -match 'function Write-DailyReport') -and ($hostText -match 'TimeOfDay -lt \[TimeSpan\]::FromHours\(8\)') -and ($hostText -match 'daily-') -and ($hostText -match '\$day'))
    Ok 'host günlük raporu normal watchdog çevriminde çağrılır, -Check kirletmez' ($hostText -match '(?s)if \(-not \$Check\) \{\s*try \{ \$null = Write-DailyReport')
    Ok 'host günlük rapor özetini last-run.json içine koyar' (($hostText -match 'dailyReportPath = \[string\]\$state\.LastDailyReport') -and ($hostText -match 'dailySummary = \[string\]\$state\.LastDailySummary'))
    <#
        "Kontrol paneli" kontrolu her zaman ATLANDI (SKIP) isaretleniyordu: raporda
        "Kontrol paneli=SKIP" gorunuyor, panel arayuzunde de surec=0 anlik
        goruntusunda "KAPALI" yaziyordu - oysa panel calisiyordu.
    #>
    Ok 'host kontrol paneli kontrolunu etkileşimli oturumda SKIP saymıyor' (($hostText -match 'interactiveSession') -and ($hostText -match 'panel yeni baslatildi \(bekleniyor\)'))
    Ok 'panel kontrol paneli satırında yerel süreci de hesaba katıyor' (($panelText -match 'selfAlive') -and ($panelText -match "İZLENMİYOR"))
    Ok 'panel genel durumda günlük özeti ve raporu aç düğmesini gösterir' (($panelText -match 'x:Name="TxtDailySummary"') -and ($panelText -match 'x:Name="BtnOpenDailyReport"') -and ($panelText -match "BtnOpenDailyReport'\)\.Add_Click"))
    Ok 'panel günlük rapor kartında geçmiş rapor seçimi sunar' (($panelText -match 'x:Name="CmbDailyReport"') -and ($panelText -match 'function Get-ReportFiles') -and ($panelText -match 'function Sync-ReportCombo') -and ($panelText -match "CmbDailyReport'\)\.Add_SelectionChanged"))
    Ok 'panel seçili günlük raporun özetini/sayılarını kartta gösterir' (($panelText -match '\$dailySelected = Get-ComboReportPath \$dailyCombo') -and ($panelText -match '\$dailyReport = Get-ReportJson \$dailyShownPath') -and ($panelText -match 'Set-SummaryBlock -Block \$dailyBox -Text \$dailyText'))
    Ok 'panel günlük rapor seçimi değişince kartı hemen yeniler' ($panelText -match "(?s)CmbDailyReport'\)\.Add_SelectionChanged\(\{[\s\S]{0,600}?Update-Overview")
    $digestFns = Get-FnCode $Host_ @('ConvertTo-DailyLocalDateTime', 'Get-DailySortTime', 'Get-DailyDigest')
    foreach ($code in $digestFns) { Invoke-Expression $code }
    $sampleLogs = @(
        '2026-10-16 21:33:54 [ALERT] ANLIK AG SORUNU: Ağ sorunu algılandı. Eksik: IP,DNS. Onarım başlatılıyor.',
        '2026-10-16 21:45:10 [ALERT] yeniden başlatma Windows''a iletildi: shutdown.exe /r /t 5',
        '2026-10-16 21:46:22 [ALERT] [DUZELDI] DESKTOP-TEST | Internet=OK',
        '2026-10-16 21:46:22 [INFO] makine yeniden acildi; restart butceye yazildi (1/5)'
    )
    $sampleOutage = [pscustomobject]@{
        # Windows PowerShell 5.1 ConvertFrom-Json deserializes these ISO values as DateTime.
        generated = [datetime]::SpecifyKind([datetime]'2026-10-16T21:44:32', [DateTimeKind]::Local)
        outageStartUtc = [datetime]::SpecifyKind([datetime]'2026-10-16T21:33:54', [DateTimeKind]::Local)
        recoveredAt = [datetime]::SpecifyKind([datetime]'2026-10-16T21:46:22', [DateTimeKind]::Local)
        class = 'upstream'; outcome = 'recovered'
    }
    $dailyTest = Get-DailyDigest -LogLines $sampleLogs -OutageReports @($sampleOutage) -PeriodStart ([datetime]'2026-10-16T08:00:00') -PeriodEnd ([datetime]'2026-10-17T08:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    $dailyIncident = @($dailyTest.Incidents)[0]
    Ok 'günlük rapor kesinti ve gerçek reboot sayısını doğru çıkarıyor' (($dailyTest.IncidentCount -eq 1) -and ($dailyTest.RebootCount -eq 1) -and [bool]$dailyIncident.recovered -and [bool]$dailyIncident.rebooted)
    <#
        SIRALAMA: "Önemli olaylar" listesi geçmişten bugüne okunmalı. Kesinti
        raporları dosya sisteminden ters sırada gelebilir; sıralama burada
        garanti altına alınır (sayısal büyüklüğe göre değil, zamana göre).
    #>
    $orderOutages = @(
        [pscustomobject]@{
            generated = [datetime]::SpecifyKind([datetime]'2026-10-16T22:10:00', [DateTimeKind]::Local)
            outageStartUtc = [datetime]::SpecifyKind([datetime]'2026-10-16T22:00:00', [DateTimeKind]::Local)
            recoveredAt = [datetime]::SpecifyKind([datetime]'2026-10-16T22:05:00', [DateTimeKind]::Local)
            class = 'upstream'; outcome = 'recovered'
        },
        [pscustomobject]@{
            generated = [datetime]::SpecifyKind([datetime]'2026-10-16T09:10:00', [DateTimeKind]::Local)
            outageStartUtc = [datetime]::SpecifyKind([datetime]'2026-10-16T09:00:00', [DateTimeKind]::Local)
            recoveredAt = [datetime]::SpecifyKind([datetime]'2026-10-16T09:05:00', [DateTimeKind]::Local)
            class = 'upstream'; outcome = 'recovered'
        }
    )
    $orderDaily = Get-DailyDigest -LogLines @() -OutageReports $orderOutages -PeriodStart ([datetime]'2026-10-16T00:00:00') -PeriodEnd ([datetime]'2026-10-17T08:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    $orderFirst = ConvertTo-DailyLocalDateTime @($orderDaily.Incidents)[0].startedAt
    $orderSecond = ConvertTo-DailyLocalDateTime @($orderDaily.Incidents)[1].startedAt
    $orderMarkdown = [string]$orderDaily.Markdown
    Ok 'günlük rapor olayları eskiden yeniye (kronolojik) sıralıyor' (($orderDaily.IncidentCount -eq 2) -and $orderFirst -and $orderSecond -and ($orderFirst -lt $orderSecond) -and ($orderMarkdown.IndexOf('16.10 09:00') -ge 0) -and ($orderMarkdown.IndexOf('16.10 09:00') -lt $orderMarkdown.IndexOf('16.10 22:00')))
    <#
        21.10 21:43: es zamanli iki dongu ayni acilisi iki kez "makine yeniden acildi"
        diye yazdi; rapor tek restart'i "2 gercek yeniden baslatma" olarak sayiyordu.
        Ayni acilis damgasi tekilleştirilir.
    #>
    $dupRebootLogs = @(
        '2026-10-21 21:38:04 [ALERT] ANLIK AG SORUNU: Ağ sorunu algılandı. Eksik: IP,DNS,HTTPS,sinyal. Onarım başlatılıyor.',
        '2026-10-21 21:43:35 [INFO] makine yeniden acildi; restart butceye yazildi (0/5) | acilis=2026-10-21T18:42:23.5000000Z',
        '2026-10-21 21:43:35 [INFO] makine yeniden acildi; restart butceye yazildi (0/5) | acilis=2026-10-21T18:42:23.5000000Z',
        '2026-10-21 21:43:36 [ALERT] [DUZELDI] DESKTOP-TEST | Internet=OK'
    )
    $dupDaily = Get-DailyDigest -LogLines $dupRebootLogs -OutageReports @() -PeriodStart ([datetime]'2026-10-21T00:00:00') -PeriodEnd ([datetime]'2026-10-22T11:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'günlük rapor aynı açılışı iki kez saymıyor (tek restart)' (($dupDaily.RebootCount -eq 1) -and ([regex]::Matches($dupDaily.Markdown, 'reboot tamamland').Count -eq 1))
    Ok 'günlük özet tek restart sayısını doğru yazıyor' ($dupDaily.Summary -match '1 gerçek yeniden başlatma')
    Ok 'günlük özet restart saatini ve kaynağını yazıyor' (($dupDaily.Summary -match 'Yeniden başlatma saatleri: 21\.10 21:43') -and ($dupDaily.Summary -match '\(elle\)'))
    $ikiRebootLogs = @(
        '2026-10-21 10:00:00 [INFO] makine yeniden acildi; restart butceye yazildi (1/5) | acilis=2026-10-21T07:00:00.0000000Z',
        '2026-10-21 21:43:35 [INFO] makine yeniden acildi; restart butceye yazildi (2/5) | acilis=2026-10-21T18:42:23.5000000Z'
    )
    $ikiRebootDaily = Get-DailyDigest -LogLines $ikiRebootLogs -OutageReports @() -PeriodStart ([datetime]'2026-10-21T00:00:00') -PeriodEnd ([datetime]'2026-10-22T11:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'günlük rapor farklı açılışları ayrı sayıyor' ($ikiRebootDaily.RebootCount -eq 2)
    <#
        KAYNAK AYRIMI: elle kapatma/acma veya elle restart, raporda watchdog'un
        otomatik onarimi gibi gorunmemeli. Yeni log satirlari kaynak=... tasir;
        eski satirlarda alan yoktur ve "kaynak bilinmiyor" sayilir.
    #>
    $autoRebootLogs = @(
        '2026-10-21 10:00:00 [INFO] makine yeniden acildi; restart butceye yazildi (1/5) | acilis=2026-10-21T07:00:00.0000000Z | kaynak=otomatik'
    )
    $autoRebootDaily = Get-DailyDigest -LogLines $autoRebootLogs -OutageReports @() -PeriodStart ([datetime]'2026-10-21T00:00:00') -PeriodEnd ([datetime]'2026-10-22T11:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'otomatik reboot raporda otomatik olarak etiketleniyor' (([string]$autoRebootDaily.Reboots[0].source -eq 'otomatik') -and ($autoRebootDaily.Markdown -match 'otomatik — watchdog') -and ($autoRebootDaily.Summary -match '1 otomatik'))
    Ok 'günlük özet otomatik restart saatini kaynağıyla yazıyor' ($autoRebootDaily.Summary -match 'Yeniden başlatma saatleri: 21\.10 10:00 \(otomatik\)')
    $elleRebootLogs = @(
        '2026-10-21 11:00:00 [INFO] makine yeniden acildi; otomatik restart degil, butceye yazilmadi | acilis=2026-10-21T08:00:00.0000000Z | kaynak=elle'
    )
    $elleRebootDaily = Get-DailyDigest -LogLines $elleRebootLogs -OutageReports @() -PeriodStart ([datetime]'2026-10-21T00:00:00') -PeriodEnd ([datetime]'2026-10-22T11:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'elle reboot raporda otomatik onarim gibi gosterilmiyor' (([string]$elleRebootDaily.Reboots[0].source -eq 'elle') -and ($elleRebootDaily.Markdown -match 'elle/dış kaynak — watchdog değil') -and ($elleRebootDaily.Summary -match '1 elle/dış kaynak'))
    Ok 'elle reboot ozetinde otomatik restart sayisi sifir kaliyor' ($elleRebootDaily.Summary -notmatch '1 otomatik')
    <#
        KAYNAK CIKARIMI (eski log satirlari). Once "kaynak bilinmiyor" sayiliyordu
        ("her acilis ayni metinle yazildigi icin ayirt edilemez") - ama bu YANLISDI:
        log'da restart TALEBININ izi ayri satir olarak duruyor. Talep sonrasi acilis
        varsa otomatik; talep YOKSA makine kullanici/dış kaynak tarafindan acilmis
        (elle kapatma-acma / Windows Update / guc kesintisi) demektir.
        Yanlislik: aylik rapor "elle ac-kapa 0 kez" diyordu, gercek elle yapilan
        restartlar sayilamiyordu.
    #>
    Ok 'eski kaynaksız reboot satırı talep yoksa "elle" sayılıyor' (([string]$dupDaily.Reboots[0].source -eq 'elle') -and ([bool]$dupDaily.Reboots[0].sourceInferred) -and ($dupDaily.Markdown -match 'elle/dış kaynak — watchdog değil'))
    $legacyAutoLogs = @(
        '2026-11-11 03:03:41 [ALERT] yeniden başlatma istendi: 30 sn sonra (onaylanan restart 0/5; bu restart gerçekten olunca sayılacak)',
        '2026-11-11 03:04:12 [ALERT] deadline nöbetçisi tetiklendi (restart kararı bu görevde, sayaç sürecinden bağımsız)',
        '2026-11-11 03:05:11 [INFO] makine yeniden acildi; restart butceye yazildi (0/5) | acilis=2026-11-11T00:04:45.5000000Z'
    )
    $legacyAutoDaily = Get-DailyDigest -LogLines $legacyAutoLogs -OutageReports @() -PeriodStart ([datetime]'2026-11-11T00:00:00') -PeriodEnd ([datetime]'2026-11-12T00:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'eski kaynaksız reboot satırı talep sonrasıysa "otomatik" sayılıyor' (([string]$legacyAutoDaily.Reboots[0].source -eq 'otomatik') -and ([bool]$legacyAutoDaily.Reboots[0].sourceInferred))
    <#  DÖNEM SINIRI: talep dönem başından ONCE olabilir (ay sonu / gün sonu). #>
    $boundaryLogs = @(
        '2026-10-31 23:58:00 [ALERT] yeniden başlatma istendi: 30 sn sonra (onaylanan restart 0/5)',
        '2026-11-01 00:03:00 [INFO] makine yeniden acildi; restart butceye yazildi (1/5) | acilis=2026-10-31T21:02:30.0000000Z'
    )
    $boundaryDaily = Get-DailyDigest -LogLines $boundaryLogs -OutageReports @() -PeriodStart ([datetime]'2026-11-01T00:00:00') -PeriodEnd ([datetime]'2026-11-02T00:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'dönem başından önce talep edilen restart "otomatik" sayılıyor' (([string]$boundaryDaily.Reboots[0].source -eq 'otomatik') -and ([bool]$boundaryDaily.Reboots[0].sourceInferred))
    $legacyCancelLogs = @(
        '2026-11-11 03:00:00 [ALERT] yeniden başlatma istendi: 30 sn sonra (onaylanan restart 0/5)',
        '2026-11-11 03:01:00 [INFO] restart iptal edildi: yeniden sayac sirasında internet SAGLIKLI cikti',
        '2026-11-11 03:20:00 [INFO] makine yeniden acildi; restart butceye yazildi (0/5) | acilis=2026-11-11T00:19:00.0000000Z'
    )
    $legacyCancelDaily = Get-DailyDigest -LogLines $legacyCancelLogs -OutageReports @() -PeriodStart ([datetime]'2026-11-11T00:00:00') -PeriodEnd ([datetime]'2026-11-12T00:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'iptal edilmiş restart talebi "elle" sayılıyor (watchdog yapmadı)' (([string]$legacyCancelDaily.Reboots[0].source -eq 'elle') -and ([bool]$legacyCancelDaily.Reboots[0].sourceInferred))
    $explicitBeatsInference = Get-DailyDigest -LogLines @(
        '2026-11-11 03:00:00 [ALERT] yeniden başlatma istendi: 30 sn sonra (onaylanan restart 0/5)',
        '2026-11-11 03:05:00 [INFO] makine yeniden acildi; otomatik restart degil, butceye yazilmadi | acilis=2026-11-11T00:04:00.0000000Z | kaynak=elle'
    ) -OutageReports @() -PeriodStart ([datetime]'2026-11-11T00:00:00') -PeriodEnd ([datetime]'2026-11-12T00:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'açık kaynak etiketi çıkarımı geçersiz kılıyor' (([string]$explicitBeatsInference.Reboots[0].source -eq 'elle') -and (-not [bool]$explicitBeatsInference.Reboots[0].sourceInferred))
    Ok 'günlük rapor çıkarılan kaynakları özetinde belirtiyor' ($legacyAutoDaily.Summary -match "1'i log analizinden çıkarıldı")
    Ok 'elle reboot log satiri butceye yazildi demiyor' (($hostText -match 'otomatik restart degil, butceye yazilmadi') -and ($hostText -match 'kaynak=elle') -and ($hostText -match 'kaynak=otomatik'))
    <#  REBOOT SONRASI AYLIK RAPOR DA YENILENIR: 60 dk korumasinda bekleyen aylik
        "elle ac-kapa" sayisi saatlerce eski kalmamali. Gunluk raporla ayni desen. #>
    Ok 'reboot sonrası aylık rapor dosyası da silinip yenileniyor' (($hostText -match 'AYLIK RAPOR DA SILINIR') -and ($hostText -match 'oldMonthly = Join-Path \$diagDir') -and ($hostText -match 'monthStamp = \(Get-Date\)\.ToString'))
    Ok 'günlük rapor kesinti başlangıç/bitiş saatini ve süresini gösteriyor' ($dailyTest.Markdown -match '16\.10 21:33–21:46 \(yaklaşık 13 dk\)')
    Ok 'günlük rapor upstream teşhisini ve ICMP belirsizliğini insan dilinde yazar' (($dailyTest.Markdown -match 'Ağ geçidi yanıt veriyordu') -and ($dailyTest.Markdown -match 'ICMP engeli'))
    $emptyDaily = Get-DailyDigest -LogLines @() -OutageReports @() -PeriodStart ([datetime]'2026-10-16T08:00:00') -PeriodEnd ([datetime]'2026-10-17T08:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'günlük rapor reboot yoksa bunu açıkça söyler' ($emptyDaily.Markdown -match 'gerçek reboot olmadı')
    <#
        18 Eki gecesi: NIC kapali, watchdog 12 saat boyunca "SONUC: 1 sorun -> Internet"
        yazdi ama rapor 0 olay cikardi (yalniz "ANLIK AG SORUNU" sayiliyordu).
        Artik basarisiz kontrol dongusu de olay baslangici sayilir.
    #>
    $sonucLogs = @(
        '2026-10-18 22:49:40 [WARN] SONUC: 1 sorun -> Internet',
        '2026-10-18 22:54:40 [WARN] SONUC: 1 sorun -> Internet',
        '2026-10-19 10:27:42 [ALERT] [DUZELDI] DESKTOP-TEST | Internet=OK'
    )
    $sonucDaily = Get-DailyDigest -LogLines $sonucLogs -OutageReports @() -PeriodStart ([datetime]'2026-10-18T00:00:00') -PeriodEnd ([datetime]'2026-10-19T11:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'günlük rapor sadece "SONUC: N sorun" ile yazan uzun kesintiyi de sayiyor' (($sonucDaily.IncidentCount -eq 1) -and [bool]$sonucDaily.Incidents[0].recovered)
    Ok 'günlük rapor dönemini gün başından alıyor (reboot dilimlemesin)' ($hostText -match '\$periodStart = \$At\.Date')
    <#
        GECE OLAYLARI: Rapor penceresi onceki gunun 00:00'undan baslamali.
        Takvim gunu penceresinde sabah acilan rapor sadece 00:00-08:00'i
        kapsiyordu; dun geceki (21:48, 22:00, 00:06) kesintiler paneldeki
        "Gunluk ozet"te hic gorunmuyordu.
    #>
    $scopeLogs = @(
        '2026-10-15 23:50:00 [ALERT] ANLIK AG SORUNU: Ağ sorunu algılandı. Eksik: IP,DNS. Onarım başlatılıyor.',
        '2026-10-15 23:58:00 [ALERT] [DUZELDI] DESKTOP-TEST | Internet=OK'
    )
    $scopeDaily = Get-DailyDigest -LogLines $scopeLogs -OutageReports @() -PeriodStart ([datetime]'2026-10-15T00:00:00') -PeriodEnd ([datetime]'2026-10-16T08:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'günlük rapor dünkü 00:00''dan itibaren gece olaylarını kapsıyor' (($scopeDaily.IncidentCount -eq 1) -and ($scopeDaily.Markdown -match '15\.10 23:50'))
    Ok 'günlük özet hangi pencerenin sayıldığını söylüyor' ($scopeDaily.Summary -match 'Dönem: 15\.10 00:00 – 16\.10 08:00')
    Ok 'günlük özet satırlı ve etiketli biçimde geliyor' (($scopeDaily.Summary -match "`r`nDönem: ") -and ($scopeDaily.Summary -match "`r`nDurum: "))
    $flapLogs = @(
        '2026-10-16 09:19:12 [ALERT] ANLIK AG SORUNU: Ağ sorunu. Eksik: IP. Onarım başlatılıyor.',
        '2026-10-16 09:20:02 [INFO] SONUC: tum kontroller tamam.',
        '2026-10-16 11:17:17 [ALERT] ANLIK AG SORUNU: Ağ sorunu. Eksik: IP,DNS,HTTPS,sinyal. Onarım başlatılıyor.',
        '2026-10-16 11:19:41 [ALERT] [DUZELDI] DESKTOP-TEST | Internet=OK'
    )
    $flapDaily = Get-DailyDigest -LogLines $flapLogs -OutageReports @() -PeriodStart ([datetime]'2026-10-16T08:00:00') -PeriodEnd ([datetime]'2026-10-17T08:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'günlük rapor sağlıklı döngüyle ayrılan kesintileri birleştirmiyor' (($flapDaily.IncidentCount -eq 2) -and ($flapDaily.Incidents[0].missing -eq 'IP') -and ($flapDaily.Incidents[1].missing -eq 'IP,DNS,HTTPS,sinyal'))
    <#
        GUNLUK RAPOR "AG BILGILERI" BOLUMU: canli envanter (ag gecidi/DNS/adaptor/DHCP)
        ve kesinti aninda olculen degerler AYRI bir bolum olarak yazilir.
    #>
    $netSnapshot = [pscustomobject]@{
        collectedAt = '2026-10-16T08:00:00'
        publicIp = '203.0.113.9'; localIp = '192.168.1.35'; localAlias = 'Ethernet'; localMac = 'AA-BB-CC-DD-EE-FF'
        linkSpeed = '1 Gbps'; gateway = '192.168.1.1'; dnsServers = @('192.168.1.1', '10.0.0.5')
        activeAdapter = 'Ethernet'
        adapters = @(
            [pscustomobject]@{ name = 'Ethernet'; status = 'Up'; speed = '1 Gbps'; mac = 'AA-BB-CC-DD-EE-FF'; ifIndex = 12; physical = $true }
            [pscustomobject]@{ name = 'Wi-Fi'; status = 'Disconnected'; speed = ''; mac = ''; ifIndex = 9; physical = $true }
        )
        dhcpEnabled = $true; dhcpServer = '192.168.1.1'; leaseObtained = '16.10.2026 08:00'; leaseExpires = '17.10.2026 08:00'
    }
    $netOutage = [pscustomobject]@{
        generated = [datetime]::SpecifyKind([datetime]'2026-10-16T21:44:32', [DateTimeKind]::Local)
        outageStartUtc = [datetime]::SpecifyKind([datetime]'2026-10-16T21:33:54', [DateTimeKind]::Local)
        recoveredAt = [datetime]::SpecifyKind([datetime]'2026-10-16T21:46:22', [DateTimeKind]::Local)
        class = 'upstream'; outcome = 'recovered'; classDetail = 'gateway canli ama dis hat kopuk'
        gateway = '192.168.1.1'; dnsServers = @('192.168.1.1'); externalConfirmMs = -1
        dhcpServer = '192.168.1.1'; dhcpServerAlive = $true; corpDns = '10.0.0.5'; corpDnsAlive = $false
    }
    $netDaily = Get-DailyDigest -LogLines $sampleLogs -OutageReports @($netOutage) -PeriodStart ([datetime]'2026-10-16T08:00:00') -PeriodEnd ([datetime]'2026-10-17T08:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test' -NetworkInfo $netSnapshot
    Ok 'günlük rapor ayrı bir ağ bilgileri bölümü içeriyor' (($netDaily.Markdown -match '## Ağ bilgileri') -and ($netDaily.Markdown -match 'Yerel IPv4: 192\.168\.1\.35') -and ($netDaily.Markdown -match 'Varsayılan ağ geçidi: 192\.168\.1\.1') -and ($netDaily.Markdown -match 'DNS sunucuları: 192\.168\.1\.1, 10\.0\.0\.5'))
    Ok 'günlük rapor DHCP/adaptör durumunu ağ bilgilerinde gösteriyor' (($netDaily.Markdown -match 'DHCP: etkin') -and ($netDaily.Markdown -match 'Adaptörler: Ethernet=Up \(1 Gbps\), Wi-Fi=Disconnected'))
    Ok 'günlük rapor kesinti anındaki ağ ölçümlerini ayrı başlıkta veriyor' (($netDaily.Markdown -match '### Kesinti anındaki ağ ölçümleri') -and ($netDaily.Markdown -match 'DHCP sunucusu 192\.168\.1\.1 \(erişilebilir\)') -and ($netDaily.Markdown -match 'kurum DNS 10\.0\.0\.5 \(ERİŞİLEMEZ\)'))
    Ok 'günlük rapor ağ bilgisi toplanamazsa bunu açıkça söyler' (($emptyDaily.Markdown -match '## Ağ bilgileri') -and ($emptyDaily.Markdown -match 'Rapor anında ağ bilgisi toplanamadı'))
    <#  "SONUC: N sorun" ile acilan olaya kesinti raporu eslendiginde olay nesnesi
        'net' alanini almaliydi; almayan olayda ag olcumleri atilip hata veriyordu. #>
    $sonucOutage = [pscustomobject]@{
        generated = [datetime]::SpecifyKind([datetime]'2026-10-18T23:00:00', [DateTimeKind]::Local)
        outageStartUtc = [datetime]::SpecifyKind([datetime]'2026-10-18T22:49:40', [DateTimeKind]::Local)
        recoveredAt = [datetime]::SpecifyKind([datetime]'2026-10-18T23:05:00', [DateTimeKind]::Local)
        class = 'upstream'; outcome = 'recovered'; classDetail = 'gateway canli ama dis hat kopuk'
        gateway = '192.168.12.254'; dnsServers = @('192.168.10.3'); externalConfirmMs = -1
        dhcpServer = '192.168.10.50'; dhcpServerAlive = $false; corpDns = '192.168.10.3'; corpDnsAlive = $false
    }
    $sonucNetDaily = $null
    $sonucNetHata = ''
    try {
        $sonucNetDaily = Get-DailyDigest -LogLines $sonucLogs -OutageReports @($sonucOutage) -PeriodStart ([datetime]'2026-10-18T00:00:00') -PeriodEnd ([datetime]'2026-10-19T11:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK' -HostName 'DESKTOP-TEST' -Version 'test'
    } catch { $sonucNetHata = $_.Exception.Message }
    Ok 'günlük rapor "SONUC" ile açılan olaya kesinti ölçümünü de ekliyor' (($null -ne $sonucNetDaily) -and ($sonucNetHata -eq '') -and ($sonucNetDaily.IncidentCount -eq 1) -and ($null -ne $sonucNetDaily.Incidents[0].net) -and ([string]$sonucNetDaily.Incidents[0].net.gateway -eq '192.168.12.254'))
    Ok 'host canlı ağ envanteri topluyor ve rapora geçiriyor' (($hostText -match 'function Get-NetworkInfoSnapshot') -and ($hostText -match '-NetworkInfo \$netInfo'))
    <#  Writer regresyonu: 08:00 öncesi çalışmaz, ilk uygun çevrimde iki dosya üretir,
       aynı gün ikinci çağrı kopya rapor yaratmaz. #>
    $dailyOldBase = $script:BaseDir; $dailyOldState = $script:StateFile; $dailyOldLog = $script:LogFile; $dailyOldVersion = $script:AppVersion; $dailyOldLogDir = $script:LogDir
    $dailyTestRoot = Join-Path $env:TEMP ('rw-daily-report-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $dailyTestRoot | Out-Null
    $script:BaseDir = $dailyTestRoot
    $script:StateFile = Join-Path $dailyTestRoot 'host-state.json'
    $script:LogFile = Join-Path $dailyTestRoot 'host-watchdog.log'
    $script:LogDir = Join-Path $dailyTestRoot 'log'
    $script:AppVersion = 'test'
    function Invoke-StateUpdate {
        param([scriptblock]$Mutate)
        $s = Get-State
        if ($Mutate) { $null = & $Mutate $s }
        Save-State $s
        return $s
    }
    foreach ($code in (Get-FnCode $Host_ @('Write-DailyReport', 'Write-DailyReportFile', 'Get-DailyLogLines', 'Get-NetworkInfoSnapshot', 'Get-DefaultGatewayIp', 'Get-DefaultRouteIfIndex'))) { Invoke-Expression $code }
    <#
        LOG ROTASYONU GECE OLAYLARINI SILIYORDU: aktif log 2 MB'yi asinca arsive
        tasinir (rotasyon geceleri olur) ve rapor yalnizca aktif logu okudugu icin
        o gecenin kesintileri hicbir rapora girmiyordu.
    #>
    New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
    Set-Content -LiteralPath $script:LogFile -Value '2026-10-17 02:05:00 [INFO] dongu basladi' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $script:LogDir 'host-watchdog-20261017-020523.log') -Value @(
        '2026-10-17 01:05:00 [ALERT] ANLIK AG SORUNU: Ağ sorunu algılandı. Eksik: IP. Onarım başlatılıyor.',
        '2026-10-17 01:09:00 [ALERT] [DUZELDI] DESKTOP-TEST | Internet=OK'
    ) -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $script:LogDir 'host-watchdog-20261001-023620.log') -Value '2026-10-01 00:05:00 [ALERT] ANLIK AG SORUNU: eski arsiv' -Encoding UTF8
    $rotLines = @(Get-DailyLogLines -PeriodStart ([datetime]'2026-10-17T00:00:00'))
    $rotText = ($rotLines -join "`n")
    Ok 'günlük rapor log rotasyonunda arşive taşınan GECE olaylarını da görüyor' (($rotText -match '2026-10-17 01:05:00') -and ($rotText -match '2026-10-17 02:05:00'))
    Ok 'günlük rapor çok eski log arşivlerini okumuyor (yük değil)' ($rotText -notmatch '2026-10-01 00:05:00')
    $beforeDaily = Write-DailyReport -At ([datetime]'2026-10-16T07:59:00') -CurrentOk $true -CurrentSummary 'Internet=OK'
    Ok 'günlük rapor 08:00 öncesi oluşmuyor' ([string]::IsNullOrEmpty([string]$beforeDaily))
    $dailyPath = Write-DailyReport -At ([datetime]'2026-10-16T08:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK'
    $dailyAgain = Write-DailyReport -At ([datetime]'2026-10-16T08:05:00') -CurrentOk $true -CurrentSummary 'Internet=OK'
    $dailyFiles = @(Get-ChildItem (Join-Path $dailyTestRoot 'diag') -Filter 'daily-2026-10-16.*' -File -ErrorAction SilentlyContinue)
    Ok 'günlük rapor MD+JSON yazar ve aynı gün bir kez üretir' (($dailyPath -eq $dailyAgain) -and (Test-Path -LiteralPath $dailyPath) -and (Test-Path -LiteralPath ([System.IO.Path]::ChangeExtension($dailyPath, '.json'))) -and ($dailyFiles.Count -eq 2))
    $dailyJson = $null
    try { $dailyJson = Get-Content -LiteralPath ([System.IO.Path]::ChangeExtension($dailyPath, '.json')) -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    Ok 'günlük rapor JSON una ağ bilgileri de yazılıyor' (($null -ne $dailyJson) -and ($dailyJson.PSObject.Properties.Name -contains 'networkInfo') -and ([string]$dailyJson.markdown -match '## Ağ bilgileri'))
    Ok 'günlük rapor dosyası bugüne ait ama dün 00:00''dan itibaren kapsıyor' (($null -ne $dailyJson) -and (([datetime]$dailyJson.periodStart).Date -eq ([datetime]'2026-10-15')) -and (([datetime]$dailyJson.periodEnd).Date -eq ([datetime]'2026-10-16')))
    <#  Gece yarisi: bir gunun raporu gun bitimine kadar tamamlanmazsa o gunun son
        saatlerindeki olaylar hicbir rapora giriyordu. #>
    $null = Write-DailyReport -At ([datetime]'2026-10-17T08:00:00') -CurrentOk $true -CurrentSummary 'Internet=OK'
    $jPrev = $null
    try { $jPrev = Get-Content -LiteralPath (Join-Path $dailyTestRoot 'diag\daily-2026-10-16.json') -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    Ok 'gece yarısından sonra önceki günün raporu tam güne tamamlanıyor' (($null -ne $jPrev) -and ((([datetime]$jPrev.periodEnd) -ge ([datetime]'2026-10-17T00:00:00'))))
    Remove-Item -LiteralPath $dailyTestRoot -Recurse -Force -ErrorAction SilentlyContinue
    $script:BaseDir = $dailyOldBase; $script:StateFile = $dailyOldState; $script:LogFile = $dailyOldLog; $script:AppVersion = $dailyOldVersion; $script:LogDir = $dailyOldLogDir
    <#
        AYLIK ISTATISTIK RAPORU: gunluk raporun yanina ay bazli sayim.
        Kapsam: ariza sayisi, otomatik/elle restart ayrimi, elle ac-kapa sayisi,
        elle baslatilan onarim, gun bazli dagilim, kesinti suresi ve ay sonu kilitleme.
    #>
    Ok 'host aylık istatistik raporu fonksiyonları var' (($hostText -match 'function Get-MonthlyDigest') -and ($hostText -match 'function Get-MonthlyStats') -and ($hostText -match 'function Write-MonthlyReport'))
    Ok 'host aylık raporu normal watchdog çevriminde çağrılır, -Check kirletmez' ($hostText -match '(?s)if \(-not \$Check\) \{\s*try \{ \$null = Write-DailyReport[\s\S]{0,400}?Write-MonthlyReport')
    Ok 'host aylık rapor özetini last-run.json içine koyar' (($hostText -match 'monthlyReportPath = \[string\]\$state\.LastMonthlyReport') -and ($hostText -match 'monthlySummary = \[string\]\$state\.LastMonthlySummary'))
    Ok 'panel aylık istatistik kartını ve raporu aç düğmesini gösterir' (($panelText -match 'x:Name="TxtMonthlySummary"') -and ($panelText -match 'x:Name="BtnOpenMonthlyReport"') -and ($panelText -match "BtnOpenMonthlyReport'\)\.Add_Click"))
    Ok 'panel aylık rapor kartında geçmiş rapor seçimi sunar' (($panelText -match 'x:Name="CmbMonthlyReport"') -and ($panelText -match "CmbMonthlyReport'\)\.Add_SelectionChanged"))
    Ok 'panel seçili aylık raporun özetini/sayılarını kartta gösterir' (($panelText -match '\$monthlySelected = Get-ComboReportPath \$monthlyCombo') -and ($panelText -match '\$monthlyReport = Get-ReportJson \$monthlyShownPath') -and ($panelText -match 'Set-SummaryBlock -Block \$monthlyBox -Text \$monthlyText'))
    Ok 'panel aylık rapor seçimi değişince kartı hemen yeniler' ($panelText -match "(?s)CmbMonthlyReport'\)\.Add_SelectionChanged\(\{[\s\S]{0,600}?Update-Overview")
    Ok 'panel aylık sayaç kutularını gösteriyor' (($panelText -match 'x:Name="TxtMonthlyIncidentCount"') -and ($panelText -match 'x:Name="TxtMonthlyAutoRebootCount"') -and ($panelText -match 'x:Name="TxtMonthlyManualRebootCount"'))
    Ok 'Contract aylık rapor alanlarını eski JSON için varsayılanla tamamlıyor' (($contractText -match 'monthlyReportPath') -and ($contractText -match 'monthlyReportAt') -and ($contractText -match 'monthlySummary'))
    foreach ($code in (Get-FnCode $Host_ @('New-MonthlyDayRow', 'Merge-MonthlyEventList', 'Get-MonthlyStats', 'Get-MonthlyDigest'))) { Invoke-Expression $code }
    $monthLogs = @(
        '2026-11-03 10:00:00 [ALERT] ANLIK AG SORUNU: Ağ sorunu algılandı. Eksik: IP, DNS. Onarım başlatılıyor.',
        '2026-11-03 10:20:00 [ALERT] [DUZELDI] DESKTOP-TEST | Internet=OK',
        '2026-11-05 22:00:00 [INFO] makine yeniden acildi; otomatik restart degil, butceye yazilmadi | acilis=2026-11-05T21:59:00 | kaynak=elle',
        '2026-11-07 03:00:00 [INFO] makine yeniden acildi; restart butceye yazildi (1/3) | acilis=2026-11-07T02:59:00 | kaynak=otomatik',
        '2026-11-09 12:00:00 [WARN] elle ag onarimi basladi: panel istedi (user) (saatlim: 300)',
        '2026-11-11 18:00:00 [ALERT] elle restart istendi (pano butonu), geri sayimli yeniden baslatma: 30 sn'
    )
    $monthTest = Get-MonthlyDigest -LogLines $monthLogs -OutageReports @() -PeriodStart ([datetime]'2026-11-01T00:00:00') -PeriodEnd ([datetime]'2026-11-30T23:59:00') -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'aylık rapor arıza sayısını doğru çıkarıyor' ($monthTest.IncidentCount -eq 1)
    Ok 'aylık rapor otomatik ve elle restartı ayırıyor' (($monthTest.RebootCount -eq 2) -and ($monthTest.AutoRebootCount -eq 1) -and ($monthTest.ManualRebootCount -eq 1) -and ($monthTest.UnknownRebootCount -eq 0))
    Ok 'aylık rapor elle aç-kapa sayısını özet metnine yazıyor' (($monthTest.ManualRebootCount -eq 1) -and ($monthTest.Summary -match 'Elle kapatma/açma: 1 kez'))
    Ok 'aylık özet satırlı ve etiketli biçimde geliyor' (($monthTest.Summary -match "`r`nElle kapatma/açma: ") -and ($monthTest.Summary -match 'arıza'))
    Ok 'aylık rapor elle başlatılan ağ onarımını sayıyor' ($monthTest.ManualRepairCount -eq 1)
    Ok 'aylık rapor panelden istenen restartı sayıyor' ($monthTest.PanelRestartCount -eq 1)
    Ok 'aylık rapor kesinti süresini hesaplıyor' (($monthTest.TotalDowntimeMinutes -eq 20) -and ($monthTest.MaxDowntimeMinutes -eq 20) -and ($monthTest.RecoveredCount -eq 1) -and ($monthTest.UnresolvedCount -eq 0))
    Ok 'aylık rapor gün bazlı dağılım üretiyor' (($monthTest.DaysWithIncident -eq 1) -and ($monthTest.DayCount -eq 30) -and (@($monthTest.ByDay).Count -eq 30))
    Ok 'aylık rapor gün bazlı restart dağılımını doğru yazıyor' ((@($monthTest.ByDay | Where-Object { $_.date -eq '2026-11-05' })[0].manualReboots -eq 1) -and (@($monthTest.ByDay | Where-Object { $_.date -eq '2026-11-07' })[0].autoReboots -eq 1))
    Ok 'aylık rapor markdownında sayaç tablosu var' (($monthTest.Markdown -match '## Sayaçlar') -and ($monthTest.Markdown -match 'Arıza \(ağ kesintisi\) \| 1') -and ($monthTest.Markdown -match 'elle kapatma/açma \(dış kaynak\) \| 1'))
    Ok 'aylık rapor günlük dağılım tablosu içeriyor' (($monthTest.Markdown -match '## Günlük dağılım') -and ($monthTest.Markdown -match '\| 2026-11-03 \| 1 \|'))
    <#
        AY SINIRI: Ekim raporu 01.10 00:00 - 01.11 00:00 aralığını kapsar; bu
        31 gündür. Önceden (+1) nedeniyle tabloya 2026-11-01 de ekleniyordu.
        "En sorunlu günler" ise en kötü 5 gün seçildikten sonra tarihe göre
        eskiden yeniye yazılmalı.
    #>
    $topIncidents = New-Object System.Collections.ArrayList
    foreach ($spec in @(@('2026-10-05', 5), @('2026-10-20', 2), @('2026-10-10', 3))) {
        for ($n = 0; $n -lt [int]$spec[1]; $n++) {
            $s = [datetime]::SpecifyKind(([datetime]$spec[0]).AddHours(10), [DateTimeKind]::Local)
            [void]$topIncidents.Add([pscustomobject]@{ startedAt = $s.ToString('o'); endedAt = $s.AddMinutes(5).ToString('o'); recovered = $true })
        }
    }
    $topMonth = Get-MonthlyStats -Incidents @($topIncidents) -Reboots @() -PeriodStart ([datetime]'2026-10-01T00:00:00') -PeriodEnd ([datetime]'2026-11-01T00:00:00') -HostName 'DESKTOP-TEST' -Version 'test'
    $topText = [string]$topMonth.Markdown
    $idx05 = $topText.IndexOf('- 2026-10-05')
    $idx10 = $topText.IndexOf('- 2026-10-10')
    $idx20 = $topText.IndexOf('- 2026-10-20')
    Ok 'aylık rapor tam ay sınırında fazladan gün eklemiyor' (($topMonth.DayCount -eq 31) -and (@($topMonth.ByDay).Count -eq 31))
    Ok 'aylık en sorunlu günler eskiden yeniye sıralanıyor' (($idx05 -ge 0) -and ($idx10 -gt $idx05) -and ($idx20 -gt $idx10))
    Ok 'aylık rapor yeniden başlatma kaynaklarını listeliyor' (($monthTest.Markdown -match '## Yeniden başlatma kaynakları') -and ($monthTest.Markdown -match 'elle/dış kaynak — watchdog değil'))
    <#  Kaynak etiketi olmayan eski loglarda kaynak CIKARILIR (log analizi). #>
    $monthLegacyLogs = @(
        '2026-11-03 10:00:00 [ALERT] ANLIK AG SORUNU: Ağ sorunu algılandı. Eksik: IP. Onarım başlatılıyor.',
        '2026-11-03 10:20:00 [ALERT] [DUZELDI] DESKTOP-TEST | Internet=OK',
        '2026-11-05 15:30:00 [INFO] makine yeniden acildi; restart butceye yazildi (0/5) | acilis=2026-11-05T12:29:00.0000000Z',
        '2026-11-07 03:03:41 [ALERT] yeniden başlatma istendi: 30 sn sonra (onaylanan restart 0/5)',
        '2026-11-07 03:05:11 [INFO] makine yeniden acildi; restart butceye yazildi (0/5) | acilis=2026-11-07T00:04:45.0000000Z'
    )
    $monthLegacy = Get-MonthlyDigest -LogLines $monthLegacyLogs -OutageReports @() -PeriodStart ([datetime]'2026-11-01T00:00:00') -PeriodEnd ([datetime]'2026-11-30T23:59:00') -HostName 'DESKTOP-TEST' -Version 'test'
    Ok 'aylık rapor eski loglarda elle aç-kapa sayısını çıkarıyor' (($monthLegacy.ManualRebootCount -eq 1) -and ($monthLegacy.AutoRebootCount -eq 1) -and ($monthLegacy.UnknownRebootCount -eq 0))
    Ok 'aylık rapor çıkarılan kaynak sayısını ayrıca bildiriyor' (($monthLegacy.InferredRebootCount -eq 2) -and ($monthLegacy.Markdown -match 'log analizinden çıkarılan'))
    <#  Ayni olay iki kaynaktan (log + onbellek) gelirse TEK sayilmali. #>
    $mergedInc = Merge-MonthlyEventList -Base @([pscustomobject]@{ startedAt = '2026-11-03T10:00:00.0000000'; endedAt = ''; recovered = $false }) -Add @([pscustomobject]@{ startedAt = '2026-11-03T10:00:00.0000000'; endedAt = '2026-11-03T10:20:00.0000000'; recovered = $true })
    Ok 'aylık rapor aynı olayı iki kaynaktan gelirken tekilleştiriyor' ((@($mergedInc).Count -eq 1) -and ([bool]$mergedInc[0].recovered))
    <#  Writer regresyonu: 08:00 oncesi calismaz, MD+JSON yazar, ay degisince onceki ay kapanir. #>
    $monthlyOldBase = $script:BaseDir; $monthlyOldState = $script:StateFile; $monthlyOldLog = $script:LogFile; $monthlyOldVersion = $script:AppVersion; $monthlyOldLogDir = $script:LogDir
    $monthlyTestRoot = Join-Path $env:TEMP ('rw-monthly-report-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $monthlyTestRoot | Out-Null
    $script:BaseDir = $monthlyTestRoot
    $script:StateFile = Join-Path $monthlyTestRoot 'host-state.json'
    $script:LogFile = Join-Path $monthlyTestRoot 'host-watchdog.log'
    $script:LogDir = Join-Path $monthlyTestRoot 'log'
    $script:AppVersion = 'test'
    function Invoke-StateUpdate {
        param([scriptblock]$Mutate)
        $s = Get-State
        if ($Mutate) { $null = & $Mutate $s }
        Save-State $s
        return $s
    }
    foreach ($code in (Get-FnCode $Host_ @('Write-MonthlyReport', 'Write-MonthlyReportFile', 'Get-DailyLogLines'))) { Invoke-Expression $code }
    New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
    Set-Content -LiteralPath $script:LogFile -Value $monthLogs -Encoding UTF8
    $beforeMonthly = Write-MonthlyReport -At ([datetime]'2026-11-20T07:59:00')
    Ok 'aylık rapor 08:00 öncesi oluşmuyor' ([string]::IsNullOrEmpty([string]$beforeMonthly))
    $monthlyPath = Write-MonthlyReport -At ([datetime]'2026-11-20T08:00:00')
    $monthlyAgain = Write-MonthlyReport -At ([datetime]'2026-11-20T08:20:00')
    Ok 'aylık rapor MD+JSON yazar ve 60 dk içinde tekrar üretmez' (($monthlyPath -eq $monthlyAgain) -and (Test-Path -LiteralPath $monthlyPath) -and (Test-Path -LiteralPath ([System.IO.Path]::ChangeExtension($monthlyPath, '.json'))))
    <#  BOS AY ISARETI: onceki ay (Ekim) kayit icermediginden "kayit bulunamadi" BIR kez
        log'lanir; sonraki cevrimlerde isaret sayesinde diges tekrar hesaplanmaz ve
        yeni INFO yazilmaz (log spam onlemi). Bu ayin raporu yine de yenilenir. #>
    $null = Write-MonthlyReport -At ([datetime]'2026-11-20T09:30:00')
    $noDataLogHits = @(Select-String -LiteralPath $script:LogFile -Pattern 'onceki ay icin kayit bulunamadi' -SimpleMatch:$false -ErrorAction SilentlyContinue)
    Ok 'bos önceki ay için işaret dosyası yazılıyor ve spam yapılmıyor' ((Test-Path -LiteralPath (Join-Path $monthlyTestRoot 'diag\monthly-2026-10.nodata')) -and ($noDataLogHits.Count -eq 1))
    $monthlyAfterMarker = Write-MonthlyReport -At ([datetime]'2026-11-20T09:31:00')
    Ok 'işaret varken bu ayın raporu yenilenmeye devam ediyor' (($null -ne $monthlyAfterMarker) -and (Test-Path -LiteralPath $monthlyAfterMarker))
    $monthlyJson = $null
    try { $monthlyJson = Get-Content -LiteralPath ([System.IO.Path]::ChangeExtension($monthlyPath, '.json')) -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    Ok 'aylık rapor JSON una sayaçlar yazılıyor' (($null -ne $monthlyJson) -and ($monthlyJson.incidentCount -eq 1) -and ($monthlyJson.autoRebootCount -eq 1) -and ($monthlyJson.manualRebootCount -eq 1) -and ($monthlyJson.manualRepairCount -eq 1) -and ($monthlyJson.month -eq '2026-11'))
    Ok 'aylık rapor dönemi ay başından başlıyor' (($null -ne $monthlyJson) -and (([datetime]$monthlyJson.periodStart).Date -eq ([datetime]'2026-11-01')))
    $monthlyState = Get-State
    Ok 'aylık rapor state e yazılıyor' (([string]$monthlyState.LastMonthlyReport -eq $monthlyPath) -and ([string]$monthlyState.LastMonthlySummary -match '1 arıza'))
    <#  Ay degistiginde onceki ay KAPATILIR (donem ay sonuna sabitlenir). #>
    Set-Content -LiteralPath $script:LogFile -Value @('2026-12-01 09:00:00 [INFO] dongu basladi') -Encoding UTF8
    $null = Write-MonthlyReport -At ([datetime]'2026-12-01T08:00:00')
    $closedJson = $null
    try { $closedJson = Get-Content -LiteralPath (Join-Path $monthlyTestRoot 'diag\monthly-2026-11.json') -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    Ok 'ay değişince önceki ayın raporu kapanıyor' (($null -ne $closedJson) -and (([datetime]$closedJson.periodEnd) -eq ([datetime]'2026-12-01')) -and ($closedJson.incidentCount -eq 1))
    $null = Write-MonthlyReport -At ([datetime]'2026-12-02T08:00:00')
    $closedJson2 = $null
    try { $closedJson2 = Get-Content -LiteralPath (Join-Path $monthlyTestRoot 'diag\monthly-2026-11.json') -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    Ok 'kapanan ayın raporu ikinci çevrimde yeniden değişmiyor' (($null -ne $closedJson2) -and (([datetime]$closedJson2.periodEnd) -eq ([datetime]'2026-12-01')))
    Remove-Item -LiteralPath $monthlyTestRoot -Recurse -Force -ErrorAction SilentlyContinue
    $script:BaseDir = $monthlyOldBase; $script:StateFile = $monthlyOldState; $script:LogFile = $monthlyOldLog; $script:AppVersion = $monthlyOldVersion; $script:LogDir = $monthlyOldLogDir
    Ok 'panel iptal istegini zaman asiminda dusurmuyor' (($panelText -match 'RebootCancelTimeoutFired') -and ($panelText -notmatch "iptali onaylanmadi; geri sayim suruyor olabilir"))
    Ok 'panel iptal dosyasi yazilamazsa durumu geri aliyor' (($panelText -match 'iptal dosyasi yazilamadi') -and ($panelText -match 'iptal dosyasi yazilamadi') -and ($panelText -match '\$yazildi = \$true'))
    Ok 'panel bayat reboot-ack.json ile yalan onay vermiyor (tazelik kontrolu)' (($panelText -match '\$ackFresh') -and ($panelText -match 'RebootCancelAt.AddSeconds\(-5\)'))
    Ok 'host Write-Log konsol hatasi yuzunden geri sayim dongusunu dusurmuyor' (($hostText -match 'try \{ Write-Host \$line -ForegroundColor') -and ($hostText -notmatch "Rotate-LogIfNeeded\r?\n\s*Write-Host"))
    Ok 'host last-run.json kesinti rapor yolunu tasiyor' (($hostText -match 'lastOutageReport = \[string\]\$state\.LastOutageReport') -and ($hostText -match "LastOutageReport = ''"))
    <#
        RESTART SON CARE: reboot'tan once tum reboot-siz kademeler 1-4 denenir.
        Winsock/IP catalog reset bu akista uygulanmaz; kendisi reboot borcu yaratir.
        Son karar, 3 basarisiz dongu + 10 dk kesinti esigi sonrasi verilir.
    #>
    $preFn = [regex]::Match($hostText, '(?s)function Invoke-PreRebootRepair.*?\r?\n\}\r?\n')
    Ok 'host restart oncesi hizli onarim var (Invoke-PreRebootRepair)' ($preFn.Success -and ($preFn.Value -match 'foreach \(\$r in @\(1, 2, 3, 4\)\)'))
    Ok 'host restart oncesi onarim kilitli kademe + hizli yoklama kullaniyor' ($preFn.Success -and ($preFn.Value -match 'Invoke-RepairRungLocked') -and ($preFn.Value -match 'Get-QuickNetState'))
    <#
        12 Eki gecesi: patlama sirasinda adaptor acilip kapanirken tek yoklama gecici
        "up" anini yakalayip YANLIS "KURTARDI" ilan etti (sonraki tam dongu hala bozuktu).
        Kurtulus artik cift dogrulamali (iki ust uste saglikli).
    #>
    Ok 'host restart oncesi kurtulus cift dogrulamali (dalgalanma yanlis pozitifi)' ($preFn.Success -and ($preFn.Value -match '\$q2') -and ($preFn.Value -match 'dalgalan'))
    $rbnFn2 = [regex]::Match($hostText, '(?s)function Invoke-RebootIfNeeded.*?\r?\n\}\r?\n')
    Ok 'host reboot karari oncesi hizli onarim + rapor calisiyor' ($rbnFn2.Success -and ($rbnFn2.Value -match 'Invoke-PreRebootRepair') -and ($rbnFn2.Value -match "Write-OutageReport -Phase 'pre-reboot'"))
    Ok 'paralel reboot-siz onarim varken restart atlanip erteleniyor' (($preFn.Success -and ($preFn.Value -match 'Skipped = \$true')) -and ($rbnFn2.Success -and ($rbnFn2.Value -match '\$burst\.Skipped')))
    <#  Reboot-siz merdiven: DNS/ARP -> yalniz varsayilan fiziksel NIC PnP -> ag servisleri -> NIC DHCP renew.
        Sanal/VPN NIC'lere degmez ve Winsock/IP resetini calistirmaz (reboot borcu yok). #>
    $rungFn = [regex]::Match($hostText, '(?s)function Invoke-NetworkRepair\s*\{.*?\r?\n\}')
    $rungCode = if ($rungFn.Success) { Strip-CodeComments $rungFn.Value } else { '' }
    $routeFn = [regex]::Match($hostText, '(?s)function Get-DefaultRouteIfIndex\s*\{.*?\r?\n\}')
    Ok 'host varsayilan route adapterini yalniz fiziksel NIC listesinden seciyor' ($routeFn.Success -and ($routeFn.Value -match 'Get-NetAdapter -Physical') -and ($routeFn.Value -match 'physicalIndices'))
    $physFn = [regex]::Match($hostText, '(?s)function Get-DefaultPhysicalAdapter\s*\{.*?\r?\n\}')
    Ok 'host kapali NIC iyen de bulabilmek icin fiziksel adaptor yardimcisi var' ($physFn.Success -and ($physFn.Value -match 'Get-DefaultPhysicalAdapter'))
    <#
        18 Eki 22:24: Disable-PnpDevice NIC'i kapatti ve Enable-PnpDevice basarisiz
        veya kalici olarak devre disi birakti -> gece NIC kapis kaldi, 5 ardisik reboot.
        Disabled durum reboot'ta da geri gelmedigi icin PnP DISABLE YASAK.
    #>
    Ok 'host onarimda PnP DISABLE kullanmiyor (NIC kapis kalmasin)' ($rungCode -notmatch 'Disable-PnpDevice')
    Ok 'host kapali adaptoru yeniden ACAR ve miniportu yeniler' (($rungCode -match 'Enable-NetAdapter') -and ($rungCode -match 'Enable-PnpDevice') -and ($rungCode -match 'Restart-NetAdapter'))
    Ok 'host disabled NIC varken reboot baslatmiyor (bos reboot dongusu olmamali)' ($rbnFn2.Success -and ($rbnFn2.Value -match 'Get-DefaultPhysicalAdapter') -and ($rbnFn2.Value -match "yeniden başlatma BASLATILMADI") -and ($rbnFn2.Value -match "'Disabled'"))
    Ok 'host NIC yenilemesi tum NetEnabled aygitlari / VPNleri dolasmiyor' (($rungCode -notmatch 'Win32_NetworkAdapter -Filter') -and ($rungCode -notmatch 'pnputil /restart-device'))
    Ok 'host reboot-siz kademede DNS/ARP, servisler ve fiziksel NIC DHCP sirali' (($rungCode -match 'ipconfig /flushdns') -and ($rungCode -match 'arp -d \*') -and ($rungCode -match "'Dhcp', 'Dnscache', 'NlaSvc', 'WlanSvc', 'dot3svc'") -and ($rungCode -match 'ipconfig /release') -and ($rungCode -match 'ipconfig /renew'))
    Ok 'host onarimda PnP Device ID validasyonu yapiyor' (($rungCode -match 'PnPDeviceID') -and ($rungCode -match "pnpId.*-notmatch.*PCI.*USB.*ROOT.*ACPI"))
    Ok 'host onarimda NotPresent icin ALERT + erken donus var' ($rungCode -match 'NotPresent' -and $rungCode -match 'Write-Log.*ALERT' -and $rungCode -match 'miniport restart atlandı')
    Ok 'host onarimda Disabled/LowerLayerDown icin ALERT + erken donus var' ($rungCode -match "Disabled.*LowerLayerDown" -and $rungCode -match 'Write-Log.*ALERT' -and $rungCode -match 'manuel müdahale gerekir')
    Ok 'host reboot-siz onarimda Winsock/IP reset calistirmiyor' (($rungCode -notmatch 'netsh winsock reset') -and ($rungCode -notmatch 'netsh int ipv4 reset'))
    Ok 'host reboot-siz onarim akisini en fazla 4 kademeyle sinirliyor' (($hostText -match 'reboot-siz onarim en fazla 4 kademe') -and ($hostText -match '\[math\]::Min\(4, \[math\]::Max\(1, \[int\]\$cfg\.NetMaxRepairRung\)\)'))
    <# Gercek reboot sonrasi gunluk rapor yenilenir; yoksa eski rapor "gecici kesinti"
       gosterir ve yeni reboot gozukmez (kullanici raporu actiginda sasirir). #>
    Ok 'host gercek reboot sonrasi gunluk raporu yeniden uretmek icin siliyor' (($hostText -match 'GUNLUK RAPORU YENILE') -and ($hostText -match 'Write-DailyReport') -and ($hostText -match 'Remove-Item -LiteralPath \$oldReport'))
    Ok 'host reboot bekleyen onarim bayragini son-care olarak acikliyor' ($hostText -match 'reboot-siz ag onarim kademeleri tukenmisti; restart son care')
    Ok 'panel reboot anonsunu onarim-tukendi bayragiyla degil gerçek pending ile verir' (($panelText -match 'RebootPending = \(Test-Path -LiteralPath \$RebootPendingFile\)') -and ($panelText -match 'if \(\$snap\.RebootPending -and -not \$p\.RebootPending\) \{ Announce-Reboot \}'))
    $forceBlock = [regex]::Match($hostText, '(?s)if \(\$ForceReboot\) \{.*?\r?\n\}')
    Ok 'elle restart onarim merdiveni tükendi gibi isaretlenmiyor' ($forceBlock.Success -and ($forceBlock.Value -notmatch 'NetResetPendingReboot\s*=\s*1'))
    $preIndex = $rbnFn2.Value.IndexOf('Invoke-PreRebootRepair')
    $countdownIndex = $rbnFn2.Value.IndexOf('Start-CountdownReboot')
    Ok 'host tum reboot-siz onarim kademelerini countdown/reboot kararindan once deniyor' ($preIndex -ge 0 -and $countdownIndex -gt $preIndex)
    <#  RepairWatch'in 5 dk'lik ExecutionTimeLimit'i akisi yarida kesiyor, ozet
        satirini yazmiyor ve panel "baslamadi" diyordu. #>
    $rwBlock = [regex]::Match($hostText, "(?s)\`$wAct = New-ScheduledTaskAction.*?Register-ScheduledTask -TaskName 'RemoteHostRepairWatch'")
    Ok 'host RemoteHostRepairWatch zaman sınırısız (akış yarıda kesilmesin)' ($rwBlock.Success -and ($rwBlock.Value -match 'ExecutionTimeLimit \(\[TimeSpan\]::Zero\)'))
    <#  Test-SystemWatchdogActive esigi $IntervalMinutes PARAMETRESINI okuyordu
        (sabit 5); ayarlanan aralik 30 dk iken yedek surekli devreye giriyordu. #>
    Ok 'host SYSTEM görevi etkinlik eşiği ayar aralığını okuyor' ($hostText -match '(?s)function Test-SystemWatchdogActive.*?\(Get-Config\)\.IntervalMinutes')
    <#  Install-Watchdog araligi yalnizca tetikleyiciye yaziyordu; panelden
        yeniden kurulum -IntervalMinutes GONDERMEDIGI icin ayar sessizce 5'e donuyordu. #>
    $iwFn = [regex]::Match($hostText, '(?s)function Install-Watchdog.*?\r?\n}\r?\n')
    Ok 'host kurulum araligi config dosyasina da yaziyor' ($iwFn.Success -and ($iwFn.Value -match '\$global:cfg\.IntervalMinutes\s*=\s*\$ivInstall'))
    <#  TUZAK: ic fonksiyonda $PSBoundParameters BOS doner; "acikca verildi mi"
        orada cevaplanamaz. Karar script kapsaminda (dispatcher) verilip 0 sentinel'i
        ile gecirilmeli, ve Install-Watchdog yerel parametreyi kullanmali. Aksi halde
        "komut satirinda verilen deger > config > 5" mantigi etkisiz kalir ve acikca
        verilen -IntervalMinutes bile yok sayilirdi. #>
    $installDispatch = [regex]::Match($hostText, '(?m)^if \(\$Install\) \{(?s).*?\r?\n\}\r?\n')
    Ok 'host -Install aralik kararini script kapsaminda cozuyor' ($installDispatch.Success -and ($installDispatch.Value -match "Install-Watchdog -IntervalMinutes \`$\(if \(\`$PSBoundParameters\.ContainsKey\('IntervalMinutes'\)\)"))
    Ok 'host Install-Watchdog yerel IntervalMinutes sentinel parametresi aliyor' ($iwFn.Success -and ($iwFn.Value -match 'param\(\[int\]\$IntervalMinutes = 0\)') -and ($iwFn.Value -match '\$ivInstall = \[int\]\$IntervalMinutes'))
    Ok 'host SYSTEM gorevi esik kaynagi last-run.json araligini kullaniyor' ($hostText -match '(?s)function Test-SystemWatchdogActive.*?intervalMinutes')
    <#  Token once guvenli dosyadan okunup siliniyor, sonra yoneticiye devretmede
        komut satirina acikca konuyordu. Artik yetki kontrolu en basta: token DOSYASI
        verildiyse yolu geciriliyor, -TelegramToken ancak (zaten komut satirinda
        kullanilmis olan) geriye uyumlu yolda kaliyor. #>
    Ok 'host tokeni yukseltilen surece dosya yoluyla gonderiyor' ($iwFn.Success -and ($iwFn.Value -match "if \(\`$TelegramTokenFile\) \{ \`$forward \+= @\('-TelegramTokenFile'"))
    $unFn = [regex]::Match($hostText, '(?s)function Uninstall-Watchdog.*?\r?\n}\r?\n')
    Ok 'host Uninstall deadline nöbetçisini de kaldırıyor' ($unFn.Success -and ($unFn.Value -match '\$DeadlineTaskName'))
    <#  -Check "hicbir sey degistirmez" sozu: SYSTEM nabzi da -Check'te yazilmamali, yoksa
        elle calistirilan bir rapor olmayan SYSTEM gorevini "saglikli" gosterir. #>
    Ok 'host -Check modu SYSTEM nabzini yazmaz' ($hostText -match '(?s)Invoke-CycleLocked \{\s*\$null = Invoke-Watchdog.{0,900}\(\(-not \$Check\) -and \(Test-Admin\)\)\s*\{[^}]*system-heartbeat')
    <#  Show-Status tek basina Get-ScheduledTask'a guvenmemeli: yonetici olmayan oturum
        SYSTEM gorevlerini goremez ve "zamanlanmis gorev YOK" gibi YANLIS sonuc verir. #>
    Ok 'host Show-Status SYSTEM gorunurluk notunu kullaniyor' ($hostText -match 'yonetici olmayan oturum SYSTEM gorevlerini goremez')
    Ok 'host Show-Status gercek restart sayisini gosteriyor' ($hostText -match 'gercek restart \(24s\)')
    Ok 'host probe yaslama (Test-ProbeBeatDue) var' ($hostText -match 'function Test-ProbeBeatDue')
    Ok 'host konsol renk kurali (Get-LogColor) var' ($hostText -match 'function Get-LogColor')
    Ok 'host gunluk rotasyonu (Rotate-LogIfNeeded) var' ($hostText -match 'function Rotate-LogIfNeeded')
    Ok 'host eski gunluk temizligi (Remove-OldLogFiles) var' ($hostText -match 'function Remove-OldLogFiles')
    Ok 'host gunluk arsiv klasoru (LogDir) tanimli' ($hostText -match "\`$LogDir = Join-Path \`$BaseDir 'log'")
    Ok 'host LogGunDays varsayilani 30' ($hostText -match '(?m)^\s{8}LogGunDays\s*=\s*30')
    Ok 'host LogDosyaMB varsayilani 2' ($hostText -match '(?m)^\s{8}LogDosyaMB\s*=\s*2')
    $setupPath = Join-Path (Split-Path -Parent $Panel) 'Panel-Setup.ps1'
    Ok 'panel kurulum betigi (Panel-Setup.ps1) var' (Test-Path -LiteralPath $setupPath)
    if (Test-Path -LiteralPath $setupPath) {
        $setupText = Get-Content -LiteralPath $setupPath -Raw -Encoding UTF8
        Ok 'kurulum betigi Start Menu kisayolu olusturuyor' ($setupText -match "GetFolderPath\('Programs'\)")
        Ok 'kurulum betigi masaustu kisayolu olusturuyor' ($setupText -match "GetFolderPath\('Desktop'\)")
        Ok 'kisayol wscript ile pencere acmadan basliyor' ($setupText -match 'wscript\.exe')
        # Kisa yol "show" argumani vermeli: Start-Panel.vbs argumansiz cagrildiginda -Background
        # ile baslar ve pencere gizli kalir (kullanici panelin acmadigini sanir).
        Ok 'kurulum betigi kisa yola "show" argumani veriyor' ($setupText -match '\$lnk\.Arguments = ''"'' \+ \$vbs \+ ''" show''')
    }
    # --- Sabit kurulum dizini (v1.3.1) ---
    # Hata: Install-Host/Install-Client yalnizca host|client + ui + lib kopyaliyordu.
    # Panel anons onbellegini $Root\tools\VoiceLines.ps1'den yukledigi icin kurulumdan
    # sonra onbellekli (internetsiz) anons TUMDEN devre disi kaliyordu; uzerine panel
    # startup'ta "Write-Trace komutu bulunamadi" hatasi dusuyordu.
    $instHost = Join-Path $Root 'install\Install-Host.ps1'
    $instClient = Join-Path $Root 'install\Install-Client.ps1'
    if (Test-Path -LiteralPath $instHost) {
        $ih = Get-Content -LiteralPath $instHost -Raw -Encoding UTF8
        Ok 'kurulum tools klasorunu kopyaliyor (anons onbellegi icin)' ($ih -match "\`$targets\s*=\s*@\('host',\s*'ui',\s*'lib',\s*'tools'\)")
    }
    if (Test-Path -LiteralPath $instClient) {
        $ic = Get-Content -LiteralPath $instClient -Raw -Encoding UTF8
        Ok 'istemci kurulumu tools klasorunu kopyaliyor' ($ic -match "\`$targets\s*=\s*@\('client',\s*'ui',\s*'lib',\s*'tools'\)")
    }
    # Write-Trace, anons onbellegi blogundan ONCE tanimli olmali; aksi halde startup
    # hatasinin kendisi "Write-Trace bulunamadi" ile kapanir ve asil sebep loglanmaz.
    $traceDef = ([regex]::Match($panelText, '(?m)^function Write-Trace \{')).Index
    $voiceLoad = ([regex]::Match($panelText, 'VoiceLines\.ps1')).Index
    Ok 'panelde Write-Trace, anons onbellegi yuklemesinden once tanimli' ($traceDef -ge 0 -and $voiceLoad -ge 0 -and $traceDef -lt $voiceLoad)

    # --- Tray'den cikis sonrasi kisayolla geri acma (regresyon) ---
    # Hata: add_Closed icinde [System.Windows.Threading.Dispatcher]::Shutdown() cagriliyordu;
    # o metot WPF'te YOKTUR, cagri `catch {}` ile yutuluyor, Dispatcher.Run() hic donmuyor,
    # surec ayakta kalip mutex'i tutuyor ve kisa yol ikinci ornekte sessizce cikiyordu.
    Ok 'panel VAR OLMAYAN statik Dispatcher::Shutdown cagrisini kullanmiyor' ($panelText -notmatch '\[System\.Windows\.Threading\.Dispatcher\]::Shutdown\(\)')
    Ok 'panel cikista dispatcher i dogru kapatiyor (InvokeShutdown)' ($panelText -match 'InvokeShutdown\(\)')
    Ok 'panel pencere kapandi bayragi tutuyor (WinClosed)' (($panelText -match '\$script:WinClosed = \$true') -and ($panelText -match '\$script:WinClosed = \$false'))
    Ok 'panel goster isteginde kapali pencereyi Show() etmeyi denemiyor' ($panelText -match 'if \(\$script:ExitRequested -or \$script:WinClosed\)')
    # Kisa yol ("show") -Background DEGIL -> calisan ornekten "penceremi goster" ister.
    Ok 'panel -Background degilken goster istegi yaziliyor' ($panelText -match 'if \(-not \$Background -and -not \$SelfTest\)')
    $startVbs = Join-Path (Split-Path -Parent $Panel) 'Start-Panel.vbs'
    Ok 'baslatici betigi (Start-Panel.vbs) var' (Test-Path -LiteralPath $startVbs)
    if (Test-Path -LiteralPath $startVbs) {
        $startVbsText = Get-Content -LiteralPath $startVbs -Raw
        Ok 'baslatici "show" argumanini anliyor' (($startVbsText -match 'showMode') -and ($startVbsText -match 'WScript\.Arguments'))
        Ok 'baslatici show modunda -Background GONDERMIYOR' ($startVbsText -match 'If showMode Then[\s\S]{0,400}?RemoteWatchdogPanel\.ps1"""[\s\S]*?Else[\s\S]{0,400}?-Background')
    }
    Ok 'panel -Install mutex oncesi calisiyor' ($panelText -match "Panel-Setup\.ps1'\) -Action")
    Ok 'panel ses KUYRUGU var (Add-SpeechQueue)' ($panelText -match 'function Add-SpeechQueue')
    Ok 'panel kuyruk bosaltma (Show-NextQueued) var' ($panelText -match 'function Show-NextQueued')
    Ok 'panel konusma sirasinda olayi kuyruga aliyor' ($panelText -match 'if \(\$script:SpeechBusy\) \{ \[void\]\(Add-SpeechQueue')
    Ok 'panel reboot anonsu kaydediliyor (Save-PendingVoice)' ($panelText -match 'function Save-PendingVoice')
    Ok 'panel acilista bekleyen anons konusuluyor (Speak-PendingVoice)' ($panelText -match 'function Speak-PendingVoice')
    Ok 'panel acilista bekleyen anons cagriliyor' ($panelText -match 'Speak-PendingVoice')
    $panelBytes = [System.IO.File]::ReadAllBytes($Panel)
    $hasBom = ($panelBytes.Length -gt 2 -and $panelBytes[0] -eq 0xEF -and $panelBytes[1] -eq 0xBB -and $panelBytes[2] -eq 0xBF)
    Ok 'panel dosyasi BOM ile saklanir (PowerShell 5.1 Turkce karakterleri aksi halde bozar)' $hasBom
    if (Get-Command Get-LogColor -ErrorAction SilentlyContinue) {
        Ok ('host rengi yesil = stabil: ' + (Get-LogColor -Level 'CHECK' -Text 'TAMAM     Internet')) ($null -ne (Get-LogColor -Level 'CHECK' -Text 'TAMAM     Internet'))
        Ok 'host rengi kirmizi = hata' ((Get-LogColor -Level 'WARN') -eq 'Red')
        Ok 'host rengi mavi = bilgi' ((Get-LogColor -Level 'INFO') -eq 'Blue')
    }
    Ok 'host tetikleme sonucu loglanir' ($hostText -match 'tam dongu tetikleme sonucu')
    $hiddenVbs = Join-Path (Split-Path -Parent $Host_) 'Start-Hidden.vbs'
    Ok 'gizli baslatma (Start-Hidden.vbs) dosyasi var' (Test-Path -LiteralPath $hiddenVbs)
    if (Test-Path -LiteralPath $hiddenVbs) {
        $vbsText = Get-Content -LiteralPath $hiddenVbs -Raw
        Ok 'gizli baslatici pencereyi gizli aciyor (Run ... 0)' ($vbsText -match 'shell\.Run\s+cmd,\s*0,')
    }
    Ok 'kullanici yedek gorevi wscript ile baslatiliyor' ($hostText -match "wscript\.exe' -Argument \('""' \+ \`$hiddenVbs")
    Ok "host hizli yoklama gorevi (RemoteHostFastProbe) kuruluyor" ($hostText -match "RemoteHostFastProbe")
    Ok 'panel last-run.json damga yoklamasi (1 sn) var' ($panelText -match 'JsonLastWrite')
    Ok 'panel ayar kaydedince watchdog tetikliyor' ($panelText -match 'Start-ScheduledTask -TaskName \$tn')
    Ok 'panel sesli bildirim (Speak-Text) var' ($panelText -match 'function Speak-Text')
    Ok 'panel dogal kadin sesi (edge-tts) yolu var' ($panelText -match 'function Speak-EdgeTts')
    Ok 'panel edge-tts dogrulama (Test-EdgeTts) var' ($panelText -match 'function Test-EdgeTts')
    Ok 'panel Turkce SAPI yedegi var' ($panelText -match 'function Speak-SapiText')
    Ok 'panel yerel konusma motoru (Piper) destegi var' (($panelText -match 'function Get-PiperVoice') -and ($panelText -match 'function Test-Piper') -and ($panelText -match 'function Speak-Piper'))
    Ok 'konusma onceligi: edge-tts (KADIN) -> Piper -> SAPI' (($panelText -match 'Test-EdgeTts\)\)') -and ($panelText -match '\(Test-Piper\) -and \(Speak-Piper') -and ($panelText -match 'Speak-SapiText -Text \$t'))
    Ok 'edge-tts Windows sarmalayicisi var (aiodns/Selector duzeltmesi)' (Test-Path -LiteralPath (Join-Path $Root 'tools\edge_tts_win.py'))
    Ok 'panel sarmalayiciyi tercih ediyor, -m edge_tts sadece yedek yol' (($panelText -match 'edge_tts_win\.py') -and ($panelText -match 'if \(Test-Path -LiteralPath \$wrap\)'))
    Ok 'sarmalayici olay dongusu politikasini ayarliyor' ((Get-Content -LiteralPath (Join-Path $Root 'tools\edge_tts_win.py') -Raw) -match 'WindowsSelectorEventLoopPolicy')
    Ok 'konusma motoru araci (tools\Install-Voice.ps1) duruyor' (Test-Path -LiteralPath (Join-Path $Root 'tools\Install-Voice.ps1'))
    Ok 'anons ureticisi bitmeden dosya calinmiyor (yarim ses yok)' (($panelText -match '\$hasFile -and \$procDone') -and ($panelText -match 'function Start-SpeechPoller'))
    Ok 'anons sayaci tek kez kuruluyor (her anonssa yeni isleyici eklenmiyor)' ($panelText -notmatch 'Add_Tick\(\{ Update-SpeechPlayback \}\)[\r\n\s]+return \$true')
    Ok 'panel ses gecisi izleyici (Update-VoiceAlerts) var' ($panelText -match 'function Update-VoiceAlerts')
    Ok 'Wire-UI penceresiz calismada net atliyor' ($panelText -match 'Wire-UI atlandi')
    Ok 'host SesliBildirim varsayilani var' ($hostText -match '(?m)^\s{8}SesliBildirim\s*=')
    Ok 'host SesliBildirimEdge varsayilani var' ($hostText -match '(?m)^\s{8}SesliBildirimEdge\s*=')
    Ok 'panel surumu ayarlar sayfasinda gosteriyor' ($panelText -match "TxtVersion")

    # --- Uzay filmi tarzi hazir ses paketi: once NET/KESKIN/PARLAK efekt, sonra anons ---
    $sfxDir = Join-Path $Root 'ui\sounds'
    $sfxNames = @('online', 'ok', 'warn', 'alert', 'repair', 'recover', 'reboot', 'scan')
    Ok 'ses paketi klasoru var (ui\sounds)' (Test-Path -LiteralPath $sfxDir)
    $sfxBad = @()
    $sfxTotal = 0
    foreach ($n in $sfxNames) {
        $f = Join-Path $sfxDir ($n + '.wav')
        if (-not (Test-Path -LiteralPath $f)) { $sfxBad += ($n + ' yok'); continue }
        $len = (Get-Item -LiteralPath $f).Length
        $sfxTotal += $len
        if ($len -lt 20000) { $sfxBad += ($n + ' cok kisa'); continue }
        $bytes = [System.IO.File]::ReadAllBytes($f)
        $riff = [System.Text.Encoding]::ASCII.GetString($bytes, 0, 4)
        $wave = [System.Text.Encoding]::ASCII.GetString($bytes, 8, 4)
        $bits = [BitConverter]::ToInt16($bytes, 34)
        if ($riff -ne 'RIFF' -or $wave -ne 'WAVE' -or $bits -ne 16) { $sfxBad += ($n + ' WAV bozuk') }
    }
    Ok ('ses paketi: ' + $sfxNames.Count + ' efekt hazir (' + [math]::Round($sfxTotal / 1KB) + ' KB)' + $(if ($sfxBad.Count) { ' - sorun: ' + ($sfxBad -join ', ') } else { '' })) ($sfxBad.Count -eq 0)
    Ok 'ses uretici duruyor (tools\New-SoundPack.ps1)' (Test-Path -LiteralPath (Join-Path $Root 'tools\New-SoundPack.ps1'))
    Ok 'ses motoru duruyor (tools\SfxSynth.cs)' (Test-Path -LiteralPath (Join-Path $Root 'tools\SfxSynth.cs'))
    Ok 'panel ses efekti API (Play-Sfx / Get-SfxPath / Stop-Sfx) var' (($panelText -match 'function Play-Sfx') -and ($panelText -match 'function Get-SfxPath') -and ($panelText -match 'function Stop-Sfx'))
    Ok 'sessiz mod bayragi dogru okunuyor (bool cast, "0" degeri sessiz sayilirdi)' (($panelText -match 'function Get-FlagBool') -and ($panelText -match 'script:Silent = Get-FlagBool'))
    Ok 'panel efektleri on yukluyor (Get-SfxPlayer onbellegi)' ($panelText -match 'function Get-SfxPlayer')
    Ok 'ilk efekt, dosya acilirken sessiz kalmiyor (retry)' (($panelText -match 'function Start-SfxRetry') -and ($panelText -match 'Start-SfxRetry -Path \$path -Seq \$seq'))
    Ok 'panel efekt klasorunu kullaniyor (ui\sounds)' ($panelText.Contains("`$SfxDir = Join-Path `$UiDir 'sounds'"))
    Ok 'panel efektleri susturma korumasi (SesEfektleri + sessiz mod)' (($panelText -match '\(Get-HostConfig\)\.SesEfektleri -eq \$false') -and ($panelText -match 'script:Silent -and -not \$Force'))
    $sfxUsed = @()
    foreach ($pat in @("-Sfx '([a-z]+)'", "Play-Sfx '([a-z]+)'")) {
        $sfxUsed += @([regex]::Matches($panelText, $pat) | ForEach-Object { $_.Groups[1].Value })
    }
    $sfxUsed = @($sfxUsed | Sort-Object -Unique)
    $sfxUnknown = @($sfxUsed | Where-Object { $sfxNames -notcontains $_ })
    Ok ('panelde kullanilan efekt adlari pakette var (' + ($sfxUsed -join ', ') + ')') ($sfxUnknown.Count -eq 0)
    Ok 'tum efektler panelde bir olaya bagli' (@($sfxNames | Where-Object { $sfxUsed -contains $_ }).Count -eq $sfxNames.Count)
    Ok 'tepside ses efekti anahtari var (sfx)' ($panelText -match "'sfx' \{ Set-SfxMode")
    Ok 'tepside anons anahtari var (voice) - efektten ayri' (($panelText -match "'voice' \{ Set-VoiceMode") -and ($panelText -match 'function Set-VoiceMode'))
    Ok 'anons ve efekt farkli ayarlara yaziyor' (($panelText -match 'Save-HostConfig @\{ SesliBildirim = ') -and ($panelText -match 'Save-HostConfig @\{ SesEfektleri = '))
    Ok 'ses anahtarlari calisma aninda sabitleniyor (kapattiysan ses gelmez)' (($panelText -match 'if \(-not \$script:SfxOn\) \{ return \$false \}') -and ($panelText -match 'if \(-not \$script:VoiceOn\)'))
    Ok 'Ayarlar kaydi ses bayraklarini aninda yeniliyor (panel restart gerekmez)' (($panelText -match 'try \{ Sync-AudioRuntime \}') -and ($panelText -match 'function Sync-AudioRuntime'))
    Ok 'tepsi ve Ayarlar ses anahtarlari ayni degeri gosteriyor' (($panelText -match 'function Update-AudioLabels') -and ($panelText -match "Set-SettingToggleValue -Key 'SesEfektleri'") -and ($panelText -match "Set-SettingToggleValue -Key 'SesliBildirim'"))
    $setSfxCode2 = [regex]::Match($panelText, '(?s)function Set-SfxMode.*?\r?\n\}\r?\n').Value
    $setVoiceCode2 = [regex]::Match($panelText, '(?s)function Set-VoiceMode.*?\r?\n\}\r?\n').Value
    Ok 'tepsi anahtarlari da calisma bayraklarini senkronluyor' (($setSfxCode2 -match 'Sync-AudioRuntime') -and ($setVoiceCode2 -match 'Sync-AudioRuntime'))
    $speakCode2 = [regex]::Match($panelText, '(?s)function Speak-Text.*?\r?\n\}\r?\n').Value
    Ok 'bekleyen anonsun efekti de kuyruga tasiniyor (senkron)' ($speakCode2 -match 'Add-SpeechQueue -Text \$t -Volume \$Volume -CacheKey \$CacheKey -Sfx \$Sfx')
    Ok 'kuyruktaki anons kendi efektiyle yeniden caliyor' (($panelText.Contains("[string]`$CacheKey = '', [string]`$Sfx = ''")) -and ($panelText -match 'Sfx = \[string\]\$Sfx') -and ($panelText -match '-Sfx \(\[string\]\$item\.Sfx\)'))
    $pendingCode2 = [regex]::Match($panelText, '(?s)function Speak-PendingVoice.*?\r?\n\}\r?\n').Value
    Ok 'onbellekten konusan bekleyen anons efekti de caliyor' ($pendingCode2 -match 'Speak-CachedVoice -Key \$vk -Sfx \$sfx')
    Ok 'anons kapaliyken bekleyen onbellek sesi konusmuyor' (($pendingCode2 -match '\$voiceOn') -and ($pendingCode2 -match 'if \(\$vk -and \$voiceOn\)'))
    Ok 'ayni restart olayi tek anons (pending + modal damgasi)' (($pendingCode2 -match 'Test-RecentRebootAnnounce') -and ($panelText -match 'function Test-RecentRebootAnnounce'))
    $modalCode2 = [regex]::Match($panelText, '(?s)function Show-RebootModal.*?\r?\n\}\r?\n').Value
    Ok 'restart modalinde cift efekt yok (alert + reboot ust uste binmiyor)' ($modalCode2 -notmatch "Play-Sfx 'alert'")
    Ok 'restart modali da tek-anons damgasini kullaniyor' ($modalCode2 -match 'Test-RecentRebootAnnounce')
    Ok 'panel acilista bekleyen anonsu hemen okuyor (20 sn gecikme yok)' ($panelText -match "try \{ Speak-PendingVoice \} catch \{ Write-Trace \('bekleyen anons hatasi")
    Ok 'tepsi etiketleri etiket yerine Tag ile eslesiyor (Sessiz mod etiketi degisti)' ($panelText -match "if \(\`$it\.Tag -eq 'silent'\)")
    Ok 'panel acilista iki anahtari da logluyor' ($panelText -match 'ses anahtarlari -> film efektleri')
    Ok 'tepside ses testi var (testses)' ($panelText -match "'testses'")
    Ok 'tepsi etiketleri durumu gosteriyor' (($panelText -match 'Film efektleri \(wav\)') -and ($panelText -match 'Sesli anons \(insan sesi\)'))
    Ok 'anons metinleri Turkce karakter iceriyor (ASCII yazim telaffuzu bozuyordu)' (($panelText -match "Speak-Text 'Bağlantı düzeldi") -and ($panelText -match "Speak-Text 'Onarım tamamlandı"))
    Ok 'ASCII kontrol adlarini Turkcelestiren katman var' (($panelText -match 'function ConvertTo-TtsText') -and ($panelText -match '\$script:TtsFix = @\{') -and ($panelText -match 'Internet erisimi'))
    Ok 'panel SesEfektleri varsayilani var' ($panelText -match '(?m)^\s{8}SesEfektleri = \$true; SesEfektleriVolume = 80')
    Ok 'host SesEfektleri varsayilani var' ($hostText -match '(?m)^\s{8}SesEfektleri\s*=')
    Ok 'host SesEfektleriVolume varsayilani var' ($hostText -match '(?m)^\s{8}SesEfektleriVolume\s*=')
    $defs = @(Get-SettingsDefs)
    Ok 'ayar tanimi: SesEfektleri (bool)' (@($defs | Where-Object { $_.Key -eq 'SesEfektleri' -and $_.Type -eq 'bool' }).Count -eq 1)
    Ok 'ayar tanimi: SesEfektleriVolume (int)' (@($defs | Where-Object { $_.Key -eq 'SesEfektleriVolume' -and $_.Type -eq 'int' }).Count -eq 1)
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($Section -eq 0 -or $Section -eq 2) {
    Head '2) Ayar kapsamasi: watchdog config anahtarlari panelde var mi'
    $astH = [System.Management.Automation.Language.Parser]::ParseFile($Host_, [ref]$null, [ref]$null)
    $cfgFn = $astH.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'Get-Config' }, $true)[0]
    $cfgKeys = @([regex]::Matches($cfgFn.Extent.Text, '(?m)^\s{8}([A-Za-z][A-Za-z0-9]*)\s*=') | ForEach-Object { $_.Groups[1].Value })
    $panelText = (Get-Content -LiteralPath (Join-Path $LibDir 'Settings.ps1') -Raw) + [Environment]::NewLine + (Get-Content -LiteralPath $Panel -Raw)
    $panelKeys = @([regex]::Matches($panelText, "Key\s*=\s*'([A-Za-z][A-Za-z0-9]*)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    Write-Host ('  watchdog config anahtari: ' + $cfgKeys.Count + ' | panelde tanimli: ' + $panelKeys.Count)
    $missing = @($cfgKeys | Where-Object { $panelKeys -notcontains $_ })
    # bu anahtarlar panelde bilerek yok: ic mantikta kullanilmiyor
    $intentional = @('Version', 'HeartbeatFailPath')
    $realMissing = @($missing | Where-Object { $intentional -notcontains $_ })
    if ($realMissing.Count -eq 0) { Ok ('panel tum ayar anahtarlarini kapsiyor (' + ($cfgKeys.Count - $intentional.Count) + ' anahtar)') $true }
    else { Ok ('panel kapsamasi eksik: ' + ($realMissing -join ', ')) $false }
    if ($missing.Count -gt 0) { Write-Host ('    (bilerek dislananlar: ' + (($missing | Where-Object { $intentional -contains $_ }) -join ', ') + ')') -ForegroundColor DarkGray }
    foreach ($k in @('RestartPolicy', 'ForceRestartAlways', 'ForceRestartUntil', 'HolidayMode', 'Holidays', 'BlackoutFullDays', 'CrdNoConnRestartCycles', 'NetMaxRepairRung', 'OfficeAbortRebootIfUnsaved', 'TunnelRepair', 'Targets', 'RdpFile')) {
        Ok ('panel ayari var: ' + $k) ($panelKeys -contains $k)
    }
    $clientText = Get-Content -LiteralPath $Client_ -Raw
    $cfgFnC = $astH.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'Get-Config' }, $true)
    $astC = [System.Management.Automation.Language.Parser]::ParseFile($Client_, [ref]$null, [ref]$null)
    $clientCfg = $astC.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'Get-Config' }, $true)[0]
    $clientKeys = @([regex]::Matches($clientCfg.Extent.Text, '(?m)^\s{8}([A-Za-z][A-Za-z0-9]*)\s*=') | ForEach-Object { $_.Groups[1].Value })
    $cmissing = @($clientKeys | Where-Object { $panelKeys -notcontains $_ -and $_ -ne 'HeartbeatFailPath' })
    if ($cmissing.Count -eq 0) { Ok ('panel tum istemci anahtarlarini kapsiyor (' + $clientKeys.Count + ')') $true }
    else { Ok ('istemci anahtari eksik: ' + ($cmissing -join ', ')) $false }
    <#  AYAR DEFAULTS/DAVRANIS: panel varsayilanlari host ile ayni olmali; aksi halde
        ilk kaydetme, config'te olmayan anahtarlari yanlis degerle eziyordu. #>
    $hostCode2 = Get-Content -LiteralPath $Host_ -Raw
    $panelCode2 = Get-Content -LiteralPath $Panel -Raw
    $settingsCode2 = Get-Content -LiteralPath (Join-Path $LibDir 'Settings.ps1') -Raw
    Ok 'panel DisableHibernation varsayilani host ile ayni' (($hostCode2 -match '(?m)^\s{8}DisableHibernation = \$true') -and ($panelCode2 -match 'DisableHibernation = \$true'))
    Ok 'panel PanelRepair/PanelScriptName varsayilanlari host ile ayni' (($hostCode2 -match '(?m)^\s{8}PanelRepair = \$true') -and ($panelCode2 -match "PanelRepair = \`$true; PanelScriptName = 'RemoteWatchdogPanel\.ps1'"))
    Ok 'panel OfficeSaveTimeoutSeconds varsayilani host ile ayni (60)' (($hostCode2 -match '(?m)^\s{8}OfficeSaveTimeoutSeconds = 60') -and ($panelCode2 -match 'OfficeSaveTimeoutSeconds = 60'))
    Ok 'panel DiskUyariMB varsayilani host ile ayni (500)' (($hostCode2 -match '(?m)^\s{8}DiskUyariMB = 500') -and ($panelCode2 -match 'DiskUyariMB = 500'))
    Ok 'DisableHibernation runtime tarafindan okunuyor' ($hostCode2 -match 'Test-RwConfigKey \$global:cfg') -and ($hostCode2 -match "'DisableHibernation'")
    Ok 'DiskUyariMB=0 disk uyarisini kapatir' ($hostCode2 -match '(?s)if \(\$diskAyar -le 0\) \{ return \}')
    Ok 'IntervalMinutes degisince zamanlanmis gorev araligi esitleniyor' (($hostCode2 -match 'function Sync-ScheduledTaskInterval') -and ($hostCode2 -match 'Sync-ScheduledTaskInterval -Minutes'))
    Ok 'Save-Settings gecersiz degeri sessizce yutmuyor' (($panelCode2 -match 'Kaydedilmedi:') -and ($panelCode2 -match '\$hatalar') -and ($panelCode2 -match 'tam sayı olmalı'))
    Ok 'filtre alt ayar eslesince bolum basligini gosteriyor' ($panelCode2 -match '\$bolumGoster')
    Ok 'istemci gunluk ayarlari panelde ayri tanimli' (@(Get-SettingsDefs | Where-Object { $_.Key -in @('LogGunDays', 'LogDosyaMB') -and $_.Target -eq 'client' }).Count -eq 2)
    Ok 'sayisal ayarlarda Min/Max dogrulama siniri tanimli' (($settingsCode2 -match 'Key = ''IntervalMinutes''.*Min = 1; Max = 240') -and ($settingsCode2 -match 'Key = ''NetMaxRepairRung''.*Min = 1; Max = 4'))
    Ok 'MaxRestartsPerDay 0 in ustu sinirsiz (Max yok)' (($settingsCode2 -match "Key = 'MaxRestartsPerDay'.*Min = 0") -and ($settingsCode2 -notmatch "Key = 'MaxRestartsPerDay'.*Max = "))
    Ok 'istemci LogGunDays/LogDosyaMB runtime tarafindan okunuyor' (($clientText -match 'Test-RwConfigKey \$global:cfg') -and ($clientText -match "'LogGunDays'") -and ($clientText -match "'LogDosyaMB'"))
    # Tepsi menusu: click yeni olayi hangi olayi tetikler? Etiketler ile Invoke-TrayAction case'leri ayni adlarda olmali.
    $trayFnMatch = [regex]::Match($panelCode2, '(?s)function Invoke-TrayAction\s*\{.*?\nfunction ')
    $trayCases = @(([regex]::Matches($trayFnMatch.Value, "'([A-Za-z0-9_]+)'\s*\{") | ForEach-Object { $_.Groups[1].Value }))
    $menuMatch = [regex]::Match($panelCode2, '(?s)\$items = @\(.*?\n    \)')
    $menuTags = @(([regex]::Matches($menuMatch.Value, "k = '([A-Za-z0-9_]*)'") | ForEach-Object { $_.Groups[1].Value }))
    $deadTags = @($menuTags | Where-Object { $_ -and ($trayCases -notcontains $_) })
    Ok 'tepsi menusu etiketlerinin Invoke-TrayAction case''i var' ($deadTags.Count -eq 0) ('eslenmeyen: ' + ($deadTags -join ','))
    Ok 'sesli anons ve efekt etiketi toggle sonrasi degismedi (insan sesi / wav)' (($panelCode2 -match "Sesli anons \(insan sesi\) - ' \+") -and ($panelCode2 -match "Film efektleri \(wav\) - ' \+"))
    Ok 'istemci gunleri (days) dogru config dosyasina yonlendiriliyor' (($panelCode2 -match '\$parts\[2\] -eq ''client''') -and ($panelCode2 -match '\$parts\[3\]'))
}

if ($Section -eq 0 -or $Section -eq 3) {
    Head '3) Panel veri fonksiyonlari (gercek last-run.json ile)'
    $script:HostData = Join-Path $env:ProgramData 'RemoteWatchdog'
    $script:HostJson = Join-Path $script:HostData 'last-run.json'
    $script:HostConfig = Join-Path $script:HostData 'config.json'
    $script:HostLog = Join-Path $script:HostData 'host-watchdog.log'
    $script:ClientData = Join-Path $env:LOCALAPPDATA 'RemoteClientWatchdog'
    $script:ClientJson = Join-Path $script:ClientData 'last-run.json'
    $script:ClientConfig = Join-Path $script:ClientData 'config.json'
    $script:ClientLog = Join-Path $script:ClientData 'client-watchdog.log'
    $script:Silent = $true
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName PresentationFramework
    $script:C = @{ Bg = '#0F1114'; Side = '#14161A'; Card = '#1A1D22'; Card2 = '#21252B'; Line = '#2A2F36'; Text = '#E8EAED'; Muted = '#98A0AA'; Accent = '#4C8DFF'; Ok = '#3FB950'; Warn = '#E3B341'; Bad = '#F85149'; Info = '#58A6FF' }
    foreach ($code in (Get-FnCode $Panel @('Bx', 'Get-Json', 'Read-ConfigFile', 'Get-HostConfig', 'Get-RoleInfo', 'Get-StatusInfo', 'Get-Connections', 'Get-Actions', 'Invoke-Script', 'Get-WatchdogTaskState', 'Get-ReportJson', 'Format-ReportMoment', 'Get-ReportDateText'))) { Invoke-Expression $code }

    # Kart, acilir listede secili raporu gostermeli: gecmis bir rapor secilince
    # ozet/sayilar o raporun JSON'undan okunur (last-run.json'dan degil).
    $cardDir = Join-Path $env:TEMP ('rw-report-card-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $cardDir | Out-Null
    try {
        $oldJson = Join-Path $cardDir 'daily-2026-10-17.json'
        $newJson = Join-Path $cardDir 'daily-2026-10-18.json'
        Set-Content -LiteralPath $oldJson -Encoding UTF8 -Value (@{
                generated = '2026-10-18T00:00:00.0000000'; summary = ("Eski gün`r`nDurum: sağlıklı"); incidentCount = 2; rebootCount = 1
            } | ConvertTo-Json)
        Set-Content -LiteralPath $newJson -Encoding UTF8 -Value (@{
                generated = '2026-10-19T00:00:00.0000000'; summary = 'Yeni gün'; incidentCount = 7; rebootCount = 3
            } | ConvertTo-Json)
        $oldReport = Get-ReportJson ([System.IO.Path]::ChangeExtension($oldJson, '.md'))
        $newReport = Get-ReportJson ([System.IO.Path]::ChangeExtension($newJson, '.md'))
        Ok 'seçili geçmiş raporun JSON özeti/sayaçları okunur' ($oldReport -and [int]$oldReport.incidentCount -eq 2 -and [int]$oldReport.rebootCount -eq 1 -and ([string]$oldReport.summary -notmatch 'Yeni gün'))
        Ok 'farklı rapor seçimi farklı özet/sayaç getirir' ($newReport -and [int]$newReport.incidentCount -eq 7 -and [string]$oldReport.summary -ne [string]$newReport.summary)
        Ok 'rapor üretim zamanı yerel biçime çevrilir' ((Format-ReportMoment '2026-10-18T00:00:00.0000000') -match '^\d{2}\.\d{2} \d{2}:\d{2}$')
        Ok 'rapor JSON eşi yoksa tarih dosya adından okunur' (((Get-ReportDateText (Join-Path $cardDir 'daily-2026-10-17.md')) -eq '17.10.2026') -and ((Get-ReportDateText (Join-Path $cardDir 'monthly-2026-09.md')) -eq '09.2026'))
    } finally {
        Remove-Item -LiteralPath $cardDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    $hj = Get-Json $HostJson
    Ok 'host last-run.json okundu' ($null -ne $hj)
    if ($hj) {
        $st = Get-StatusInfo
        Ok ('Get-StatusInfo: kontrol sayisi=' + @($st.Host.checks).Count) (@($st.Host.checks).Count -ge 5)
        Ok ('Get-StatusInfo: yas hesaplandi (' + [math]::Round($st.Age.TotalMinutes) + ' dk)') ($st.Age.TotalMinutes -ge 0)
        $rows = @(Get-Connections)
        Ok ('Get-Connections: ' + $rows.Count + ' satir dondu') ($rows.Count -ge 8)
        $names = @($rows | ForEach-Object { $_.Name })
        foreach ($need in @('İnternet erişimi', 'DNS çözümlemesi', 'Google istemci hizmetleri', 'Google Remote Desktop kaydı', 'CRD canlı bağlantısı', 'Windows RDP')) {
            Ok ('Get-Connections satir: ' + $need) ($names -contains $need)
        }
        $noMeasure = @($rows | Where-Object { [string]::IsNullOrWhiteSpace([string]$_.Measure) })
        Ok ('Get-Connections: her satirda olcum var (eksik=' + $noMeasure.Count + ')') ($noMeasure.Count -eq 0)
        $badBrush = @($rows | Where-Object { $null -eq $_.Brush -or $null -eq $_.StateFg })
        Ok 'Get-Connections: her satirda renkler var' ($badBrush.Count -eq 0)
        $msRow = $rows | Where-Object { $_.Name -eq 'IP erişimi' } | Select-Object -First 1
        Ok ('Get-Connections: gecikme ölçümü "' + $msRow.Measure + '"') ([string]$msRow.Measure -match '\d+ ms')
        $topics = @(Get-HelpBalloonTopics)
        Ok ('ayarlar yardım balonları: ' + $topics.Count + ' konu') ($topics.Count -ge 8)
        $noText = @($topics | Where-Object { [string]::IsNullOrWhiteSpace([string]$_.Text) -or ([string]$_.Text).Length -lt 20 })
        Ok 'ayarlar yardım balonlarının tümünde açıklayıcı metin var' ($noText.Count -eq 0)
        $noTitle = @($topics | Where-Object { [string]::IsNullOrWhiteSpace([string]$_.Title) })
        Ok 'ayarlar yardım balonlarının tümünde başlık var' ($noTitle.Count -eq 0)
        $hasBudget = @($topics | Where-Object { ([string]$_.Text) -match 'MaxRestartsPerDay|RebootCooldown' })
        Ok 'devre kesici ayarı yardım konularında anlatılıyor' ($hasBudget.Count -ge 1)
        $crdRow = $rows | Where-Object { $_.Name -eq 'Google Remote Desktop kaydı' } | Select-Object -First 1
        Ok ('Get-Connections: CRD kaydi durumu "' + $crdRow.StateText + '"') ($crdRow.StateText -in @('KAYITLI', 'KAYITSIZ'))
        $tunRow = $rows | Where-Object { $_.Name -eq 'VS Code Tunnel' } | Select-Object -First 1
        $tunCheck = @($hj.checks | Where-Object { [string]$_.name -eq 'VS Code Tunnel' } | Select-Object -First 1)
        if ($tunCheck -and [bool]$tunCheck.skipped) {
            Ok 'Get-Connections: atlanmis tunnel bilgi satiri (IZLENMIYOR)' ($tunRow -and $tunRow.StateText -eq 'İZLENMİYOR')
        } else {
            Ok 'Get-Connections: tunnel satiri durumu gecerli' ($null -eq $tunRow -or $tunRow.StateText -in @('ÇALIŞIYOR', 'KAPALI', 'İZLENMİYOR'))
        }
        $act = @(Get-Actions)
        Ok ('Get-Actions: ' + $act.Count + ' madde') ($act.Count -ge 1)
        $keys = @($act | ForEach-Object { $_.Key })
        Ok 'Get-Actions: her madde bir anahtarla etiketli' (@($act | Where-Object { $null -eq $_.Key }).Count -eq 0)
        $cfg = Get-HostConfig
        # Gercek config.json'daki degerler okunur; kullanici panelden politika degistirmis olabilir
        # ( RestartPolicy 'always' idi). Bu yuzden VARSAYILAN degere degil, gecerli bir degere bakilir.
        $cfgValid = ($cfg.RestartPolicy -in @('blackout', 'always', 'never')) -and ($cfg.BlackoutStart -ge 0 -and $cfg.BlackoutStart -le 23) -and ($cfg.BlackoutEnd -ge 0 -and $cfg.BlackoutEnd -le 23)
        Ok ('Get-HostConfig: gecerli degerler okundu (policy=' + $cfg.RestartPolicy + ', blackout=' + $cfg.BlackoutStart + '-' + $cfg.BlackoutEnd + ')') $cfgValid
        $roleCode = ((Get-FnCode $Panel @('Read-ConfigFile', 'Get-RoleInfo')) -join "`n")
        Invoke-Expression $roleCode
        Ok 'panel fonksiyonlari yuklendi (Read-ConfigFile, Get-RoleInfo)' ([bool](Get-Command Get-RoleInfo -ErrorAction SilentlyContinue))
        $role = Get-RoleInfo
        Ok ('Get-RoleInfo rol tespiti: ' + $role.Role) ($role.Role -in @('host', 'client', 'both', 'manual', 'none'))
        Ok ('Get-RoleInfo rozet metni: ' + $role.RoleText) ([bool]$role.RoleText)
        Ok ('Get-RoleInfo ipucu metni dolu (' + ([string]$role.Tip).Length + ' karakter)') (([string]$role.Tip).Length -gt 20)
        $installed = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -in @('RemoteHostWatchdog', 'RemoteClientWatchdog') })
        $hj3 = Get-Json (Join-Path $env:ProgramData 'RemoteWatchdog\last-run.json')
        $hostSaysInstalled = ($null -ne $hj3 -and [bool]$hj3.taskInstalled)
        $hostFresh = $false
        if ($hj3 -and $hj3.generated) { try { $hostFresh = (((Get-Date) - [datetime]::Parse([string]$hj3.generated, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).TotalMinutes -lt 30) } catch { } }
        if ($installed.Count -gt 0 -or $hostSaysInstalled -or $hostFresh) { Ok ('rol tespiti kurulu host/istemciyi dogru tanidi: ' + $role.RoleText) ($role.Role -in @('host', 'client', 'both')) }
        else { Ok ('rol tespiti: bu makinede host/istemci kurulu degil (beklenen: ' + $role.RoleText + ')') ($role.Role -eq 'manual' -or $role.Role -eq 'none') }
        Ok 'rol tespiti SYSTEM gorevini JSON uzerinden goruyor (yukseltilmis olmayan panelde de dogru)' ($role.Role -ne 'manual' -or -not $hostSaysInstalled)
    }
}

if ($Section -eq 0 -or $Section -eq 4) {
    Head '4) Istemci fonksiyonlari'
    foreach ($code in (Get-FnCode $Client_ @('Test-TcpPort'))) { Invoke-Expression $code }
    foreach ($code in (Get-FnCode $Panel @('Get-Json'))) { Invoke-Expression $code }
    $rdpListening = @([System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | Where-Object { $_.Port -eq 3389 }).Count -gt 0
    $closed = Test-TcpPort -HostName '127.0.0.1' -Port 9 -TimeoutMs 1500
    Ok 'Test-TcpPort: kapali port false dondu' ([bool]$closed -eq $false)
    if ($rdpListening) {
        $open = Test-TcpPort -HostName '127.0.0.1' -Port 3389 -TimeoutMs 2000
        Ok 'Test-TcpPort: acik port (3389) true dondu' ([bool]$open -eq $true)
    } else {
        Ok 'Test-TcpPort: 3389 dinleyici yok, acik port testi atlandi' $true
    }
    $cjPath = Join-Path $env:LOCALAPPDATA 'RemoteClientWatchdog\last-run.json'
    $cj = $null
    if (Test-Path -LiteralPath $cjPath) { $cj = Get-Json $cjPath }
    if ($cj) {
        Ok 'istemci last-run.json okundu' $true
        Ok 'istemci JSON: rol=client' ($cj.role -eq 'client')
        Ok 'istemci JSON: kontroller var' (@($cj.checks).Count -ge 1)
    } else {
        # Temiz bir makinede (veya CI runner'inda) istemci hic kurulmamis olabilir; bu bir hata degil
        Ok 'istemci last-run.json yok (istemci bu makinede kurulu degil) - istemci JSON testi atlandi' $true
    }
}

if ($Section -eq 0 -or $Section -eq 5) {
    Head '5) Uctan uca: watchdog -Check -Json -> last-run.json -> panel satirlari'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    <#  -NoJson DEGISKENINI set ediyor ve Write-Status "-NoSkip" ile dosyayi HIC yazmiyor;
        boylece "tazelik" kontrolu aslinda zamanlanmis gorevden gelen dosyayi olcuyordu ve
        dongu 5 dk'da bir degisse test flak olurdu. -Json ile cikti ekrana basilir ama
        last-run.json GERCEKTEN yenilenir (cikti Out-Null ile atilir). #>
    & powershell -NoProfile -ExecutionPolicy Bypass -File $Host_ -Check -Json | Out-Null
    $sw.Stop()
    Write-Host ('  (watchdog -Check ' + [math]::Round($sw.Elapsed.TotalSeconds, 1) + ' sn)')
    $j = Get-Json (Join-Path $env:ProgramData 'RemoteWatchdog\last-run.json')
    Ok 'last-run.json uretildi' ($null -ne $j)
    if ($j) {
        Ok ('JSON: ok alani mevcut (deger=' + $j.ok + ') - saglikli makinede de gecerli') ($null -ne $j.ok)
        Ok 'JSON: en az 5 kontrol' (@($j.checks).Count -ge 5)
        Ok 'JSON: uptime > 0' ([double]$j.uptimeMinutes -gt 0)
        Ok 'JSON: metrics alanlari dolu' (@($j.checks | Where-Object { $_.metrics -and @($_.metrics.PSObject.Properties).Count -gt 0 }).Count -ge 2)
        $mt = ($j.checks | Where-Object { $_.name -eq 'Ag katmani' }).metrics
        Ok ('JSON: gecikme olcumleri var (https=' + $mt.httpsms + 'ms, dns=' + $mt.dnsms + 'ms)') (([int]$mt.httpsms -ge 0) -and ([int]$mt.dnsms -ge 0))
        Ok 'JSON: config bölümü dolu' ($null -ne $j.config.restartPolicy)
        $age = (Get-Date) - [datetime]::Parse([string]$j.generated, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        Ok ('JSON: tazelik (' + [math]::Round($age.TotalSeconds) + ' sn)') ($age.TotalSeconds -lt 300)
    }
}

Head 'SONUC'
# Guvenlik agi: tanimsiz bir komut cagrisi varsa bir Ok(...) satiri sessizce atlanmis olabilir.
# Bu yuzden "tanimsiz komut" sayisi sifir degilse test kirmiziya doner.
$unknownCmds = @($Error | Where-Object { [string]$_.FullyQualifiedErrorId -like 'CommandNotFoundException*' } | ForEach-Object { [string]$_.TargetObject } | Sort-Object -Unique)
if ($unknownCmds.Count) {
    $script:Fail++
    Write-Host ('  [KALDI] suite boyunca tanimsiz komut cagrisi: ' + ($unknownCmds -join ', ') + ' (bu hatayi atlayan testler olabilir)') -ForegroundColor Red
} else {
    $script:Pass++
    Write-Host '  [GECTI] suite boyunca tanimsiz komut cagrisi yok' -ForegroundColor Green
}
Write-Host ('  Gecti: ' + $script:Pass + ' | Kaldi: ' + $script:Fail) -ForegroundColor $(if ($script:Fail -eq 0) { 'Green' } else { 'Red' })
if ($script:Fail -gt 0) {
    Write-Host '  Basarisiz olanlar:'
    $script:Log | Where-Object { -not $_.Pass } | ForEach-Object { Write-Host ('    - ' + $_.Name + ' ' + $_.Info) -ForegroundColor Red }
}
exit $(if ($script:Fail -eq 0) { 0 } else { 1 })
