#!/usr/bin/env python3
"""GridKeeper for Linux - run an Assetto Corsa dedicated server from the command line.

The car/track data comes from a "Linux pack" exported by GridKeeper on Windows
(Track, cars & settings tab > Export Linux pack, or `GridKeeper.bat export-linux`).

  gridkeeper start | stop | restart | status | run (foreground, for systemd)
  gridkeeper tracks [search]        gridkeeper cars [search]
  gridkeeper set track <id> [layout]
  gridkeeper set cars <id> [<id> ...]
  gridkeeper set <name|password|players|mode|laps|practicetime|qualtime|racetime|time|weather|damage|limit> <value>
  gridkeeper show                   current settings
  gridkeeper address | invite       join address / ready-to-send invite message
  gridkeeper session practice|hotlap|qual|race|restart|next
  gridkeeper say <message>          gridkeeper limit <n>     gridkeeper kick <name>
  gridkeeper players                gridkeeper logs [server|plugin|error] [-f]
"""
import json
import os
import secrets
import shutil
import signal
import socket
import string
import subprocess
import sys
import time
import urllib.request

ROOT = os.path.dirname(os.path.realpath(__file__))
SERVER = os.path.join(ROOT, "server")
PACK = os.path.join(ROOT, "pack")
SETTINGS = os.path.join(ROOT, "settings.json")
LOGS = os.path.join(SERVER, "logs")
SERVER_PID = os.path.join(ROOT, "server.pid")
PLUGIN_PID = os.path.join(ROOT, "plugin.pid")
STATE = os.path.join(LOGS, "plugin_state.json")

TIME_OF_DAY = {"Morning (9:00)": -64, "Midday (13:00)": 0, "Afternoon (15:00)": 32, "Evening (17:30)": 72}
TIME_ALIASES = {"morning": "Morning (9:00)", "midday": "Midday (13:00)", "noon": "Midday (13:00)",
                "afternoon": "Afternoon (15:00)", "evening": "Evening (17:30)"}
MODES = ["Free roam", "Practice", "Hotlap", "Qualifying", "Race", "Race weekend"]

DEFAULTS = {
    "serverName": "GridKeeper Server", "password": "", "adminPassword": "", "maxClients": 12,
    "mode": "Free roam", "raceLaps": 5, "timeOfDay": "Afternoon (15:00)", "weather": "3_clear",
    "damage": 0, "track": "magione", "layout": "", "cars": ["bmw_m3_e30"],
    "tcpPort": 9600, "udpPort": 9600, "httpPort": 8081, "publicAddress": "",
    "raceIncidentLimit": 10, "practiceMinutes": 10, "qualifyMinutes": 10, "raceMinutes": 0,
    "penaltyLaps": False, "penOffTrack": 1, "penCarHit": 1, "penWallHit": 1, "penMinSpeed": 15, "penBySpeed": True,
    "breakMinutes": 0, "breakFirst": 30, "breakLast": 30, "breakPenalty": 10,
    "fuelRate": 100, "tyreWear": 100, "raceOverMinutes": 3, "raceOpenJoin": False, "raceExtraLap": False,
    "adminGuids": [],
    "pluginPort": 11000, "pluginServerPort": 12000,
}

# ------------------------------------------------------------------ helpers

def die(msg):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


def load_settings():
    s = dict(DEFAULTS)
    if os.path.exists(SETTINGS):
        with open(SETTINGS, encoding="utf-8-sig") as f:
            s.update(json.load(f))
    changed = not os.path.exists(SETTINGS)
    if not s.get("adminPassword"):
        s["adminPassword"] = "".join(secrets.choice(string.ascii_lowercase + "23456789") for _ in range(10))
        changed = True
    if changed:
        save_settings(s)
    return s


def save_settings(s):
    with open(SETTINGS, "w", encoding="utf-8") as f:
        json.dump(s, f, indent=4)


def load_index():
    p = os.path.join(PACK, "index.json")
    if not os.path.exists(p):
        die("no Linux pack installed. Export one on Windows (GridKeeper > Track, cars & settings > Export Linux pack) "
            "and run:  ./install.sh <pack.tar.gz>")
    with open(p, encoding="utf-8-sig") as f:
        return json.load(f)


def find_track(idx, tid, layout):
    for t in idx["tracks"]:
        if t["id"] == tid and (t.get("layout") or "") == (layout or ""):
            return t
    return None


def find_car(idx, cid):
    return next((c for c in idx["cars"] if c["id"] == cid), None)


def pid_alive(path):
    try:
        with open(path) as f:
            pid = int(f.read().strip())
        os.kill(pid, 0)
        return pid
    except (OSError, ValueError):
        return None


def tailscale_ip():
    exe = shutil.which("tailscale")
    if not exe:
        return None
    try:
        out = subprocess.run([exe, "ip", "-4"], capture_output=True, text=True, timeout=5).stdout.strip().splitlines()
        return out[0] if out else None
    except (OSError, subprocess.SubprocessError):
        return None


def join_address(s):
    return s.get("publicAddress") or tailscale_ip()


def http_info(s):
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{s['httpPort']}/INFO", timeout=2) as r:
            return json.loads(r.read().decode("utf-8", "replace"))
    except Exception:
        return None


def plugin_state():
    try:
        if time.time() - os.path.getmtime(STATE) > 10:
            return None
        with open(STATE, encoding="utf-8-sig") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def send_plugin(s, text):
    b = text.encode("utf-32-le")[: 255 * 4]
    pkt = bytes([250, len(b) // 4]) + b
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.sendto(pkt, ("127.0.0.1", int(s["pluginPort"])))

# ------------------------------------------------------------------ config writer (mirrors Write-ServerFiles on Windows)

def clean(v):
    return str(v).replace("\r", " ").replace("\n", " ").strip()


def sync_content(track, cars):
    content = os.path.join(SERVER, "content")
    for kind in ("cars", "tracks"):
        d = os.path.join(content, kind)
        shutil.rmtree(d, ignore_errors=True)
        os.makedirs(d, exist_ok=True)
    for c in cars:
        src = os.path.join(PACK, "content", "cars", c["id"])
        shutil.copytree(src, os.path.join(content, "cars", c["id"]))
    src = os.path.join(PACK, "content", "tracks", track["id"])
    dst = os.path.join(content, "tracks", track["id"])
    os.makedirs(dst, exist_ok=True)
    for f in os.listdir(src):
        if f.lower().startswith("models") and f.lower().endswith(".ini"):
            shutil.copy2(os.path.join(src, f), dst)
    sub = os.path.join(track["layout"], "data") if track.get("layout") else "data"
    shutil.copytree(os.path.join(src, sub), os.path.join(dst, sub))


def write_server_files(s, track, cars, slots):
    angle = TIME_OF_DAY.get(s["timeOfDay"], 32)
    practice_min = 600 if s["mode"] in ("Free roam", "Race") else max(1, int(s["practiceMinutes"]))
    race_min = max(0, int(s["raceMinutes"]))
    cfg = f"""[SERVER]
NAME={clean(s['serverName'])}
CARS={';'.join(c['id'] for c in cars)}
CONFIG_TRACK={track.get('layout') or ''}
TRACK={track['id']}
SUN_ANGLE={angle}
PASSWORD={clean(s['password'])}
ADMIN_PASSWORD={clean(s['adminPassword'])}
UDP_PORT={s['udpPort']}
TCP_PORT={s['tcpPort']}
HTTP_PORT={s['httpPort']}
MAX_BALLAST_KG=150
QUALIFY_MAX_WAIT_PERC=120
RACE_PIT_WINDOW_START=0
RACE_PIT_WINDOW_END=0
REVERSED_GRID_RACE_POSITIONS=0
LOCKED_ENTRY_LIST=0
PICKUP_MODE_ENABLED=1
LOOP_MODE=1
SLEEP_TIME=1
CLIENT_SEND_INTERVAL_HZ=18
SEND_BUFFER_SIZE=0
RECV_BUFFER_SIZE=0
RACE_OVER_TIME={60 * max(1, int(s['raceOverMinutes']))}
RACE_EXTRA_LAP={int(bool(s['raceExtraLap']))}
KICK_QUORUM=85
VOTING_QUORUM=80
VOTE_DURATION=20
BLACKLIST_MODE=1
FUEL_RATE={int(s['fuelRate'])}
DAMAGE_MULTIPLIER={int(s['damage'])}
TYRE_WEAR_RATE={int(s['tyreWear'])}
ALLOWED_TYRES_OUT=2
ABS_ALLOWED=1
TC_ALLOWED=1
STABILITY_ALLOWED=1
AUTOCLUTCH_ALLOWED=1
TYRE_BLANKETS_ALLOWED=1
FORCE_VIRTUAL_MIRROR=0
REGISTER_TO_LOBBY=0
MAX_CLIENTS={slots}
UDP_PLUGIN_LOCAL_PORT={s['pluginServerPort']}
UDP_PLUGIN_ADDRESS=127.0.0.1:{s['pluginPort']}
AUTH_PLUGIN_ADDRESS=
LEGAL_TYRES=
WELCOME_MESSAGE=
START_RULE=2
TIME_OF_DAY_MULT=1
RESULT_SCREEN_TIME=30
MAX_CONTACTS_PER_KM=5

[PRACTICE]
NAME={'Free Roam' if s['mode'] == 'Free roam' else 'Practice'}
TIME={practice_min}
IS_OPEN=1

[QUALIFY]
NAME=Qualify
TIME={max(1, int(s['qualifyMinutes']))}
IS_OPEN=1

[RACE]
NAME=Race
LAPS={0 if race_min else int(s['raceLaps'])}
TIME={race_min}
WAIT_TIME=60
IS_OPEN={1 if s['raceOpenJoin'] else 2}

[DYNAMIC_TRACK]
SESSION_START=95
RANDOMNESS=2
SESSION_TRANSFER=90
LAP_GAIN=10

[WEATHER_0]
GRAPHICS={clean(s['weather'])}
BASE_TEMPERATURE_AMBIENT=22
BASE_TEMPERATURE_ROAD=7
VARIATION_AMBIENT=1
VARIATION_ROAD=1
"""
    lines, used = [], {}
    for i in range(slots):
        c = cars[i % len(cars)]
        skins = c.get("skins") or []
        skin = skins[used.get(c["id"], 0) % len(skins)] if skins else ""
        used[c["id"]] = used.get(c["id"], 0) + 1
        lines += [f"[CAR_{i}]", f"MODEL={c['id']}", f"SKIN={skin}", "SPECTATOR_MODE=0", "DRIVERNAME=",
                  "TEAM=", "GUID=", "BALLAST=0", "RESTRICTOR=0", ""]
    os.makedirs(os.path.join(SERVER, "cfg"), exist_ok=True)
    with open(os.path.join(SERVER, "cfg", "server_cfg.ini"), "w", newline="\r\n") as f:
        f.write(cfg)
    with open(os.path.join(SERVER, "cfg", "entry_list.ini"), "w", newline="\r\n") as f:
        f.write("\n".join(lines))


def apply(s, quiet=False):
    idx = load_index()
    track = find_track(idx, s["track"], s.get("layout"))
    if not track:
        die(f"track '{s['track']}' (layout '{s.get('layout')}') is not in the pack. See: gridkeeper tracks")
    cars = []
    for cid in s["cars"]:
        c = find_car(idx, cid)
        if not c:
            die(f"car '{cid}' is not in the pack. See: gridkeeper cars")
        cars.append(c)
    if not cars:
        die("pick at least one car: gridkeeper set cars <id>")
    slots = int(s["maxClients"])
    capped = bool(track.get("pitboxes")) and slots > int(track["pitboxes"])
    if capped:
        slots = int(track["pitboxes"])
    slots = max(1, slots)
    cars = cars[:slots]
    sync_content(track, cars)
    write_server_files(s, track, cars, slots)
    if not quiet:
        print(f"Track : {track['name']}")
        print(f"Cars  : {', '.join(c['name'] for c in cars)}")
        print(f"Slots : {slots}" + ("  (limited by the track's pit boxes)" if capped else ""))
    return track, cars, slots

# ------------------------------------------------------------------ process control

def spawn_server(s):
    stamp = time.strftime("%Y%m%d_%H%M%S")
    os.makedirs(os.path.join(LOGS, "session"), exist_ok=True)
    os.makedirs(os.path.join(LOGS, "error"), exist_ok=True)
    out = open(os.path.join(LOGS, "session", f"output_{stamp}.log"), "w")
    err = open(os.path.join(LOGS, "error", f"error_{stamp}.log"), "w")
    exe = os.path.join(SERVER, "acServer")
    os.chmod(exe, 0o755)
    p = subprocess.Popen([exe], cwd=SERVER, stdout=out, stderr=err, start_new_session=True)
    with open(os.path.join(LOGS, "current.txt"), "w") as f:
        f.write(out.name)
    with open(SERVER_PID, "w") as f:
        f.write(str(p.pid))
    return p


def spawn_plugin(server_pid):
    p = subprocess.Popen([sys.executable, os.path.join(ROOT, "plugin.py"), "--server-pid", str(server_pid)],
                         cwd=ROOT, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    with open(PLUGIN_PID, "w") as f:
        f.write(str(p.pid))
    return p


def wait_http(s, proc, secs=15):
    for _ in range(secs * 2):
        time.sleep(0.5)
        if proc.poll() is not None:
            return False
        if http_info(s):
            return True
    return True


def cmd_start(s):
    if pid_alive(SERVER_PID):
        print("Server is already running."); return
    apply(s)
    p = spawn_server(s)
    if not wait_http(s, p):
        with open(os.path.join(LOGS, "current.txt")) as f:
            log = f.read().strip()
        print("Server exited right after starting. Last log lines:")
        os.system(f"tail -n 25 '{log}'")
        sys.exit(1)
    spawn_plugin(p.pid)
    print(f"Server started (pid {p.pid}), chat commands on.")
    a = join_address(s)
    print(f"Friends join in Content Manager:  {a}:{s['httpPort']}" if a else "Tailscale is not connected: friends can't reach the server yet.")


def stop_pid(path):
    pid = pid_alive(path)
    if pid:
        try:
            os.killpg(pid, signal.SIGTERM)
        except OSError:
            os.kill(pid, signal.SIGTERM)
        for _ in range(20):
            time.sleep(0.25)
            if not pid_alive(path):
                break
        else:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
    try:
        os.remove(path)
    except OSError:
        pass
    return bool(pid)


def cmd_stop(s):
    stop_pid(PLUGIN_PID)
    print("Server stopped." if stop_pid(SERVER_PID) else "Server was not running.")


def cmd_run(s):
    """Foreground mode for systemd: start both, exit (and stop the plugin) when the server exits."""
    apply(s)
    p = spawn_server(s)
    wait_http(s, p)
    plug = spawn_plugin(p.pid)

    def bye(*_):
        for x in (plug, p):
            try:
                x.terminate()
            except OSError:
                pass
    signal.signal(signal.SIGTERM, bye)
    signal.signal(signal.SIGINT, bye)
    code = p.wait()
    bye()
    for f in (SERVER_PID, PLUGIN_PID):
        try:
            os.remove(f)
        except OSError:
            pass
    sys.exit(code)


def cmd_status(s):
    pid = pid_alive(SERVER_PID)
    if not pid:
        print("Server: STOPPED")
    else:
        info = http_info(s) or {}
        st = plugin_state()
        print(f"Server: RUNNING (pid {pid})")
        print(f"Name   : {info.get('name', s['serverName'])}")
        print(f"Track  : {info.get('track', s['track'])}")
        print(f"Session: {st['sessionName'] + ('  (hotlap mode)' if st.get('hotlap') and st.get('sessionType') == 1 else '') if st else '?'}")
        print(f"Players: {info.get('clients', '?')} / {info.get('maxclients', s['maxClients'])}")
        if st:
            for p in st["players"]:
                print(f"   - {p['name']}  ({p['model']})  incidents {p['incidents']}  best {p['best'] or '-'}")
    a = join_address(s)
    print(f"Join address: {a}:{s['httpPort']}" if a else "Tailscale: NOT connected")

# ------------------------------------------------------------------ search / set

def matches(item, terms):
    hay = " ".join(str(v) for v in item.values() if not isinstance(v, (list, dict))).lower() + " " + " ".join(item.get("tags", [])).lower()
    for t in terms:
        neg = t.startswith("-") and len(t) > 1
        t = t[1:] if neg else t
        ok = None
        for op in (">=", "<=", ">", "<", ":"):
            if op in t:
                k, v = t.split(op, 1)
                k = {"b": "brand", "c": "class", "t": "tags", "tag": "tags", "hp": "bhp", "pits": "pitboxes"}.get(k, k)
                if k == "mod":
                    ok = (not item.get("kunos")) == (v in ("yes", "y", "1", "true"))
                elif op == ":":
                    val = item.get(k)
                    ok = any(v in str(x).lower() for x in val) if isinstance(val, list) else v in str(val or "").lower()
                else:
                    try:
                        n, w = float(item.get(k) or "nan"), float(v)
                        ok = {">": n > w, "<": n < w, ">=": n >= w, "<=": n <= w}[op]
                    except ValueError:
                        ok = False
                break
        if ok is None:
            ok = t in hay
        if ok == neg:
            return False
    return True


def cmd_tracks(s, terms):
    idx = load_index()
    rows = [t for t in idx["tracks"] if matches(t, [x.lower() for x in terms])]
    for t in sorted(rows, key=lambda t: t["name"].lower()):
        lay = f" {t['layout']}" if t.get("layout") else ""
        print(f"{t['name'][:44]:<45} {t['id']}{lay}   pits {t.get('pitboxes') or '?'}{'' if t.get('kunos') else '   [mod]'}")
    print(f"\n{len(rows)} of {len(idx['tracks'])}.  Use:  gridkeeper set track <id> [layout]")


def cmd_cars(s, terms):
    idx = load_index()
    rows = [c for c in idx["cars"] if matches(c, [x.lower() for x in terms])]
    for c in sorted(rows, key=lambda c: c["name"].lower()):
        print(f"{c['name'][:44]:<45} {c['id']:<36} {c.get('class') or '':<10} {('%d bhp' % c['bhp']) if c.get('bhp') else ''}{'' if c.get('kunos') else '   [mod]'}")
    print(f"\n{len(rows)} of {len(idx['cars'])}.  Use:  gridkeeper set cars <id> [<id> ...]")


ENDURANCE_KEYS = {"offtrack": "penOffTrack", "carhit": "penCarHit", "wallhit": "penWallHit", "hitspeed": "penMinSpeed",
                  "break": "breakMinutes", "breakfirst": "breakFirst", "breaklast": "breakLast", "breakpenalty": "breakPenalty",
                  "fuel": "fuelRate", "tyrewear": "tyreWear", "finishtime": "raceOverMinutes"}
ENDURANCE_SWITCHES = {"penalties": "penaltyLaps", "hardhits": "penBySpeed", "latejoin": "raceOpenJoin", "extralap": "raceExtraLap"}
LEMONS = {"mode": "Race weekend", "practiceMinutes": 30, "qualifyMinutes": 15, "raceMinutes": 120, "damage": 20,
          "raceIncidentLimit": 0, "penaltyLaps": True, "penOffTrack": 1, "penCarHit": 1, "penWallHit": 1, "penMinSpeed": 15, "penBySpeed": True,
          "breakMinutes": 15, "breakFirst": 30, "breakLast": 30, "breakPenalty": 10,
          "fuelRate": 100, "tyreWear": 100, "raceOverMinutes": 5, "raceOpenJoin": True, "raceExtraLap": True}


def cmd_set(s, args):
    if len(args) < 2:
        die("usage: gridkeeper set <track|cars|name|password|players|mode|laps|practicetime|qualtime|racetime|time|weather|damage|limit> <value>")
    key, vals = args[0].lower(), args[1:]
    idx = load_index()
    if key == "track":
        layout = vals[1] if len(vals) > 1 else ""
        if not find_track(idx, vals[0], layout):
            layouts = [t.get("layout") for t in idx["tracks"] if t["id"] == vals[0]]
            die(f"unknown track/layout. Layouts for {vals[0]}: {', '.join(l or '(default)' for l in layouts) or 'none'}")
        s["track"], s["layout"] = vals[0], layout
    elif key == "cars":
        ids = [x for v in vals for x in v.split(",") if x]
        bad = [c for c in ids if not find_car(idx, c)]
        if bad:
            die(f"not in the pack: {', '.join(bad)}")
        s["cars"] = ids
    elif key == "name": s["serverName"] = " ".join(vals)
    elif key == "password": s["password"] = "" if vals[0] in ("none", "-", "off") else vals[0]
    elif key in ("players", "maxclients"): s["maxClients"] = int(vals[0])
    elif key == "laps": s["raceLaps"] = int(vals[0]); s["raceMinutes"] = 0
    elif key == "practicetime": s["practiceMinutes"] = max(1, int(vals[0]))
    elif key == "qualtime": s["qualifyMinutes"] = max(1, int(vals[0]))
    elif key == "racetime": s["raceMinutes"] = max(0, int(vals[0]))  # 0 = race by laps
    elif key == "damage": s["damage"] = max(0, min(100, int(vals[0])))
    elif key in ENDURANCE_KEYS: s[ENDURANCE_KEYS[key]] = max(0, int(vals[0]))
    elif key in ENDURANCE_SWITCHES:
        if vals[0].lower() not in ("on", "off"): die(f"{key} is on or off")
        s[ENDURANCE_SWITCHES[key]] = vals[0].lower() == "on"
    elif key == "preset":
        if vals[0].lower() != "lemons": die("the only preset is: lemons")
        s.update(LEMONS)
    elif key == "limit": s["raceIncidentLimit"] = int(vals[0])
    elif key == "weather": s["weather"] = vals[0]
    elif key == "mode":
        m = {"free": "Free roam", "freeroam": "Free roam", "practice": "Practice", "hotlap": "Hotlap",
             "qual": "Qualifying", "qualify": "Qualifying", "qualifying": "Qualifying",
             "race": "Race", "weekend": "Race weekend"}.get(vals[0].lower())
        if not m: die("mode is one of: free, practice, hotlap, qual, race, weekend")
        s["mode"] = m
    elif key == "time":
        t = TIME_ALIASES.get(vals[0].lower())
        if not t: die(f"time is one of: {', '.join(TIME_ALIASES)}")
        s["timeOfDay"] = t
    else:
        die(f"unknown setting '{key}'")
    need = s["breakFirst"] + s["breakMinutes"] + s["breakLast"]
    if s["penaltyLaps"] and s["breakMinutes"] > 0 and s["raceMinutes"] < need:
        die(f"not saved: the forced break needs a timed race of at least {need} minutes (racetime), or 'set break 0' first")
    save_settings(s)
    apply(s, quiet=key not in ("track", "cars"))
    print("Saved." + ("  Restart to apply:  gridkeeper restart" if pid_alive(SERVER_PID) else ""))


def cmd_show(s):
    for k in ("serverName", "password", "maxClients", "mode", "practiceMinutes", "qualifyMinutes", "raceLaps", "raceMinutes", "timeOfDay", "weather", "damage",
              "raceIncidentLimit", *ENDURANCE_SWITCHES.values(), *ENDURANCE_KEYS.values(), "track", "layout", "cars", "adminGuids"):
        print(f"{k:<18} {s.get(k)}")


def cmd_invite(s):
    idx = load_index()
    a = join_address(s)
    addr = f"{a}:{s['httpPort']}" if a else "<host: connect Tailscale first>"
    t = find_track(idx, s["track"], s.get("layout")) or {"name": s["track"], "kunos": True}
    tl = t["name"] + ("" if t.get("kunos") else "   [mod - you need to download it]")
    cars = [(find_car(idx, c) or {"name": c, "kunos": True}) for c in s["cars"]]
    cl = ", ".join(c["name"] + ("" if c.get("kunos") else " [mod]") for c in cars)
    link = f"acmanager://race/online/join?ip={a}&httpPort={s['httpPort']}" if a else ""
    board = ("\n4. Live race score in the game: download https://github.com/T3R4Bit/gridkeeper and copy app/leaderboard/GridKeeper"
             "\n   into assettocorsa/apps/lua. Open GridKeeper Leaderboard from the app bar in the game. Needs Custom Shaders Patch.") if s.get("penaltyLaps") else ""
    print(f"""Join my Assetto Corsa server "{s['serverName']}"!

Address:  {addr}
Password: {s['password'] or 'none'}
Track:    {tl}
Cars:     {cl}

FIRST TIME? One-time setup (about 5 minutes):
1. Install Tailscale: https://tailscale.com/download
   Sign in, then open the share-invite link I send you and accept it.
2. Install Content Manager: https://acstuff.club/app/
3. Install anything marked [mod] above.{board}

TO JOIN:
- Content Manager > Drive > Online > "+" (Add server) at the bottom
  > paste  {addr}  > pick a car > Join
- Or one-click: paste this into your browser address bar:
  {link}""")


def cmd_logs(s, args):
    which = args[0] if args and not args[0].startswith("-") else "server"
    follow = "-f" in args
    if which == "plugin":
        path = os.path.join(LOGS, "plugin.log")
    elif which == "error":
        d = os.path.join(LOGS, "error")
        files = sorted((os.path.join(d, f) for f in os.listdir(d)), key=os.path.getmtime) if os.path.isdir(d) else []
        path = files[-1] if files else ""
    else:
        try:
            with open(os.path.join(LOGS, "current.txt")) as f:
                path = f.read().strip()
        except OSError:
            path = ""
    if not path or not os.path.exists(path):
        die("no log yet - start the server first")
    os.execvp("tail", ["tail", "-n", "60"] + (["-f"] if follow else []) + [path])


SESSION_CMDS = {"practice": "!practice", "hotlap": "!hotlap", "qual": "!qual", "qualify": "!qual",
                "race": "!race", "restart": "!restart", "next": "!next"}


def main(argv):
    if not argv or argv[0] in ("-h", "--help", "help"):
        print(__doc__); return
    s = load_settings()
    cmd, rest = argv[0].lower(), argv[1:]
    if cmd == "start": cmd_start(s)
    elif cmd == "stop": cmd_stop(s)
    elif cmd == "restart": cmd_stop(s); cmd_start(load_settings())
    elif cmd == "run": cmd_run(s)
    elif cmd == "status": cmd_status(s)
    elif cmd == "apply": apply(s)
    elif cmd == "tracks": cmd_tracks(s, rest)
    elif cmd == "cars": cmd_cars(s, rest)
    elif cmd == "set": cmd_set(s, rest)
    elif cmd == "show": cmd_show(s)
    elif cmd == "address":
        a = join_address(s); print(f"{a}:{s['httpPort']}" if a else "Tailscale is not connected.")
    elif cmd == "invite": cmd_invite(s)
    elif cmd == "logs": cmd_logs(s, rest)
    elif cmd in ("session", "say", "limit", "kick", "penalty", "players"):
        if not pid_alive(PLUGIN_PID):
            die("the server isn't running")
        if cmd == "session":
            if not rest or rest[0].lower() not in SESSION_CMDS:
                die(f"session is one of: {', '.join(SESSION_CMDS)}")
            send_plugin(s, SESSION_CMDS[rest[0].lower()]); print("Sent. Check: gridkeeper status")
        elif cmd == "say": send_plugin(s, " ".join(rest).lstrip("!")); print("Sent.")
        elif cmd == "limit": send_plugin(s, f"!limit {int(rest[0])}"); print("Sent.")
        elif cmd == "kick": send_plugin(s, "!kick " + " ".join(rest)); print("Sent.")
        elif cmd == "penalty": send_plugin(s, "!penalty " + " ".join(rest)); print("Sent.")
        elif cmd == "players":
            st = plugin_state()
            for p in (st or {}).get("players", []):
                print(f"{p['car']:>3}  {p['name']:<24} {p['model']:<30} incidents {p['incidents']}  best {p['best'] or '-'}"
                      + (f"  score {p['laps'] - p['penalty']} ({p['laps']} - {p['penalty']})" if st.get('sessionType') == 3 else ""))
            if not st or not st.get("players"):
                print("Nobody connected.")
    else:
        die(f"unknown command '{cmd}'. Try: gridkeeper help")


if __name__ == "__main__":
    main(sys.argv[1:])
