<p align="center">
  <img src="app/branding/gridkeeper.svg" width="96" alt="GridKeeper logo">
</p>

<h1 align="center">GridKeeper</h1>

<p align="center">
  A friendly control panel for hosting your own <b>Assetto Corsa</b> server for friends,<br>
  privately over <a href="https://tailscale.com">Tailscale</a>: no port forwarding, no public lobby.
</p>

![Server tab](docs/server-tab.png)

## What it does

- **One window for everything:** start/stop the server, see who's online, switch sessions, message everyone, read logs.
- **Pick any track and cars you have installed,** mods included. Search works like Content Manager's filters (`brand:bmw`, `class:drift bhp>300`, `tag:touge pits>=20`, `-tag:traffic`), with brand/class/country/tag dropdowns.
- **Session control with a confirm step:** Practice, Hotlap, Qualifying, Race or Restart. Pick one, then confirm.
- **In-game chat commands** for admins: `!practice !hotlap !qual !race !restart !next !limit !kick`.
- **Race incident limit:** car contact, wall hits and track cuts count. Players get warned and are removed at the limit.
- **Hotlap mode:** clean laps only, fastest lap announced to everyone, `!top` leaderboard.
- **Invite friends in one click:** a ready-to-send message with your address, track, cars, setup steps and a one-click join link.
- **Private by design:** the server only accepts Tailscale (100.x) addresses and is never listed in the public lobby.
- **Linux version** for running the server on a NAS, mini PC or VPS.

| Getting started & invite | Track, cars & settings |
|---|---|
| ![Getting started](docs/getting-started-tab.png) | ![Track and cars](docs/track-cars-tab.png) |

## Install (Windows)

You need **Assetto Corsa** (Steam) on the PC that hosts the server.

**Option 1, one line.** Open PowerShell and paste:

```powershell
irm https://raw.githubusercontent.com/T3R4Bit/gridkeeper/main/install.ps1 | iex
```

**Option 2:** download this repo (**Code → Download ZIP**), unzip it, and double-click **`Install GridKeeper.bat`**.

The installer:
1. finds Assetto Corsa through Steam,
2. installs GridKeeper to `%USERPROFILE%\GridKeeper` (you can pick another folder),
3. copies the dedicated server program **from your own Assetto Corsa install** (nothing from Kunos is bundled or downloaded),
4. adds a **GridKeeper** shortcut to your Desktop and Start menu,
5. offers to install Tailscale and to open the server ports in Windows Firewall, for Tailscale addresses only.

Run it again any time to upgrade. Your settings are kept.

Then open **GridKeeper** and follow the **Getting started & invite** tab.

## How friends join

1. They install [Tailscale](https://tailscale.com/download) and accept your **share invite**: in the [Tailscale admin console](https://login.tailscale.com/admin/machines), click `...` next to your PC, then **Share...**. They only see that one machine.
2. They install [Content Manager](https://acstuff.club/app/). The stock AC launcher can't join by IP.
3. **Content Manager → Drive → Online → `+` (Add server)**, then paste your address (e.g. `100.x.x.x:8081`). Or they open the `acmanager://` link from your invite.

GridKeeper's **Copy invite message** button puts all of this, with your real address and the current track and cars, on your clipboard.

### Optional: limit friends to the server ports

In Tailscale's access controls, give shared users only the AC ports. The **Copy access rules** button fills in your IP:

```jsonc
"grants": [
  { "src": ["autogroup:member"], "dst": ["*"], "ip": ["*"] },
  { "src": ["autogroup:shared"], "dst": ["<your 100.x IP>"], "ip": ["tcp:9600", "udp:9600", "tcp:8081"] }
]
```

## Chat commands

| Everyone | Admins (Steam IDs in `adminGuids`; your own is added automatically) |
|---|---|
| `!help` `!incidents` `!top` | `!practice` `!hotlap` `!qual` `!race` `!restart` `!next` `!limit <n>` `!kick <name>` |

## Command line (Windows)

`GridKeeper.bat` opens the panel when double-clicked. With an option it runs without the window:

```
GridKeeper.bat start | stop | restart | status | copy | invite | console
GridKeeper.bat export-linux [file.tar.gz]
```

## Linux version

Assetto Corsa only runs on Windows, so the car and track data comes from your Windows install. The Linux server binary ships with Assetto Corsa too.

1. On Windows: **GridKeeper → Track, cars & settings → Export Linux pack...** (or `GridKeeper.bat export-linux`). This makes `gridkeeper-linux-pack.tar.gz` (~20-100 MB). It contains your settings and admin password, so **don't share it publicly**.
2. Copy it to the Linux machine (x86-64, Python 3) and run:

```bash
curl -fsSL https://raw.githubusercontent.com/T3R4Bit/gridkeeper/main/linux/install.sh | bash -s -- gridkeeper-linux-pack.tar.gz
```

3. Use it:

```bash
gridkeeper start | stop | restart | status
gridkeeper tracks touge                     # search, same filters as Windows
gridkeeper cars class:drift 'bhp>300'
gridkeeper set track pk_akina akina_downhill
gridkeeper set cars ks_toyota_ae86_drift bmw_m3_e30
gridkeeper set players 16 | mode race | laps 10 | time evening | limit 8
gridkeeper session race | hotlap | qual | practice | restart
gridkeeper say "5 minutes to race start"
gridkeeper players | invite | address | logs plugin -f
```

To keep it running in the background and start at boot: `systemctl --user enable --now gridkeeper` (plus `sudo loginctl enable-linger $USER`).

## Files

```
GridKeeper.bat                 launcher (panel, or command-line options)
Setup Firewall (run once).bat  firewall rules for Tailscale addresses only
settings.json                  your settings (track, cars, admins, limits...)
scripts\                       the app (PowerShell + WinForms, no dependencies)
server\                        acServer.exe copied from your game, config, logs, results
```

**Uninstall:** delete the GridKeeper folder and its shortcuts. To remove the firewall rules, run PowerShell as admin:
`Get-NetFirewallRule -Group 'AC Server (Tailscale)' | Remove-NetFirewallRule`

## Notes

- Friends need the same track and cars installed. Items marked **[mod]** in GridKeeper aren't stock Kunos content.
- Max players is capped by the track's pit boxes.
- Works with the stock Kunos dedicated server (v1.15) and its UDP plugin interface.

## License

MIT. See [LICENSE](LICENSE).

GridKeeper is an independent fan project. It is not affiliated with or endorsed by Kunos Simulazioni, 505 Games or Tailscale. *Assetto Corsa* is a trademark of its respective owners. GridKeeper does not include or distribute any Assetto Corsa files: it uses the copy of the dedicated server that comes with your own game.
