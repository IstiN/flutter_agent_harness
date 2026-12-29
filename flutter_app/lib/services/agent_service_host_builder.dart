// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'app_log.dart';

import 'package:fa/apps/apps_store.dart';
import 'package:fa/sandbox/env_factory.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/asr_tool.dart';
import 'package:fa/services/calendar_service.dart';
import 'package:fa/services/calendar_tool.dart';
import 'package:fa/services/contact_service.dart';
import 'package:fa/services/contact_tool.dart';
import 'package:fa/services/apps_catalog_tool.dart';
import 'package:fa/services/health_service.dart';
import 'package:fa/services/health_tool.dart';
import 'package:fa/services/home_service.dart';
import 'package:fa/services/home_tool.dart';
import 'package:fa/services/icloud_sync_service.dart';
import 'package:fa/services/icloud_sync_tool.dart';
import 'package:fa/services/media_tools.dart';
import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/mobile/mobile_services.dart';
import 'package:fa/services/notify_service.dart';
import 'package:fa/services/notify_tool.dart';
import 'package:fa/services/video_tool.dart';
import 'package:fa/services/project_mount_env.dart';
import 'package:fa_office_agent/fa_office_agent.dart'
    show OfficeApi, outlookTools;
import 'agent_service.dart';

/// The builder seam (issue #1079, slice 5): the typed
/// [AgentCoreServices] this shell hands to `wireAgentCore`, and the
/// app-platform tool families packaged as a DECLARED [HostExtension]
/// (the slice-4 surface — canonical tail position, child-safe pool,
/// E6 states at birth, E8 hiding elsewhere).
///
/// Everything here is host glue: the platform bridges, the per-connection
/// provider choice, and the closures the builder calls back. The gating
/// decisions live in the builder, driven by `flutterAppHostProfile`.
extension AgentServiceHostBuilder on AgentService {
  /// The shell's typed services for `wireAgentCore`. Nullable facilities
  /// are absent-this-run states the builder run-narrows honestly (the
  /// hub, for one: the network controller swaps it in on opt-in).
  /// Internal: shared across the agent_service facade files.
  AgentCoreServices appHostServices({
    required WebSearchConfig? webSearchConfig,
    required bool isOnDevice,
    required Future<Session> Function(String parentId, String childId)
    childSessionFactory,
    required ModelRolesResolver? rolesResolver,
    required OfficeApi? officeApi,
    required SubagentsConfig? subagentsConfig,
  }) => AgentCoreServices(
    baseEnv: env,
    // Session-correlation vars: the builder appends the layer (base →
    // session vars); disjoint FAH_ names can't shadow the secrets store.
    sessionEnvVars: () => sessionEnvVars(),
    // Per-connection gating, exactly as pre-conversion: on-device
    // backends keep only the core tools (small tool-instruction block).
    webSearch: isOnDevice ? null : webSearchConfig,
    shellJobsFactory: (coreEnv) =>
        ShellJobRegistry(env: coreEnv, onSettled: onShellJobSettled),
    // Self-configuration on every host (issue #29 S5/AC10/AC11): the same
    // core the `fa config` CLI verbs wrap, over THIS host's env — desktop
    // container, browser storage, or mobile sandbox. Hosts without
    // host-process spawning answer "not applicable" for stdio-only
    // config keys instead of writing dead config.
    configServiceFactory: (coreEnv) => ConfigService(
      env: coreEnv,
      homeDir: desktopHomeDir(),
      supportsProcesses: !noProcessPlatforms.contains(currentFaPlatform),
    ),
    onPasswordPrompt: (prompt) async => passwordPromptHandler?.call(prompt),
    memory: memoryController,
    onMemoryChanged: () => unawaited(refreshMemorySection()),
    scheduledMessages: scheduledMessages,
    scheduleSenderMailbox: () {
      // Inside a subagent run "your own mailbox" is the CHILD's — the
      // queue's selfMailbox always resolves main (gh-970). gh-1947 guard:
      // the scope is trusted only while the child is genuinely in flight —
      // a stale zone value (a settle continuation outliving the child's
      // run) must never re-address MAIN's self-reminders into the
      // finished child's mailbox.
      final id = activeSubagentId();
      final manager = subagentManagerValue;
      if (id == null || manager == null) return null;
      final executor = taskConfig?.executor;
      if (executor != null && !executor.isInFlight(id)) return null;
      return manager.mailboxOf(id);
    },
    onAsk: (questions) => answerAskQuestions(questions),
    onRequestSecret: (name, reason) => handleSecretRequest(name, reason),
    // gh-2423 C1: the main agent's working-set store — the live session
    // plus the app's redaction pipeline (secrets never reach the record).
    // Every app platform (macOS, iOS, Android, web) shares this builder;
    // task children bind their own session through the executor.
    workingSet: SessionWorkingSetStore(
      openSession: () async => session,
      session: () async => session ?? (throw StateError('no session')),
      redaction: redactionPipeline,
    ),
    // Both callbacks read live state per call. Archive search follows a
    // session switch; vision follows slot/provider/key changes without
    // capturing the bridged credential in a tool instance.
    sessionSearch: searchSessionArchive,
    visionResolver: resolveInspectImageConfig,
    // Presence markers (the builder registers no tool for these cells —
    // the extension below carries the surface): the dynamic-messages
    // machinery keeps `js_apps` honestly wired, and the shipped on-device
    // runtimes keep `on_device_providers` honest per platform.
    dynamicMessageSink: dynamicMessages,
    onDeviceProviderFactory: _onDeviceRuntimesShip ? Object() : null,
    extensions: [
      _appPlatformExtension(isOnDevice: isOnDevice, officeApi: officeApi),
    ],
    subagents: SubagentServices(
      // The app host arms no digest cadence — the kill switch (minutes 0)
      // starts no timer; the delivery path logs for when a host opts in.
      notifyHeartbeat: (digest) => AppLog.i('subagents', digest),
      heartbeatMinutes: () => 0,
      stallMinutes: () => 0,
      // gh-1956 review: the reply auto-spill kill switch is honored here
      // too — the parsed `subagents:` section (the CLI's own parser, via
      // loadAppFahConfig) consulted live per delivery. Null (absent
      // section) = the default (spill on); an explicit
      // `subagents.replyAutoSpill: false` restores pure-chunk behavior on
      // the app host exactly like on the CLI.
      replyAutoSpill: () =>
          subagentsConfig?.replyAutoSpill ?? defaultReplyAutoSpill,
      // Durable subagent registry (issue #488 AC2): the same wiring the
      // CLI has. Without it the in-memory registry was lost on every
      // reload and `task_send`/`task_resume`/`task_status` answered
      // "no subagent with id" although the child's JSONL sat on the drive
      // — a reloaded session must still address its children.
      registrySink: _persistSubagentRegistry,
      registrySource: _loadSubagentRegistry,
      // Durable deliverable artifacts (gh-1956 AC6) — pointer survives a
      // restart, read back through the same raw scan.
      deliverableArtifactSink: _persistDeliverableArtifact,
      deliverableArtifactSource: _loadDeliverableArtifacts,
      // gh-2855: oversized reports spill to a REAL file under
      // `.fah/deliverables/<sessionId>/` and the parent notice names the
      // absolute path. The same lazy env accessor the media tools ride;
      // null session id (pre-open spill) degrades truthfully to the
      // agent:// artifact fallback (AC4).
      deliverableFileWriter: (content, outputId) => writeDeliverableFile(
        coreToolEnvValue ?? env,
        session?.cachedId,
        outputId,
        content,
      ),
      deliverableRedactor: _deliverableRedactor,
      // gh-1948: a running child's real session path (its registry handle
      // carries the placeholder until the first transcript flush).
      resolveChildSessionPath: _resolveChildSessionPath,
      rolesResolver: rolesResolver,
      childSessionFactory: childSessionFactory,
    ),
    sessionRoot: sessionsRoot,
    // The mount-aware session scope: project folders group sessions (and
    // now mail) by the mounted host path, not the container cwd.
    sessionCwd: env.sessionCwd,
  );

  /// The app-platform extension: the shell's own tool families, spliced
  /// after the SDK core in the canonical tail position. `on` for this
  /// shell's profile; `off(reason)` for every built-in (E6 at birth, E8
  /// elsewhere — a host adopting another profile declares its own
  /// extension). Per-platform conditioning below is CONSTRUCTION glue
  /// (which bridges exist on this device), not capability gating.
  HostExtension _appPlatformExtension({
    required bool isOnDevice,
    required OfficeApi? officeApi,
  }) => HostExtension(
    name: 'app-platform',
    tools: [
      // Interactive dynamic messages (issue #102): the agent renders a
      // session-scoped JS widget as a chat message; the tool resolves when
      // the host presents it. Hosts without a chat surface never register
      // a callback, so the tool stays absent there (the CLI).
      dynamicMessageTool(
        callback: (request) => dynamicMessages.present(request),
      ),
      // System-calendar access (macOS/iOS via the `fah/calendar` channel;
      // the tools themselves report a clean note where unsupported).
      if (calendarPlatformSupported) ...[
        calendarEventsTool(createCalendarService()),
        calendarCalendarsTool(createCalendarService()),
        calendarAddTool(createCalendarService()),
        calendarUpdateTool(createCalendarService()),
        calendarDeleteTool(createCalendarService()),
      ],
      // System-contacts access (macOS/iOS via the `fah/contacts` channel;
      // the tools themselves report a clean note where unsupported).
      if (contactsPlatformSupported) ...[
        contactsSearchTool(createContactService()),
        contactsAddTool(createContactService()),
        contactsCallTool(createContactService()),
        contactsSmsTool(createContactService()),
      ],
      // Health data (iOS-only HealthKit via the `fah/health` channel; the
      // tool itself reports a clean note where unsupported).
      if (healthPlatformSupported) ...[
        healthSummaryTool(createHealthService()),
      ],
      // Home control (iOS-only HomeKit via the `fah/home` channel; the
      // tools themselves report a clean note where unsupported).
      if (homePlatformSupported) ...[
        homeDevicesTool(createHomeService()),
        homePowerTool(createHomeService(), turnOn: true),
        homePowerTool(createHomeService(), turnOn: false),
        homeSetTool(createHomeService()),
      ],
      // On-device automation (issue #622): mobile.* over the Android
      // accessibility/projection/shizuku channels. The store flavor
      // registers launch/logs only — the capability floor gates the rest
      // with the honest sideload reason.
      if (mobilePlatformSupported) ...mobileToolsForFlavor(),
      // Microphone recording (macOS/iOS via the `fah/mic` channel; the
      // tool itself reports a clean note where unsupported). Pairs with
      // transcribe_audio below.
      if (asrPlatformSupported) micRecordTool(createAsrService(), env),
      // Local notifications (macOS/iOS via the `fah/notify` channel; the
      // tool itself reports a clean note where unsupported).
      if (notifyPlatformSupported) notifyTool(createNotifyService()),
      // iCloud Drive sync of the sandbox sessions/apps trees (macOS/iOS
      // via the `fah/icloud` channel; manual trigger, last-write-wins by
      // file mtime — the tool reports guidance when the container is
      // unavailable).
      if (icloudSyncSupported) icloudSyncTool(createICloudSyncService(env)),
      // Audio transcription via the media_models.json `transcription` slot
      // when configured, otherwise the active provider (Whisper
      // /audio/transcriptions) — resolved per call, so slot edits and
      // provider switches are picked up. Transcribes mic_record takes and
      // any audio file in the sandbox.
      if (!isOnDevice)
        transcriptionTool(
          env,
          () => whisperTranscriberForGateway(mediaGatewayValue!),
        ),
      // Media generation (image / TTS / music / video) against the
      // per-modality endpoints in media_models.json, falling back to the
      // main connection; the tools report an actionable error when the
      // slot has no usable endpoint. Skipped for the on-device backends,
      // which keep only the core coding tools (small tool-instruction
      // block).
      if (!isOnDevice) ...[
        generateImageTool(mediaGatewayValue!),
        speakTool(mediaGatewayValue!),
        generateMusicTool(mediaGatewayValue!),
        generateVideoTool(mediaGatewayValue!),
        modelDocsTool(
          resolve: (category, override) async {
            final slot = switch (category) {
              ModelDocsCategory.video => MediaSlot.videoGeneration,
              ModelDocsCategory.image => MediaSlot.imageGeneration,
              ModelDocsCategory.speech => MediaSlot.audioTts,
              ModelDocsCategory.music => MediaSlot.musicGeneration,
            };
            final endpoint = await mediaGatewayValue!.endpointFor(slot);
            if (endpoint == null) return null;
            final model = (override ?? '').trim();
            return ModelDocsTarget(
              baseUrl: endpoint.baseUrl,
              modelId: model.isNotEmpty ? model : endpoint.modelId,
              apiKey: endpoint.apiKey,
            );
          },
          httpClient: mediaGatewayValue!.httpClient,
        ),
        // Video reading through the `vision` slot (or the main connection
        // when its model accepts images); frames come from the `fah/video`
        // channel — the tool reports a clean note where unsupported.
        readVideoTool(env, videoReaderValue!),
      ],
      // The widgets catalog: browse / search read-tier; the write twin
      // (install / remove / get-source) rides the same surface gated by
      // the approval mode.
      appsCatalogTool(env: env),
      appsCatalogWriteTool(env: env),
      // Outlook taskpane (issue #182): the outlook.* mail surface over the
      // OfficeHostBridge — present only in the office-hosted web build
      // (FA_HOST=office) or when a test injects an api. Bodies enter
      // context only through the quarantine fence (see outlook_tools);
      // approval overrides for the always-prompting pair are seeded into
      // the gate by the constructor.
      // gh-2653: registration additionally requires a FIRED Office
      // handshake (`isReady`) — an api whose onReady has not returned
      // must not advertise callable mail tools (AC4); later readiness
      // installs through the shared coordinator (agent_service_office_
      // readiness).
      if (officeApi?.isReady ?? false) ...outlookTools(officeApi!),
    ],
    profileStates: {
      'flutter-app': const CapabilityOnState(),
      for (final profile in builtInProfiles.keys)
        profile: const CapabilityOffState(
          'the app-platform tools are a flutter-app shell surface; declare '
          'your own extension for this host',
        ),
    },
  );

  Future<void> _persistSubagentRegistry(
    List<Map<String, dynamic>> registry,
  ) async {
    final session = this.session;
    if (session == null) return;
    await session.appendCustomEntry(
      customType: subagentRegistryRecordType,
      data: registry,
    );
  }

  Future<List<Map<String, dynamic>>> _loadSubagentRegistry() async {
    final session = this.session;
    final repo = this.repo;
    if (session == null) return const [];
    // Raw file scan: the windowed boot open drops side-leaf custom
    // records out of getEntries (the CLI's #488 lesson).
    return subagentRegistryRows(
      repo: repo,
      parent: await session.getMetadata(),
    );
  }

  Future<void> _persistDeliverableArtifact(
    Map<String, dynamic> artifact,
  ) async {
    final session = this.session;
    if (session == null) return;
    await session.appendCustomEntry(
      customType: deliverableArtifactRecordType,
      data: artifact,
    );
  }

  Future<List<Map<String, dynamic>>> _loadDeliverableArtifacts() async {
    final session = this.session;
    final repo = this.repo;
    if (session == null) return const [];
    return deliverableArtifactRows(
      repo: repo,
      parent: await session.getMetadata(),
    );
  }

  String Function(String)? get _deliverableRedactor {
    final pipeline = redactionPipeline;
    return pipeline == null ? null : (text) => pipeline.redact(text);
  }

  Future<String?> _resolveChildSessionPath(String childId) async {
    final session = this.session;
    final repo = this.repo;
    if (session == null) return null;
    return resolveChildSessionPath(
      repo: repo,
      parent: await session.getMetadata(),
      childId: childId,
    );
  }
}

/// Whether the on-device inference runtimes ship with THIS build
/// (webllm + transformers.js on web): the honest `on_device_providers`
/// marker, per platform. Mobile and desktop builds target server providers
/// only — the on-device iOS/Android engine was removed (gh-2004).
bool get _onDeviceRuntimesShip => kIsWeb;
