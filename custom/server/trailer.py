# Reicht Trailer an den Fernseher weiter, der nicht ins Internet kommt.
# Läuft in startzeiten.py mit: http://10.1.1.3:8098/trailer/<Adresse in Base64>
# (im Pfad, weil die App Dateien am Pfad unterscheidet)
#
# Die App fragt Plex, wo der Trailer liegt, und gibt nur diese Adresse her, nie
# die von Plex und nie dessen Token. Angenommen werden nur Adressen des Anbieters,
# von dem Plex die Trailer hat. Weiterleitungen folgt das Programm selbst, aber
# nie ins Heimnetz.
import base64, http.client, ipaddress, re, socket, ssl, threading, time
from urllib.parse import urljoin, urlparse

PROVIDER = "internetvideoarchive.net"
TIMEOUT, BLOCK, HOPS, LASTS = 15, 65536, 5, 600
RANGE = re.compile(r"^bytes=\d*-\d*$")
PASSED = ("Content-Type", "Content-Length", "Content-Range", "Last-Modified", "ETag")
_found, _lock = {}, threading.Lock()

class Refused(Exception):
    pass

def from_provider(address):
    url = urlparse(address)
    host = url.hostname or ""
    return url.scheme == "https" and url.port in (None, 443) and (host == PROVIDER or host.endswith("." + PROVIDER))

def outside(host):
    """Eine Adresse im Internet für host; eine aus dem Heimnetz gilt nicht."""
    for *_, place in socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM):
        if ipaddress.ip_address(place[0].split("%")[0]).is_global:
            return place[0]
    raise Refused("keine Adresse im Internet")

class Connection(http.client.HTTPSConnection):
    """Verbindet genau mit der Adresse, die geprüft wurde."""
    def connect(self):
        sock = socket.create_connection((outside(self.host), self.port), self.timeout)
        self.sock = ssl.create_default_context().wrap_socket(sock, server_hostname=self.host)

def ask(address, part):
    url = urlparse(address)
    if url.scheme != "https" or url.port not in (None, 443) or not url.hostname:
        raise Refused("nur https")
    connection = Connection(url.hostname, timeout=TIMEOUT)
    try:
        headers = {"User-Agent": "Mozilla/5.0", "Accept": "*/*"}
        if part:
            headers["Range"] = part
        connection.request("GET", (url.path or "/") + ("?" + url.query if url.query else ""), headers=headers)
        return connection, connection.getresponse()
    except BaseException:
        connection.close()
        raise

def follow(address, part):
    """Die Antwort hinter allen Weiterleitungen. Wohin sie führten, gilt noch
    eine Weile: Jeder Sprung kostet sonst bei jedem Stück bis zu 0,6 s."""
    with _lock:
        known = _found.get(address)
    if known and time.monotonic() - known[1] < LASTS:
        connection, answer = ask(known[0], part)
        if answer.status in (200, 206, 416):
            return connection, answer
        connection.close()
    at = address
    for _ in range(HOPS):
        connection, answer = ask(at, part)
        if answer.status not in (301, 302, 303, 307, 308):
            if answer.status in (200, 206):
                with _lock:
                    _found[address] = (at, time.monotonic())
                    while len(_found) > 50:
                        _found.pop(next(iter(_found)))
            return connection, answer
        at = urljoin(at, answer.headers.get("Location") or "")
        connection.close()
    raise Refused("zu viele Weiterleitungen")

def named(path):
    """Die Adresse aus /trailer/<Base64>, leer wenn es keine ist."""
    text = path.rsplit("/", 1)[-1]
    try:
        return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4)).decode("ascii")
    except ValueError:
        return ""

def serve(handler):
    """Beantwortet GET und HEAD für /trailer/..."""
    address = named(urlparse(handler.path).path)
    part = handler.headers.get("Range") or ""
    if not from_provider(address) or (part and not RANGE.match(part)):
        return handler.reply(403, b"nicht erlaubt")
    try:
        connection, answer = follow(address, part)
    except Exception as e:
        print("Trailer nicht geholt:", type(e).__name__, flush=True)
        return handler.reply(502, b"nicht erreichbar")
    try:
        handler.send_response(answer.status)
        for name in PASSED:
            if answer.headers.get(name):
                handler.send_header(name, answer.headers[name])
        handler.send_header("Accept-Ranges", "bytes")
        handler.send_header("Cache-Control", "no-store")
        handler.end_headers()
        while handler.command != "HEAD":
            piece = answer.read(BLOCK)
            if not piece:
                break
            handler.wfile.write(piece)
    except OSError:
        pass  # Der Player hat aufgelegt, meist weil er woanders weiterliest.
    finally:
        connection.close()
        handler.close_connection = True
