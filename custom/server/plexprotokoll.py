# Berichte von unterwegs: Die App schreibt sie über Plex in dessen Protokoll,
# von dort holt sie sich startzeiten.py. Ohne das Protokoll passiert nichts.
import base64, json, os, re, time, zlib

LOG = os.environ.get("PLEX_LOG", "/plex-logs/Plex Media Server.log")
# PLEZY1-Kennung-Nummer-Anzahl-Daten. (siehe StartReport.toLogLines in der App)
PIECE = re.compile(rb"PLEZY1-([0-9a-f]{8})-(\d{1,2})-(\d{1,2})-([A-Za-z0-9_-]{1,1000})\.")
reading = False  # ob das Protokoll da ist, für die Seite
MAX_PIECES, MAX_OPEN, MAX_TEXT, TOO_OLD = 60, 20, 300000, 120


class Collector:
    """Setzt die Teile wieder zusammen. Ins Protokoll kann jeder etwas
    schreiben, der Plex erreicht, darum sind alle Mengen begrenzt."""

    def __init__(self, done):
        self.done, self.open = done, {}

    def line(self, line):
        for match in PIECE.finditer(line):
            name, number, count, data = match[1].decode(), int(match[2]), int(match[3]), match[4]
            if not 1 <= number <= count <= MAX_PIECES:
                continue
            now = time.monotonic()
            for old in [k for k, v in self.open.items() if now - v[0] > TOO_OLD]:
                del self.open[old]
            if name not in self.open and len(self.open) >= MAX_OPEN:
                continue
            _, size, pieces = self.open.setdefault(name, (now, count, {}))
            if size != count:
                continue
            pieces[number] = data
            if len(pieces) == count:
                del self.open[name]
                report = unpack(b"".join(pieces[i] for i in range(1, count + 1)))
                if report:
                    self.done(name, report)


def unpack(data):
    try:
        raw = base64.urlsafe_b64decode(data + b"=" * (-len(data) % 4))
        text = zlib.decompressobj(31).decompress(raw, MAX_TEXT)
        report = json.loads(text)
        return report if isinstance(report, dict) and isinstance(report.get("t"), str) else None
    except (ValueError, zlib.error, RecursionError):
        return None


def follow(done, path=LOG, pause=2, until=lambda: False):
    """Liest mit, was ab jetzt dazukommt, auch wenn Plex eine neue Datei beginnt."""
    global reading
    collector, file, rest, first = Collector(done), None, b"", True
    while not until():
        try:
            if file is None:
                file = open(path, "rb")
                if first:
                    file.seek(0, os.SEEK_END)
                    print("Plex-Protokoll wird gelesen", flush=True)
                first, rest, reading = False, b"", True
            # Erst nachsehen, dann lesen: So geht vom Ende der alten nichts
            # verloren. Beim Wechsel fehlt die Datei kurz, dann bleibt die alte.
            mine = os.fstat(file.fileno())
            try:
                now = os.stat(path)
                changed = (now.st_ino, now.st_dev) != (mine.st_ino, mine.st_dev) or now.st_size < file.tell()
            except FileNotFoundError:
                changed = False
            while block := file.read(1 << 20):
                lines = (rest + block).split(b"\n")
                rest = lines.pop()[-20000:]
                for line in lines:
                    if b"PLEZY1-" in line:
                        collector.line(line)
            if changed:
                file.close()
                file = None
                continue
        except OSError:
            if file:
                file.close()
            file = None
            # Ohne die Zeile im Stack gibt es die Datei nie.
            time.sleep(max(pause, 60) if first else pause)
            continue
        time.sleep(pause)
