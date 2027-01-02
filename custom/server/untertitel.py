# Nimmt die Untertitel-Wünsche der App an und reicht sie an Bazarr weiter.
# Kommt ein Film oder eine Folge dazu, sucht es sofort. Um 23:30 Uhr lädt es mit dem Rest vom Tageslimit auf Vorrat: http://10.1.1.3:8097
import base64, bisect, calendar, collections, concurrent.futures, datetime, decimal, email, html, io, itertools, json, math, os, pickle, re, sqlite3, threading, time, zipfile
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
# In diesen Stunden prüft es auch, was schon länger da ist.
NIGHT = [int(hour) for hour in os.environ.get("NACHTS", "2-8").split("-")]
# So viele Suchen je Abend, damit nicht die ganze Sammlung durchläuft,
# und so lange Ruhe für etwas, wozu es nichts gab.
MAX_TRIES, REST_DAYS = int(os.environ.get("VERSUCHE", "300")), 7
# So viele Folgen voraus bei angefangenen Serien, so viele vom Anfang jeder
# anderen, und so viele Einträge im Verlauf.
AHEAD, FIRST, KEEP = 10, 5, 2500
# In diesen Sprachen soll am Ende alles da sein, was es gibt.
ALWAYS = "de", "en"
PROFILE = "Nur auf Anfrage (Plezy)"
STATE = os.path.join(DATA, "stand.json")
os.makedirs(DATA, exist_ok=True)
state_lock, load_lock = threading.Lock(), threading.Lock()

class Problem(Exception):
    """kennt-ich-nicht, keiner, limit, pause oder bazarr"""
    # Haben alle Anbieter gesucht? Sonst lohnt es sich morgen noch einmal.
    sure = True
    # Wer gesucht hat, wenn es nicht alle waren.
    asked = ()

# Gedächtnis ----------------------------------------------------------

def read_state():
    try:
        with open(STATE, encoding="utf-8") as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = {}
    for key, empty in (("serien", {}), ("filme", {}), ("sprachen", {}), ("wahl", {}),
                       ("nichts", {}), ("gesucht", {}), ("liste", []), ("abend", ""), ("knopf", ""), ("neues", ""), ("frisch", {}), ("plex", ""), ("tempo", {}), ("ton", {}), ("passt", {}), ("hand", {}), ("getauscht", {}), ("vertauscht", {}), ("selbst", {}), ("werbung", {}), ("punkte", 0), ("punkte_film", 0)):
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

# Was gerade geschieht, für die Übersicht: Titel, Schritt, Prozent, Beginn.
live, just_done = {"titel": "", "schritt": "", "prozent": None, "seit": 0}, []

def step(text, percent=None, title=None):
    if title and title != live["titel"]:
        live.update(titel=title, seit=time.monotonic())
    live.update(schritt=text, prozent=percent)

def step_of(job):
    """Der Schritt, den Bazarr zu einem Auftrag nennt. LAPSE meldet dort Prozente."""
    said, most = str(job.get("progress_message") or ""), job.get("progress_max") or 0
    share = min(100, 100 * (job.get("progress_value") or 0) // most) if most else None
    if job.get("status") == "pending":
        return "Wartet in Bazarr", None
    return {"Listening to the audio": "Hört die Tonspur ab"}.get(said, "Gleicht mit dem Ton ab"), share

def finished(title, result):
    """Eine Zeile unter [live], die neueste zuerst. Die Nummer sagt der Seite, dass es Neues gibt."""
    just_done.insert(0, (just_done[0][0] + 1 if just_done else int(time.time()), time.strftime("%H:%M"), title, result))
    del just_done[5:]
    # Die Prüfung am Ton hat oft schon denselben Titel und räumt selbst auf.
    if live["titel"] == title and not sound_lock.locked():
        live.update(titel="", schritt="", prozent=None)

def note(title, language, result, why, seconds, provider=""):
    entry = {"zeit": time.strftime("%d.%m. %H:%M"), "titel": title, "sprache": language,
             "ergebnis": result, "grund": why, "sekunden": round(seconds, 1), "von": provider}
    change_state(lambda s: s["liste"].insert(0, entry) or s["liste"].__delitem__(slice(KEEP, None)))
    print(entry["zeit"], why, language, title, "->", result, entry["sekunden"], "s", flush=True)
    finished("%s %s" % (title, language.upper()), RESULTS.get(result, result) + (" · " + PROVIDERS.get(provider, provider) if provider else ""))

def usual_language(state):
    """Die am häufigsten angeforderte."""
    return max(state["sprachen"], key=state["sprachen"].get, default="")

def language_for(state, series_id):
    """Die Sprache einer Serie. Leer heißt: nichts auf Vorrat."""
    return state["wahl"].get(str(series_id), usual_language(state))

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

def lapse_on():
    try:
        return config("subsync").get("engine") == "lapse"
    except OSError:
        return False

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

# Serie, Jahr, Staffel und Folge zusammen sind 86 von 100 Punkten, Titel und Jahr
# eines Films 55. Bazarr verlangt von sich aus 90 und 70, also auch noch dieselbe
# Veröffentlichung. Die gibt es auf Deutsch oft nicht, und ob die Zeiten stimmen,
# prüft danach der Ton.
POINTS = (("punkte", "minimum_score", 85, "episode"), ("punkte_film", "minimum_score_movie", 55, "movie"))

def ask_for_less():
    """Senkt einmal Bazarrs Mindestpunktzahlen. Stellt sie jemand später wieder
    hoch, bleibt es dabei. Wozu es bisher nichts gab, wird neu gesucht."""
    for done, name, enough, kind in POINTS:
        while not read_state()[done]:
            try:
                before = int(config("general")[name])
                if before > enough:
                    bazarr("system/settings", method="POST", form={"settings-general-" + name: enough})
                    if int(config("general")[name]) != enough:
                        raise ValueError("nicht übernommen")
            except (Problem, OSError, KeyError, ValueError) as e:
                print("Mindestpunktzahl nicht gesenkt:", name, repr(e), flush=True)
                time.sleep(300)
                continue
            def remember(state):
                state[done] = before
                if before > enough:
                    for kept in (state["nichts"], state["gesucht"]):
                        for key in [key for key in kept if key.startswith(kind + " ")]:
                            del kept[key]
            change_state(remember)
            print("Mindestpunktzahl:", name, before, "→", min(before, enough), flush=True)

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
        return {("datetime", "timedelta"): datetime.timedelta, ("decimal", "Decimal"): decimal.Decimal}.get((module, name), Foreign)

FORCED = re.compile(r"(?<![a-z])(forced|erzwungen)", re.I)
tracks_lock, tracks_kept = threading.Lock(), [0, None]
# Bilder pro Sekunde und Länge der Videos, aus derselben Datenbank.
pace = {}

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
                            about = known.get("ffprobe") or known.get("mediainfo") or {}
                            length, rate = about.get("duration"), ((about.get("video") or [{}])[0]).get("frame_rate")
                            if isinstance(length, datetime.timedelta) and isinstance(rate, (int, float, decimal.Decimal)):
                                pace[kind, number] = float(rate), length.total_seconds()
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

def wanted_for(kind, row):
    """Welche Untertitel es geben soll. Ein Video, das nur deutschen Ton hat,
    braucht keinen englischen. Nennt Bazarr den Ton nicht, gelten beide."""
    spoken = {one.get("code2") for one in row.get("audio_language") or []}
    return ("de",) if spoken == {"de"} else ALWAYS

def has(video, language):
    return language in languages_of(video.kind, video.row)

def providers():
    """Die Anbieter in Bazarr mit True, wenn sie frei sind, sonst mit dem Grund."""
    return {p["name"]: p.get("status") == "Good" or str(p.get("status")) for p in bazarr("providers")["data"]}

def nobody_left(found):
    """limit oder pause, wenn gerade kein Anbieter mehr etwas herausgibt."""
    if not found or True in found.values():
        return None
    return "limit" if any("LimitExceeded" in why for why in found.values()) else "pause"

def ask_again():
    """Bazarr merkt sich ein volles Limit sechs Stunden lang, auch wenn längst ein
    neuer Tag ist oder das Konto jetzt mehr darf. Danach fragt es wieder nach."""
    bazarr("providers", {"action": "reset"}, "POST")

def limit_reached():
    return nobody_left(providers()) == "limit"

def origin(video, language, path):
    """Der Eintrag in Bazarrs Verlauf, mit dem Anbieter. Leer, wenn die Datei
    jemand selbst hochgeladen hat, auch wenn dort vorher eine andere lag."""
    if by_myself(video, language, path):
        return {}
    rows = bazarr(video.kind + "s/history", {video.kind + "id" if video.kind == "episode" else "radarrid": video.id, "length": 20})["data"]
    return next((row for row in rows if row.get("subtitles_path") == path and row.get("provider") not in (None, "", "manual")
                 and (row.get("language") or {}).get("code2") == language), {})

def minutes_of(video):
    try:
        its = arr("radarr", "movie/%d" % video.id) if video.kind == "movie" else arr("sonarr", "series/%d" % video.series["sonarrSeriesId"])
        return int(its.get("runtime") or 0) or 30
    except (OSError, ValueError, KeyError, Problem) as e:
        print("Länge unbekannt:", video.title, repr(e), flush=True)
        return 30

def too_short(video, path):
    """Nur für fremdsprachige Stellen oder Lieder, auch wenn der Anbieter das
    nicht dazusagt: weniger als zwei Zeilen in drei Minuten, oder drei Viertel
    des Videos ganz ohne Text."""
    return too_few(video, lines_of(path))

def too_few(video, lines):
    minutes = minutes_of(video)
    return len(lines) * 3 < minutes * 2 or len({int(line[0] // 60) for line in lines}) * 4 < minutes

def refuse(video, language, path, row):
    """Bazarr löscht die gerade geladene Datei und nimmt sie nie wieder."""
    print("Kommt weg:", video.title, language, row.get("provider"), flush=True)
    ids = {"radarrid": video.id} if video.kind == "movie" else {"seriesid": video.series["sonarrSeriesId"], "episodeid": video.id}
    bazarr(video.kind + "s/blacklist", {**ids, "provider": row["provider"], "subs_id": row["subs_id"],
                                        "language": language, "subtitles_path": path}, "POST")

def search(video, language):
    """Lässt Bazarr suchen und speichern und wartet, bis es fertig ist."""
    before = max((job["job_id"] for job in bazarr("system/jobs")["data"]), default=0)
    step("Sucht bei den Anbietern", title="%s %s" % (video.title, language.upper()))
    video.ask(language)
    until = time.monotonic() + 120
    while time.monotonic() < until:
        time.sleep(0.3)
        jobs = [job for job in bazarr("system/jobs")["data"]
                if job["job_id"] > before and str(job["job_name"]).startswith("Search")]
        if jobs and all(job["status"] not in ("pending", "running") for job in jobs):
            break
    video.again()

def load(video, language):
    """Der geladene Untertitel. Ist er zu kurz, der nächstbeste, höchstens zwei."""
    with load_lock:
        for _ in range(2):
            old = {subtitle["path"] for subtitle in subtitles(video, language)}
            search(video, language)
            found = subtitles(video, language)
            if not found:
                break
            library_kept[0] = 0
            new = [subtitle for subtitle in found if subtitle["path"] not in old]
            if not new:
                return found[0]
            path = new[0]["path"]
            row = origin(video, language, path)
            step("Geladen%s, wird geprüft" % (" von " + PROVIDERS.get(row["provider"], row["provider"]) if row.get("provider") else ""))
            if not row.get("subs_id") or not too_short(video, path):
                try:
                    fit_pace(video, language, path)
                except (Problem, KeyError, TypeError, ValueError) as e:
                    print("Tempo ungeprüft:", video.title, language, repr(e), flush=True)
                change_state(lambda s: (s["passt"].pop(key_of(video, language), None), s["selbst"].pop(key_of(video, language), None)))
                # Was jemand gerade sehen will, zuerst.
                just_loaded.insert(len(just_loaded) if evening_lock.locked() else 0, (video, language))
                return {**new[0], "von": row.get("provider") or ""}
            refuse(video, language, path, row)
            step("Hatte zu wenig Zeilen, sucht den nächsten")
            video.again()
    state = providers()
    problem = Problem(nobody_left(state) or "keiner")
    problem.sure = all(free is True for free in state.values())
    problem.asked = [name for name, free in state.items() if free is True]
    raise problem

def srt(lines):
    return "\n".join("%d\n%s --> %s\n%s\n" % (i, stamp(round(a * 1000)), stamp(round(b * 1000)), said) for i, (a, b, said) in enumerate(lines, 1))

# Werbung ---------------------------------------------------------------
# Viele Untertitel tragen Links auf Seiten oder Übersetzer, oft am Anfang und am
# Ende. Die Zeilen kommen weg. Steigt AD_RULES, wird alles noch einmal durchgesehen.

AD_RULES = 3
ENDINGS = r"(?:com|org|net|de|tv|to|info|io|me|cc|eu|ru|at|ch|link|app|xyz|site|online)\b"
# Diese Seiten nennt niemand in einem Film.
AD_SITE = re.compile(r"open[\s._-]?subtitles|osdb\.link|addic7ed|subscene|podnapisi|subsource|subdl\.|tvsubtitles|tv-?subs\b|subcentral|tv4user|hiqve|titlovi|yify|\byts\b|subtitlecat|subf2m|psa\.?rips", re.I)
AD_HTTP = re.compile(r"https?\s?:\s?/\s?/", re.I)
AD_LINK = re.compile(r"\bwww\s?\.\s?[\w-]", re.I)
AD_NAME = re.compile(r"\b[\w-]{2,}\." + ENDINGS, re.I)
AD_WORD = re.compile(r"subtitle|untertitel|\bsubs?\b|\bsync|resync|correct(?:ed|ions?)\b|korrektur|korrigiert|übersetz|translat|transcri|ripped|encoded|download|advertis|werbung|vip[ -]member|"
                     r"browser|rate this|casino|torrent|watch .*(?:online|movies|free)|(?:filme|serien) .*(?:online|kostenlos)|brought to you|präsentiert von|besuch\w* (?:uns|unsere)|visit (?:us|our)", re.I)

def without_ads(lines):
    """Die Zeilen ohne Werbung und was wegfiel: von, Text, bis. Immer der ganze
    Block, um den Link herum steht meist noch mehr davon, und was direkt daneben
    nach Werbung klingt („Untertitel von ...“). Ein fremdes www
    mitten im Film könnte jemand vorlesen oder es ist ein Schild, das bleibt. Ein
    http:// spricht niemand aus, das ist immer Werbung."""
    ads, plain_of = set(), lambda i: re.sub(r"<[^>]*>", "", lines[i][2]).strip()
    for i, (start, _, said) in enumerate(lines):
        edge = i < 3 or i >= len(lines) - 5 or start < 180 or start > lines[-1][0] - 180
        if AD_SITE.search(said) or AD_HTTP.search(said) or AD_LINK.search(said) and (edge or AD_WORD.search(said)) or AD_NAME.search(said) and AD_WORD.search(said) or re.fullmatch(r"https?:?/?", plain_of(i)):
            ads.add(i)
    for way in (1, -1):
        for i in sorted(ads):
            # Manche tippen den Link Buchstabe für Buchstabe ein: h, ht, htt ...
            while 0 <= i + way < len(lines) and (i + way in ads or AD_WORD.search(lines[i + way][2]) or plain_of(i).startswith(plain_of(i + way) or " ")):
                i += way
                ads.add(i)
    return [line for i, line in enumerate(lines) if i not in ads], [(lines[i][0], lines[i][2], lines[i][1]) for i in sorted(ads)]

def strip_ads(video, language, path):
    """Nimmt die Werbung aus einer Datei. Gibt zurück, wie viele Stellen es waren."""
    lines = lines_of(path)
    kept, gone = without_ads(lines)
    if not gone or len(kept) < 10 or len(gone) > 30:
        return 0
    step("Entfernt Links und Werbung")
    try:
        changed = put(video, language, path, kept)
    except (Problem, OSError) as e:
        # Daran soll die Prüfung am Ton nicht hängen bleiben.
        changed = print("Werbung:", repr(e), flush=True)
    if not changed:
        print("Werbung bleibt, die Datei lässt sich nicht ersetzen:", video.title, language, flush=True)
        return 0
    until = time.monotonic() + 30
    while lines_of(path) == lines and time.monotonic() < until:
        time.sleep(0.5)
    print("Werbung entfernt:", video.title, language, len(gone), flush=True)
    with ads_lock:
        found = removed_ads()
        found.insert(0, {"titel": video.title, "sprache": language, "datei": name_of(path), "wann": time.strftime("%d.%m. %H:%M"), "stellen": gone})
        with open(ADS + ".neu", "w", encoding="utf-8") as f:
            json.dump(found, f, ensure_ascii=False, indent=1)
        os.replace(ADS + ".neu", ADS)
    return len(gone)

ADS, ads_lock = os.path.join(DATA, "werbung.json"), threading.Lock()

def removed_ads():
    """Aus welchen Dateien welcher Satz verschwand, das Neueste zuerst."""
    try:
        with open(ADS, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return []

def note_ads(some):
    """Merkt sich, welche Dateien durchgesehen sind: Datei → Zahl der Stellen."""
    def remember(state):
        known = state["werbung"]
        if known.get("regeln") != AD_RULES:
            known.update(regeln=AD_RULES, dateien=[])
        known["dateien"] = sorted({*known["dateien"], *some})
    change_state(remember)

swept = [0]

def sweep_ads():
    """Sieht einmal alles durch, was schon da ist. Das ist nur Text, der ganze Bestand dauert Minuten."""
    if time.time() - swept[0] < 600:
        return
    known, before = read_state()["werbung"], len(removed_ads())
    done, some = set(known.get("dateien", ()) if known.get("regeln") == AD_RULES else ()), {}
    series = {one["sonarrSeriesId"]: one for one in all_series()}
    videos = all_movies() + [Episode(row, series[one]) for one, rows in library(600).items() if one in series for row in rows]
    for video in videos:
        for language in ALWAYS:
            for subtitle in subtitles(video, language):
                if wishes or quitting or halt or evening_lock.locked():
                    return note_ads(some) if some else None
                file = file_of(video, subtitle["path"])
                if file in done:
                    continue
                step("Sucht nach Links und Werbung", title="%s %s" % (video.title, language.upper()))
                try:
                    some[file] = strip_ads(video, language, subtitle["path"])
                except (Problem, OSError, KeyError, TypeError, ValueError, IndexError) as e:
                    # Unlesbar, das ändert sich so schnell nicht.
                    some[file] = 0
                    print("Werbung ungeprüft:", video.title, language, repr(e), flush=True)
                if len(some) >= 50:
                    note_ads(some)
                    some = {}
    if some:
        note_ads(some)
    if len(removed_ads()) > before:
        finished("Links und Werbung", "aus %d Untertiteln entfernt" % (len(removed_ads()) - before))
    swept[0] = time.time()

answered = collections.deque(maxlen=30)

def is_long(lines):
    return lines[-1][0] > 4500

def patience():
    """Wie lange eine Antwort zu einem Stück dauern darf. Findet LAPSE nichts Klares,
    probiert es am ganzen Film alles durch, das dauert zehnmal so lange und hilft
    selten. Gemessen am schnellen Viertel der letzten Antworten, falls der Server viel zu tun hat."""
    return max(8, 3 * sorted(answered)[len(answered) // 4]) if len(answered) >= 4 else 20

def ask_lapse(video, track, lines, limit=None):
    """Fragt LAPSE selbst nach ein paar Zeilen (von, bis, Text). Was es antwortet,
    schreibt niemand in eine Datei. Nach [limit] Sekunden ist Schluss, dann gibt es
    keine Antwort. LAPSE hört auf, sobald niemand mehr zuhört. [track] ist die
    Nummer der Tonspur, oder "s:0" für einen Untertitel im Video."""
    start, far = time.monotonic(), ""
    where = {"sub_track": int(track[2:])} if isinstance(track, str) else {"audio_track": track, "no_embedded": track is not None}
    body = json.dumps({"video": video.row["path"], "subtitle": base64.b64encode(srt(lines).encode("utf-8")).decode(), "filename": "stueck.srt", **where})
    try:
        request = Request(config("subsync")["lapse_url"].rstrip("/") + "/api/sync", body.encode(), headers={"Content-Type": "application/json"})
        with urlopen(request, timeout=120) as response:
            for line in response:
                told = json.loads(line) if line.strip() else {}
                far = "%s %s %%" % (told["phase"], told.get("progress")) if told.get("phase") else far
                if quitting:
                    # Eine neue Fassung wartet. Ein langer Film hielte sie sonst eine halbe Stunde auf.
                    return {"error": "unterbrochen"}
                if limit and time.monotonic() - start > limit and "done" not in told:
                    return {}
                if "done" in told or "error" in told:
                    answered.append(time.monotonic() - start) if limit else None
                    return told.get("done") or {"error": "%s (%s)" % (told["error"], far)}
    except (OSError, ValueError, KeyError) as e:
        return {"error": repr(e)}
    return {"error": "keine Antwort"}

def lines_of(path):
    seconds = lambda at: int(at["total_seconds"]) + int(at["microseconds"]) / 1e6
    return [(seconds(l["start"]), seconds(l["end"]), l["content"]) for l in bazarr("subtitles/contents", {"subtitlePath": path})["data"]]

def pieces_of(lines):
    """Stücke zum Messen: gleich lange, und welche von Pause zu Pause, denn dort liegen die Schnitte."""
    end, spans = lines[-1][0] + 1, []
    for size in (300, 480) if is_long(lines) else (180, 300):
        spans += [(at, at + size) for at in range(0, int(end), size // 2)]
    breaks = [0] + [b[0] for a, b in zip(lines, lines[1:]) if b[0] - a[1] >= 9] + [end]
    for i, at in enumerate(breaks):
        spans += [(at, to) for to in breaks[i + 1:] if 90 <= to - at <= 240 and not is_long(lines)]
    pieces = [[line for line in lines if at <= line[0] < to] for at, to in spans]
    return {(piece[0][0], piece[-1][1]): piece for piece in pieces if len(piece) >= 15}

def steps_in(lines, votes):
    """Der Versatz jeder Zeile und die Stufen dazu mit ihren Stücken, oder None. [votes] sind Stücke: von, bis, Versatz,
    Stärke. Ein Stück allein kann sich irren, deshalb zählt nur, worin sich zwei
    einig sind. Zu wechseln kostet etwas, in einer langen Pause weniger."""
    # Weiter als eine Minute nur, wenn sich mehrere starke Stücke einig sind: Dann
    # fehlt im Video eine Szene, oder es hat eine mehr.
    strong = [v[2] for v in votes if v[3] >= 5]
    close = lambda vote: abs(vote[2]) <= 60 or sum(abs(one - vote[2]) <= 0.3 for one in strong) >= 4
    levels = []
    for vote in sorted((v for v in votes if close(v)), key=lambda v: -v[3]):
        level = next((level for level in levels if abs(level[0][2] - vote[2]) <= 0.3), None)
        level.append(vote) if level else levels.append([vote])
    alone = [(level[0][2], level) for level in levels if len(level) == 1]
    levels = [level for level in levels if len(level) >= 2]
    if not levels:
        return None
    offsets = [sum(v[2] * v[3] for v in level) / sum(v[3] for v in level) for level in levels]
    best, ways = [0.0] * len(levels), []
    for i, (at, _, _) in enumerate(lines):
        price = 14 - 0.9 * min(max(at - lines[i - 1][1] if i else 0, 0), 12)
        top = best.index(max(best))
        ways.append([k if best[k] >= best[top] - price else top for k in range(len(levels))])
        best = [max(best[k], best[top] - price) + 0.05 * sum(
            v[3] * max(0, 1 - abs(2 * (at - v[0]) / (v[1] - v[0]) - 1)) for v in level) for k, level in enumerate(levels)]
    k, chosen = best.index(max(best)), []
    for way in reversed(ways):
        chosen.append(offsets[k])
        k = way[k]
    return chosen[::-1], list(zip(offsets, levels)) + alone

def shifted(lines, offsets):
    return [(max(0, a + o), max(0, b + o), text) for (a, b, text), o in zip(lines, offsets)]

def cuts_around(lines, offsets, i):
    """Wo der Wechsel vor Zeile [i] noch liegen könnte: in den längsten Pausen
    nahebei. Je Stelle die Zeilen drum herum, so verschoben, als läge er dort."""
    at, left, right = lines[i][0], offsets[i - 1], offsets[i]
    near = [k for k in range(1, len(lines)) if abs(lines[k][0] - at) <= 120
            and all(offsets[j] in (left, right) for j in range(min(i, k) - 1, max(i, k)))]
    near = sorted(near, key=lambda k: lines[k - 1][1] - lines[k][0])[:7] + near[:1] + near[-1:]
    around = [j for j in range(len(lines)) if abs(lines[j][0] - at) <= 170 and offsets[j] in (left, right)]
    return {k: shifted([lines[j] for j in around], [left if j < k else right for j in around]) for k in {i, *near}}

def doubts_in(lines, offsets, levels):
    """Wo ein Stück etwas anderes sagt als gewählt: Abschnitte zwischen zwei
    Pausen, die auch auf seiner Stufe liegen könnten. (von, bis, Stufe)."""
    breaks = [0] + [k for k in range(1, len(lines)) if lines[k][0] - lines[k - 1][1] >= 8] + [len(lines)]
    found = set()
    for offset, level in levels:
        for start, end, _, _ in level:
            middle = next((k for k in range(len(lines)) if lines[k][0] >= (start + end) / 2), len(lines) - 1)
            if offsets[middle] == offset:
                continue
            for a in breaks:
                for b in breaks:
                    if a <= middle < b and b - a >= 10 and lines[a][0] >= start - 30 and lines[b - 1][1] <= end + 30 and lines[b - 1][1] - lines[a][0] >= 45:
                        found.add((a, b, offset))
    return sorted(found)

def with_step(lines, offsets, doubt=None, around=None):
    """Die Zeilen um einen fraglichen Abschnitt, mit seiner Stufe oder wie gewählt."""
    a, b, offset = doubt or (0, 0, 0)
    low, high = around
    keep = [k for k in range(len(lines)) if lines[low][0] - 100 <= lines[k][0] <= lines[high - 1][0] + 100]
    return shifted([lines[k] for k in keep], [offset if a <= k < b else offsets[k] for k in keep])

def in_place(video, language, path, lines):
    """Rechnet die Datei an Ort und Stelle um: anderes Tempo und überall derselbe
    Versatz. Mehr kann Bazarr nicht, sonst False."""
    old = lines_of(path)
    for a, b in [(1, 1)] + [(a, b) for a in (23.976, 24, 25) for b in (23.976, 24, 25) if a != b]:
        offsets = [new[0] - at[0] * a / b for at, new in zip(old, lines)][1:]
        if len(old) == len(lines) and max(offsets) - min(offsets) < 0.1:
            break
    else:
        return False
    offset = round(sum(offsets) / len(offsets) * 1000)
    does = ["change_FPS(from=%s,to=%s)" % (float(a), float(b))] if a != b else []
    if offset:
        sign, rest = (1 if offset > 0 else -1), abs(offset)
        does.append("shift_offset(h=%d,m=%d,s=%d,ms=%d)" % tuple(sign * part for part in (rest // 3600000, rest // 60000 % 60, rest // 1000 % 60, rest % 1000)))
    for action in does:
        bazarr("subtitles", {"action": action, "language": language, "path": path, "type": video.kind, "id": video.id,
                             "forced": "False", "hi": "False"}, "PATCH")
    return abs(lines_of(path)[-1][0] - lines[-1][0]) < 0.3

def put(video, language, path, lines):
    """Ersetzt die Datei über Bazarr, wie ein Untertitel, den jemand hochlädt."""
    if not path.lower().endswith(tuple(".%s%s.srt" % (language, more) for more in ("", ".hi", ".sdh", ".cc"))):
        # Bazarr legte sonst eine zweite daneben, etwa .de.srt neben .deu.srt.
        return in_place(video, language, path, lines)
    hi = next((bool(s.get("hi")) for s in subtitles(video, language) if s["path"] == path), path.lower().endswith(".hi.srt"))
    for _ in range(3):
        hand_in(video, language, lines, hi)
        until, gone = time.monotonic() + 60, True
        while time.monotonic() < until:
            time.sleep(0.5)
            try:
                gone = True
                there = lines_of(path)
                gone = not there
                if abs(there[-1][0] - lines[-1][0]) < 0.1:
                    return True
            except (Problem, IndexError, KeyError, TypeError):
                pass
        if not gone:
            break
        # Bazarr löscht die alte Datei, bevor es die neue schreibt. Klappt das
        # Schreiben nicht, ist keine mehr da. Also noch einmal.
        print("Nach dem Speichern nicht lesbar, noch einmal:", path, flush=True)
    return False

def hand_in(video, language, lines, hi=False):
    """Gibt Bazarr einen Untertitel, es legt ihn neben das Video."""
    ids = {"radarrid": video.id} if video.kind == "movie" else {"seriesid": video.series["sonarrSeriesId"], "episodeid": video.id}
    mark, body = "plezy" + os.urandom(12).hex(), b""
    for key, value in {**ids, "language": language, "forced": "false", "hi": str(hi).lower()}.items():
        body += ("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n" % (mark, key, value)).encode()
    body += ("--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"plezy.srt\"\r\n\r\n" % mark).encode()
    body += srt(lines).encode("utf-8") + ("\r\n--%s--\r\n" % mark).encode()
    request = Request(BAZARR + "/api/%ss/subtitles" % video.kind, body, method="POST", headers={
        "X-API-KEY": config("auth").get("apikey", ""), "Content-Type": "multipart/form-data; boundary=" + mark})
    with urlopen(request, timeout=60):
        pass

def drifts(offsets):
    """Ob mindestens so viele Stücke nahebei versetzt sind, wie passen. Jedes für
    sich kann sich irren, drei zusammen heißen: Es läuft nach hinten davon."""
    off = sum(1 < abs(one) <= 60 for one in offsets)
    return off >= 3 and off >= sum(abs(one) <= 0.7 for one in offsets)

def sound_check(video, language, path, stop):
    """Grob und schnell, ob die Datei zum Ton passt: im Ganzen und in Stücken von
    acht Minuten. passt, daneben, unklar oder None, dazu was gemessen wurde und
    der Versatz, wenn überall derselbe fehlt, oder "fremd", wenn die Datei
    nirgends zu diesem Video passt."""
    stream = next(iter(own_sound(video, language, path)), "")
    track, lines = int(stream[2:]) if stream else None, lines_of(path)
    if len(lines) < 30:
        return "unklar", "zu wenig Zeilen", None
    whole = ask_lapse(video, track, lines)
    if whole.get("error"):
        return None, str(whole["error"])[:200], None
    pieces = [[line for line in lines if at <= line[0] < at + 480] for at in range(0, int(lines[-1][0]), 240)]
    pieces = [piece for piece in pieces if len(piece) >= 20]
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        limit = [patience] if is_long(lines) and whole["verdict"] == "solid" else []
        answers = list(pool.map(lambda piece: {} if stop() else ask_lapse(video, track, piece, *(one() for one in limit)), pieces))
    if stop():
        return None, "unterbrochen", None
    votes = [(piece[0][0], piece[-1][1], told["offset_ms"] / 1000, told["sigma"]) for piece, told in zip(pieces, answers)
             if told.get("sigma") and told.get("ratio") == 1 and told.get("parts") == 1]
    found = steps_in(lines, votes)
    said = "ganz %s %+.2f s x%.4f (%.1f), Teile: %s" % (whole["verdict"], whole["offset_ms"] / 1000, whole["ratio"], whole["sigma"],
                                                       " ".join("%+.1f(%.1f)" % vote[2:] for vote in votes))
    # Eine halbe Sekunde merkt niemand, auch LAPSE teilt manchmal wegen weniger.
    right = max(map(abs, whole.get("offsets") or [whole["offset_ms"]])) <= 700 and abs(whole["ratio"] - 1) < 0.001
    # Über eine Minute daneben oder keine zwei Stücke einig, und die meisten weit weg.
    foreign = "fremd" if (whole["verdict"] != "solid" and (abs(whole["offset_ms"]) > 60000 or not found and (whole["verdict"] == "nothing" or whole["ratio"] != 1)) and len(votes) >= 5
                          and sum(abs(vote[2]) <= 60 for vote in votes) * 2 < len(votes)) else None
    if found and max(map(abs, found[0])) > 0.7 or whole["verdict"] == "solid" and not right:
        near = [vote[2] for vote in votes if abs(vote[2]) <= 60]
        # Bei Synchronton passt oft nur wenig wörtlich. Drei Stücke auf dieselbe
        # Viertelsekunde wie das Ganze sind bei einer halben Stunde Spielraum kein Zufall.
        same = whole.get("parts") == 1 and abs(whole["ratio"] - 1) < 0.001 and len(near) >= {"solid": 5, "unsure": 3}.get(whole["verdict"], 999)
        middle = whole["offset_ms"] / 1000
        return "daneben", said, middle if same and all(abs(one - middle) <= 0.25 for one in near) else foreign
    # LAPSE sucht eine Viertelstunde in beide Richtungen. Landet es im Ganzen und
    # in einem Stück bei null, ist das kein Zufall, auch wenn es sich nicht festlegt.
    agreed = right and any(abs(vote[2]) <= 0.7 for vote in votes)
    if found or whole["verdict"] == "solid" or agreed:
        return "daneben" if whole["verdict"] != "solid" and drifts([vote[2] for vote in votes]) else "passt", said, None
    # Was auf die Schnelle nicht zu klären ist, misst die genaue Prüfung nach.
    return "unklar" if foreign and whole["verdict"] == "nothing" else "daneben", said, foreign

# Von selbst ------------------------------------------------------------
# Alles Neue gleich nach dem Laden, der Bestand nachts: erst die schnelle Prüfung,
# ausgerichtet wird nur, was nicht zum Ton passt. Jede Datei kommt einmal dran.

sound_lock, just_loaded, quitting, trouble = threading.Lock(), [], [], {}
# Steigt, wenn die Prüfung besser wird. Was vorher unklar blieb, kommt dann noch einmal dran.
RULES = 18
# Der Knopf auf der Übersicht: anhalten, was gerade läuft, und den Schreiber wecken.
halt, nudge = [], threading.Event()

def today():
    return time.strftime("%d.%m.")

def still_open(entry, now_there):
    # Bis Regel 16 galt auch als passend, was nur am Anfang passte.
    wrong = entry.get("ergebnis") == "passt" and entry.get("regeln", 1) < 17 and entry.get("genau", "").startswith(("ganz unsure", "ganz nothing")) and drifts(
        [float(one) for one in re.findall(r"([+-][\d.]+)\(", entry["genau"].partition("Teile:")[2])])
    return entry.get("datei") != now_there or wrong or entry["ergebnis"] == "unklar" and (
        entry.get("regeln", 1) < RULES or entry.get("erneut", today()) != today())

def next_night():
    """Wann das Fenster das nächste Mal beginnt."""
    now = time.localtime()
    return time.mktime((now.tm_year, now.tm_mon, now.tm_mday + (now.tm_hour >= NIGHT[0]), NIGHT[0], 0, 0, 0, 0, -1))

def may_check(state):
    """Ob der Bestand gerade dran ist: nachts, und wann immer jemand auf Starten gedrückt hat."""
    hand = state["hand"]
    if hand.get("was") == "an":
        return True
    return NIGHT[0] <= time.localtime().tm_hour < NIGHT[1] and time.time() >= hand.get("bis", 0)

def by_hand(what):
    """Starten läuft durch, bis alles geprüft ist. Stoppen gilt bis zur nächsten Nacht."""
    change_state(lambda s: s.__setitem__("hand", {"was": "an"} if what == "an" else {"was": "aus", "bis": next_night()}))
    if what == "aus":
        halt.append(True)
    nudge.set()

def key_of(video, language):
    return "%s %s %s" % (video.kind, video.id, language)

def file_of(video, path):
    """Woran zu sehen ist, dass Video und Untertitel noch dieselben sind."""
    return name_of(video.row["path"]) + " | " + name_of(path)

def keep(video, language, path, result, said="", again=False, really=""):
    entry = {"titel": "%s %s" % (video.title, language.upper()), "datei": file_of(video, path),
             "wann": time.strftime("%d.%m. %H:%M"), "ergebnis": result, "genau": said, "regeln": RULES}
    if again:
        entry["erneut"] = today()
    if really:
        entry["folge"] = really
    if compared:
        entry["vergleiche"] = " ".join(compared)
        compared.clear()
    def remember(state):
        state["passt"][key_of(video, language)] = entry
        # Die andere Sprache hat jetzt etwas Neues, woran sie sich messen kann.
        for other in ALWAYS:
            if other != language:
                state["passt"].get(key_of(video, other), {}).pop("verglichen", None)
    change_state(remember)
    to_check["wann"] = 0

def unchecked(state, only_new=False):
    """Was am Ton zu prüfen ist: zuerst, was früher unklar blieb, dann
    angefangene Serien ab der letzten Folge. Womit LAPSE in einer halben Stunde
    nicht fertig wurde, hielte alles andere auf und kommt zuletzt. [only_new]:
    nur, was noch nie geprüft wurde."""
    library_now, series = library(600), {s["sonarrSeriesId"]: s for s in all_series()}
    begun = [(s["sonarrSeriesId"], (seen["staffel"], seen["folge"])) for s, seen in begun_series(state)]
    rest = [(one, (0, 0)) for one in library_now if one not in dict(begun)]
    videos = [Episode(row, series[one]) for one, seen in begun + rest if one in series
              for row in sorted(library_now.get(one, []), key=lambda r: ((r["season"], r["episode"]) < tuple(seen), r["season"], r["episode"]))]
    videos += all_movies()
    def turn(video, language):
        entry = state["passt"].get(key_of(video, language), {})
        return 1 if entry.get("ergebnis") != "unklar" else 2 if "took longer" in entry.get("genau", "") else 0
    for now in (1,) if only_new else (0, 1, 2):
        for video in videos:
            # Englisch zuerst: Synchronton gibt weniger her, dann kann sich Deutsch daran ausrichten.
            for language in sorted(wanted_for(video.kind, video.row), key=lambda one: one != "en"):
                if turn(video, language) != now or time.time() < skipped.get(key_of(video, language), 0):
                    continue
                for subtitle in subtitles(video, language)[:1]:
                    if still_open(state["passt"].get(key_of(video, language), {}), file_of(video, subtitle["path"])):
                        yield video, language, subtitle["path"]

compared = []

def saved_file(key):
    return os.path.join(DATA, "vertauscht-%s.json" % key.replace(" ", "-"))

def saved_lines(key):
    try:
        with open(saved_file(key), encoding="utf-8") as f:
            return [tuple(line) for line in json.load(f)["zeilen"]]
    except (OSError, ValueError, KeyError):
        return []

def really_is(video, language, stop):
    """Welche andere Folge der Staffel in diesem Video steckt: die, deren
    Untertitel zum Ton passt, und dessen Zeilen. Leer, wenn keine."""
    compared.clear()
    if video.kind != "episode":
        return "", []
    season, number = video.row["season"], video.row["episode"]
    stream = ""
    for subtitle in subtitles(video, language)[:1]:
        stream = next(iter(own_sound(video, language, subtitle["path"])), "")
    rows = [row for row in library(600).get(video.series["sonarrSeriesId"], []) if row["season"] == season]
    for row in sorted(rows, key=lambda row: abs(row["episode"] - number)):
        other = Episode(row, video.series)
        # Was dort vor einem Tausch lag, könnte hierher gehören, auch das eigene von früher.
        texts = [saved_lines(key_of(other, language))]
        if row["episode"] != number:
            texts[:0] = [lines_of(subtitle["path"]) for subtitle in subtitles(other, language)[:1]]
        for lines in texts:
            if stop():
                return "", []
            if len(lines) < 30:
                continue
            step("Vergleicht mit dem Untertitel von Folge %d" % row["episode"])
            told = ask_lapse(video, int(stream[2:]) if stream else None, lines)
            compared.append("E%02d %s %.1f(%.1f)" % (row["episode"], told.get("verdict") or told.get("error"), (told.get("offset_ms") or 0) / 1000, told.get("sigma") or 0))
            if told.get("verdict") == "solid" and abs(told["offset_ms"]) <= 60000:
                return "S%02dE%02d" % (season, row["episode"]), lines
    return "", []

def take_over(video, language, path, really, lines):
    """Gibt dem Video den Untertitel, der zu seinem Ton passt. Der bisherige
    bleibt aufgehoben, ein anderes Video braucht ihn vermutlich."""
    key = key_of(video, language)
    if read_state()["vertauscht"].get(key, {}).get("von") == really:
        return False
    if not os.path.exists(saved_file(key)):
        with open(saved_file(key) + ".neu", "w", encoding="utf-8") as f:
            json.dump({"pfad": path, "zeilen": lines_of(path)}, f, ensure_ascii=False)
        os.replace(saved_file(key) + ".neu", saved_file(key))
    step("Nimmt den Untertitel von " + really)
    if not put(video, language, path, lines):
        return False
    change_state(lambda s: (s["vertauscht"].__setitem__(key, {"titel": "%s %s" % (video.title, language.upper()), "von": really, "wann": today()}), s["passt"].pop(key, None)))
    return True

def kept_file(key):
    return os.path.join(DATA, "gesichert-%s.json" % key.replace(" ", "-"))

def swap(video, language, path):
    """Der Untertitel gehört nicht zu diesem Video: holt die nächste Fassung, die
    dann von selbst geprüft wird. Gibt es keine, kommt die erste zurück. Nach
    vier Versuchen bleibt die letzte. Gibt True
    nach einem Tausch, False, wenn es keine mehr gibt, und None, wenn ein
    Anbieter erst morgen wieder etwas hergibt."""
    key, row = key_of(video, language), origin(video, language, path)
    before = read_state()["getauscht"].get(key, {"weg": []})
    if not row.get("subs_id") or len(before["weg"]) >= 4:
        return False
    fresh_one, store = row["subs_id"] not in before["weg"], kept_file(key)
    # Erst sichern, dann löschen.
    if not os.path.exists(store):
        with open(store + ".neu", "w", encoding="utf-8") as f:
            json.dump({"pfad": path, "zeilen": lines_of(path)}, f, ensure_ascii=False)
        os.replace(store + ".neu", store)
    change_state(lambda s: s["getauscht"].__setitem__(key, {"weg": before["weg"] + [row["subs_id"]] * fresh_one}))
    step("Gehört nicht zu diesem Video, sucht eine andere Fassung")
    try:
        refuse(video, language, path, row) if fresh_one else drop(video, language, path)
        video.again()
        load(video, language)
        return True
    except Exception as e:
        print("Keine andere Fassung:", video.title, language, repr(e), flush=True)
        sure = getattr(e, "sure", False)
    with open(store, encoding="utf-8") as f:
        first = json.load(f)
    for _ in range(3):
        try:
            if put(video, language, first["pfad"], [tuple(line) for line in first["zeilen"]]):
                break
        except (Problem, OSError) as e:
            print("Kam nicht zurück, liegt in", store, repr(e), flush=True)
        time.sleep(10)
    video.again()
    library_kept[0] = 0
    return False if sure else None

def forget_swap(key):
    """Jetzt passt es, die erste Fassung braucht niemand mehr."""
    if key in read_state()["getauscht"]:
        change_state(lambda s: s["getauscht"].pop(key, None))
        if os.path.exists(kept_file(key)):
            os.remove(kept_file(key))

def only_songs(video, language, path, title):
    """Nimmt eine Datei weg, die nur Lieder oder fremdsprachige Stellen enthält, und sucht eine volle."""
    row = origin(video, language, path)
    print("Nur einzelne Stellen:", title, row.get("provider"), flush=True)
    if row.get("subs_id") and row["subs_id"] not in read_state()["getauscht"].get(key_of(video, language), {}).get("weg", []):
        refuse(video, language, path, row)
    else:
        drop(video, language, path)
    forget_swap(key_of(video, language))
    change_state(lambda s: s["passt"].pop(key_of(video, language), None))
    video.again()
    library_kept[0] = 0
    try:
        load(video, language)
        finished(title, "hatte nur einzelne Stellen, andere Fassung geladen")
    except Problem as e:
        finished(title, "hatte nur einzelne Stellen, entfernt (%s)" % RESULTS.get(str(e), e))

def look_after(video, language, path):
    """Prüft eine Datei und richtet sie aus, wenn es nötig ist."""
    stop = lambda: bool(wishes or quitting or halt or evening_lock.locked())
    title = "%s %s" % (video.title, language.upper())
    step("Prüft, ob es zum Ton passt", title=title)
    # Was nicht von einem Anbieter kommt, hat jemand selbst hingelegt, das bleibt.
    if too_short(video, path) and origin(video, language, path).get("provider"):
        return only_songs(video, language, path, title)
    note_ads({file_of(video, path): strip_ads(video, language, path)})
    step("Prüft, ob es zum Ton passt", title=title)
    result, said, same = sound_check(video, language, path, stop)
    if stop():
        return
    if result is None:
        # LAPSE ist weg oder kommt mit dieser Datei nicht zurecht.
        trouble[key_of(video, language)] = trouble.get(key_of(video, language), 0) + 1
        print("Ton ungeprüft:", title, said, flush=True)
        slow = "took longer" in said
        if slow or trouble[key_of(video, language)] > 2:
            # Vielleicht hatte nur der Server viel zu tun: morgen noch einmal, danach nicht mehr.
            before = read_state()["passt"].get(key_of(video, language), {})
            again = slow and not (before.get("erneut", today()) != today() and "took longer" in before.get("genau", ""))
            keep(video, language, path, "unklar", said, again)
        return time.sleep(20)
    tried_with.clear()
    if result == "daneben":
        start = time.monotonic()
        other_cut.clear()
        if same not in (None, "fremd"):
            step("Verschiebt alles um %s s" % ("%+.1f" % same).replace(".", ","))
        told = same not in (None, "fremd") and move_all(video, language, path, same) or match_parts(video, language, path, stop)
        if told.startswith(("unsicher", "passt")) and stop() or told.startswith(("abgebrochen", "LAPSE")):
            return
        result = "ausgerichtet" if told.endswith((" s", "verschoben")) else "passt" if told.startswith("passt") else "unklar"
        if result == "unklar" and other_cut:
            same = "fremd"
        entry = {"wann": time.strftime("%d.%m. %H:%M"), "ergebnis": told, "sekunden": round(time.monotonic() - start), "genau": list(tried_with)}
        change_state(lambda s: s["ton"].__setitem__(title, entry))
        finished(title, "Ton: " + told)
    start = time.monotonic()
    try:
        told = by_other(video, language, path)
    except (Problem, OSError, ValueError, KeyError, IndexError) as e:
        print("Kein Vergleich mit der anderen Sprache:", title, repr(e), flush=True)
        told = ""
    if told:
        result, same = "ausgerichtet", None
        entry = {"wann": time.strftime("%d.%m. %H:%M"), "ergebnis": told, "sekunden": round(time.monotonic() - start), "genau": list(tried_with)}
        change_state(lambda s: s["ton"].__setitem__(title, entry))
        finished(title, "Ton: " + told)
    again, really, right = False, "", []
    if by_myself(video, language, path):
        foreign, same = same == "fremd", None
        # Was jemand selbst ausgesucht hat, wird ausgerichtet, aber nie ausgetauscht.
        if result == "unklar":
            finished(title, "selbst hochgeladen, " + ("gehört wohl nicht zu diesem Video" if foreign else "am Ton nicht sicher zu prüfen") + ", bleibt so")
        elif result == "passt":
            finished(title, "selbst hochgeladen, passt zum Ton")
    if result == "unklar" and same == "fremd":
        really, right = really_is(video, language, stop)
        if stop():
            return
    if really:
        # Video oder Untertitel ist falsch nummeriert. Zum Ton passen soll es
        # so oder so, geprüft wird es danach wie jedes andere.
        if take_over(video, language, path, really, right):
            forget_swap(key_of(video, language))
            return finished(title, "war vertauscht, hat jetzt den Untertitel von " + really)
        again = True
        forget_swap(key_of(video, language))
        finished(title, "das Video ist in Wirklichkeit " + really)
    elif result == "unklar" and same == "fremd":
        done = swap(video, language, path)
        if done:
            finished(title, "passte nicht zum Video, andere Fassung geladen")
            return print("Getauscht:", title, said, flush=True)
        path, again = next((s["path"] for s in subtitles(video, language)), path), done is None
    elif result != "unklar":
        forget_swap(key_of(video, language))
    keep(video, language, path, result, said, again, really)
    beside_it = next((one for one in reversed(tried_with) if one.startswith("Wie ")), "")
    if beside_it:
        change_state(lambda s: s["passt"].get(key_of(video, language), {}).__setitem__("andere", beside_it))
    print("Ton:", title, result, said, flush=True)

# Was sich nicht lesen ließ, und bis wann es deshalb übergangen wird.
unreadable, skipped = {}, {}

def set_aside(video, language):
    """Eine Datei, die Bazarr nennt, aber nicht herausgibt, hielte alle anderen auf.
    Nach dem zweiten Mal sieht Bazarr auf der Platte nach, was wirklich da ist,
    und sie wartet eine Stunde. Ist sie weg, fehlt sie und wird neu geladen."""
    bazarr("system/jobs")
    key = key_of(video, language)
    unreadable[key] = unreadable.get(key, 0) + 1
    if unreadable[key] < 2:
        return
    unreadable.pop(key)
    skipped[key] = time.time() + 3600
    if (video, language) in just_loaded:
        just_loaded.remove((video, language))
    print("Nicht lesbar, Bazarr sieht nach:", video.title, language, flush=True)
    change_state(lambda s: s["passt"].pop(key, None))
    bazarr("movies" if video.kind == "movie" else "series",
           {"radarrid": video.id, "action": "scan-disk"} if video.kind == "movie" else {"seriesid": video.series["sonarrSeriesId"], "action": "scan-disk"}, "PATCH")
    library_kept[0] = 0

def sound_clerk():
    while True:
        time.sleep(2)
        job = None
        try:
            if halt:
                # Was noch wartet, ist in der nächsten Nacht dran.
                just_loaded.clear()
                halt.clear()
            if wishes or quitting or evening_lock.locked() or not lapse_on():
                continue
            with sound_lock:
                try:
                    sweep_ads()
                    if time.time() >= read_state()["hand"].get("bis", 0):
                        sweep_others()
                finally:
                    live.update(titel="", schritt="", prozent=None)
            job = None
            if just_loaded:
                video, language = just_loaded[0]
                video.again()
                there, done = subtitles(video, language), read_state()["passt"].get(key_of(video, language), {})
                if not there or not still_open(done, file_of(video, there[0]["path"])):
                    just_loaded.remove((video, language))
                    continue
                job = video, language, there[0]["path"]
            elif may_check(read_state()):
                job = next(unchecked(read_state()), None)
                if job is None and read_state()["hand"].get("was") == "an":
                    change_state(lambda s: s.__setitem__("hand", {}))
            elif time.time() >= read_state()["hand"].get("bis", 0):
                # Neues wartet nicht auf die Nacht, auch nicht nach einem Neustart.
                job = next(unchecked(read_state(), True), None)
            if job is None:
                nudge.wait(20)
                nudge.clear()
                continue
            with sound_lock:
                try:
                    look_after(*job)
                finally:
                    live.update(titel="", schritt="", prozent=None)
        except Exception as e:
            print("Ton ungeprüft:", repr(e), flush=True)
            time.sleep(30)
            if job and str(e) == "bazarr":
                try:
                    set_aside(*job[:2])
                except (Problem, OSError) as more:
                    print("Bazarr antwortet nicht:", repr(more), flush=True)

def is_right(told):
    """Ob die Datei im Ganzen schon stimmt."""
    return told.get("parts") == 1 and abs(told["offset_ms"]) <= 700 and abs(told["ratio"] - 1) < 0.001

def is_near(told):
    """Ob keine Stelle mehr als eine Sekunde daneben liegt."""
    return max(map(abs, told.get("offsets") or [told["offset_ms"]])) <= 1000 and abs(told["offset_ms"]) <= 700 and abs(told["ratio"] - 1) < 0.001

def share_right(lines, votes):
    """Welcher Teil der Zeilen in einem Stück liegt, das genau zum Ton passt."""
    good = [(start, end) for start, end, offset, _ in votes if abs(offset) <= 0.4]
    return sum(any(start <= line[0] < end for start, end in good) for line in lines) / len(lines) if len(good) >= 8 else 0

def is_steady(lines, votes):
    """Ob sechs Stücke, über den Film verteilt, auf den Punkt stimmen. LAPSE sucht
    eine Viertelstunde in beide Richtungen, das ist kein Zufall. Sind sich woanders
    auch Stücke einig, ist es eine andere Schnittfassung."""
    good = [start for start, _, offset, _ in votes if abs(offset) <= 0.3]
    others = [offset for _, _, offset, _ in votes if abs(offset) > 0.3]
    rivals = max((sum(abs(one - other) <= 0.3 for other in others) for one in others), default=0)
    return len(good) >= 6 and max(good) - min(good) >= 0.6 * lines[-1][0] and rivals < 3

# Ob die letzte Messung eine andere Schnittfassung gezeigt hat.
other_cut = []

def confirmed(before, after, share, most=99):
    """Ob LAPSE das Ergebnis bestätigt. Legt es sich im Ganzen nicht fest, zählt,
    ob die einzelnen Stücke danach stimmen. Seine Werte vorher und nachher lassen
    sich nicht vergleichen: Schon dieselbe Datei nur verschoben kommt auf andere.
    Nur wenn sie vorher schon stimmte, muss es wenigstens besser werden. Wird
    nirgends mehr als eine Sekunde verschoben ([most]), reicht ein Drittel: Wo
    niemand deutlich spricht, lässt sich nichts messen."""
    if abs(after.get("offset_ms", 9999)) > 600 or abs(after["ratio"] - 1) >= 0.001:
        return False
    if max(map(abs, after.get("offsets") or [0])) > 1500 and share < 0.3:
        # Im Ganzen sicher, aber viele Stellen liegen weiter daneben: eine andere
        # Schnittfassung. Da hilft eher ein anderer Untertitel.
        other_cut.append(True)
        return False
    if is_right(before) and after["sigma"] <= (before.get("sigma") or 0):
        return False
    if after.get("verdict") == "nothing":
        # Kurze Folge, nur Synchronton: Das Ganze und die halbe Folge in Stücken sagen dasselbe.
        return after.get("parts") == 1 and abs(after["offset_ms"]) <= 300 and share >= 0.5
    return after.get("verdict") == "solid" or after.get("verdict") == "unsure" and share >= (0.6 if most > 1 else 0.3)

def move_all(video, language, path, offset):
    """Überall fehlt gleich viel, dann reicht einmal verschieben. None, wenn LAPSE es nicht bestätigt."""
    stream = next(iter(own_sound(video, language, path)), "")
    lines = lines_of(path)
    moved = shifted(lines, [offset] * len(lines))
    after = ask_lapse(video, int(stream[2:]) if stream else None, moved)
    if after.get("error") or after.get("verdict") not in ("solid", "unsure") or abs(after["offset_ms"]) > 300 or abs(after["ratio"] - 1) >= 0.001:
        return None
    step("Speichert")
    if lines_of(path) != lines:
        return "abgebrochen, unverändert"
    return ("%+.1f s" % offset).replace(".", ",") if put(video, language, path, moved) else "ließ sich nicht speichern"

RATES = [a / b for a in (23.976, 24, 25) for b in (23.976, 24, 25) if a != b]

def pace_of(told, sure=True):
    """Womit die Zeiten malzunehmen sind, wenn der Untertitel für eine andere
    Bildrate gemacht ist, sonst 1. Schnitte verfälschen, was LAPSE misst, ein wenig."""
    if told.get("verdict") != "solid" and sure:
        return 1
    for one in RATES:
        if abs(told["ratio"] - one) < 0.00005:
            return one
    if abs(told["ratio"] - 1) < 0.025 or not sure:
        return 1
    near = min((23.976 / 25, 25 / 23.976), key=lambda one: abs(told["ratio"] / one - 1))
    return near if abs(told["ratio"] / near - 1) < 0.012 else 1

def without_missing(lines, offsets, ask_all):
    """Die verschobenen Zeilen ohne die einer Szene, die im Video fehlt. Sonst
    stünden sie dort über denen davor oder danach. None nach einem Abbruch."""
    kept = [(line, offset) for line, offset in zip(lines, offsets)]
    for i in range(len(lines) - 1, 0, -1):
        left, right = offsets[i - 1], offsets[i]
        first = next((k + 1 for k in range(i - 1, -1, -1) if offsets[k] != left), 0)
        last = next((k for k in range(i, len(lines)) if offsets[k] != right), len(lines))
        # Nur zwischen zwei langen Abschnitten, ein kurzer kann sich verschätzt haben.
        if right - left > -10 or lines[i - 1][0] - lines[first][0] < 300 or lines[last - 1][0] - lines[i][0] < 300:
            continue
        # Die Szene fehlt an einer Stelle im Video, gesucht unter den längsten Pausen.
        low, high = lines[i][0] + right, lines[i][0] + left
        places = sorted((k for k in range(1, len(lines)) if low - 5 <= lines[k][0] + left <= high + 5 or low - 5 <= lines[k][0] + right <= high + 5),
                        key=lambda k: lines[k - 1][1] - lines[k][0])[:16]
        cuts = {lines[k][0] + offset - 0.05 for k in places for offset in (left, right) if low - 5 <= lines[k][0] + offset <= high + 5}
        def around(at):
            some = [(line, left) for line in lines if line[0] + left < at] + [(line, right) for line in lines if line[0] + right >= at]
            return [(a + o, b + o, text) for (a, b, text), o in some if low - 150 <= a + o <= high + 150]
        answers = ask_all({at: around(at) for at in cuts}, "Sucht die fehlende Szene")
        if answers is None:
            return None
        fits = {at: told["confidence"] for at, told in answers.items() if abs(told["offset_ms"]) <= 700}
        if not fits:
            continue
        at = max(fits, key=fits.get)
        tried_with.append("Szene fehlt bei %d:%02d, %d s: %s" % (at // 60, at % 60, left - right, ", ".join("%d:%02d=%.3f" % (one // 60, one % 60, fits[one]) for one in sorted(fits))))
        # Nur die Zeilen auf diesen beiden Stufen, die übrigen Schnitte bleiben.
        for k in range(first, last):
            line = lines[k]
            if kept[k] != (line, offsets[k]):
                continue  # gehört schon zu einem Schnitt weiter hinten
            kept[k] = (line, left) if line[0] + left < at else (line, right) if line[0] + right >= at else None
    return [(max(0, a + o), max(0, b + o), text) for (a, b, text), o in filter(None, kept)]

# Am Untertitel der anderen Sprache ----------------------------------
# Wo der Ton zu wenig hergibt, hilft der andere Untertitel desselben Videos: Beide
# erscheinen, wenn jemand spricht. Das geht ohne LAPSE und in einer Sekunde. Ob es
# so besser ist, entscheidet danach trotzdem der Ton.

def spoken(lines):
    """Nur, was jemand sagt, ohne beschriebene Geräusche und Lieder."""
    return [line for line in lines if re.sub(r"\[[^\]]*\]|\([^)]*\)|♪[^\n]*|<[^>]*>|[-\s]", "", line[2])]

def nearest(sorted_times, at):
    i = bisect.bisect(sorted_times, at)
    return min((one - at for one in sorted_times[max(i - 1, 0):i + 1]), key=abs, default=99)

def votes_beside(lines, other):
    """Je drei Minuten der Versatz, mit dem Anfang und Ende der Zeilen auf die des
    anderen Untertitels fallen. Nur wo eine Stelle klar heraussticht, dazu wie
    viele Abschnitte es gab."""
    sides, votes, asked = [sorted(line[k] for line in other) for k in (0, 1)], [], 0
    soft = [(off, math.exp(-(off / 5) ** 2)) for off in range(-9, 10)]
    for at in range(0, int(lines[-1][0]) + 1, 45):
        piece = [line for line in lines if at <= line[0] < at + 180]
        if len(piece) < 15:
            continue
        asked += 1
        # Wie oft welcher Abstand vorkommt, in Zwanzigstelsekunden, dann weichgezeichnet.
        counts = collections.Counter(round((one - line[k]) * 20) + 610 for line in piece for k in (0, 1) for times in (sides[k],)
                                     for one in times[bisect.bisect(times, line[k] - 30):bisect.bisect(times, line[k] + 30)])
        bins = [0.0] * 1221
        for at_bin, often in counts.items():
            for off, weight in soft:
                bins[at_bin + off] += often * weight
        middle = sum(bins) / len(bins)
        spread = (sum((one - middle) ** 2 for one in bins) / len(bins)) ** 0.5 or 1
        top = max(range(len(bins)), key=bins.__getitem__)
        rest = max(one for b, one in enumerate(bins) if abs(b - top) > 20)
        if bins[top] - middle >= 5 * spread and bins[top] - middle >= 1.4 * (rest - middle):
            votes.append((piece[0][0], piece[-1][1], (top - 610) / 20, (bins[top] - middle) / spread))
    return votes, asked

def beside(lines, other):
    """Die Zeilen so verschoben, dass sie zum anderen Untertitel passen, und was
    dafür nötig war. None, wenn das nicht fast überall klar ist."""
    other, best = spoken(other), None
    if min(len(lines), len(other)) < 100:
        return None
    for pace in (1, 1.001, 1 / 1.001, 23.976 / 25, 25 / 23.976, 24 / 25, 25 / 24):
        paced = [(a * pace, b * pace, text) for a, b, text in lines]
        votes, asked = votes_beside(paced, other)
        found = steps_in(paced, votes) if len(votes) >= 0.6 * asked else None
        if found:
            # Im richtigen Tempo sind sich die Stücke zwischen zwei Schnitten ganz einig.
            at = [line[0] for line in paced]
            miss = sum(min(abs(vote[2] - found[0][min(bisect.bisect(at, (vote[0] + vote[1]) / 2), len(at) - 1)]), 2) for vote in votes) / len(votes)
            if best is None or miss < best[0] - 0.02:
                best = miss, pace, paced, found[0]
    if not best:
        return None
    _, pace, paced, offsets = best
    sides = [sorted(line[k] for line in other) for k in (0, 1)]
    fit = lambda line, o: sum(math.exp(-(nearest(sides[k], line[k] + o) / 0.25) ** 2) for k in (0, 1))
    for i in [i for i in range(1, len(paced)) if offsets[i] != offsets[i - 1]]:
        # Der Schnitt liegt dort, wo davor und danach am meisten zusammenfällt, am ehesten in einer Pause.
        left, right = offsets[i - 1], offsets[i]
        low = next((k + 1 for k in range(i - 1, -1, -1) if offsets[k] != left or paced[i][0] - paced[k][0] > 150), 0)
        high = next((k for k in range(i, len(paced)) if offsets[k] != right or paced[k][0] - paced[i][0] > 150), len(paced))
        gains, total = {}, 0
        for k in range(low, high):
            gains[k] = total + 0.1 * min(max(paced[k][0] - paced[k - 1][1], 0), 10) if k else -99
            total += fit(paced[k], left) - fit(paced[k], right)
        cut = max(gains, key=gains.get)
        offsets[low:high] = [left if k < cut else right for k in range(low, high)]
    moved = shifted(paced, offsets)
    votes, asked = votes_beside(moved, other)
    if len(votes) < 0.7 * asked or sum(abs(vote[2]) <= 0.35 for vote in votes) < 0.9 * len(votes):
        return None
    starts = [i for i in range(len(paced)) if not i or abs(offsets[i] - offsets[i - 1]) > 0.05]
    return moved, ("Tempo %.4f, " % pace if pace != 1 else "") + ", ".join(
        "ab %d:%02d %+.1f s" % (paced[i][0] // 60, paced[i][0] % 60, offsets[i]) for i in starts)

def at_odds(video, track, lines, moved, stop, other=(), other_track=None):
    """Wo sich beide Fassungen uneinig sind, fragt das den Ton: Wie oft er genau dort
    die neue bestätigt und wie oft die alte. LAPSE sucht eine Viertelstunde in beide
    Richtungen, den erwarteten Versatz trifft es nicht aus Zufall. [other] ist der
    andere Untertitel, den es genauso an seiner eigenen Tonspur misst."""
    apart, pieces = [i for i, (a, b) in enumerate(zip(lines, moved)) if abs(a[0] - b[0]) > 1], {}
    for i in apart:
        pieces.setdefault((int(lines[i][0] // 240), round((moved[i][0] - lines[i][0]) * 1.5)), []).append(i)
    pieces = sorted((one for one in pieces.values() if len(one) >= 15), key=len, reverse=True)[:6]
    yes = no = 0
    for piece in pieces:
        if stop():
            break
        far = sorted(moved[i][0] - lines[i][0] for i in piece)[len(piece) // 2]
        old, new = (ask_lapse(video, track, [some[i] for i in piece], 60) for some in (lines, moved))
        beside_it = [line for line in other if moved[piece[0]][0] - 1 <= line[0] <= moved[piece[-1]][1]]
        told = ask_lapse(video, other_track, beside_it, 60) if len(beside_it) >= 15 else {}
        if told.get("sigma") and told.get("ratio") == 1 and told.get("parts") == 1:
            yes += abs(told["offset_ms"] / 1000) <= 0.5
            no += abs(told["offset_ms"] / 1000 + far) <= 0.5
        if not all(told.get("sigma") and told.get("ratio") == 1 and told.get("parts") == 1 for told in (old, new)):
            continue
        old, new = old["offset_ms"] / 1000, new["offset_ms"] / 1000
        yes += abs(old - far) <= 0.5 and abs(new) <= 0.5
        no += abs(old) <= 0.5 and abs(new + far) <= 0.5
    return yes, no, len(pieces)

def by_other(video, language, path, stop=lambda: False):
    """Richtet die Datei am geprüften Untertitel der anderen Sprache aus, wenn sie
    davon abweicht und es dem Ton nach so besser ist. Sonst leer."""
    for there in ("en", "de"):
        judged = read_state()["passt"].get(key_of(video, there), {})
        found = subtitles(video, there)[:1] if there != language and judged.get("ergebnis") in ("passt", "ausgerichtet") else []
        if not found or judged.get("datei") != file_of(video, found[0]["path"]):
            continue
        step("Vergleicht mit dem Untertitel auf " + {"en": "Englisch", "de": "Deutsch"}[there])
        lines = lines_of(path)
        theirs = lines_of(found[0]["path"])
        answer = beside(lines, theirs)
        if not answer or sum(abs(a[0] - b[0]) > 1 for a, b in zip(lines, answer[0])) < 0.05 * len(lines):
            continue
        other_track, track = (int(stream[2:]) if stream else None for stream in (
            next(iter(own_sound(video, one, where)), "") for one, where in ((there, found[0]["path"]), (language, path))))
        step("Fragt den Ton, was stimmt")
        yes, no, asked = at_odds(video, track, lines, answer[0], stop, spoken(theirs), other_track)
        before, after = ({} if stop() else ask_lapse(video, track, some, 240) for some in (lines, answer[0]))
        if stop():
            return ""
        tried_with.append("Wie %s: %s. Strittige Stücke %d, dafür %d, dagegen %d. Vorher %s, nachher %s" % (there.upper(), answer[1], asked, yes, no, *(
            {key: told.get(key) for key in ("offset_ms", "ratio", "sigma", "verdict", "error")} for told in (before, after))))
        print("Am anderen Untertitel:", video.title, language, tried_with[-1], flush=True)
        # Im Ganzen klar besser als vorher, oder an den strittigen Stellen bestätigt und im Ganzen nicht schlechter.
        was, now = before.get("sigma") or 0, after.get("sigma") or 0
        clear = now >= max(6, 1.1 * (was or 99)) and abs(after["offset_ms"]) <= 1000 and after["verdict"] != "nothing" and yes >= no
        # Fand der Ton im Ganzen schon vorher nichts, sagt dieser Wert auch nachher nichts.
        sure = yes >= 1 and not no and (yes >= 2 or now >= was > 0) and now >= 0.94 * was or yes >= 3 and not no and before.get("verdict") == "nothing"
        # Falsches Tempo: Der Ton nennt für sich allein dasselbe wie der andere Untertitel, und danach stimmt es.
        pace = (answer[0][-1][0] - answer[0][0][0]) / max(lines[-1][0] - lines[0][0], 1)
        same_pace = abs(pace - 1) > 0.02 and abs((before.get("ratio") or 0) - pace) < 0.002 and not no and (
            now >= max(6, 0.94 * was) and after.get("ratio") == 1 and abs(after["offset_ms"]) <= 400)
        if clear or sure or same_pace:
            step("Speichert")
            if lines_of(path) == lines and put(video, language, path, answer[0]):
                return "ausgerichtet wie der Untertitel auf " + {"en": "Englisch", "de": "Deutsch"}[there]
            # Ist die Datei weg, soll es der Aufrufer merken.
            lines_of(path)
    return ""

# Steigt, wenn der Vergleich besser wird. Dann kommt der ganze Bestand noch einmal dran.
SIDE_RULES = 3

def side_open(entry):
    """Was sich schon einig war, bleibt es auch mit neuen Regeln."""
    return entry.get("verglichen", 0) < (SIDE_RULES if "andere" in entry and not entry.get("verschoben") else 2)

def sweep_others():
    """Vergleicht, was schon am Ton geprüft ist, einmal mit der anderen Sprache. Jede
    Datei braucht Sekunden, nur wo sie sich uneinig sind, wird der Ton gefragt."""
    judged = read_state()["passt"]
    todo = [key for key, entry in judged.items() if entry["ergebnis"] in ("passt", "ausgerichtet", "unklar") and side_open(entry)
            and judged.get(key[:-2] + {"de": "en", "en": "de"}.get(key[-2:], ""), {}).get("ergebnis") in ("passt", "ausgerichtet")]
    if not todo:
        return
    series = {one["sonarrSeriesId"]: one for one in all_series()}
    videos = {"%s %s" % (video.kind, video.id): video for video in
              [Episode(row, series[one]) for one, rows in library(600).items() if one in series for row in rows] + all_movies()}
    stop = lambda: bool(wishes or quitting or halt or just_loaded or evening_lock.locked())
    for key in todo:
        if stop():
            return
        video, language = videos.get(key[:-3]), key[-2:]
        there, told, start = subtitles(video, language)[:1] if video else [], "", time.monotonic()
        tried_with.clear()
        if there and judged[key]["datei"] == file_of(video, there[0]["path"]):
            title = "%s %s" % (video.title, language.upper())
            step("Vergleicht beide Sprachen", title=title)
            try:
                told = by_other(video, language, there[0]["path"], stop)
            except (Problem, OSError, ValueError, KeyError, IndexError, TypeError) as e:
                print("Kein Vergleich mit der anderen Sprache:", title, repr(e), flush=True)
                if str(e) == "bazarr":
                    # Beim zweiten Mal sieht Bazarr nach, ob es die Datei noch gibt.
                    time.sleep(5)
                    set_aside(video, language)
                    if key in unreadable:
                        continue
            if stop() and not told:
                return
            if told:
                entry = {"wann": time.strftime("%d.%m. %H:%M"), "ergebnis": told, "sekunden": round(time.monotonic() - start), "genau": list(tried_with)}
                change_state(lambda s: s["ton"].__setitem__(title, entry))
                finished(title, "Ton: " + told)
                forget_swap(key)
        more = {"verglichen": SIDE_RULES, **({"andere": tried_with[-1]} if tried_with and tried_with[-1].startswith("Wie ") else {}),
                **({"ergebnis": "ausgerichtet", "wann": time.strftime("%d.%m. %H:%M"), "verschoben": True} if told else {})}
        change_state(lambda s: s["passt"][key].update(more) if key in s["passt"] else None)

def match_parts(video, language, path, stop=lambda: wish_now["stopp"]):
    """Gleicht ab. Vermutet LAPSE nur, dass das Tempo nicht stimmt, wird das zuerst versucht."""
    guess, told = [], ""
    own_sound(video, language, path)
    first = next(iter(inside), None)
    # Bei Filmen zuerst am Untertitel im Video: Dort gibt es weder Musik noch
    # Synchronsprecher. Bei Folgen klappt der Ton gut, da nur zur Not.
    if first and is_long(lines_of(path)):
        told = match_at(video, language, path, stop, None, first)
        if stop() or not told.startswith(("unsicher", "LAPSE")):
            return told
    told = match_at(video, language, path, stop, guess)
    if guess and told.startswith("unsicher") and not stop():
        told = match_at(video, language, path, stop, None)
    if first and told.startswith("unsicher") and not stop() and not is_long(lines_of(path)):
        own_sound(video, language, path)
        told = match_at(video, language, path, stop, None, first)
    return told

def match_at(video, language, path, stop, guess, line_up=None):
    """Misst mit LAPSE stückweise und verschiebt jeden Abschnitt für sich. In einem
    Stück gemessen streckt LAPSE lieber die ganze Datei. Geschrieben wird nur, wenn
    LAPSE das Ergebnis danach im Ganzen bestätigt."""
    stream = next(iter(own_sound(video, language, path)), "")
    sound = track = int(stream[2:]) if stream else None
    where = ", " + LANGUAGE_OF_SOUND[stream] if stream else ""
    if line_up:
        track, where = line_up, ", Untertitel im Video"
        tried_with.append("Am Untertitel im Video, " + line_up)
    lines = lines_of(path)
    if len(lines) < 30:
        return "zu wenig Zeilen, unverändert"
    step("Liest den Untertitel im Video" if line_up else "Hört die Tonspur ab" + where)
    before = ask_lapse(video, track, lines)
    if before.get("error"):
        tried_with.append("LAPSE: " + str(before["error"])[:200])
        return "LAPSE antwortet nicht, unverändert"
    # Im falschen Tempo passt kein Stück, also erst umrechnen, dann messen.
    pace_here, original = pace_of(before), lines
    if guess is not None and pace_here == 1 and pace_of(before, False) != 1:
        pace_here = pace_of(before, False)
        guess.append(pace_here)
    if pace_here != 1:
        tried_with.append("Tempo %.4f, gerechnet mit %.4f" % (before["ratio"], pace_here))
        lines = [(a * pace_here, b * pace_here, text) for a, b, text in lines]

    known, last, limit = {}, [], [patience] if is_long(lines) and not line_up else []

    def ask_all(some, text):
        """Fragt drei zugleich, nichts doppelt. None, wenn jemand abgebrochen hat."""
        answers = {key: known[tuple(piece)] for key, piece in some.items() if tuple(piece) in known}
        with concurrent.futures.ThreadPoolExecutor(3) as pool:
            asked = {pool.submit(ask_lapse, video, track, piece, *(one() for one in limit)): key for key, piece in some.items() if key not in answers}
            for i, one in enumerate(concurrent.futures.as_completed(asked), 1):
                step(text + where, 100 * i // len(asked))
                if stop():
                    pool.shutdown(cancel_futures=True)
                    return None
                if one.result().get("sigma"):
                    answers[asked[one]] = known[tuple(some[asked[one]])] = one.result()
        return answers

    def measure(lines):
        """Der Versatz jeder Zeile. None, wenn nichts klar ist, False nach einem Abbruch."""
        answers = ask_all(pieces_of(lines), "Misst Abschnitt für Abschnitt")
        if answers is None:
            return False
        votes = [(*span, told["offset_ms"] / 1000, told["sigma"]) for span, told in answers.items()
                 if told.get("ratio") == 1 and told.get("parts") == 1]
        tried_with.append("Stücke: " + " ".join("%d:%02d-%d:%02d=%+.1f(%.1f)" % (a // 60, a % 60, b // 60, b % 60, o, s) for a, b, o, s in sorted(votes) if abs(o) <= 60))
        last[:] = [share_right(lines, votes)]
        found = steps_in(lines, votes)
        if not found:
            return None
        offsets, levels = found

        def settle(changes):
            """Rückt die Schnitte dorthin, wo es am besten passt. False nach einem Abbruch."""
            for _ in range(3):
                # Liegt der beste Schnitt weit weg, von dort aus noch einmal.
                tries = {(i, k): piece for i in changes for k, piece in cuts_around(lines, offsets, i).items()}
                answers = ask_all(tries, "Sucht die genauen Schnitte")
                if answers is None:
                    return False
                again = []
                for i in changes:
                    # Am richtigen Schnitt liegen die meisten Zeilen dort, wo jemand spricht.
                    fits = {k: told["confidence"] for (j, k), told in answers.items() if j == i and abs(told["offset_ms"]) <= 700}
                    if not fits or offsets[i] == offsets[i - 1]:
                        continue
                    k, left, right = max(fits, key=fits.get), offsets[i - 1], offsets[i]
                    tried_with.append("Schnitt bei %d:%02d: %s" % (lines[k][0] // 60, lines[k][0] % 60, ", ".join(
                        "%d:%02d=%.3f" % (lines[j][0] // 60, lines[j][0] % 60, fits[j]) for j in sorted(fits))))
                    # Nur im selben Ausschnitt vergleichbar. Hätte LAPSE es hier lieber ganz woanders, bleibt es im Zweifel.
                    if k != i and fits[k] <= answers.get((i, i), {}).get("confidence", 0) or any(offsets[j] not in (left, right) for j in range(min(i, k), max(i, k))):
                        continue
                    for j in range(min(i, k), max(i, k)):
                        offsets[j] = left if j < k else right
                    if abs(lines[k][0] - lines[i][0]) > 60:
                        again.append(k)
                if not again:
                    break
                changes = again
            return True

        cuts = lambda: [i for i in range(1, len(lines)) if offsets[i] != offsets[i - 1]]
        if not settle(cuts()):
            return False
        for _ in range(4):
            # Kurze Abschnitte gehen zwischen langen unter. Der beste Zweifel gewinnt, dann von vorn.
            doubts = doubts_in(lines, offsets, levels)[:30]
            if not doubts:
                break
            tries = {(doubt, new): with_step(lines, offsets, doubt if new else None, doubt[:2]) for doubt in doubts for new in (False, True)}
            answers = ask_all(tries, "Prüft fragliche Abschnitte")
            if answers is None:
                return False
            # Hätte LAPSE es lieber woanders, zählt das nur gegen die neue Stufe.
            fit = lambda key: answers[key]["confidence"] if key in answers and (not key[1] or abs(answers[key]["offset_ms"]) <= 700) else 0
            gains = {doubt: (fit((doubt, True)) - fit((doubt, False))) * len(tries[doubt, True]) for doubt in doubts if fit((doubt, True)) and fit((doubt, False))}
            tried_with.append("Zweifel: " + ", ".join("%d:%02d-%d:%02d %+.1f: %.3f statt %.3f" % (
                lines[a][0] // 60, lines[a][0] % 60, lines[b - 1][1] // 60, lines[b - 1][1] % 60, o, fit(((a, b, o), True)), fit(((a, b, o), False))) for a, b, o in doubts))
            a, b, offset = max(gains, key=gains.get) if gains else (0, 0, 0)
            if not gains or gains[a, b, offset] < 0.8:
                break
            offsets[a:b] = [offset] * (b - a)
            if not settle([i for i in (a, b) if i in cuts()]):
                return False
        return offsets

    quiet = not line_up and is_long(lines) and before["verdict"] == "unsure" and pace_here == 1 == before["ratio"] and abs(before["offset_ms"]) <= 60000
    if quiet or pace_here != 1 and before.get("parts") == 1:
        # Nur anderes Tempo und überall derselbe Versatz: gleich so, wenn es überall stimmt.
        # In lauten Filmen ist an vielen Stellen nichts zu messen, da kommen die
        # brauchbaren Antworten langsam.
        quick = limit[:]
        limit[:] = [lambda: 120] if quiet else quick
        offset = before["offset_ms"] / 1000
        moved = shifted(lines, [offset] * len(lines))
        pieces = [[line for line in moved if at <= line[0] < at + 480] for at in range(0, int(moved[-1][0]), 240)]
        answers = ask_all({(piece[0][0], piece[-1][1]): piece for piece in pieces if len(piece) >= 20}, "Prüft das Tempo" if pace_here != 1 else "Prüft den Versatz")
        limit[:] = quick
        if answers is None:
            return "abgebrochen, unverändert"
        votes = [(*span, told["offset_ms"] / 1000, told["sigma"]) for span, told in answers.items() if told.get("ratio") == 1 and told.get("parts") == 1]
        if quiet:
            tried_with.append("%d Antworten auf %d Stücke: " % (len(answers), len(pieces)) + " ".join("%d:%02d=%+.1f(%.1f)" % (a // 60, a % 60, o, s) for a, _, o, s in sorted(votes)))
            fits = is_steady(moved, votes)
        else:
            found = steps_in(moved, votes)
            fits = found and max(map(abs, found[0])) <= 0.4 and share_right(moved, votes) >= 0.85
        after = ask_lapse(video, track, moved) if fits else {}
        tried_with.append("Nur Tempo und %+.1f s: %d %% stimmen, nachher %s" % (offset, 100 * share_right(moved, votes), after.get("verdict")))
        if after.get("sigma") and confirmed(before, after, 1) and (not quiet or after["verdict"] != "nothing"):
            step("Speichert")
            if lines_of(path) != original:
                return "abgebrochen, unverändert"
            if pace_here == 1 and abs(offset) < 0.4:
                return "passt schon"
            return (("Tempo umgerechnet, " if pace_here != 1 else "") + "%+.1f s" % offset).replace(".", ",") if put(video, language, path, moved) else "ließ sich nicht speichern"

    moved, offsets = lines, [0] * len(lines)
    for turn in range(4):
        # Ein gutes Ergebnis zeigt beim nächsten Messen, was noch nicht stimmt.
        more = measure(moved)
        if more is None and not turn and limit:
            # Zu wenig Klares: auch auf die langsamen Antworten warten.
            limit[:] = [lambda: 60]
            more = measure(moved)
        if more is False:
            return "abgebrochen, unverändert"
        if more is None or max(map(abs, more)) < 0.4 or turn == 3:
            break
        offsets = [old + (new if not turn or abs(new) >= 0.3 else 0) for old, new in zip(offsets, more)]
        moved = shifted(lines, offsets)
    if more is None and not turn:
        return "unsicher, unverändert"
    starts = [i for i in range(len(lines)) if not i or abs(offsets[i] - offsets[i - 1]) > 0.05]
    said = ["ab %d:%02d %+.1f s" % (lines[i][0] // 60, lines[i][0] % 60, offsets[i]) for i in starts]
    tried_with.append(", ".join(said))
    if max(map(abs, offsets)) < 0.4 and pace_here == 1:
        return "passt schon"
    moved = without_missing(lines, offsets, ask_all)
    if moved is None:
        return "abgebrochen, unverändert"
    step("Prüft das Ergebnis" + where)
    if line_up:
        # Der Ton darf nicht deutlich widersprechen: Auch im Video kann ein falscher Untertitel stecken.
        heard_it = ask_lapse(video, sound, moved)
        tried_with.append("Der Ton dazu: " + repr({key: heard_it.get(key) for key in ("offset_ms", "ratio", "sigma", "verdict", "parts")}))
        if heard_it.get("error") or heard_it.get("verdict") == "solid" and (abs(heard_it["offset_ms"]) > 1000 or abs(heard_it["ratio"] - 1) >= 0.001):
            return "unsicher, unverändert"
    after = ask_lapse(video, track, moved)
    tried_with.append("vorher %s, nachher %s" % tuple(
        {key: told.get(key) for key in ("mode", "offset_ms", "ratio", "sigma", "verdict", "parts")} for told in (before, after)))
    tried_with.append("Stücke, die danach stimmen: %d %%" % (100 * last[0]))
    if not confirmed(before, after, last[0], max(map(abs, offsets))):
        # Fast richtig und nicht besser hinzubekommen: so lassen.
        return "passt, unverändert" if is_near(before) and max(map(abs, offsets)) <= 1 else "unsicher, unverändert"
    step("Speichert")
    if lines_of(path) != original:
        return "abgebrochen, unverändert"
    if not put(video, language, path, moved):
        return "ließ sich nicht speichern"
    return ("Tempo umgerechnet, " if pace_here != 1 else "") + ("%d Abschnitte einzeln verschoben" % len(starts) if len(starts) > 1 else ("%+.1f s" % offsets[0]).replace(".", ","))

def fit_pace(video, language, path):
    """Ein Untertitel für 23,976 Bilder pro Sekunde läuft bei einem Video mit 25
    immer weiter hinterher, das gleicht auch Auto-Sync nicht aus. Sicher ist es,
    wenn er länger ist als das Video. Bazarr rechnet ihn dann um. Gibt zurück, ob
    es nötig war, wo er endete und wie lang das Video ist, oder None."""
    # Füllt [pace], nach einem Neustart hat das noch niemand getan.
    forced_tracks()
    rate, length = pace.get((video.kind, video.id), (0, 0))
    if not 24.9 < rate < 25.1 or length < 300 or not path.lower().endswith(".srt"):
        return None
    ends = sorted(int(l["end"]["total_seconds"]) for l in bazarr("subtitles/contents", {"subtitlePath": path})["data"])
    if len(ends) < 20:
        return None
    # Die letzten zwei sind oft Werbung nach dem Ende.
    end = ends[-3]
    wrong = end > length + 2 >= end * 23.976 / 25
    if wrong:
        bazarr("subtitles", {"action": "change_FPS(from=23.976,to=25.0)", "language": language, "path": path,
                             "type": video.kind, "id": video.id, "forced": "False", "hi": "False"}, "PATCH")
        print("Tempo umgerechnet:", video.title, language, end, "s bei", round(length), "s Video", flush=True)
    return wrong, end, round(length)

def fit_everything():
    """Alle Untertitel, die Bazarr geladen hat, bei Videos mit 25 Bildern."""
    checked, fitted, forced = {}, [], forced_tracks()
    videos = all_movies() + [Episode(row, series) for series in all_series() for row in library(300).get(series["sonarrSeriesId"], [])]
    for video in videos if forced is not None else ():
        if not 24.9 < pace.get((video.kind, video.id), (0, 0))[0] < 25.1:
            continue
        for language in ALWAYS:
            for subtitle in subtitles(video, language):
                # Was schon am Ton geprüft ist, stimmt, auch wenn es länger ist als das Video.
                known = read_state()["passt"].get(key_of(video, language), {})
                if known.get("datei") == file_of(video, subtitle["path"]) and known.get("ergebnis") in ("passt", "ausgerichtet"):
                    continue
                try:
                    with load_lock:
                        found = fit_pace(video, language, subtitle["path"]) if origin(video, language, subtitle["path"]) else None
                except Problem as e:
                    print("Tempo ungeprüft:", video.title, language, e, flush=True)
                    continue
                if found:
                    checked["%s %s" % (video.title, language.upper())] = found[1:]
                    if found[0]:
                        fitted.append("%s %s" % (video.title, language.upper()))
    change_state(lambda s: s.__setitem__("tempo", {"wann": time.strftime("%d.%m. %H:%M"), "umgerechnet": fitted, "geprueft": checked}))

def fresh(video, language, path):
    """Löscht die Datei und lädt sie neu, wie sie beim Anbieter liegt."""
    drop(video, language, path)
    load(video, language)

def drop(video, language, path):
    ids = {"radarrid": video.id} if video.kind == "movie" else {"seriesid": video.series["sonarrSeriesId"], "episodeid": video.id}
    bazarr(video.kind + "s/subtitles", {**ids, "language": language, "forced": "False", "hi": "False", "path": path}, "DELETE")
    library_kept[0] = 0
    video.again()

# In wie viele Abschnitte LAPSE eine Datei zuletzt geteilt hat, jeder rückt für sich.
parts_of = {}

# Vollständige Untertitel, die im Video selbst stecken.
inside = []

# Womit die Übersicht eine Tonspur nennt.
LANGUAGE_OF_SOUND = {}

# Womit verglichen wurde und was Bazarr dazu sagte.
tried_with = []

def own_sound(video, language, path):
    """Die Tonspuren in der Sprache des Untertitels. Von selbst nimmt Bazarr oft
    die erste, und eine Synchronfassung spricht nicht genau dann."""
    known = bazarr("subtitles", {"subtitlesPath": path, "radarrMovieId" if video.kind == "movie" else "sonarrEpisodeId": video.id})["data"]
    tracks = known.get("audio_tracks") or []
    tried_with.append("Ton %s, Untertitel im Video %s" % ([track.get("language") for track in tracks],
                      [track.get("language") for track in known.get("embedded_subtitles_tracks") or [] if not track.get("forced")]))
    name = {"de": "German", "en": "English"}.get(language)
    LANGUAGE_OF_SOUND.clear()
    inside[:] = [track["stream"] for track in known.get("embedded_subtitles_tracks") or [] if not track.get("forced") and track.get("language") in ("German", "English")
                 and re.fullmatch(r"s:\d+", str(track.get("stream")))]
    LANGUAGE_OF_SOUND.update({track["stream"]: {"German": "deutsche Spur", "English": "englische Spur"}.get(track.get("language"), "Spur " + track["stream"][2:]) for track in tracks})
    return [track["stream"] for track in tracks if track.get("language") == name][:2]

def why_not(path):
    """Den Grund nennt Bazarr nur im eigenen Protokoll."""
    for row in bazarr("system/logs")["data"][:50]:
        said = str(row.get("message"))
        if "LAPSE" in said and ("not available" in said or name_of(path) in said):
            return said.replace(path, "").replace("BAZARR ", "")[:250]
    return ""

def moved_by_sound(video, language, path, track=""):
    """Lässt Bazarr die Datei am Ton ausrichten. Um wie viele Sekunden, oder None."""
    def told():
        rows = bazarr(video.kind + "s/history", {video.kind + "id" if video.kind == "episode" else "radarrid": video.id, "length": 20})["data"]
        return [str(row.get("description")) for row in rows if row.get("action") == 5 and row.get("subtitles_path") == path]
    old = len(told())
    before = max((job["job_id"] for job in bazarr("system/jobs")["data"]), default=0)
    bazarr("subtitles", {"action": "sync", "language": language, "path": path, "type": video.kind, "id": video.id,
                         "forced": "False", "hi": "False", "gss": "False", "no_fix_framerate": "False",
                         **({"reference": track} if track else {}),
                         # Mehr als 10 s daneben ist eher ein Irrtum.
                         "quality_max_offset_seconds": "10"}, "PATCH")
    until, where = time.monotonic() + 900, ", " + LANGUAGE_OF_SOUND.get(track, "") if track in LANGUAGE_OF_SOUND else ""
    while time.monotonic() < until:
        time.sleep(1)
        mine = [job for job in bazarr("system/jobs")["data"] if job["job_id"] > before and str(job["job_name"]).startswith("Sync")]
        if mine and all(job["status"] not in ("pending", "running") for job in mine):
            break
        if mine:
            text, share = step_of(mine[-1])
            step(text + where, share)
    new = told()
    moved = len(new) > old and re.search(r"offset of (-?[\d.]+) seconds", new[0])
    tried_with.append("%s: %s" % (track or "von selbst", new[0] if moved else why_not(path)))
    if not moved:
        return None
    split = re.search(r"split in (\d+) parts", new[0])
    parts_of[path] = int(split[1]) if split else 1
    return float(moved[1])

def match_sound(video, language, path):
    """Zweimal, denn Bazarr ist sich auch sicher, wenn es rät: Stimmt das erste
    Ergebnis, bleibt beim zweiten nichts mehr zu tun. Sonst kommt die Datei neu."""
    tried_with.clear()
    if lapse_on():
        return match_parts(video, language, path)
    for track in [""] + own_sound(video, language, path):
        first = moved_by_sound(video, language, path, track)
        if first is not None:
            break
    else:
        return "unsicher, unverändert"
    parts = parts_of[path]
    second = moved_by_sound(video, language, path, track)
    if second is None or abs(second) <= 0.4:
        if parts > 1:
            return "%d Abschnitte einzeln verschoben" % parts
        return ("%+.1f s" % (first + (second or 0))).replace(".", ",")
    if not origin(video, language, path):
        return "unsicher, %+.1f und %+.1f s" % (first, second)
    fresh(video, language, path)
    return "unsicher, wieder wie geladen"

def fit_once():
    """Bei jedem Start für alles, was schon da ist. Neues prüft [load] gleich mit."""
    try:
        fit_everything()
    except Exception as e:
        print("Tempo ungeprüft:", repr(e), flush=True)

def stamp(ms, comma=","):
    return "%02d:%02d:%02d%s%03d" % (ms // 3600000, ms // 60000 % 60, ms // 1000 % 60, comma, ms % 1000)

def text_of(subtitle):
    """Bazarr gibt die Datei zeilenweise heraus, die App bekommt sie als srt, gleich
    ohne Werbung. Aus der Datei selbst kommt die bei der Prüfung am Ton weg."""
    lines = lines_of(subtitle["path"])
    return srt(without_ads(lines)[0] or lines)

# Auf Anfrage ---------------------------------------------------------

def find_new(wanted):
    """Wie [find]. Kennt Bazarr das Video noch nicht, holt es erst, was ihm fehlt."""
    try:
        return find(wanted)
    except Problem as e:
        if str(e) != "kennt-ich-nicht":
            raise
    movie = wanted.get("art") == "movie"
    for _ in range(4):
        try:
            if not tell_bazarr(arr("radarr", "movie") if movie else [], all_movies() if movie else [], [] if movie else arr("sonarr", "series"),
                               {} if movie else {series["sonarrSeriesId"]: series.get("episodeFileCount") for series in all_series()}, True):
                break
        except (OSError, ValueError, KeyError) as e:
            print("Bazarr nicht angestoßen:", repr(e), flush=True)
            break
        time.sleep(2)
        try:
            return find(wanted)
        except Problem as e:
            if str(e) != "kennt-ich-nicht":
                raise
    return find(wanted)

def on_request(wanted):
    language, start = str(wanted.get("sprache") or "").lower(), time.monotonic()
    if not language.isalpha() or len(language) != 2:
        raise Problem("kennt-ich-nicht")
    try:
        video = find_new(wanted)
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
    there, by = subtitles(video, language), ""
    try:
        if there:
            result, subtitle = "schon da", there[0]
        else:
            if limit_reached():
                # Vielleicht ist der neue Tag schon da. Bazarr wartet sonst sechs Stunden.
                bazarr("providers", {"action": "reset"}, "POST")
            result, subtitle = "geladen", load(video, language)
            by = subtitle.get("von", "")
        text = text_of(subtitle)
    except Problem as e:
        note(video.title, language, str(e), "Anfrage", time.monotonic() - start)
        raise
    note(video.title, language, result, "Anfrage", time.monotonic() - start, by)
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
        yield movie, usual_language(state)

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
    """Filme, die heute und gestern dazukamen, der neueste zuerst, in beiden Sprachen."""
    for movie, added in newest_movies():
        if added < yesterday():
            return
        if not state["filme"].get(str(movie.id), {}).get("fertig"):
            yield from in_all(state, movie)

def in_all(state, video, series_id=None):
    """Das Video in jeder der festen Sprachen, außer die Serie soll nichts laden."""
    return [(video, language) for language in wanted_for(video.kind, video.row) if state["wahl"].get(str(series_id)) != ""]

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

def nothing(key, problem):
    """Merkt sich, wozu es nichts gab: bei allen, oder nur bei denen, die noch frei waren."""
    def remember(state):
        now = time.time()
        if problem.sure:
            state["nichts"][key] = now
            state["gesucht"].pop(key, None)
        else:
            state["gesucht"].setdefault(key, {}).update(dict.fromkeys(problem.asked, now))
    change_state(remember)

def nobody_new(asked):
    """Haben alle, die jetzt frei sind, hiernach schon gesucht? Dann lohnt es sich
    erst wieder, wenn ein anderer sein Tageslimit zurückhat."""
    free = [name for name, state in providers().items() if state is True]
    return bool(free) and all(time.time() - asked.get(name, 0) < REST_DAYS * 86400 for name in free)

def evening():
    loaded, tries, troubles = 0, 0, 0
    ended = "nichts mehr zu tun"
    try:
        if any("LimitExceeded" in str(free) for free in providers().values()):
            ask_again()
        state = read_state()
        for key, video, language, why in coming_up(state):
            if key in state["gesucht"] and nobody_new(state["gesucht"][key]):
                continue
            if tries >= MAX_TRIES:
                raise Problem("genug gesucht")
            if evening_ends:
                raise Problem("abgebrochen")
            tries, start, by = tries + 1, time.monotonic(), ""
            try:
                by = load(video, language).get("von", "")
                result, loaded = "geladen", loaded + 1
            except Problem as e:
                result = str(e)
                if result in ("limit", "pause"):
                    raise
                if result == "bazarr":
                    troubles += 1
                    if troubles >= 3:
                        raise
                else:
                    nothing(key, e)
            note(video.title, language, result, why, time.monotonic() - start, by)
    except Problem as e:
        ended = {"limit": "Tageslimit erreicht", "pause": "Anbieter machen gerade Pause", "bazarr": "Bazarr antwortet nicht"}.get(str(e), str(e))
    said = "%s: %d geladen, %d gesucht, %s" % (time.strftime("%d.%m. %H:%M"), loaded, tries, ended)
    change_state(lambda s: s.__setitem__("abend", said))
    print("Abend", said, flush=True)

# Abbrechen auf der Übersicht beendet auch den großen Lauf, nach der Suche, die gerade läuft.
evening_lock, evening_ends = threading.Lock(), []

def run_evening():
    if evening_lock.acquire(blocking=False):
        evening_ends.clear()
        try:
            evening()
        except Exception as e:
            print("Abend abgebrochen:", repr(e), flush=True)
        finally:
            evening_lock.release()
            live.update(titel="", schritt="", prozent=None)

# Auf Knopfdruck ------------------------------------------------------
# Die Knöpfe auf der Übersicht laden alles, was dort auf Deutsch und Englisch
# fehlt, DE und EN nur die eine Sprache, auch wozu es gestern nichts gab. Ein Auftrag nach dem anderen.

WISH = re.compile(r"((film|serie)-\d+|(staffel|folge)-\d+-\d+)(\.(de|en)(\.ton|\.neu|\.andere)?)?")
wishes, wish_lock, wish_now = [], threading.Lock(), {"titel": "", "offen": 0, "stopp": False}

def videos_of(wish):
    """Name und Videos zu film-Id, serie-Id, staffel-Id-Nummer oder folge-Id-Folgenid."""
    kind, first, *more = wish.split("-")
    if kind == "film":
        some = [movie for movie in all_movies() if movie.id == int(first)]
        return some[0].title if some else "", some
    series = next((one for one in all_series() if one["sonarrSeriesId"] == int(first)), None)
    if series is None:
        return "", []
    rows = library().get(int(first), [])
    rows = [row for row in rows if (row["season"] > 0 if kind == "serie" else row["season"] == int(more[0]) if kind == "staffel"
                                    else row["sonarrEpisodeId"] == int(more[0]))]
    some = [Episode(row, series) for row in rows]
    if kind == "folge" and some:
        return some[0].title, some
    return series["title"] + (" Staffel " + more[0] if kind == "staffel" else ""), some

def wish_for(video):
    return "film-%d" % video.id if video.kind == "movie" else "folge-%d-%d" % (video.series["sonarrSeriesId"], video.id)

def match_all(name, videos, language):
    """Gleicht die Dateien mit dem Ton ab, nicht die Untertitel im Video."""
    jobs = [(video, subtitle["path"]) for video in videos for subtitle in subtitles(video, language)]
    done, told = 0, ""
    for i, (video, path) in enumerate(jobs):
        if wish_now["stopp"]:
            break
        wish_now.update(titel="%s %s, Abgleich mit dem Ton" % (video.title, language.upper()), offen=len(jobs) - i)
        start = time.monotonic()
        step("Gleicht mit dem Ton ab", title="%s %s" % (video.title, language.upper()))
        with sound_lock:
            step("Gleicht mit dem Ton ab", title="%s %s" % (video.title, language.upper()))
            told, done = match_sound(video, language, path), done + 1
        if lapse_on() and not told.startswith(("abgebrochen", "LAPSE")):
            keep(video, language, path, "ausgerichtet" if told.endswith((" s", "verschoben")) else "passt" if told.startswith("passt") else "unklar")
        print("Abgleich:", video.title, language, told, round(time.monotonic() - start), "s", flush=True)
        entry = {"wann": time.strftime("%d.%m. %H:%M"), "ergebnis": told, "sekunden": round(time.monotonic() - start), "genau": list(tried_with)}
        change_state(lambda s: s["ton"].__setitem__("%s %s" % (video.title, language.upper()), entry))
        finished("%s %s" % (video.title, language.upper()), "Ton: " + told)
    change_state(lambda s: s.__setitem__("knopf", "%s mit dem Ton abgeglichen: %s" % (
        name, told if len(jobs) == 1 else "%d von %d" % (done, len(jobs)))))

def fresh_all(name, videos, language):
    for video in videos:
        for subtitle in subtitles(video, language):
            if origin(video, language, subtitle["path"]):
                wish_now.update(titel="%s %s, neu" % (video.title, language.upper()), offen=1)
                fresh(video, language, subtitle["path"])
                finished("%s %s" % (video.title, language.upper()), "neu geladen")
    change_state(lambda s: s.__setitem__("knopf", "%s neu geladen" % name))

def others_all(name, videos, language):
    """Schreibt auf, welche Fassungen die Anbieter noch haben. Bazarr gibt immer
    nur die beste heraus, deshalb wird jede kurz gesperrt. Danach ist keine mehr
    gesperrt und die Datei wieder die alte."""
    for video in videos:
        found, path = [], next((s["path"] for s in subtitles(video, language) if origin(video, language, s["path"])), None)
        try:
            while path and len(found) < 10 and not wish_now["stopp"]:
                row = origin(video, language, path)
                if not row.get("subs_id") or row["subs_id"] in [one["subs_id"] for one in found]:
                    break
                wish_now.update(titel="%s %s, Fassung %d" % (video.title, language.upper(), len(found) + 1), offen=1)
                lines = bazarr("subtitles/contents", {"subtitlePath": path})["data"]
                found.append({**{key: row.get(key) for key in ("provider", "subs_id", "score", "matches", "dont_matches", "description")},
                              "zeilen": [[l["start"]["total_seconds"], l["end"]["total_seconds"], l["content"]] for l in lines]})
                refuse(video, language, path, row)
                video.again()
                path = load(video, language)["path"]
        except Problem as e:
            print("Keine weitere Fassung:", video.title, language, e, flush=True)
        finally:
            for i, one in enumerate(found):
                bazarr(video.kind + "s/blacklist", {"provider": one["provider"], "subs_id": one["subs_id"]}, "DELETE")
                if not i:
                    video.again()
                    for subtitle in subtitles(video, language) if len(found) > 1 else []:
                        drop(video, language, subtitle["path"])
                    try:
                        load(video, language)
                    except Problem as e:
                        print("Alte Fassung kam nicht zurück:", video.title, language, e, flush=True)
        with open(os.path.join(DATA, "fassungen-%s-%d-%s.json" % (video.kind, video.id, language)), "w", encoding="utf-8") as f:
            json.dump({"datei": name_of(video.row["path"]), "fassungen": found}, f, ensure_ascii=False)
    change_state(lambda s: s.__setitem__("knopf", "%s: %d Fassungen gefunden" % (name, len(found)) if videos else "unbekannt"))

# Selbst hochgeladen ---------------------------------------------------
# Eine Datei von der Übersicht. Sie kommt neben das Video und wird danach am Ton
# geprüft und ausgerichtet wie eine geladene.

UPLOAD = re.compile(r"film-\d+|folge-\d+-\d+")
MAX_UPLOAD = 5000000
# Auftrag → Video, Sprache und Zeilen.
uploads = {}
COMMON = {"de": "und ich nicht das ist du die der sie wir ein es was mir mich aber wenn auch haben", "en": "the you and is to it that what of i my your this we are have for not"}

def by_myself(video, language, path):
    return read_state()["selbst"].get(key_of(video, language)) == file_of(video, path)

def decoded(data):
    """Viele Dateien sind noch nicht in UTF-8."""
    if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
        return data.decode("utf-16", "replace")
    try:
        return data.decode("utf-8-sig")
    except UnicodeDecodeError:
        return data.decode("cp1252", "replace")

def unpacked(name, data):
    """Die Anbieter geben oft eine ZIP heraus. Darin muss genau ein Untertitel sein."""
    try:
        with zipfile.ZipFile(io.BytesIO(data)) as box:
            some = [one for one in box.infolist() if one.filename.lower().endswith((".srt", ".vtt", ".ass", ".ssa")) and not one.filename.startswith("__MACOSX")]
            if len(some) != 1:
                raise ValueError("In der ZIP sind %d Untertitel. Bitte entpacken und einen auswählen." % len(some) if some else "In der ZIP ist kein Untertitel.")
            with box.open(some[0]) as f:
                text = f.read(MAX_UPLOAD + 1)
            if len(text) > MAX_UPLOAD:
                raise ValueError("Die Datei ist zu groß für einen Untertitel.")
            return name_of(some[0].filename), text
    except (zipfile.BadZipFile, RuntimeError, NotImplementedError, OSError, EOFError) as e:
        raise ValueError("Die ZIP lässt sich nicht öffnen.") from e

def read_lines(name, data):
    """Die Zeilen einer srt, vtt, ass oder ssa. ValueError sagt, was nicht stimmt."""
    if data[:4] == b"PK\x03\x04":
        name, data = unpacked(name, data)
    text = decoded(data).replace("\r\n", "\n").replace("\r", "\n")
    seconds = lambda at: sum(float(part) * 60 ** i for i, part in enumerate(reversed(at.replace(",", ".").split(":"))))
    lines = []
    if re.search(r"^\[Events\]", text, re.M | re.I):
        order = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
        for row in text[re.search(r"^\[Events\]", text, re.M | re.I).end():].split("\n"):
            kind, _, rest = row.partition(":")
            if kind.strip().lower() == "format":
                order = [one.strip().lower() for one in rest.split(",")]
            elif kind.strip().lower() == "dialogue":
                its = dict(zip(order, rest.split(",", len(order) - 1)))
                said = its.get("text", "")
                if re.search(r"\{[^}]*\\p[1-9]", said):
                    # Eine Zeichnung, kein Text.
                    continue
                said = re.sub(r"\{[^}]*\}", "", said).replace("\\N", "\n").replace("\\n", "\n").replace("\\h", " ").strip()
                if said and re.fullmatch(r"\s*\d+:\d+:\d+(\.\d+)?\s*", its.get("start", "")) and re.fullmatch(r"\s*\d+:\d+:\d+(\.\d+)?\s*", its.get("end", "")):
                    lines.append((seconds(its["start"]), seconds(its["end"]), said))
    else:
        at = r"((?:\d{1,3}:)?\d{1,2}:\d{1,2}[,.]\d{1,3})"
        found = list(re.finditer(r"^[ \t]*%s[ \t]*-->[ \t]*%s.*$" % (at, at), text, re.M))
        for i, one in enumerate(found):
            said = text[one.end():found[i + 1].start() if i + 1 < len(found) else len(text)]
            # Nach einer Leerzeile kommt nur noch die Nummer der nächsten.
            said = re.sub(r"\n[ \t]*\n\s*[^\n]*\s*$", "", said) if i + 1 < len(found) else said
            said = "\n".join(row.strip() for row in said.split("\n") if row.strip())
            if said:
                lines.append((seconds(one[1]), seconds(one[2]), said))
    if not lines:
        raise ValueError("Das ist kein lesbarer Untertitel. Es gehen srt, vtt, ass, ssa und ZIP.")
    return sorted((a, max(b, a + 0.1), said) for a, b, said in lines)

def spoken_in(lines):
    """de oder en, wenn der Text klar eines davon ist."""
    words = collections.Counter(re.findall(r"[a-zäöüß]+", re.sub(r"<[^>]*>", " ", " ".join(said for _, _, said in lines)).lower()))
    every = sum(words.values())
    counts = {code: sum(words[word] for word in some.split()) for code, some in COMMON.items()}
    best, other = sorted(counts, key=counts.get, reverse=True)
    return best if counts[best] >= 20 and counts[best] > 3 * counts[other] and counts[best] * 100 >= every * 12 else ""

def one_video(what):
    kind, first, *more = what.split("-")
    if kind == "film":
        return next((movie for movie in all_movies() if movie.id == int(first)), None)
    series = next((one for one in all_series() if one["sonarrSeriesId"] == int(first)), None)
    rows = bazarr("episodes", {"episodeid[]": int(more[0])})["data"] if series else []
    return next((Episode(row, series) for row in rows if row.get("path") and row["sonarrSeriesId"] == int(first)), None)

def receive(form, data):
    """Nimmt eine Datei an oder fragt nach: [ja] nennt, was schon beantwortet ist.
    Gibt eine Frage zurück oder None. ValueError sagt, was nicht stimmt."""
    what, language, yes = form.get("was", ""), form.get("sprache", ""), form.get("ja", "").split(" ")
    if not UPLOAD.fullmatch(what) or language not in ("", *ALWAYS):
        raise ValueError("Unbekanntes Video.")
    lines = read_lines(form.get("name", ""), data)
    lines = without_ads(lines)[0] or lines
    video = one_video(what)
    if video is None:
        raise ValueError("Das Video kennt Bazarr nicht mehr. Seite neu laden.")
    language = language or spoken_in(lines)
    if not language:
        return {"frage": "sprache", "text": "%s: Welche Sprache hat der Untertitel?" % video.title}
    name, asks = LANGUAGES[language], []
    if "sicher" not in yes:
        if too_few(video, lines):
            asks.append("Er hat nur %d Zeilen, das sind vermutlich nur einzelne Stellen." % len(lines))
        if subtitles(video, language):
            asks.append("Es liegt schon ein Untertitel auf %s da. Er wird ersetzt." % name)
        elif has(video, language):
            asks.append("Im Video steckt schon einer auf %s. Plezy nimmt den zuerst." % name)
    if asks:
        return {"frage": "sicher", "sprache": language, "text": "%s, %s. %s" % (video.title, name, " ".join(asks))}
    wish = "%s.%s.hoch" % (what, language)
    uploads[wish] = video, language, lines
    # Auch doppelt: Die erste ist vielleicht gerade in Arbeit.
    wishes.append(wish)
    return None

def take_in(wish):
    video, language, lines = uploads.pop(wish)
    title = "%s %s" % (video.title, language.upper())
    wish_now.update(titel=title, offen=1)
    step("Wartet auf die laufende Prüfung", title=title)
    with sound_lock, load_lock:
        step("Legt den Untertitel neben das Video", title=title)
        video.again()
        old, key = subtitles(video, language), key_of(video, language)
        if old:
            # Was ersetzt wird, bleibt aufgehoben.
            store = os.path.join(DATA, "ersetzt-%s-%d.json" % (key.replace(" ", "-"), time.time()))
            with open(store, "w", encoding="utf-8") as f:
                json.dump([{"pfad": s["path"], "zeilen": lines_of(s["path"])} for s in old], f, ensure_ascii=False)
        hand_in(video, language, lines)
        path, until = "", time.monotonic() + 60
        while not path and time.monotonic() < until:
            time.sleep(0.5)
            video.again()
            for subtitle in subtitles(video, language):
                try:
                    now = lines_of(subtitle["path"])
                    if abs(len(now) - len(lines)) <= 2 and abs(now[0][0] - lines[0][0]) < 0.1 and abs(now[-1][0] - lines[-1][0]) < 0.1:
                        path = subtitle["path"]
                except (Problem, IndexError, KeyError, TypeError):
                    pass
        library_kept[0] = 0
        if not path:
            finished(title, "ließ sich nicht speichern")
            return change_state(lambda s: s.__setitem__("knopf", title + " ließ sich nicht speichern"))
        for subtitle in old:
            if subtitle["path"] != path:
                drop(video, language, subtitle["path"])
        forget_swap(key)
        change_state(lambda s: (s["passt"].pop(key, None), s["vertauscht"].pop(key, None), s["selbst"].__setitem__(key, file_of(video, path)),
                                s.__setitem__("knopf", title + " hochgeladen")))
        try:
            fit_pace(video, language, path)
        except (Problem, KeyError, TypeError, ValueError) as e:
            print("Tempo ungeprüft:", video.title, language, repr(e), flush=True)
        just_loaded.insert(0, (video, language))
    to_check["wann"] = 0
    print("Hochgeladen:", title, len(lines), "Zeilen", flush=True)
    finished(title, "hochgeladen" + (", wird gleich am Ton geprüft" if lapse_on() else ""))
    nudge.set()

# Aufträge für etwas Neues, die niemand angeklickt hat, und woran einer vorzeitig endete.
newcomers = {}

def fulfil(wish):
    if wish.endswith(".hoch"):
        return take_in(wish) if wish in uploads else None
    new = wish in newcomers
    what, _, only = wish.partition(".")
    only, _, sound = only.partition(".")
    name, videos = videos_of(what)
    if name and only:
        name += " " + only.upper()
    if sound:
        return {"neu": fresh_all, "andere": others_all}.get(sound, match_all)(name, videos, only)
    jobs = [(video, language) for video in videos for language in wanted_for(video.kind, video.row) if only in ("", language) and not has(video, language)]
    loaded, missed, ended = 0, 0, ""
    if jobs and limit_reached():
        # Vielleicht ist der neue Tag schon da, wie auf Anfrage.
        bazarr("providers", {"action": "reset"}, "POST")
    for i, (video, language) in enumerate(jobs):
        if wish_now["stopp"]:
            ended = "abgebrochen"
            break
        wish_now.update(titel="%s %s" % (video.title, language.upper()), offen=len(jobs) - i)
        start, by, problem = time.monotonic(), "", None
        try:
            video.again()
            if has(video, language):
                continue
            by, result = load(video, language).get("von", ""), "geladen"
            loaded += 1
        except Problem as e:
            problem, result = e, str(e)
        note(video.title, language, result, "neu" if new else "Knopf", time.monotonic() - start, by)
        if result == "keiner":
            missed += 1
            # Zu Neuem gibt es oft erst Stunden später etwas, da sucht der Abend noch einmal.
            if not new:
                nothing("%s %s %s" % (video.kind, video.id, language), problem)
        elif problem:
            ended = RESULTS.get(result, result)
            if new:
                newcomers[wish] = result
            break
    said = ", ".join(["%d geladen" % loaded] + (["%d nicht gefunden" % missed] if missed else []) + ([ended] if ended else []))
    change_state(lambda s: s.__setitem__("neues" if new else "knopf", (time.strftime("%d.%m. %H:%M, ") if new else "") + "%s: %s" % (name or "unbekannt", said if jobs else "fehlt nichts")))

def run_wishes():
    """Arbeitet ab, was angeklickt wurde. Der Auftrag bleibt bis zum Ende in der Liste."""
    with wish_lock:
        while wishes:
            try:
                fulfil(wishes[0])
            except Exception as e:
                print("Auftrag abgebrochen:", wishes[0], repr(e), flush=True)
                if wishes[0] in newcomers:
                    newcomers[wishes[0]] = "bazarr"
                change_state(lambda s: s.__setitem__("knopf", "Bazarr antwortet nicht"))
            finally:
                if wish_now["stopp"]:
                    newcomers.update(dict.fromkeys(newcomers, "abgebrochen"))
                wishes.pop(0)
                if wish_now["stopp"]:
                    wishes.clear()
                wish_now.update(titel="", offen=0, stopp=False)
                live.update(titel="", schritt="", prozent=None)

def wish_clerk():
    while True:
        if wishes:
            run_wishes()
        time.sleep(0.3)

# Neu dazugekommen ----------------------------------------------------
# Bazarr erfährt von Radarr und Sonarr sofort, was dazukam. Hier steht, was
# schon bekannt ist, mit dem Pfad: Eine bessere Fassung zählt auch als neu.
# Was verschwindet, bleibt stehen, sonst wäre nach einem Ausfall alles neu.

KNOWN = os.path.join(DATA, "bekannt.json")

def known_videos():
    try:
        with open(KNOWN, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None

def keep_known(known):
    with open(KNOWN + ".neu", "w", encoding="utf-8") as f:
        json.dump(known, f, ensure_ascii=False)
    os.replace(KNOWN + ".neu", KNOWN)

# Wann Bazarr zu welchem Film oder welcher Serie schon angestoßen wurde.
told_bazarr = {}

def tell_bazarr(films, movies, shows, counts, now=False):
    """Bazarr sieht nur einmal in der Stunde bei Radarr und Sonarr nach, wenn es deren
    Nachricht verpasst. Fehlt ihm etwas, holt es das hier sofort, nur diesen Film
    oder diese Serie. Nimmt es etwas nicht, fragt das immer seltener."""
    here, missing = {movie.id: name_of(movie.row["path"]) for movie in movies}, {}
    for film in films:
        file = film.get("movieFile") or {}
        name = name_of(str(file.get("relativePath") or file.get("path") or ""))
        if file and (film["id"] not in here or name and name != here[film["id"]]):
            missing["movies", film["id"]] = str(film.get("title")), file.get("id")
    for show in shows:
        files = (show.get("statistics") or {}).get("episodeFileCount") or 0
        if files > (counts.get(show["id"]) or 0):
            missing["series", show["id"]] = str(show.get("title")), files
    # Bei einer Anfrage ist nur die eine Hälfte nachgesehen.
    for one in [one for one in list(told_bazarr) if one not in missing and not now]:
        told_bazarr.pop(one, None)
    for (kind, number), (title, what) in missing.items():
        last, times, before = told_bazarr.get((kind, number), (0, 0, None))
        times = times if before == what else 0
        if time.time() - last < (0, 25, 300, 1800)[min(times, 3)] and not (now and time.time() - last > 5):
            continue
        told_bazarr[kind, number] = time.time(), times + 1, what
        print("Fehlt Bazarr noch, holt es jetzt:", title, flush=True)
        bazarr(kind, {"radarrid" if kind == "movies" else "seriesid": number, "action": "sync"}, "PATCH")
    return bool(missing)

def newly_there(before):
    """Was seit dem letzten Mal dazukam: Auftrag und Pfad, Filme zuerst, Folgen
    der Reihe nach. [before] merkt sich die Zahl der Folgen je Serie: Alle
    Folgen zu lesen dauert, das geschieht nur, wenn sich etwas tut, und alle zehn Minuten."""
    # Dieselbe Fassung noch einmal geholt heißt gleich, hat bei Radarr aber eine neue Nummer.
    films, movies = arr("radarr", "movie"), all_movies()
    counts = {series["sonarrSeriesId"]: series.get("episodeFileCount") for series in all_series()}
    try:
        if tell_bazarr(films, movies, arr("sonarr", "series"), counts):
            movies, counts = all_movies(), {series["sonarrSeriesId"]: series.get("episodeFileCount") for series in all_series()}
    except (Problem, OSError, ValueError, KeyError) as e:
        print("Bazarr nicht angestoßen:", repr(e), flush=True)
    files = {movie["id"]: (movie.get("movieFile") or {}).get("id") for movie in films}
    there = {wish_for(movie): "%s|%s" % (movie.row["path"], files.get(movie.id)) for movie in movies}
    if counts != before.get("zahl") or time.time() - before.get("seit", 0) > 600:
        before.update(zahl=counts, seit=time.time(), folgen=library())
    there.update({"folge-%d-%d" % (series, row["sonarrEpisodeId"]): row["path"] for series, rows in before["folgen"].items()
                  if series in counts for row in rows})
    known = known_videos()
    if known is None:
        # Beim allerersten Mal ist nichts neu.
        keep_known(there)
        return []
    # Bis zum 31.12.2026 stand die Nummer nicht dabei.
    old = {wish: path for wish, path in there.items() if known.get(wish) and known[wish] != path and known[wish] == path.rpartition("|")[0]}
    if old:
        keep_known({**known, **old})
    return [(wish, path) for wish, path in there.items() if wish not in old and known.get(wish) != path]

def for_the_evening(new):
    """Welche neuen Folgen bis zum Abend warten. Kommt eine ganze Serie oder
    Staffel, zählen sofort nur die ersten fünf Folgen, bei einer angefangenen
    Serie die nächsten fünf, sonst wäre das Tageslimit gleich weg. Zu einer
    Serie, die schon da ist, zählen auch einzelne spätere."""
    series_of = lambda wish: wish.split("-")[1]
    now, recent = time.time(), {}

    def remember(state):
        recent.update({wish: at for wish, at in state["frisch"].items() if now - at < 86400})
        recent.update({wish: recent.get(wish, now) for wish, _ in new if wish.startswith("folge-")})
        state["frisch"] = recent
    change_state(remember)
    came = collections.Counter(map(series_of, recent))
    before = {series_of(wish) for wish in known_videos() or {} if wish.startswith("folge-") and wish not in recent}
    waits, begun = set(), read_state()["serien"]
    for series, rows in library(600).items():
        first = min((row["season"] for row in rows if row["season"] > 0), default=0)
        seen = begun.get(str(series))
        coming = [row["sonarrEpisodeId"] for row in rows if seen and row["season"] > 0 and place(row) > (seen["staffel"], seen["folge"])][:FIRST]
        for row in rows:
            wish, there = "folge-%d-%d" % (series, row["sonarrEpisodeId"]), str(series) in before
            start = row["sonarrEpisodeId"] in coming if seen else 0 < row["episode"] <= FIRST and (row["season"] == first or there and row["season"] > 0)
            if wish in recent and not start and not (there and came[str(series)] <= FIRST):
                waits.add(wish)
    return waits

def greet(new):
    """Sucht für alles Neue. Ist das Tageslimit voll oder drückt jemand auf
    Abbrechen, bleibt der Rest für den Abend."""
    silent = {"folge-%s-" % key for key, language in read_state()["wahl"].items() if language == ""}
    later = for_the_evening(new)
    for i, (wish, path) in enumerate(new):
        known = known_videos() or {}
        keep_known({**known, wish: path})
        if wish in later or wish.startswith(tuple(silent)):
            continue
        newcomers[wish] = ""
        wishes.append(wish)
        while wish in wishes:
            time.sleep(0.2)
        ended = newcomers.pop(wish)
        if ended == "bazarr":
            # Später noch einmal, dieses hier auch.
            return keep_known(known)
        if ended:
            return keep_known({**known, **dict(new)})

def doorman():
    before, waiting = {}, set()
    while True:
        try:
            new = newly_there(before)
            # Erst beim zweiten Blick: Bis dahin weiß Bazarr, was im Video steckt.
            ripe = [one for one in new if one in waiting]
            waiting = set(new)
            if ripe:
                print("Neu dazugekommen:", len(ripe), flush=True)
                greet(ripe)
        except Exception as e:
            print("Neues nicht nachgesehen:", repr(e), flush=True)
        time.sleep(30)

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
        for lock in (evening_lock, wish_lock):
            lock.acquire()
        quitting.append(True)
        for lock in (sound_lock, load_lock, heard_lock, state_lock):
            lock.acquire()
        print("Neue Fassung da, Neustart", flush=True)
        time.sleep(1)
        os._exit(0)

# Übersicht ------------------------------------------------------------

LANGUAGES = {"de": "Deutsch", "en": "Englisch"}
PROVIDERS = {"opensubtitlescom": "OpenSubtitles", "subdl": "SubDL", "subsource": "SubSource", "tvsubtitles": "TVSubtitles", "subvault": "SubVault"}
# So viel geben die Konten am Tag her, nur für die Anzeige. Bei OpenSubtitles mit VIP, ohne sind es 20.
LIMITS = {"opensubtitlescom": 1000, "subdl": 50}
# SubSource zählt Anfragen statt Downloads.
WINDOWS = (("Minute", 60, 60), ("Stunde", 3600, 1800), ("Tag", 86400, 7200))
SUBSOURCE_SINCE = "28.12.2026 23:12"
RESULTS = {"geladen": "geladen", "schon da": "war schon da", "keiner": "nichts gefunden", "limit": "Tageslimit erreicht",
           "pause": "Anbieter machen Pause", "bazarr": "Bazarr antwortet nicht", "kennt-ich-nicht": "Video nicht erkannt"}

STYLE = """:root{--grund:#0d0f14;--karte:#161a22;--innen:#1e232d;--rand:#262c38;--text:#eceff4;--leise:#939cad;--blau:#4c82f7;--gruen:#35c07f;--rot:#e0787e}
*{box-sizing:border-box;scrollbar-width:thin;scrollbar-color:#39414f transparent}
body{font:15px/1.4 system-ui,sans-serif;background:var(--grund);color:var(--text);margin:0;padding:18px;overflow-wrap:anywhere}
h1{font-size:24px;margin:0 0 16px;letter-spacing:-.01em}h2{font-size:17px;margin:0}h3{font-size:13px;color:var(--leise);margin:20px 0 6px;font-weight:600}
p{margin:10px 0;color:var(--leise);font-size:14px}p b{color:var(--text)}
main{display:grid;gap:16px;align-items:start}main>*{min-width:0}
.karte{background:var(--karte);border:1px solid var(--rand);border-radius:16px;padding:16px}
.kopf{display:flex;justify-content:space-between;align-items:baseline;gap:10px;margin-bottom:8px}
button{font:inherit;font-weight:600;color:#fff;background:#2d63dd;border:0;border-radius:10px;padding:10px 16px;cursor:pointer}button:hover{background-color:#3b72ee}
select,input{font:inherit;font-size:14px;color:var(--text);background:var(--innen);border:1px solid var(--rand);border-radius:9px;padding:7px 10px;max-width:100%}
input{width:100%;margin:4px 0 0;padding:9px 12px}:focus-visible{outline:2px solid var(--blau);outline-offset:2px}
.kacheln{display:grid;grid-template-columns:repeat(3,1fr);gap:10px}.kacheln div{background:var(--innen);border-radius:12px;padding:11px 12px}
.kacheln b{display:block;font-size:20px}.kacheln span,small{color:var(--leise);font-size:13px}
.kacheln .fehlt{grid-column:1/-1;display:grid;grid-template-columns:1fr 1fr;gap:4px 10px}.kacheln .fehlt>span,.kacheln .fehlt>b{grid-column:1/-1}.kacheln .fehlt div{padding:0;background:none}.kacheln .fehlt div b{display:inline;margin-right:6px}.kacheln .fehlt small{display:block}
.leiste{display:flex;flex-wrap:wrap;gap:12px;align-items:center;justify-content:space-between;margin-top:14px}
#laeuft{background:#173526;border-radius:12px;padding:10px 14px;margin:12px 0;display:flex;flex-wrap:wrap;align-items:center;gap:4px 12px}#laeuft b{color:#7fe0b0}
#laeuft .balken{flex:1 1 100%;order:4;overflow:hidden}#laeuft .balken u{transition:width .8s}.weiter u{width:30%;animation:lauf 1.4s ease-in-out infinite alternate}
@keyframes lauf{from{margin-left:0}to{margin-left:70%}}@media(prefers-reduced-motion:reduce){.weiter u{animation:none}}
#fertig{list-style:none;margin:10px 0;padding:0}#fertig li{padding:4px 0;font-size:14px}#fertig span{color:var(--leise)}
#laeuft small{flex:1 1 100%;order:3;color:#a9cdbb}#laeuft button{margin-left:auto;padding:5px 12px;font-size:13px;background:#2b4a3a}
.lade{flex:none;width:32px;height:32px;padding:0;border-radius:9px;background:#2d63dd center/18px no-repeat;background-image:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='white' stroke-width='2.4' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M12 4v11m-5-5 5 5 5-5M5 20h14'/%3E%3C/svg%3E")}
.lade:hover{background-color:#3b72ee}.lade.da{background-color:transparent;background-image:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='%2335c07f' stroke-width='2.6' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='m5 13 4.5 4.5L19 7.5'/%3E%3C/svg%3E")}
.lade.an{background-image:none;background-color:#26416f;cursor:default;position:relative}.lade.an::after{content:"";position:absolute;inset:8px;border:2px solid #fff;border-right-color:transparent;border-radius:50%;animation:dreh .8s linear infinite}
@keyframes dreh{to{transform:rotate(1turn)}}summary>.lade{order:-1}.z>.lade+div{flex:1;min-width:0}
@media(max-width:799px){.karte{padding:12px}.serie,.serie details{padding:0 8px}.serie summary{flex-wrap:wrap}.serie summary>span:not(.lade){flex:1 0 auto;max-width:calc(100% - 60px)}.serie summary i{margin-left:auto}}
details{border-radius:12px}#links>details{background:var(--karte);border:1px solid var(--rand);border-radius:16px;margin-top:12px;padding:0 16px}
summary{cursor:pointer;padding:11px 0;font-weight:600;display:flex;align-items:center;gap:8px;list-style:none}summary::-webkit-details-marker{display:none}
summary::before{content:"";flex:none;width:7px;height:7px;border:solid var(--leise);border-width:0 2px 2px 0;transform:rotate(-45deg);transition:transform .15s}
details[open]>summary::before{transform:rotate(45deg)}#links>details>summary{padding:14px 0;font-size:16px}
summary i{font-style:normal;font-weight:400;font-size:13px;color:var(--leise);margin-left:auto;text-align:right;flex:none}
.inhalt{padding-bottom:10px}details details{background:var(--innen);margin:6px 0;padding:0 12px}
.z{display:flex;gap:12px;align-items:center;justify-content:space-between;padding:8px 0;border-top:1px solid var(--rand)}.z:first-child{border-top:0}
.z small{display:block}.satz{margin-top:5px;color:var(--text)}.satz b{color:var(--leise);font-weight:400;margin-right:4px}.r{text-align:right;flex:none;max-width:60%}details .z{font-size:14px}
.m{display:inline-block;font-size:11px;font-weight:700;line-height:18px;border:1px solid var(--gruen);border-radius:6px;padding:0 6px;margin-left:4px;background:var(--gruen);color:#06291a;font-variant-numeric:tabular-nums}
.m.e{background:none;color:var(--gruen)}.m.n{background:none;border:1px dashed #6d4448;color:var(--rot)}.m.w{background:#2d63dd;border-color:#2d63dd;color:#fff}
.legende{display:flex;flex-wrap:wrap;gap:4px 14px;font-size:13px;color:var(--leise);margin:10px 0 0}.legende .m{margin:0 5px 0 0}
.k{position:relative;font-weight:700;line-height:18px;cursor:pointer}.k::after{content:"";position:absolute;inset:-9px -2px}.m.n.k:hover{background:#6d4448;color:#fff}
.hoch{display:inline-block;vertical-align:middle;width:26px;height:20px;padding:0;margin-left:6px;border:1px solid #46506250;border-radius:6px;background:#2a3140 center/13px no-repeat;background-image:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='%23c3cad6' stroke-width='2.6' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M12 16V4m-5 5 5-5 5 5M5 20h14'/%3E%3C/svg%3E");position:relative}
button.hoch::after{content:"";position:absolute;inset:-9px -3px}button.hoch:hover{background-color:#3b4558}.legende .hoch{margin:0 5px 0 0}
#bestand>.fertige{background:none;border-top:1px solid var(--rand);border-radius:0;margin:6px 0 0;padding:0}.fertige>summary{color:var(--leise)}
dialog{background:var(--karte);color:var(--text);border:1px solid var(--rand);border-radius:16px;padding:20px;width:min(420px,calc(100vw - 32px))}dialog::backdrop{background:#000a}dialog p{color:var(--text);font-size:15px;margin:0 0 18px}
dialog div{display:flex;flex-wrap:wrap;gap:10px;justify-content:flex-end}dialog .still{background:#2a3140}
.m.k:not(.n):hover{filter:brightness(1.2)}.k.an{cursor:default;animation:puls 1s ease-in-out infinite alternate}@keyframes puls{to{opacity:.35}}
.serie{background:var(--innen);margin:6px 0;padding:0 12px}.serie details{background:#272d39}.serie .z{border-color:#363e4d}
.serie>summary{flex-wrap:wrap}.serie>summary>span:not(.lade){flex:1;min-width:0}.serie>summary i{margin:0}
@media(max-width:799px){.serie>summary>span:not(.lade){flex:1 0 calc(100% - 70px)}.serie>summary i{margin-left:auto}}
.balken{flex:0 0 100%;height:4px;border-radius:4px;background:#333b49;overflow:hidden}
.balken u{display:block;height:100%;background:var(--gruen)}.fertig{color:var(--gruen)}.weg{display:none}
.anbieter{display:flex;flex-wrap:wrap;align-items:center;gap:6px 10px;background:var(--innen);border-radius:12px;padding:10px 14px;margin:6px 0}.anbieter b{flex:1 0 auto}
.anbieter span{font-size:14px}.anbieter .m{font-size:11px;margin:0}.voll{background:var(--rot)!important}.knopf{padding:5px 12px;font-size:13px;white-space:nowrap}
@media(max-width:1199px){#plan{max-height:70vh;overflow-y:auto}}
@media(min-width:800px){main{grid-template-columns:minmax(0,1fr) minmax(0,1fr)}#links{grid-column:1}#mitte{grid-column:1}#rechts{grid-column:2;grid-row:1/span 2}}
@media(min-width:1200px){body{height:100vh;display:flex;flex-direction:column;padding:20px 24px 0}
main{flex:1;min-height:0;width:100%;max-width:1900px;margin:0 auto;grid-template-columns:minmax(0,5fr) minmax(0,4fr) minmax(0,5fr)}h1{width:100%;max-width:1900px;margin:0 auto 16px}
main>*{grid-row:1!important;max-height:100%;overflow-y:auto;padding-bottom:20px}#links{grid-column:1}#mitte{grid-column:2}#rechts{grid-column:3}}"""

SCRIPT = """const $=(s,e=document)=>e.querySelector(s),merk=()=>JSON.parse(sessionStorage.offen||(innerWidth<800?'[]':'["geladen"]'));
async function holen(u){const a=await fetch(u);if(!a.ok)throw 0;return a.text()}
async function fuellen(i,u){try{i.innerHTML=await holen(u);return 1}catch{i.textContent='Ging nicht. Seite neu laden.'}}
document.addEventListener('toggle',async e=>{const d=e.target;
 if(d.id&&!(d.classList.contains('fertige')&&gesucht())){const m=merk().filter(x=>x!=d.id);if(d.open)m.push(d.id);sessionStorage.offen=JSON.stringify(m)}
 if(!d.open||!d.dataset.url||d.dataset.da)return;d.dataset.da=1;const i=$('.inhalt',d);i.textContent='Wird geladen …';
 if(!await fuellen(i,d.dataset.url))delete d.dataset.da;warten()},true);
async function wahl(s){s.disabled=true;let ok=false;
 try{ok=(await fetch('/sprache',{method:'POST',body:new URLSearchParams({serie:s.dataset.serie,sprache:s.value})})).ok}catch{}
 s.disabled=false;if(!ok)alert('Nicht gespeichert');else document.querySelectorAll('select[data-serie=\"'+s.dataset.serie+'\"]').forEach(x=>x.value=s.value)}
const gesucht=()=>$('#bestand input')?.value||'';
function falten(){const w=gesucht();document.querySelectorAll('.fertige').forEach(d=>{const da=!!$('[data-name]:not(.weg)',d);d.classList.toggle('weg',!da);d.open=w?da:merk().includes(d.id)})}
function suchen(f){const w=f.value.toLowerCase();document.querySelectorAll('#bestand [data-name]').forEach(x=>x.classList.toggle('weg',!x.dataset.name.includes(w)));falten()}
function frage(text,...knoepfe){return new Promise(gut=>{const d=document.createElement('dialog'),p=document.createElement('p'),z=document.createElement('div');p.textContent=text;
 knoepfe.forEach(([name,wert],i)=>{const b=document.createElement('button');b.textContent=name;if(wert===null)b.className='still';b.onclick=()=>{d.returnValue=String(i);d.close()};z.append(b)});
 d.append(p,z);d.onclose=()=>{d.remove();gut(d.returnValue===''?null:knoepfe[+d.returnValue][1])};document.body.append(d);d.showModal()})}
function hochladen(was){const f=document.createElement('input');f.type='file';if(matchMedia('(pointer:fine)').matches)f.accept='.srt,.vtt,.ass,.ssa,.zip';
 f.onchange=()=>f.files[0]&&senden(was,f.files[0]);f.click()}
async function senden(was,datei){if(datei.size>5e6)return frage('Die Datei ist zu groß für einen Untertitel.',['OK',null]);
 const q={was,name:datei.name,sprache:'',ja:''};
 for(;;){let a,t='';try{a=await fetch('/hochladen?'+new URLSearchParams(q),{method:'POST',body:datei});t=await a.text()}catch{return frage('Ging nicht. Ist der Server erreichbar?',['OK',null])}
  if(a.status==204){alt='';return stand()}
  if(a.status!=409)return frage(a.status==400?t:'Bazarr antwortet nicht.',['OK',null]);
  const r=JSON.parse(t);
  if(r.frage=='sprache'){const s=await frage(r.text,['Abbrechen',null],['Deutsch','de'],['Englisch','en']);if(!s)return;q.sprache=s}
  else{if(!await frage(r.text+' Trotzdem hochladen?',['Abbrechen',null],['Hochladen',true]))return;q.sprache=r.sprache;q.ja='sicher'}}}
const warten=()=>{const o=($('#laeuft')?.dataset.offen||'').split(' ');document.querySelectorAll('[data-was]').forEach(b=>b.classList.toggle('an',o.includes(b.dataset.was)))};
async function neu(){const r=$('#rechts'),oben=[r.scrollTop,scrollY],such=$('#bestand input')?.value||'',auf={};
 document.querySelectorAll('#bestand .serie[open]').forEach(d=>auf[d.dataset.url]=[...d.querySelectorAll('details')].map(x=>x.open));
 try{const s=new DOMParser().parseFromString(await holen('/'),'text/html');
  document.querySelectorAll('#links>details').forEach(d=>{const n=s.getElementById(d.id);$('.inhalt',d).innerHTML=$('.inhalt',n).innerHTML;$('i',d).innerHTML=$('i',n).innerHTML})}catch{}
 fuellen($('#plan'),'/plan');const h=document.createElement('div');if(!await fuellen(h,'/bestand'))return;
 for(const d of h.querySelectorAll('.serie')){const w=auf[d.dataset.url];if(!w)continue;await fuellen($('.inhalt',d),d.dataset.url);d.dataset.da=1;d.open=true;d.querySelectorAll('details').forEach((x,i)=>x.open=w[i])}
 $('#bestand').replaceChildren(...h.childNodes);const f=$('#bestand input');f.value=such;if(such)suchen(f);else falten();r.scrollTop=oben[0];scrollTo(0,oben[1]);warten()}
function gleich(a,b){if(a.nodeType!=1){if(a.data!=b.data)a.data=b.data;return}
 if(a.id!='stand'){for(const x of [...a.attributes])if(!b.hasAttribute(x.name))a.removeAttribute(x.name);for(const x of b.attributes)if(a.getAttribute(x.name)!=x.value)a.setAttribute(x.name,x.value)}
 const s=[...a.childNodes],n=[...b.childNodes];n.forEach((y,i)=>{const x=s[i];if(!x)a.append(y);else if(x.nodeName!=y.nodeName||x.id!=y.id)x.replaceWith(y);else gleich(x,y)});s.slice(n.length).forEach(x=>x.remove())}
let nr='',zuletzt=0,offen=false,uhr,alt='';async function stand(){clearTimeout(uhr);let h;try{h=await holen('/stand')}catch{h='Keine Verbindung'}
if(h!=alt){const n=document.createElement('div');n.innerHTML=h;gleich($('#stand'),n);alt=h}
 const l=!!$('#laeuft'),n=$('#nr')?.dataset.nr||nr;if(nr&&n!=nr)offen=true;nr=n;warten();
 if(offen&&(!l||Date.now()-zuletzt>8000)){offen=false;zuletzt=Date.now();neu()}
 uhr=setTimeout(stand,document.hidden?15000:l?1000:4000)}
document.addEventListener('visibilitychange',()=>{if(!document.hidden)stand()});
async function ton(b,w){b.disabled=true;let ok=false;try{ok=(await fetch('/ton',{method:'POST',body:new URLSearchParams({was:w})})).ok}catch{}
 b.disabled=false;alt='';if(!ok)alert('Ging nicht');stand()}
async function nochmal(b){b.disabled=true;let ok=false;try{ok=(await fetch('/anbieter',{method:'POST'})).ok}catch{}b.disabled=false;alt='';if(!ok)alert('Ging nicht');stand()}
async function stopp(b){b.disabled=true;try{await fetch('/stopp',{method:'POST'})}catch{}}
document.addEventListener('click',async e=>{const h=e.target.closest('button.hoch');if(h){e.preventDefault();return hochladen(h.dataset.hoch)}
 const b=e.target.closest('.lade,.k');if(!b)return;e.preventDefault();if(!b.dataset.was||b.classList.contains('an'))return;
 b.classList.add('an');let ok=false;try{ok=(await fetch('/hole',{method:'POST',body:new URLSearchParams({was:b.dataset.was})})).ok}catch{}
 if(!ok){b.classList.remove('an');alert('Ging nicht')}else stand()});
stand();fuellen($('#plan'),'/plan');fuellen($('#bestand'),'/bestand').then(()=>{falten();warten()});merk().forEach(i=>{const d=document.getElementById(i);if(d)d.open=true});"""

def e(text):
    return html.escape(str(text), True)

def line(title, small="", right="", left=""):
    return "<div class=z>" + left + "<div>%s%s</div><div class=r>%s</div></div>" % (e(title), "<small>%s</small>" % e(small) if small else "", right)

def fold(title, count, inside, name="", url="", open_=False, left=""):
    """Etwas zum Aufklappen. Mit [url] kommt der Inhalt erst dann."""
    return "<details%s%s%s><summary>%s<span>%s</span><i>%s</i></summary><div class=inhalt>%s</div></details>" % (
        " id='%s'" % e(name) if name else "", " data-url='%s'" % e(url) if url else "", " open" if open_ else "",
        left, e(title), count, inside)

def language_choice(state, key):
    """Die Sprache der Serie zum Umstellen."""
    chosen, now = state["wahl"].get(key, "auto"), usual_language(state)
    names = {"auto": "automatisch (%s)" % LANGUAGES.get(now, now or "noch keine"), **LANGUAGES}
    names.update({chosen: names.get(chosen, chosen)} if chosen else {})
    names[""] = "nicht laden"
    return "<select data-serie='%s' onchange='wahl(this)'>%s</select>" % (e(key), "".join(
        "<option value='%s'%s>%s</option>" % (e(code), " selected" if code == chosen else "", e(name)) for code, name in names.items()))

def choose_language(form):
    """Von der Übersicht. Die letzte Wahl zählt, ob dort oder in der App."""
    key, language = form.get("serie", [""])[0], form.get("sprache", [""])[0]
    if language not in ("", "auto") and not (language.isascii() and language.isalpha() and len(language) == 2):
        return False
    if not key.isdigit():
        return False
    if language == "auto":
        change_state(lambda state: state["wahl"].pop(key, None))
    else:
        change_state(lambda state: state["wahl"].__setitem__(key, language))
    return True

def marks(kind, row):
    """Deutsch und Englisch, sonst nichts: blau als Datei daneben, umrandet im Video."""
    return {code: beside for code, beside in languages_of(kind, row).items() if code in ALWAYS}

def button(wish, lacks):
    """Lädt, was fehlt. Fehlt nichts, steht da ein Häkchen."""
    if not lacks:
        return "<span class='lade da' title='Fertig'></span>"
    return "<button class=lade data-was='%s' title='Fehlende laden' aria-label='Fehlende Untertitel laden'></button>" % e(wish)

def chip(wish, code, text, kind="n"):
    """Ein DE oder EN zum Anklicken: sucht nur diese Sprache."""
    return "<button class='m %s k' data-was='%s.%s' title='Nur %s laden'>%s</button>" % (kind, e(wish), code, LANGUAGES[code], e(text))

def sound_chip(wish, code, text, kind=""):
    return "<button class='m %s k' data-was='%s.%s.ton' title='%s mit dem Ton abgleichen'>%s</button>" % (kind, e(wish), code, LANGUAGES[code], e(text))

def upload_button(wish):
    return "<button class=hoch data-hoch='%s' title='Eigenen Untertitel hochladen' aria-label='Eigenen Untertitel hochladen'></button>" % e(wish)

def show_marks(kind, row, wish):
    """Die nötigen Sprachen und was sonst da ist. Was fehlt, lässt sich anklicken und laden, eine Datei abgleichen."""
    found, needed = marks(kind, row), wanted_for(kind, row)
    return "".join(chip(wish, code, code.upper()) if code not in found else sound_chip(wish, code, code.upper()) if found[code]
                   else "<span class='m e'>%s</span>" % code.upper() for code in ALWAYS if code in needed or code in found) + upload_button(wish)

def missing(kind, rows):
    """Wie viele Untertitel noch fehlen, je Sprache. Extras zählen nicht, für die wird nie etwas geladen."""
    found = [(marks(kind, row), wanted_for(kind, row)) for row in rows if kind == "movie" or row["season"]]
    return ({code: sum(code in needed and code not in some for some, needed in found) for code in ALWAYS},
            len(found), sum(len(needed) for _, needed in found))

def by_day(entries, why):
    """Verlauf, je Tag zum Aufklappen, der letzte Tag ist offen."""
    days = {}
    for entry in entries:
        days.setdefault(entry["zeit"][:6], []).append(entry)
    names = {time.strftime("%d.%m.", time.localtime(time.time() - 86400 * i)): n for i, n in ((1, "Gestern"), (0, "Heute"))}
    return "".join(fold(names.get(day, day), len(some), "".join(line(
        entry["titel"], "%s Uhr · %s · %s s" % (entry["zeit"][7:], why(entry) + (" · " + PROVIDERS.get(entry["von"], entry["von"]) if entry.get("von") else ""),
                                       str(entry["sekunden"]).replace(".", ",")),
        "<span class='m%s'>%s</span>" % (" w" if entry["ergebnis"] in ("geladen", "schon da") else " n", e(entry["sprache"].upper())))
        for entry in some), open_=i == 0) for i, (day, some) in enumerate(days.items())) or "<p>Noch nichts.</p>"

def moment(when):
    """Der Zeitpunkt zu 28.12. 23:12. Das Jahr steht nicht dabei, es ist das letzte passende."""
    year = time.localtime().tm_year
    try:
        then = time.mktime(time.strptime("%s %d" % (when, year), "%d.%m. %H:%M %Y"))
        return then if then < time.time() + 86400 else time.mktime(time.strptime("%s %d" % (when, year - 1), "%d.%m. %H:%M %Y"))
    except ValueError:
        return 0

def subsource_requests(entries):
    """Geschätzt, Bazarr verrät es nicht: je Suche eine Anfrage, je Download noch
    eine, dazu alle 6 Stunden eine je Staffel oder Film. Als Zeitpunkt und Anzahl."""
    since, asked, found = time.mktime(time.strptime(SUBSOURCE_SINCE, "%d.%m.%Y %H:%M")), {}, []
    for entry in reversed(entries):
        then = moment(entry["zeit"])
        if then < max(since, time.time() - 86400) or entry["ergebnis"] not in ("geladen", "keiner"):
            continue
        number, about = 1 + (entry.get("von") == "subsource"), re.sub(r"E\d+$", "", entry["titel"])
        if then - asked.get(about, 0) > 6 * 3600:
            asked[about] = then
            number += 1
        found.append((then, number))
    return found

def used_share(entries):
    """Wie voll SubSource ist, in Prozent: das vollste der drei Zeitfenster."""
    found, now = subsource_requests(entries), time.time()
    # Die Liste kennt nur volle Minuten.
    # Am 28.12.2026 standen bei SubSource 766, geschätzt waren 743.
    return max(100 * sum(some for then, some in found if then > now - max(seconds, 60)) * 766 / 743 / most for _, seconds, most in WINDOWS)

def show_limits(loaded, entries):
    """Je Anbieter, was er heute hergab und ob er noch etwas hergibt."""
    try:
        found = providers()
    except Problem:
        return "<p>Bazarr antwortet nicht</p>"
    counts, rows = {}, []
    for entry in loaded:
        # Bis zum 28.12.2026 gab es nur OpenSubtitles, da stand der Anbieter nicht dabei.
        by = entry.get("von") or "opensubtitlescom"
        counts[by] = counts.get(by, 0) + 1
    for name, free in found.items():
        number, most, full = counts.get(name, 0), LIMITS.get(name), "LimitExceeded" in str(free)
        share = 100 if full else min(100, 100 * number // most if most else used_share(entries) if name == "subsource" else 0)
        rows.append("<div class=anbieter><b>%s</b><span>%s</span>%s%s</div>" % (
            e(PROVIDERS.get(name, name)), "%d von %s" % (number, most or "∞"),
            "<span class='m e'>frei</span>" if free is True else
            "<button class='m n k' onclick='nochmal(this)' title='Bazarr fragt den Anbieter wieder'>%s · neu versuchen</button>" % ("am Limit" if full else "macht Pause"),
            "<div class=balken><u class='%s' style='width:%d%%'></u></div>" % ("voll" if share >= 100 else "", share)))
    return "<h3>Tageslimit</h3>" + ("".join(rows) or "<p>In Bazarr ist kein Anbieter eingeschaltet.</p>")

# Wie viele Dateien da sind und wie viele davon noch zu prüfen. Zählen dauert
# etwas, deshalb nebenher und höchstens alle 20 Sekunden.
to_check = {"wann": 0, "offen": None, "alle": 0, "laeuft": False}
# Wie viele Untertitel in der ganzen Sammlung fehlen, je Sprache: Folgen, Filme.
lacking = {}

def count_open():
    try:
        state = read_state()
        every = sum(1 for _ in unchecked({**state, "passt": {}}))
        to_check.update(offen=sum(1 for _ in unchecked(state)), alle=every)
        episodes = missing("episode", [row for rows in library(600).values() for row in rows])[0]
        movies = missing("movie", [movie.row for movie in all_movies()])[0]
        lacking.update({code: (episodes[code], movies[code]) for code in ALWAYS})
    except Exception as e:
        print("Nicht gezählt:", repr(e), flush=True)
    finally:
        to_check.update(wann=time.time(), laeuft=False)

def count_again():
    if time.time() - to_check["wann"] > 20 and not to_check["laeuft"]:
        to_check["laeuft"] = True
        threading.Thread(target=count_open, daemon=True).start()

def show_lacking():
    """Jede Folge und jeder Film zählt je Sprache einzeln."""
    number = lambda n: "{:,}".format(n).replace(",", ".")
    count = lambda n, one, more: "%s %s" % (number(n), one if n == 1 else more)
    return "<div class=fehlt><span>Fehlt noch</span>%s</div>" % ("".join(
        "<div><b>%s</b><span>%s</span><small>%s</small></div>" % (number(sum(lacking[code])), LANGUAGES[code], " · ".join(
            [count(lacking[code][0], "Folge", "Folgen"), count(lacking[code][1], "Film", "Filme")])) for code in ALWAYS) if lacking else "<b>…</b>")

def show_sound(state):
    if not lapse_on():
        return ""
    if to_check["offen"] is None:
        return "<h3>Prüfung am Ton</h3><p>Wird gezählt …</p>"
    left, every = to_check["offen"], to_check["alle"]
    swapped = [one for one in state["vertauscht"].values() if one.get("wann") == today()][-8:]
    judged = [entry for entry in state["passt"].values() if not still_open(entry, entry["datei"])]
    counts = collections.Counter(entry["ergebnis"] for entry in judged)
    unsure = sorted((entry["titel"] + (" (Video ist %s)" % entry["folge"] if entry.get("folge") else "") for entry in judged if entry["ergebnis"] == "unklar"), key=str.casefold)
    now, hand = may_check(state), state["hand"].get("was") == "an"
    busy = now and left or live["titel"] and sound_lock.locked() and not wishes
    press = "<button class=knopf onclick='ton(this,\"%s\")'>%s</button>" % (("aus", "Stoppen") if busy else ("an", "Jetzt starten")) if busy or left else ""
    return ("<h3>Prüfung am Ton</h3><div class=anbieter><b>%s</b><span>%d von %d</span>%s<div class=balken><u style='width:%d%%'></u></div>"
            "<small style='flex:1 1 100%%'>%s</small></div>") % (
        "Alles geprüft" if not left else "Noch %d" % left, every - left, every, press, 100 * (every - left) // every if every else 100,
        e(" · ".join(["%d passten" % counts["passt"], "%d ausgerichtet" % counts["ausgerichtet"], "%d unklar" % counts["unklar"]]
                     + ([] if not left else ["läuft, bis alles geprüft ist" if hand else "läuft bis %d Uhr" % NIGHT[1] if now
                                                 else "startet um %d Uhr von selbst" % NIGHT[0] if time.time() < state["hand"].get("bis", 0) else "Neues kommt gleich dran"])))
        + ("<br>Folge falsch nummeriert, Untertitel passend getauscht: " + e(", ".join("%s (ist wohl %s)" % (one["titel"], one["von"]) for one in swapped)) if swapped else "")
        + ("<br>Unklar, unverändert: " + e(", ".join(unsure[:8]) + (" …" if len(unsure) > 8 else "")) if unsure else ""))

def show_live():
    """Der grüne Kasten, solange gesucht, geladen oder abgeglichen wird."""
    busy = wishes or evening_lock.locked() or live["titel"]
    nr = just_done[0][0] if just_done else 0
    if not busy:
        return "<div id=nr data-nr='%d' hidden></div>" % nr
    share, small = live["prozent"], []
    if live["schritt"]:
        small.append(live["schritt"] + (" %d %%" % share if share is not None else ""))
    if live["titel"]:
        small.append("seit %d s" % (time.monotonic() - live["seit"]))
    ending = wish_now["stopp"] or evening_lock.locked() and evening_ends
    if ending:
        small.append("wird abgebrochen")
    elif wish_now["offen"] > 1:
        small.append("noch %d" % wish_now["offen"])
    elif len(wishes) > 1:
        small.append("danach %d %s" % (len(wishes) - 1, "Auftrag" if len(wishes) == 2 else "Aufträge"))
    return "<div id=laeuft data-offen='%s'><b>%s</b>%s<small>%s</small>%s</div><div id=nr data-nr='%d' hidden></div>" % (
        e(" ".join(wishes)), e(live["titel"] or wish_now["titel"] or "Es geht gleich los …"),
        "<button onclick='stopp(this)'>Abbrechen</button>" if (wishes or evening_lock.locked()) and not ending else "", e(" · ".join(small)),
        "<div class=balken><u style='width:%d%%'></u></div>" % share if share is not None else "<div class='balken weiter'><u></u></div>", nr)

def show_state():
    state, today = read_state(), time.strftime("%d.%m.")
    count_again()
    loaded = [entry for entry in state["liste"] if entry["ergebnis"] == "geladen" and entry["zeit"].startswith(today)]
    asked = sum(entry["grund"] == "Anfrage" for entry in loaded)
    tile = lambda head, text: "<div><span>%s</span><b>%s</b></div>" % (e(head), e(text))
    return ("<div class=kacheln>" + tile("Heute geladen", len(loaded)) + tile("Davon angefragt", asked) + tile("Nächster Lauf", AT) + show_lacking() + "</div>"
            + show_limits(loaded, state["liste"]) + show_sound(state)
            + show_live() + ("<ul id=fertig>%s</ul>" % "".join("<li><small>%s</small> %s <span>%s</span></li>" % (e(at), e(title), e(result))
                                                             for _, at, title, result in just_done) if just_done else "")
            + ("<p>Neu dazugekommen: %s</p>" % e(state["neues"]) if state["neues"] else "")
            + ("<p>Per Knopf: %s</p>" % e(state["knopf"]) if state["knopf"] else "")
            + ("<p>Tempo der vorhandenen Untertitel (Videos mit 25 Bildern/s): %d geprüft, %d umgerechnet</p>" % (
                len(state["tempo"]["geprueft"]), len(state["tempo"]["umgerechnet"])) if state["tempo"].get("geprueft") else "")
            + ("<p>Links und Werbung: %d Untertitel durchgesehen, aus %d entfernt</p>" % (len(state["werbung"]["dateien"]), len({(one["titel"], one["datei"]) for one in removed_ads()}))
               if state["werbung"].get("dateien") else "")
            + show_others(state)
            + "<p>Letzter Lauf: %s<br>Letzte Wiedergabe, die Plex gemeldet hat: %s</p>" % (
                e(state["abend"] or "noch nie"), e(state["plex"] or "noch nie")))

def show_others(state):
    both = [entry for key, entry in state["passt"].items() if entry["ergebnis"] in ("passt", "ausgerichtet")
            and state["passt"].get(key[:-2] + {"de": "en", "en": "de"}.get(key[-2:], ""), {}).get("ergebnis") in ("passt", "ausgerichtet")]
    return "<p>Deutsch und Englisch verglichen: %d von %d, %d dabei neu ausgerichtet</p>" % (
        sum(not side_open(entry) for entry in both), len(both), sum(bool(entry.get("verschoben")) for entry in both)) if both else ""

def show_plan():
    """Die nächsten hundert. Für einen Abend reicht das, nicht zu allem gibt es etwas."""
    rows = [line("%d. %s" % (i, video.title), why, chip(wish_for(video), language, language.upper(), "w"))
            for i, (_, video, language, why) in enumerate(itertools.islice(coming_up(read_state()), 100), 1)]
    return "".join(rows) or "<p>Es ist alles geladen.</p>"

def show_library():
    """Wo am meisten fehlt, steht oben, Fertiges unten und eingeklappt. Serien ohne Folgen nicht."""
    episodes, left = library(300), lambda counts: sum(counts[0].values())
    series = [(s, missing("episode", episodes[s["sonarrSeriesId"]])) for s in all_series() if episodes.get(s["sonarrSeriesId"])]
    series.sort(key=lambda one: (not one[1][1], -left(one[1]), one[0]["title"].lower()))
    movies = [(m, missing("movie", [m.row])) for m in all_movies()]
    movies.sort(key=lambda one: (-left(one[1]), one[0].title.lower()))
    def row(s, counts):
        lacks, number, all_ = counts
        if not number:
            state = "nur Extras"
        elif not left(counts):
            state = "<span class=fertig>fertig</span>"
        else:
            state = "".join(chip("serie-%d" % s["sonarrSeriesId"], code, "%s fehlt %d" % (code.upper(), n)) for code, n in lacks.items() if n)
        return ("<details class=serie data-url='/bestand?serie=%d' data-name='%s'><summary>%s<span>%s</span><i>%s</i>%s</summary><div class=inhalt></div></details>" % (
            s["sonarrSeriesId"], e(s["title"].lower()), button("serie-%d" % s["sonarrSeriesId"], left(counts)) if number else "", e(s["title"]), state,
            "<div class=balken><u style='width:%d%%'></u></div>" % (100 * (all_ - left(counts)) // all_) if number else ""))
    done = lambda some: sum(bool(counts[1]) and not left(counts) for _, counts in some)
    def film(m, counts):
        return "<div class=z data-name='%s'>%s<div>%s</div><div class=r>%s</div></div>" % (
            e(m.title.lower()), button("film-%d" % m.id, left(counts)), e(m.title), show_marks("movie", m.row, "film-%d" % m.id))
    def rest(name, title, some, show):
        """Was noch fehlt, darunter eingeklappt das Fertige."""
        ready = [one for one in some if not left(one[1])]
        return "".join(show(*one) for one in some if left(one[1])) + (
            "<details class=fertige id=%s><summary><span>%s</span><i>%d</i></summary><div class=inhalt>%s</div></details>" % (
                name, title, len(ready), "".join(show(*one) for one in ready)) if ready else "")
    return ("<input type=search aria-label='Serie oder Film suchen' placeholder='Serie oder Film suchen' oninput='suchen(this)'>"
            + "<div class=legende><span><span class=m>EN</span>als Datei, anklicken gleicht mit dem Ton ab</span>"
            + ("<span><span class='m e'>EN</span>im Video</span>" if forced_tracks() is not None else "")
            + "<span><span class='m n'>EN</span>fehlt, anklicken lädt</span><span><span class=hoch></span>eigenen hochladen</span></div>"
            + ("" if forced_tracks() is not None else "<p>Die im Video zählen noch nicht mit, dafür fehlt der Zugriff auf Bazarrs Datenbank.</p>")
            + "<h3>Serien · %d von %d fertig</h3>" % (done(series), sum(bool(counts[1]) for _, counts in series))
            + rest("serienfertig", "Fertige Serien", series, row)
            + "<h3>Filme · %d von %d fertig</h3>" % (done(movies), len(movies))
            + rest("filmefertig", "Fertige Filme", movies, film))

def show_series(series_id):
    seasons = {}
    for row in library(300).get(series_id, []):
        seasons.setdefault(row["season"], []).append(row)
    def state(season, rows):
        def one(code):
            # Wer die Sprache nicht braucht, zählt nur mit, wenn sie trotzdem da ist.
            found = [some.get(code) for some in (marks("episode", row) for row in rows if code in wanted_for("episode", row) or code in marks("episode", row))]
            has_it = sum(beside is not None for beside in found)
            if not found:
                return ""
            text, wish = "%s %d/%d" % (code.upper(), has_it, len(found)), "staffel-%d-%d" % (series_id, season)
            return chip(wish, code, text) if has_it < len(found) else sound_chip(wish, code, text, "e") if any(found) else "<span class='m e'>%s</span>" % text
        return "".join(one(code) for code in ALWAYS)
    lacks = lambda rows: any(code not in marks("episode", row) for row in rows for code in wanted_for("episode", row))
    return "".join(fold("Staffel %d" % season if season else "Extras", state(season, rows),
                        "".join(line("%d. %s" % (row["episode"], row["title"]), "", show_marks("episode", row, "folge-%d-%d" % (series_id, row["sonarrEpisodeId"])),
                                     button("folge-%d-%d" % (series_id, row["sonarrEpisodeId"]), lacks([row]))) for row in rows),
                        left=button("staffel-%d-%d" % (series_id, season), lacks(rows)))
                   for season, rows in sorted(seasons.items(), key=lambda one: one[0] or 10000))

def show_begun(state):
    where = lambda seen: "S%02dE%02d" % (seen["staffel"], seen["folge"])
    when = lambda seen: time.strftime("%d.%m.", time.localtime(seen["zuletzt"])) + " · " + seen.get("woher", "unterwegs")
    latest = lambda some: sorted(some, key=lambda item: -item[1]["zuletzt"])
    return ("".join(line(seen["titel"], "%s · %s" % (where(seen), when(seen)), language_choice(state, key)) for key, seen in latest(state["serien"].items()))
            + "".join(line(film["titel"], "Film · %s · %s" % ("fertig geschaut" if film["fertig"] else "angefangen", when(film)))
                      for _, film in latest(state["filme"].items())[:30])) or "<p>Noch nichts.</p>"

def told_once(places):
    """Wird ein Link Buchstabe für Buchstabe eingetippt, zählt nur der ganze."""
    return [one for one, after in zip(places, places[1:] + [None]) if not (after and after[1].startswith(one[1]) and after[0] - one[0] < 2)]

def show_ads(found):
    """Je Datei, was entfernt wurde und an welcher Stelle."""
    return "".join("<div class=z><div>%s<small>%s · %s</small>%s</div><div class=r><span class=m>%s</span></div></div>" % (
        e(one["titel"]), e(one["datei"]), e(one["wann"]),
        "".join("<small class=satz><b>%s</b> %s</small>" % (stamp(round(at * 1000))[:8], e(" / ".join(said.split("\n")))) for at, said, *_ in told_once(one["stellen"])), e(one["sprache"].upper()))
        for one in found) or "<p>Noch nichts.</p>"

def page():
    state, ads = read_state(), removed_ads()
    loaded = [entry for entry in state["liste"] if entry["ergebnis"] == "geladen"]
    asked = [entry for entry in state["liste"] if entry["grund"] == "Anfrage"]
    missed = [entry for entry in state["liste"] if entry["grund"] != "Anfrage" and entry["ergebnis"] != "geladen"]
    reason = lambda entry: {"Abend": "Vorrat", "Knopf": "per Knopf", "neu": "neu dazugekommen"}.get(entry["grund"], entry["grund"])
    result = lambda entry: RESULTS.get(entry["ergebnis"], entry["ergebnis"])
    return ("<!doctype html><html lang=de><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>"
            "<title>Plezy Untertitel</title><style>" + STYLE + "</style><h1>Plezy Untertitel</h1><main>"
            "<div id=links><section class=karte><div id=stand><p>Wird geladen …</p></div>"
            "<div class=leiste><form method=post action=/abend><button>Jetzt auf Vorrat laden</button></form></div></section>"
            + fold("Heruntergeladen", len(loaded), by_day(loaded, reason), "geladen")
            + fold("Angefangen und geschaut", len(state["serien"]) + min(len(state["filme"]), 30), show_begun(state), "angefangen")
            + fold("Angefragt", len(asked), by_day(asked, result), "angefragt")
            + fold("Gesucht, nichts gefunden", len(missed), by_day(missed, reason), "leer")
            + fold("Links und Werbung entfernt", len({(one["titel"], one["datei"]) for one in ads}), show_ads(ads), "werbung")
            + "</div><div id=mitte><section class=karte><div class=kopf><h2>Als Nächstes dran</h2></div><div id=plan><p>Wird geladen …</p></div></section></div>"
            "<div id=rechts><section class=karte><div class=kopf><h2>Alles auf dem Server</h2></div><div id=bestand><p>Wird geladen …</p></div></section></div>"
            "</main><script>" + SCRIPT + "</script></html>")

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
        size, (path, _, query) = int(self.headers.get("Content-Length") or 0), self.path.partition("?")
        if size > (MAX_UPLOAD if path in ("/plex", "/hochladen") else 20000):
            return self.reply(413, "zu gross")
        body = self.rfile.read(size)
        if path == "/hochladen":
            try:
                asked = receive({key: values[0] for key, values in parse_qs(query).items()}, body)
            except ValueError as e:
                return self.reply(400, str(e))
            except Problem as e:
                return self.reply(502, str(e))
            return self.reply(409, json.dumps(asked), "application/json") if asked else self.reply(204)
        if self.path == "/abend":
            threading.Thread(target=run_evening, daemon=True).start()
            return self.reply(303, extra=[("Location", "/")])
        if self.path == "/hole":
            wish = parse_qs(body.decode("utf-8", "replace")).get("was", [""])[0]
            if not WISH.fullmatch(wish):
                return self.reply(400, "unbekannt")
            if wish not in wishes:
                wishes.append(wish)
            return self.reply(204)
        if self.path == "/ton":
            what = parse_qs(body.decode("utf-8", "replace")).get("was", [""])[0]
            if what not in ("an", "aus"):
                return self.reply(400, "unbekannt")
            by_hand(what)
            return self.reply(204)
        if self.path == "/anbieter":
            try:
                ask_again()
            except Problem as e:
                return self.reply(502, str(e))
            return self.reply(204)
        if self.path == "/stopp":
            wish_now["stopp"] = bool(wishes)
            if evening_lock.locked():
                evening_ends.append(True)
            return self.reply(204)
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
            self.reply({"limit": 429, "pause": 502, "bazarr": 502}.get(str(e), 404), str(e))

    def log_message(self, *args):
        pass

if __name__ == "__main__":
    threading.Thread(target=clock, daemon=True).start()
    threading.Thread(target=wish_clerk, daemon=True).start()
    threading.Thread(target=ask_for_less, daemon=True).start()
    threading.Thread(target=doorman, daemon=True).start()
    threading.Thread(target=sound_clerk, daemon=True).start()
    threading.Thread(target=fit_once, daemon=True).start()
    threading.Thread(target=renew, args=(source(),), daemon=True).start()
    print("Untertitel auf Port", PORT, "Bazarr:", BAZARR, "Vorrat um", AT, flush=True)
    ThreadingHTTPServer(("", PORT), Handler).serve_forever()
