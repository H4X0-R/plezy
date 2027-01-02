# Nennt der App zu jedem Film und jeder Serie den Hintergrund, den Radarr und
# Sonarr als ersten führen: http://10.1.1.3:8099/hintergruende.json
# Fragt alle 15 Minuten nach und ändert nirgends etwas.
import json, os, sys, threading, time
from urllib.request import Request, urlopen

DATA = os.environ.get("DATA", "/data")
CONFIG = os.environ.get("BAZARR_CONFIG", "/bazarr/config.yaml")
FILE = os.path.join(DATA, "hintergruende.json")
EVERY = int(os.environ.get("ALLE", "900"))

def config(section):
    """Ein Abschnitt aus Bazarrs Einstellungen, nur einfache Werte."""
    found, inside = {}, False
    with open(CONFIG, encoding="utf-8") as f:
        for line in f:
            if line[:1].strip():
                inside = line.strip() == section + ":"
            elif inside and line.startswith("  ") and line[2:3].strip() not in ("", "-"):
                key, _, value = line.strip().partition(":")
                found[key] = value.strip().strip("'").strip('"')
    return found

def arr(name, path):
    """Sonarr oder Radarr, mit Adresse und Schlüssel aus Bazarrs Einstellungen. Liest nur."""
    its = config(name)
    base = its.get("base_url", "").strip("/")
    url = "%s://%s:%s%s/api/v3/%s" % ("https" if its.get("ssl") == "true" else "http",
                                      its["ip"], its["port"], "/" + base if base else "", path)
    request = Request(url, headers={"X-Api-Key": its["apikey"], "Accept": "application/json"})
    with urlopen(request, timeout=120) as response:
        return json.load(response)

def background(row):
    for image in row.get("images") or ():
        # remoteUrl ist die Adresse im Internet; url zeigt auf Radarr selbst.
        url = image.get("remoteUrl") or ""
        if str(image.get("coverType")).lower() == "fanart" and url.startswith("http"):
            return url.replace("http://", "https://", 1)

def pictures(rows):
    found = {}
    for row in rows:
        url = background(row)
        if not url:
            continue
        for name, key in ("imdb", "imdbId"), ("tmdb", "tmdbId"), ("tvdb", "tvdbId"):
            if row.get(key):
                found["%s:%s" % (name, row[key])] = url
    return found

def read():
    try:
        with open(FILE, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}

def update():
    """Ob beide geantwortet haben. Was einer nicht sagt, bleibt beim Alten."""
    old, whole = read(), True
    new = dict(old)
    for kind, name, path in ("filme", "radarr", "movie"), ("serien", "sonarr", "series"):
        try:
            new[kind] = pictures(arr(name, path))
        except (OSError, ValueError, KeyError) as e:
            whole = False
            # Nur die Art des Fehlers, nie Adresse oder Schlüssel.
            print("Hintergründe:", name, "antwortet nicht:", type(e).__name__, flush=True)
    if new != old:
        with open(FILE + ".neu", "w", encoding="utf-8") as f:
            json.dump(new, f, ensure_ascii=False, separators=(",", ":"))
        os.replace(FILE + ".neu", FILE)
        print("Hintergründe:", len(new.get("filme", ())), "Filme,", len(new.get("serien", ())), "Serien (je Kennung)", flush=True)
    return whole

def source():
    with open(__file__, "rb") as f:
        return f.read()

def renew(mine):
    """Endet, sobald eine neue Fassung dieser Datei daliegt. start.sh startet
    dann die neue, der Container bleibt an."""
    before = mine
    while True:
        time.sleep(10)
        try:
            now = source()
            if now == mine or now != before:
                before = now
                continue
            compile(now, __file__, "exec")
        except OSError:
            continue
        except (SyntaxError, ValueError) as e:
            print("Neue Fassung nicht brauchbar, die alte läuft weiter:", repr(e), flush=True)
            mine = now
            continue
        os._exit(0)

if __name__ == "__main__":
    if "einmal" in sys.argv:
        sys.exit(not update())
    threading.Thread(target=renew, args=(source(),), daemon=True).start()
    while True:
        time.sleep(EVERY if update() else 60)
