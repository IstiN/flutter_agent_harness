// Office readiness diagnostics (gh-2680 REG suite): the owner-visible
// symptom — "no outlook.* tools at all" — cannot distinguish WHY readiness
// did not complete: Office.js/CDN failure, the 60 s timeout, a real-host
// handshake incompatibility, a stale session, or a missed late-install
// transition. These tests pin the content-free diagnostic surface that
// answers "which stage, how many attempts, and did the registry install
// actually land" — including the `ready-without-registry-install`
// mismatch and its same-session self-heal.
//
// Content-free invariant: every string/state exposed here carries stage
// names, counts, and tool names only — never mail bodies, recipients,
// attachments, keys, or tokens.
import 'dart:async';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/agent_service_office_readiness.dart';
import 'package:fa/services/app_log.dart';
import 'package:fa_office_agent/fa_office_agent.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

AgentConfig _config() => AgentConfig(
  providerKind: 'openai-completions',
  modelId: 'test-model',
  baseUrl: 'https://example.test',
  apiKey: '[REDACTED:Sensitive-Value]',
);

const _canonicalOutlookTools = {
  'outlook.read_current_item',
  'outlook.read_attachment',
  'outlook.insert_draft_body',
};

void main() {
  test('REG-BOOT: production boot shape — eager handshake before create, '
      'pre-ready service advertises zero Outlook entries, late ready '
      'installs all three in the SAME service and the existing agent '
      'snapshot; diagnostics report ready+installed', () async {
    final office = FakeOfficeContext();
    // The production boot shape (office_boot_web.dart): the pane starts
    // api.onReady() at the top of boot, BEFORE any AgentService exists.
    unawaited(office.onReady().catchError((Object e) {}));

    final service = await AgentService.create(
      config: _config(),
      env: MemoryExecutionEnv(),
      officeApi: office,
    );
    addTearDown(service.dispose);

    // gh-2653 AC4: pre-ready means NO Outlook entries anywhere — not in
    // the tool list, not in the agent/provider snapshot, not in the
    // availability row.
    expect(
      service.toolsForTest.any((t) => t.name.startsWith('outlook.')),
      isFalse,
    );
    expect(
      service.agent.state.tools.any((t) => t.name.startsWith('outlook.')),
      isFalse,
    );
    final pending = service.officeReadinessDiagnostics!;
    expect(pending.stage, OfficeReadinessState.pending);
    expect(pending.installed, isFalse);
    expect(pending.readyWithoutInstall, isFalse);
    expect(pending.retryAvailable, isFalse);
    expect(pending.attemptsStarted, 1);
    expect(service.toolAvailability['outlook']!.capabilityPresent, isFalse);
    expect(
      service.toolAvailability['outlook']!.reason,
      contains('Waiting for Office'),
    );

    // The handshake completes late — the SAME service and its existing
    // agent snapshot must install the family (AC2: no second restart).
    office.ready.fire();
    await pumpEventQueue();

    expect(
      service.toolsForTest
          .map((t) => t.name)
          .where((n) => n.startsWith('outlook.'))
          .toSet(),
      _canonicalOutlookTools,
    );
    // The provider-facing snapshot moved too (AC2).
    expect(
      service.agent.state.tools
          .map((t) => t.name)
          .where((n) => n.startsWith('outlook.'))
          .toSet(),
      _canonicalOutlookTools,
    );
    expect(service.toolAvailability['outlook']!.capabilityPresent, isTrue);
    expect(
      service.agent.state.systemPrompt,
      isNot(contains('Office host status')),
    );
    final ready = service.officeReadinessDiagnostics!;
    expect(ready.stage, OfficeReadinessState.ready);
    expect(ready.installed, isTrue);
    expect(ready.readyWithoutInstall, isFalse);
    expect(ready.retryAvailable, isFalse);
    // The late install rode the ONE boot attempt — no extra handshake.
    expect(ready.attemptsStarted, 1);

    // Re-firing must never duplicate the family (AC5).
    office.ready.fire();
    await pumpEventQueue();
    expect(
      service.toolsForTest
          .where((t) => t.name == 'outlook.read_current_item')
          .length,
      1,
    );
    expect(service.officeReadinessDiagnostics!.attemptsStarted, 1);
  });

  test('REG-DIAG: initial handshake failure → unavailable (content-free '
      'reason + Retry) → explicit Retry installs all three tools in the '
      'SAME AgentService, with the attempts counter visible', () async {
    final office = FakeOfficeContext()..officeUnavailable = true;
    final service = await AgentService.create(
      config: _config(),
      env: MemoryExecutionEnv(),
      officeApi: office,
    );
    addTearDown(service.dispose);
    await pumpEventQueue();

    // Failure is actionable: the stage is machine-readable, the reason is
    // content-free, the Retry gesture is offered (AC3).
    final unavailable = service.officeReadinessDiagnostics!;
    expect(unavailable.stage, OfficeReadinessState.unavailable);
    expect(unavailable.installed, isFalse);
    expect(unavailable.retryAvailable, isTrue);
    expect(unavailable.attemptsStarted, 1);
    expect(
      service.toolAvailability['outlook']!.reason,
      contains('Office mail unavailable'),
    );
    expect(
      service.toolsForTest.any((t) => t.name.startsWith('outlook.')),
      isFalse,
    );

    // The host recovers. NO automatic retry happens (AC6): recovery needs
    // the explicit gesture even though Office.js would now answer.
    office.officeUnavailable = false;
    office.ready.fire();
    await pumpEventQueue();
    expect(
      service.toolsForTest.any((t) => t.name.startsWith('outlook.')),
      isFalse,
      reason: 'no automatic retry — recovery needs the explicit gesture',
    );
    expect(
      service.officeReadinessDiagnostics!.stage,
      OfficeReadinessState.unavailable,
    );

    // The explicit Retry gesture starts ONE genuinely new bounded attempt
    // and — without recreating the AgentService — installs the family.
    expect(service.officeReadinessRetryAvailable, isTrue);
    expect(service.retryOfficeReadiness(), isTrue);
    await pumpEventQueue();
    expect(
      service.toolsForTest
          .map((t) => t.name)
          .where((n) => n.startsWith('outlook.'))
          .toSet(),
      _canonicalOutlookTools,
    );
    final recovered = service.officeReadinessDiagnostics!;
    expect(recovered.stage, OfficeReadinessState.ready);
    expect(recovered.installed, isTrue);
    expect(recovered.retryAvailable, isFalse);
    expect(recovered.attemptsStarted, 2);
    expect(service.officeReadinessRetryAvailable, isFalse);
    expect(service.retryOfficeReadiness(), isFalse);
  });

  test('REG-MISMATCH: ready-without-registry-install is detectable and '
      'self-heals in the same live session; a persisted outlook:false '
      'never reads as a mismatch', () async {
    AppLog.reset();
    addTearDown(AppLog.reset);
    final office = FakeOfficeContext();
    final service = await AgentService.create(
      config: _config(),
      env: MemoryExecutionEnv(),
      officeApi: office,
    );
    addTearDown(service.dispose);

    // Simulate the missed transition: the service's watch detaches before
    // the shared coordinator's handshake completes (a stale/disposed
    // listener is the production shape this guards).
    service.cancelOfficeReadinessWatch();
    office.ready.fire();
    await pumpEventQueue();

    // The coordinator reached ready, but THIS service's registry never
    // installed the family — exactly the ambiguity the owner tool list
    // cannot distinguish. The diagnostics name it (content-free).
    final mismatch = service.officeReadinessDiagnostics!;
    expect(mismatch.stage, OfficeReadinessState.ready);
    expect(mismatch.installed, isFalse);
    expect(mismatch.readyWithoutInstall, isTrue);
    expect(
      service.toolsForTest.any((t) => t.name.startsWith('outlook.')),
      isFalse,
    );

    // Self-heal: reconcile installs the family in the same live service —
    // no restart, no new handshake (the coordinator is already ready).
    service.reconcileOfficeSurface();
    await pumpEventQueue();
    final healed = service.officeReadinessDiagnostics!;
    expect(healed.stage, OfficeReadinessState.ready);
    expect(healed.installed, isTrue);
    expect(healed.readyWithoutInstall, isFalse);
    expect(healed.attemptsStarted, 1, reason: 'reconcile never retries');
    expect(
      service.toolsForTest
          .map((t) => t.name)
          .where((n) => n.startsWith('outlook.'))
          .toSet(),
      _canonicalOutlookTools,
    );
    // The self-heal is visible in the content-free trail: exactly the
    // reconcile line the E2E-READY-1 capture plan asks the owner to
    // record — stage + attempts + installed only, and it must say the
    // install LANDED (a silent trail would end at installed=false).
    await AppLog.flush();
    expect(
      AppLog.dump()
          .split('\n')
          .where(
            (l) => l.contains('[office-readiness]') && l.contains('reconcile'),
          ),
      hasLength(1),
    );
    expect(
      AppLog.dump(),
      contains('reconcile stage=ready attempts=1 installed=true'),
    );
    // Idempotent: a second reconcile duplicates nothing — and logs
    // nothing either (no self-heal happened).
    service.reconcileOfficeSurface();
    await pumpEventQueue();
    expect(
      service.toolsForTest
          .where((t) => t.name == 'outlook.read_current_item')
          .length,
      1,
    );
    await AppLog.flush();
    expect(
      AppLog.dump()
          .split('\n')
          .where(
            (l) => l.contains('[office-readiness]') && l.contains('reconcile'),
          ),
      hasLength(1),
    );

    // E7/AC6: the user's persisted choice stays authoritative — turning
    // the family off hides it from the snapshot, but the ADOPTION fact
    // keeps diagnostics.installed true (disabled ≠ never installed).
    await service.setToolEnabled('outlook', false);
    expect(
      service.toolsForTest.any((t) => t.name.startsWith('outlook.')),
      isFalse,
    );
    expect(service.toolAvailability['outlook']!.enabled, isFalse);
    final toggled = service.officeReadinessDiagnostics!;
    expect(toggled.installed, isTrue);
    expect(toggled.readyWithoutInstall, isFalse);
  });

  test('REG-CLONE: ready-before-clone and ready-after-clone both install '
      'exactly once — no broadcast/listener race', () async {
    // Shape 1: the handshake fired before EITHER service existed — both
    // the parent and a clone build straight into the ready state.
    final readyOffice = FakeOfficeContext();
    readyOffice.ready.fire();
    await readyOffice.onReady();
    final parent = await AgentService.create(
      config: _config(),
      env: MemoryExecutionEnv(),
      officeApi: readyOffice,
    );
    addTearDown(parent.dispose);
    final readyClone = parent.clone();
    addTearDown(readyClone.dispose);
    for (final s in [parent, readyClone]) {
      expect(
        s.toolsForTest
            .map((t) => t.name)
            .where((n) => n.startsWith('outlook.'))
            .toSet(),
        _canonicalOutlookTools,
      );
      expect(
        s.toolsForTest
            .where((t) => t.name == 'outlook.read_current_item')
            .length,
        1,
      );
      expect(s.officeReadinessDiagnostics!.installed, isTrue);
    }

    // Shape 2: a clone built while the bridge is still pending installs
    // exactly once when the ONE shared handshake completes.
    final pendingOffice = FakeOfficeContext();
    final pendingParent = await AgentService.create(
      config: _config(),
      env: MemoryExecutionEnv(),
      officeApi: pendingOffice,
    );
    addTearDown(pendingParent.dispose);
    final pendingClone = pendingParent.clone();
    addTearDown(pendingClone.dispose);
    pendingOffice.ready.fire();
    await pumpEventQueue();
    for (final s in [pendingParent, pendingClone]) {
      expect(
        s.toolsForTest
            .map((t) => t.name)
            .where((n) => n.startsWith('outlook.'))
            .toSet(),
        _canonicalOutlookTools,
      );
      expect(
        s.toolsForTest
            .where((t) => t.name == 'outlook.read_current_item')
            .length,
        1,
        reason: 'one shared broadcast installs one family per service',
      );
      final diagnostics = s.officeReadinessDiagnostics!;
      expect(diagnostics.stage, OfficeReadinessState.ready);
      expect(diagnostics.installed, isTrue);
      expect(diagnostics.readyWithoutInstall, isFalse);
    }
  });

  test('no office host → no diagnostics surface at all', () async {
    final service = await AgentService.create(
      config: _config(),
      env: MemoryExecutionEnv(),
    );
    addTearDown(service.dispose);
    expect(service.officeReadinessDiagnostics, isNull);
  });
}
