import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:consolecrypt/app/critical_notice_providers.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/automation/automation_checked_service_runs.dart';
import 'package:consolecrypt/automation/automation_dependency_dialog.dart' show DependencyOriginalGuard;
import 'package:consolecrypt/automation/automation_deployment_environment_selection.dart';
import 'package:consolecrypt/automation/automation_diff_dialog.dart';
import 'package:consolecrypt/automation/automation_event_view.dart';
import 'package:consolecrypt/automation/automation_inventory_dialog.dart';
import 'package:consolecrypt/automation/automation_job_result.dart';
import 'package:consolecrypt/automation/automation_launch_passwords.dart';
import 'package:consolecrypt/automation/automation_owner_confirmation.dart';
import 'package:consolecrypt/automation/automation_owner_confirmation_dialog.dart';
import 'package:consolecrypt/automation/automation_project_credentials.dart';
import 'package:consolecrypt/automation/automation_providers.dart';
import 'package:consolecrypt/automation/automation_review_cards.dart';
import 'package:consolecrypt/automation/automation_runners_dialog.dart';
import 'package:consolecrypt/automation/automation_scope_guard.dart';
import 'package:consolecrypt/automation/automation_service.dart';
import 'package:consolecrypt/automation/automation_service_delegation.dart';
import 'package:consolecrypt/automation/automation_service_delegation_dialog.dart';
import 'package:consolecrypt/automation/automation_vault_selection.dart';
import 'package:consolecrypt/automation/automation_workspace_panel.dart';
import 'package:consolecrypt/core/bridge/effective_config.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/error_messages.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/security/secret_text.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/widgets/common.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

class AutomationRunDialog extends ConsumerStatefulWidget {
  const AutomationRunDialog({
    super.key,
    required this.scope,
    required this.service,
    required this.project,
    required this.playbooks,
    this.initialPlaybook,
    this.initialExtraVars,
    this.initialHostId,
    this.retryOf,
    this.checkedJob,
    this.checkedParameters,
    this.onCheckSubmitted,
    this.embedded = false,
    this.scheduleOnly = false,
    this.onClose,
    this.onSubmitted,
    this.onAgentJobSubmitted,
    this.onInventoryChanged,
  });
  final ValueChanged<AutomationProject>? onInventoryChanged;
  final bool embedded;
  final bool scheduleOnly;
  final VoidCallback? onClose;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onAgentJobSubmitted;
  final AutomationScope scope;
  final AutomationJobService service;
  final AutomationProject project;
  final List<String> playbooks;
  final String? initialPlaybook;
  final AutomationJson? initialExtraVars;
  final String? initialHostId;
  final AutomationJson? retryOf;
  final AutomationJson? checkedJob, checkedParameters;
  final void Function(String jobId, AutomationJson parameters)? onCheckSubmitted;
  @override
  ConsumerState<AutomationRunDialog> createState() => _AutomationRunDialogState();
}

class _AutomationRunDialogState extends ConsumerState<AutomationRunDialog> {
  final variables = TextEditingController(text: '{}'),
      tags = TextEditingController(),
      skipTags = TextEditingController();
  final timeout = TextEditingController(text: '300'), forks = TextEditingController(text: '2');
  final manualVaultPassword = TextEditingController();
  final selectedHosts = <String>{};
  final formScroll = ScrollController();
  late AutomationProject currentProject = widget.project;
  String targetQuery = '';
  int targetLimit = 48;
  String? runner, playbook;
  String? runMode;
  final modeFocus = FocusNode();
  bool showModeError = false, cancelOnLock = true, diff = false, busy = false, confirmed = false;
  bool prepareCheckedOnOpen = false;
  AutomationJson? get sourceJob => widget.checkedJob ?? widget.retryOf;
  bool scopeValid = true;
  bool runnerSettingsReturned = false, checkJobStatus = false;
  bool inventoryLoading = false;
  bool vaultEnabled = false;
  AutomationJson? vaultSelection;
  AutomationLaunchPasswords? launchPasswords;
  bool get hasManualVaultPassword => vaultEnabled && vaultSelection == null && manualVaultPassword.text.isNotEmpty;
  bool get needsVaultPassword => vaultEnabled && vaultSelection == null && !hasManualVaultPassword;
  bool get hasLaunchPasswords => hasManualVaultPassword || launchPasswords?.hasAny == true;
  ProjectCredentialsContext? deploymentContext;
  String? deploymentContextDigest;
  String? deploymentEnvironmentId;
  final hostCardTargets = <String>{};
  bool deploymentReady = false;
  bool Function()? deploymentCurrent;
  bool get deploymentAvailable =>
      widget.service is! AutomationProjectCredentialsService || deploymentReady && deploymentCurrent?.call() == true;
  DeploymentEnvironment? preparedEnvironment;

  AutomationJson? inventoryConfiguration;
  Set<String>? inventorySavedHosts;
  Object? inventoryError;
  AutomationJson? review;
  String? diffReviewedDigest;
  int _draftGeneration = 0;
  bool reviewChanged = false;
  Object? error;
  VoidCallback? _retireTargetSettings;
  VoidCallback? _retireOwnerConfirmation;
  VoidCallback? _retireServiceDelegation;
  bool get current => mounted && identical(ref.read(automationScopeProvider), widget.scope);
  bool get productionReview => review?['policy'] is Map && (review!['policy'] as Map)['production'] == true;
  @override
  void initState() {
    super.initState();
    if (widget.initialHostId case final id?) selectedHosts.add(id);
    if (widget.initialExtraVars case final values?) {
      variables.text = const JsonEncoder.withIndent('  ').convert(values);
    }
    ref.listenManual(automationScopeProvider, (_, next) {
      scopeValid = identical(next, widget.scope);
      if (!scopeValid) {
        launchPasswords?.wipe();
        launchPasswords = null;
        scheduleMicrotask(() {
          if (mounted) manualVaultPassword.clear();
        });
      }
    }, fireImmediately: true);
    for (final controller in [variables, tags, skipTags, timeout, forks]) {
      var text = controller.text;
      controller.addListener(() {
        if (controller.text != text) {
          text = controller.text;
          _draftGeneration++;
        }
      });
    }
    playbook = widget.playbooks.contains(widget.initialPlaybook)
        ? widget.initialPlaybook
        : widget.playbooks.firstOrNull;
    if (widget.checkedJob case final job?) {
      runMode = 'apply';
      runner = job['runner_id'] as String?;
      selectedHosts.addAll((job['host_ids'] as List).cast<String>());
      final policy = (job['manifest'] as AutomationJson)['policy'] as AutomationJson?;
      if (policy?['timeout_seconds'] case final int seconds) timeout.text = seconds.toString();
      if (policy?['forks'] case final int count) forks.text = count.toString();
      cancelOnLock = policy?['cancel_on_lock'] != false;
      if (widget.checkedParameters case final parameters?) {
        deploymentEnvironmentId = parameters['deploymentEnvironmentId'] as String?;
        variables.text = const JsonEncoder.withIndent('  ').convert(parameters['extra_vars'] ?? {});
        tags.text = (parameters['tags'] as List? ?? []).join(', ');
        skipTags.text = (parameters['skip_tags'] as List? ?? []).join(', ');
        diff = parameters['diff'] == true;
        prepareCheckedOnOpen = parameters['needsCredentials'] != true;
      }
    }
    if (widget.service case final AutomationSourceInventoryService sources) {
      inventoryLoading = true;
      loadInventory(sources);
    }
  }

  Future<void> targetSettings(Host host) async {
    if (busy || !current || _retireTargetSettings != null) return;
    final scope = widget.scope, inventory = ref.read(inventoryServiceProvider);
    final app = ref.read(appServicesProvider), runtime = ref.read(criticalRuntimeEventsProvider);
    final epoch = runtime?.currentScope.epoch, router = ref.read(routerProvider);
    final uri = router.routeInformationProvider.value.uri;
    var retired = false, finished = false;
    final live = ValueNotifier<bool>(true);
    bool matches() =>
        current &&
        identical(widget.scope, scope) &&
        identical(ref.read(inventoryServiceProvider), inventory) &&
        identical(ref.read(appServicesProvider), app) &&
        identical(ref.read(criticalRuntimeEventsProvider), runtime) &&
        runtime?.currentScope.epoch == epoch &&
        runtime?.currentScope.streamUnavailable != true &&
        identical(ref.read(routerProvider), router) &&
        uri.path == AppRoutes.automation &&
        router.routeInformationProvider.value.uri == uri &&
        (ref.read(hostsProvider).value ?? const <Host>[]).any((value) => identical(value, host));
    void retire() {
      if (retired || finished) return;
      retired = true;
      scheduleMicrotask(() {
        if (!finished) live.value = false;
      });
    }

    final retirement = retire;
    _retireTargetSettings = retirement;
    bool original() {
      if (!matches()) retire();
      return !retired && !finished;
    }

    void observe() {
      if (!matches()) retire();
    }

    final subscriptions = <ProviderSubscription<dynamic>>[
      ref.listenManual(appServicesProvider, (_, _) => observe()),
      ref.listenManual(inventoryServiceProvider, (_, _) => observe()),
      ref.listenManual(automationScopeProvider, (_, _) => observe()),
      ref.listenManual(hostsProvider, (_, _) => observe()),
      ref.listenManual(criticalRuntimeEventsProvider, (_, _) => observe()),
    ];
    final notices = runtime?.watchRuntimeNotices().listen(
      (_) => observe(),
      onError: (Object _, StackTrace _) => retire(),
      onDone: retire,
    );
    router.routeInformationProvider.addListener(observe);
    try {
      if (!original()) return;
      final future = inventory.resolveEffective(host); // Existing read-only preview, never a connection.
      final edit = await showGlassDialog<bool>(
        context,
        builder: (dialogContext) => DependencyOriginalGuard(
          original: live,
          builder: (_) => AutomationScopeGuard(
            scope: scope,
            builder: (_) => FutureBuilder<EffectiveHostConfig>(
              future: future,
              builder: (context, snapshot) {
                final l = context.l10n, value = snapshot.data;
                void close(bool edit) {
                  if (original() && ModalRoute.of(dialogContext)?.isCurrent == true) {
                    Navigator.of(dialogContext).pop(edit);
                  }
                }

                String source(Resolved<Object?> r) => switch (r.source) {
                  ValueSource.host =>
                    r.sourceName == null ? l.hostEditorSourceHost : l.hostEditorSourceFrom(r.sourceName!),
                  ValueSource.group => l.hostEditorSourceGroup(r.sourceName ?? ''),
                  ValueSource.jumpProfile => l.hostEditorSourceJumpProfile(r.sourceName ?? ''),
                  ValueSource.appDefault => l.hostEditorSourceDefault,
                  ValueSource.unset => l.hostEditorSourceUnset,
                };
                Widget fact(String label, String text, Resolved<Object?> r) => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(label, style: Theme.of(context).textTheme.labelMedium),
                      SelectableText(text),
                      Text(source(r)),
                    ],
                  ),
                );
                return AlertDialog(
                  key: const ValueKey('automation-target-settings-dialog'),
                  title: Text(l.automationTargetSettings),
                  content: SizedBox(
                    width: 560,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .6),
                      child: SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(host.name),
                            Text(l.automationTargetSettingsHint),
                            if (!snapshot.hasData && !snapshot.hasError) const LinearProgressIndicator(),
                            if (snapshot.hasError)
                              InfoBanner(message: l.automationTargetSettingsProblem, tone: BannerTone.warning),
                            if (value != null) ...[
                              if (value.groupPath.isNotEmpty) Text(value.groupPath.join(' › ')),
                              fact(
                                l.hostEditorEffectiveUsername,
                                value.username.value ?? l.automationResultMissing,
                                value.username,
                              ),
                              fact(
                                l.hostEditorEffectivePort,
                                value.port.value?.toString() ?? l.automationResultMissing,
                                value.port,
                              ),
                              fact(
                                l.hostEditorEffectiveRoute,
                                value.route.isEmpty
                                    ? l.hostEditorSourceUnset
                                    : value.route.map((hop) => hop.label).join(' → '),
                                value.routeSource,
                              ),
                              if (value.problems.isNotEmpty || value.diagnostics.isNotEmpty)
                                InfoBanner(message: l.automationTargetSettingsProblem, tone: BannerTone.warning),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                  actions: [
                    TextButton(
                      key: const ValueKey('automation-target-settings-close'),
                      onPressed: () => close(false),
                      child: Text(l.commonClose),
                    ),
                    TextButton(
                      key: const ValueKey('automation-target-settings-edit'),
                      onPressed: () => close(true),
                      child: Text(l.commonEdit),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      if (edit == true && original()) router.go(AppRoutes.editHost(host.id));
    } finally {
      finished = true;
      if (identical(_retireTargetSettings, retirement)) _retireTargetSettings = null;
      for (final subscription in subscriptions) {
        subscription.close();
      }
      await notices?.cancel();
      router.routeInformationProvider.removeListener(observe);
      live.dispose();
    }
  }

  Future<void> chooseInventoryFile() async {
    final files = ref.read(automationServiceProvider);
    final service = widget.service;
    if (busy || !current || files == null || service is! AutomationSourceInventoryService) return;
    final sources = service as AutomationSourceInventoryService;
    final originalProject = currentProject;
    bool original() =>
        current && identical(currentProject, originalProject) && identical(ref.read(automationServiceProvider), files);
    final updated = await showGlassDialog<AutomationProject>(
      context,
      builder: (_) => AutomationScopeGuard(
        scope: widget.scope,
        builder: (_) => AutomationInventoryDialog(
          scope: widget.scope,
          projectId: originalProject.id,
          files: files,
          service: sources,
          openFiles: true,
          initialRunner: runner,
          originalCurrent: original,
        ),
      ),
    );
    if (!original() || updated == null) return;
    setState(() {
      currentProject = updated;
      deploymentEnvironmentId = null;
      selectedHosts.clear();
      hostCardTargets.clear();
      targetLimit = 48;
      inventoryLoading = true;
      inventoryError = null;
      error = null;
      _draftGeneration++;
    });
    widget.onInventoryChanged?.call(updated);
    ref.invalidate(automationProjectsProvider);
    await loadInventory(sources);
  }

  Future<void> loadInventory(AutomationSourceInventoryService service) async {
    try {
      final result = await service.inventoryConfiguration(widget.project.id);
      if (!mounted || !current) return;
      final configuration = result['configuration'] as AutomationJson?;
      if (result['version'] != 1 ||
          result['project_id'] != widget.project.id ||
          configuration != null && configuration['version'] != 1) {
        throw FormatException(context.l10n.automationInventoryChanged);
      }
      final saved = result['saved_inventory'] as AutomationJson?;
      if (saved != null && ![1, 2].contains(saved['version'])) {
        throw FormatException(context.l10n.automationInventoryChanged);
      }
      setState(() {
        inventoryConfiguration = configuration;
        inventorySavedHosts = (saved?['selected_hosts'] as List?)?.cast<String>().toSet();
      });
    } catch (e) {
      if (current) setState(() => inventoryError = e);
    } finally {
      if (current) setState(() => inventoryLoading = false);
    }
  }

  @override
  void dispose() {
    launchPasswords?.wipe();
    manualVaultPassword.clear();
    manualVaultPassword.dispose();
    _retireServiceDelegation?.call();
    _retireServiceDelegation = null;
    _retireOwnerConfirmation?.call();
    _retireOwnerConfirmation = null;
    _retireTargetSettings?.call();
    _retireTargetSettings = null;
    // Riverpod ref cannot be used from dispose. The subscription records the
    // generation before unmount, including a parent guard removed during lock.
    if (!confirmed && scopeValid) {
      if (review?['review_id'] case final String id) {
        widget.service.discardReview(id).then<void>((_) {}, onError: (Object _, StackTrace _) {});
      }
    }
    formScroll.dispose();
    modeFocus.dispose();
    for (final controller in [variables, tags, skipTags, timeout, forks]) {
      controller.dispose();
    }
    super.dispose();
  }

  List<String> splitTags(String value) => value.split(RegExp(r'[,\s]+')).where((tag) => tag.isNotEmpty).toList();
  Future<void> passwordsForLaunch() async {
    if (!current || busy || widget.service is! AutomationRunSecretService) return;
    final app = ref.read(appServicesProvider), runtime = ref.read(criticalRuntimeEventsProvider);
    final epoch = runtime?.currentScope.epoch,
        router = ref.read(routerProvider),
        uri = ref.read(routerProvider).routeInformationProvider.value.uri;
    bool original() =>
        current &&
        identical(ref.read(appServicesProvider), app) &&
        identical(ref.read(criticalRuntimeEventsProvider), runtime) &&
        runtime?.currentScope.epoch == epoch &&
        router.routeInformationProvider.value.uri == uri;
    final value = await showAutomationLaunchPasswords(context, isCurrent: original, allowVault: !vaultEnabled);
    if (!mounted || !original()) {
      value?.wipe();
      return;
    }
    if (value == null) return;
    launchPasswords?.wipe();
    setState(() {
      launchPasswords = value.hasAny ? value : null;
      if (value.hasAny) cancelOnLock = true;
      if (value.hasVault) diff = false;
      _draftGeneration++;
    });
  }

  void scrollToFeedback() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (current && formScroll.hasClients) formScroll.jumpTo(0);
    });
  }

  void revealMissingMode() {
    setState(() => showModeError = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!current || runMode != null) return;
      modeFocus.requestFocus();
      final field = modeFocus.context;
      if (field != null) Scrollable.ensureVisible(field, alignment: .4);
    });
  }

  AutomationRunnerProfile? get selectedRunner =>
      ref.read(automationRunnersProvider).value?.runners.where((item) => item.id == runner).firstOrNull;

  bool sameRunnerAttempt(AutomationRunnerProfile selected, AutomationRunnerService service, int draft) =>
      current &&
      _draftGeneration == draft &&
      identical(ref.read(automationRunnerServiceProvider), service) &&
      identical(selectedRunner, selected);

  Future<void> validate() async {
    if (!current || busy || inventoryLoading || inventoryError != null) return;
    final mode = runMode;
    if (mode == null) {
      revealMissingMode();
      return;
    }
    final launchPasswordsUnavailable = context.l10n.automationRunPasswordsUnavailable;
    final selected = selectedRunner;
    if (selected?.configuration?['kind'] == 'service_remote') {
      setState(() => error = FormatException(context.l10n.automationServiceUseDelegation));
      return;
    }
    if (needsVaultPassword || !deploymentAvailable) return;
    if (hasManualVaultPassword) {
      launchPasswords = AutomationLaunchPasswords(
        vaultPassword: SecretText(manualVaultPassword.text),
        becomePassword: launchPasswords?.becomePassword,
      );
      manualVaultPassword.clear();
    }
    setState(() {
      busy = true;
      error = null;
      runnerSettingsReturned = false;
      checkJobStatus = false;
      reviewChanged = false;
    });
    final passwords = launchPasswords;
    final nativeFrame = ref.read(criticalRuntimeEventsProvider)?.currentScope;
    try {
      final parsedValues = jsonDecode(variables.text);
      final seconds = int.tryParse(timeout.text), parallel = int.tryParse(forks.text);
      if (selected == null ||
          selected.readOnly ||
          playbook == null ||
          selectedHosts.isEmpty ||
          parsedValues is! Map<String, dynamic> ||
          seconds == null ||
          parallel == null) {
        throw FormatException(context.l10n.automationRunFields);
      }
      if (selectedHosts.length > 32 || seconds < 1 || seconds > 3600 || parallel < 1 || parallel > 5) {
        throw FormatException(context.l10n.automationRunLimits);
      }
      final AutomationJson values = parsedValues;
      // Capture all mutable composer values before the first asynchronous step.
      final attempt = _draftGeneration;
      final environmentContext = deploymentContext, environmentId = deploymentEnvironmentId;
      final environmentSelection = environmentContext?.policy == null
          ? null
          : environmentContext!.selection(environmentId);
      final targetIds = Set.of(selectedHosts);
      final request = <String, dynamic>{
        'project_id': widget.project.id,
        'runner_id': runner,
        'playbook': playbook,
        'host_ids': targetIds.toList()..sort(),
        'mode': mode,
        'timeout_seconds': seconds,
        'forks': parallel,
        'cancel_on_lock': cancelOnLock,
        'deployment_environment': ?environmentSelection,
        if (sourceJob != null) 'retry_of': sourceJob!['job_id'],
        if (vaultEnabled && vaultSelection != null) ...vaultSelection!,
        'parameters': {
          'extra_vars': values,
          'tags': splitTags(tags.text),
          'skip_tags': splitTags(skipTags.text),
          'diff': diff,
        },
      };
      final runnerService = ref.read(automationRunnerServiceProvider)!;
      bool originalDraft() => sameRunnerAttempt(selected, runnerService, attempt) && deploymentAvailable;
      Future<AutomationJson?> prepareConnected([AutomationRunnerLinkFailure? failure]) async {
        if (!originalDraft()) return null;
        final connected = failure == null
            ? await runnerService.connectRunner(selected.id)
            : await reconnectAutomationRunner(runnerService, selected.id, failure, originalDraft);
        if (!originalDraft() || connected == null) return null;
        final probe = connected['probe'];
        final capabilities = probe is Map ? probe['capabilities'] : null;
        if (vaultEnabled && vaultSelection != null && (capabilities is! Map || capabilities['vault_job_v1'] != true)) {
          throw const AutomationRunnerUpdateRequired();
        }
        if (passwords?.hasAny == true) {
          final nativeScope = nativeFrame?.scope;
          if (widget.service is! AutomationRunSecretService ||
              nativeScope == null ||
              nativeFrame?.streamUnavailable != false ||
              nativeFrame?.unsupported != false ||
              nativeScope.profileId != widget.scope.profileId?.toString()) {
            throw FormatException(launchPasswordsUnavailable);
          }
          if (passwords!.hasVault && (capabilities is! Map || capabilities['vault_ephemeral_v1'] != true)) {
            throw const AutomationRunnerUpdateRequired();
          }
          return (widget.service as AutomationRunSecretService).prepareRunWithSecrets(
            request,
            profileId: nativeScope.profileId,
            notificationScopeId: nativeScope.nonce,
            vaultPassword: passwords.vaultPassword,
            becomePassword: passwords.becomePassword,
            useProjectVaultPassword: passwords.useProjectVaultPassword,
          );
        }
        return widget.service.prepareRun(request);
      }

      AutomationJson? result;
      try {
        result = await prepareConnected();
      } catch (e) {
        final failure = AutomationRunnerLinkFailure.from(e);
        if (!originalDraft()) {
          if (current) setState(() => reviewChanged = true);
          return;
        }
        if (selected.configuration?['kind'] != 'local' || failure == null) rethrow;
        result = await prepareConnected(failure);
      }
      if (result == null) {
        if (current) setState(() => reviewChanged = true);
        return;
      }
      if (current && !originalDraft()) {
        // A late review grants no UI approval for a newer composer draft.
        setState(() => reviewChanged = true);
        if (result['review_id'] case final String id) await widget.service.discardReview(id);
        return;
      }
      if (!current) {
        if (scopeValid && result['review_id'] is String) {
          await widget.service.discardReview(result['review_id'] as String);
        }
        return;
      }
      DeploymentEnvironment? environment;
      try {
        environment = checkedDeploymentReview(
          result['deployment_environment'],
          environmentContext,
          environmentId,
          (result['policy'] is Map ? (result['policy'] as Map)['production'] : null),
          targets: targetIds,
        );
      } catch (_) {
        if (result['review_id'] case final String id) await widget.service.discardReview(id);
        rethrow;
      }
      if (current) {
        setState(() {
          preparedEnvironment = environment;
          // Own the accepted Native snapshot; neither service caches nor the
          // mutable composer may subsequently change this read-only review.
          review = jsonDecode(jsonEncode(result)) as AutomationJson;
          diffReviewedDigest = null;
        });
        scrollToFeedback();
      }
    } catch (e) {
      if (current) setState(() => error = e);
    } finally {
      passwords?.wipe();
      if (identical(launchPasswords, passwords)) launchPasswords = null;
      if (current && (error != null || reviewChanged)) scrollToFeedback();
      if (current) setState(() => busy = false);
    }
  }

  Future<void> openServiceDelegation() async {
    if (busy || !current || _retireServiceDelegation != null || widget.service is! AutomationServiceDelegationService) {
      return;
    }
    if (hasLaunchPasswords) {
      setState(() => error = FormatException(context.l10n.automationRunPasswordsUnavailable));
      scrollToFeedback();
      return;
    }
    final owner = widget.service as AutomationServiceDelegationService;
    final selected = ref.read(automationRunnersProvider).value?.runners.where((item) => item.id == runner).firstOrNull;
    final runtime = ref.read(criticalRuntimeEventsProvider), app = ref.read(appServicesProvider);
    final frame = runtime?.currentScope, native = frame?.scope;
    if (selected == null ||
        selected.readOnly ||
        selected.configuration?['kind'] != 'service_remote' ||
        selected.revision == null ||
        selected.revision! < 1 ||
        selected.configuration?['identity_id'] is! String ||
        native == null ||
        frame?.streamUnavailable != false ||
        frame?.unsupported != false ||
        native.profileId != widget.scope.profileId?.toString()) {
      setState(() => error = FormatException(context.l10n.automationServiceUnavailable));
      scrollToFeedback();
      return;
    }
    final scope = widget.scope,
        project = currentProject,
        epoch = frame!.epoch,
        attempt = _draftGeneration,
        router = ref.read(routerProvider),
        jobService = ref.read(automationJobServiceProvider),
        runnerService = ref.read(automationRunnerServiceProvider);
    final uri = router.routeInformationProvider.value.uri;
    final originalNative = ServiceDelegationScope(native.profileId, native.nonce);
    ServiceDelegationIntent? intent;
    if (!vaultEnabled &&
        deploymentAvailable &&
        sourceJob == null &&
        playbook != null &&
        selectedHosts.isNotEmpty &&
        project.revision != null) {
      final mode = runMode;
      if (mode == null) {
        revealMissingMode();
        return;
      }
      try {
        final values = jsonDecode(variables.text),
            seconds = int.tryParse(timeout.text),
            parallel = int.tryParse(forks.text);
        if (values is Map<String, dynamic> && seconds != null && parallel != null) {
          intent = ServiceDelegationIntent(
            scope: originalNative,
            runnerId: selected.id,
            identityId: selected.configuration!['identity_id'] as String,
            runnerRevision: selected.revision!,
            projectRevision: project.revision!,
            run: {
              'project_id': project.id, 'runner_id': selected.id,
              'playbook': playbook, 'host_ids': selectedHosts.toList()..sort(), 'mode': mode,
              'timeout_seconds': seconds, 'forks': parallel,
              if (deploymentContext?.policy != null)
                'deployment_environment': deploymentContext!.selection(deploymentEnvironmentId),
              // This is a separate service purpose, explicitly disclosed in its
              // own preview. The ordinary Run checkbox is not silently changed.
              'cancel_on_lock': false,
              'parameters': {
                'extra_vars': values,
                'tags': splitTags(tags.text),
                'skip_tags': splitTags(skipTags.text),
                'diff': diff,
              },
            },
          );
        }
      } on FormatException {
        /* Status/revocation needs no editable run intent. */
      }
    }
    final ids = {...selectedHosts, if (selected.configuration?['host_id'] case final String id) id};
    final capturedHosts = {
      for (final host in ref.read(hostsProvider).value ?? <Host>[])
        if (ids.contains(host.id.value)) host.id: host.updatedAt,
    };
    var retired = false, finished = false;
    final live = ValueNotifier<bool>(true);
    bool matches() =>
        current &&
        identical(widget.scope, scope) &&
        identical(currentProject, project) &&
        identical(widget.service, owner) &&
        _draftGeneration == attempt &&
        runner == selected.id &&
        identical(ref.read(appServicesProvider), app) &&
        identical(ref.read(automationJobServiceProvider), jobService) &&
        identical(ref.read(automationRunnerServiceProvider), runnerService) &&
        identical(ref.read(criticalRuntimeEventsProvider), runtime) &&
        runtime?.currentScope.epoch == epoch &&
        runtime?.currentScope.streamUnavailable == false &&
        native.same(runtime?.currentScope.scope) &&
        ref
                .read(automationRunnersProvider)
                .value
                ?.runners
                .where((item) => item.id == selected.id)
                .firstOrNull
                ?.revision ==
            selected.revision &&
        capturedHosts.entries.every(
          (entry) =>
              ref.read(hostsProvider).value?.where((host) => host.id == entry.key).firstOrNull?.updatedAt ==
              entry.value,
        ) &&
        identical(ref.read(routerProvider), router) &&
        uri.path == AppRoutes.automation &&
        router.routeInformationProvider.value.uri == uri;
    void retire() {
      if (retired || finished) return;
      retired = true;
      scheduleMicrotask(() {
        if (!finished) live.value = false;
      });
    }

    void observe() {
      if (!matches()) retire();
    }

    bool original() {
      observe();
      return !retired && !finished;
    }

    final retirement = retire;
    _retireServiceDelegation = retirement;
    final subscriptions = <ProviderSubscription<dynamic>>[
      ref.listenManual(appServicesProvider, (_, _) => observe()),
      ref.listenManual(automationJobServiceProvider, (_, _) => observe()),
      ref.listenManual(automationRunnerServiceProvider, (_, _) => observe()),
      ref.listenManual(automationScopeProvider, (_, _) => observe()),
      ref.listenManual(automationRunnersProvider, (_, _) => observe()),
      ref.listenManual(hostsProvider, (_, _) => observe()),
      ref.listenManual(criticalRuntimeEventsProvider, (_, _) => observe()),
    ];
    final notices = runtime?.watchRuntimeNotices().listen(
      (_) => observe(),
      onError: (Object _, StackTrace _) => retire(),
      onDone: retire,
    );
    router.routeInformationProvider.addListener(observe);
    for (final controller in [variables, tags, skipTags, timeout, forks]) {
      controller.addListener(observe);
    }
    setState(() => busy = true);
    try {
      if (!original()) return;
      final dispatched = await showGlassDialog<bool>(
        context,
        builder: (_) => DependencyOriginalGuard(
          original: live,
          builder: (_) => AutomationScopeGuard(
            scope: scope,
            builder: (dialogContext) => AutomationServiceDelegationDialog(
              onRunDispatched: widget.onAgentJobSubmitted == null
                  ? null
                  : (accepted) {
                      if (!original()) return;
                      ref.read(checkedServiceRunsProvider).remember(accepted);
                      ref.invalidate(automationRunHistoryProvider);
                      Navigator.pop(dialogContext, true);
                    },
              onRunUncertain: widget.onAgentJobSubmitted == null
                  ? null
                  : (accepted) {
                      if (!original()) return;
                      ref.read(checkedServiceRunsProvider).remember(accepted);
                      ref.invalidate(automationRunHistoryProvider);
                      Navigator.pop(dialogContext, true);
                    },
              onRunnerUpdated: (updated) {
                if (!current) return;
                ref.invalidate(automationRunnersProvider);
                setState(() {
                  runner = updated.id;
                  error = null;
                  runnerSettingsReturned = true;
                });
              },
              singleRun: !widget.scheduleOnly,
              service: owner,
              scope: originalNative,
              uiScope: scope,
              originalLive: live,
              intent: intent,
              runnerId: selected.id,
              runnerRevision: selected.revision!,
              runnerName: selected.name ?? selected.id,
              original: original,
            ),
          ),
        ),
      );
      if (dispatched == true && original()) widget.onAgentJobSubmitted?.call();
    } finally {
      finished = true;
      if (identical(_retireServiceDelegation, retirement)) _retireServiceDelegation = null;
      for (final subscription in subscriptions) {
        subscription.close();
      }
      await notices?.cancel();
      router.routeInformationProvider.removeListener(observe);
      for (final controller in [variables, tags, skipTags, timeout, forks]) {
        controller.removeListener(observe);
      }
      live.dispose();
      if (current) setState(() => busy = false);
    }
  }

  Future<void> restoreRunner(
    AutomationRunnerProfile selected,
    AutomationRunnerService service,
    int draft,
    AutomationRunnerLinkFailure failure,
  ) async {
    bool original() => sameRunnerAttempt(selected, service, draft);
    try {
      final result = await reconnectAutomationRunner(service, selected.id, failure, original);
      if (result != null && original()) {
        setState(() {
          error = null;
          runnerSettingsReturned = true;
        });
      }
    } catch (e) {
      if (original()) setState(() => error = e);
    }
  }

  Future<void> reconnectRunner() async {
    if (!current || busy) return;
    final selected = selectedRunner, service = ref.read(automationRunnerServiceProvider);
    final failure = AutomationRunnerLinkFailure.from(error);
    if (selected == null || service == null || failure == null) return;
    setState(() => busy = true);
    try {
      await restoreRunner(selected, service, _draftGeneration, failure);
    } finally {
      if (current) setState(() => busy = false);
    }
  }

  Future<void> configureRunner() async {
    if (busy || !current) return;
    final service = ref.read(automationRunnerServiceProvider);
    if (service == null) return;
    final catalog = ref.read(automationRunnersProvider).value;
    final selected = catalog?.readOnly == false
        ? catalog?.runners.where((item) => item.id == runner).firstOrNull
        : null;
    await showGlassDialog<void>(
      context,
      builder: (_) => AutomationScopeGuard(
        scope: widget.scope,
        builder: (_) => AutomationRunnersDialog(scope: widget.scope, service: service, initialRunner: selected),
      ),
    );
    if (!current) return;
    // A new validation always reconnects natively. Do not grant a review or
    // install anything on return; keep all unsaved composer inputs untouched.
    ref.invalidate(automationRunnersProvider);
    setState(() {
      error = null;
      runnerSettingsReturned = true;
    });
  }

  Future<void> confirm() async {
    if (busy || !current || (review?['validation'] as AutomationJson?)?['valid'] != true) return;
    if (review?['git_source'] is Map && diffReviewedDigest != (review?['revision'] as AutomationJson?)?['digest']) {
      return;
    }
    final selected = selectedRunner;
    final runnerService = ref.read(automationRunnerServiceProvider);
    final draft = _draftGeneration;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final expires = review?['expires_at'];
      if (expires is int && DateTime.now().millisecondsSinceEpoch ~/ 1000 >= expires) {
        await widget.service.discardReview(review!['review_id'] as String);
        if (!mounted || !current) return;
        throw FormatException(context.l10n.automationServiceReviewExpired);
      }
      if (!current) return;
      final AutomationJson job;
      if (productionReview) {
        final challenge = AutomationOwnerConfirmation.fromReview(review!);
        if (challenge == null || widget.service is! AutomationProductionOwnerService) {
          throw const AppException(AppErrorCode.unsupported, 'production_owner_confirmation_unavailable');
        }
        final result = await confirmProductionOwner(widget.service as AutomationProductionOwnerService, challenge);
        if (result == null) {
          if (current && challenge.expired(DateTime.now().toUtc())) {
            throw const AppException(AppErrorCode.requestExpired, 'production_owner_review_expired');
          }
          return;
        }
        final failure = result.error;
        if (failure is Exception) throw failure;
        if (failure is Error) throw failure;
        if (failure != null) {
          throw const AppException(AppErrorCode.internal, 'production_owner_confirmation_failed');
        }
        job = result.job!;
      } else {
        job = await widget.service.confirmRun(review!['review_id'] as String);
      }
      confirmed = true;
      if (!mounted) return;
      if (current) {
        if (review?['parameters'] case final AutomationJson parameters when review?['mode'] == 'check') {
          widget.onCheckSubmitted?.call(job['job_id'] as String, {
            for (final name in ['extra_vars', 'tags', 'skip_tags', 'diff']) name: parameters[name],
            if (preparedEnvironment case final environment?) 'deploymentEnvironmentId': environment.id,
            'needsCredentials':
                vaultEnabled ||
                parameters['vault'] != null ||
                review?['one_shot_become'] == true ||
                review?['deployment_environment'] != null,
          });
        }
        if (widget.embedded) {
          widget.onSubmitted?.call(job['job_id'] as String);
        } else {
          Navigator.pop(context, job['job_id'] as String);
        }
      }
    } catch (e) {
      if (current) {
        final failure = AutomationRunnerLinkFailure.from(e);
        setState(() {
          error = e;
          checkJobStatus = failure == AutomationRunnerLinkFailure.unavailable;
          review = null;
          diffReviewedDigest = null;
          reviewChanged = false;
        });
        // A confirmation can already have reached the Runner. Only restore the connection;
        // a new validation and explicit approval are required before another submission.
        if (selected != null &&
            selected.configuration?['kind'] == 'local' &&
            runnerService != null &&
            failure != null) {
          await restoreRunner(selected, runnerService, draft, failure);
        }
        if (current) scrollToFeedback();
      }
    } finally {
      if (current) setState(() => busy = false);
    }
  }

  Future<AutomationOwnerConfirmationResult?> confirmProductionOwner(
    AutomationProductionOwnerService service,
    AutomationOwnerConfirmation challenge,
  ) async {
    final originalReview = review, app = ref.read(appServicesProvider);
    final jobService = ref.read(automationJobServiceProvider), runtime = ref.read(criticalRuntimeEventsProvider);
    final epoch = runtime?.currentScope.epoch, router = ref.read(routerProvider);
    final uri = router.routeInformationProvider.value.uri;
    final live = ValueNotifier<bool>(true);
    var retired = false, finished = false;
    bool matches() =>
        current &&
        identical(review, originalReview) &&
        identical(ref.read(appServicesProvider), app) &&
        identical(ref.read(automationJobServiceProvider), jobService) &&
        identical(ref.read(criticalRuntimeEventsProvider), runtime) &&
        runtime?.currentScope.epoch == epoch &&
        runtime?.currentScope.streamUnavailable != true &&
        identical(ref.read(routerProvider), router) &&
        uri.path == AppRoutes.automation &&
        router.routeInformationProvider.value.uri == uri;
    void retire() {
      if (retired || finished) return;
      retired = true;
      scheduleMicrotask(() {
        if (!finished) live.value = false;
      });
    }

    final retirement = retire;
    _retireOwnerConfirmation = retirement;
    bool original() {
      if (!matches()) retire();
      return !retired && !finished;
    }

    void observe() {
      if (!matches()) retire();
    }

    final subscriptions = <ProviderSubscription<dynamic>>[
      ref.listenManual(appServicesProvider, (_, _) => observe()),
      ref.listenManual(automationJobServiceProvider, (_, _) => observe()),
      ref.listenManual(automationScopeProvider, (_, _) => observe()),
      ref.listenManual(criticalRuntimeEventsProvider, (_, _) => observe()),
    ];
    final notices = runtime?.watchRuntimeNotices().listen(
      (_) => observe(),
      onError: (Object _, StackTrace _) => retire(),
      onDone: retire,
    );
    router.routeInformationProvider.addListener(observe);
    try {
      if (!original()) return null;
      return await showGlassDialog<AutomationOwnerConfirmationResult>(
        context,
        builder: (_) => DependencyOriginalGuard(
          original: live,
          builder: (_) => AutomationScopeGuard(
            scope: widget.scope,
            builder: (_) =>
                AutomationOwnerConfirmationDialog(service: service, challenge: challenge, original: original),
          ),
        ),
      );
    } finally {
      finished = true;
      if (identical(_retireOwnerConfirmation, retirement)) _retireOwnerConfirmation = null;
      for (final subscription in subscriptions) {
        subscription.close();
      }
      await notices?.cancel();
      router.routeInformationProvider.removeListener(observe);
      live.dispose();
    }
  }

  Future<void> editReview() async {
    if (busy || !current || review == null) return;
    final id = review!['review_id'] as String;
    setState(() {
      review = null;
      diffReviewedDigest = null;
      error = null;
      reviewChanged = true;
      busy = true;
    });
    try {
      await widget.service.discardReview(id);
    } catch (e) {
      if (current) setState(() => error = e);
    } finally {
      if (current) setState(() => busy = false);
    }
  }

  Future<void> reviewDiff() async {
    if (busy || widget.service is! AutomationDiffService) return;
    final digest = (review?['revision'] as AutomationJson?)?['digest'] as String?;
    if (digest == null) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => AutomationScopeGuard(
        scope: widget.scope,
        builder: (_) => AutomationDiffDialog(
          scope: widget.scope,
          service: widget.service as AutomationDiffService,
          projectId: widget.project.id,
          digest: digest,
        ),
      ),
    );
    if (current && accepted == true) setState(() => diffReviewedDigest = digest);
  }

  Widget compactFields(List<Widget> fields) => LayoutBuilder(
    builder: (context, box) {
      const gap = 8.0;
      final minWidth = 216 * MediaQuery.textScalerOf(context).scale(14) / 14;
      final columns = ((box.maxWidth + gap) / (minWidth + gap)).floor().clamp(1, fields.length);
      final available = (box.maxWidth - (columns - 1) * gap) / columns;
      final width = columns == 1 ? available : math.min(320.0, available);
      return Wrap(
        spacing: gap,
        runSpacing: 10,
        children: [for (final field in fields) SizedBox(width: width, child: field)],
      );
    },
  );

  Widget field(String label, TextEditingController controller, {bool multiline = false}) => TextField(
    controller: controller,
    minLines: multiline ? 3 : 1,
    maxLines: multiline ? 6 : 1,
    decoration: InputDecoration(labelText: label),
    autocorrect: false,
    enableSuggestions: false,
  );
  Widget optionRow({required String label, required bool value, required ValueChanged<bool?>? onChanged}) => Material(
    color: Theme.of(context).colorScheme.surfaceContainerHigh,
    borderRadius: BorderRadius.circular(8),
    clipBehavior: Clip.antiAlias,
    child: CheckboxListTile(
      value: value,
      title: Text(label),
      dense: true,
      contentPadding: const EdgeInsetsDirectional.only(start: 12, end: 8),
      onChanged: onChanged,
    ),
  );

  Widget fact(String label, Object? value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: Theme.of(context).textTheme.labelMedium),
        SelectableText('$value'),
      ],
    ),
  );
  Widget validationCheck(AutomationJson check) {
    final l = context.l10n;
    final output = check['output'] as String? ?? '';
    final failed =
        check['exit_code'] != 0 ||
        check['cancelled'] == true ||
        check['timed_out'] == true ||
        check['truncated'] == true;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: ContentSurface(
        key: ValueKey('automation-validation-check-${check['name']}'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text /* l10n-ignore: validation check identity and exit code */ (
              // l10n-ignore: native validation check identity and exit code
              '${check['name']} · ${check['exit_code']}',
              style: TextStyle(color: failed ? Theme.of(context).colorScheme.error : null),
            ),
            if (check['timed_out'] == true) Text(l.automationValidationTimedOut),
            if (check['cancelled'] == true) Text(l.automationStateCancelled),
            if (check['truncated'] == true) Text(l.automationOutputLimited),
            const SizedBox(height: 8),
            if (output.isEmpty)
              Text(l.automationValidationNoOutput)
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: SingleChildScrollView(child: SelectableText(output)),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final runners = ref.watch(automationRunnersProvider);
    final hosts = ref.watch(hostsProvider);
    final folders = ref.watch(groupsProvider);
    final jumpProfiles = ref.watch(jumpProfilesProvider);
    final serviceRunner = runners.value?.runners.where((item) => item.id == runner).firstOrNull;
    final serviceSelected = serviceRunner?.configuration?['kind'] == 'service_remote';
    final visibleRunners = (runners.value?.runners ?? <AutomationRunnerProfile>[]).where(
      (item) => !item.readOnly && (!widget.scheduleOnly || item.configuration?['kind'] == 'service_remote'),
    );
    final mobileRunnerMissing = AppPlatform.isMobile && runners.hasValue && visibleRunners.isEmpty;
    final checked = review;
    final validation = checked?['validation'] as AutomationJson?;
    final capturedRevision = checked?['revision'] as AutomationJson?;
    final boundAliases = <String, String>{
      for (final entry in (inventoryConfiguration?['bindings'] as AutomationJson? ?? {}).entries)
        (entry.value as AutomationJson)['host_id'] as String: entry.key,
    };
    final externalOnly = inventoryConfiguration?['mode'] == 'external_only';
    final allowedTargets = (sourceJob?['host_ids'] as List?)?.toSet();
    final inventoryHosts = [
      for (final host in hosts.value ?? <Host>[])
        if (host.protocol == HostProtocol.ssh &&
            !inventoryLoading &&
            inventoryError == null &&
            (boundAliases.containsKey(host.id.value) ||
                !externalOnly && (inventorySavedHosts == null || inventorySavedHosts!.contains(host.id.value))) &&
            (allowedTargets == null || allowedTargets.contains(host.id.value)))
          host,
    ];
    final profileHosts = deploymentContext?.policy?.environments
        .where((env) => env.id == deploymentEnvironmentId)
        .firstOrNull
        ?.references
        .map((ref) => ref.hostId)
        .toSet();
    final eligible = profileHosts == null
        ? inventoryHosts
        : inventoryHosts.where((host) => profileHosts.contains(host.id.value)).toList();
    if (prepareCheckedOnOpen &&
        deploymentAvailable &&
        !inventoryLoading &&
        inventoryError == null &&
        runners.hasValue &&
        hosts.hasValue) {
      prepareCheckedOnOpen = false;
      final available = eligible.map((host) => host.id.value).toSet();
      if (serviceRunner != null &&
          !serviceRunner.readOnly &&
          !serviceSelected &&
          selectedHosts.isNotEmpty &&
          available.containsAll(selectedHosts)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (current && !busy && runMode == 'apply' && review == null) unawaited(validate());
        });
      }
    }
    return PopScope(
      canPop: widget.embedded || !busy,
      child: AutomationWorkspacePanel(
        embedded: widget.embedded,
        title: Text(checked == null ? l.automationRunSetup : l.automationReview),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: ListView(
                key: const ValueKey('automation-run-scroll'),
                controller: formScroll,
                children: [
                  if (busy) const LinearProgressIndicator(),
                  if (error != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: InfoBanner(
                        tone: BannerTone.danger,
                        message: error is AutomationRunnerUpdateRequired
                            ? l.automationRunnerUpdateForInputs
                            : error is FormatException
                            ? (error as FormatException).message
                            : errorMessage(l, error!),
                      ),
                    ),
                  if (AutomationRunnerLinkFailure.from(error) != null)
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton.icon(
                        onPressed: busy ? null : reconnectRunner,
                        icon: const Icon(Icons.refresh),
                        label: Text(l.terminalReconnect),
                      ),
                    ),
                  if (reviewChanged)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: InfoBanner(tone: BannerTone.warning, message: l.automationReviewChanged),
                    ),
                  if (checkJobStatus)
                    Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(l.automationRunnerCheckJobStatus))
                  else if (runnerSettingsReturned)
                    Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(l.automationRunnerRevalidate)),
                  if (widget.retryOf case final previous?) ...[
                    if (checked != null) InfoBanner(tone: BannerTone.warning, message: l.automationRepairPriorChanges),
                    ExpansionTile(
                      key: const ValueKey('automation-retry-prior-results'),
                      initiallyExpanded: false,
                      title: Text(l.automationRepairPriorResults),
                      children: [
                        AutomationJobResult(job: previous),
                        if (widget.service is AutomationEventService)
                          AutomationTaskResults(
                            service: widget.service as AutomationEventService,
                            job: previous,
                            scopeIdentity: widget.scope,
                            isCurrent: () => current,
                            active: !busy,
                          ),
                      ],
                    ),
                  ],
                  if (checked == null)
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(widget.project.name ?? widget.project.id),
                        if (widget.checkedJob != null &&
                            (widget.checkedParameters == null || widget.checkedParameters?['needsCredentials'] == true))
                          Text(l.automationCheckedSettingsHint),
                        if (widget.retryOf case final previous?) ...[
                          const SizedBox(height: 8),
                          Text(l.automationRetryWarning),
                          fact(l.automationRetryOrigin, previous['job_id']),
                        ],
                        const SizedBox(height: 12),
                        compactFields([
                          GlassDropdownField<String?>(
                            key: const ValueKey('automation-run-runner'),
                            value: runner,
                            label: l.automationDependencyRunner,
                            onChanged: busy ? null : (value) => setState(() => runner = value),
                            items: [
                              GlassSelectItem(value: null, label: l.automationChooseRunner),
                              for (final item in visibleRunners)
                                GlassSelectItem(
                                  key: ValueKey('automation-run-runner-option-${item.id}'),
                                  value: item.id,
                                  label: item.name ?? item.id,
                                ),
                            ],
                          ),
                          GlassDropdownField<String?>(
                            key: const ValueKey('automation-run-playbook'),
                            value: playbook,
                            label: l.automationPlaybook,
                            onChanged: busy ? null : (value) => setState(() => playbook = value),
                            items: [
                              GlassSelectItem(value: null, label: l.automationPlaybook),
                              for (final path in widget.playbooks) GlassSelectItem(value: path, label: path),
                            ],
                          ),
                        ]),
                        if (ref.watch(automationRunnerServiceProvider) != null)
                          Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: TextButton.icon(
                              key: const ValueKey('automation-configure-runner'),
                              onPressed: busy ? null : configureRunner,
                              icon: const Icon(Icons.settings_ethernet),
                              label: Text(l.automationConfigureRunner),
                            ),
                          ),
                        if (runners.hasError) Text(errorMessage(l, runners.error!)),
                        if (widget.scheduleOnly && !runners.isLoading && visibleRunners.isEmpty)
                          InfoBanner(tone: BannerTone.info, message: l.automationSchedulesRunnerRequired),
                        if (mobileRunnerMissing) ...[
                          if (!widget.scheduleOnly)
                            InfoBanner(tone: BannerTone.info, message: l.automationMobileRunnerRequired),
                          if (ref.watch(automationRunnerServiceProvider) != null)
                            Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: TextButton.icon(
                                key: const ValueKey('automation-add-mobile-runner'),
                                onPressed: busy ? null : configureRunner,
                                icon: const Icon(Icons.settings_ethernet),
                                label: Text(l.automationConfigureRunner),
                              ),
                            ),
                        ],
                        if (serviceSelected) ...[
                          const SizedBox(height: 12),
                          InfoBanner(
                            tone: BannerTone.info,
                            message: widget.service is AutomationServiceDelegationService
                                ? (widget.scheduleOnly ? l.automationServiceUseDelegation : l.automationBackgroundHint)
                                : l.automationServiceUnavailable,
                          ),
                        ],
                        const SizedBox(height: 12),
                        if (widget.service case final AutomationProjectCredentialsService credentials)
                          AutomationDeploymentEnvironmentSelection(
                            key: ValueKey((currentProject.id, currentProject.revision)),
                            scope: widget.scope,
                            project: currentProject,
                            service: credentials,
                            initialEnvironmentId: deploymentEnvironmentId,
                            busy:
                                busy ||
                                inventoryLoading ||
                                !hosts.hasValue ||
                                !folders.hasValue ||
                                !jumpProfiles.hasValue,
                            onChanged: (ready, context, id, original) {
                              final nextDigest = context == null
                                  ? null
                                  : jsonEncode(context.saveRequest(context.policy));
                              final changed =
                                  (ready && deploymentEnvironmentId != id) ||
                                  (nextDigest != null && nextDigest != deploymentContextDigest);
                              setState(() {
                                if (ready && id != deploymentEnvironmentId) {
                                  targetQuery = '';
                                  targetLimit = 48;
                                  final allowed = inventoryHosts.map((host) => host.id.value).toSet();
                                  if (deploymentEnvironmentId == null) {
                                    hostCardTargets
                                      ..clear()
                                      ..addAll(selectedHosts);
                                  }
                                  final environment = context?.policy?.environments
                                      .where((env) => env.id == id)
                                      .firstOrNull;
                                  Iterable<String> targets = hostCardTargets;
                                  if (environment != null) {
                                    targets = sourceJob != null
                                        ? environment.references.map((ref) => ref.hostId)
                                        : environment.initialTargets(
                                            EffectiveConfigResolver(
                                              hosts: hosts.requireValue,
                                              groups: folders.requireValue,
                                              credentials: const [],
                                              jumpProfiles: jumpProfiles.requireValue,
                                            ),
                                          );
                                  }
                                  selectedHosts
                                    ..clear()
                                    ..addAll(targets.where(allowed.contains));
                                }
                                deploymentReady = ready;
                                deploymentContext = context;
                                if (nextDigest != null) deploymentContextDigest = nextDigest;
                                if (ready) deploymentEnvironmentId = id;
                                deploymentCurrent = original;
                                if (changed) _draftGeneration++;
                              });
                            },
                          ),
                        const SizedBox(height: 10),
                        ContentSurface(
                          kind: ContentSurfaceKind.inset,
                          padding: const EdgeInsets.all(10),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              LayoutBuilder(
                                builder: (context, box) {
                                  final groups = folders.value ?? const <Group>[];
                                  final byGroup = <String, List<Host>>{};
                                  final parents = {for (final group in groups) group.id: group.parentId};
                                  for (final host in eligible) {
                                    var id = host.groupId;
                                    final seen = <ObjectId>{};
                                    while (id != null && seen.add(id)) {
                                      (byGroup[id.value] ??= []).add(host);
                                      id = parents[id];
                                    }
                                  }
                                  final matches = eligible
                                      .where(
                                        (h) => [
                                          h.name,
                                          h.address,
                                          boundAliases[h.id.value] ?? '',
                                        ].any((v) => v.toLowerCase().contains(targetQuery)),
                                      )
                                      .toList();
                                  final columns = (box.maxWidth / 225).floor().clamp(1, 6);
                                  final width = (box.maxWidth - (columns - 1) * 6) / columns;
                                  final actions = <Widget>[
                                    if (widget.service is AutomationSourceInventoryService &&
                                        sourceJob == null &&
                                        !currentProject.readOnly)
                                      GlassButton(
                                        key: const ValueKey('automation-run-inventory-file'),
                                        onPressed: busy || inventoryLoading ? null : chooseInventoryFile,
                                        icon: Icons.folder_open,
                                        label: l.automationInventoryFileTargets,
                                      ),
                                    if (byGroup.isNotEmpty)
                                      SizedBox(
                                        width: box.maxWidth.clamp(0.0, 220.0),
                                        child: GlassSelect<String?>(
                                          key: const ValueKey('automation-run-folder'),
                                          value: null,
                                          expand: true,
                                          semanticLabel: l.automationInventoryFolder,
                                          items: [
                                            GlassSelectItem(value: null, label: l.automationInventoryFolder),
                                            for (final g in groups)
                                              if (byGroup.containsKey(g.id.value))
                                                GlassSelectItem(value: g.id.value, label: g.name),
                                          ],
                                          onChanged: busy
                                              ? null
                                              : (id) {
                                                  if (id == null) return;
                                                  setState(() {
                                                    selectedHosts.addAll(byGroup[id]!.map((h) => h.id.value));
                                                    _draftGeneration++;
                                                  });
                                                },
                                        ),
                                      ),
                                    if (eligible.length > 8)
                                      SizedBox(
                                        width: box.maxWidth.clamp(0.0, 220.0),
                                        child: TextField(
                                          decoration: InputDecoration(
                                            isDense: true,
                                            hintText: l.hostPickerSearchHint,
                                            prefixIcon: const Icon(Icons.search, size: 16),
                                          ),
                                          onChanged: (value) => setState(() {
                                            targetQuery = value.trim().toLowerCase();
                                            targetLimit = 48;
                                          }),
                                        ),
                                      ),
                                  ];
                                  final sources = (inventoryConfiguration?['sources'] as List<Object?>? ?? const [])
                                      .whereType<AutomationJson>()
                                      .map((source) => source['path'])
                                      .whereType<String>();
                                  final description = [
                                    if (inventoryConfiguration != null)
                                      externalOnly ? l.automationInventoryExternalOnly : l.automationInventoryMixed,
                                    ...sources,
                                  ].join(' · ');
                                  return Column(
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    children: [
                                      OverflowBar(
                                        alignment: MainAxisAlignment.spaceBetween,
                                        overflowAlignment: OverflowBarAlignment.start,
                                        spacing: 12,
                                        overflowSpacing: 6,
                                        children: [
                                          ConstrainedBox(
                                            constraints: BoxConstraints(maxWidth: math.min(320, box.maxWidth)),
                                            child: Column(
                                              key: const ValueKey('automation-targets-heading'),
                                              crossAxisAlignment: CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  '${l.automationTargets} (${selectedHosts.length})',
                                                  style: Theme.of(context).textTheme.titleSmall,
                                                ),
                                                if (description.isNotEmpty)
                                                  Tooltip(
                                                    message: description,
                                                    child: Text(
                                                      description,
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: Theme.of(context).textTheme.bodySmall,
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ),
                                          if (actions.isNotEmpty)
                                            Wrap(
                                              spacing: 8,
                                              runSpacing: 6,
                                              crossAxisAlignment: WrapCrossAlignment.center,
                                              children: actions,
                                            ),
                                        ],
                                      ),
                                      if (inventoryLoading) const LinearProgressIndicator(),
                                      if (inventoryError != null)
                                        Text(
                                          inventoryError is FormatException
                                              ? (inventoryError as FormatException).message
                                              : errorMessage(l, inventoryError!),
                                        ),
                                      if (hosts.isLoading) const LinearProgressIndicator(),
                                      if (hosts.hasError) Text(errorMessage(l, hosts.error!)),
                                      if (profileHosts != null &&
                                          hosts.hasValue &&
                                          !inventoryLoading &&
                                          inventoryError == null &&
                                          eligible.isEmpty)
                                        Text(l.automationProfileNoTarget),
                                      if (selectedHosts.length > 32) Text(l.automationRunLimits),
                                      const SizedBox(height: 6),
                                      Wrap(
                                        key: const ValueKey('automation-run-targets'),
                                        spacing: 6,
                                        runSpacing: 6,
                                        children: [
                                          for (final host in matches.take(targetLimit))
                                            SizedBox(
                                              width: width,
                                              child: CheckboxListTile(
                                                key: ValueKey('automation-target-${host.id}'),
                                                dense: true,
                                                visualDensity: VisualDensity.compact,
                                                contentPadding: const EdgeInsetsDirectional.only(start: 4, end: 6),
                                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                                                tileColor: Theme.of(context).colorScheme.surfaceContainerHigh,
                                                selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
                                                selected: selectedHosts.contains(host.id.value),
                                                value: selectedHosts.contains(host.id.value),
                                                title: Text(
                                                  boundAliases.containsKey(host.id.value)
                                                      ? '${boundAliases[host.id.value]} · ${host.name}'
                                                      : host.name,
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                ),
                                                subtitle: Text(
                                                  host.address,
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                ),
                                                secondary: IconButton(
                                                  key: ValueKey('automation-target-settings-${host.id.value}'),
                                                  tooltip: l.automationTargetSettings,
                                                  icon: const Icon(Icons.tune_outlined),
                                                  onPressed: busy ? null : () => targetSettings(host),
                                                ),
                                                onChanged: busy
                                                    ? null
                                                    : (value) => setState(() {
                                                        _draftGeneration++;
                                                        if (value == true) {
                                                          selectedHosts.add(host.id.value);
                                                        } else {
                                                          selectedHosts.remove(host.id.value);
                                                        }
                                                      }),
                                              ),
                                            ),
                                        ],
                                      ),
                                      if (matches.isEmpty &&
                                          !hosts.isLoading &&
                                          !inventoryLoading &&
                                          inventoryError == null)
                                        Text(
                                          targetQuery.isEmpty
                                              ? l.automationInventoryExportNoHosts
                                              : l.automationLibraryNoMatches,
                                        ),
                                      if (matches.length > targetLimit)
                                        TextButton(
                                          onPressed: () => setState(() => targetLimit += 48),
                                          child: Text(l.automationMoreHosts),
                                        ),
                                    ],
                                  );
                                },
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                        const Divider(key: ValueKey('automation-run-parameters-divider')),
                        const SizedBox(height: 12),
                        compactFields([
                          GlassDropdownField<String>(
                            key: const ValueKey('automation-run-mode'),
                            value: runMode,
                            focusNode: modeFocus,
                            label: l.automationRunModeLabel,
                            hint: l.automationChooseRunMode,
                            forceErrorText: showModeError ? l.automationRunModeRequired : null,
                            onChanged: busy
                                ? null
                                : (value) => setState(() {
                                    runMode = value;
                                    showModeError = false;
                                    _draftGeneration++;
                                  }),
                            items: [
                              GlassSelectItem(
                                key: const ValueKey('automation-mode-check'),
                                value: 'check',
                                label: l.automationCheckMode,
                              ),
                              GlassSelectItem(
                                key: const ValueKey('automation-mode-apply'),
                                value: 'apply',
                                label: l.automationApplyMode,
                              ),
                            ],
                          ),
                          field(l.automationTimeout, timeout),
                          field(l.automationForks, forks),
                        ]),
                        if (runMode == 'check') ...[const SizedBox(height: 8), Text(l.automationCheckWarning)],
                        const SizedBox(height: 12),
                        compactFields([field(l.automationTags, tags), field(l.automationSkipTags, skipTags)]),
                        const SizedBox(height: 12),
                        field(l.automationVariables, variables, multiline: true),
                        const SizedBox(height: 12),
                        if (!widget.scheduleOnly && widget.service is AutomationVaultSelectionService)
                          AutomationVaultSelection(
                            scope: widget.scope,
                            projectId: widget.project.id,
                            service: widget.service as AutomationVaultSelectionService,
                            busy: busy || launchPasswords?.hasVault == true,
                            manualPassword: widget.service is AutomationRunSecretService ? manualVaultPassword : null,
                            onManualChanged: () => setState(() {
                              if (hasManualVaultPassword) cancelOnLock = true;
                              _draftGeneration++;
                            }),
                            onChanged: (enabled, selected) => setState(() {
                              vaultEnabled = enabled;
                              vaultSelection = selected;
                              _draftGeneration++;
                              if (enabled) diff = false;
                            }),
                          ),
                        if (!widget.scheduleOnly && widget.service is AutomationRunSecretService) ...[
                          const SizedBox(height: 8),
                          OutlinedButton.icon(
                            key: const ValueKey('automation-run-passwords'),
                            onPressed: busy || serviceSelected ? null : passwordsForLaunch,
                            icon: const Icon(Icons.password),
                            label: Text(l.automationRunPasswords),
                          ),
                          if (launchPasswords?.hasAny == true) Text(l.automationRunPasswordsConfigured),
                        ],
                        const SizedBox(height: 8),
                        if (!widget.scheduleOnly && !serviceSelected) ...[
                          optionRow(
                            value: cancelOnLock,
                            label: l.automationCancelOnLock,
                            onChanged: busy || hasLaunchPasswords
                                ? null
                                : (value) => setState(() => cancelOnLock = value ?? true),
                          ),
                          const SizedBox(height: 6),
                        ],
                        optionRow(
                          value: diff,
                          label: l.automationDiff,
                          onChanged: busy || vaultEnabled || launchPasswords?.hasVault == true
                              ? null
                              : (value) => setState(() => diff = value ?? false),
                        ),
                      ],
                    )
                  else ...[
                    Text(l.automationReviewHint),
                    if (validation?['valid'] != true)
                      Text(l.automationValidationFailed, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                    if (validation?['valid'] != true)
                      for (final check in (validation?['checks'] as List? ?? []).cast<AutomationJson>())
                        validationCheck(check),
                    if (preparedEnvironment case final DeploymentEnvironment environment) ...[
                      Text('${l.automationDeploymentTitle}: ${environment.name}'),
                      Text(
                        environment.production
                            ? l.automationDeploymentProduction
                            : l.automationDeploymentProductionHint,
                      ),
                      ExpansionTile(
                        title: Text(l.automationDeploymentFrozenReferences),
                        children: [
                          for (final reference in environment.references)
                            SelectableText('${reference.hostId} → ${reference.credentialId}'),
                        ],
                      ),
                    ],
                    const SizedBox(height: 12),
                    AutomationReviewCards(
                      review: checked,
                      fromSuccessfulCheck: widget.checkedJob != null,
                      runnerName:
                          runners.value?.runners.where((r) => r.id == checked['runner_id']).firstOrNull?.name ??
                          '${checked['runner_id']}',
                      diffReviewed: diffReviewedDigest == capturedRevision?['digest'],
                      onDiff: busy || widget.service is! AutomationDiffService ? null : reviewDiff,
                    ),
                    const SizedBox(height: 12),
                    ExpansionTile(
                      key: const ValueKey('automation-review-technical'),
                      title: Text(l.automationReviewDetails),
                      children: [
                        fact(l.automationEnvironment, validation?['environment_digest']),
                        if (checked['git_source'] case final AutomationJson source)
                          fact(l.automationGitReference, '${source['reference']} · ${source['commit']}'),
                        if (checked['retry_origin'] case final AutomationJson previous when widget.checkedJob == null)
                          fact(l.automationRetryOrigin, previous['job_id']),
                      ],
                    ),
                    ExpansionTile(
                      key: const ValueKey('automation-review-variables'),
                      title: Text(l.automationShowVariables),
                      children: [AutomationReviewVariables(parameters: checked['parameters'])],
                    ),
                    if (validation?['valid'] == true)
                      for (final check in (validation?['checks'] as List? ?? []).cast<AutomationJson>())
                        validationCheck(check),
                  ],
                ],
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: busy
                ? null
                : () {
                    if (widget.embedded) {
                      widget.onClose?.call();
                    } else {
                      Navigator.pop(context);
                    }
                  },
            child: Text(l.commonCancel),
          ),
          if (checked != null)
            TextButton(
              key: const ValueKey('automation-review-edit'),
              onPressed: busy ? null : editReview,
              child: Text(l.commonBack),
            ),
          if (checked == null && (serviceSelected || widget.scheduleOnly))
            FilledButton(
              key: const ValueKey('automation-service-open'),
              onPressed: busy || !serviceSelected || widget.service is! AutomationServiceDelegationService
                  ? null
                  : openServiceDelegation,
              child: Text(widget.scheduleOnly ? l.automationSchedulesConfigure : l.automationBackgroundRun),
            ),
          if (checked == null && !widget.scheduleOnly && !serviceSelected)
            FilledButton(
              key: const ValueKey('automation-validate-run'),
              onPressed:
                  busy ||
                      !deploymentAvailable ||
                      inventoryLoading ||
                      inventoryError != null ||
                      needsVaultPassword ||
                      mobileRunnerMissing
                  ? null
                  : validate,
              child: Text(l.automationValidate),
            ),
          if (checked != null && validation?['valid'] == true)
            FilledButton(
              key: const ValueKey('automation-confirm-run'),
              onPressed: busy || checked['git_source'] is Map && diffReviewedDigest != capturedRevision?['digest']
                  ? null
                  : confirm,
              child: Text(productionReview ? l.automationOwnerReviewConfirm : l.automationConfirm),
            ),
        ],
      ),
    );
  }
}
