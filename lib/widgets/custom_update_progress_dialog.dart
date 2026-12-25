import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'dialog_action_button.dart';

/// Custom fork: state of a running update download.
class CustomUpdateProgress {
  const CustomUpdateProgress({this.receivedBytes = 0, this.totalBytes, this.verifying = false});

  final int receivedBytes;

  /// Null when neither the server nor version.json names a size.
  final int? totalBytes;

  /// Download finished, checksum is being compared.
  final bool verifying;

  /// 0.0–1.0, or null for an indeterminate bar.
  double? get fraction {
    final total = totalBytes;
    if (verifying || total == null || total <= 0) return null;
    return (receivedBytes / total).clamp(0.0, 1.0).toDouble();
  }

  String get label {
    if (verifying) return 'Wird geprüft…';
    final received = _megabytes(receivedBytes);
    final value = fraction;
    if (value == null) return '$received MB geladen';
    return '${(value * 100).floor()} %  ·  $received von ${_megabytes(totalBytes!)} MB';
  }

  static int _megabytes(int bytes) => (bytes / 1000000).round();
}

/// Custom fork: "Update wird geladen" with a progress bar and a cancel button.
///
/// The dialog never pops itself; [onCancel] stops the download and closes it.
class CustomUpdateProgressDialog extends StatelessWidget {
  const CustomUpdateProgressDialog({super.key, required this.progress, required this.onCancel});

  final ValueListenable<CustomUpdateProgress> progress;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) onCancel();
      },
      child: AlertDialog(
        title: const Text('Update wird geladen'),
        content: SizedBox(
          width: 360,
          child: ValueListenableBuilder<CustomUpdateProgress>(
            valueListenable: progress,
            builder: (context, value, _) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LinearProgressIndicator(value: value.fraction),
                const SizedBox(height: 12),
                Text(value.label, style: Theme.of(context).textTheme.bodyMedium),
              ],
            ),
          ),
        ),
        actions: [
          DialogActionButton(
            autofocus: true,
            onPressed: onCancel,
            onBack: onCancel,
            label: 'Abbrechen',
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
              shape: const StadiumBorder(),
            ),
          ),
        ],
      ),
    );
  }
}
