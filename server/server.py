#!/usr/bin/env python3
"""Lenovo Kontrol - ana bilgisayar sunucusu.

Ek kütüphane gerektirmez (yalnızca Python 3.9+ standart kütüphanesi).

    python3 server.py                 # varsayılan: 0.0.0.0:8765
    python3 server.py --port 9000

İlk çalıştırmada aynı klasöre config.json yazılır:
  agent_token : ajanların sunucuya bağlanırken kullandığı gizli anahtar
  admin_user / admin_password : panel girişi
"""
import argparse
import base64
import re
import hmac
import io
import json
import os
import secrets
import sqlite3
import threading
import time
import zipfile
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

BASE = os.path.dirname(os.path.abspath(__file__))
AGENT_DIR = os.path.join(os.path.dirname(BASE), "agent")
STATIC_DIR = os.path.join(BASE, "static")
DATA_DIR = BASE                 # --data ile değiştirilebilir (config.json ve veritabanı burada durur)

REPORT_INTERVAL = 30          # ajan kaç saniyede bir rapor gönderir
OFFLINE_AFTER = 100           # bu kadar saniye ses gelmezse "kapalı" say
BATTERY_LOG_EVERY = 300       # yüzde değişmese de en geç 5 dakikada bir kaydet
MAX_BODY = 4 * 1024 * 1024
AGENT_FILES = ["agent.ps1", "run.ps1", "tracker.vbs", "install.ps1", "uninstall.ps1",
               "KUR.bat", "KALDIR.bat"]

PC_ID_RE = re.compile(r"^[A-Za-z0-9_.{}\-]{1,80}$")

COMMAND_TYPES = {
    "refresh", "start_tv", "restart_tv", "start_uv", "restart_uv",
    "kill", "run", "message", "lock", "restart", "shutdown", "cancel_shutdown", "update",
}


# --------------------------------------------------------------------------- config

def load_config(config_path):
    if os.path.exists(config_path):
        with open(config_path, encoding="utf-8") as f:
            cfg = json.load(f)
    else:
        cfg = {}
    changed = False
    defaults = {
        "agent_token": secrets.token_urlsafe(24),
        "admin_user": "admin",
        "admin_password": secrets.token_urlsafe(9),
        "public_url": "",
    }
    for k, v in defaults.items():
        if not cfg.get(k) and k != "public_url":
            cfg[k] = v
            changed = True
        cfg.setdefault(k, v)
    if changed:
        with open(config_path, "w", encoding="utf-8") as f:
            json.dump(cfg, f, indent=2, ensure_ascii=False)
        try:
            os.chmod(config_path, 0o600)
        except OSError:
            pass
    return cfg


# --------------------------------------------------------------------------- database

SCHEMA = """
CREATE TABLE IF NOT EXISTS pcs (
    id TEXT PRIMARY KEY,
    hostname TEXT,
    alias TEXT DEFAULT '',
    note TEXT DEFAULT '',
    tv_id_manual TEXT DEFAULT '',
    uv_id_manual TEXT DEFAULT '',
    first_seen REAL,
    last_seen REAL,
    boot_time TEXT DEFAULT '',
    state TEXT DEFAULT '{}'
);
CREATE TABLE IF NOT EXISTS battery_log (
    pc_id TEXT, ts REAL, percent INTEGER, charging INTEGER, plugged INTEGER
);
CREATE INDEX IF NOT EXISTS ix_batt ON battery_log(pc_id, ts);
CREATE TABLE IF NOT EXISTS usage (
    pc_id TEXT, day TEXT, app TEXT, seconds REAL DEFAULT 0,
    PRIMARY KEY (pc_id, day, app)
);
CREATE TABLE IF NOT EXISTS activity (
    pc_id TEXT, day TEXT,
    active REAL DEFAULT 0, idle REAL DEFAULT 0,
    first_ts REAL, last_ts REAL,
    PRIMARY KEY (pc_id, day)
);
CREATE TABLE IF NOT EXISTS events (
    pc_id TEXT, ts REAL, kind TEXT, detail TEXT
);
CREATE INDEX IF NOT EXISTS ix_events ON events(pc_id, ts);
CREATE TABLE IF NOT EXISTS commands (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    pc_id TEXT, created REAL, type TEXT, args TEXT,
    status TEXT DEFAULT 'pending', result TEXT DEFAULT '', done_ts REAL
);
CREATE INDEX IF NOT EXISTS ix_cmd ON commands(pc_id, status);
CREATE TABLE IF NOT EXISTS batches (
    pc_id TEXT, batch TEXT, ts REAL, PRIMARY KEY (pc_id, batch)
);
"""


class DB:
    def __init__(self, path):
        self.conn = sqlite3.connect(path, check_same_thread=False)
        self.conn.row_factory = sqlite3.Row
        self.conn.execute("PRAGMA journal_mode=WAL")
        self.conn.executescript(SCHEMA)
        self.lock = threading.Lock()

    def q(self, sql, args=()):
        with self.lock:
            return [dict(r) for r in self.conn.execute(sql, args).fetchall()]

    def one(self, sql, args=()):
        rows = self.q(sql, args)
        return rows[0] if rows else None

    def run(self, fn):
        """fn(conn) tek bir işlem içinde çalışır."""
        with self.lock:
            try:
                res = fn(self.conn)
                self.conn.commit()
                return res
            except Exception:
                self.conn.rollback()
                raise

    def prune(self):
        now = time.time()

        def work(c):
            c.execute("DELETE FROM battery_log WHERE ts < ?", (now - 90 * 86400,))
            c.execute("DELETE FROM events WHERE ts < ?", (now - 180 * 86400,))
            c.execute("DELETE FROM batches WHERE ts < ?", (now - 7 * 86400,))
            c.execute("DELETE FROM commands WHERE created < ? AND status != 'pending'",
                      (now - 30 * 86400,))
            cutoff = (datetime.now() - timedelta(days=400)).strftime("%Y-%m-%d")
            c.execute("DELETE FROM usage WHERE day < ?", (cutoff,))
            c.execute("DELETE FROM activity WHERE day < ?", (cutoff,))
        self.run(work)


# --------------------------------------------------------------------------- agent report

def _num(v):
    """Ajandan gelen sayısal alanı sayıya çevirir; sayı değilse None."""
    if isinstance(v, bool) or v is None:
        return None
    try:
        f = float(v)
    except (TypeError, ValueError):
        return None
    if f != f or f in (float("inf"), float("-inf")):
        return None
    return int(f) if f.is_integer() else round(f, 2)


NUMERIC_FIELDS = {
    "system": ("cores", "ram_total_mb", "uptime_s"),
    "perf": ("cpu", "ram_used_mb", "ram_pct"),
    "battery": ("percent", "runtime_min", "count", "remaining_mwh", "charge_rate_mw", "discharge_rate_mw",
                "voltage_mv", "design_mwh", "full_mwh", "health_pct", "cycles"),
    "active": ("idle_s",),
}


def sanitize_report(data):
    """Panelde gösterilen sayısal alanları gerçekten sayı yapar (sahte ajan HTML/JS sokamasın)."""
    for sec, keys in NUMERIC_FIELDS.items():
        d = data.get(sec)
        if isinstance(d, dict):
            for k in keys:
                if k in d:
                    d[k] = _num(d[k])
        elif d is not None:
            data[sec] = {}
    sysinfo = data.get("system")
    if isinstance(sysinfo, dict):
        sysinfo["disks"] = [{"drive": str(x.get("drive") or "")[:8], "size_gb": _num(x.get("size_gb")),
                             "free_gb": _num(x.get("free_gb"))}
                            for x in (sysinfo.get("disks") or []) if isinstance(x, dict)][:26]
    for lst, keys in (("processes", ("pid", "cpu", "mem_mb", "session")), ("windows", ("pid",))):
        items = data.get(lst)
        if not isinstance(items, list):
            data[lst] = []
            continue
        data[lst] = [x for x in items if isinstance(x, dict)][:400]
        for x in data[lst]:
            for k in keys:
                if k in x:
                    x[k] = _num(x[k])
    data["tracker_seen"] = _num(data.get("tracker_seen"))


def ingest_report(db, data):
    pc_id = str(data.get("id") or "").strip()
    if not PC_ID_RE.match(pc_id):
        raise ValueError("geçersiz id")
    sanitize_report(data)
    now = time.time()
    hostname = str(data.get("hostname") or "")[:80]
    system = data.get("system") or {}
    battery = data.get("battery") or {}
    boot_time = str(system.get("boot_time") or "")

    # Kalıcı olarak saklamaya gerek olmayan, sadece "son durum" olan veriler.
    state = {k: data.get(k) for k in (
        "agent_version", "system", "perf", "battery", "remote", "processes",
        "windows", "active", "tracker_seen")}
    state["received"] = now

    def work(c):
        row = c.execute("SELECT last_seen, boot_time FROM pcs WHERE id=?", (pc_id,)).fetchone()
        if row is None:
            c.execute("INSERT INTO pcs (id, hostname, first_seen, last_seen, boot_time, state)"
                      " VALUES (?,?,?,?,?,?)",
                      (pc_id, hostname, now, now, boot_time, json.dumps(state, ensure_ascii=False)))
            c.execute("INSERT INTO events VALUES (?,?,?,?)", (pc_id, now, "new", "İlk kez bağlandı"))
        else:
            gap = now - (row["last_seen"] or now)
            if boot_time and boot_time != row["boot_time"]:
                c.execute("INSERT INTO events VALUES (?,?,?,?)",
                          (pc_id, now, "boot", f"Bilgisayar açıldı ({boot_time})"))
            elif gap > OFFLINE_AFTER:
                c.execute("INSERT INTO events VALUES (?,?,?,?)",
                          (pc_id, now, "online", f"Yeniden bağlandı ({int(gap // 60)} dk sessizlik)"))
            c.execute("UPDATE pcs SET hostname=?, last_seen=?, boot_time=?, state=? WHERE id=?",
                      (hostname, now, boot_time or row["boot_time"],
                       json.dumps(state, ensure_ascii=False), pc_id))

        # Batarya geçmişi: değişince ya da 5 dakikada bir.
        if battery.get("present") and battery.get("percent") is not None:
            last = c.execute("SELECT ts, percent, charging, plugged FROM battery_log WHERE pc_id=?"
                             " ORDER BY ts DESC LIMIT 1", (pc_id,)).fetchone()
            pct = int(battery.get("percent") or 0)
            chg = 1 if battery.get("charging") else 0
            plg = 1 if battery.get("plugged") else 0
            if (last is None or now - last["ts"] >= BATTERY_LOG_EVERY or last["percent"] != pct
                    or last["charging"] != chg or last["plugged"] != plg):
                c.execute("INSERT INTO battery_log VALUES (?,?,?,?,?)", (pc_id, now, pct, chg, plg))

        # Kullanım verisi: aynı paket iki kez gelirse ikinciyi yok say.
        for b in data.get("usage_batches") or []:
            bid = str(b.get("batch") or "")[:120]
            if not bid:
                continue
            if c.execute("SELECT 1 FROM batches WHERE pc_id=? AND batch=?", (pc_id, bid)).fetchone():
                continue
            c.execute("INSERT INTO batches VALUES (?,?,?)", (pc_id, bid, now))
            for day, d in (b.get("days") or {}).items():
                day = str(day)[:10]
                for app, secs in (d.get("apps") or {}).items():
                    secs = float(secs or 0)
                    if secs <= 0:
                        continue
                    c.execute("INSERT INTO usage VALUES (?,?,?,?) ON CONFLICT(pc_id, day, app)"
                              " DO UPDATE SET seconds = seconds + excluded.seconds",
                              (pc_id, day, str(app)[:120], secs))
                act = float(d.get("active") or 0)
                idle = float(d.get("idle") or 0)
                first = d.get("first")
                lastt = d.get("last")
                c.execute(
                    "INSERT INTO activity VALUES (?,?,?,?,?,?) ON CONFLICT(pc_id, day) DO UPDATE SET"
                    " active = active + excluded.active, idle = idle + excluded.idle,"
                    " first_ts = MIN(COALESCE(first_ts, excluded.first_ts), COALESCE(excluded.first_ts, first_ts)),"
                    " last_ts = MAX(COALESCE(last_ts, excluded.last_ts), COALESCE(excluded.last_ts, last_ts))",
                    (pc_id, day, act, idle, first, lastt))

        # Komut sonuçları
        for r in data.get("results") or []:
            try:
                cid = int(r.get("id"))
            except (TypeError, ValueError):
                continue
            status = "done" if r.get("ok") else "failed"
            c.execute("UPDATE commands SET status=?, result=?, done_ts=? WHERE id=? AND pc_id=?",
                      (status, str(r.get("output") or "")[:4000], now, cid, pc_id))

        # Bekleyen komutları teslim et
        cmds = c.execute("SELECT id, type, args FROM commands WHERE pc_id=? AND status='pending'"
                         " ORDER BY id", (pc_id,)).fetchall()
        out = []
        for cm in cmds:
            out.append({"id": cm["id"], "type": cm["type"], "args": json.loads(cm["args"] or "{}")})
            c.execute("UPDATE commands SET status='sent' WHERE id=?", (cm["id"],))
        return out

    commands = db.run(work)
    return {"ok": True, "commands": commands, "interval": REPORT_INTERVAL, "server_time": now}


# --------------------------------------------------------------------------- panel queries

def pc_summary(row, now):
    st = json.loads(row.get("state") or "{}")
    system = st.get("system") or {}
    perf = st.get("perf") or {}
    batt = st.get("battery") or {}
    remote = st.get("remote") or {}
    active = st.get("active") or {}
    tv = remote.get("teamviewer") or {}
    uv = remote.get("ultraviewer") or {}
    return {
        "id": row["id"],
        "hostname": row["hostname"],
        "alias": row["alias"],
        "note": row["note"],
        "online": (now - (row["last_seen"] or 0)) < OFFLINE_AFTER,
        "last_seen": row["last_seen"],
        "user": system.get("user") or "",
        "model": system.get("model") or "",
        "ip": system.get("ip") or "",
        "uptime_s": system.get("uptime_s"),
        "cpu": perf.get("cpu"),
        "ram_pct": perf.get("ram_pct"),
        "battery": batt,
        "tv": {**tv, "id": row["tv_id_manual"] or tv.get("id") or ""},
        "uv": {**uv, "id": row["uv_id_manual"] or uv.get("id") or ""},
        "active": active,
        "agent_version": st.get("agent_version"),
        "tracker_ok": bool(st.get("tracker_seen")) and (now - float(st.get("tracker_seen") or 0)) < 120,
    }


def overview(db):
    now = time.time()
    today = datetime.now().strftime("%Y-%m-%d")
    rows = db.q("SELECT * FROM pcs")
    act = {r["pc_id"]: r for r in db.q("SELECT * FROM activity WHERE day=?", (today,))}
    pcs = []
    for r in rows:
        s = pc_summary(r, now)
        a = act.get(r["id"]) or {}
        s["today_active"] = a.get("active") or 0
        s["today_idle"] = a.get("idle") or 0
        pcs.append(s)
    pcs.sort(key=lambda p: ((p["alias"] or p["hostname"] or "").lower()))
    top = db.q("SELECT app, SUM(seconds) AS seconds, COUNT(DISTINCT pc_id) AS pcs FROM usage"
               " WHERE day=? GROUP BY app ORDER BY seconds DESC LIMIT 15", (today,))
    pending = db.q("SELECT pc_id, COUNT(*) AS n FROM commands WHERE status IN ('pending','sent')"
                   " GROUP BY pc_id")
    return {"pcs": pcs, "top_apps": top, "today": today, "server_time": now,
            "pending": {p["pc_id"]: p["n"] for p in pending}}


def pc_detail(db, pc_id):
    row = db.one("SELECT * FROM pcs WHERE id=?", (pc_id,))
    if not row:
        return None
    now = time.time()
    st = json.loads(row.get("state") or "{}")
    res = pc_summary(row, now)
    res.update({
        "tv_id_manual": row["tv_id_manual"],
        "uv_id_manual": row["uv_id_manual"],
        "first_seen": row["first_seen"],
        "system": st.get("system") or {},
        "perf": st.get("perf") or {},
        "remote": st.get("remote") or {},
        "processes": st.get("processes") or [],
        "windows": st.get("windows") or [],
        "events": db.q("SELECT ts, kind, detail FROM events WHERE pc_id=? ORDER BY ts DESC LIMIT 60",
                       (pc_id,)),
        "commands": db.q("SELECT id, created, type, args, status, result, done_ts FROM commands"
                         " WHERE pc_id=? ORDER BY id DESC LIMIT 40", (pc_id,)),
        "activity": db.q("SELECT day, active, idle, first_ts, last_ts FROM activity WHERE pc_id=?"
                         " ORDER BY day DESC LIMIT 31", (pc_id,)),
    })
    return res


def usage_query(db, pc_id, day_from, day_to):
    args = [day_from, day_to]
    where = "day BETWEEN ? AND ?"
    if pc_id:
        where += " AND pc_id=?"
        args.append(pc_id)
    apps = db.q(f"SELECT app, SUM(seconds) AS seconds, COUNT(DISTINCT pc_id) AS pcs FROM usage"
                f" WHERE {where} GROUP BY app ORDER BY seconds DESC LIMIT 200", args)
    days = db.q(f"SELECT day, SUM(active) AS active, SUM(idle) AS idle FROM activity WHERE {where}"
                f" GROUP BY day ORDER BY day", args)
    where_a = "a.day BETWEEN ? AND ?" + (" AND a.pc_id=?" if pc_id else "")
    per_pc = db.q(f"SELECT a.pc_id, p.hostname, p.alias, SUM(a.active) AS active, SUM(a.idle) AS idle"
                  f" FROM activity a LEFT JOIN pcs p ON p.id = a.pc_id WHERE {where_a}"
                  f" GROUP BY a.pc_id ORDER BY active DESC", args)
    return {"apps": apps, "days": days, "per_pc": per_pc}


def battery_query(db, pc_id, hours):
    since = time.time() - hours * 3600
    return db.q("SELECT ts, percent, charging, plugged FROM battery_log WHERE pc_id=? AND ts>=?"
                " ORDER BY ts", (pc_id, since))


def add_commands(db, ids, ctype, args):
    if ctype not in COMMAND_TYPES:
        raise ValueError("bilinmeyen komut: " + ctype)
    now = time.time()

    def work(c):
        n = 0
        for pid in ids:
            if c.execute("SELECT 1 FROM pcs WHERE id=?", (pid,)).fetchone():
                c.execute("INSERT INTO commands (pc_id, created, type, args) VALUES (?,?,?,?)",
                          (pid, now, ctype, json.dumps(args or {}, ensure_ascii=False)))
                n += 1
        return n
    return db.run(work)


def build_agent_zip(cfg, server_url):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for name in AGENT_FILES:
            p = os.path.join(AGENT_DIR, name)
            if os.path.exists(p):
                z.write(p, "LenovoKontrol/" + name)
        z.writestr("LenovoKontrol/config.json", json.dumps({
            "server": server_url.rstrip("/"),
            "token": cfg["agent_token"],
        }, indent=2))
    return buf.getvalue()


# --------------------------------------------------------------------------- http

class Handler(BaseHTTPRequestHandler):
    server_version = "LenovoKontrol/1.0"
    db: DB = None
    cfg: dict = None

    def log_message(self, fmt, *args):
        if os.environ.get("LK_DEBUG"):
            super().log_message(fmt, *args)

    # ---- helpers
    def send_json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def send_bytes(self, data, ctype, extra=None):
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def read_json(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0:
            return {}
        if n > MAX_BODY:
            raise ValueError("istek çok büyük")
        raw = self.rfile.read(n)
        if raw[:3] == b"\xef\xbb\xbf":
            raw = raw[3:]
        return json.loads(raw.decode("utf-8"))

    def admin_ok(self):
        h = self.headers.get("Authorization") or ""
        if h.startswith("Basic "):
            try:
                user, _, pw = base64.b64decode(h[6:]).decode("utf-8").partition(":")
            except Exception:
                return False
            return (hmac.compare_digest(user, self.cfg["admin_user"])
                    and hmac.compare_digest(pw, self.cfg["admin_password"]))
        return False

    def need_admin(self):
        if self.admin_ok():
            return True
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="Lenovo Kontrol", charset="UTF-8"')
        self.send_header("Content-Length", "0")
        self.end_headers()
        return False

    def agent_ok(self):
        tok = self.headers.get("X-Agent-Token") or ""
        if hmac.compare_digest(tok, self.cfg["agent_token"]):
            return True
        self.send_json({"ok": False, "error": "yetkisiz"}, 401)
        return False

    def server_url(self):
        if self.cfg.get("public_url"):
            return self.cfg["public_url"]
        host = self.headers.get("Host") or f"localhost:{self.server.server_address[1]}"
        return f"http://{host}"

    # ---- routes
    def do_GET(self):
        u = urlparse(self.path)
        qs = {k: v[0] for k, v in parse_qs(u.query).items()}
        path = u.path
        try:
            if path.startswith("/agent/file/"):
                if not self.agent_ok():
                    return
                name = path.rsplit("/", 1)[-1]
                if name not in AGENT_FILES:
                    return self.send_json({"ok": False}, 404)
                with open(os.path.join(AGENT_DIR, name), "rb") as f:
                    return self.send_bytes(f.read(), "application/octet-stream")
            if path == "/agent/ping":
                return self.send_json({"ok": True})

            if not self.need_admin():
                return
            if path in ("/", "/index.html"):
                with open(os.path.join(STATIC_DIR, "index.html"), "rb") as f:
                    return self.send_bytes(f.read(), "text/html; charset=utf-8")
            if path == "/api/overview":
                return self.send_json(overview(self.db))
            if path == "/api/pc":
                d = pc_detail(self.db, qs.get("id", ""))
                return self.send_json(d or {"error": "bulunamadı"}, 200 if d else 404)
            if path == "/api/usage":
                today = datetime.now().strftime("%Y-%m-%d")
                return self.send_json(usage_query(self.db, qs.get("id") or None,
                                                  qs.get("from") or today, qs.get("to") or today))
            if path == "/api/battery":
                hours = min(max(float(qs.get("hours") or 48), 1), 24 * 90)
                return self.send_json(battery_query(self.db, qs.get("id", ""), hours))
            if path == "/api/setup":
                return self.send_json({"server_url": self.server_url(),
                                       "agent_token": self.cfg["agent_token"]})
            if path == "/download/LenovoKontrol.zip":
                data = build_agent_zip(self.cfg, qs.get("server") or self.server_url())
                return self.send_bytes(data, "application/zip", {
                    "Content-Disposition": 'attachment; filename="LenovoKontrol.zip"'})
            self.send_json({"error": "yok"}, 404)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as e:  # noqa: BLE001
            self.send_json({"ok": False, "error": str(e)}, 500)

    def do_POST(self):
        path = urlparse(self.path).path
        try:
            if path == "/agent/report":
                if not self.agent_ok():
                    return
                return self.send_json(ingest_report(self.db, self.read_json()))

            if not self.need_admin():
                return
            body = self.read_json()
            if path == "/api/command":
                ids = body.get("ids") or ([body["id"]] if body.get("id") else [])
                n = add_commands(self.db, ids, str(body.get("type") or ""), body.get("args") or {})
                return self.send_json({"ok": True, "queued": n})
            if path == "/api/pc/meta":
                pid = body.get("id")
                fields = {k: str(body[k])[:200] for k in ("alias", "note", "tv_id_manual", "uv_id_manual")
                          if k in body}
                if fields:
                    sets = ", ".join(f"{k}=?" for k in fields)
                    self.db.run(lambda c: c.execute(f"UPDATE pcs SET {sets} WHERE id=?",
                                                    (*fields.values(), pid)))
                return self.send_json({"ok": True})
            if path == "/api/pc/delete":
                pid = body.get("id")

                def work(c):
                    for t in ("pcs", "battery_log", "usage", "activity", "events", "commands", "batches"):
                        col = "id" if t == "pcs" else "pc_id"
                        c.execute(f"DELETE FROM {t} WHERE {col}=?", (pid,))
                self.db.run(work)
                return self.send_json({"ok": True})
            if path == "/api/command/cancel":
                cid = int(body.get("id"))
                self.db.run(lambda c: c.execute(
                    "UPDATE commands SET status='cancelled' WHERE id=? AND status='pending'", (cid,)))
                return self.send_json({"ok": True})
            self.send_json({"error": "yok"}, 404)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except (ValueError, KeyError, json.JSONDecodeError) as e:
            self.send_json({"ok": False, "error": str(e)}, 400)
        except Exception as e:  # noqa: BLE001
            self.send_json({"ok": False, "error": str(e)}, 500)


def main():
    ap = argparse.ArgumentParser(description="Lenovo Kontrol sunucusu")
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--data", default=DATA_DIR, help="config.json ve veritabanının klasörü")
    a = ap.parse_args()

    os.makedirs(a.data, exist_ok=True)
    config_path = os.path.join(a.data, "config.json")
    cfg = load_config(config_path)
    db = DB(os.path.join(a.data, "lenovo_control.db"))
    db.prune()
    Handler.db = db
    Handler.cfg = cfg

    def pruner():
        while True:
            time.sleep(6 * 3600)
            try:
                db.prune()
            except Exception:  # noqa: BLE001
                pass
    threading.Thread(target=pruner, daemon=True).start()

    httpd = ThreadingHTTPServer((a.host, a.port), Handler)
    print(f"Lenovo Kontrol sunucusu çalışıyor: http://{a.host}:{a.port}/")
    print(f"  Panel kullanıcı adı : {cfg['admin_user']}")
    print(f"  Panel şifresi       : {cfg['admin_password']}   (değiştirmek için {config_path})")
    print("  Durdurmak için Ctrl+C")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\nKapatılıyor.")


if __name__ == "__main__":
    main()
