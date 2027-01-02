# Sammelt die Startzeiten der App: http://10.1.1.3:8098
import html, json, os, re, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Lock, Thread
from urllib.parse import parse_qs, urlparse
try:
    import trailer
except Exception as e:  # Die Startzeiten gehen auch ohne.
    print("Trailer aus:", e, flush=True)
    trailer = None
try:
    import noten
except Exception as e:
    print("Noten aus:", e, flush=True)
    noten = None
try:
    import plexprotokoll
except Exception as e:
    print("Plex-Protokoll aus:", e, flush=True)
    plexprotokoll = None

DATA = os.environ.get("DATA", "/data")
ALL = os.path.join(DATA, "startzeiten.txt")
SINGLE = os.path.join(DATA, "startzeiten")
PORT = int(os.environ.get("PORT", "8098"))
IN_FILE, KEEP, MAX_BYTES = 40, 200, 300000
NAME = re.compile(r"^\d{4}-\d\d-\d\d_\d\d-\d\d-\d\d(-\d+)?_(tv|phone|windows|app)\.txt")
LINE = "=" * 70
# Darin steht die Webhook-Adresse in Home Assistant, die den Fernseher weckt.
TV = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fernseher.txt")
lock = Lock()
os.makedirs(SINGLE, exist_ok=True)

def names(device=""):
    found = [n for n in os.listdir(SINGLE) if NAME.match(n) and n.endswith(".txt")]
    return sorted((n for n in found if n.endswith("_" + device + ".txt") or not device), reverse=True)

def read(name):
    with open(os.path.join(SINGLE, name), encoding="utf-8") as f:
        return f.read()

def together(device=""):
    return "\n\n".join(LINE + "\n" + n[:-4].replace("_", "  ") + "\n" + LINE + "\n" + read(n) for n in names(device)[:IN_FILE])

def write_all():
    with open(ALL + ".neu", "w", encoding="utf-8") as f:
        f.write(together() + "\n")
    os.replace(ALL + ".neu", ALL)

def save(device, text):
    with lock:
        stamp = time.strftime("%Y-%m-%d_%H-%M-%S")
        name, count = stamp + "_" + device + ".txt", 1
        while os.path.exists(os.path.join(SINGLE, name)):
            count += 1
            name = stamp + "-" + str(count) + "_" + device + ".txt"
        with open(os.path.join(SINGLE, name), "w", encoding="utf-8") as f:
            f.write(text.strip() + "\n")
        for old in names()[KEEP:]:
            os.remove(os.path.join(SINGLE, old))
        write_all()
    print("neu:", name, flush=True)

# Wie lange die letzten Starts gedauert haben, für die Serveraufgaben der App:
# Schlüssel aus Gerät und Video (nicht rückrechenbar) -> (ms, wann).
times, known = {}, []
KEY = re.compile(r"[0-9a-f]{16}")

def take(device, text, number=None, key=None, ms=None, away=False):
    """Nimmt einen Bericht an, denselben aber nur einmal."""
    with lock:
        if number and number in known:
            return
        if number:
            known[:] = known[-99:] + [number]
        try:
            ms = int(ms)
        except (TypeError, ValueError, OverflowError):
            ms = 0
        if isinstance(key, str) and KEY.fullmatch(key) and 0 < ms < 600000:
            times.pop(key, None)
            times[key] = (ms, time.time())
            if len(times) > 100:
                times.pop(next(iter(times)))
    if away:
        head, _, rest = text.partition("\n")
        text = head + "\nVon unterwegs, über Plex\n" + rest
    save(device if device in ("tv", "phone", "windows") else "app", text)

def durations():
    with lock:
        return {k: ms for k, (ms, when) in times.items() if time.time() - when < 86400}

def from_plex(number, report):
    if report["t"].strip():
        take(report.get("d"), report["t"], number, report.get("k"), report.get("ms"), away=True)

def clear():
    with lock:
        for name in names():
            os.remove(os.path.join(SINGLE, name))
        write_all()

def wake_tv():
    """Lässt Home Assistant den Fernseher wecken, damit er kein Logo zeigt."""
    try:
        with open(TV, encoding="utf-8") as f:
            address = f.read().strip()
        with urllib.request.urlopen(urllib.request.Request(address, data=b"", method="POST"), timeout=4) as answer:
            return answer.status < 300
    except (OSError, ValueError) as e:
        print("Fernseher nicht geweckt:", type(e).__name__, flush=True)
        return False

STYLE = """body{font:16px system-ui,sans-serif;background:#111;color:#eee;max-width:900px;margin:0 auto;padding:16px}
a,button{display:inline-block;font:inherit;color:#fff;background:#2b5fd9;border:0;border-radius:8px;padding:10px 16px;margin:0 8px 8px 0;text-decoration:none;cursor:pointer}
.g{background:#333}details{background:#1c1c1c;border-radius:8px;padding:10px 14px;margin:8px 0}summary{cursor:pointer}
pre{white-space:pre-wrap;overflow-wrap:anywhere;font-size:13px}textarea{position:fixed;left:-9999px}"""
SCRIPT = """function kopieren(b){var t=document.getElementById('alles');t.focus();t.select();t.setSelectionRange(0,t.value.length);
b.textContent=document.execCommand('copy')?'Kopiert':'Ging nicht, bitte herunterladen';setTimeout(function(){b.textContent='Alles kopieren'},2500)}"""
DEVICES = [("", "Alle"), ("tv", "Fernseher"), ("phone", "Handy"), ("windows", "PC")]

def page(device):
    rows = []
    for n in names(device)[:IN_FILE]:
        text = read(n)
        total = next((l for l in text.splitlines() if l.startswith("Start ")), "")
        rows.append("<details><summary>" + html.escape(n[:-4].replace("_", "  ")) + " &nbsp; <b>" + html.escape(total) + "</b></summary><pre>" + html.escape(text) + "</pre></details>")
    tabs = "".join('<a class="' + ("" if d == device else "g") + '" href="/?geraet=' + d + '">' + label + "</a>" for d, label in DEVICES)
    return ("<!doctype html><html lang=de><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'><title>Plezy Startzeiten</title><style>" + STYLE + "</style><h1>Plezy Startzeiten</h1><p>" + tabs + "</p><p><a href='/startzeiten.txt?laden=1&geraet=" + device + "'>Herunterladen</a><button onclick='kopieren(this)'>Alles kopieren</button></p>"
        + "<p>Berichte von unterwegs (Plex-Protokoll): " + ("an" if plexprotokoll and plexprotokoll.reading else "aus, das Protokoll fehlt") + "</p>"
        + ("".join(rows) or "<p>Noch nichts da. In der App Debug einschalten und ein Video starten.</p>")
        + "<form method=post action=/leeren onsubmit=\"return confirm('Alle Startzeiten entfernen?')\"><button class=g>Liste leeren</button></form>"
        + "<textarea id=alles readonly>" + html.escape(together(device)) + "</textarea><script>" + SCRIPT + "</script></html>")

class Handler(BaseHTTPRequestHandler):
    def reply(self, code, body=b"", kind="text/plain; charset=utf-8", extra=()):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for key, value in extra:
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self):
        url = urlparse(self.path)
        if trailer and url.path.startswith("/trailer/"):
            return trailer.serve(self)
        if noten and url.path == "/noten":
            return self.reply(200, noten.pack(noten.read()), "application/json")
        if url.path == "/dauer":
            return self.reply(200, json.dumps(durations()).encode(), "application/json")
        query = parse_qs(url.query)
        device = query.get("geraet", [""])[0]
        device = device if device in ("tv", "phone", "windows") else ""
        if url.path == "/":
            return self.reply(200, page(device).encode(), "text/html; charset=utf-8")
        if url.path == "/startzeiten.txt":
            extra = [("Content-Disposition", 'attachment; filename="startzeiten' + ("-" + device if device else "") + '.txt"')] if "laden" in query else []
            return self.reply(200, (together(device) + "\n").encode(), extra=extra)
        self.reply(404, b"nicht gefunden")

    do_HEAD = do_GET

    def do_POST(self):
        size = int(self.headers.get("Content-Length") or 0)
        scores = noten and self.path == "/noten"
        if size > (noten.MAX_BYTES if scores else MAX_BYTES):
            return self.reply(413, b"zu gross")
        body = self.rfile.read(size).decode("utf-8", "replace")
        if scores:
            try:
                noten.add(body)
            except (OSError, ValueError, RecursionError) as e:
                print("Noten nicht übernommen:", type(e).__name__, flush=True)
                return self.reply(400, b"keine Noten")
            return self.reply(204)
        if self.path == "/start" and body.strip():
            head = self.headers
            take(head.get("X-Plezy-Device"), body, head.get("X-Plezy-Id"), head.get("X-Plezy-Key"), head.get("X-Plezy-Ms"))
            return self.reply(204)
        if self.path == "/fernseher":
            return self.reply(204 if wake_tv() else 502)
        if self.path == "/leeren":
            clear()
            return self.reply(303, extra=[("Location", "/")])
        self.reply(400, b"unbekannt")

    def log_message(self, *args):
        pass

def sources():
    found = {}
    for name in "startzeiten.py", "trailer.py", "noten.py", "plexprotokoll.py":
        try:
            with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), name), "rb") as f:
                found[name] = f.read()
        except OSError:
            pass
    return found

def renew(mine):
    """Endet, sobald eine neue Fassung daliegt. start.sh startet dann die neue,
    der Container bleibt an."""
    before = mine
    while True:
        time.sleep(10)
        now = sources()
        if now == mine or now != before or not now.keys() >= mine.keys():
            before = now
            continue
        try:
            for name, text in now.items():
                compile(text, name, "exec")
        except (SyntaxError, ValueError) as e:
            print("Neue Fassung nicht brauchbar, die alte läuft weiter:", repr(e), flush=True)
            mine = now
            continue
        os._exit(0)

Thread(target=renew, args=(sources(),), daemon=True).start()
if plexprotokoll:
    Thread(target=plexprotokoll.follow, args=(from_plex,), daemon=True).start()
print("Startzeiten auf Port", PORT, "nach", ALL, flush=True)
ThreadingHTTPServer(("", PORT), Handler).serve_forever()
