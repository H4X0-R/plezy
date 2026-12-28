import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Has the TV build tell of the HDMI output, as `TvScreenWatch.kt` does.
void tellTvScreen(String what, {bool? plugged, bool? listed, DateTime? sleptAt}) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
    'plezy/tv_screen',
    const StandardMethodCodec().encodeMethodCall(
      MethodCall(what, {
        'plugged': plugged,
        'listed': listed,
        'sleptAt': sleptAt?.millisecondsSinceEpoch ?? 0,
        'sound': null,
      }),
    ),
    (_) {},
  );
}
