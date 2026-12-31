part of 'js_app_engine.dart';

extension JsAppEngineCapabilityBridges on JsAppEngine {
  /// `jsr.fa.calendar({date, days})` → `{events: [...]}` — system calendar
  /// access, gated on the `calendar` permission.
  Future<Map<String, Object?>> _calendarEvents(
    Map<String, Object?> args,
  ) async {
    final api = await _gatedCalendar();
    final range = calendarRange(
      date: args['date']?.toString(),
      days: (args['days'] as num?)?.toInt(),
    );
    final events = await api.events(start: range.start, end: range.end);
    return {
      'events': [
        for (final event in events)
          {
            'id': event.id,
            'title': event.title,
            'startMs': event.start.millisecondsSinceEpoch,
            'endMs': event.end.millisecondsSinceEpoch,
            'allDay': event.allDay,
            if (event.calendar != null) 'calendar': event.calendar,
            if (event.location != null) 'location': event.location,
            if (event.notes != null) 'notes': event.notes,
            if (event.url != null) 'url': event.url,
            if (event.alarms != null) 'alarms': event.alarms,
            if (event.recurrence case final rule?)
              'recurrence': {
                'frequency': rule.frequency,
                'interval': rule.interval,
                if (rule.daysOfWeek != null) 'daysOfWeek': rule.daysOfWeek,
                if (rule.daysOfMonth != null) 'daysOfMonth': rule.daysOfMonth,
                if (rule.until != null) 'until': calendarDayLabel(rule.until!),
                if (rule.count != null) 'count': rule.count,
              },
          },
      ],
    };
  }

  /// `jsr.fa.calendar.create({title, date, startHour, endHour, allDay,
  /// location, notes, url, calendar, alarms, recurrence})` → `{id}` —
  /// same `calendar` permission gate.
  Future<Map<String, Object?>> _calendarCreate(
    Map<String, Object?> args,
  ) async {
    final api = await _gatedCalendar();
    final title = (args['title'] ?? '').toString().trim();
    if (title.isEmpty) throw StateError('title is required');
    final slot = calendarSlot(
      date: args['date']?.toString(),
      startHour: args['startHour'] as num?,
      endHour: args['endHour'] as num?,
      allDay: args['allDay'] == true,
    );
    final id = await api.createEvent(
      title: title,
      start: slot.start,
      end: slot.end,
      allDay: slot.allDay,
      calendar: args['calendar']?.toString(),
      location: args['location']?.toString(),
      notes: args['notes']?.toString(),
      url: args['url']?.toString(),
      alarms: parseCalendarAlarms(args['alarms']),
      recurrence: parseCalendarRecurrence(args['recurrence']).rule,
    );
    return {'id': id};
  }

  /// `jsr.fa.calendar.delete({id, span})` → `{deleted: true}`.
  Future<Map<String, Object?>> _calendarDelete(
    Map<String, Object?> args,
  ) async {
    final api = await _gatedCalendar();
    final id = (args['id'] ?? '').toString();
    if (id.isEmpty) throw StateError('id is required');
    await api.deleteEvent(id: id, span: parseCalendarSpan(args['span']));
    return {'deleted': true};
  }

  /// The permission gate every `jsr.fa.calendar*` bridge call shares:
  /// the `calendar` permission, a platform backend, and OS access.
  Future<CalendarApi> _gatedCalendar() async {
    if (!permissions.calendar) throw StateError(_denied('calendar'));
    final api = calendar ?? createCalendarService();
    if (!await api.isAvailable) {
      throw StateError('calendar is not available on this platform');
    }
    return _grantedCalendarAccess(api);
  }

  /// The OS-access arm of the calendar gate (gh-1848 split): a denied
  /// request rejects with the system privacy settings pointer.
  Future<CalendarApi> _grantedCalendarAccess(CalendarApi api) async {
    if (!await api.requestAccess()) {
      throw StateError(
        'calendar access was denied — enable it in the system privacy '
        'settings (Privacy & Security → Calendars)',
      );
    }
    return api;
  }

  /// `jsr.fa.contacts.delete({id})` → `{deleted: true}`.
  Future<Map<String, Object?>> _contactsDelete(
    Map<String, Object?> args,
  ) async {
    final api = await _gatedContacts();
    final id = (args['id'] ?? '').toString();
    if (id.isEmpty) throw StateError('id is required');
    await api.deleteContact(id: id);
    return {'deleted': true};
  }

  /// The permission gate every `jsr.fa.contacts.*` bridge call shares:
  /// the `contacts` permission, a platform backend, and OS access.
  Future<ContactApi> _gatedContacts() async {
    if (!permissions.contacts) throw StateError(_denied('contacts'));
    final api = contacts ?? createContactService();
    if (!await api.isAvailable) {
      throw StateError('contacts are not available on this platform');
    }
    return _grantedContactsAccess(api);
  }

  /// The OS-access arm of the contacts gate (gh-1848 split): a denied
  /// request rejects with the system privacy settings pointer.
  Future<ContactApi> _grantedContactsAccess(ContactApi api) async {
    if (!await api.requestAccess()) {
      throw StateError(
        'contacts access was denied — enable it in the system privacy '
        'settings (Privacy & Security → Contacts)',
      );
    }
    return api;
  }

  /// `jsr.fa.health.summary({days?})` → `{steps, restingHeartRate,
  /// sleepHours}` (each a list of {date, value} day entries) — read-only
  /// health data, gated on the `health` permission.
  Future<Map<String, Object?>> _healthSummary(Map<String, Object?> args) async {
    final api = await _gatedHealth();
    final summary = await api.summary(days: healthDays(args['days'] as num?));
    List<Map<String, Object?>> entries(List<HealthSample> samples) => [
      for (final sample in samples)
        {'date': sample.date, 'value': sample.value},
    ];
    return {
      'steps': entries(summary.steps),
      'restingHeartRate': entries(summary.restingHeartRate),
      'sleepHours': entries(summary.sleepHours),
    };
  }

  /// The permission gate every `jsr.fa.health.*` bridge call shares:
  /// the `health` permission, a platform backend, and OS access.
  Future<HealthApi> _gatedHealth() async {
    if (!permissions.health) throw StateError(_denied('health'));
    final api = health ?? createHealthService();
    if (!await api.isAvailable) {
      throw StateError('health data is not available on this platform');
    }
    return _grantedHealthAccess(api);
  }

  /// The OS-access arm of the health gate (gh-1848 split): a denied
  /// request rejects with the Health app pointer.
  Future<HealthApi> _grantedHealthAccess(HealthApi api) async {
    if (!await api.requestAccess()) {
      throw StateError(
        'health access was denied — enable it in the Health app '
        '(profile picture → Apps → Fa)',
      );
    }
    return api;
  }

  /// `jsr.fa.home.*` (and the legacy `homekit.<action>`) bridge calls,
  /// gated on the `homekit` permission. Actions: `homes` → `{homes: [{id,
  /// name, primary, roomCount, accessoryCount}]}`, `rooms` {homeId?} →
  /// `{rooms: [{id, name, homeName, accessoryCount}]}`, `list` {homeId?,
  /// roomId?} → `{accessories: [...]}` (each with the flat isOn/brightness/
  /// targetTemperature conveniences plus an ordered `services` array of
  /// {index, type, name, state, characteristics: [{type, value?, readable,
  /// writable}]}, where `state` carries the per-service endpoint state:
  /// power/brightness/hue/saturation/colorTemperature/currentPosition/
  /// targetPosition/active/activeIdentifier/identifier/obstructionDetected),
  /// `read` {id} → `{accessory: ...}` with fresh values, `write` {id, type,
  /// value} → `{written: true}` (ANY writable characteristic by HomeKit
  /// type string), `scenes` {homeId?} → `{scenes: [{id, name, homeName,
  /// actionCount, executing}]}`, `executeScene` {id} → `{executed: true}`,
  /// and the thin aliases `setPower` {id, on}, `setBrightness` {id, value},
  /// `setTemperature` {id, celsius}. Every write accepts optional
  /// {name, room} narrowing for duplicate bridge ids (see
  /// [HomeApi.setPower]) and the optional service selector
  /// {serviceIndex, serviceName, serviceType} to address one endpoint of a
  /// multi-service accessory (gh-2874); without a selector exactly one
  /// service may carry the characteristic, otherwise the native side
  /// answers an explicit ambiguous error listing the endpoints. List sizes
  /// and failures are mirrored into [AppLog] under the `home` tag.
  Future<Map<String, Object?>> _homeCall(
    String action,
    Map<String, Object?> args,
  ) async {
    final api = await _gatedHome();
    try {
      final handler = _homeActions[action];
      if (handler == null) throw StateError('unknown home action "$action"');
      return await handler(api, args);
    } on Object catch (error) {
      AppLog.i('home', 'bridge $action failed: $error');
      rethrow;
    }
  }

  /// Test seam over [_homeCall]: the host-side dispatcher runs against an
  /// injected [HomeApi] without a live JS engine, so every per-action
  /// handler stays covered on runners where the live-engine suite is
  /// skip-guarded (see the engine test's `_engineSkip`).
  @visibleForTesting
  Future<Map<String, Object?>> homeCallForTest(
    String action,
    Map<String, Object?> args,
  ) => _homeCall(action, args);
  Future<Map<String, Object?>> _homeHomes(
    HomeApi api,
    Map<String, Object?> args,
  ) async {
    final homes = await api.listHomes();
    AppLog.i('home', 'bridge homes → ${homes.length}');
    return {
      'homes': [
        for (final home in homes)
          {
            'id': home.id,
            'name': home.name,
            'primary': home.primary,
            'roomCount': home.roomCount,
            'accessoryCount': home.accessoryCount,
          },
      ],
    };
  }

  Future<Map<String, Object?>> _homeRooms(
    HomeApi api,
    Map<String, Object?> args,
  ) async {
    final rooms = await api.listRooms(homeId: _optionalString(args, 'homeId'));
    AppLog.i('home', 'bridge rooms → ${rooms.length}');
    return {
      'rooms': [
        for (final room in rooms)
          {
            'id': room.id,
            'name': room.name,
            'homeName': room.homeName,
            'accessoryCount': room.accessoryCount,
          },
      ],
    };
  }

  Future<Map<String, Object?>> _homeList(
    HomeApi api,
    Map<String, Object?> args,
  ) async {
    final accessories = await api.listAccessories(
      homeId: _optionalString(args, 'homeId'),
      roomId: _optionalString(args, 'roomId'),
    );
    AppLog.i('home', 'bridge list → ${accessories.length} accessories');
    return {
      'accessories': [
        for (final accessory in accessories) _homeAccessoryMap(accessory),
      ],
    };
  }

  Future<Map<String, Object?>> _homeRead(
    HomeApi api,
    Map<String, Object?> args,
  ) async {
    return {
      'accessory': _homeAccessoryMap(
        await api.readAccessory(id: _requiredId(args)),
      ),
    };
  }

  Future<Map<String, Object?>> _homeWrite(
    HomeApi api,
    Map<String, Object?> args,
  ) async {
    final id = _requiredId(args);
    final type = (args['type'] ?? '').toString();
    if (type.isEmpty) throw StateError('type is required');
    final value = args['value'];
    if (value == null) throw StateError('value is required');
    await api.writeCharacteristic(
      id: id,
      type: type,
      value: value,
      name: _optionalString(args, 'name'),
      room: _optionalString(args, 'room'),
      serviceIndex: _optionalIndex(args, 'serviceIndex'),
      serviceName: _optionalString(args, 'serviceName'),
      serviceType: _optionalString(args, 'serviceType'),
    );
    return {'written': true};
  }

  Future<Map<String, Object?>> _homeScenes(
    HomeApi api,
    Map<String, Object?> args,
  ) async {
    final scenes = await api.listScenes(
      homeId: _optionalString(args, 'homeId'),
    );
    AppLog.i('home', 'bridge scenes → ${scenes.length}');
    return {
      'scenes': [
        for (final scene in scenes)
          {
            'id': scene.id,
            'name': scene.name,
            'homeName': scene.homeName,
            'actionCount': scene.actionCount,
            'executing': scene.executing,
          },
      ],
    };
  }

  Future<Map<String, Object?>> _homeExecuteScene(
    HomeApi api,
    Map<String, Object?> args,
  ) async {
    await api.executeScene(id: _requiredId(args));
    return {'executed': true};
  }

  Future<Map<String, Object?>> _homeSetPower(
    HomeApi api,
    Map<String, Object?> args,
  ) async {
    final id = _requiredId(args);
    final on = args['on'] == true;
    await api.setPower(
      id: id,
      on: on,
      name: _optionalString(args, 'name'),
      room: _optionalString(args, 'room'),
      serviceIndex: _optionalIndex(args, 'serviceIndex'),
      serviceName: _optionalString(args, 'serviceName'),
      serviceType: _optionalString(args, 'serviceType'),
    );
    return {'on': on};
  }

  Future<Map<String, Object?>> _homeSetBrightness(
    HomeApi api,
    Map<String, Object?> args,
  ) async {
    final id = _requiredId(args);
    final value = homeBrightness(args['value'] as num?);
    await api.setBrightness(
      id: id,
      value: value,
      name: _optionalString(args, 'name'),
      room: _optionalString(args, 'room'),
      serviceIndex: _optionalIndex(args, 'serviceIndex'),
      serviceName: _optionalString(args, 'serviceName'),
      serviceType: _optionalString(args, 'serviceType'),
    );
    return {'brightness': value};
  }

  Future<Map<String, Object?>> _homeSetTemperature(
    HomeApi api,
    Map<String, Object?> args,
  ) async {
    final id = _requiredId(args);
    final celsius = homeTemperature(args['celsius'] as num?);
    await api.setTargetTemperature(
      id: id,
      celsius: celsius,
      name: _optionalString(args, 'name'),
      room: _optionalString(args, 'room'),
      serviceIndex: _optionalIndex(args, 'serviceIndex'),
      serviceName: _optionalString(args, 'serviceName'),
      serviceType: _optionalString(args, 'serviceType'),
    );
    return {'temperature': celsius};
  }

  /// One accessory as the bridge map: the flat conveniences plus the full
  /// service/characteristic breakdown (each service carries its `index`
  /// selector identity and the derived endpoint `state`).
  Map<String, Object?> _homeAccessoryMap(HomeAccessory accessory) => {
    'id': accessory.id,
    'name': accessory.name,
    'room': accessory.room,
    'homeName': accessory.homeName,
    'category': accessory.category,
    'reachable': accessory.reachable,
    if (accessory.isOn != null) 'isOn': accessory.isOn,
    if (accessory.brightness != null) 'brightness': accessory.brightness,
    if (accessory.targetTemperature != null)
      'targetTemperature': accessory.targetTemperature,
    'services': [
      for (final service in accessory.services)
        {
          'index': service.index,
          'type': service.type,
          'name': service.name,
          'state': homeServiceStateMap(service),
          'characteristics': [
            for (final characteristic in service.characteristics)
              {
                'type': characteristic.type,
                if (characteristic.value != null) 'value': characteristic.value,
                'readable': characteristic.readable,
                'writable': characteristic.writable,
              },
          ],
        },
    ],
  };

  /// The required `id` argument every single-accessory home call shares.
  String _requiredId(Map<String, Object?> args) {
    final id = (args['id'] ?? '').toString();
    if (id.isEmpty) throw StateError('id is required');
    return id;
  }

  /// An optional string argument, null when missing or empty.
  String? _optionalString(Map<String, Object?> args, String key) {
    final value = (args[key] ?? '').toString();
    return value.isEmpty ? null : value;
  }

  /// An optional int argument (service selectors); a non-int or fractional
  /// value is a caller bug and throws.
  int? _optionalIndex(Map<String, Object?> args, String key) {
    final value = args[key];
    if (value == null) return null;
    if (value is num) {
      if (value % 1 != 0) throw StateError('$key must be an integer');
      return value.toInt();
    }
    final parsed = int.tryParse(value.toString());
    if (parsed == null) throw StateError('$key must be an integer');
    return parsed;
  }

  /// The permission gate every `jsr.fa.home.*` bridge call shares: the
  /// `homekit` permission, a platform backend, and OS access.
  Future<HomeApi> _gatedHome() async {
    if (!permissions.homekit) throw StateError(_denied('homekit'));
    final api = home ?? createHomeService();
    if (!await api.isAvailable) {
      throw StateError('home control is not available on this platform');
    }
    if (!await api.requestAccess()) {
      throw StateError(
        'home access was denied — enable it in the system privacy '
        'settings (Privacy & Security → HomeKit)',
      );
    }
    return api;
  }

  /// `jsr.fa.asr.record({seconds?})` → `{path, durationMs, sampleRate}` —
  /// records `seconds` (1–[asrMaxRecordSeconds], default 10) from the
  /// microphone into a temporary .m4a, gated on the `microphone`
  /// permission.
  Future<Map<String, Object?>> _asrRecord(Map<String, Object?> args) async {
    final api = await _gatedAsr();
    if (_asrStopSignal != null) {
      throw StateError('a recording is already in progress');
    }
    final seconds = asrRecordSeconds(args['seconds'] as num?);
    await api.startRecording();
    final stop = Completer<void>();
    _asrStopSignal = stop;
    try {
      // The max-seconds guard OR an explicit jsr.fa.asr.stop() — whichever
      // comes first — ends the take.
      await Future.any<void>([
        Future<void>.delayed(Duration(seconds: seconds)),
        stop.future,
      ]);
    } finally {
      if (identical(_asrStopSignal, stop)) _asrStopSignal = null;
    }
    final recording = await api.stopRecording();
    return {
      'path': recording.path,
      'durationMs': recording.durationMs,
      'sampleRate': recording.sampleRate,
    };
  }

  /// `jsr.fa.asr.transcribe({path})` → `{text}` — transcribes a recording
  /// (or any readable audio file) through the configured OpenAI-compatible
  /// endpoint; without one the call answers with an actionable error.
  Future<Map<String, Object?>> _asrTranscribe(Map<String, Object?> args) async {
    final api = await _gatedAsr();
    final path = (args['path'] ?? '').toString();
    if (path.isEmpty) throw StateError('path is required');
    final transcriber = asrTranscriber;
    if (transcriber == null) throw StateError(asrNoEndpointMessage);
    final bytes = await api.readRecording(path);
    final filename = path.split(RegExp(r'[/\\]')).last;
    return {
      'text': await transcriber.transcribe(bytes: bytes, filename: filename),
    };
  }

  /// The permission gate every `jsr.fa.asr.*` bridge call shares: the
  /// `microphone` permission, a platform backend, and OS access.
  Future<AsrApi> _gatedAsr() async {
    if (!permissions.microphone) throw StateError(_denied('microphone'));
    final api = asr ?? createAsrService();
    if (!await api.isAvailable) {
      throw StateError(
        'microphone recording is not available on this platform',
      );
    }
    return _grantedAsrAccess(api);
  }

  /// The OS-access arm of the microphone gate (gh-1848 split): a denied
  /// request rejects with the system privacy settings pointer.
  Future<AsrApi> _grantedAsrAccess(AsrApi api) async {
    if (!await api.requestAccess()) {
      throw StateError(
        'microphone access was denied — enable it in the system privacy '
        'settings (Privacy & Security → Microphone)',
      );
    }
    return api;
  }

  /// `jsr.fa.notify.schedule({title, body?, delaySeconds?})` → `{id}` —
  /// schedules a local notification (immediate, or after `delaySeconds`;
  /// never repeating), gated on the `notifications` permission.
  Future<Map<String, Object?>> _notifySchedule(
    Map<String, Object?> args,
  ) async {
    final api = await _gatedNotify();
    final title = (args['title'] ?? '').toString().trim();
    if (title.isEmpty) throw StateError('title is required');
    final delay = (args['delaySeconds'] as num?)?.toDouble() ?? 0;
    if (delay < 0) throw StateError('delaySeconds must be >= 0');
    final id = await api.schedule(
      title: title,
      body: args['body']?.toString(),
      delaySeconds: delay,
    );
    return {'id': id};
  }

  /// `jsr.fa.notify.cancel({id})` → `{cancelled: true}`.
  Future<Map<String, Object?>> _notifyCancel(Map<String, Object?> args) async {
    final api = await _gatedNotify();
    final id = (args['id'] ?? '').toString();
    if (id.isEmpty) throw StateError('id is required');
    await api.cancel(id: id);
    return {'cancelled': true};
  }

  /// The permission gate every `jsr.fa.notify.*` bridge call shares: the
  /// `notifications` permission, a platform backend, and OS access.
  Future<NotifyApi> _gatedNotify() async {
    if (!permissions.notifications) throw StateError(_denied('notifications'));
    final api = notify ?? createNotifyService();
    if (!await api.isAvailable) {
      throw StateError(
        'local notifications are not available on this platform',
      );
    }
    return _grantedNotifyAccess(api);
  }

  /// The OS-access arm of the notifications gate (gh-1848 split): a
  /// denied request rejects with the system settings pointer.
  Future<NotifyApi> _grantedNotifyAccess(NotifyApi api) async {
    if (!await api.requestAccess()) {
      throw StateError(
        'notification access was denied — enable it in the system settings '
        '(System Settings → Notifications → Fa)',
      );
    }
    return api;
  }

  /// `jsr.fa.media.generateImage({prompt, size?})` → `{path, bytes,
  /// detail}` — image generation on the configured imageGeneration
  /// endpoint, gated on the `media` permission.
  Future<Map<String, Object?>> _mediaGenerateImage(
    Map<String, Object?> args,
  ) async {
    final gateway = _gatedMedia();
    final file = await gateway.generateImage(
      prompt: (args['prompt'] ?? '').toString(),
      size: args['size']?.toString(),
    );
    return file.toBridgeJson();
  }

  /// `jsr.fa.media.speak({text, voice?})` → `{path, bytes, detail}` —
  /// text-to-speech on the configured audioTts endpoint, same gate.
  Future<Map<String, Object?>> _mediaSpeak(Map<String, Object?> args) async {
    final gateway = _gatedMedia();
    final file = await gateway.speak(
      text: (args['text'] ?? '').toString(),
      voice: args['voice']?.toString(),
    );
    return file.toBridgeJson();
  }

  /// `jsr.fa.media.generateMusic({prompt, seconds?})` → `{path, bytes,
  /// detail}` — music on the configured musicGeneration endpoint, same
  /// gate.
  Future<Map<String, Object?>> _mediaGenerateMusic(
    Map<String, Object?> args,
  ) async {
    final gateway = _gatedMedia();
    final file = await gateway.generateMusic(
      prompt: (args['prompt'] ?? '').toString(),
      seconds: (args['seconds'] as num?)?.toInt(),
    );
    return file.toBridgeJson();
  }

  /// `jsr.fa.media.generateVideo({prompt, seconds?, size?})` → `{path,
  /// bytes, detail}` — video on the configured videoGeneration endpoint,
  /// same gate. Generation is asynchronous (the gateway polls the job), so
  /// the promise can take minutes to resolve.
  Future<Map<String, Object?>> _mediaGenerateVideo(
    Map<String, Object?> args,
  ) async {
    final gateway = _gatedMedia();
    final file = await gateway.generateVideo(
      prompt: (args['prompt'] ?? '').toString(),
      seconds: (args['seconds'] as num?)?.toInt(),
      size: args['size']?.toString(),
    );
    return file.toBridgeJson();
  }

  /// The sandbox-file guard of `media.readVideo` (gh-1848 split): the
  /// app-visible path must exist before the host mapping below.
  Future<void> _requireVideoFile(String path) async {
    final exists = await env.exists(path);
    if (exists.valueOrNull != true) {
      throw StateError('no such file: $path');
    }
  }

  /// The permission gate the `jsr.fa.media.*` generation calls share: the
  /// `media` permission plus a session media gateway (endpoint resolution
  /// errors come from the gateway itself, with actionable text).
  MediaGateway _gatedMedia() {
    if (!permissions.media) throw StateError(_denied('media'));
    final gateway = mediaGateway;
    if (gateway == null) {
      throw StateError(
        'media generation is not available in this session — connect a '
        'model in the Fa settings first',
      );
    }
    return gateway;
  }

  /// The permission gate the `jsr.fa.keys.list/get` calls share: the `keys`
  /// permission plus a session host-keys source.
  FaHostKeysSource _gatedKeys() {
    if (!permissions.keys) throw StateError(_denied('keys'));
    final source = keysSource;
    if (source == null) {
      throw StateError('host keys are not available in this session');
    }
    return source;
  }

  /// `jsr.fa.keys.list()` → `{keys: [...]}` — the NAMES of the host's
  /// available env keys, sorted; values never cross this call.
  Map<String, Object?> _keysList() {
    final names = _gatedKeys()().keys.toList()..sort();
    return {'keys': names};
  }

  /// `jsr.fa.keys.get({name})` → `{name, value}` — the value of ONE host
  /// env key by exact name; an unknown name is an actionable error (the
  /// caller should list first or request the key).
  Map<String, Object?> _keysGet(Map<String, Object?> args) {
    final source = _gatedKeys();
    final name = (args['name'] ?? '').toString();
    if (name.isEmpty) throw StateError('name is required');
    final value = source()[name];
    if (value == null) {
      throw StateError(
        'unknown host key "$name" — call jsr.fa.keys.list() for the '
        'available names, or jsr.fa.keys.request() to ask the user for it',
      );
    }
    return {'name': name, 'value': value};
  }

  /// The host's secret-prompt handler or an actionable setup error
  /// (gh-1848 split): without a prompt channel the user must add the key
  /// by hand.
  RequestSecretCallback _requireKeyRequestHandler() {
    final handler = keyRequestHandler;
    if (handler == null) {
      throw StateError(
        'this host cannot prompt for secrets — ask the user to add the key '
        'in the Fa settings Keys section',
      );
    }
    return handler;
  }

  /// The permission gate every `jsr.fa.theme.*` call shares: the `theme`
  /// manifest flag plus a session theme bridge (the host injects one only
  /// where it can render the consent prompt).
  FaThemeBridge _gatedTheme() {
    if (!permissions.theme) throw StateError(_denied('theme'));
    final bridge = themeBridge;
    if (bridge == null) {
      throw StateError(
        'theme packs are not available in this session — open a session '
        'screen that supports them',
      );
    }
    return bridge;
  }

  /// `jsr.fa.theme.list()` → `{packs: [...]}` — the installed packs as
  /// declarative descriptors (id, name, version, hasWallpaper,
  /// contrastWarnings). No colors cross the wire here; an app that wants
  /// the active palette reads `jsr.theme` (pushed by the host).
  Future<Map<String, Object?>> _themeList() async => {
    'packs': await _gatedTheme().listPacks(),
  };

  /// `jsr.fa.theme.current()` → `{pack: {...} | null}` — the active pack's
  /// descriptor, null for the stock Fa look.
  Future<Map<String, Object?>> _themeCurrent() async => {
    'pack': await _gatedTheme().currentPack(),
  };

  /// `jsr.fa.theme.apply({id})` → `{applied: true|false, reason?}` — asks
  /// the user; the host ALWAYS prompts (issue #169 security model). A
  /// declined prompt resolves `{applied: false, reason: 'denied'}` (a
  /// normal outcome, not an error); an unknown id rejects.
  Future<Map<String, Object?>> _themeApply(Map<String, Object?> args) async {
    final id = (args['id'] ?? '').toString().trim();
    if (id.isEmpty) throw StateError('id is required');
    return _gatedTheme().applyPack(id);
  }

  String _denied(String what) =>
      '$what permission is disabled for "${app.name}" '
      '(enable it in the app permissions)';
}
