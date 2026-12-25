#!/usr/bin/env python3
"""
A stand-in for the IPTV provider and the sync server, for the UI tests: an Xtream Codes account
with one stream at a time, channels that play, one that's off, one that's silent.

    python3 tools/mock_server.py [port]        login: demo / demo
"""
import base64, json, os, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

MEDIA = os.path.join(os.path.dirname(os.path.abspath(__file__)), "media")
CATEGORIES = [("1", "Poland"), ("2", "United Kingdom"), ("3", "Sports"), ("4", "Movies & Series 24/7")]
# id: (name, category, file or None when it's off)
CHANNELS = {
    1: ("PL: TVP 1 HD", "1", "one.ts"), 2: ("PL: TVN HD", "1", "two.ts"), 3: ("PL: Polsat HD", "1", None),
    4: ("PL: Kino Fabuła", "1", "silent.ts"), 5: ("PL: TVP Info", "1", "two.ts"),
    13: ("PL: Polsat FHD (Backup)", "3", "one.ts"),
    20: ("UK: BBC One HD", "2", "one.ts"), 21: ("UK: TNT Sports 1 FHD", "2", "two.ts"), 22: ("UK: TNT Sports 2 FHD", "2", "one.ts"),
    30: ("PL: Eleven Sports 1", "3", "two.ts"), 31: ("PL: Eurosport 1 HD", "3", "one.ts"),
}
for i in range(100, 160):
    CHANNELS[i] = (f"24/7: Movie channel {i - 99}", "4", "one.ts")

lock = threading.Lock()
active = {}  # live connections: id -> channel
log = []     # what happened, for the tests to look at
saved = {"revision": 1, "data": {
    "library": {
        "favorites": [{"streamId": 1, "name": "PL: TVP 1 HD", "categoryId": "1"}, {"streamId": 2, "name": "PL: TVN HD", "categoryId": "1"}],
        "lists": [{"id": "l1", "name": "Evening", "channels": [{"streamId": 20, "name": "UK: BBC One HD", "categoryId": "2"}]}],
        "pinnedCategories": ["1"], "pinnedNames": {"1": "Poland"}, "savedSearches": ["tnt sport"],
    },
    "format": "TS", "tryAlternates": True, "nextInList": True, "stallTimeoutSec": 15, "epgEnabled": True, "epgUrl": "",
}}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def answer(self, body, status=200):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        url = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        if url.path == "/log":
            with lock:
                return self.answer({"active": list(active.values()), "log": log, "saved": saved})
        if url.path == "/v1/me":
            with lock:
                if int(q.get("since", 0)) >= saved["revision"]:
                    self.send_response(304)
                    return self.end_headers()
                return self.answer({"code": "ABCDEFGH", "updatedAt": 1, **saved})
        if url.path == "/player_api.php":
            return self.api(q)
        if url.path.startswith("/live/"):
            return self.stream(int(url.path.split("/")[-1].split(".")[0]))
        self.answer({}, 404)

    def do_PUT(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        with lock:
            if body.get("baseRevision") != saved["revision"]:
                return self.answer({"code": "ABCDEFGH", "updatedAt": 1, **saved}, 409)
            saved["revision"] += 1
            saved["data"] = body["data"]
            self.answer({"code": "ABCDEFGH", "revision": saved["revision"]})

    def api(self, q):
        if (q.get("username"), q.get("password")) != ("demo", "demo"):
            return self.answer({"user_info": {"auth": 0}})
        action = q.get("action")
        if action == "get_live_categories":
            return self.answer([{"category_id": i, "category_name": n} for i, n in CATEGORIES])
        if action == "get_live_streams":
            return self.answer([
                {"num": i, "stream_id": i, "name": n, "category_id": c, "stream_icon": ""}
                for i, (n, c, _) in CHANNELS.items() if q.get("category_id") in (None, c)
            ])
        if action == "get_short_epg":
            now = int(time.time()) // 1800 * 1800
            text = lambda s: base64.b64encode(s.encode()).decode()
            shows = ["Wiadomości", "Rolnik szuka żony", "Film: Seksmisja", "Sport"]
            return self.answer({"epg_listings": [
                {"title": text(s), "description": text("Opis audycji."), "start_timestamp": str(now + i * 1800), "stop_timestamp": str(now + (i + 1) * 1800)}
                for i, s in enumerate(shows)
            ]})
        with lock:
            self.answer({"user_info": {"auth": 1, "status": "Active", "exp_date": "1830000000", "max_connections": "1", "active_cons": str(len(active)), "is_trial": "0"}})

    def stream(self, channel):
        name, _, media = CHANNELS.get(channel, ("?", "", None))
        me = threading.get_ident()
        with lock:
            full = len(active) >= 1
            log.append([round(time.time(), 1), name, "off" if media is None else "refused: another stream is on" if full else "on"])
            if media and not full:
                active[me] = name
        if media is None or full:
            return self.answer({}, 403)
        try:
            self.send_response(200)
            self.send_header("Content-Type", "video/mp2t")
            self.end_headers()
            with open(os.path.join(MEDIA, media), "rb") as f:
                data = f.read()
            rate = len(data) / 60
            start, sent = time.time(), 0
            while True:
                # A few seconds at once, then as fast as it plays.
                due = int((time.time() - start + 4) * rate)
                while sent < due:
                    chunk = data[sent % len(data):][:32 * 1024]
                    self.wfile.write(chunk)
                    sent += len(chunk)
                time.sleep(0.1)
        except OSError:
            pass
        finally:
            with lock:
                active.pop(me, None)


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8099
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    server.daemon_threads = True
    print(f"http://127.0.0.1:{port}  demo / demo", flush=True)
    server.serve_forever()
