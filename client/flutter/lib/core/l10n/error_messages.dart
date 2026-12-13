/// The one place where errors become user-facing text.
///
/// Services throw [AppException] (`code` + optional `reason`/`args`); its
/// English `message` is a diagnostic only and never the primary UI text.
///
/// Server `cc_protocol::ErrorCode` → [AppErrorCode] (mapped by app-core):
///
/// | ErrorCode | AppErrorCode |
/// |---|---|
/// | BadRequest | validation |
/// | Unauthorized, RefreshTokenReused | sessionExpired |
/// | InvalidCredentials | invalidCredentials |
/// | Forbidden | forbidden |
/// | DeviceRevoked | deviceRevoked |
/// | DeviceNotTrusted | deviceNotTrusted |
/// | EmailNotVerified | emailNotVerified |
/// | NotFound | notFound |
/// | Conflict | conflict |
/// | AlreadyExists | emailTaken (`field = email`) / conflict (+ reason alreadyExists) |
/// | Gone | requestExpired |
/// | PayloadTooLarge | payloadTooLarge |
/// | InvalidProof | invalidProof |
/// | UpgradeRequired | incompatibleServer |
/// | RateLimited | rateLimited (`args.retry_after_seconds`, 1.11: `args.limit`) |
/// | PayloadTooLarge + `object_limit` / `vault_quota` (1.11) | payloadTooLarge + reason (`args.limit`) |
/// | Forbidden + `device_limit` / `device_daily_limit` (1.11) | forbidden + reason (`args.limit`, `args.until_ms`) |
/// | DeviceInQuarantine (1.7) | deviceInQuarantine (`args.until_ms`) |
/// | EnvelopeRateLimited (1.7) | envelopeRateLimited (`args.retry_after_seconds`) |
/// | Internal | internal |
/// | Unavailable | serverUnavailable |
/// | AccountDisabled (1.8) | accountDisabled |
/// | EnterpriseAuthRequired (1.8) | enterpriseAuthRequired |
/// | IdentityConflict (1.8) | identityConflict |
/// | DomainNotAllowed (1.8) | domainNotAllowed |
/// | GroupRequired (1.8) | groupRequired |
/// | MfaRequired (1.8) | mfaRequired |
/// | IdpUnavailable (1.8) | idpUnavailable |
/// | (transport failure) | serverUnreachable / offline |
library;

import 'package:consolecrypt/automation/automation_project_credentials_errors.dart';

import 'package:consolecrypt/core/models/validation.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/util/formatting.dart';
import 'package:consolecrypt/l10n/app_localizations.dart';

/// Localized, user-presentable text for any error surfaced by a service call.
String hostMetricsErrorMessage(AppLocalizations l, Object error) {
  if (error is! AppException || error.args['field'] != 'host_metrics') return errorMessage(l, error);
  return switch (error.args['rule']) {
    'host_metrics_linux_only' => l.hostMetricsLinuxOnly,
    'host_metrics_ssh_backend' => l.hostMetricsNativeOnly,
    'host_metrics_host_changed' => l.hostMetricsChanged,
    'host_metrics_session_closed' => l.hostMetricsConnectSsh,
    _ => l.hostMetricsReadFailed,
  };
}

String errorMessage(AppLocalizations l, Object error) => switch (error) {
  AppException(:final args) when args['field'] == 'automation_service_instance' && args['rule'] == 'already_enrolled' =>
    l.automationBackgroundInstance,
  AppException(:final args) when args['field'] == 'automation_runner' && args['rule'] == 'helper_unavailable' =>
    l.automationRunnerHelperUnavailable,
  AppException(:final args)
      when (args['field'] == 'service' || args['field'] == 'service_activation') &&
          args['rule'] == 'service_enrollment_unknown' =>
    l.automationServiceEnrollmentUnknown,
  AppException(:final args) when args['field'] == 'automation_runner_update' => l.automationAgentUpdateForRun,
  AppException(:final args) when args['field'] == 'automation_runner' && args['rule'] == 'setup_macos_python_missing' =>
    l.automationMacRunnerPython,
  AppException() => _reasonMessage(l, error) ?? errorCodeMessage(l, error.code, args: error.args),
  ValidationError() => validationMessage(l, error.field, error.reason),
  _ => l.errorUnknown,
};

/// The "too many attempts, try again in N s" text for a rate-limited
/// request (protocol 1.11), or `null` for any other error. For dialogs that
/// otherwise show their own generic failure text.
String? rateLimitedMessage(AppLocalizations l, Object? error) => switch (error) {
  AppException(code: AppErrorCode.rateLimited, :final args) => errorCodeMessage(
    l,
    AppErrorCode.rateLimited,
    args: args,
  ),
  _ => null,
};

/// Code-level text (used when no specific reason is known).
String errorCodeMessage(AppLocalizations l, AppErrorCode code, {Map<String, String> args = const {}}) => switch (code) {
  AppErrorCode.invalidCredentials => l.errorInvalidCredentials,
  AppErrorCode.serverUnreachable => l.errorServerUnreachable,
  AppErrorCode.incompatibleServer => l.errorIncompatibleServer,
  AppErrorCode.registrationClosed => l.errorRegistrationClosed,
  AppErrorCode.emailTaken => l.errorEmailTaken,
  AppErrorCode.wrongPassphrase => l.errorWrongPassphrase,
  AppErrorCode.passphraseRequired => l.errorPassphraseRequired,
  AppErrorCode.invalidRecoveryKey => l.errorInvalidRecoveryKey,
  AppErrorCode.deviceNotTrusted => l.errorDeviceNotTrusted,
  AppErrorCode.secureStore => l.errorSecureStore,
  AppErrorCode.osAuthFailed => switch (args['hello_diagnostic']) {
    final diagnostic? => l.errorWindowsHelloDiagnostic(diagnostic),
    _ => l.errorOsAuthFailed,
  },
  AppErrorCode.osAuthInvalidated => l.errorOsAuthInvalidated,
  AppErrorCode.verificationMismatch => l.errorVerificationMismatch,
  AppErrorCode.requestExpired => l.errorRequestExpired,
  AppErrorCode.validation => l.errorValidation,
  AppErrorCode.notFound => l.errorNotFound,
  AppErrorCode.conflict => l.errorConflict,
  AppErrorCode.offline => l.errorOffline,
  AppErrorCode.cancelled => l.errorCancelled,
  AppErrorCode.hostKeyRejected => l.errorHostKeyRejected,
  AppErrorCode.hostKeyChanged => l.errorHostKeyChanged,
  AppErrorCode.authFailed => l.errorAuthFailed,
  AppErrorCode.unsupported => l.errorUnsupported,
  AppErrorCode.internal => l.errorInternal,
  AppErrorCode.sessionExpired => l.errorSessionExpired,
  AppErrorCode.deviceRevoked => l.errorDeviceRevoked,
  AppErrorCode.emailNotVerified => l.errorEmailNotVerified,
  AppErrorCode.forbidden => l.errorForbidden,
  AppErrorCode.rateLimited => switch (int.tryParse(args['retry_after_seconds'] ?? '')) {
    final seconds? when seconds > 0 => l.errorRateLimitedRetry(seconds),
    _ => l.errorRateLimited,
  },
  AppErrorCode.payloadTooLarge => l.errorPayloadTooLarge,
  AppErrorCode.invalidProof => l.errorInvalidProof,
  AppErrorCode.serverUnavailable => l.errorServerUnavailable,
  AppErrorCode.deviceInQuarantine => switch (int.tryParse(args['until_ms'] ?? '')) {
    final ms? => l.errorDeviceInQuarantineUntil(
      formatDateTime(l, DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true)),
    ),
    _ => l.errorDeviceInQuarantine,
  },
  AppErrorCode.envelopeRateLimited => switch (int.tryParse(args['retry_after_seconds'] ?? '')) {
    final seconds? when seconds > 0 => l.errorEnvelopeRateLimitedUntil(
      formatDateTime(l, DateTime.now().add(Duration(seconds: seconds))),
    ),
    _ => l.errorEnvelopeRateLimited,
  },
  AppErrorCode.sharingReconciliationRequired => l.sharingReconcileHelp,
  AppErrorCode.accountDisabled => l.errorAccountDisabled,
  AppErrorCode.enterpriseAuthRequired => l.errorEnterpriseAuthRequired,
  AppErrorCode.identityConflict => l.errorIdentityConflict,
  AppErrorCode.domainNotAllowed => l.errorDomainNotAllowed,
  AppErrorCode.groupRequired => l.errorGroupRequired,
  AppErrorCode.mfaRequired => l.errorMfaRequired,
  AppErrorCode.idpUnavailable => l.errorIdpUnavailable,
  AppErrorCode.vaultKeyMismatch => l.errorVaultKeyMismatch,
  AppErrorCode.recipientUnverified => switch (args['reason']) {
    'keys_changed' => l.errorRecipientKeysChanged,
    _ => l.errorRecipientUnverified,
  },
  AppErrorCode.peerVerificationFailed => l.errorPeerVerificationFailed,
};

String? _reasonMessage(AppLocalizations l, AppException e) {
  final args = e.args;
  return switch (e.reason) {
    null => null,
    AppErrorReason.invalidField => validationMessage(l, args['field'] ?? '', args['rule'] ?? ''),
    AppErrorReason.nameRequired => l.errorReasonNameRequired,
    AppErrorReason.profileNameRequired => l.errorReasonProfileNameRequired,
    AppErrorReason.passwordRequired => l.errorReasonPasswordRequired,
    AppErrorReason.keyPassphraseRequired => l.errorReasonKeyPassphraseRequired,
    AppErrorReason.agentPathRequired => l.errorReasonAgentPathRequired,
    AppErrorReason.invalidEmail => l.errorReasonInvalidEmail,
    AppErrorReason.accountPasswordTooShort => l.errorReasonAccountPasswordTooShort(10),
    AppErrorReason.weakPassphrase => l.errorReasonWeakPassphrase,
    AppErrorReason.invalidBaseUrl => l.errorReasonInvalidBaseUrl,
    AppErrorReason.chatModelRequired => l.errorReasonChatModelRequired,
    AppErrorReason.templateRequired => l.errorReasonTemplateRequired,
    AppErrorReason.missingVariables => l.errorReasonMissingVariables(args['names'] ?? ''),
    AppErrorReason.invalidKey => l.errorReasonInvalidKey,
    AppErrorReason.notACertificate => l.errorReasonNotACertificate,
    AppErrorReason.notAgentCredential => l.errorReasonNotAgentCredential,
    AppErrorReason.keyHasNoPassphrase => l.errorReasonKeyHasNoPassphrase,
    AppErrorReason.unsupportedKeyAlgorithm => l.errorReasonUnsupportedKeyAlgorithm,
    AppErrorReason.groupCycle => l.errorReasonGroupCycle,
    AppErrorReason.jumpChainEmpty => l.errorReasonJumpChainEmpty,
    AppErrorReason.hostNotFound => l.errorReasonHostNotFound,
    AppErrorReason.credentialNotFound => l.errorReasonCredentialNotFound,
    AppErrorReason.profileNotFound => l.errorReasonProfileNotFound,
    AppErrorReason.deviceNotFound => l.errorReasonDeviceNotFound,
    AppErrorReason.tunnelNotFound => l.errorReasonTunnelNotFound,
    AppErrorReason.providerNotFound => l.errorReasonProviderNotFound,
    AppErrorReason.requestNotFound => l.errorReasonRequestNotFound,
    AppErrorReason.secretNotStored => l.errorReasonSecretNotStored,
    AppErrorReason.sessionClosed => l.errorReasonSessionClosed,
    AppErrorReason.teamReadOnly => l.teamsErrorReadOnly,
    AppErrorReason.teamUntrusted => l.teamsErrorUntrusted,
    AppErrorReason.editorLaunchFailed => l.errorEditorLaunchFailed(args['detail'] ?? ''),
    AppErrorReason.noTextEditor => l.errorNoTextEditor,
    AppErrorReason.editorWritableDirectory => l.editorSudoWritableDir,
    AppErrorReason.applicationPickerFailed => l.errorApplicationPickerFailed(args['detail'] ?? ''),
    AppErrorReason.directoryNotFound => l.errorReasonDirectoryNotFound(args['path'] ?? ''),
    AppErrorReason.directoryNotEmpty => l.errorReasonDirectoryNotEmpty,
    AppErrorReason.alreadyExists => l.errorReasonAlreadyExists(args['name'] ?? ''),
    AppErrorReason.selectFile => l.errorReasonSelectFile,
    AppErrorReason.vaultLocked => l.errorReasonVaultLocked,
    AppErrorReason.noActiveProfile => l.errorReasonNoActiveProfile,
    AppErrorReason.noVault => l.errorReasonNoVault,
    AppErrorReason.vaultExists => l.errorReasonVaultExists,
    AppErrorReason.notABackup => l.errorReasonNotABackup,
    AppErrorReason.backupExtension => l.errorReasonBackupExtension(args['extension'] ?? 'ccbackup'),
    AppErrorReason.backupFolderRequired => l.errorReasonBackupFolderRequired,
    AppErrorReason.keepAtLeastOne => l.errorReasonKeepAtLeastOne,
    AppErrorReason.syncedProfileRequired => l.errorReasonSyncedProfileRequired,
    AppErrorReason.localProfileNoAccount => l.errorReasonLocalProfileNoAccount,
    AppErrorReason.noDeviceRegistered => l.errorReasonNoDeviceRegistered,
    AppErrorReason.trustedDeviceRequired => l.errorReasonTrustedDeviceRequired,
    AppErrorReason.currentPassphraseWrong => l.errorReasonCurrentPassphraseWrong,
    AppErrorReason.currentPasswordWrong => l.errorReasonCurrentPasswordWrong,
    AppErrorReason.accountMismatch => l.errorReasonAccountMismatch,
    AppErrorReason.enterpriseCallbackInvalid => l.errorReasonEnterpriseCallbackInvalid,
    AppErrorReason.enterpriseSignInTimeout => l.errorReasonEnterpriseSignInTimeout,
    AppErrorReason.enterpriseBrowserUnavailable => l.errorReasonEnterpriseBrowserUnavailable,
    AppErrorReason.objectLimit => switch (int.tryParse(args['limit'] ?? '')) {
      final n? => l.errorObjectLimit(formatCount(l, n)),
      _ => null,
    },
    AppErrorReason.vaultQuota => switch (int.tryParse(args['limit'] ?? '')) {
      final n? => l.errorVaultQuota(formatBytes(l, n)),
      _ => null,
    },
    AppErrorReason.deviceLimit => switch (int.tryParse(args['limit'] ?? '')) {
      final n? => l.errorDeviceLimit(formatCount(l, n)),
      _ => null,
    },
    AppErrorReason.deviceDailyLimit => switch (int.tryParse(args['until_ms'] ?? '')) {
      final ms? => l.errorDeviceDailyLimit(formatDateTime(l, DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true))),
      _ => null,
    },
  };
}

/// Localized text for a model [ValidationError] (`field` = snake_case
/// cc-models field name, `rule` = its English reason).
String validationMessage(AppLocalizations l, String field, String rule) {
  if (field == 'session_agent' && rule == 'another viewer is attached') {
    return l.sessionAgentInUse;
  } // l10n-ignore: native validation rule
  if (field == 'session_agent' && rule == 'session viewer limit reached') {
    return l.sessionAgentViewerLimit;
  } // l10n-ignore: native validation rule
  if (field == 'automation_runner' && (rule.startsWith('service_remove_failed') || rule == 'service_remove_timeout')) {
    return l.automationServiceRemoveFailed;
  }
  if (field == 'automation_run') {
    if (rule ==
            'service requires pinned host keys and explicit password capsules' || // l10n-ignore: native validation rule
        rule == 'service requires pinned host keys and explicit credential capsules' || // l10n-ignore: native validation rule
        rule == 'service known host keys are unavailable' || // l10n-ignore: native validation rule
        rule.startsWith('service known host key is missing for ') || // l10n-ignore: native validation rule
        rule.startsWith('service proxy is unavailable offline for ') || // l10n-ignore: native validation rule
        rule.startsWith('service host key is not strict for ') || // l10n-ignore: native validation rule
        rule.startsWith('service credential is missing for ') || // l10n-ignore: native validation rule
        rule.startsWith('service credential kind is unavailable offline for ') || // l10n-ignore: native validation rule
        rule.startsWith('service key passphrase is not saved for ')) {
      // l10n-ignore: native validation rule
      return l.automationServiceTargetSecurity;
    }
    return switch (rule) {
      AutomationValidationRule.grantExpired ||
      AutomationValidationRule.connectSelectedRunner ||
      AutomationValidationRule.deviceChanged ||
      AutomationValidationRule.runnerChanged => l.automationRunConnectAgain,
      AutomationValidationRule.reviewExpired => l.automationServiceReviewExpired,
      AutomationValidationRule.reviewDenied ||
      AutomationValidationRule.reviewChangedBeforeConfirmation ||
      AutomationValidationRule.reviewChangedDuringPreparation => l.automationReviewChanged,
      AutomationValidationRule.projectChanged ||
      AutomationValidationRule.sourceChanged ||
      AutomationValidationRule.metadataChanged ||
      AutomationValidationRule.metadataMissing => l.automationRunProjectChanged,
      AutomationValidationRule.targetOutsideInventory => l.automationInventoryExportSelectionInvalid,
      AutomationValidationRule.invalidLimits => l.automationRunLimits,
      _ => l.automationRunLaunchFailed,
    };
  }
  if (field == 'automation_credentials') return projectCredentialsIssueMessage(l, projectCredentialsIssueForRule(rule));
  if (field == 'automation_vault') return l.automationVaultChoose;
  if (field == 'shared_host' && (rule == 'endpoint_changed_review' || rule == 'exact_endpoint_confirmation_required')) {
    return l.sharingEndpointChanged;
  }
  if (field == 'shared_host' && rule == 'shared_route_requires_verified_plan') return l.sharingTunnelVerify;
  if (field == 'auto_start' && rule == 'shared_host_requires_verification') return l.sharingTunnelVerify;
  if (field == 'jump_chain') return l.validationJumpChainSelf;
  if (field == 'vault' && rule == 'cross_vault') return l.teamsErrorCrossVault;
  if (field == 'vault' && rule == 'personal_only') return l.teamsErrorPersonalOnly;
  if (field == 'ai_context' && rule == 'blocked_by_team_policy') return l.teamsErrorAiBlocked;
  if (field == 'role' && rule == 'owner_cannot_leave') return l.teamsErrorOwnerCannotLeave;
  final name = switch (field) {
    'name' => l.validationFieldName,
    'address' => l.validationFieldAddress,
    'port' => l.validationFieldPort,
    'bind_host' => l.validationFieldBindHost,
    'bind_port' => l.validationFieldBindPort,
    'target_host' => l.validationFieldTargetHost,
    'target_port' => l.validationFieldTargetPort,
    _ => field,
  };
  return switch (rule) {
    'must not be empty' || 'required' => l.validationRequired(name), // l10n-ignore: cc-models rule id
    'must not contain whitespace' => l.validationNoWhitespace(name), // l10n-ignore: cc-models rule id
    'must be 1..=65535' => l.validationPortRange(name), // l10n-ignore: cc-models rule id
    _ => l.validationInvalid(name),
  };
}
