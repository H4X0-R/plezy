import '../media/media_rating.dart';

/// Custom fork: one score out of 10 made of all the ratings a title has.
///
/// The sources do not mean the same thing. IMDb is a mark by many viewers and
/// is taken as it is. TMDB gives much the same mark half a point higher. Both
/// Rotten Tomatoes numbers say how many people liked it, not how much, so they
/// run to the extremes and are drawn towards the middle first. After that a
/// missing source hardly moves the result.
///
/// Viewers count for more than critics: IMDb 40 %, Popcornmeter 25 %, TMDB
/// 20 %, critics 15 %. What is missing is shared out among the rest.
double? coverScoreOf(List<MediaRatingSource> ratings) {
  final seen = <String>{};
  var sum = 0.0;
  var weights = 0.0;
  for (final rating in ratings) {
    final value = rating.value;
    if (value.isNaN || value <= 0 || value > 10 || !seen.add(rating.source)) continue;
    final (weight, mark) = switch (rating.source) {
      'imdb' => (0.40, value),
      'rottenTomatoesAudience' => (0.25, 3 + value * 0.55),
      'tmdb' || 'trakt' => (0.20, value - 0.5),
      'rottenTomatoesCritic' || 'rottenTomatoes' || 'metacritic' => (0.15, 3.5 + value * 0.5),
      ownScoreSource => (0.0, 0.0),
      _ => (0.20, value),
    };
    sum += weight * mark;
    weights += weight;
  }
  if (weights == 0) return null;
  return (sum / weights).clamp(1.0, 10.0).toDouble();
}

/// The source name of our own score among the ratings of a title.
const ownScoreSource = 'plezy';
