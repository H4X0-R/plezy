import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/media_rating.dart';
import 'package:plezy/utils/cover_score.dart';

MediaRatingSource _r(String source, double value) => MediaRatingSource(source: source, value: value);

void main() {
  test('all four ratings make one score', () {
    final score = coverScoreOf([
      _r('tmdb', 7.4),
      _r('imdb', 5.8),
      _r('rottenTomatoesCritic', 3.6),
      _r('rottenTomatoesAudience', 5.1),
    ]);
    expect(score, closeTo(5.95, 0.01));
  });

  test('a missing source hardly moves it', () {
    final ratings = [
      _r('imdb', 9.0),
      _r('tmdb', 8.5),
      _r('rottenTomatoesCritic', 9.4),
      _r('rottenTomatoesAudience', 9.8),
    ];
    final all = coverScoreOf(ratings)!;
    for (final missing in ratings) {
      expect(coverScoreOf([...ratings]..remove(missing)), closeTo(all, 0.35), reason: 'without ${missing.source}');
    }
  });

  test('without a rating there is none, and our own does not count', () {
    expect(coverScoreOf(const []), isNull);
    expect(coverScoreOf([_r('imdb', 0)]), isNull);
    expect(coverScoreOf([_r(ownScoreSource, 9)]), isNull);
    expect(coverScoreOf([_r(ownScoreSource, 9), _r('imdb', 6)]), closeTo(6, 0.001));
  });
}
