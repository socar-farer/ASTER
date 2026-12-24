/// Identity token for one in-flight UI/turn operation.
///
/// Controllers compare tokens by identity (`identical`), so a late callback
/// from an older generation cannot write into a newer run even if it carries
/// the same story and branch ids.
class TurnRunToken {
  TurnRunToken({
    required this.storyId,
    required this.branchId,
    required this.branchHeadVersion,
    this.beatId,
    this.turnId,
  });

  final String storyId;
  final String branchId;
  final int branchHeadVersion;
  final String? beatId;
  final String? turnId;
}

/// Cooperative cancellation shared by streams, swipes and group beats.
class TurnRunGuard {
  TurnRunGuard({required this.token});

  final TurnRunToken token;
  bool _cancelled = false;
  void Function()? onCancel;

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    onCancel?.call();
  }
}
