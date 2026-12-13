import 'dart:convert';

import 'package:consolecrypt/automation/automation_event_view.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('apply is offered only for a successful check without a linked apply job', () {
    final check = <String, dynamic>{
      'state': 'succeeded',
      'job_id': 'a',
      'manifest': {'mode': 'check'},
    };
    final applied = automationAppliedCheckIds([
      {
        'retry_origin': {'job_id': 'b'},
        'manifest': {'mode': 'check'},
      },
      {
        'retry_origin': {'job_id': 'a'},
        'manifest': {'mode': 'apply'},
      },
    ]);
    expect(automationCanApplyCheck(check, {}), isTrue);
    expect(automationCanApplyCheck(check, applied), isFalse);
    expect(automationCanApplyCheck({...check, 'job_id': 'b'}, applied), isTrue);
    for (final state in ['queued', 'running', 'failed', 'cancelled', 'unknown']) {
      expect(automationCanApplyCheck({...check, 'state': state}, {}), isFalse);
    }
    expect(
      automationCanApplyCheck({
        ...check,
        'manifest': {'mode': 'apply'},
      }, {}),
      isFalse,
    );
  });
  test('no_log and censored diagnostic subtrees never expose their contents', () {
    for (final marker in ['_ansible_no_log', 'censored']) {
      final details = automationEventDiagnostics({
        'payload': {
          'res': {marker: true, 'msg': 'PRIVATE_CONTENT', 'stdout': 'PRIVATE_OUTPUT'},
        },
      });
      expect(details, {'censored': true});
      expect(jsonEncode(details), isNot(contains('PRIVATE')));
    }
  });

  test('human and technical event projections exclude module output and terminal escape controls', () {
    final event = {
      'sequence': 1,
      'type': 'runner_on_ok',
      'timestamp': 'now',
      'payload': {
        'task': '\x1b]52;c;PRIVATE_CLIPBOARD\x07Task\x1b[31m name\x00',
        'host': 'approved',
        'res': {
          'changed': true,
          'stdout': 'PRIVATE_STDOUT',
          'stderr': 'PRIVATE_STDERR',
          'msg': 'PRIVATE_MESSAGE',
          'invocation': {'secret': 'PRIVATE'},
          'diff': 'PRIVATE_DIFF',
        },
      },
    };
    final aliases = {'approved': '192.0.2.1'};
    final lines = automationHumanEventLines(event, aliases).join();
    expect(lines, contains('changed [192.0.2.1]'));
    expect(lines, contains('Task name'));
    final projected = jsonEncode(automationEventProjection(event, aliases));
    expect(projected, isNot(contains('PRIVATE')));
    expect(projected, isNot(contains('stdout')));
    expect(projected, isNot(contains('001b')));
  });
  test('masked Ansible presentation stdout is shown verbatim without reconstruction', () {
    final lines = automationHumanEventLines(
      {
        'type': 'playbook_on_task_start',
        'payload': {
          'task': 'fallback must not replace native output',
          'stdout': '\x1b[36mTASK [Gathering Facts]\x1b[0m\r\nok: [192.0.2.1]\r\n',
        },
      },
      {'approved': '192.0.2.1'},
    );
    expect(lines, ['TASK [Gathering Facts]', 'ok: [192.0.2.1]']);
    expect(lines.join(), isNot(contains('fallback')));
    expect(lines.join(), isNot(contains('\x1b')));
  });

  test('Ansible stdout uses approved addresses instead of internal inventory aliases', () {
    const alias = 'cc_01a24602_2865_74e0_9c99_55022151e848';
    const address = '62.171.231.238';
    final lines = automationHumanEventLines(
      {
        'type': 'runner_on_ok',
        'payload': {
          'stdout': 'ok: [$alias]\nConnectivity check passed for $alias\n$alias : ok=3 changed=0\nprefix${alias}suffix',
        },
      },
      const {alias: address},
    );
    expect(lines[0], 'ok: [$address]');
    expect(lines[1], 'Connectivity check passed for $address');
    expect(lines[2], '$address : ok=3 changed=0');
    expect(lines[3], 'prefix${alias}suffix');
  });

  test('recap shows omitted counters as zero and ignores unapproved aliases', () {
    final lines = automationHumanEventLines(
      {
        'type': 'runner_summary',
        'payload': {
          'stats': {
            'ok': {'approved': 0, 'foreign': 999},
            'changed': {'foreign': 9},
            'failures': {'approved': 2},
          },
        },
      },
      {'approved': '192.0.2.1'},
    ).join();
    expect(lines, contains('ok=0  changed=0  failed=2  unreachable=0  skipped=0'));
    expect(lines, isNot(contains('999')));
  });
  test('a runner summary without statistics does not invent a host result', () {
    expect(automationHumanEventLines({'type': 'runner_summary'}, {'approved': '192.0.2.1'}), ['PLAY RECAP']);
  });
}
