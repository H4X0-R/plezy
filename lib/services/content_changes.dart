import 'dart:async';

import 'package:flutter/foundation.dart';

import '../utils/deletion_notifier.dart';
import '../utils/library_refresh_notifier.dart';
import 'sub_collections.dart';

/// Custom fork: tells every open page that something was changed from inside
/// the app (edit, delete, collection membership), so it reloads by itself.
class ContentChanges extends ChangeNotifier {
  ContentChanges._() {
    LibraryRefreshNotifier().stream.listen((_) => changed());
    DeletionNotifier().stream.listen((event) {
      if (event.isDownloadOnly) return;
      _deletedKeys.add(event.globalKey);
      changed();
    });
  }

  static final ContentChanges instance = ContentChanges._();

  /// One action often reports several changes; reload once for all of them.
  static const _debounce = Duration(milliseconds: 300);

  Timer? _timer;
  final Set<String> _deletedKeys = {};

  /// Titles deleted from the server since the app started.
  bool isDeleted(String globalKey) => _deletedKeys.contains(globalKey);

  void changed() {
    _timer?.cancel();
    _timer = Timer(_debounce, () {
      SubCollectionIndex.invalidate();
      notifyListeners();
    });
  }
}
