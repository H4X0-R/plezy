/// Custom fork: a player that opens the next file while the current one is
/// still there. Players without it do one after the other.
abstract interface class NextFilePlayer {
  /// [uri] is about to replace the running video, which is paused. It is opened
  /// beside that one, which lets go of its picture, so that `open` with the
  /// same address finds both done. Throws when the player cannot do it.
  Future<void> openAhead(String uri);

  /// The running video stays after [openAhead].
  Future<void> cancelOpenAhead();
}
