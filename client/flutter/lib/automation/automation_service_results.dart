import 'dart:convert';

import 'package:consolecrypt/automation/automation_service.dart';
import 'package:consolecrypt/automation/automation_service_delegation.dart';

Never _bad() => throw const FormatException('Service results unavailable or changed');
final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
final _digest = RegExp(r'^[0-9a-f]{64}$');
String _id(Object? value) =>
    value is String && _uuid.hasMatch(value) && value != '00000000-0000-0000-0000-000000000000' ? value : _bad();
String _sha(Object? value) => value is String && _digest.hasMatch(value) ? value : _bad();
Map<String, dynamic> _closed(Object? value, Set<String> keys) =>
    value is Map<String, dynamic> && value.length == keys.length && value.keys.every(keys.contains) ? value : _bad();
String _choice(Object? value, Set<String> values) => value is String && values.contains(value) ? value : _bad();
bool? _flag(Object? value) => value == null || value is bool ? value as bool? : _bad();
DateTime _utc(Object? value, {bool slot = false}) {
  if (value is! String || value.length > 64) _bad();
  final pattern = slot
      ? RegExp(r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})$')
      : RegExp(r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d{1,9})?Z$');
  final m = pattern.firstMatch(value);
  final parsed = DateTime.tryParse(slot ? '$value:00Z' : value);
  if (m == null ||
      parsed == null ||
      !parsed.isUtc ||
      parsed.year != int.parse(m[1]!) ||
      parsed.month != int.parse(m[2]!) ||
      parsed.day != int.parse(m[3]!) ||
      parsed.hour != int.parse(m[4]!) ||
      parsed.minute != int.parse(m[5]!) ||
      (!slot && parsed.second != int.parse(m[6]!))) {
    _bad();
  }
  return parsed;
}

/// Native verified terminal metadata and bounded masked Ansible presentation output.
final class ServiceRecordedEvent {
  ServiceRecordedEvent._(Map<String, dynamic> value)
    : sequence = value['sequence'] as int,
      kind = _choice(value['kind'], const {
        'playbook_on_play_start',
        'playbook_on_task_start',
        'runner_on_ok',
        'runner_on_failed',
        'runner_on_unreachable',
        'runner_on_skipped',
        'playbook_on_stats',
        'runner_summary',
        'worker_error',
      }),
      task = value.containsKey('task') ? _text(value['task']) : null,
      play = value.containsKey('play') ? _text(value['play']) : null,
      host = value.containsKey('host') ? _text(value['host']) : null,
      output = value.containsKey('output') ? _output(value['output']) : null,
      changed = value.containsKey('changed')
          ? value['changed'] is bool
                ? value['changed'] as bool
                : _bad()
          : null;

  final int sequence;
  final String kind;
  final String? task, play, host, output;
  final bool? changed;

  static String _text(Object? value) =>
      value is String && value.isNotEmpty && value.length <= 512 && !value.runes.any((r) => r < 32 || r == 127)
      ? value
      : _bad();

  static String _output(Object? value) =>
      value is String &&
          value.isNotEmpty &&
          value.length <= 4096 &&
          !value.runes.any(
            (r) =>
                (r < 32 && r != 10 && r != 9) ||
                r == 127 ||
                (r >= 0x202a && r <= 0x202e) ||
                (r >= 0x2066 && r <= 0x2069),
          )
      ? value
      : _bad();

  static ServiceRecordedEvent parse(Object? item) {
    final value = _closed(item, {
      'sequence',
      'kind',
      for (final key in const ['task', 'play', 'host', 'changed', 'output'])
        if (item is Map && item.containsKey(key)) key,
    });
    final sequence = value['sequence'];
    if (sequence is! int || sequence <= 0 || sequence > 0xffffffff) _bad();
    final event = ServiceRecordedEvent._(value);
    final valid = switch (event.kind) {
      'playbook_on_play_start' => event.task == null && event.host == null && event.changed == null,
      'playbook_on_task_start' => event.play == null && event.host == null && event.changed == null,
      'runner_on_ok' => event.play == null,
      'runner_on_failed' ||
      'runner_on_unreachable' ||
      'runner_on_skipped' => event.play == null && event.changed == null,
      _ => event.task == null && event.play == null && event.host == null && event.changed == null,
    };
    if (!valid) _bad();
    return event;
  }
}

final class ServiceRecordedJob {
  ServiceRecordedJob._(Map<String, dynamic> raw)
    : events = _events(raw['events']),
      recap = _recap(raw['recap']),
      hostRecap = _hostRecap(raw['recap']),
      jobId = _id(raw['jobId']),
      manifestDigest = _sha(raw['manifestDigest']),
      scheduleId = _id(raw['scheduleId']),
      localSlot = raw['localSlot'] as String,
      dueUtc = DateTime.fromMillisecondsSinceEpoch((raw['dueUtc'] as int) * 1000, isUtc: true),
      state = _choice(raw['state'], _states),
      runnerState = _choice(raw['runnerState'], _states),
      targetOutcome = _choice(raw['targetOutcome'], const {'known', 'pending', 'uncertain'}),
      partial = raw['remoteChangesMayBePartial'] as bool,
      cancelRequested = _flag(raw['cancelRequested']),
      timedOut = _flag(raw['timedOut']),
      exitCode = raw['exitCode'] as int?,
      playbook = raw['playbook'] == null ? null : ServiceRecordedEvent._text(raw['playbook']),
      mode = raw['mode'] == null ? null : _choice(raw['mode'], const {'apply', 'check'}),
      targetCount = _targetCount(raw['targetCount']),
      acceptedUtc = _utc(raw['acceptedUtc']),
      startedUtc = raw.containsKey('startedUtc') ? _utc(raw['startedUtc']) : null,
      updatedUtc = _utc(raw['updatedUtc']);
  static const _states = {'running', 'cancelling', 'succeeded', 'failed', 'cancelled', 'interrupted', 'unknown'};
  final String jobId, manifestDigest, scheduleId, localSlot, state, runnerState, targetOutcome;
  final DateTime dueUtc, acceptedUtc, updatedUtc;
  final DateTime? startedUtc;
  final bool partial;
  bool get successful =>
      state == 'succeeded' &&
      runnerState == 'succeeded' &&
      exitCode == 0 &&
      !partial &&
      targetOutcome == 'known' &&
      timedOut != true &&
      cancelRequested != true;
  final bool? cancelRequested, timedOut;
  final int? exitCode;
  final String? playbook, mode;
  final int? targetCount;
  final Map<String, int>? recap;
  final Map<String, Map<String, int>> hostRecap;
  final List<ServiceRecordedEvent> events;
  static int? _targetCount(Object? value) {
    if (value == null) return null;
    if (value is! int || value < 0 || value > 10000) _bad();
    return value;
  }

  static List<ServiceRecordedEvent> _events(Object? value) {
    if (value == null) return const [];
    if (value is! List || value.length > 50) _bad();
    var previous = 0;
    return List.unmodifiable(
      value.map((item) {
        final event = ServiceRecordedEvent.parse(item);
        if (event.sequence <= previous) _bad();
        previous = event.sequence;
        return event;
      }),
    );
  }

  static const _recapFields = {'ok', 'changed', 'failures', 'dark', 'skipped', 'rescued', 'ignored'};
  static bool _legacyRecap(Object? value) =>
      value is Map &&
      value.length == _recapFields.length &&
      value.keys.every(_recapFields.contains) &&
      value.values.every((count) => count is int);

  static Map<String, int> _counts(Object? value, {int maximum = 9007199254740991}) {
    final counters = _closed(value, _recapFields);
    return Map.unmodifiable(
      counters.map((key, count) {
        if (count is! int || count < 0 || count > maximum) _bad();
        return MapEntry(key, count);
      }),
    );
  }

  static Map<String, int>? _recap(Object? value) {
    if (value == null) return null;
    if (_legacyRecap(value)) return _counts(value);
    final hosts = _hostRecap(value);
    return Map.unmodifiable({
      for (final field in _recapFields) field: hosts.values.fold<int>(0, (total, counts) => total + counts[field]!),
    });
  }

  static Map<String, Map<String, int>> _hostRecap(Object? value) {
    if (value == null || _legacyRecap(value)) return const {};
    if (value is! Map<String, dynamic> || value.isEmpty || value.length > 100) _bad();
    return Map.unmodifiable({
      for (final entry in value.entries)
        ServiceRecordedEvent._text(entry.key): _counts(entry.value, maximum: 1000000000),
    });
  }

  static ServiceRecordedJob parse(Object? value) {
    final v = _closed(value, {
      if (value is Map && value.containsKey('recap')) 'recap',
      if (value is Map && value.containsKey('events')) 'events',
      if (value is Map && value.containsKey('startedUtc')) 'startedUtc',
      if (value is Map && value.containsKey('playbook')) 'playbook',
      if (value is Map && value.containsKey('mode')) 'mode',
      if (value is Map && value.containsKey('targetCount')) 'targetCount',
      'jobId',
      'manifestDigest',
      'scheduleId',
      'localSlot',
      'dueUtc',
      'state',
      'runnerState',
      'targetOutcome',
      'remoteChangesMayBePartial',
      'cancelRequested',
      'timedOut',
      'exitCode',
      'acceptedUtc',
      'updatedUtc',
    });
    _utc(v['localSlot'], slot: true);
    if (v['dueUtc'] is! int ||
        (v['dueUtc'] as int) < 1 ||
        (v['dueUtc'] as int) > 253402300799 ||
        v['remoteChangesMayBePartial'] is! bool ||
        v['exitCode'] != null &&
            (v['exitCode'] is! int || (v['exitCode'] as int) < -2147483648 || (v['exitCode'] as int) > 2147483647)) {
      _bad();
    }
    final result = ServiceRecordedJob._(v);
    if (result.runnerState == 'running' || result.runnerState == 'cancelling') {
      if (result.state != result.runnerState ||
          !result.partial ||
          result.exitCode != null ||
          result.timedOut != null ||
          result.cancelRequested != null ||
          result.recap != null) {
        _bad();
      }
      return result;
    }
    final uncertain = result.partial || result.targetOutcome != 'known' || result.runnerState == 'unknown';
    if (uncertain && (result.state != 'unknown' || !result.partial) ||
        !uncertain && result.state != result.runnerState ||
        result.state == 'succeeded' &&
            (result.exitCode != 0 || result.cancelRequested != false || result.timedOut != false)) {
      _bad();
    }
    return result;
  }
}

final class ServiceRecordedResults {
  ServiceRecordedResults._(this.policyDigest, this.jobs);
  final String policyDigest;
  final List<ServiceRecordedJob> jobs;
  ServiceRecordedResults forSchedule(String scheduleId) =>
      ServiceRecordedResults._(policyDigest, List.unmodifiable(jobs.where((job) => job.scheduleId == scheduleId)));

  static ServiceRecordedResults parse(
    AutomationJson raw,
    ServiceDelegationScope scope,
    String runnerId, {
    String? runId,
  }) {
    if (utf8.encode(jsonEncode(raw)).length > 65536) _bad();
    final v = _closed(raw, const {
      'version',
      'profileId',
      'notificationScopeId',
      'runnerId',
      'serviceId',
      'policyDigest',
      'resultsAvailable',
      'jobs',
    });
    if (v['version'] is! int ||
        v['version'] != 1 ||
        !scope.matches(v) ||
        _id(v['runnerId']) != runnerId ||
        _id(v['serviceId']) != (runId ?? runnerId) ||
        v['resultsAvailable'] != true ||
        v['jobs'] is! List ||
        (v['jobs'] as List).length > 32) {
      _bad();
    }
    final jobs = (v['jobs'] as List).map(ServiceRecordedJob.parse).toList(growable: false);
    if (jobs.map((j) => j.jobId).toSet().length != jobs.length) _bad();
    return ServiceRecordedResults._(_sha(v['policyDigest']), List.unmodifiable(jobs));
  }
}
