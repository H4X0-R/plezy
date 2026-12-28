# Nimmt die Untertitel-Wünsche der App an und reicht sie an Bazarr weiter.
# Um 23:30 Uhr lädt es mit dem Rest vom Tageslimit auf Vorrat: http://10.1.1.3:8097
import email, html, json, os, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import HTTPError
from urllib.parse import parse_qs, urlencode
from urllib.request import Request, urlopen

DATA = os.environ.get("DATA", "/data")
CONFIG = os.environ.get("BAZARR_CONFIG", "/bazarr/config.yaml")
BAZARR = os.environ.get("BAZARR", "http://bazarr:6767").rstrip("/")
AT = os.environ.get("UHRZEIT", "23:30")
PORT = int(os.environ.get("PORT", "8097"))
# So viele Suchen je Abend, damit nicht die ganze Sammlung durchläuft,
# und so lange Ruhe für etwas, wozu es nichts gab.
MAX_TRIES, REST_DAYS = int(os.environ.get("VERSUCHE", "60")), 7
PROFILE = "Nur auf Anfrage (Plezy)"
STATE = os.path.join(DATA, "stand.json")
os.makedirs(DATA, exist_ok=True)
state_lock, load_lock = threading.Lock(), threading.Lock()

class Problem(Exception):
    """kennt-ich-nicht, keiner, limit oder bazarr"""

# Gedächtnis ----------------------------------------------------------

def read_state():
    try:
        with open(STATE, encoding="utf-8") as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = {}
    for key, empty in (("serien", {}), ("filme", {}), ("sprachen", {}), ("nichts", {}), ("liste", []), ("abend", "")):
        state.setdefault(key, empty)
    return state

def change_state(change):
    with state_lock:
        state = read_state()
        change(state)
        with open(STATE + ".neu", "w", encoding="utf-8") as f:
            json.dump(state, f, ensure_ascii=False, indent=1)
        os.replace(STATE + ".neu", STATE)

def note(title, language, result, why, seconds):
    entry = {"zeit": time.strftime("%d.%m. %H:%M"), "titel": title, "sprache": language,
             "ergebnis": result, "grund": why, "sekunden": round(seconds, 1)}
    change_state(lambda s: s["liste"].insert(0, entry) or s["liste"].__delitem__(slice(100, None)))
    print(entry["zeit"], why, language, title, "->", result, entry["sekunden"], "s", flush=True)

# Bazarr --------------------------------------------------------------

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

def fetch(url, key, method="GET", timeout=30, form=None):
    data = urlencode(form, doseq=True).encode() if form else None
    request = Request(url, data, method=method, headers={"X-API-KEY": key, "Accept": "application/json"})
    with urlopen(request, timeout=timeout) as response:
        body = response.read()
    return json.loads(body) if body.strip() else None

def bazarr(path, params=(), method="GET", form=None):
    query = "?" + urlencode(params, doseq=True) if params else ""
    try:
        return fetch(BAZARR + "/api/" + path + query, config("auth").get("apikey", ""), method, form=form)
    except (OSError, ValueError) as e:
        print("Bazarr:", method, path, e, flush=True)
        raise Problem("bazarr") from e

def arr(name, path, params=()):
    """Sonarr oder Radarr, mit Adresse und Schlüssel aus Bazarrs Einstellungen."""
    its = config(name)
    base = its.get("base_url", "").strip("/")
    url = "%s://%s:%s%s/api/v3/%s" % ("https" if its.get("ssl") == "true" else "http",
                                      its["ip"], its["port"], "/" + base if base else "", path)
    return fetch(url + ("?" + urlencode(params) if params else ""), its["apikey"], timeout=60)

def profile():
    """Bazarr sucht nur für Videos mit Sprachprofil. Dieses hier verlangt keine
    Sprache, deshalb lädt Bazarr von selbst nie etwas."""
    profiles = bazarr("system/languages/profiles")
    for known in profiles:
        if known["name"] == PROFILE:
            return known["profileId"]
    if any("groups" in known for known in profiles):
        print("Bitte in Bazarr ein Sprachprofil ohne Sprachen anlegen:", PROFILE, flush=True)
        raise Problem("bazarr")
    new = {"profileId": max((known["profileId"] for known in profiles), default=0) + 1, "name": PROFILE,
           "cutoff": None, "items": [], "mustContain": [], "mustNotContain": [], "originalFormat": None, "tag": None}
    # Dazu soll Bazarr alle Untertitel im Video nennen, nicht nur die verlangten.
    bazarr("system/settings", method="POST", form={"languages-profiles": json.dumps(profiles + [new]),
                                                     "settings-general-embedded_subs_show_desired": "false"})
    return new["profileId"]

def name_of(path):
    return os.path.basename(path.replace("\\", "/"))

class Episode:
    kind = "episode"

    def __init__(self, row, series):
        self.row, self.series, self.id = row, series, row["sonarrEpisodeId"]
        self.title = "%s S%02dE%02d" % (series["title"], row["season"], row["episode"])

    def again(self):
        rows = bazarr("episodes", {"episodeid[]": self.id})["data"]
        self.row = rows[0] if rows else self.row

    def ask(self, language):
        if self.series.get("profileId") is None:
            self.series["profileId"] = profile()
            bazarr("series", {"seriesid": self.series["sonarrSeriesId"], "profileid": self.series["profileId"]}, "POST")
        bazarr("episodes/subtitles", {"seriesid": self.series["sonarrSeriesId"], "episodeid": self.id,
                                      "language": language, "forced": "False", "hi": "False"}, "PATCH")

class Movie:
    kind = "movie"

    def __init__(self, row):
        self.row, self.id, self.title = row, row["radarrId"], row["title"]

    def again(self):
        rows = bazarr("movies", {"radarrid[]": self.id})["data"]
        self.row = rows[0] if rows else self.row

    def ask(self, language):
        if self.row.get("profileId") is None:
            self.row["profileId"] = profile()
            bazarr("movies", {"radarrid": self.id, "profileid": self.row["profileId"]}, "POST")
        bazarr("movies/subtitles", {"radarrid": self.id, "language": language,
                                    "forced": "False", "hi": "False"}, "PATCH")

def all_series():
    return bazarr("series")["data"]

def episodes_of(series):
    rows = bazarr("episodes", {"seriesid[]": series["sonarrSeriesId"]})["data"]
    rows.sort(key=lambda row: (row["season"], row["episode"]))
    return [Episode(row, series) for row in rows if row.get("path")]

def find(wanted):
    """Das Video der App bei Bazarr. Die Pfade davor dürfen verschieden sein."""
    path = str(wanted.get("datei") or "")
    name, folders = name_of(path), path.replace("\\", "/").split("/")[:-1]
    if wanted.get("art") == "movie":
        movies = bazarr("movies")["data"]
        for movie in movies:
            if name and name_of(movie["path"]) == name:
                return Movie(movie)
        raise Problem("kennt-ich-nicht")
    for series in all_series():
        if name_of(series["path"].rstrip("/\\")) not in folders:
            continue
        episodes = episodes_of(series)
        for episode in episodes:
            if name_of(episode.row["path"]) == name:
                return episode
        for episode in episodes:
            if (episode.row["season"], episode.row["episode"]) == (wanted.get("staffel"), wanted.get("folge")):
                return episode
    raise Problem("kennt-ich-nicht")

def subtitles(video, language, files_only=False):
    """Ohne die nur für fremdsprachige Stellen, die ohne Hörgeschädigten-Text zuerst."""
    rows = [s for s in video.row.get("subtitles") or [] if s.get("code2") == language and not s.get("forced")]
    return sorted((s for s in rows if s.get("path") or not files_only), key=lambda s: (not s.get("path"), bool(s.get("hi"))))

def limit_reached():
    return any("LimitExceeded" in str(p.get("status")) for p in bazarr("providers")["data"])

def load(video, language):
    """Lässt Bazarr suchen und speichern und wartet, bis es fertig ist."""
    with load_lock:
        before = max((job["job_id"] for job in bazarr("system/jobs")["data"]), default=0)
        video.ask(language)
        until = time.monotonic() + 120
        while time.monotonic() < until:
            time.sleep(0.3)
            jobs = [job for job in bazarr("system/jobs")["data"]
                    if job["job_id"] > before and str(job["job_name"]).startswith("Search")]
            if jobs and all(job["status"] not in ("pending", "running") for job in jobs):
                break
        video.again()
    found = subtitles(video, language, files_only=True)
    if found:
        return found[0]
    raise Problem("limit" if limit_reached() else "keiner")

def stamp(ms, comma=","):
    return "%02d:%02d:%02d%s%03d" % (ms // 3600000, ms // 60000 % 60, ms // 1000 % 60, comma, ms % 1000)

def text_of(subtitle):
    """Bazarr gibt die Datei zeilenweise heraus, die App bekommt sie als srt."""
    def ms(t):
        return int(t["total_seconds"]) * 1000 + int(t["microseconds"]) // 1000
    lines = bazarr("subtitles/contents", {"subtitlePath": subtitle["path"]})["data"]
    return "\n".join("%d\n%s --> %s\n%s\n" % (i, stamp(ms(l["start"])), stamp(ms(l["end"])), l["content"])
                     for i, l in enumerate(lines, 1))

# Auf Anfrage ---------------------------------------------------------

def on_request(wanted):
    language, start = str(wanted.get("sprache") or "").lower(), time.monotonic()
    if not language.isalpha() or len(language) != 2:
        raise Problem("kennt-ich-nicht")
    video = find(wanted)

    def remember(state):
        state["sprachen"][language] = state["sprachen"].get(language, 0) + 1
        if video.kind == "episode":
            state["serien"][str(video.series["sonarrSeriesId"])] = {
                "titel": video.series["title"], "sprache": language, "zuletzt": time.time(),
                "staffel": video.row["season"], "folge": video.row["episode"]}
    change_state(remember)
    there = subtitles(video, language, files_only=True)
    try:
        if there:
            result, subtitle = "schon da", there[0]
        else:
            if limit_reached():
                # Vielleicht ist der neue Tag schon da. Bazarr wartet sonst sechs Stunden.
                bazarr("providers", {"action": "reset"}, "POST")
            result, subtitle = "geladen", load(video, language)
        text = text_of(subtitle)
    except Problem as e:
        note(video.title, language, str(e), "Anfrage", time.monotonic() - start)
        raise
    note(video.title, language, result, "Anfrage", time.monotonic() - start)
    return text

# Unterwegs geschaut --------------------------------------------------
# Plex meldet jede Wiedergabe hierher (Webhook). Läuft eine Serie unterwegs,
# kommt sie auf Vorrat dran, ohne dass je ein Untertitel angefragt wurde. Ein
# Film auch, solange er nicht zu Ende geschaut ist.

heard_lock, heard_last = threading.Lock(), ["noch nie"]
series_known, series_strange = {}, {}

def plain(text):
    return "".join(c for c in str(text or "").lower() if c.isalnum())

def payload_of(kind, body):
    """Plex schickt die Meldung als Formular, oft mit einem Bild dahinter."""
    if kind.lower().startswith("multipart/"):
        form = email.message_from_bytes(b"Content-Type: " + kind.encode() + b"\r\n\r\n" + body)
        body = next(part.get_payload(decode=True) for part in form.get_payload()
                    if part.get_param("name", header="content-disposition") == "payload")
    return json.loads(body)

def usual_language(state):
    return max(state["sprachen"], key=state["sprachen"].get, default=None)

def series_of(item):
    """Die Serie bei Sonarr, mit Staffel und Folge dort. Die Nummer bei TheTVDB
    ist sicher, der Titel kann in Plex auf Deutsch stehen."""
    here = str(item.get("grandparentRatingKey"))
    if time.time() - series_strange.get(here, 0) < 21600:
        return None
    tvdb = next((str(g["id"])[7:] for g in item.get("Guid") or [] if str(g.get("id")).startswith("tvdb://")), None)
    name = plain(item.get("grandparentTitle"))
    named = lambda s: bool(name) and name in [plain(t) for t in [s["title"], *(s.get("alternativeTitles") or [])]]
    every = sorted(all_series(), key=lambda s: (s["sonarrSeriesId"] != series_known.get(here), not named(s)))
    for series in every if tvdb else ():
        for row in arr("sonarr", "episode", {"seriesId": series["sonarrSeriesId"]}):
            if str(row.get("tvdbId")) == tvdb:
                series_known[here] = series["sonarrSeriesId"]
                return series, row["seasonNumber"], row["episodeNumber"]
    for series in every:
        if named(series):
            return series, int(item["parentIndex"]), int(item["index"])
    series_strange[here] = time.time()
    return None

def movie_of(item):
    """Der Film bei Radarr, sonst None."""
    ids = {str(g.get("id")) for g in item.get("Guid") or []}
    name, year = plain(item.get("title")), item.get("year")
    movies = arr("radarr", "movie")
    for movie in movies:
        if "tmdb://%s" % movie.get("tmdbId") in ids or "imdb://%s" % movie.get("imdbId") in ids:
            return movie
    for movie in movies:
        titles = [movie["title"], movie.get("originalTitle"), *(t.get("title") for t in movie.get("alternateTitles") or [])]
        if name and movie.get("year") == year and name in map(plain, titles):
            return movie
    return None

def heard_movie(item, event):
    movie = movie_of(item)
    if movie is None:
        print("Unterwegs: Film kennt Radarr nicht", flush=True)
        return

    def remember(state):
        films, now = state["filme"], time.time()
        seen = films.get(str(movie["id"])) or {}
        # Der Abspann nach einer Pause ist kein neuer Anfang.
        done = seen.get("fertig", False) and now - seen["zuletzt"] < 21600
        films[str(movie["id"])] = {"titel": movie["title"], "zuletzt": now, "fertig": event == "media.scrobble" or done}
        for old in [key for key, film in films.items() if now - film["zuletzt"] > 30 * 86400]:
            del films[old]
    change_state(remember)
    print("Unterwegs: %s %s" % (movie["title"], event), flush=True)

def heard(told):
    event, item, away = told.get("event"), told.get("Metadata") or {}, not (told.get("Player") or {}).get("local")
    if event not in ("media.play", "media.resume", "media.scrobble", "playback.started"):
        return
    heard_last[0] = time.strftime("%d.%m. %H:%M") + (", unterwegs" if away else ", zu Hause")
    if not away or item.get("type") not in ("episode", "movie"):
        return
    with heard_lock:
        try:
            if item["type"] == "movie":
                return heard_movie(item, event)
            found = series_of(item)
        except (OSError, ValueError, KeyError, Problem) as e:
            print("Unterwegs: nicht nachgesehen:", repr(e), flush=True)
            return
        if found is None:
            print("Unterwegs: Serie kennt Sonarr nicht", flush=True)
            return
        series, season, number = found

        def remember(state):
            seen = state["serien"].get(str(series["sonarrSeriesId"])) or {}
            # Wer im Abspann Pause macht, ist trotzdem fertig.
            done = seen.get("fertig", False) and (seen["staffel"], seen["folge"]) == (season, number)
            language = seen["sprache"] if "sprache" in seen else usual_language(state)
            if language is not None:
                state["serien"][str(series["sonarrSeriesId"])] = {
                    "titel": series["title"], "sprache": language, "zuletzt": time.time(), "staffel": season,
                    "folge": number, "fertig": event == "media.scrobble" or done, "unterwegs": True}
        change_state(remember)
        print("Unterwegs: %s S%02dE%02d %s" % (series["title"], season, number, event), flush=True)

# Am Abend ------------------------------------------------------------

def after_the_last(state):
    """Reihum die nächste Folge jeder Serie, die zuletzt gefragte zuerst."""
    known = {str(series["sonarrSeriesId"]): series for series in all_series()}
    queues = []
    for key, seen in sorted(state["serien"].items(), key=lambda item: -item[1]["zuletzt"]):
        if key in known and seen["sprache"]:
            last = (seen["staffel"], seen["folge"])
            # Unterwegs angefangen: diese Folge auch noch.
            begun = last if not seen.get("fertig", True) else None
            queues.append([(episode, seen["sprache"]) for episode in episodes_of(known[key])
                           if ((episode.row["season"], episode.row["episode"]) > last
                               or (episode.row["season"], episode.row["episode"]) == begun)
                           and not subtitles(episode, seen["sprache"])])
    for turn in range(max(map(len, queues), default=0)):
        for queue in queues:
            if turn < len(queue):
                yield queue[turn]

def begun_movies(state):
    """Filme, die unterwegs angefangen und noch nicht zu Ende sind."""
    begun = {key: film["zuletzt"] for key, film in state["filme"].items() if not film["fertig"]}
    language = usual_language(state)
    if not begun or not language:
        return
    movies = [Movie(row) for row in bazarr("movies")["data"] if row.get("path") and str(row["radarrId"]) in begun]
    for movie in sorted(movies, key=lambda m: -begun[str(m.id)]):
        if not subtitles(movie, language):
            yield movie, language

def newest_movies(state):
    """Die zuletzt heruntergeladenen Filme zuerst, in der meistgeladenen Sprache."""
    language, added = usual_language(state), {}
    if not language:
        return
    try:
        for movie in arr("radarr", "movie"):
            added[movie["id"]] = (movie.get("movieFile") or {}).get("dateAdded") or ""
    except (OSError, ValueError, KeyError) as e:
        print("Radarr sagt nicht, wann die Filme kamen:", e, flush=True)
    movies = [Movie(row) for row in bazarr("movies")["data"] if row.get("path")]
    for movie in sorted(movies, key=lambda m: (added.get(m.id, ""), m.id), reverse=True):
        seen_away = state["filme"].get(str(movie.id), {}).get("fertig")
        if not seen_away and not subtitles(movie, language):
            yield movie, language

def evening():
    state, loaded, tries, troubles, tried = read_state(), 0, 0, 0, set()
    today = time.time()
    ended = "nichts mehr zu tun"
    try:
        for source in (begun_movies, after_the_last, newest_movies):
            for video, language in source(state):
                key = "%s %s %s" % (video.kind, video.id, language)
                if key in tried or today - state["nichts"].get(key, 0) < REST_DAYS * 86400:
                    continue
                if tries >= MAX_TRIES:
                    raise Problem("genug gesucht")
                tries, start = tries + 1, time.monotonic()
                tried.add(key)
                try:
                    load(video, language)
                    result, loaded = "geladen", loaded + 1
                except Problem as e:
                    result = str(e)
                    if result == "limit":
                        raise
                    if result == "bazarr":
                        troubles += 1
                        if troubles >= 3:
                            raise
                    else:
                        change_state(lambda s: s["nichts"].__setitem__(key, today))
                note(video.title, language, result, "Abend", time.monotonic() - start)
    except Problem as e:
        ended = {"limit": "Tageslimit erreicht", "bazarr": "Bazarr antwortet nicht"}.get(str(e), str(e))
    said = "%s: %d geladen, %d gesucht, %s" % (time.strftime("%d.%m. %H:%M"), loaded, tries, ended)
    change_state(lambda s: s.__setitem__("abend", said))
    print("Abend", said, flush=True)

evening_lock = threading.Lock()

def run_evening():
    if evening_lock.acquire(blocking=False):
        try:
            evening()
        except Exception as e:
            print("Abend abgebrochen:", repr(e), flush=True)
        finally:
            evening_lock.release()

def clock():
    done = None
    while True:
        now = time.localtime()
        if time.strftime("%H:%M", now) == AT and done != now.tm_yday:
            done = now.tm_yday
            run_evening()
        time.sleep(20)

def source():
    with open(__file__, "rb") as f:
        return f.read()

def renew(mine):
    """Endet, sobald eine neue Fassung dieser Datei daliegt und gerade nichts
    läuft. start.sh startet dann die neue, der Container bleibt an."""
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
        for lock in (evening_lock, load_lock, heard_lock, state_lock):
            lock.acquire()
        print("Neue Fassung da, Neustart", flush=True)
        time.sleep(1)
        os._exit(0)

# Übersicht und Anfragen ----------------------------------------------

STYLE = """body{font:16px system-ui,sans-serif;background:#111;color:#eee;max-width:900px;margin:0 auto;padding:16px}
button{font:inherit;color:#fff;background:#2b5fd9;border:0;border-radius:8px;padding:10px 16px;cursor:pointer}
form{margin:0}select{font:inherit;color:#fff;background:#333;border:0;border-radius:8px;padding:6px 10px}
table{border-collapse:collapse;width:100%}td,th{text-align:left;padding:6px 10px 6px 0;border-bottom:1px solid #333}"""

LANGUAGES = {"de": "Deutsch", "en": "Englisch", "fr": "Französisch", "es": "Spanisch", "it": "Italienisch",
             "tr": "Türkisch", "pl": "Polnisch", "ru": "Russisch", "ja": "Japanisch", "ko": "Koreanisch"}

class Ready(str):
    """Fertiges HTML für eine Zelle."""

def language_choice(key, chosen):
    """Die Sprache einer Serie zum Umstellen. Leer heißt: nichts auf Vorrat."""
    names = {**LANGUAGES, **({chosen: chosen} if chosen and chosen not in LANGUAGES else {}), "": "nicht laden"}
    return Ready("<form method=post action=/sprache><input type=hidden name=serie value='%s'>"
                 "<select name=sprache onchange='this.form.submit()'>%s</select></form>" % (html.escape(key, True), "".join(
        "<option value='%s'%s>%s</option>" % (html.escape(code, True), " selected" if code == chosen else "", html.escape(name))
        for code, name in names.items())))

def choose_language(form):
    """Von der Übersicht. Die letzte Wahl zählt, ob dort oder in der App."""
    key, language = form.get("serie", [""])[0], form.get("sprache", [""])[0]
    if language and not (language.isascii() and language.isalpha() and len(language) == 2):
        return False
    known = []
    def change(state):
        if key in state["serien"]:
            state["serien"][key]["sprache"] = language
            known.append(key)
    change_state(change)
    return bool(known)

def table(head, rows):
    cell = lambda c: c if isinstance(c, Ready) else html.escape(str(c))
    line = lambda tag, cells: "<tr>" + "".join("<%s>%s</%s>" % (tag, cell(c), tag) for c in cells) + "</tr>"
    return "<table>" + line("th", head) + "".join(line("td", row) for row in rows) + "</table>"

def page():
    state = read_state()
    series = sorted(state["serien"].items(), key=lambda item: -item[1]["zuletzt"])
    films = sorted(state["filme"].values(), key=lambda f: -f["zuletzt"])
    return ("<!doctype html><html lang=de><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>"
        "<title>Plezy Untertitel</title><style>" + STYLE + "</style><h1>Plezy Untertitel</h1>"
        "<p>Lädt jeden Tag um " + html.escape(AT) + " Uhr auf Vorrat. Zuletzt: " + html.escape(state["abend"] or "noch nie")
        + (" <b>(läuft gerade)</b>" if evening_lock.locked() else "") + "</p>"
        "<p>Letzte Wiedergabe, die Plex gemeldet hat: " + heard_last[0] + "</p>"
        "<form method=post action=/abend><button>Jetzt auf Vorrat laden</button></form>"
        "<h2>Serien</h2>" + table(["Serie", "Sprache", "Zuletzt", "Wegen"], [[s["titel"], language_choice(key, s["sprache"]), "S%02dE%02d" % (s["staffel"], s["folge"]), "unterwegs" if s.get("unterwegs") else "Anfrage"] for key, s in series])
        + ("<h2>Filme von unterwegs</h2>" + table(["Film", "Stand"], [[f["titel"], "fertig geschaut" if f["fertig"] else "angefangen"] for f in films]) if films else "")
        + "<h2>Verlauf</h2>" + table(["Zeit", "Titel", "Sprache", "Ergebnis", "Grund", "Sekunden"], [[e[k] for k in ("zeit", "titel", "sprache", "ergebnis", "grund", "sekunden")] for e in state["liste"]])
        + "</html>")

class Handler(BaseHTTPRequestHandler):
    def reply(self, code, body="", kind="text/plain; charset=utf-8", extra=()):
        body = body.encode("utf-8")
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
        if self.path == "/":
            return self.reply(200, page(), "text/html; charset=utf-8")
        self.reply(404, "nicht gefunden")

    do_HEAD = do_GET

    def do_POST(self):
        size = int(self.headers.get("Content-Length") or 0)
        if size > (5000000 if self.path == "/plex" else 20000):
            return self.reply(413, "zu gross")
        body = self.rfile.read(size)
        if self.path == "/abend":
            threading.Thread(target=run_evening, daemon=True).start()
            return self.reply(303, extra=[("Location", "/")])
        if self.path == "/sprache":
            if not choose_language(parse_qs(body.decode("utf-8", "replace"), keep_blank_values=True)):
                return self.reply(400, "unbekannt")
            return self.reply(303, extra=[("Location", "/")])
        if self.path == "/plex":
            try:
                threading.Thread(target=heard, args=(payload_of(self.headers.get("Content-Type") or "", body),), daemon=True).start()
            except (ValueError, StopIteration, AttributeError) as e:
                print("Meldung von Plex nicht verstanden:", repr(e), flush=True)
                return self.reply(400, "unbekannt")
            return self.reply(200)
        if self.path != "/laden":
            return self.reply(404, "nicht gefunden")
        try:
            wanted = json.loads(body)
            assert isinstance(wanted, dict)
        except (ValueError, AssertionError):
            return self.reply(400, "unbekannt")
        try:
            self.reply(200, on_request(wanted), "application/x-subrip; charset=utf-8")
        except Problem as e:
            self.reply({"limit": 429, "bazarr": 502}.get(str(e), 404), str(e))

    def log_message(self, *args):
        pass

if __name__ == "__main__":
    threading.Thread(target=clock, daemon=True).start()
    threading.Thread(target=renew, args=(source(),), daemon=True).start()
    print("Untertitel auf Port", PORT, "Bazarr:", BAZARR, "Vorrat um", AT, flush=True)
    ThreadingHTTPServer(("", PORT), Handler).serve_forever()
