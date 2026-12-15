#!/usr/bin/env python3
"""GridKeeper chat-command + race-incident plugin for the Kunos acServer (UDP plugin protocol).

Linux port of app/scripts/plugin.ps1 - same commands, same behaviour, same state file.
Started by `gridkeeper start` / `gridkeeper run`; exits when the server process exits.
"""
import argparse
import glob
import json
import math
import os
import re
import socket
import struct
import sys
import time
from datetime import datetime

ROOT = os.path.dirname(os.path.abspath(__file__))
SERVER_DIR = os.path.join(ROOT, "server")
SETTINGS = os.path.join(ROOT, "settings.json")
LOG = os.path.join(SERVER_DIR, "logs", "plugin.log")
STATE = os.path.join(SERVER_DIR, "logs", "plugin_state.json")
RECORDS = os.path.join(SERVER_DIR, "records.json")

# protocol ids
NEW_SESSION, NEW_CONNECTION, CONNECTION_CLOSED, CAR_INFO = 50, 51, 52, 54
END_SESSION, CHAT, CLIENT_LOADED, SESSION_INFO, ERROR_MSG = 55, 57, 58, 59, 60
LAP_COMPLETED, CLIENT_EVENT = 73, 130
CE_COLLISION_WITH_CAR, CE_COLLISION_WITH_ENV = 10, 11
GET_CAR_INFO, SEND_CHAT, BROADCAST_CHAT, GET_SESSION_INFO = 201, 202, 203, 204
KICK_USER, NEXT_SESSION, RESTART_SESSION = 206, 207, 208
PANEL_COMMAND = 250  # not part of the AC protocol: sent by `gridkeeper session/say/...` (localhost only)

SESSION_NAMES = {0: "Booking", 1: "Practice", 2: "Qualify", 3: "Race"}
ADMIN_CMDS = {"!practice", "!hotlap", "!qual", "!qualify", "!race", "!restart", "!next", "!limit", "!kick", "!penalty"}


def log(msg):
    try:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(f"{datetime.now():%H:%M:%S} {msg}\n")
    except OSError:
        pass


def load_settings():
    with open(SETTINGS, encoding="utf-8-sig") as f:
        return json.load(f)


def fmt_lap(ms):
    m, rest = divmod(int(ms), 60000)
    s, ms3 = divmod(rest, 1000)
    return f"{m}:{s:02d}.{ms3:03d}"


class Reader:
    def __init__(self, data):
        self.d, self.p = data, 0

    def u8(self):
        v = self.d[self.p]; self.p += 1; return v

    def _unpack(self, fmt, n):
        v = struct.unpack_from(fmt, self.d, self.p)[0]; self.p += n; return v

    def u16(self): return self._unpack("<H", 2)
    def u32(self): return self._unpack("<I", 4)
    def i32(self): return self._unpack("<i", 4)
    def f32(self): return self._unpack("<f", 4)

    def s(self):
        n = self.u8(); v = self.d[self.p:self.p + n]; self.p += n
        return v.decode("utf-8", "replace")

    def ws(self):
        n = self.u8(); v = self.d[self.p:self.p + n * 4]; self.p += n * 4
        return v.decode("utf-32-le", "replace")


def wstr(text):
    b = text.encode("utf-32-le")[: 255 * 4]
    return bytes([len(b) // 4]) + b


REALTIME_POS, CAR_UPDATE = 200, 53


class Plugin:
    def __init__(self, server_pid):
        self.s = load_settings()
        self.server_pid = server_pid
        self.cars = {}           # car id -> {name, guid, model}
        self.incidents = {}      # guid -> count
        self.last_incident = {}  # guid -> time
        self.best = {}           # guid -> {name, ms, model}
        self.mode = self.s.get("mode", "")
        self.hotlap = self.mode == "Hotlap"
        # Session type to stay in (1 practice, 2 qualifying, 0 = follow the normal order).
        self.home_type = {"Free roam": 1, "Practice": 1, "Hotlap": 1, "Qualifying": 2}.get(self.mode, 0)
        self.switch_until = 0
        self.warmup = 60 * max(1, int(self.s.get("practiceMinutes", 10)))
        self.auto_race = self.mode == "Race"         # Race: warm-up countdown, then race
        self.race_at = None
        self.race_warned = self.race_had_cars = False
        self.cur_index, self.cur_type, self.cur_name = -1, -1, ""
        self.session_count = 3
        self.type_to_index = {1: 0, 2: 1, 3: 2}
        self.pending = []        # (time, kind, arg)
        self.limit = int(self.s.get("raceIncidentLimit", 10))
        self.pen_on = bool(self.s.get("penaltyLaps"))
        self.race = {}           # guid -> {name, laps, pen, last}  (kept if someone reconnects)
        self.race_done = False
        # Forced break: a driver parks, types !break and stays stopped for breakMinutes.
        g = lambda k: int(self.s.get(k, 0))
        self.break_len = 60 * g("breakMinutes")
        self.break_from = 60 * g("breakFirst")                                            # earliest start
        self.break_to = 60 * (g("raceMinutes") - g("breakLast") - g("breakMinutes"))      # latest start
        self.break_on = self.pen_on and self.break_len > 0 and g("raceMinutes") > 0 and self.break_to >= self.break_from
        self.race_start = None
        self.break_stage = 0     # 0 = not open yet, 1 = open, 2 = last call sent, 3 = closed
        self.speeds = {}         # car id -> km/h
        # In-game leaderboard app: it types !board once, then gets short data messages that it hides from chat.
        self.board_subs, self.board_seq, self.board_sig, self.board_at = set(), 0, "", 0
        self.records = {}        # (track, layout, car) -> one entry of records.json
        self.car_names = {}
        self.admins = {str(g) for g in self.s.get("adminGuids", []) if g}
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind(("127.0.0.1", int(self.s.get("pluginPort", 11000))))
        self.sock.settimeout(0.25)
        self.server = ("127.0.0.1", int(self.s.get("pluginServerPort", 12000)))

    # ---- sending
    def send(self, data):
        try:
            self.sock.sendto(data, self.server)
        except OSError:
            pass

    def chat(self, car, msg):
        if car < 0:
            log(f"reply to host: {msg}")
            return
        self.send(bytes([SEND_CHAT, car]) + wstr(msg))

    def say(self, msg):
        self.send(bytes([BROADCAST_CHAT]) + wstr(msg))
        log(f"say: {msg}")

    def kick(self, car): self.send(bytes([KICK_USER, car]))
    def simple(self, pid): self.send(bytes([pid]))
    def req_session(self, idx): self.send(bytes([GET_SESSION_INFO]) + struct.pack("<h", idx))
    def req_car(self, car): self.send(bytes([GET_CAR_INFO, car]))
    def later(self, sec, kind, arg=None): self.pending.append((time.time() + sec, kind, arg))

    # ---- helpers
    def name(self, car):
        if car < 0:
            return "Host"
        c = self.cars.get(car)
        return c["name"] if c and c.get("name") else f"car {car}"

    def is_admin(self, car):
        if car < 0:
            return True
        c = self.cars.get(car)
        return bool(c and c.get("guid") in self.admins)

    def write_state(self):
        players = []
        for cid in sorted(self.cars):
            c = self.cars[cid]
            b = self.best.get(c["guid"])
            rc = self.race.get(c["guid"], {})
            players.append({"laps": rc.get("laps", 0), "penalty": rc.get("pen", 0), "break": self.break_text(rc), "car": cid, "name": c["name"], "model": c["model"],
                            "incidents": self.incidents.get(c["guid"], 0), "best": fmt_lap(b["ms"]) if b else ""})
        st = {"updated": datetime.now().astimezone().isoformat(), "sessionIndex": self.cur_index,
              "sessionType": self.cur_type, "sessionName": self.cur_name, "hotlap": self.hotlap,
              "limit": self.limit, "penalties": self.pen_on, "players": players}
        try:
            with open(STATE, "w", encoding="utf-8") as f:
                json.dump(st, f, indent=2)
        except OSError:
            pass

    # ---- incidents (race only)
    def add_incident(self, car, why, points=1):
        if self.cur_type != 3 or self.limit <= 0:
            return
        c = self.cars.get(car)
        if not c or not c.get("guid"):
            return
        n = self.incidents.get(c["guid"], 0) + points
        self.incidents[c["guid"]] = n
        log(f"incident: {c['name']} {why} -> {n}/{self.limit}")
        if n >= self.limit:
            self.say(f"{c['name']} hit the incident limit ({n}/{self.limit}) and is out of the race.")
            self.later(2, "kick", car)
        else:
            self.chat(car, f"Incident {n}/{self.limit}: {why}")
            if n == self.limit - 1:
                self.chat(car, "WARNING: one more incident and you are out of the race.")

    def debounced(self, car, kind=""):
        c = self.cars.get(car)
        if not c:
            return False
        now = time.time()
        if now - self.last_incident.get(c["guid"] + kind, 0) < 3:
            return False
        self.last_incident[c["guid"] + kind] = now
        return True

    # ---- penalty laps (race only). The AC server cannot change the game's own lap
    # count, so the official score (laps driven - penalty laps) is kept here.
    def entry(self, car):
        c = self.cars.get(car)
        if not c or not c.get("guid"):
            return None
        return self.race.setdefault(c["guid"], {"name": c["name"], "laps": 0, "pen": 0, "last": float("inf"),
                                                "brk": None, "done": False, "missed": False, "moved": None})

    def add_penalty(self, car, why, laps):
        if not self.pen_on or self.cur_type != 3 or self.race_done or laps <= 0:
            return
        e = self.entry(car)
        if not e or e["brk"]:      # parked on a break: not their fault
            return
        e["pen"] += laps
        self.say(f"PENALTY: {e['name']} +{laps} lap(s), {why}. Score {e['laps'] - e['pen']} ({e['laps']} driven - {e['pen']} penalty)")

    def hit_laps(self, base, speed):
        base = int(base)
        if not self.s.get("penBySpeed"):
            return base
        return base * (3 if speed >= 80 else 2 if speed >= 40 else 1)

    # ---- forced break
    @staticmethod
    def clock(sec):
        n = max(0, math.ceil(sec))
        return f"{n // 60}:{n % 60:02d}"

    def break_text(self, e):
        if not self.break_on or self.cur_type != 3: return ""
        if e.get("done"): return "done"
        if e.get("missed"): return "missed"
        if e.get("brk"): return f"{self.clock(self.break_len - (time.time() - e['brk']))} left"
        return "not yet"

    def start_break(self, car):
        if not self.break_on:
            self.chat(car, "There is no forced break on this server."); return
        if self.cur_type != 3 or self.race_done or self.race_start is None:
            self.chat(car, "Breaks only work during the race."); return
        e = self.entry(car)
        if not e:
            return
        el = time.time() - self.race_start
        if e["done"]: self.chat(car, "You already took your break.")
        elif e["brk"]: self.chat(car, f"On a break: {self.break_text(e)}. Stay stopped.")
        elif el < self.break_from: self.chat(car, f"Too early. Breaks open in {self.clock(self.break_from - el)}.")
        elif el > self.break_to: self.chat(car, "Too late: the break window is closed.")
        elif self.speeds.get(car, 0) > 10: self.chat(car, "Park in the pits first, then type !break.")
        else:
            e["brk"], e["moved"] = time.time(), None
            self.say(f"BREAK: {e['name']} is on a {self.break_len // 60} minute break.")
            self.chat(car, "Stay stopped until I tell you to go. Driving off early cancels it.")

    def stop_break(self, e, why):
        e["brk"] = e["moved"] = None
        self.say(f"BREAK CANCELLED: {e['name']} {why}. The full break has to be taken again.")

    def update_breaks(self, now):
        if not self.break_on or self.cur_type != 3 or self.race_done or self.race_start is None:
            return
        for e in self.race.values():
            if e["brk"] and now - e["brk"] >= self.break_len:
                e["brk"], e["done"] = None, True
                self.say(f"BREAK DONE: {e['name']} can go.")
        el = now - self.race_start
        if self.break_stage == 0 and el >= self.break_from:
            self.break_stage = 1
            self.say(f"BREAKS ARE OPEN: park in the pits and type !break. Start it within {self.clock(self.break_to - el)} or get +{self.s['breakPenalty']} laps.")
        if self.break_stage == 1 and el >= self.break_to - 300:
            self.break_stage = 2
            late = [e["name"] for e in map(self.entry, list(self.cars)) if e and not e["done"] and not e["brk"]]
            if late and self.break_to > el:
                self.say(f"LAST CALL for breaks ({self.clock(self.break_to - el)} left to start): {', '.join(late)}")
        if el > self.break_to:
            self.break_stage = 3
            for cid in list(self.cars):
                self.entry(cid)
            for e in self.race.values():
                if e["done"] or e["brk"] or e["missed"]:
                    continue
                e["missed"] = True; e["pen"] += int(self.s["breakPenalty"])
                self.say(f"PENALTY: {e['name']} +{self.s['breakPenalty']} lap(s), missed the forced break. Score {e['laps'] - e['pen']}")

    def standings(self):
        rows = sorted(self.race.values(), key=lambda e: (e["pen"] - e["laps"], e["last"]))
        return [f"{i}. {e['name']}  {e['laps'] - e['pen']}  ({e['laps']} driven - {e['pen']} penalty)" for i, e in enumerate(rows, 1)]

    # ---- in-game leaderboard app
    # ~GK1|H|seq|phase|row count|forced break (0/1)      phase: W = no race, R = racing, F = final result
    # ~GK1|R|seq|first row|car,laps,penalty,break,name;...   break: n = not yet, b<sec> = on it, d = done, m = missed
    def board_messages(self):
        phase = "W" if self.cur_type != 3 else "F" if self.race_done else "R"
        rows = []
        if phase != "W":
            ids = {c.get("guid"): cid for cid, c in self.cars.items()}
            found = [(e["pen"] - e["laps"], e["last"], ids.get(g, -1), e) for g, e in self.race.items()]
            found += [(0, float("inf"), cid, {"name": c["name"], "laps": 0, "pen": 0})
                      for cid, c in self.cars.items() if c.get("guid") and c["guid"] not in self.race]
            for _, _, cid, e in sorted(found, key=lambda r: r[:3]):
                b = ""
                if self.break_on:
                    b = "d" if e.get("done") else "m" if e.get("missed") else "n"
                    if b == "n" and e.get("brk"):
                        b = f"b{max(0, round(self.break_len - (time.time() - e['brk'])))}"
                nm = re.sub(r"[,;|~\x00-\x1f]", " ", e["name"]).strip()[:18]
                rows.append(f"{cid},{e['laps']},{e['pen']},{b},{nm}")
        self.board_seq = (self.board_seq + 1) % 1000
        return [f"~GK1|H|{self.board_seq}|{phase}|{len(rows)}|{int(self.break_on)}"] + [
            f"~GK1|R|{self.board_seq}|{i}|{';'.join(rows[i:i + 4])}" for i in range(0, len(rows), 4)]

    def send_board(self, force=False, only=None):
        if not self.board_subs:
            return
        msgs = self.board_messages()
        if only is None:
            # Only send when something changed (the app counts the break down itself), or every 30 seconds.
            sig = re.sub(r",b\d+,", ",b,", "\n".join(re.sub(r"^(~GK1\|.)\|\d+", r"\1", m) for m in msgs))
            if not force and sig == self.board_sig and time.time() - self.board_at < 30:
                return
            self.board_sig, self.board_at = sig, time.time()
        for cid in list(self.board_subs) if only is None else [only]:
            for m in msgs:
                self.chat(cid, m)

    def complete_race(self):
        """Announce and save the official result once, when the race session ends."""
        if self.race_done or self.cur_type != 3:
            return
        self.race_done = True
        self.send_board(force=True)
        rows = self.standings()
        if not self.pen_on or not rows:
            return
        self.say("OFFICIAL RESULT, penalty laps included:")
        for r in rows[:10]:
            self.say(r)
        d = os.path.join(os.path.dirname(os.path.dirname(LOG)), "results")
        os.makedirs(d, exist_ok=True)
        path = os.path.join(d, f"penalty_results_{datetime.now():%Y%m%d_%H%M%S}.txt")
        with open(path, "w", encoding="utf-8") as f:
            f.write("GridKeeper official result (laps driven - penalty laps)\n\n" + "\n".join(rows) + "\n")
        log(f"result saved: {path}")

    # ---- all-time records: fastest clean lap per track + layout + car, from any session.
    # Kept in server/records.json, so it survives restarts.
    def car_title(self, model): return self.car_names.get(model, model)

    def set_record(self, track, layout, car, ms, driver, date):
        """Returns True when this lap beats the stored one."""
        if not car or not 10000 <= ms <= 3600000:
            return False
        k = (track.lower(), (layout or "").lower(), car.lower())
        if k in self.records and self.records[k]["ms"] <= ms:
            return False
        self.records[k] = {"track": track, "layout": layout or "", "car": car, "ms": ms, "time": fmt_lap(ms), "driver": driver, "date": date}
        return True

    def save_records(self):
        with open(RECORDS + ".tmp", "w", encoding="utf-8") as f:
            json.dump([self.records[k] for k in sorted(self.records)], f, indent=2, ensure_ascii=False)
        os.replace(RECORDS + ".tmp", RECORDS)

    def init_records(self):
        try:
            with open(os.path.join(ROOT, "pack", "index.json"), encoding="utf-8-sig") as f:
                self.car_names = {c["id"]: c["name"] for c in json.load(f)["cars"]}
        except (OSError, ValueError, KeyError):
            pass
        if os.path.exists(RECORDS):
            try:
                with open(RECORDS, encoding="utf-8-sig") as f:
                    for r in json.load(f):
                        self.set_record(r["track"], r["layout"], r["car"], r["ms"], r["driver"], r["date"])
                log(f"records: {len(self.records)} loaded"); return
            except (OSError, ValueError, KeyError, TypeError) as e:
                log(f"records.json could not be read, kept as records.bad.json: {e}")
                os.replace(RECORDS, os.path.join(SERVER_DIR, "records.bad.json")); self.records = {}
        # First run: take the fastest clean laps from the server's saved session results.
        for p in glob.glob(os.path.join(SERVER_DIR, "results", "*.json")):
            try:
                day = datetime.fromtimestamp(os.path.getmtime(p)).strftime("%Y-%m-%d")
                with open(p, encoding="utf-8-sig") as f:
                    j = json.load(f)
                for l in j.get("Laps") or []:
                    if l["Cuts"] == 0:
                        self.set_record(j["TrackName"], j.get("TrackConfig"), l["CarModel"], l["LapTime"], l["DriverName"], day)
            except (OSError, ValueError, KeyError, TypeError) as e:
                log(f"records: skipped {os.path.basename(p)}: {e}")
        self.save_records()
        log(f"records: {len(self.records)} found in past results")

    def car_record(self, car):
        c = self.cars.get(car)
        return self.records.get((self.s["track"].lower(), (self.s.get("layout") or "").lower(), c["model"].lower())) if c else None

    def send_record(self, car):
        """For the leaderboard app: ~GK1|L|milliseconds (0 = none yet)|driver|car"""
        c = self.cars.get(car)
        if not c or car not in self.board_subs:
            return
        clean = lambda t: re.sub(r"[|~\x00-\x1f]", " ", t).strip()[:40]
        r = self.car_record(car) or {"ms": 0, "driver": ""}
        self.chat(car, f"~GK1|L|{r['ms']}|{clean(r['driver'])}|{clean(self.car_title(c['model']))}")

    def show_record(self, car, quiet=False):
        c, r = self.cars.get(car), self.car_record(car)
        if r:
            self.chat(car, f"All-time record, {self.car_title(c['model'])}: {fmt_lap(r['ms'])} by {r['driver']} ({r['date']})")
        elif not quiet:
            self.chat(car, f"No clean lap yet in the {self.car_title(c['model'])} on this track." if c else "Records are per car: type !record in the game.")

    def update_record(self, car, ms):
        c = self.cars.get(car)
        if not c:
            return
        old = self.car_record(car)
        if not self.set_record(self.s["track"], self.s.get("layout"), c["model"], ms, c["name"], f"{datetime.now():%Y-%m-%d}"):
            return
        self.save_records()
        was = f" (was {fmt_lap(old['ms'])} by {old['driver']})" if old else ""
        self.say(f"ALL-TIME RECORD, {self.car_title(c['model'])}: {fmt_lap(ms)} by {c['name']}{was}")
        for cid, o in list(self.cars.items()):
            if o["model"] == c["model"]:
                self.send_record(cid)

    # ---- session switching
    def switch_to(self, stype, by):
        target = self.type_to_index.get(stype)
        nm = SESSION_NAMES[stype]
        if target is None:
            self.chat(by, f"No {nm} session on this server."); return
        if self.cur_index < 0:
            self.chat(by, "Still reading the session list, try again in a second."); self.req_session(-1); return
        steps = (target - self.cur_index + self.session_count) % self.session_count
        if steps == 0:
            self.chat(by, f"Already in {nm}. Use !restart to restart it."); return
        self.say(f"Switching to {nm}..." if by < 0 else f"Admin {self.name(by)}: switching to {nm}...")
        for i in range(steps):
            self.later(1 + 3 * i, "next")
        self.switch_until = time.time() + 3 + 3 * steps

    def update_start_mode(self, now):
        if self.cur_index < 0:
            return
        if now < self.switch_until:  # a switch is still going through
            return
        if self.home_type and self.cur_type != self.home_type:
            self.switch_to(self.home_type, -1); return
        if not self.auto_race:
            self.race_at = None; return
        if self.cur_type == 3:
            # Everyone left: go back to the warm-up so people can join again.
            if self.cars:
                self.race_had_cars = True
            elif self.race_had_cars:
                self.race_had_cars = False; self.switch_to(1, -1)
            return
        if self.cur_type != 1 or not self.cars:
            self.race_at = None; return
        if self.race_at is None:
            self.race_at = now + self.warmup; self.race_warned = self.warmup <= 60
            self.say(f"Warm-up: the race starts in {self.warmup // 60} minute(s). Admins can type !race to start now.")
        elif now >= self.race_at:
            self.race_at = None; self.switch_to(3, -1)
        elif not self.race_warned and self.race_at - now <= 60:
            self.race_warned = True; self.say("The race starts in 1 minute.")

    def show_top(self, car):
        rows = sorted(self.best.values(), key=lambda r: r["ms"])[:5]
        if not rows:
            self.chat(car, "No clean laps yet."); return
        for i, r in enumerate(rows, 1):
            self.chat(car, f"{i}. {fmt_lap(r['ms'])}  {r['name']}")

    def command(self, car, text):
        parts = text.strip().split()
        cmd = parts[0].lower()
        arg = parts[1] if len(parts) > 1 else ""
        if cmd in ADMIN_CMDS and not self.is_admin(car):
            self.chat(car, "That command is for server admins only."); return
        log(f"cmd from {self.name(car)}: {text}")
        if cmd == "!board":
            if car >= 0:
                self.board_subs.add(car); self.send_record(car); self.send_board(only=car)
        elif cmd == "!help":
            self.chat(car, "Commands: !incidents  !top  !record  !standings  !break  !help")
            if self.is_admin(car):
                self.chat(car, "Admin: !practice  !hotlap  !qual  !race  !restart  !next")
                self.chat(car, f"Admin: !limit <n>  (race incident limit, 0 = off; now {self.limit})")
                self.chat(car, "Admin: !kick <name>   !penalty <name> <laps>  (use -1 to take a lap back)")
        elif cmd == "!incidents":
            c = self.cars.get(car)
            n = self.incidents.get(c["guid"], 0) if c else 0
            self.chat(car, f"Your race incidents: {n}/{self.limit}" if self.limit > 0 else "The race incident limit is off.")
        elif cmd == "!top":
            self.show_top(car)
        elif cmd == "!record":
            self.show_record(car)
        elif cmd in ("!standings", "!laps"):
            for r in self.standings()[:10] or ["No race laps yet."]:
                self.chat(car, r)
        elif cmd == "!break":
            self.start_break(car)
        elif cmd == "!penalty":
            try:
                n = int(parts[-1]) if len(parts) > 2 else 0
            except ValueError:
                n = 0
            if not n:
                self.chat(car, "Usage: !penalty <name> <laps>   e.g. !penalty Sam 1  or  !penalty Sam -1"); return
            if self.cur_type != 3 or self.race_done:
                self.chat(car, "Penalty laps only work during a race."); return
            q = " ".join(parts[1:-1])
            for cid in list(self.cars):
                self.entry(cid)
            if q.startswith("#") and q[1:].isdigit():
                hits = [e for e in [self.entry(int(q[1:]))] if e]
            else:
                hits = [e for e in self.race.values() if q.lower() in e["name"].lower()]
            if len(hits) != 1:
                self.chat(car, f"!penalty: {len(hits)} players match '{q}'. Be more specific."); return
            e = hits[0]; e["pen"] = max(0, e["pen"] + n)
            self.say(f"{e['name']}: penalty laps now {e['pen']}, set by {self.name(car)}. Score {e['laps'] - e['pen']}")
        elif cmd == "!practice":
            self.hotlap = self.auto_race = False; self.home_type = 1
            if self.cur_type == 1: self.say("Hotlap mode off: normal practice.")
            else: self.switch_to(1, car)
        elif cmd == "!hotlap":
            self.hotlap = True; self.auto_race = False; self.home_type = 1; self.best = {}
            if self.cur_type == 1: self.say("HOTLAP mode: clean laps only, fastest lap is announced. Type !top for the leaderboard.")
            else: self.switch_to(1, car)
        elif cmd in ("!qual", "!qualify"):
            self.hotlap = self.auto_race = False; self.home_type = 2; self.switch_to(2, car)
        elif cmd == "!race":
            self.hotlap = False; self.auto_race = self.mode == "Race"; self.home_type = 0; self.switch_to(3, car)
        elif cmd == "!restart":
            self.say(f"Admin {self.name(car)}: restarting this session..."); self.later(1, "restart")
        elif cmd == "!next":
            self.home_type = 0; self.auto_race = False
            self.say(f"Admin {self.name(car)}: skipping to the next session..."); self.later(1, "next")
        elif cmd == "!limit":
            if not arg.isdigit():
                self.chat(car, f"Usage: !limit <number>  (0 = off). Now: {self.limit}"); return
            self.limit = int(arg)
            try:
                s = load_settings(); s["raceIncidentLimit"] = self.limit
                with open(SETTINGS, "w", encoding="utf-8") as f:
                    json.dump(s, f, indent=4)
            except (OSError, ValueError):
                pass
            self.say("Race incident limit turned OFF." if self.limit == 0 else f"Race incident limit set to {self.limit}.")
        elif cmd == "!kick":
            q = " ".join(parts[1:])
            if q.startswith("#") and q[1:].isdigit():
                hits = [int(q[1:])] if int(q[1:]) in self.cars else []
            else:
                hits = [cid for cid, c in self.cars.items() if q and q.lower() in c["name"].lower()]
            if len(hits) != 1:
                self.chat(car, f"!kick: {len(hits)} players match '{q}'. Be more specific."); return
            self.say(f"{self.name(hits[0])} was kicked by {self.name(car)}.")
            self.later(1, "kick", hits[0])
        else:
            self.chat(car, f"Unknown command {cmd} - type !help")

    # ---- incoming
    def handle(self, data):
        r = Reader(data)
        t = r.u8()
        if t in (NEW_SESSION, SESSION_INFO):
            r.u8()
            idx, cur_idx, count = r.u8(), r.u8(), r.u8()
            r.ws(); r.s(); r.s()
            name, stype = r.s(), r.u8()
            if t == NEW_SESSION:
                self.complete_race()      # still the old session here
            if count > 0:
                self.session_count = count
            self.type_to_index[stype] = idx
            if idx == cur_idx:
                self.cur_index, self.cur_type, self.cur_name = idx, stype, name
                if stype == 3:
                    for _ in range(8): r.u8()      # time, laps, wait time, temperatures
                    r.s()                          # weather
                    ms = struct.unpack("<i", bytes(r.u8() for _ in range(4)))[0]
                    self.race_start = time.time() - ms / 1000      # ms is negative until the green light
            if t == NEW_SESSION:
                log(f"new session: {idx} {name} (type {stype})")
                self.incidents, self.last_incident = {}, {}
                self.race_had_cars = False
                self.race, self.race_done, self.break_stage = {}, False, 0
                self.send(bytes([REALTIME_POS]) + struct.pack("<H", 1000 if self.break_on and stype == 3 else 0))
                if stype == 3 and self.break_on:
                    self.later(8, "say", f"FORCED BREAK: {self.s['breakMinutes']} minutes, you choose when. Start it between minute {self.s['breakFirst']} and {self.break_to // 60}: park in the pits and type !break.")
                if stype == 3 and self.pen_on:
                    self.later(6, "say", f"PENALTY LAPS ON: off track +{self.s['penOffTrack']}, car contact +{self.s['penCarHit']}, wall +{self.s['penWallHit']}{', x2 or x3 for hard hits' if self.s.get('penBySpeed') else ''}. Score = laps driven - penalties. !standings shows it.")
                if stype == 3 and self.limit > 0:
                    self.later(5, "say", f"RACE: incident limit is {self.limit} (car contact, wall hits, track cuts). Reach it and you are out. !incidents shows yours.")
                elif stype == 1 and self.hotlap:
                    self.later(5, "say", "HOTLAP mode: clean laps only, fastest lap is announced. Type !top for the leaderboard.")
        elif t in (NEW_CONNECTION, CONNECTION_CLOSED):
            name, guid, cid, model = r.ws(), r.ws(), r.u8(), r.s()
            self.board_subs.discard(cid)
            if t == NEW_CONNECTION:
                self.cars[cid] = {"name": name, "guid": guid, "model": model}
                log(f"connect: car {cid} {name} {guid}")
            else:
                self.cars.pop(cid, None); self.speeds.pop(cid, None)
                log(f"disconnect: car {cid} {name}")
        elif t == CAR_INFO:
            cid, connected = r.u8(), r.u8()
            model = r.ws(); r.ws(); name = r.ws(); r.ws(); guid = r.ws()
            if connected:
                self.cars[cid] = {"name": name, "guid": guid, "model": model}
        elif t == CLIENT_LOADED:
            cid = r.u8()
            c = self.cars.get(cid)
            if not c:
                self.req_car(cid); return
            if self.cur_type == 3 and self.limit > 0 and self.incidents.get(c["guid"], 0) >= self.limit:
                self.chat(cid, "You already hit the incident limit this race. Wait for the next session.")
                self.later(3, "kick", cid); return
            self.chat(cid, "Welcome to GridKeeper! Type !help for server commands.")
            self.show_record(cid, quiet=True)
            if self.cur_type == 1 and self.hotlap:
                self.chat(cid, "HOTLAP mode: clean laps only. Type !top for the leaderboard.")
            if self.race_at:
                self.chat(cid, f"Warm-up: the race starts in about {max(0, int(self.race_at - time.time()))} seconds.")
            if self.cur_type == 3 and self.limit > 0:
                self.chat(cid, f"Race incident limit: {self.limit}.")
        elif t == CHAT:
            cid, msg = r.u8(), r.ws()
            if not msg.startswith("!"):
                return
            if cid not in self.cars:
                self.req_car(cid); self.chat(cid, "One sec, the server is still loading your info. Try again."); return
            self.command(cid, msg)
        elif t == LAP_COMPLETED:
            cid, ms, cuts = r.u8(), r.u32(), r.u8()
            if cuts == 0:
                try:
                    self.update_record(cid, ms)
                except OSError as e:
                    log(f"record error: {e}")
            if self.cur_type == 3 and not self.race_done:
                e = self.entry(cid)
                if e:
                    e["laps"] += 1; e["last"] = time.time()
                    if e["brk"]: self.stop_break(e, "finished a lap during the break")
            if cuts > 0:
                if self.cur_type == 3:
                    self.add_penalty(cid, f"off track x{cuts}", cuts * int(self.s["penOffTrack"]))
                    self.add_incident(cid, f"{cuts} track cut(s)", cuts)
                elif self.cur_type == 1 and self.hotlap:
                    self.chat(cid, f"Lap invalid ({cuts} cut(s)): {fmt_lap(ms)}")
                return
            if self.cur_type == 1 and self.hotlap and ms > 0:
                c = self.cars.get(cid)
                if not c:
                    return
                prev = self.best.get(c["guid"])
                if not prev or ms < prev["ms"]:
                    fastest = min((b["ms"] for b in self.best.values()), default=None)
                    self.best[c["guid"]] = {"name": c["name"], "ms": ms, "model": c["model"]}
                    if fastest is None or ms < fastest:
                        self.say(f"FASTEST LAP: {c['name']}  {fmt_lap(ms)}")
                    else:
                        self.chat(cid, f"New personal best: {fmt_lap(ms)}")
        elif t == CLIENT_EVENT:
            ev, cid = r.u8(), r.u8()
            other = r.u8() if ev == CE_COLLISION_WITH_CAR else -1
            speed = r.f32()
            if self.cur_type != 3 or speed < 5:
                return
            if self.pen_on and speed >= int(self.s["penMinSpeed"]) and self.debounced(cid, "|pen"):
                if ev == CE_COLLISION_WITH_CAR:
                    self.add_penalty(cid, f"contact with {self.name(other)} at {int(speed)} km/h", self.hit_laps(self.s["penCarHit"], speed))
                else:
                    self.add_penalty(cid, f"hit a wall/barrier at {int(speed)} km/h", self.hit_laps(self.s["penWallHit"], speed))
            if not self.debounced(cid):
                return
            if ev == CE_COLLISION_WITH_CAR:
                self.add_incident(cid, f"contact with {self.name(other)}")
            else:
                self.add_incident(cid, "hit a wall/barrier")
        elif t == CAR_UPDATE:
            cid = r.u8()
            for _ in range(3): r.f32()
            kmh = 3.6 * math.sqrt(sum(r.f32() ** 2 for _ in range(3)))
            self.speeds[cid] = kmh
            e = self.race.get(self.cars.get(cid, {}).get("guid"))
            if not e or not e["brk"]:
                return
            if kmh <= 10: e["moved"] = None
            elif not e["moved"]:
                e["moved"] = time.time()
                self.chat(cid, f"You are on a break ({self.break_text(e)}). Stop within 10 seconds or it is cancelled.")
            elif time.time() - e["moved"] >= 10: self.stop_break(e, "drove off early")
        elif t == PANEL_COMMAND:
            txt = r.ws().strip()
            if txt.startswith("!"):
                self.command(-1, txt)
            elif txt:
                self.say(f"[Host] {txt}")
        elif t == ERROR_MSG:
            log(f"server error: {r.ws()}")
        elif t == END_SESSION:
            log("session ended"); self.complete_race()

    def server_alive(self):
        if not self.server_pid:
            return True
        try:
            os.kill(self.server_pid, 0)
            return True
        except OSError:
            return False

    def run(self):
        log(f"plugin started (listen {self.sock.getsockname()[1]}, server {self.server[1]}, limit {self.limit}, admins {len(self.admins)}, mode {self.mode})")
        try:
            self.init_records()
        except OSError as e:
            log(f"records error: {e}")
        self.req_session(-1)
        for i in range(3):
            self.req_session(i)
        for i in range(int(self.s.get("maxClients", 12))):
            self.req_car(i)
        last_check = last_state = last_break = 0
        while True:
            now = time.time()
            if now - last_check >= 2:
                last_check = now
                if not self.server_alive():
                    log("server stopped, plugin exiting"); break
            if now - last_state >= 2:
                last_state = now; self.write_state(); self.send_board()
            if now - last_break >= 1:
                last_break = now; self.update_breaks(now)
            self.update_start_mode(now)
            due = [p for p in self.pending if p[0] <= now]
            self.pending = [p for p in self.pending if p[0] > now]
            for _, kind, arg in due:
                if kind == "next": self.simple(NEXT_SESSION)
                elif kind == "restart": self.simple(RESTART_SESSION)
                elif kind == "kick": self.kick(arg)
                elif kind == "say": self.say(arg)
            try:
                data, _ = self.sock.recvfrom(4096)
            except (socket.timeout, ConnectionResetError, OSError):
                continue
            try:
                self.handle(data)
            except Exception as e:  # never let one bad packet kill the plugin
                log(f"packet error (type {data[0] if data else '?'}): {e}")
        try:
            os.remove(STATE)
        except OSError:
            pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--server-pid", type=int, default=0)
    a = ap.parse_args()
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    open(LOG, "w").close()
    Plugin(a.server_pid).run()


if __name__ == "__main__":
    sys.exit(main())
