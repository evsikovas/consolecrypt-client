/// Mirrors `cc_models::ValidationError`.
final class ValidationError {
  const ValidationError(this.field, this.reason);

  final String field;
  final String reason;

  @override
  String toString() => 'invalid $field: $reason';
}

/// Wire values returned in the native automation validation error's reason field.
abstract final class AutomationValidationRule {
  static const projectChangedDuringScan = 'invalid automation configuration: project changed while capturing';
  static const projectLocalFolder = 'invalid automation configuration: select an absolute project folder, not a link';
  static const projectSymlink = 'invalid automation configuration: project contains a symlink';
  static const projectSpecialFile = 'invalid automation configuration: project contains a special file or hardlink';
  static const grantExpired = 'Runner grant expired or inventory changed; disconnect and reconnect Runner';
  static const connectSelectedRunner = 'connect the selected Runner first';
  static const deviceChanged = 'device identity changed; reconnect Runner';
  static const runnerChanged = 'Runner changed after review';
  static const reviewExpired = 'review expired, was cancelled or was already consumed';
  static const reviewDenied = 'review no longer permits execution';
  static const reviewChangedBeforeConfirmation = 'review changed before confirmation';
  static const reviewChangedDuringPreparation = 'review changed during preparation';
  static const projectChanged = 'project changed before admission';
  static const sourceChanged = 'source changed after review';
  static const metadataChanged = 'project metadata changed';
  static const metadataMissing = 'project metadata disappeared';
  static const targetOutsideInventory = 'target is not selected in project inventory';
  static const invalidLimits = 'invalid playbook, target selection or execution limits';
  static const connectJobRunner = 'connect the job Runner to read its events';
  static const disconnectPreviousChannel = 'disconnect the previous Runner channel first';
}
