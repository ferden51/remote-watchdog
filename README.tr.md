# RemoteWatchdog

[![testler](https://github.com/ferden51/remote-watchdog/actions/workflows/tests.yml/badge.svg)](https://github.com/ferden51/remote-watchdog/actions/workflows/tests.yml)
![sürüm](https://img.shields.io/badge/s%C3%BCr%C3%BCm-1.3.26-blue)
![lisans](https://img.shields.io/badge/lisans-MIT-green)
![PowerShell 5.1](https://img.shields.io/badge/PowerShell-5.1-5391FE?logo=powershell&logoColor=white)
![Windows 10/11](https://img.shields.io/badge/Windows-10%20%7C%2011-0078D6?logo=windows&logoColor=white)

**Uzaktaki bir Windows PC'yi sunucu gibi çalıştırın.** İki parçalı bir PowerShell watchdog: neyin
bozulduğunu tespit eder, sorunu aşamalı olarak onarır (yeniden başlatma yalnızca tek çare olduğunda
yapılır) ve başınıza geleni anlatır — makine tamamen çevrimdışıyken bile.

![RemoteWatchdog tepsi paneli](docs/assets/panel.png)

> English: [README.md](README.md) · Katkı: [CONTRIBUTING.md](CONTRIBUTING.md) · Güvenlik: [SECURITY.md](SECURITY.md) · Lisans: [MIT](LICENSE)

## Neden var?

Uzak bağlantı sorunlarının çoğu "PC çöktü" değil, "makine açık ama ona ulaşamıyorum"dur: DNS
çözümlemesi durmuş, DHCP yenilenmemiş, ağ bağdaştırıcısı kilitlenmiş, Chrome Remote Desktop
kaydını yitirmiş ya da otomatik güncelleme makineyi yanlış saatte yeniden başlatmıştır. O anda sıradan
bir kesinti izleyicisi yalnızca "kapalı" der; siz yine de makinenin başına gitmek zorunda kalırsınız.

RemoteWatchdog bu döngüyü iki katmanla kapatır:

1. **Sahada (host):** uzak PC'de `SYSTEM` olarak çalışır; servisleri, saati, ağı ve gücü denetler,
   kök nedeni bulur, onarım basamaklarını sırayla dener ve her turda dışarıya sinyal gönderir.
2. **Uzaktan (client):** kendi PC'nizde çalışır, uzak makineyi TCP üzerinden izler, kopmada sizi uyarır
   ve bağlantı geri geldiğinde RDP'yi ya da tarayıcıyı otomatik açabilir.

Her şey stok Windows ve Windows PowerShell 5.1 ile çalışır — modül yok, ajan yok, derleme adımı yok.

## Diğer araçlarla karşılaştırma

| Araç | Ne yapar | Uzak bir PC için eksik kalan yönü |
| --- | --- | --- |
| Zamanlanmış Görevler | Bir komutu zamanla çalıştırır | Teşhis, aşamalı onarım ve dışarıdan uyarı yok |
| [Servy](https://github.com/aelassas/servy) / NSSM | Uygulamayı Windows servisi olarak çalıştırır | Erişilebilirlik denetimi ve ağ onarımı yok |
| [Uptime Kuma](https://github.com/louislam/uptime-kuma) / healthchecks.io | Makinenin kapalı olduğunu söyler | Söyler; onarmaz, yeniden bağlamaz |
| **RemoteWatchdog** | Yerel teşhis, aşamalı ağ onarımı, yeniden başlatma politikası, Telegram + healthchecks, istemci otomatik açma | Arayüz metinleri Türkçe (bkz. [Yol haritası](#yol-haritası)) |

## Neler yapar

| Modül | Nerede çalışır | İşi |
| --- | --- | --- |
| `host/RemoteHostWatchdog.ps1` | Uzak PC (SYSTEM olarak) | CRD/RDP/saat/ağ/güç denetimi, ağ onarımı, servis yapılandırması, heartbeat ve Telegram uyarıları, gerekçeli yeniden başlatma |
| `host/Protect-OpenDocuments.ps1` | Uzak PC (kullanıcı oturumu) | Açık Word/Excel belgelerini otomatik kaydeder, AutoRecover süresini kısaltır, yeniden başlatma öncesi kaydedip kapatır |
| `host/Collect-Diagnostics.ps1` | Uzak PC | 14 günlük olay günlüğü + ağ/DHCP/güç analizi ve puanlanmış şüpheli listesi (salt okunur) |
| `host/Enable-ConsoleAutoLogon.ps1` | Uzak PC (yönetici) | İsteğe bağlı otomatik konsol oturumu (parolayı düz metin saklar — uyarıya bakın) |
| `client/RemoteClientWatchdog.ps1` | Kendi PC'niz | TCP erişim testi, kopma uyarısı, otomatik RDP/tarayıcı açma |
| `ui/RemoteWatchdogPanel.ps1` | Her iki makine (kullanıcı oturumu) | Tepsi paneli: durum, bekleyen işler, tüm ayarlar, zorla kapatma, günlükler, teşhis |

Ayrıca `lib/` (ortak yardımcılar, veri sözleşmesi, ayar tanımları), `install/` (yönetici kurulum
betikleri) ve `tests/` (regresyon paketleri) vardır.

## Gereksinimler

- Windows 10 veya 11, Windows PowerShell 5.1 (işletim sistemiyle gelir).
- Host kurulumu için uzak PC'de yönetici yetkisi. Client yönetici istemez.
- PowerShell modülü, Python, Node veya derleme adımı yok. (İsteğe bağlı ekler: doğal Türkçe ses için
  `edge-tts`; hazır ses paketi `ui/sounds/` içinde kutudan çıkar.)

## Hızlı başlangıç

```powershell
# 1. Kodu al (git clone ya da release ZIP'i indir)
git clone https://github.com/ferden51/remote-watchdog.git
cd remote-watchdog

# 2. Hiçbir şeyi çalıştırmadan önce tüm betikleri SHA256 manifestosuyla doğrula
.\tools\Verify-Hashes.ps1

# 3. Uzak PC'ye kur (kendini Yönetici olarak yeniden başlatır)
powershell -ExecutionPolicy Bypass -File .\install\Install-Host.ps1 -TelegramToken '123:ABC' -TelegramChatId '456'
```

> **Neden `irm ... | iex` tek satırı yok?** Uzaktaki bir betiği doğrudan yorumlayıcıya boruyla
> göndermek doğrulama şansı bırakmaz. RemoteWatchdog bunu bilinçli olarak asla istemez: dosyaları
> incelersiniz, `hashes.sha256.json` ile karşılaştırırsınız, sonra çalıştırırsınız.

### Uzak PC (host, Yönetici gerekir)

```powershell
.\tools\Verify-Hashes.ps1
powershell -ExecutionPolicy Bypass -File .\install\Install-Host.ps1 -TelegramToken '123:ABC' -TelegramChatId '456'
```

Önce salt okunur bir teşhis raporu üretir, watchdog ve belge koruyucu görevlerini kurar, tepsi
panelini oturum açılışına kaydeder ve son olarak Google Chrome Remote Desktop'ı
`https://remotedesktop.google.com/headless` adresinden yeniden kaydetmenizi söyler (betiğin
yapamayacağı tek adım). Gerekirse kendini yönetici olarak yeniden başlatır. Kullanışlı anahtarlar:
`-DryRun`, `-KeepSleep` (dizüstü profili), `-SkipTray`.

### Kendi PC'niz (client, yönetici gerekmez)

```powershell
powershell -ExecutionPolicy Bypass -File .\install\Install-Client.ps1 -Target '100.64.1.5:3389' -RdpFile 'C:\rdp\office.rdp' -TelegramToken '123:ABC' -TelegramChatId '456'
```

`Target`, *o makineden* erişilebilen bir adres olmalıdır (örneğin Tailscale IP'si; port yönlendirmesi
olmayan genel bir IP erişilebilir değildir). `Target` verilmezse yalnızca Google/CRD sinyal yolu test
edilir.

### Panel

```powershell
.\ui\RemoteWatchdogPanel.ps1                 # tepsiye başlar (simgeye çift tık = panel)
.\ui\RemoteWatchdogPanel.ps1 -Install        # oturum açılışında otomatik başlat
.\ui\RemoteWatchdogPanel.ps1 -SelfTest       # arayüzü kurar, PNG üretir, çıkar (test için)
```

Tepsi simgesi renk kodludur: yeşil (sağlıklı), kırmızı (sorun), gri (veri yok). Dört sekme:
**Durum**, **Bekleyen işler**, **Ayarlar**, **Günlük**. Başlıkta bir sonraki otomatik kontrolün canlı
geri sayımı (`Otomatik: 03:24 (204 sn)`) ve **"Ağı / interneti onar"** düğmesi görünür.

## Panelden ağ onarma

Düğme önce ağ sağlığını test eder (IP, DNS, HTTPS, Google sinyali). Her şey normalse hiçbir basamak
uygulanmaz. Değilse basamakları sırayla dener:

1. DNS önbelleğini temizle + Dnscache servisini yeniden başlat
2. DHCP kiralamasını yenile
3. Wi-Fi'ı yeniden bağla / ağ bağdaştırıcısını sıfırla
4. Dhcp + NlaSvc ve bağdaştırıcı sürücüsünü yeniden başlat
5. winsock + IPv4 sıfırla (etkisi için yeniden başlatma gerekir)

Ayrı bir **"Ağı / interneti onar" penceresi** açılır ve onarım sürerken günlük satırlarını **canlı**
gösterir:

```
[WARN] elle ag onarimi basladi: panel istedi (username) (saatlim: False)
[INFO] kademe 1/4 basliyor: DNS onbellegi temizleme + Dnscache servisi yeniden baslatma
[INFO] kademe 1 uygulandi: DNS onbellegi temizlendi; Dnscache servisi yeniden baslatildi
[INFO] ag onarimi bitti: basarili=True, kademe=1, sure=9 sn
```

Onarım SYSTEM olarak çalışır; bu yüzden paneldeki normal bir kullanıcı **UAC penceresi görmeden**
onarım isteyebilir: panel `C:\ProgramData\RemoteWatchdog\repair-request.json` dosyasını yazar, iki
görevden biri isteği alır.

| Görev | Tetikleyici | Rol |
| --- | --- | --- |
| `RemoteHostRepair` | yalnızca istek üzerine (tetikleyici yok) | Hemen başlar; panel yönetici olarak çalışıyorsa kullanılır |
| `RemoteHostRepairWatch` | 60 saniyede bir | İstek varsa uygular, yoksa ~1 sn içinde çıkar. Normal kullanıcı SYSTEM görevini adıyla başlatamadığı için ana yoldur |

İkisi de `RemoteHostWatchdog.ps1 -Install` ile kurulur (`-Uninstall` ile kaldırılır). Ana kontrol görevi
`MultipleInstances=IgnoreNew` kullanır; yani bir tur sürerken başlatılamaz — onarımın kendi görevleri
olmasının nedeni tam olarak budur. 60 sn'lik izleyici varsa `last-run.json` içinde `repairWatch: 1`
görünür.

## Yeniden başlatma politikası

| Zaman | Davranış |
| --- | --- |
| Blackout dışı (gündüz) | **Yeniden başlatma yok.** Yalnızca ekran ve Telegram bildirimi; karar sizde kalır. |
| Blackout penceresi (varsayılan 18:00 → 08:00) | Word/Excel/PPT zorla kapatılır ve makine yeniden başlar (kaydedilmemiş iş kaybolabilir; günlüğe yazılır ve Telegram'a bildirilir). |
| Cumartesi/Pazar (`BlackoutFullDays`) | Zorla kapat + yeniden başlat. |
| `RestartPolicy: always` / `never` | Blackout penceresini yok say / hiç yeniden başlatma. |
| `ForceRestartAlways: true` | Her saatte zorla kapat + yeniden başlat. |

Devre kesici: `MaxRestartsPerDay` (3) ve `RebootCooldownMinutes` (60). `host.json` yoksa makine
**yeniden başlatılmaz** (yeniden başlatma yardım etmez) ve açılıştan sonra `MinUptimeMinutes`
dolmadan da başlatılmaz. Açık belgeler yeniden başlatmayı tamamen veto edebilir
(`OfficeAbortRebootIfUnsaved`).

## Ağ kesintisinde belge koruması

`host/Protect-OpenDocuments.ps1` 2 dakikada bir `RemoteHostOfficeSaver` olarak çalışır:

- Word `Options.SaveInterval` ve Excel `AutoRecoverInterval` 3 dakikaya kısaltılır.
- Dosya yolu olan **kaydedilmemiş her Word/Excel belgesi** diske kaydedilir. Yeni/isimsiz (*Farklı
  Kaydet* gerektirir), salt okunur ve paylaşımlı belgeler kaydedilmek yerine raporlanır; böylece bot
  makineyi bir pencereyle kilitleyemez.
- Durum `C:\Windows\Temp\RemoteWatchdog-docs.json` dosyasına yazılır; watchdog yeniden başlatmadan
  **önce** bu dosyayı okur ve kaydedilmemiş iş varsa yeniden başlatmayı atlar.

Elle denetim: `.\Protect-OpenDocuments.ps1 -Status`.

## Makinenin yaşadığını gösteren sinyaller

- **Telegram** - durum değişiminde bir mesaj, sorun sürdükçe `AlertRepeatHours` aralığıyla yinelenir.
  Token `config.json` içinde DPAPI ile şifreli (LocalMachine kapsamı) durur; kurulum betiği klasörün
  ACL'sini kısıtlar.
- **healthchecks.io** - `-HeartbeatUrl https://hc-ping.com/<uuid>` verin; ping kesilince e-posta/arama
  alırsınız. Hata durumunda `<uuid>/fail` adresine gidilir. `Period: 5m`, `Grace: 10m` kullanın
  (ölü adam anahtarı).
- **GitHub Actions** - `.github/workflows/machine-health.yml` 30 dakikada bir dışarıdan ping atar ve
  makine yanıt vermezse Telegram'dan uyarır. "Makine kapalı / internet yok" durumunu yakalayan tek
  katman budur; yerel bir watchdog bunu göremez. Depo gizli anahtarları olarak `HEALTHCHECK_URL`,
  `TELEGRAM_TOKEN`, `TELEGRAM_CHAT_ID` tanımlayın.

## Sesli uyarılar (ses + film efektleri)

Her önemli olay **iki katmanda** duyurulur: önce hazır efekt, sonra kısa bir Türkçe cümle (ses).
Ses motoru şu sırayla denenir:

1. **edge-tts → doğal KADIN Türkçe ses (`tr-TR-EmelNeural`)** — Microsoft'un resmî nöral sesi,
   ücretsiz, en doğal telaffuz. Kurulum: `python -m pip install --user edge-tts`.
   *İnternet gerektirir.* Panel bunu `tools\edge_tts_win.py` sarmalayıcısıyla çağırır (edge-tts 7.x
   Windows'ta aiodns için `WindowsSelectorEventLoopPolicy` ister; sarmalayıcı olmadan süreç ses
   üretmeden ölür).
2. **Piper TTS (yerel yedek)** — doğal ama **erkek** ses; çevrimdışı çalışır.
   Kurulum: `.\tools\Install-Voice.ps1` → `%LOCALAPPDATA%\RemoteWatchdog\voice`
3. **Windows Türkçe SAPI sesi** — Türkçe metin okuma paketi (Tolga/Emel) kuruluysa kullanılır.
4. Hiçbiri yoksa panel **sessiz** kalır — Türkçe metni asla İngilizce sesle okumaz.

Ayarlar → Bildirim → `SesliBildirim` (aç/kapa) ve `SesliBildirimEdge` (bulut sesi aç/kapa; kapalıysa
doğrudan yerel Piper'a gider); tepsideki *Sessiz mod* sesi kapatır. Panel başlangıçta seçtiği motoru
günlüğe yazar. Denetim: `.\tools\Install-Voice.ps1 -Status`.

Efektler `ui/sounds/*.wav` olarak hazır gelir ve bilim kurgu konsolu gibi tasarlanmıştır: **net**
(2 ms altı atak), **keskin** (4 ms parlak geçici), **parlak** (inharmonik metalik kısımlar + kısa
shimmer reverb) ve **gerçekçi** (alt katman, yumuşak limiter, kırpma yok). Panel bunları ilk
kullanımda önceden yükler; olay ile ses arasında gecikme olmaz. Dosya veya ses aygıtı yoksa Windows
sistem seslerine düşer.

| Efekt | Ne zaman | Karakter |
| --- | --- | --- |
| `alert` | bağlantı koptu / kritik alarm | 3 darbeli klakson, metalik kenar, alt vuruş |
| `warn` | uyarı: kısmi/başarısız onarım, elle kontrolde sorun | iki notalı gergin çan |
| `ok` | onay: onarım bitti, kontrol temiz | tek parlak cam pingi |
| `recover` | bağlantı geri geldi | yükselen shimmer + çift parlak çan |
| `repair` | onarım sürüyor | sonar taraması (yinelenen yükselen ping) |
| `reboot` | yeniden başlatma istendi/algılandı | düşen süpürme + alt, keskin üst bip |
| `online` | sistem çevrimiçi (kurulum/açılış) | iki notalı cam çan + uzun kuyruk |
| `scan` | elle kontrol başladı | iki mikro bip |

Ayarlar → Bildirim'de **iki bağımsız anahtar** vardır: `SesEfektleri` (hazır **wav** efektleri) ve
`SesliBildirim` (insan sesi, Türkçe anons). İkisi de tepsi menüsünde tek tık uzaklıktadır — *Sesli
anons (insan sesi)* ve *Film efektleri (wav)* (etiketler güncel durumu gösterir) — *Ses testi* ikisini
birlikte dener. Tepsi *Sessiz mod* ikisini de susturur. Efekt sesi: `SesEfektleriVolume` (0-100,
0 = efekt kapalı). Paketi yeniden üretmek/doğrulamak için: `.\tools\New-SoundPack.ps1` (`-List`,
`-Verify`); ses tasarımı `tools/SfxSynth.cs` içindedir.

> **Telaffuz notu:** anons metinleri **Türkçe karakterlerle** yazılır (`Bağlantı düzeldi.`,
> `Ağ onarılıyor.`). ASCII yazımlar (`Baglanti duzeldi`) İngilizce harf sesleriyle okunur ve Türkçe
> telaffuzu bozar. Kontrol adları `last-run.json` içinden ASCII gelir; bu yüzden `ConvertTo-TtsText`
> bunları küçük bir sözlükle eşler (`Internet erisimi` → `İnternet erişimi`); genel bir ASCII→Türkçe
> dönüşümü bilinçli olarak **yapılmaz** (`ınternet` üretirdi). Kısa cümlelere prozodi için sona nokta
> eklenir.

## İnsanın yapması gerekenler (hiçbir betik yapamaz)

- **BIOS**: *Restore on AC Power Loss = Power On* ve *Wake on LAN = Enabled*. Elektrik kesintisinden
  sonra makine kendiliğinden açılmıyorsa yazılımın önemi yoktur.
- **Google CRD'yi yeniden kaydet**: `host.json` giderse cihaz listeden kaybolur.
  `https://remotedesktop.google.com/headless` → *Set up remote access* → PIN alın, ardından kendi
  tarafınızda *Machines → +* altına makineyi ekleyin.
- **İnternet üzerinden RDP** port yönlendirme veya VPN ister (Tailscale kolay seçenek); yalnızca
  Windows güvenlik duvarı kuralını açmak hiçbir şeyi dışarıya açmaz.
- **Windows Update**: *etkin saatler* / *bakım penceresi* ayarlayın ki iş ortasında yeniden başlamasın.
- **Otomatik oturum açma** (isteğe bağlı): `host/Enable-ConsoleAutoLogon.ps1` yeniden başlatmadan sonra
  otomatik giriş yapar ve parolayı düz metin saklar. Yalnızca güvenli saydığınız ağlarda kullanın.

## Raporlar

Host, `C:\ProgramData\RemoteWatchdog\diag` klasörüne iki insan dili rapor ailesi yazar:

| Rapor | Dosyalar | İçerik |
| --- | --- | --- |
| Günlük | `daily-YYYY-MM-DD.md` + `.json` | Son 24–40 saat: kesintiler, gerçek yeniden başlatmalar (otomatik / elle), canlı ağ envanteri, insan dili teşhis |
| Aylık | `monthly-YYYY-MM.md` + `.json` | Ay istatistikleri: kaç arıza, kaç yeniden başlatma, **bunların kaçı elle aç/kapa**, elle onarım sayısı, toplam/ortalama/en uzun kesinti, gün bazlı dağılım, arıza sınıfı dağılımı, en sorunlu günler |

İkisi de yerel saatle 08:00 sonrasında günlük olarak yenilenir. Ay değiştiğinde önceki ay **kapanır**:
dönemi o ayın sonuna sabitlenir ve sayıları dondurulur. Her iki rapor da tepsi panelinden açılabilir
(*Genel durum* → *Günlük özet* / *Aylık istatistik* → **Raporu aç**).

> Aylık sayaçlar, günlük raporla **aynı** günlük ayrıştırıcısı tarafından üretilir; böylece ikisi asla
> çelişemez. Günlük döngüsü ayın ilk günlerini silmişse daha önce yazılmış aylık raporda önbelleğe
> alınan kayıtlar geri birleştirilir.

## Veri sözleşmesi

`last-run.json` **yalnızca** `lib/Contract.ps1` üzerinden yazılır (`Write-Status`, `schemaVersion`
damgalı) ve **yalnızca** `Read-Status` üzerinden okunur. Okuyucu eski veya sürümsüz dosyaları
normalleştirir; böylece eski panel yeni dosyayı, yeni panel eski dosyayı okuyabilir. Bunu böyle tutun:
panel ile watchdog'un iki ayrı makinede bağımsız güncellenebilmesini sağlayan şey budur.

## Kaldırma

```powershell
# Uzak PC (Yönetici): tüm zamanlanmış görevleri kaldırır, ayar ve günlükleri korur
powershell -ExecutionPolicy Bypass -File .\host\RemoteHostWatchdog.ps1 -Uninstall

# Kendi PC'niz: istemci görevini kaldırır
powershell -ExecutionPolicy Bypass -File .\client\RemoteClientWatchdog.ps1 -Uninstall
```

Host kaldırıcısı watchdog, belge koruyucu, onarım ve hızlı yoklama görevlerini kaldırır ve verilerinizi
korur. Tamamen temiz bir sayfa istiyorsanız `C:\ProgramData\RemoteWatchdog` (host ayarları, günlükler
ve `app\` altındaki kurulu kopya) veya `%LOCALAPPDATA%\RemoteClientWatchdog` (client) klasörünü kendiniz
silin.

## Testler

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-All.ps1        # salt okunur regresyon paketi
powershell -NoProfile -ExecutionPolicy Bypass -STA -File .\tests\Test-UI.ps1    # WPF panel kontrolleri
powershell -NoProfile -ExecutionPolicy Bypass -STA -File .\ui\RemoteWatchdogPanel.ps1 -SelfTest -PreviewPath out.png
```

`Test-All.ps1` gerçek sistem durumunu (`C:\ProgramData\RemoteWatchdog\last-run.json`) okur ama hiçbir
şeyi değiştirmez. İki paket de her push ve pull request'te otomatik çalışır
(`.github/workflows/tests.yml`).

## Yol haritası

- İngilizce arayüz seçeneği (panel ve uyarılar bugün Türkçe).
- İmzalı MSI/EXE kurulum paketi ve winget paketi.
- Daha fazla onarım basamağı ve bağdaştırıcıya özel ayar.

Fikir ve hata bildirimleri için issue şablonlarını kullanarak issue açabilirsiniz.

## Güvenlik

- Çalıştırmadan önce dosyaları `.\tools\Verify-Hashes.ps1` ile doğrulayın; kurulum betikleri de SHA256
  denetler ve uyumsuzlukta durur. `-SkipHash` yalnızca zaten güvendiğiniz bir kopya içindir.
- Telegram bot token'ı `config.json` içinde DPAPI ile şifreli (LocalMachine kapsamı) saklanır; kurulum
  betiği tarafından komut satırından geçirilmez. Teşhis betikleri sistemi değiştirmez.
- Güvenlik açıklarını özelden bildirin — bkz. [SECURITY.md](SECURITY.md); lütfen herkese açık issue
  açmayın.

## Katkı

Önce [CONTRIBUTING.md](CONTRIBUTING.md) dosyasını okuyun (kod kuralları, PowerShell/WPF tuzakları, PR
akışı). İngilizce sürüm: [CONTRIBUTING.en.md](CONTRIBUTING.en.md).

## Lisans

MIT — bkz. [LICENSE](LICENSE).
