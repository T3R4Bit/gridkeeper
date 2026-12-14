#!/usr/bin/env python3
"""GridKeeper chat-command + race-incident plugin for the Kunos acServer (UDP plugin protocol).

Linux port of app/scripts/plugin.ps1 - same commands, same behaviour, same state file.
Started by `gridkeeper start` / `gridkeeper run`; exits when the server process exits.
"""
import argparse
import json
import os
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

# protocol ids
NEW_SESSION, NEW_CONNECTION, CONNECTION_CLOSED, CAR_INFO = 50, 51, 52, 54
END_SESSION, CHAT, CLIENT_LOADED, SESSION_INFO, ERROR_MSG = 55, 57, 58, 59, 60
LAP_COMPLETED, CLIENT_EVENT = 73, 130
CE_COLLISION_WITH_CAR, CE_COLLISION_WITH_ENV = 10, 11
GET_CAR_INFO, SEND_CHAT, BROADCAST_CHAT, GET_SESSION_INFO = 201, 202, 203, 204
KICK_USER, NEXT_SESSION, RESTART_SESSION = 206, 207, 208
PANEL_COMMAND = 250  # not part of the AC protocol: sent by `gridkeeper session/say/...` (localhost only)

SESSION_NAMES = {0: "Booking", 1: "Practice", 2: "Qualify", 3: "Race"}
ADMIN_CMDS = {"!practice", "!hotlap", "!qual", "!qualify", "!race", "!restart", "!next", "!limit", "!kick"}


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


class Plugin:
    def __init__(self, server_pid):
        self.s = load_settings()
        self.server_pid = server_pid
        self.cars = {}           # car id -> {name, guid, model}
        self.incidents = {}      # guid -> count
        self.last_incident = {}  # guid -> time
        self.best = {}           # guid -> {name, ms, model}
        self.hotlap = False
        self.cur_index, self.cur_type, self.cur_name = -1, -1, ""
        self.session_count = 3
        self.type_to_index = {1: 0, 2: 1, 3: 2}
        self.pending = []        # (time, kind, arg)
        self.limit = int(self.s.get("raceIncidentLimit", 10))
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
            players.append({"car": cid, "name": c["name"], "model": c["model"],
                            "incidents": self.incidents.get(c["guid"], 0), "best": fmt_lap(b["ms"]) if b else ""})
        st = {"updated": datetime.now().astimezone().isoformat(), "sessionIndex": self.cur_index,
              "sessionType": self.cur_type, "sessionName": self.cur_name, "hotlap": self.hotlap,
              "limit": self.limit, "players": players}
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

    def debounced(self, car):
        c = self.cars.get(car)
        if not c:
            return False
        now = time.time()
        if now - self.last_incident.get(c["guid"], 0) < 3:
            return False
        self.last_incident[c["guid"]] = now
        return True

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
        self.say(f"Admin {self.name(by)}: switching to {nm}...")
        for i in range(steps):
            self.later(1 + 3 * i, "next")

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
        if cmd == "!help":
            self.chat(car, "Commands: !incidents  !top  !help")
            if self.is_admin(car):
                self.chat(car, "Admin: !practice  !hotlap  !qual  !race  !restart  !next")
                self.chat(car, f"Admin: !limit <n>  (race incident limit, 0 = off; now {self.limit})")
                self.chat(car, "Admin: !kick <name>")
        elif cmd == "!incidents":
            c = self.cars.get(car)
            n = self.incidents.get(c["guid"], 0) if c else 0
            self.chat(car, f"Your race incidents: {n}/{self.limit}" if self.limit > 0 else "The race incident limit is off.")
        elif cmd == "!top":
            self.show_top(car)
        elif cmd == "!practice":
            self.hotlap = False
            if self.cur_type == 1: self.say("Hotlap mode off: normal practice.")
            else: self.switch_to(1, car)
        elif cmd == "!hotlap":
            self.hotlap = True; self.best = {}
            if self.cur_type == 1: self.say("HOTLAP mode: clean laps only, fastest lap is announced. Type !top for the leaderboard.")
            else: self.switch_to(1, car)
        elif cmd in ("!qual", "!qualify"):
            self.hotlap = False; self.switch_to(2, car)
        elif cmd == "!race":
            self.hotlap = False; self.switch_to(3, car)
        elif cmd == "!restart":
            self.say(f"Admin {self.name(car)}: restarting this session..."); self.later(1, "restart")
        elif cmd == "!next":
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
            if count > 0:
                self.session_count = count
            self.type_to_index[stype] = idx
            if idx == cur_idx:
                self.cur_index, self.cur_type, self.cur_name = idx, stype, name
            if t == NEW_SESSION:
                log(f"new session: {idx} {name} (type {stype})")
                self.incidents, self.last_incident = {}, {}
                if stype == 3 and self.limit > 0:
                    self.later(5, "say", f"RACE: incident limit is {self.limit} (car contact, wall hits, track cuts). Reach it and you are out. !incidents shows yours.")
                elif stype == 1 and self.hotlap:
                    self.later(5, "say", "HOTLAP mode: clean laps only, fastest lap is announced. Type !top for the leaderboard.")
        elif t in (NEW_CONNECTION, CONNECTION_CLOSED):
            name, guid, cid, model = r.ws(), r.ws(), r.u8(), r.s()
            if t == NEW_CONNECTION:
                self.cars[cid] = {"name": name, "guid": guid, "model": model}
                log(f"connect: car {cid} {name} {guid}")
            else:
                self.cars.pop(cid, None)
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
            self.chat(cid, "Welcome! Type !help for server commands.")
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
            if cuts > 0:
                if self.cur_type == 3:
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
            if self.cur_type != 3 or speed < 5 or not self.debounced(cid):
                return
            if ev == CE_COLLISION_WITH_CAR:
                self.add_incident(cid, f"contact with {self.name(other)}")
            else:
                self.add_incident(cid, "hit a wall/barrier")
        elif t == PANEL_COMMAND:
            txt = r.ws().strip()
            if txt.startswith("!"):
                self.command(-1, txt)
            elif txt:
                self.say(f"[Host] {txt}")
        elif t == ERROR_MSG:
            log(f"server error: {r.ws()}")
        elif t == END_SESSION:
            log("session ended")

    def server_alive(self):
        if not self.server_pid:
            return True
        try:
            os.kill(self.server_pid, 0)
            return True
        except OSError:
            return False

    def run(self):
        log(f"plugin started (listen {self.sock.getsockname()[1]}, server {self.server[1]}, limit {self.limit}, admins {len(self.admins)})")
        self.req_session(-1)
        for i in range(3):
            self.req_session(i)
        for i in range(int(self.s.get("maxClients", 12))):
            self.req_car(i)
        last_check = last_state = 0
        while True:
            now = time.time()
            if now - last_check >= 2:
                last_check = now
                if not self.server_alive():
                    log("server stopped, plugin exiting"); break
            if now - last_state >= 2:
                last_state = now; self.write_state()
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
