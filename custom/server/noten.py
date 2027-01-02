# Die Noten auf den Covern, für alle Geräte gemeinsam: http://10.1.1.3:8098/noten
# Ein Gerät fragt sie bei Plex ab und legt sie hier ab, die anderen holen sie
# beim Start. Darin stehen nur Nummern und Noten, keine Titel.
import json, os, re, time
from threading import Lock

DATA = os.environ.get("DATA", "/data")
FILE = os.path.join(DATA, "noten.json")
MAX_BYTES, KEEP = 3000000, 30000
KEY = re.compile(r"^[\w.-]{1,80}:[\w.-]{1,60}$")
lock = Lock()

def empty():
    return {"runde": 0, "noten": {}}

def read():
    try:
        with open(FILE, encoding="utf-8") as f:
            found = json.load(f)
        if isinstance(found.get("runde"), int) and isinstance(found.get("noten"), dict):
            return found
    except (OSError, ValueError, AttributeError):
        pass
    return empty()

def pack(scores):
    return json.dumps(scores, separators=(",", ":")).encode()

def good(key, row, latest):
    """[niedrigste, höchste, abgefragt um, wie viele Titel], Noten in Zehnteln."""
    return (KEY.match(key) and isinstance(row, list) and len(row) == 4 and all(type(n) is int and n >= 0 for n in row)
            and row[0] <= row[1] <= 100 and row[2] <= latest)

def add(body):
    """Übernimmt, was neuer ist. Wirft ValueError, wenn es keine Noten sind."""
    new = json.loads(body)
    if not isinstance(new, dict) or not isinstance(new.get("noten"), dict):
        raise ValueError("keine Noten")
    latest = int(time.time()) + 600
    with lock:
        kept = read()
        scores = kept["noten"]
        for key, row in new["noten"].items():
            if good(key, row, latest) and (key not in scores or scores[key][2] < row[2]):
                scores[key] = row
        if len(scores) > KEEP:
            kept["noten"] = dict(sorted(scores.items(), key=lambda s: -s[1][2])[:KEEP])
        done = new.get("runde")
        if type(done) is int and kept["runde"] < done <= latest:
            kept["runde"] = done
        with open(FILE + ".neu", "wb") as f:
            f.write(pack(kept))
        os.replace(FILE + ".neu", FILE)
