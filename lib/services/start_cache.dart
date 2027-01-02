import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// Custom fork: the parts of one video file that were read ahead.
///
/// Holds pieces of the file at their offsets, as they came in. What the player
/// asks for beyond them it gets from [source], the server itself.
class StartCacheEntry {
  StartCacheEntry(this.source);

  /// Address of the file on the media server.
  final Uri source;

  /// The address the player would have opened, where it goes for the rest.
  Uri? _target;

  /// Size of the whole file; null until the server named it.
  int? size;
  String? contentType;

  final List<_Piece> _pieces = [];

  /// Set once the entry was dropped to make room.
  bool get isDropped => _dropped;
  bool _dropped = false;

  /// What the player was handed from here, and whether it has moved on to the
  /// server. For the start times.
  int servedBytes = 0;
  int servedRequests = 0;

  /// All requests so far, whatever they got.
  int requests = 0;
  int? leftAt;

  /// When the player was last given the address.
  DateTime? _addressedAt;

  /// The stretch being read right now, whose bytes come in from its start on.
  ({int start, int end})? _reading;

  /// Ends the reading; set while it goes on for a player that has started. Only
  /// then is the player made to wait for bytes that are not here yet.
  void Function()? _endReading;
  bool get isReadForPlayer => _endReading != null;
  Completer<void> _news = Completer<void>();

  /// Something arrived, or what is being read has changed.
  void _tell() {
    final news = _news;
    _news = Completer<void>();
    news.complete();
  }

  void readingStretch(int start, int end) {
    _reading = (start: start, end: end);
    _tell();
  }

  /// The player has started: the reading goes on for it until it is through,
  /// fails, or the player turns to the server. [end] stops it.
  void readForPlayer(void Function() end) {
    _endReading = end;
    _tell();
  }

  void readingEnded() {
    _reading = null;
    _endReading = null;
    _tell();
  }

  /// The player gets the rest elsewhere.
  void _endForPlayer() {
    final end = _endReading;
    _endReading = null;
    end?.call();
  }

  /// A gap this short is closed sooner than the player gets an answer from the
  /// server.
  static const _shortGap = 1024 * 1024;

  /// Time for the reading to get to the next stretch: it finds the places the
  /// player asks for in the same order.
  static const _untilNextStretch = Duration(milliseconds: 120);

  /// Time without a single byte after which the player tries for itself.
  static const _patience = Duration(seconds: 4);

  /// Waits for the byte at [offset] as long as the reading is about to get it.
  Future<void> _untilHere(int offset) async {
    final waited = Stopwatch()..start();
    while (isReadForPlayer && (size == null || availableFrom(offset) == 0)) {
      if (size case final size? when offset >= size) return;
      final stretch = _reading;
      final comes =
          stretch != null &&
          offset >= stretch.start &&
          offset < stretch.end &&
          offset - stretch.start - availableFrom(stretch.start) <= _shortGap;
      // Reading on behind what was read is not a place the reading gets to.
      if (!comes && offset > 0 && _pieceWith(offset - 1) != null) return;
      final left = (comes || size == null ? _patience : _untilNextStretch) - waited.elapsed;
      if (left <= Duration.zero) return;
      await _newsWithin(left);
    }
  }

  /// False when nothing was heard for that long.
  Future<bool> _newsWithin(Duration time) => _news.future.then((_) => true).timeout(time, onTimeout: () => false);

  /// Where an answer from [offset] on ends: with what is here, or with the
  /// stretch that is still coming in behind it.
  int _reachFrom(int offset) {
    final end = offset + availableFrom(offset);
    final stretch = _reading;
    return isReadForPlayer && stretch != null && end >= stretch.start && end < stretch.end ? stretch.end : end;
  }

  /// The bytes from [start] to [end], the last of them as they arrive. Throws
  /// when they stop coming, and the player asks anew.
  Stream<Uint8List> _readAsItComes(int start, int end) async* {
    var at = start;
    while (at < end) {
      final here = math.min(availableFrom(at), end - at);
      if (here > 0) {
        yield* Stream.fromIterable(read(at, here).toList());
        at += here;
      } else if (!isReadForPlayer || !await _newsWithin(_patience)) {
        _endForPlayer();
        throw StateError('reading ahead ended early');
      }
    }
  }

  int get length => _pieces.fold(0, (sum, piece) => sum + piece.length);

  /// Starts a piece at [offset] and returns what appends to it. One read for a
  /// [resume] position can be forgotten again, see [forgetResumeOutside].
  void Function(Uint8List) pieceAt(int offset, {bool resume = false}) {
    final piece = _Piece(offset, resume: resume);
    _pieces.add(piece);
    return (chunk) {
      piece.add(chunk);
      _tell();
    };
  }

  /// Drops what was read for another resume position.
  void forgetResumeOutside(int start, int end) =>
      _pieces.removeWhere((piece) => piece.resume && (piece.end <= start || piece.start >= end));

  /// How many bytes follow [offset] without a gap.
  int availableFrom(int offset) {
    var at = offset;
    while (true) {
      final piece = _pieceWith(at);
      if (piece == null) return at - offset;
      at = piece.end;
    }
  }

  /// The [count] bytes at [offset], which [availableFrom] has to cover.
  Iterable<Uint8List> read(int offset, int count) sync* {
    var at = offset;
    final end = offset + count;
    while (at < end) {
      final piece = _pieceWith(at);
      if (piece == null) return;
      for (final chunk in piece.from(at)) {
        final part = chunk.length <= end - at ? chunk : Uint8List.sublistView(chunk, 0, end - at);
        yield part;
        at += part.length;
        if (at >= end) return;
      }
    }
  }

  /// The piece with the byte at [offset] that reaches furthest.
  _Piece? _pieceWith(int offset) {
    _Piece? best;
    for (final piece in _pieces) {
      if (offset >= piece.start && offset < piece.end && (best == null || piece.end > best.end)) best = piece;
    }
    return best;
  }
}

class _Piece {
  _Piece(this.start, {this.resume = false});

  final int start;
  final bool resume;
  final List<Uint8List> _chunks = [];
  int length = 0;
  int get end => start + length;

  void add(Uint8List chunk) {
    if (chunk.isEmpty) return;
    _chunks.add(chunk);
    length += chunk.length;
  }

  Iterable<Uint8List> from(int offset) sync* {
    var skip = offset - start;
    // A copy: more may arrive while this is being sent.
    for (final chunk in List.of(_chunks)) {
      if (skip >= chunk.length) {
        skip -= chunk.length;
        continue;
      }
      yield skip == 0 ? chunk : Uint8List.sublistView(chunk, skip);
      skip = 0;
    }
  }
}

/// Custom fork: hands the player what was read ahead, over a server of its own
/// that only this device can reach.
///
/// The player opens `http://127.0.0.1:<port>/<secret>/…` instead of the file's
/// own address. A request for a part that is here is answered from memory; any
/// other one is redirected to the media server, and from then on the player
/// talks to that directly. Only the start goes through the app, never the
/// whole film.
class StartCache {
  StartCache({required this.maxBytes, this.onNote});

  /// Beyond this much [trim] drops entries, the oldest first.
  final int maxBytes;

  /// Told what each request got.
  void Function(String text)? onNote;

  /// Secret path → entry. Newest last.
  final Map<String, StartCacheEntry> _entries = {};

  /// Entries without their data. A player that still has the address is sent
  /// on to the server.
  final Map<String, StartCacheEntry> _dropped = {};
  static const _maxDropped = 100;
  static const _sameStart = Duration(seconds: 2);
  Iterable<StartCacheEntry> get entries => _entries.values;

  final math.Random _random = math.Random.secure();
  HttpServer? _server;
  Future<HttpServer>? _starting;

  /// The entry for the file at [source], also when the address carries
  /// different parameters now.
  StartCacheEntry? find(Uri source) {
    for (final entry in _entries.values) {
      if (_sameFile(entry.source, source)) return entry;
    }
    return null;
  }

  /// Tells files apart whatever parameters their address carries. Plex puts
  /// the number of the file and its time of change into the path, and may be
  /// reached by more than one name: http here, https there.
  static String keyOf(Uri source) =>
      source.path.startsWith('/library/parts/') ? source.path : '${source.host}:${source.port}${source.path}';

  static bool _sameFile(Uri a, Uri b) => keyOf(a) == keyOf(b);

  /// The file with [keyOf] is still wanted: last in line to be dropped.
  void keep(String key) {
    for (final MapEntry(key: secret, value: entry) in _entries.entries) {
      if (keyOf(entry.source) != key) continue;
      _entries
        ..remove(secret)
        ..[secret] = entry;
      return;
    }
  }

  /// The entry for [source] to read into. An existing one keeps its pieces.
  StartCacheEntry open(Uri source) {
    String? secret;
    StartCacheEntry? found;
    for (final MapEntry(:key, :value) in _entries.entries) {
      if (_sameFile(value.source, source)) {
        secret = key;
        found = value;
        break;
      }
    }
    if (found != null && found.source == source) {
      // Used again: last in line to be dropped.
      _entries
        ..remove(secret)
        ..[secret!] = found;
      return found;
    }
    final entry = StartCacheEntry(source);
    if (found != null) {
      entry
        ..size = found.size
        ..contentType = found.contentType
        .._pieces.addAll(found._pieces);
      _drop(secret!);
    }
    _entries[_newSecret()] = entry;
    return entry;
  }

  /// Makes room again; the entry used last always stays.
  void trim() {
    var total = _entries.values.fold(0, (sum, entry) => sum + entry.length);
    while (total > maxBytes && _entries.length > 1) {
      total -= _entries.values.first.length;
      _drop(_entries.keys.first);
    }
  }

  /// Drops what is held for [source], e.g. because playing it failed.
  void forget(Uri source) {
    for (final MapEntry(:key, :value) in _entries.entries.toList()) {
      if (_sameFile(value.source, source)) _drop(key);
    }
  }

  void _drop(String secret) {
    final entry = _entries.remove(secret);
    if (entry == null) return;
    entry
      .._dropped = true
      .._pieces.clear();
    _dropped[secret] = entry;
    if (_dropped.length > _maxDropped) _dropped.remove(_dropped.keys.first);
  }

  String _newSecret() => [for (var i = 0; i < 16; i++) _random.nextInt(256).toRadixString(16).padLeft(2, '0')].join();

  /// The address that plays [source] from here, or null when nothing useful
  /// was read ahead or the server cannot be started.
  Future<Uri?> addressFor(Uri source) async {
    final wanted = keyOf(source);
    // Another file being read must not push this one out now.
    keep(wanted);
    for (final MapEntry(:key, value: entry) in _entries.entries) {
      if (keyOf(entry.source) != wanted) continue;
      if (!entry.isReadForPlayer && (entry.size == null || entry.availableFrom(0) == 0)) {
        onNote?.call('Speicher: von dieser Datei kam noch nichts');
        return null;
      }
      try {
        final server = await _running();
        entry._target = source;
        // Asked for twice when the player opens the next episode ahead: that is
        // one start.
        final last = entry._addressedAt;
        entry._addressedAt = DateTime.now();
        if (last == null || entry._addressedAt!.difference(last) > _sameStart) {
          entry
            ..servedBytes = 0
            ..servedRequests = 0
            ..leftAt = null;
        }
        final name = source.pathSegments.lastOrNull ?? 'video';
        return Uri(scheme: 'http', host: server.address.address, port: server.port, pathSegments: [key, name]);
      } on Object {
        return null;
      }
    }
    final wasHere = _dropped.values.any((entry) => keyOf(entry.source) == wanted);
    onNote?.call(wasHere ? 'Speicher: Datei wurde verdrängt' : 'Speicher: Datei nie gelesen');
    return null;
  }

  Future<HttpServer> _running() async {
    if (_server case final server?) return server;
    return _starting ??= () async {
      try {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server
          ..autoCompress = false
          ..idleTimeout = const Duration(minutes: 2)
          ..listen((request) => unawaited(_answer(request)), onError: (Object _) {}, onDone: () => _server = null);
        return _server = server;
      } finally {
        _starting = null;
      }
    }();
  }

  Future<void> close() async {
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  static final RegExp _range = RegExp(r'^bytes=(\d+)-(\d*)$');

  Future<void> _answer(HttpRequest request) async {
    final response = request.response;
    try {
      final secret = request.uri.pathSegments.firstOrNull;
      final entry = _entries[secret] ?? _dropped[secret];
      final header = request.headers.value(HttpHeaders.rangeHeader);
      final match = header == null ? null : _range.firstMatch(header.trim());
      final start = match == null ? 0 : int.parse(match.group(1)!);
      entry?.requests += 1;
      if (entry != null && (header == null || match != null)) await entry._untilHere(start);
      final size = entry?.size;
      if (entry != null && size == null && entry._target != null) return await _sendOn(response, entry, start);
      if (entry == null || size == null || (request.method != 'GET' && request.method != 'HEAD')) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      final wanted = match == null || match.group(2)!.isEmpty ? null : int.parse(match.group(2)!) + 1;

      var count = header != null && match == null ? 0 : entry._reachFrom(start) - start;
      if (wanted != null) count = math.min(count, wanted - start);
      count = math.min(count, size - start);
      if (count <= 0) return await _sendOn(response, entry, start);
      final coming = count - entry.availableFrom(start);
      entry
        ..servedBytes += count
        ..servedRequests += 1;
      onNote?.call(
        'Speicher: ab ${_mb(start)} ${_mb(count)} geliefert${coming > 0 ? ', ${_mb(coming)} davon kommen noch' : ''}',
      );
      // Views of the pieces; dropping the entry does not cut the answer short.
      final parts = request.method != 'GET'
          ? null
          : coming > 0
          ? entry._readAsItComes(start, start + count)
          : Stream.fromIterable(entry.read(start, count).toList());
      response
        ..statusCode = HttpStatus.partialContent
        ..headers.set(HttpHeaders.contentTypeHeader, entry.contentType ?? 'application/octet-stream')
        ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-${start + count - 1}/$size')
        ..contentLength = count
        // The player waits for every byte.
        ..bufferOutput = coming <= 0;
      if (parts != null) await response.addStream(parts);
      await response.close();
    } on Object {
      // The player hung up, mostly because it seeks elsewhere.
      try {
        await response.close();
      } on Object {
        // Nothing left to close.
      }
    }
  }

  /// From here on the player talks to the media server.
  Future<void> _sendOn(HttpResponse response, StartCacheEntry entry, int start) async {
    entry
      ..leftAt ??= start
      .._endForPlayer();
    onNote?.call('Speicher: ${_mb(start)} fehlt, weiter bei Plex');
    response
      ..statusCode = HttpStatus.temporaryRedirect
      ..headers.set(HttpHeaders.locationHeader, (entry._target ?? entry.source).toString())
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..contentLength = 0;
    await response.close();
  }

  static String _mb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}
