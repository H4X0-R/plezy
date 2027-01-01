import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/services/subtitle_shown_report.dart';

/// Custom fork: tells whether a picked subtitle has anything to show.
void main() {
  const track = SubtitleTrack(id: '3', language: 'eng', codec: 'hdmv_pgs_subtitle', title: 'Secret');

  List<String> run(Map<String, String?> Function(int asked) answers) {
    final sent = <String>[];
    fakeAsync((async) {
      SubtitleShownReport.watch(_Player(answers), track, send: sent.add);
      async.elapse(const Duration(minutes: 3));
    });
    return sent;
  }

  test('lists each one that came, without the title', () {
    final sent = run((look) => {'sid': '3', 'sub-start': look < 5 ? null : (look < 9 ? '12.5' : '20')});
    expect(sent, hasLength(1));
    expect(sent.single, contains('3 eng hdmv_pgs_subtitle'));
    expect(sent.single, contains('2 kamen: 10 s: ab 12.5, 18 s: ab 20'));
    expect(sent.single, isNot(contains('Secret')));
  });

  test('says so when nothing came', () {
    expect(run((_) => {'sid': '3'}).single, contains('Kein Untertitel kam'));
  });

  test('ends when another one plays', () {
    final sent = run((look) => {'sid': look < 3 ? '3' : 'no'});
    expect(sent.single, contains('Beobachtet: 6 s, dann spielte no'));
  });
}

class _Player implements Player {
  _Player(this.answers);

  final Map<String, String?> Function(int look) answers;
  int _look = 0;

  @override
  PlayerState get state => const PlayerState(tracks: Tracks(subtitle: [SubtitleShownReportTest.track]));

  @override
  Future<String?> getProperty(String name) async {
    if (name == 'sid') _look++;
    return answers(_look)[name];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

abstract final class SubtitleShownReportTest {
  static const track = SubtitleTrack(id: '3', language: 'eng', codec: 'hdmv_pgs_subtitle', title: 'Secret');
}
