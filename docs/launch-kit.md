# Launch kit

Copy-paste drafts for the first real push. One good post beats a year of commits — but post once,
answer questions, and do not spam the same text everywhere.

## Before posting

- [ ] Push the new README and confirm the screenshot renders on GitHub.
- [ ] Check that the latest release has a ZIP asset and `SHA256SUMS.txt`.
- [ ] Pin nothing new; the README already leads with the problem.
- [ ] Have a clean "what it changes on my PC" answer ready (see below).

## Hacker News — Show HN

**Title:** Show HN: RemoteWatchdog – a self-healing watchdog for a remote Windows PC

**Body:**

My remote Windows PC kept becoming "on but unreachable": DNS stopped resolving, DHCP did not renew,
or an update rebooted it at the wrong time. Uptime monitors only told me it was down.

RemoteWatchdog is a two-part PowerShell 5.1 tool (no modules, no agents):

- a host script running as SYSTEM that checks CRD/RDP/clock/network/power, walks a staged repair
  ladder (DNS flush → DHCP renew → adapter reconnect → service/driver restart → winsock reset),
  and reboots only inside a configured blackout window;
- a client script on my own PC that watches reachability over TCP and can open RDP/browser when the
  link returns;
- a WPF tray panel showing every check, with a live repair log and Telegram alerts.

It also autosaves open Word/Excel files before any reboot and can ping healthchecks.io. There is no
`irm | iex` one-liner on purpose: installers verify every script against a SHA256 manifest.

Known limitation: the UI is Turkish today; documentation is English + Turkish.

I would appreciate feedback on the repair ladder and the reboot policy — and on whether an English
UI is worth doing next.

GitHub: https://github.com/ferden51/remote-watchdog

## Reddit — r/sysadmin (self-promotion rules apply, read the sub rules first)

**Title:** I built a dependency-free Windows watchdog for my remote PC — it repairs the network in stages and tells me what broke

**Body:**

Sharing a tool I wrote for my own remote office PC. The failure mode I kept hitting: machine is on,
but I cannot reach it. A plain ping monitor just tells me it is down.

What it does:

- Host runs as SYSTEM, checks CRD/RDP, clock, network, power; repairs in stages: DNS flush → DHCP
  renew → adapter reconnect → restart Dhcp/NlaSvc + driver → winsock/IPv4 reset; reboots only if
  the failure remains and only inside a blackout window (max restarts/day + cooldown).
- Open Word/Excel documents are autosaved every 2 minutes and veto a reboot when unsaved work exists.
- Telegram alerts on state changes, healthchecks.io heartbeat, optional GitHub Actions probe for
  "machine off / no internet".
- WPF tray panel: per-check status, pending work, settings, logs, diagnostics, manual check.
- Daily/monthly reports: outages, real vs. manual reboots, downtime totals.
- Windows PowerShell 5.1, no modules, no agents.

Security posture: SHA256 manifest verified by installers, DPAPI-encrypted Telegram token, read-only
diagnostics. UI is Turkish today, docs are English + Turkish.

Repo: https://github.com/ferden51/remote-watchdog — happy to hear what checks or repair rungs I am
missing.

## Reddit — r/homelab

**Title:** RemoteWatchdog: self-healing Windows watchdog for a remote PC (PowerShell 5.1, no dependencies)

**Body:**

For those running a Windows box at home or in a remote office: a small watchdog that detects what
broke, repairs the network in stages, reboots only when justified and notifies via Telegram or
healthchecks.io. Screenshots and install steps in the README. Feedback welcome.

https://github.com/ferden51/remote-watchdog

## Reddit — r/PowerShell

**Title:** RemoteWatchdog — a dependency-free PowerShell 5.1 WPF tray panel + SYSTEM watchdog for remote Windows PCs

**Body:**

Everything is plain PowerShell 5.1 + WPF: tray panel, repair ladder, Telegram notifications,
document autosave, daily/monthly markdown reports, regression suites under `tests/`. No modules, no
compiled agents. Would value feedback on the WPF/UI code and the test harness.

https://github.com/ferden51/remote-watchdog

## Türkçe topluluklar (LinkedIn / X / R10 / Dev.to)

**Başlık:** Uzaktaki Windows PC'yi sunucu gibi çalıştıran açık kaynak watchdog: RemoteWatchdog

**Metin:**

Uzaktaki Windows bilgisayarım sık sık "açık ama erişilemiyor" durumuna düşüyordu: DNS çözülmüyor,
DHCP yenilenmiyor, Chrome Remote Desktop kaydını yitiriyor ya da güncelleme iş ortasında yeniden
başlatıyordu.

RemoteWatchdog, PowerShell 5.1 ile yazılmış iki parçalı bir çözüm: SYSTEM olarak çalışan host
betiği ağı aşamalı onarıyor (DNS → DHCP → bağdaştırıcı → servis/sürücü → winsock), yalnızca
gerekçeliyse yeniden başlatıyor; istemci tarafı uzak PC'yi TCP'den izleyip kopmada uyarıyor.
Tepsi paneli tüm kontrolleri gösteriyor; Telegram ve healthchecks.io bildirimleri destekliyor.
Açık Word/Excel belgelerini otomatik kaydedip kaydedilmemiş iş varken yeniden başlatmayı engelliyor.

Modül yok, ajan yok, derleme yok. Kurulum öncesi SHA256 manifestosu doğrulanıyor; `irm | iex` yok.

GitHub: https://github.com/ferden51/remote-watchdog

## Hazır cevaplar

**"What does it change on my machine?"**
Installs scheduled tasks (`RemoteHostWatchdog`, `RemoteHostOfficeSaver`, repair watcher), copies the
runtime to `C:\ProgramData\RemoteWatchdog\app`, writes config/logs under
`C:\ProgramData\RemoteWatchdog`, and shortens Word/Excel autosave intervals to 3 minutes. `-Uninstall`
removes the tasks and keeps your data.

**"Why not just use Uptime Kuma / healthchecks?"**
They tell you it is down. RemoteWatchdog also tries to fix it locally and reports what it did.

**"Is the UI English?"**
Not yet — UI and alerts are Turkish; README and contributing docs are English + Turkish. An English
UI is the top roadmap item.

**"How do I trust an unknown script running as SYSTEM?"**
Don't run anything blindly: read the scripts, check `hashes.sha256.json` with
`.\tools\Verify-Hashes.ps1`, and try `-DryRun` / read-only `Collect-Diagnostics.ps1` first.
