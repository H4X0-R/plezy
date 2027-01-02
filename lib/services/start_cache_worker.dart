import 'dart:async';
import 'dart:isolate';

import 'package:http/http.dart' as http;

import 'media_file_warmer.dart';
import 'start_cache.dart';

/// What to read ahead of one file.
typedef WarmRequest = ({
  int id,
  Uri source,
  Map<String, String> headers,
  Duration position,
  Duration? length,
  bool small,
});

/// How far reading a file ahead has come.
typedef WarmProgress = ({
  int bytes,
  List<Duration> answers,
  Duration longestWait,
  double? megabitsPerSecond,
  bool hasResume,
  int breaks,
});

/// How reading a file ahead ended. [held] names every file the cache holds
/// now, by [StartCacheWorker.keyOf], with its size in memory: reading this one
/// may have pushed out others.
typedef WarmOutcome = ({WarmProgress progress, bool cancelled, String? error, Map<String, int> held});

/// What the player got from the cache during a start.
typedef StartCacheUse = ({int length, int requests, int? leftAt});

/// Custom fork: owns the [StartCache] and fills it.
///
/// Decrypting megabytes from the server and pushing them to the player takes
/// long enough to hold up the app, just when it builds the player page and
/// has to answer the player. So all of it runs in an isolate of its own,
/// except where only the main one has the right HTTP client.
abstract interface class StartCacheWorker {
  /// The cache in this isolate. [createClient] makes the client for one file.
  factory StartCacheWorker.local({
    required int maxBytes,
    required http.Client Function() createClient,
    void Function(String text)? onNote,
  }) = _LocalWorker;

  /// The cache in an isolate of its own, started with the first request.
  /// [createClient] runs there, so it has to be a top-level function or
  /// capture nothing but plain values.
  factory StartCacheWorker.isolated({
    required int maxBytes,
    required http.Client Function() createClient,
    void Function(String text)? onNote,
  }) = _IsolatedWorker;

  /// Reads ahead what [request] names. Never throws.
  Future<WarmOutcome> warm(WarmRequest request, {void Function(WarmProgress progress)? onProgress});

  /// Ends the reading with that [WarmRequest.id]. What arrived stays usable.
  void cancel(int id);

  /// The file that reading is about has started: it goes on for the player,
  /// which gets the bytes as they come in, instead of asking the server anew.
  /// Ends by itself when the player does not come for them.
  void handOver(int id);

  /// The address that plays [source] from memory first, or null.
  Future<Uri?> addressFor(Uri source);

  /// What the player took of [source] since [addressFor].
  Future<StartCacheUse?> useOf(Uri source);

  /// Drops what is held of [source].
  void forget(Uri source);

  /// The file with that [keyOf] is still wanted, others go first.
  void keep(String key);

  Future<void> close();

  /// See [StartCache.keyOf].
  static String keyOf(Uri source) => StartCache.keyOf(source);
}

class _LocalWorker implements StartCacheWorker {
  _LocalWorker({required int maxBytes, required this.createClient, void Function(String text)? onNote})
    : _cache = StartCache(maxBytes: maxBytes, onNote: onNote);

  final http.Client Function() createClient;
  final StartCache _cache;
  final Map<int, MediaFileWarmer> _running = {};

  static WarmProgress _progressOf(MediaFileWarmer warmer) => (
    bytes: warmer.bytesRead,
    answers: List.of(warmer.answers),
    longestWait: warmer.longestWait,
    megabitsPerSecond: warmer.megabitsPerSecond,
    hasResume: warmer.resumeRange != null,
    breaks: warmer.breaks,
  );

  @override
  Future<WarmOutcome> warm(WarmRequest request, {void Function(WarmProgress progress)? onProgress}) async {
    final client = createClient();
    final warmer = MediaFileWarmer(
      client: client,
      entry: _cache.open(request.source),
      headers: request.headers,
      small: request.small,
    );
    _running[request.id] = warmer;
    final reporting = onProgress == null
        ? null
        : Timer.periodic(const Duration(milliseconds: 200), (_) => onProgress(_progressOf(warmer)));
    String? error;
    try {
      await warmer.run(position: request.position, length: request.length);
    } catch (e) {
      error = '$e';
    } finally {
      reporting?.cancel();
      _running.remove(request.id);
      warmer.entry.readingEnded();
      client.close();
      _cache.trim();
    }
    return (
      progress: _progressOf(warmer),
      cancelled: warmer.isCancelled,
      error: error,
      held: {for (final entry in _cache.entries) StartCacheWorker.keyOf(entry.source): entry.length},
    );
  }

  @override
  void cancel(int id) => _running[id]?.cancel();

  /// Until the player has to have asked for something.
  static const _untilAsked = Duration(seconds: 3);

  @override
  void handOver(int id) {
    final warmer = _running[id];
    if (warmer == null || warmer.isCancelled) return;
    final entry = warmer.entry;
    final asked = entry.requests;
    entry.readForPlayer(warmer.cancel);
    Timer(_untilAsked, () {
      if (entry.requests == asked) warmer.cancel();
    });
  }

  @override
  Future<Uri?> addressFor(Uri source) => _cache.addressFor(source);

  @override
  Future<StartCacheUse?> useOf(Uri source) async {
    final entry = _cache.find(source);
    return entry == null ? null : (length: entry.length, requests: entry.servedRequests, leftAt: entry.leftAt);
  }

  @override
  void forget(Uri source) => _cache.forget(source);

  @override
  void keep(String key) => _cache.keep(key);

  @override
  Future<void> close() async {
    for (final warmer in _running.values.toList()) {
      warmer.cancel();
    }
    await _cache.close();
  }
}

/// A call to the other isolate, answered with a [_Reply] when [id] is set.
class _Call {
  const _Call(this.id, this.what, this.argument);

  final int? id;
  final _What what;
  final Object? argument;
}

enum _What { warm, cancel, handOver, addressFor, useOf, forget, keep, close }

class _Reply {
  const _Reply(this.id, this.value);

  final int id;
  final Object? value;
}

class _Progress {
  const _Progress(this.id, this.value);

  final int id;
  final WarmProgress value;
}

class _IsolatedWorker implements StartCacheWorker {
  _IsolatedWorker({required this.maxBytes, required this.createClient, this.onNote});

  final int maxBytes;
  final http.Client Function() createClient;
  final void Function(String text)? onNote;

  Future<SendPort?>? _port;
  Isolate? _isolate;
  ReceivePort? _answers;
  int _nextCall = 0;
  final Map<int, Completer<Object?>> _waiting = {};
  final Map<int, void Function(WarmProgress)> _progress = {};

  Future<SendPort?> _start() async {
    final answers = _answers = ReceivePort('start cache');
    final ready = Completer<SendPort?>();
    answers.listen((message) {
      switch (message) {
        case final SendPort port:
          if (!ready.isCompleted) ready.complete(port);
        case _Reply(:final id, :final value):
          _waiting.remove(id)?.complete(value);
        case _Progress(:final id, :final value):
          _progress[id]?.call(value);
        case final String note:
          onNote?.call(note);
        default:
          // The isolate ended: nothing will answer any more.
          if (!ready.isCompleted) ready.complete(null);
          _reset();
      }
    });
    try {
      _isolate = await Isolate.spawn(
        _serve,
        (answers.sendPort, maxBytes, createClient),
        onExit: answers.sendPort,
        // A stray socket error must not take the player's server away.
        errorsAreFatal: false,
        debugName: 'start cache',
      );
    } catch (_) {
      if (!ready.isCompleted) ready.complete(null);
      _reset();
    }
    return ready.future;
  }

  void _reset() {
    _answers?.close();
    _answers = null;
    _isolate = null;
    _port = null;
    final waiting = _waiting.values.toList();
    _waiting.clear();
    _progress.clear();
    for (final completer in waiting) {
      completer.complete(null);
    }
  }

  /// Null when the isolate cannot be reached.
  Future<Object?> _ask(_What what, Object? argument, {int? id}) async {
    final port = await (_port ??= _start());
    if (port == null) return null;
    final call = id ?? --_nextCall;
    final completer = _waiting[call] = Completer<Object?>();
    port.send(_Call(call, what, argument));
    return completer.future;
  }

  void _tell(_What what, Object? argument) {
    final port = _port;
    if (port != null) unawaited(port.then((port) => port?.send(_Call(null, what, argument))));
  }

  @override
  Future<WarmOutcome> warm(WarmRequest request, {void Function(WarmProgress progress)? onProgress}) async {
    if (onProgress != null) _progress[request.id] = onProgress;
    try {
      return await _ask(_What.warm, request, id: request.id) as WarmOutcome? ??
          (
            progress: (
              bytes: 0,
              answers: const <Duration>[],
              longestWait: Duration.zero,
              megabitsPerSecond: null,
              hasResume: false,
              breaks: 0,
            ),
            cancelled: false,
            error: 'start cache isolate not available',
            held: const <String, int>{},
          );
    } finally {
      _progress.remove(request.id);
    }
  }

  @override
  void cancel(int id) => _tell(_What.cancel, id);

  @override
  void handOver(int id) => _tell(_What.handOver, id);

  @override
  Future<Uri?> addressFor(Uri source) async => _port == null ? null : await _ask(_What.addressFor, source) as Uri?;

  @override
  Future<StartCacheUse?> useOf(Uri source) async =>
      _port == null ? null : await _ask(_What.useOf, source) as StartCacheUse?;

  @override
  void forget(Uri source) => _tell(_What.forget, source);

  @override
  void keep(String key) => _tell(_What.keep, key);

  @override
  Future<void> close() async {
    if (_port == null) return;
    await _ask(_What.close, null);
    _isolate?.kill();
    _reset();
  }

  static void _serve((SendPort, int, http.Client Function()) setup) {
    final (answers, maxBytes, createClient) = setup;
    final worker = _LocalWorker(maxBytes: maxBytes, createClient: createClient, onNote: answers.send);
    final calls = ReceivePort('start cache calls');
    calls.listen((message) async {
      final _Call(:id, :what, :argument) = message as _Call;
      Object? value;
      switch (what) {
        case _What.warm:
          value = await worker.warm(
            argument! as WarmRequest,
            onProgress: (progress) => answers.send(_Progress(id!, progress)),
          );
        case _What.addressFor:
          value = await worker.addressFor(argument! as Uri);
        case _What.useOf:
          value = await worker.useOf(argument! as Uri);
        case _What.cancel:
          worker.cancel(argument! as int);
        case _What.handOver:
          worker.handOver(argument! as int);
        case _What.forget:
          worker.forget(argument! as Uri);
        case _What.keep:
          worker.keep(argument! as String);
        case _What.close:
          await worker.close();
      }
      if (id != null) answers.send(_Reply(id, value));
    });
    answers.send(calls.sendPort);
  }
}
