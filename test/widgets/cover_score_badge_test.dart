import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/media/media_rating.dart';
import 'package:plezy/services/multi_server_manager.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/widgets/cover_score_badge.dart';
import 'package:provider/provider.dart';

import '../test_helpers/media_items.dart';
import '../test_helpers/multi_server_fixtures.dart';

/// Custom fork: which covers carry a score.
void main() {
  for (final (kind, shown) in [
    (MediaKind.movie, true),
    (MediaKind.show, true),
    (MediaKind.season, true),
    (MediaKind.episode, true),
    (MediaKind.track, false),
  ]) {
    testWidgets('${kind.name}: ${shown ? 'a score' : 'none'}', (tester) async {
      final item = testMediaItem(
        id: '1',
        serverId: 's',
        kind: kind,
      ).copyWith(ratings: const [MediaRatingSource(source: 'imdb', value: 7.6)]);
      await tester.pumpWidget(
        ChangeNotifierProvider<MultiServerProvider>.value(
          value: testMultiServerProvider(MultiServerManager()),
          child: MaterialApp(
            home: Stack(children: [CoverScoreBadge(item: item, isOffline: true)]),
          ),
        ),
      );
      expect(find.text('7.6'), shown ? findsOneWidget : findsNothing);
    });
  }
}
