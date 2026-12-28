# Nimmt die Untertitel-Wünsche der App an und reicht sie an Bazarr weiter.
# Um 23:30 Uhr lädt es mit dem Rest vom Tageslimit auf Vorrat: http://10.1.1.3:8097
import calendar, email, html, io, itertools, json, os, pickle, re, sqlite3, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import HTTPError
from urllib.parse import parse_qs, urlencode
from urllib.request import Request, urlopen

DATA = os.environ.get("DATA", "/data")
CONFIG = os.environ.get("BAZARR_CONFIG", "/bazarr/config.yaml")
DATABASE = os.environ.get("BAZARR_DB", "/bazarr-db/bazarr.db")
BAZARR = os.environ.get("BAZARR", "http://bazarr:6767").rstrip("/")
AT = os.environ.get("UHRZEIT", "23:30")
PORT = int(os.environ.get("PORT", "8097"))
# So viele Suchen je Abend, damit nicht die ganze Sammlung durchläuft,
# und so lange Ruhe für etwas, wozu es nichts gab.
MAX_TRIES, REST_DAYS = int(os.environ.get("VERSUCHE", "60")), 7
# So viele Folgen voraus bei angefangenen Serien, so viele vom Anfang jeder
# anderen, und so viele Einträge im Verlauf.
AHEAD, FIRST, KEEP = 10, 2, 1500
# In diesen Sprachen soll am Ende alles da sein, was es gibt.
ALWAYS = "de", "en"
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
    for key, empty in (("serien", {}), ("filme", {}), ("sprachen", {}), ("wahl", {}), ("standard", ""),
                       ("nichts", {}), ("liste", []), ("abend", ""), ("plex", "")):
        state.setdefault(key, empty)
    # Bis Ende 2026 stand die Sprache bei der Serie.
    for key, seen in state["serien"].items():
        if "sprache" in seen:
            state["wahl"].setdefault(key, seen.pop("sprache"))
        if "woher" not in seen:
            seen["woher"] = "unterwegs" if seen.pop("unterwegs", False) else "Anfrage"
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
    change_state(lambda s: s["liste"].insert(0, entry) or s["liste"].__delitem__(slice(KEEP, None)))
    print(entry["zeit"], why, language, title, "->", result, entry["sekunden"], "s", flush=True)

def usual_language(state):
    return max(state["sprachen"], key=state["sprachen"].get, default="")

def standard_language(state):
    return state["standard"] or usual_language(state)

def language_for(state, series_id):
    """Die Sprache einer Serie. Leer heißt: nichts auf Vorrat."""
    return state["wahl"].get(str(series_id), standard_language(state))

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

def all_movies():
    return [Movie(row) for row in bazarr("movies")["data"] if row.get("path")]

def episodes_of(series):
    rows = bazarr("episodes", {"seriesid[]": series["sonarrSeriesId"]})["data"]
    rows.sort(key=lambda row: (row["season"], row["episode"]))
    return [Episode(row, series) for row in rows if row.get("path")]

library_lock, library_kept = threading.Lock(), [0, {}]

def library(max_age=0):
    """Alle Folgen, je Serie. Das dauert etwas, deshalb darf es älter sein."""
    with library_lock:
        if not max_age or time.time() - library_kept[0] > max_age:
            ids, episodes = [series["sonarrSeriesId"] for series in all_series()], {}
            for i in range(0, len(ids), 50):
                for row in bazarr("episodes", {"seriesid[]": ids[i:i + 50]})["data"]:
                    if row.get("path"):
                        episodes.setdefault(row["sonarrSeriesId"], []).append(row)
            for rows in episodes.values():
                rows.sort(key=lambda row: (row["season"], row["episode"]))
            library_kept[:] = time.time(), episodes
        return library_kept[1]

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

class Foreign(dict):
    """Steht für alles, was Bazarr außer einfachen Werten gemerkt hat."""
    __hash__ = object.__hash__
    def __init__(self, *args, **kwargs):
        super().__init__()
    def __setstate__(self, state):
        pass
    def __call__(self, *args, **kwargs):
        return self
    def append(self, one):
        pass
    def extend(self, some):
        pass

class Plain(pickle.Unpickler):
    """Liest, ohne etwas anderes als [Foreign] anzulegen oder auszuführen."""
    def find_class(self, module, name):
        return Foreign

FORCED = re.compile(r"(?<![a-z])(forced|erzwungen)", re.I)
tracks_lock, tracks_kept = threading.Lock(), [0, None]

def forced_tracks():
    """Die Spuren in den Videos, die nur für fremdsprachige Stellen sind, als
    (Art, Nummer, Spur). Oft steht das nur im Namen der Spur, und den verrät
    Bazarr nicht, er steht aber in seiner Datenbank. None, wenn sie fehlt."""
    with tracks_lock:
        if time.time() - tracks_kept[0] > 300:
            found = set()
            try:
                store = sqlite3.connect("file:%s?mode=ro" % DATABASE, uri=True, timeout=10)
                try:
                    for kind, asked in (("episode", "SELECT sonarrEpisodeId, ffprobe_cache FROM table_episodes"),
                                        ("movie", "SELECT radarrId, ffprobe_cache FROM table_movies")):
                        for number, kept in store.execute(asked):
                            known = Plain(io.BytesIO(kept)).load() if kept else {}
                            for track in (known.get("ffprobe") or known.get("mediainfo") or {}).get("subtitle") or []:
                                if FORCED.search(str(track.get("name") or "")):
                                    found.add((kind, number, str(track.get("id"))))
                finally:
                    store.close()
            except (sqlite3.Error, pickle.UnpicklingError, AttributeError, TypeError, ValueError, EOFError, IndexError) as e:
                if tracks_kept[0] == 0:
                    print("Untertitel in den Videos zählen nicht mit, Bazarrs Datenbank fehlt:", repr(e), flush=True)
                found = None
            tracks_kept[:] = time.time(), found
        return tracks_kept[1]

def subtitles(video, language):
    """Die Dateien neben dem Video, ohne die nur für fremdsprachige Stellen, die
    ohne Hörgeschädigten-Text zuerst."""
    rows = [s for s in video.row.get("subtitles") or [] if s.get("path") and s.get("code2") == language and not s.get("forced")]
    return sorted(rows, key=lambda s: bool(s.get("hi")))

def languages_of(kind, row):
    """Die Sprachen mit vollem Untertitel: True als Datei daneben, False im Video."""
    forced, number, found = forced_tracks(), row["radarrId" if kind == "movie" else "sonarrEpisodeId"], {}
    for subtitle in row.get("subtitles") or []:
        beside = bool(subtitle.get("path"))
        if subtitle.get("forced") or not subtitle.get("code2"):
            continue
        if beside or forced is not None and (kind, number, str(subtitle.get("embedded_track_id"))) not in forced:
            found[subtitle["code2"]] = found.get(subtitle["code2"], False) or beside
    return found

def has(video, language):
    return language in languages_of(video.kind, video.row)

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
    found = subtitles(video, language)
    if found:
        library_kept[0] = 0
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
    try:
        video = find(wanted)
    except Problem as e:
        note(name_of(str(wanted.get("datei") or "ohne Namen")), language, str(e), "Anfrage", time.monotonic() - start)
        raise

    def remember(state):
        state["sprachen"][language] = state["sprachen"].get(language, 0) + 1
        if video.kind == "episode":
            key = str(video.series["sonarrSeriesId"])
            state["wahl"][key] = language
            state["serien"][key] = {"titel": video.series["title"], "zuletzt": time.time(), "woher": "Anfrage",
                                    "staffel": video.row["season"], "folge": video.row["episode"], "fertig": True}
    change_state(remember)
    there = subtitles(video, language)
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

# Geschaut ------------------------------------------------------------
# Plex meldet jede Wiedergabe hierher (Webhook), von zu Hause und unterwegs, von
# jedem Gerät. So ist bekannt, welche Serien und Filme angefangen sind.

heard_lock = threading.Lock()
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

def heard_movie(item, event, where):
    movie = movie_of(item)
    if movie is None:
        print("Geschaut: Film kennt Radarr nicht", flush=True)
        return

    def remember(state):
        films, now = state["filme"], time.time()
        seen = films.get(str(movie["id"])) or {}
        # Der Abspann nach einer Pause ist kein neuer Anfang.
        done = seen.get("fertig", False) and now - seen["zuletzt"] < 21600
        films[str(movie["id"])] = {"titel": movie["title"], "zuletzt": now, "woher": where,
                                   "fertig": event == "media.scrobble" or done}
        for old in [key for key, film in films.items() if not film["fertig"] and now - film["zuletzt"] > 30 * 86400]:
            del films[old]
    change_state(remember)
    print("Geschaut: %s %s %s" % (movie["title"], event, where), flush=True)

def heard_episode(item, event, where):
    found = series_of(item)
    if found is None:
        print("Geschaut: Serie kennt Sonarr nicht", flush=True)
        return
    series, season, number = found
    key = str(series["sonarrSeriesId"])

    def remember(state):
        seen = state["serien"].get(key) or {}
        # Wer im Abspann Pause macht, ist trotzdem fertig. Zu Hause fragt die App
        # selbst nach der laufenden Folge, da zählen nur die nächsten.
        done = seen.get("fertig", False) and (seen["staffel"], seen["folge"]) == (season, number)
        state["serien"][key] = {"titel": series["title"], "zuletzt": time.time(), "woher": where, "staffel": season,
                                "folge": number, "fertig": event == "media.scrobble" or done or where == "zu Hause"}
    change_state(remember)
    print("Geschaut: %s S%02dE%02d %s %s" % (series["title"], season, number, event, where), flush=True)

def heard(told):
    event, item = told.get("event"), told.get("Metadata") or {}
    where = "zu Hause" if (told.get("Player") or {}).get("local") else "unterwegs"
    if event not in ("media.play", "media.resume", "media.scrobble", "playback.started"):
        return
    with heard_lock:
        change_state(lambda state: state.__setitem__("plex", time.strftime("%d.%m. %H:%M") + ", " + where))
        try:
            if item.get("type") == "movie":
                heard_movie(item, event, where)
            elif item.get("type") == "episode":
                heard_episode(item, event, where)
        except (OSError, ValueError, KeyError, Problem) as e:
            print("Geschaut: nicht nachgesehen:", repr(e), flush=True)

# Am Abend ------------------------------------------------------------

def yesterday():
    """Gestern um Mitternacht. Was seitdem war, geht vor."""
    return time.mktime(time.strptime(time.strftime("%Y-%m-%d"), "%Y-%m-%d")) - 86400

def begun_movies(state):
    """Heute und gestern angefangene Filme, der letzte zuerst."""
    begun = {key: film["zuletzt"] for key, film in state["filme"].items()
             if not film["fertig"] and film["zuletzt"] >= yesterday()}
    movies = all_movies() if begun else []
    for movie in sorted((m for m in movies if str(m.id) in begun), key=lambda m: -begun[str(m.id)]):
        yield movie, standard_language(state)

def in_turn(queues):
    """Aus jeder Reihe eins, dann von vorn. None steht für schon Geladenes."""
    for some in itertools.zip_longest(*queues):
        yield from (one for one in some if one is not None)

def place(row):
    return row["season"], row["episode"]

def coming(state, series, seen, ahead):
    """Die nächsten Folgen einer angefangenen Serie. Unterwegs angefangen, zählt
    die laufende mit."""
    last, language = (seen["staffel"], seen["folge"]), language_for(state, series["sonarrSeriesId"])
    episodes = episodes_of(series)
    some = [episode for episode in episodes if place(episode.row) > last][:ahead]
    if not seen.get("fertig", True):
        some = [episode for episode in episodes if place(episode.row) == last] + some
    return [None if has(episode, language) else (episode, language) for episode in some] if language else []

def begun_series(state):
    """Die angefangenen Serien, die letzte zuerst."""
    known = {str(series["sonarrSeriesId"]): series for series in all_series()}
    return [(known[key], seen) for key, seen in sorted(state["serien"].items(), key=lambda item: -item[1]["zuletzt"]) if key in known]

def next_episodes(state):
    """Die nächsten Folgen der heute und gestern angefangenen Serien, reihum."""
    yield from in_turn([coming(state, series, seen, AHEAD) for series, seen in begun_series(state) if seen["zuletzt"] >= yesterday()])

def fresh_movies(state):
    """Filme, die heute und gestern dazukamen, der neueste zuerst."""
    for movie, added in newest_movies():
        if added < yesterday():
            return
        if not state["filme"].get(str(movie.id), {}).get("fertig"):
            yield movie, standard_language(state)

def in_all(state, video, series_id=None):
    """Das Video in jeder der festen Sprachen, außer die Serie soll nichts laden."""
    return [(video, language) for language in ALWAYS if state["wahl"].get(str(series_id)) != ""]

def newest_series():
    try:
        added = {series["id"]: str(series.get("added")) for series in arr("sonarr", "series")}
    except (OSError, ValueError, KeyError) as e:
        print("Sonarr sagt nicht, wann die Serien kamen:", e, flush=True)
        added = {}
    return sorted(all_series(), key=lambda s: (added.get(s["sonarrSeriesId"], ""), s["sonarrSeriesId"]), reverse=True)

def first_episodes(state):
    """Der Anfang aller Serien, die neueste zuerst, auch schon Geschautes."""
    episodes = library()
    for series in newest_series():
        for row in [row for row in episodes.get(series["sonarrSeriesId"], []) if row["season"] > 0][:FIRST]:
            yield from in_all(state, Episode(row, series), series["sonarrSeriesId"])

def older_movies(state):
    """Alle Filme, der neueste zuerst, auch schon geschaute."""
    for movie, _ in newest_movies():
        yield from in_all(state, movie)

def more_episodes(state):
    """Der Rest: von jeder Serie eine weitere Folge, dann von jeder die nächste.
    Angefangene Serien zuerst, dort ab der laufenden Folge, das Geschaute danach.
    Was schon geladen ist, behält seinen Platz in der Reihe, sonst wäre jeden
    Abend wieder dieselbe Serie vorn."""
    episodes, begun, queues = library(), begun_series(state), []
    others = [(series, None) for series in newest_series() if str(series["sonarrSeriesId"]) not in state["serien"]]
    for series, seen in begun + others:
        rows = [row for row in episodes.get(series["sonarrSeriesId"], []) if row["season"] > 0][FIRST:]
        if seen:
            rows.sort(key=lambda row: place(row) < (seen["staffel"], seen["folge"]))
        queues.append([in_all(state, Episode(row, series), series["sonarrSeriesId"]) for row in rows])
    for some in in_turn(queues):
        yield from some

def newest_movies():
    """Die Filme mit dem Zeitpunkt, zu dem sie kamen, der neueste zuerst."""
    added = {}
    try:
        for movie in arr("radarr", "movie"):
            came = str((movie.get("movieFile") or {}).get("dateAdded") or "")[:19]
            added[movie["id"]] = calendar.timegm(time.strptime(came, "%Y-%m-%dT%H:%M:%S")) if came else 0
    except (OSError, ValueError, KeyError) as e:
        print("Radarr sagt nicht, wann die Filme kamen:", e, flush=True)
    movies = sorted(all_movies(), key=lambda movie: (added.get(movie.id, 0), movie.id), reverse=True)
    return [(movie, added.get(movie.id, 0)) for movie in movies]

def coming_up(state):
    """Was der Reihe nach geladen wird, mit dem Grund, jedes nur einmal. Wozu es
    in der Sammlung schon einmal nichts gab, kommt erst nach allem anderen
    wieder, sonst gingen irgendwann alle Versuche eines Abends dafür drauf."""
    had, again = set(), []
    for why, source in (("angefangener Film", begun_movies), ("nächste Folge", next_episodes), ("neuer Film", fresh_movies),
                        ("Serienanfang", first_episodes), ("älterer Film", older_movies), ("weitere Folge", more_episodes)):
        for video, language in source(state):
            key = "%s %s %s" % (video.kind, video.id, language)
            if not language or key in had or has(video, language):
                continue
            had.add(key)
            tried = state["nichts"].get(key, 0)
            if time.time() - tried < REST_DAYS * 86400:
                continue
            if tried and source in (first_episodes, older_movies, more_episodes):
                again.append((tried, (key, video, language, why)))
            else:
                yield key, video, language, why
    yield from (one for _, one in sorted(again, key=lambda item: item[0]))

def evening():
    loaded, tries, troubles = 0, 0, 0
    ended = "nichts mehr zu tun"
    try:
        for key, video, language, why in coming_up(read_state()):
            if tries >= MAX_TRIES:
                raise Problem("genug gesucht")
            tries, start = tries + 1, time.monotonic()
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
                    change_state(lambda s: s["nichts"].__setitem__(key, time.time()))
            note(video.title, language, result, why, time.monotonic() - start)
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

# Übersicht ------------------------------------------------------------

LANGUAGES = {"de": "Deutsch", "en": "Englisch"}
RESULTS = {"geladen": "geladen", "schon da": "war schon da", "keiner": "nichts gefunden", "limit": "Tageslimit erreicht",
           "bazarr": "Bazarr antwortet nicht", "kennt-ich-nicht": "Video nicht erkannt"}

STYLE = """*{box-sizing:border-box}body{font:16px/1.4 system-ui,sans-serif;background:#111;color:#eee;max-width:900px;margin:0 auto;padding:16px}
h1{font-size:26px;margin:4px 0 14px}h3{font-size:15px;color:#aaa;margin:16px 0 4px}p{margin:10px 0;color:#bbb}
button{font:inherit;color:#fff;background:#2b5fd9;border:0;border-radius:10px;padding:10px 16px;cursor:pointer}
select,input{font:inherit;font-size:15px;color:#fff;background:#333;border:0;border-radius:8px;padding:7px 10px;max-width:100%}input{width:100%;margin:8px 0}
.kacheln{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:10px}.kacheln div{background:#1c1c1c;border-radius:12px;padding:12px 14px}
.kacheln b{display:block;font-size:20px}.kacheln span,small{color:#999;font-size:13px}.leiste{display:flex;flex-wrap:wrap;gap:12px;align-items:center;margin:14px 0}
details{background:#1c1c1c;border-radius:12px;margin:10px 0;padding:0 14px}summary{cursor:pointer;padding:12px 0;font-weight:600}
summary i{font-style:normal;font-weight:400;color:#999;margin-left:6px}.inhalt{padding-bottom:12px}details details{background:#262626;margin:6px 0}
details details details{background:#303030}.z{display:flex;gap:10px;align-items:center;justify-content:space-between;padding:7px 0;border-top:1px solid #333}
.z small{display:block}.r{text-align:right;flex:none;max-width:55%}.m{display:inline-block;font-size:12px;border-radius:6px;padding:2px 7px;margin:1px 0 1px 4px;background:#2b5fd9;color:#fff}
.m.e{background:none;box-shadow:inset 0 0 0 1px #777;color:#ccc}.m.n{background:#5a2a2a}.weg{display:none}"""

SCRIPT = """const $=(s,e=document)=>e.querySelector(s),merk=()=>JSON.parse(sessionStorage.offen||'[]');
async function holen(u){const a=await fetch(u);if(!a.ok)throw 0;return a.text()}
document.addEventListener('toggle',async e=>{const d=e.target;
 if(d.id){const m=merk().filter(x=>x!=d.id);if(d.open)m.push(d.id);sessionStorage.offen=JSON.stringify(m)}
 if(!d.open||!d.dataset.url||d.dataset.da)return;d.dataset.da=1;const i=$('.inhalt',d);i.textContent='Wird geladen …';
 try{i.innerHTML=await holen(d.dataset.url)}catch{i.textContent='Ging nicht. Zu- und wieder aufklappen.';delete d.dataset.da}},true);
async function wahl(s){s.disabled=true;let ok=false;
 try{ok=(await fetch('/sprache',{method:'POST',body:new URLSearchParams({serie:s.dataset.serie,sprache:s.value})})).ok}catch{}
 s.disabled=false;if(!ok)alert('Nicht gespeichert');else document.querySelectorAll('select[data-serie=\"'+s.dataset.serie+'\"]').forEach(x=>x.value=s.value)}
function suchen(f){const w=f.value.toLowerCase();document.querySelectorAll('#bestand [data-name]').forEach(x=>x.classList.toggle('weg',!x.dataset.name.includes(w)))}
let lief=false;async function stand(){try{$('#stand').innerHTML=await holen('/stand')}catch{$('#stand').textContent='Keine Verbindung'}
 const l=!!$('#laeuft');if(lief&&!l)location.reload();lief=l;if(l)setTimeout(stand,5000)}
stand();merk().forEach(i=>{const d=document.getElementById(i);if(d)d.open=true});"""

def e(text):
    return html.escape(str(text), True)

def line(title, small="", right=""):
    return "<div class=z><div>%s%s</div><div class=r>%s</div></div>" % (e(title), "<small>%s</small>" % e(small) if small else "", right)

def fold(title, count, inside, name="", url="", open_=False, find_by=""):
    """Etwas zum Aufklappen. Mit [url] kommt der Inhalt erst dann."""
    return "<details%s%s%s%s><summary>%s<i>%s</i></summary><div class=inhalt>%s</div></details>" % (
        " id='%s'" % e(name) if name else "", " data-url='%s'" % e(url) if url else "", " open" if open_ else "",
        " data-name='%s'" % e(find_by.lower()) if find_by else "", e(title), count, inside)

def language_choice(state, key):
    """key ist eine Serie oder "standard"."""
    if key == "standard":
        chosen, first, last = state["standard"] or "auto", "automatisch (%s)", {}
        now = usual_language(state)
    else:
        chosen, first, last = state["wahl"].get(key, "auto"), "Standard (%s)", {"": "nicht laden"}
        now = standard_language(state)
    names = {"auto": first % LANGUAGES.get(now, now or "noch keine"), **LANGUAGES}
    names.update({chosen: names.get(chosen, chosen)} if chosen else {})
    names.update(last)
    return "<select data-serie='%s' onchange='wahl(this)'>%s</select>" % (e(key), "".join(
        "<option value='%s'%s>%s</option>" % (e(code), " selected" if code == chosen else "", e(name)) for code, name in names.items()))

def choose_language(form):
    """Von der Übersicht. Die letzte Wahl zählt, ob dort oder in der App."""
    key, language = form.get("serie", [""])[0], form.get("sprache", [""])[0]
    if language not in ("", "auto") and not (language.isascii() and language.isalpha() and len(language) == 2):
        return False
    if key == "standard":
        change_state(lambda state: state.__setitem__("standard", "" if language == "auto" else language))
    elif not key.isdigit():
        return False
    elif language == "auto":
        change_state(lambda state: state["wahl"].pop(key, None))
    else:
        change_state(lambda state: state["wahl"].__setitem__(key, language))
    return True

def marks(kind, row):
    """Deutsch und Englisch, sonst nichts: blau als Datei daneben, umrandet im Video."""
    return {code: beside for code, beside in languages_of(kind, row).items() if code in ALWAYS}

def show_marks(found):
    return "".join("<span class='m%s'>%s</span>" % ("" if beside else " e", e(code.upper())) for code, beside in sorted(found.items())) \
        or "<span class='m n'>ohne</span>"

def by_day(entries, why):
    """Verlauf, je Tag zum Aufklappen, der letzte Tag ist offen."""
    days = {}
    for entry in entries:
        days.setdefault(entry["zeit"][:6], []).append(entry)
    names = {time.strftime("%d.%m.", time.localtime(time.time() - 86400 * i)): n for i, n in ((1, "Gestern"), (0, "Heute"))}
    return "".join(fold(names.get(day, day), len(some), "".join(line(
        entry["titel"], "%s Uhr · %s · %s s" % (entry["zeit"][7:], why(entry), str(entry["sekunden"]).replace(".", ",")),
        "<span class='m%s'>%s</span>" % ("" if entry["ergebnis"] in ("geladen", "schon da") else " n", e(entry["sprache"].upper())))
        for entry in some), open_=i == 0) for i, (day, some) in enumerate(days.items())) or "<p>Noch nichts.</p>"

def show_state():
    state, today = read_state(), time.strftime("%d.%m.")
    try:
        limit = "erreicht" if limit_reached() else "noch frei"
    except Problem:
        limit = "Bazarr antwortet nicht"
    loaded = [entry for entry in state["liste"] if entry["ergebnis"] == "geladen" and entry["zeit"].startswith(today)]
    asked = sum(entry["grund"] == "Anfrage" for entry in loaded)
    tile = lambda head, text: "<div><span>%s</span><b>%s</b></div>" % (e(head), e(text))
    return ("<div class=kacheln>" + tile("Heute geladen", len(loaded)) + tile("Tageslimit", limit)
            + tile("Nächster Lauf", AT + " Uhr") + tile("Davon angefragt", asked) + "</div>"
            + ("<p id=laeuft><b>Es wird gerade geladen …</b></p>" if evening_lock.locked() else "")
            + "<p>Letzter Lauf: %s<br>Letzte Wiedergabe, die Plex gemeldet hat: %s</p>" % (
                e(state["abend"] or "noch nie"), e(state["plex"] or "noch nie")))

def show_plan():
    """Die nächsten zwanzig, so viele gehen etwa an einem Tag."""
    rows = [line("%d. %s" % (i, video.title), why, show_marks({language: True}))
            for i, (_, video, language, why) in enumerate(itertools.islice(coming_up(read_state()), 20), 1)]
    return "".join(rows) or "<p>Es ist alles geladen.</p>"

def show_library():
    episodes, series = library(300), sorted(all_series(), key=lambda s: s["title"].lower())
    movies = sorted(all_movies(), key=lambda m: m.title.lower())
    def summary(rows):
        counts = {}
        for row in rows:
            for code in marks("episode", row):
                counts[code] = counts.get(code, 0) + 1
        return "%d Folgen %s" % (len(rows), "".join("<span class='m e'>%s %d</span>" % (e(c.upper()), n) for c, n in sorted(counts.items())))
    return ("<p><span class=m>EN</span> als Datei &nbsp; " + ("<span class='m e'>EN</span> im Video. Erzwungene zählen nicht.</p>"
            if forced_tracks() is not None else "Die im Video zählen noch nicht mit, dafür fehlt der Zugriff auf Bazarrs Datenbank.</p>")
            + "<input placeholder='Serie oder Film suchen' oninput='suchen(this)'>"
            + "<h3>Serien (%d)</h3>" % len(series)
            + "".join(fold(s["title"], summary(episodes.get(s["sonarrSeriesId"], [])), "", url="/bestand?serie=%d" % s["sonarrSeriesId"],
                           find_by=s["title"]) for s in series)
            + "<h3>Filme (%d)</h3>" % len(movies)
            + "".join("<div data-name='%s'>%s</div>" % (e(m.title.lower()), line(m.title, "", show_marks(marks("movie", m.row)))) for m in movies))

def show_series(series_id):
    seasons = {}
    for row in library(300).get(series_id, []):
        seasons.setdefault(row["season"], []).append(row)
    return ("<div class=z><div>Sprache, wenn angefangen</div><div class=r>%s</div></div>" % language_choice(read_state(), str(series_id))
            + "".join(fold("Staffel %d" % season if season else "Extras", "%d von %d mit Untertitel" % (sum(bool(marks("episode", row)) for row in rows), len(rows)),
                           "".join(line("%d. %s" % (row["episode"], row["title"]), "", show_marks(marks("episode", row))) for row in rows))
                      for season, rows in seasons.items()))

def show_begun(state):
    where = lambda seen: "S%02dE%02d" % (seen["staffel"], seen["folge"])
    when = lambda seen: time.strftime("%d.%m.", time.localtime(seen["zuletzt"])) + " · " + seen.get("woher", "unterwegs")
    latest = lambda some: sorted(some, key=lambda item: -item[1]["zuletzt"])
    return ("".join(line(seen["titel"], "%s · %s" % (where(seen), when(seen)), language_choice(state, key)) for key, seen in latest(state["serien"].items()))
            + "".join(line(film["titel"], "Film · %s · %s" % ("fertig geschaut" if film["fertig"] else "angefangen", when(film)))
                      for _, film in latest(state["filme"].items())[:30])) or "<p>Noch nichts.</p>"

def page():
    state = read_state()
    loaded = [entry for entry in state["liste"] if entry["ergebnis"] == "geladen"]
    asked = [entry for entry in state["liste"] if entry["grund"] == "Anfrage"]
    missed = [entry for entry in state["liste"] if entry["grund"] != "Anfrage" and entry["ergebnis"] != "geladen"]
    reason = lambda entry: "Vorrat" if entry["grund"] == "Abend" else entry["grund"]
    result = lambda entry: RESULTS.get(entry["ergebnis"], entry["ergebnis"])
    return ("<!doctype html><html lang=de><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>"
            "<title>Plezy Untertitel</title><style>" + STYLE + "</style><h1>Plezy Untertitel</h1><div id=stand><p>Wird geladen …</p></div>"
            "<div class=leiste><form method=post action=/abend><button>Jetzt auf Vorrat laden</button></form>"
            "<label>Standardsprache " + language_choice(state, "standard") + "</label></div>"
            "<p>Die Sprache gilt für Angefangenes und neue Filme. Alles andere kommt nach und nach auf Deutsch und Englisch.</p>"
            + fold("Angefangen und geschaut", len(state["serien"]) + min(len(state["filme"]), 30), show_begun(state), "angefangen")
            + fold("Als Nächstes dran", "", "", "plan", "/plan")
            + fold("Heruntergeladen", len(loaded), by_day(loaded, reason), "geladen")
            + fold("Angefragt", len(asked), by_day(asked, result), "angefragt")
            + fold("Auf Vorrat gesucht, nichts gefunden", len(missed), by_day(missed, reason), "leer")
            + fold("Alles auf dem Server", "", "", "bestand", "/bestand")
            + "<script>" + SCRIPT + "</script></html>")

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
        path, _, query = self.path.partition("?")
        series_id = parse_qs(query).get("serie", [""])[0]
        show = {"/": page, "/stand": show_state, "/plan": show_plan,
                "/bestand": (lambda: show_series(int(series_id))) if series_id.isdigit() else show_library}.get(path)
        if show is None:
            return self.reply(404, "nicht gefunden")
        try:
            self.reply(200, show(), "text/html; charset=utf-8")
        except Problem as problem:
            self.reply(502, str(problem))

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
            return self.reply(204)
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
