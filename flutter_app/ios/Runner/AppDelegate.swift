import ActivityKit
import AVFoundation
import Contacts
import EventKit
import Flutter
import HealthKit
import HomeKit
import UIKit
import UserNotifications
import AuthenticationServices

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    registerBackgroundChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerCalendarChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerContactsChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerHealthChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerHomeChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerICloudChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerKeychainChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerLiveActivityChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerMicChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerNotifyChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerVideoChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerWebAuthSessionChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerClipboardFilesChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerProjectFolderChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerDuoLayoutChannel(messenger: engineBridge.applicationRegistrar.messenger())
    registerStreamAudioChannel(messenger: engineBridge.applicationRegistrar.messenger())
  }
}

/// The `fah/background` method channel: extended background execution via
/// `UIApplication.beginBackgroundTask`. `begin {name}` → the task id (or
/// -1 when the system refuses), `end {id}` releases it. An agent run
/// starts a task so the OS grants ~30 s of execution after the user
/// backgrounds the app mid-stream instead of suspending instantly.
private func registerBackgroundChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fah/background",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "begin":
      let name =
        (call.arguments as? [String: Any])?["name"] as? String ?? "agent-run"
      var taskId: UIBackgroundTaskIdentifier = .invalid
      taskId = UIApplication.shared.beginBackgroundTask(withName: name) {
        // Expiring: the OS revokes the time — end the task cleanly (the
        // Dart side ends its own on completion; this only covers the OS
        // force-expiry path).
        UIApplication.shared.endBackgroundTask(taskId)
      }
      if taskId == .invalid {
        result(-1)
      } else {
        result(taskId.rawValue)
      }
    case "end":
      if let id = (call.arguments as? [String: Any])?["id"] as? Int, id >= 0 {
        UIApplication.shared.endBackgroundTask(
          UIBackgroundTaskIdentifier(rawValue: id)
        )
      }
      result(nil)
    case "setIdleTimerDisabled":
      // Wakelock: an in-flight agent run must not let the phone lock
      // itself mid-stream (disabled=true). Cleared on run end.
      let disabled =
        (call.arguments as? [String: Any])?["disabled"] as? Bool ?? false
      UIApplication.shared.isIdleTimerDisabled = disabled
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}


/// The `fah/live_activity` method channel: an iOS Live Activity (Dynamic
/// Island + lock screen) mirroring the agent run status. `start
/// {sessionTitle, statusText}` requests an activity, `update {statusText,
/// isError, isDone}` refreshes ALL live activities of the type, `end` ends
/// them with immediate dismissal. No-ops below iOS 16.2 (ActivityKit's Live
/// Activity floor) — the Dart side treats every call as best-effort anyway.
private func registerLiveActivityChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fah/live_activity",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    guard #available(iOS 16.2, *) else {
      // Live Activities do not exist here; answer success so the Dart side
      // never has to branch on the OS version.
      result(call.method == "start" ? false : nil)
      return
    }
    switch call.method {
    case "start":
      let args = call.arguments as? [String: Any] ?? [:]
      result(liveActivityStart(args: args))
    case "update":
      let args = call.arguments as? [String: Any] ?? [:]
      liveActivityUpdate(args: args, result: result)
    case "end":
      liveActivityEnd(result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

/// Requests the agent-run Live Activity; false when the user disabled Live
/// Activities for the app or the request failed.
@available(iOS 16.2, *)
private func liveActivityStart(args: [String: Any]) -> Bool {
  guard ActivityAuthorizationInfo().areActivitiesEnabled else { return false }
  // One run at a time reads best in the island: replace any stragglers from
  // a previous run the Dart side never got to end (e.g. a killed app).
  let state = FaLiveActivityAttributes.ContentState(
    statusText: args["statusText"] as? String ?? "working…",
    isError: false,
    isDone: false,
  )
  for activity in Activity<FaLiveActivityAttributes>.activities {
    Task { await activity.end(nil, dismissalPolicy: .immediate) }
  }
  let attributes = FaLiveActivityAttributes(
    sessionTitle: args["sessionTitle"] as? String ?? "Fa agent",
  )
  do {
    if #available(iOS 18.0, *) {
      _ = try Activity.request(
        attributes: attributes,
        content: ActivityContent(state: state, staleDate: nil),
        pushType: nil,
      )
    } else {
      _ = try Activity.request(
        attributes: attributes,
        contentState: state,
        pushType: nil,
      )
    }
    return true
  } catch {
    return false
  }
}

/// Pushes the new state to every live activity of the type.
@available(iOS 16.2, *)
private func liveActivityUpdate(args: [String: Any], result: @escaping FlutterResult) {
  let state = FaLiveActivityAttributes.ContentState(
    statusText: args["statusText"] as? String ?? "",
    isError: args["isError"] as? Bool ?? false,
    isDone: args["isDone"] as? Bool ?? false,
  )
  Task {
    let content = ActivityContent(state: state, staleDate: nil)
    for activity in Activity<FaLiveActivityAttributes>.activities {
      await activity.update(content)
    }
    result(nil)
  }
}

/// Ends every live activity of the type, dismissing it immediately.
@available(iOS 16.2, *)
private func liveActivityEnd(result: @escaping FlutterResult) {
  Task {
    for activity in Activity<FaLiveActivityAttributes>.activities {
      await activity.end(nil, dismissalPolicy: .immediate)
    }
    result(nil)
  }
}

/// The `fah/icloud` method channel: iCloud Drive ubiquity container access
/// for the session/apps sync. `containerUrl` → the absolute path of the
/// container's Documents directory, or nil when iCloud is unavailable (not
/// signed in, or the iCloud capability/container id missing from the
/// provisioning profile). `syncStatus` → {available, containerUrl?}. The
/// file copy itself happens Dart-side once the container URL is known.
/// `excludeFromBackup` {path} → the number of items marked, marking a file
/// or directory subtree excluded from iCloud device backups
/// (`NSURLIsExcludedFromBackupKey`) — the secret-store policy of issue #329
/// E4 for trees that live outside the keychain (the sandbox `.dap` hub
/// config holds the hub clientSecret and identity/channel keys).
private func registerICloudChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fah/icloud",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "containerUrl":
      iCloudContainerDocumentsPath { path in result(path) }
    case "syncStatus":
      iCloudContainerDocumentsPath { path in
        result(["available": path != nil, "containerUrl": path as Any])
      }
    case "excludeFromBackup":
      let args = call.arguments as? [String: Any] ?? [:]
      guard let path = args["path"] as? String, !path.isEmpty else {
        result(
          FlutterError(
            code: "bad_args",
            message: "path is required",
            details: nil
          )
        )
        return
      }
      iCloudExcludeFromBackup(path: path, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

/// Marks [path] and everything under it excluded from iCloud device backups.
///
/// The flag is set on the directory AND every existing descendant: the OS
/// excludes a flagged directory's subtree at backup time, but an app
/// upgrade can point this call at a directory that already has content, and
/// re-marking is idempotent and cheap at this scale. Answers the number of
/// items marked; a partial failure answers `exclude_failed` (the caller
/// logs — exclusion is hardening, never a boot precondition).
private func iCloudExcludeFromBackup(path: String, result: @escaping FlutterResult) {
  DispatchQueue.global(qos: .utility).async {
    let fm = FileManager.default
    var isDirectory: ObjCBool = false
    guard fm.fileExists(atPath: path, isDirectory: &isDirectory) else {
      DispatchQueue.main.async {
        result(
          FlutterError(
            code: "not_found",
            message: "no file at \(path)",
            details: nil
          )
        )
      }
      return
    }
    var targets = [URL(fileURLWithPath: path, isDirectory: isDirectory.boolValue)]
    if isDirectory.boolValue,
      let enumerator = fm.enumerator(
        at: targets[0],
        includingPropertiesForKeys: nil
      ) {
      targets.append(contentsOf: enumerator.allObjects.compactMap { $0 as? URL })
    }
    do {
      for var url in targets {
        let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        if values.isExcludedFromBackup != true {
          var resourceValues = URLResourceValues()
          resourceValues.isExcludedFromBackup = true
          try url.setResourceValues(resourceValues)
        }
      }
      DispatchQueue.main.async { result(targets.count) }
    } catch {
      DispatchQueue.main.async {
        result(
          FlutterError(
            code: "exclude_failed",
            message: error.localizedDescription,
            details: nil
          )
        )
      }
    }
  }
}

/// Resolves the ubiquity container's Documents directory, answering on the
/// main thread. The lookup can block on first call, so it runs off the main
/// thread. Nil when the iCloud capability or a signed-in account is missing.
private func iCloudContainerDocumentsPath(completion: @escaping (String?) -> Void) {
  DispatchQueue.global(qos: .userInitiated).async {
    let url = FileManager.default.url(forUbiquityContainerIdentifier: nil)
    let path = url?.appendingPathComponent("Documents").path
    DispatchQueue.main.async { completion(path) }
  }
}

/// The `fah/keychain` method channel: app-scoped Keychain storage for API
/// keys (service `fa.app`). Methods: `isAvailable`, `readAll` (every entry
/// as a name→value map), `set` {name, value}, and `delete` {name}. Values
/// never leave the device (AfterFirstUnlockThisDeviceOnly — no iCloud
/// backup of secrets).
private func registerKeychainChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fah/keychain",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "isAvailable":
      result(true)
    case "readAll":
      result(keychainReadAll())
    case "set":
      let args = call.arguments as? [String: Any] ?? [:]
      result(
        keychainSet(
          name: args["name"] as? String ?? "",
          value: args["value"] as? String ?? "",
        ),
      )
    case "delete":
      let args = call.arguments as? [String: Any] ?? [:]
      result(keychainDelete(name: args["name"] as? String ?? ""))
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

private let keychainService = "fa.app"

private func keychainQuery(_ name: String? = nil) -> [String: Any] {
  var query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: keychainService,
  ]
  if let name = name { query[kSecAttrAccount as String] = name }
  return query
}

private func keychainReadAll() -> [String: String] {
  // Keep this identical to the macOS implementation: list attributes first
  // and fetch each value with a single-item data query. The combined
  // kSecReturnData + kSecMatchLimitAll query fails with errSecParam on
  // macOS, and the two-step form works on both platforms.
  var query = keychainQuery()
  query[kSecReturnAttributes as String] = true
  query[kSecMatchLimit as String] = kSecMatchLimitAll
  var item: CFTypeRef?
  guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
    let entries = item as? [[String: Any]]
  else { return [:] }
  var out: [String: String] = [:]
  for entry in entries {
    guard let account = entry[kSecAttrAccount as String] as? String else { continue }
    var dataQuery = keychainQuery(account)
    dataQuery[kSecReturnData as String] = true
    dataQuery[kSecMatchLimit as String] = kSecMatchLimitOne
    var data: CFTypeRef?
    if SecItemCopyMatching(dataQuery as CFDictionary, &data) == errSecSuccess,
      let bytes = data as? Data,
      let value = String(data: bytes, encoding: .utf8)
    {
      out[account] = value
    }
  }
  return out
}

private func keychainSet(name: String, value: String) -> Bool {
  guard !name.isEmpty, let data = value.data(using: .utf8) else { return false }
  let query = keychainQuery(name)
  let attrs: [String: Any] = [
    kSecValueData as String: data,
    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
  ]
  let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
  if status == errSecItemNotFound {
    var add = query
    add[kSecValueData as String] = data
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
  }
  return status == errSecSuccess
}

private func keychainDelete(name: String) -> Bool {
  let status = SecItemDelete(keychainQuery(name) as CFDictionary)
  return status == errSecSuccess || status == errSecItemNotFound
}

/// Shared store for the `fah/calendar` channel (EventKit wants a long-lived
/// EKEventStore instance).
private let calendarEventStore = EKEventStore()

/// The `fah/calendar` method channel: access to the user's system calendar
/// via EventKit. Methods: `isAvailable`, `requestAccess`, `events` with
/// {startMs, endMs} returning a list of event maps, `calendars` listing the
/// event calendars, plus the write methods `createEvent` / `updateEvent` /
/// `deleteEvent` (recurrence, alarms, url, span supported).
private func registerCalendarChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fah/calendar",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "isAvailable":
      result(true)
    case "requestAccess":
      requestCalendarAccess(result: result)
    case "events":
      let args = call.arguments as? [String: Any] ?? [:]
      let startMs = (args["startMs"] as? NSNumber)?.int64Value ?? 0
      let endMs = (args["endMs"] as? NSNumber)?.int64Value ?? 0
      result(calendarEvents(startMs: startMs, endMs: endMs))
    case "calendars":
      result(calendarCalendars())
    case "createEvent":
      let args = call.arguments as? [String: Any] ?? [:]
      result(calendarCreateEvent(args: args))
    case "updateEvent":
      let args = call.arguments as? [String: Any] ?? [:]
      result(calendarUpdateEvent(args: args))
    case "deleteEvent":
      let args = call.arguments as? [String: Any] ?? [:]
      result(calendarDeleteEvent(args: args))
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

/// Requests full access to events (iOS 17+ API; the legacy requestAccess on
/// older systems). The OS shows its prompt at most once.
private func requestCalendarAccess(result: @escaping FlutterResult) {
  if #available(iOS 17.0, *) {
    calendarEventStore.requestFullAccessToEvents { granted, _ in
      DispatchQueue.main.async { result(granted) }
    }
  } else {
    calendarEventStore.requestAccess(to: .event) { granted, _ in
      DispatchQueue.main.async { result(granted) }
    }
  }
}

/// Events overlapping [startMs, endMs) as Flutter-friendly maps; empty when
/// access is not granted (the Dart side requests access before calling).
private func calendarEvents(startMs: Int64, endMs: Int64) -> [[String: Any]] {
  let status = EKEventStore.authorizationStatus(for: .event)
  let authorized: Bool
  if #available(iOS 17.0, *) {
    authorized = status == .fullAccess
  } else {
    authorized = status == .authorized
  }
  guard authorized, endMs > startMs else { return [] }
  let start = Date(timeIntervalSince1970: TimeInterval(startMs) / 1000)
  let end = Date(timeIntervalSince1970: TimeInterval(endMs) / 1000)
  let predicate = calendarEventStore.predicateForEvents(
    withStart: start,
    end: end,
    calendars: nil,
  )
  return calendarEventStore.events(matching: predicate).map { event in
    var map: [String: Any] = [
      "id": event.eventIdentifier ?? "",
      "title": event.title ?? "",
      "startMs": Int64(event.startDate.timeIntervalSince1970 * 1000),
      "endMs": Int64(event.endDate.timeIntervalSince1970 * 1000),
      "allDay": event.isAllDay,
    ]
    if let calendar = event.calendar?.title { map["calendar"] = calendar }
    if let location = event.location { map["location"] = location }
    if let notes = event.notes { map["notes"] = notes }
    if let url = event.url { map["url"] = url.absoluteString }
    if let alarms = event.alarms, !alarms.isEmpty {
      // Minutes BEFORE the start (relativeOffset is negative seconds).
      map["alarms"] = alarms.map { Int((-$0.relativeOffset) / 60) }
    }
    if let rule = event.recurrenceRules?.first {
      map["recurrence"] = calendarRecurrenceSummary(rule)
    }
    return map
  }
}

/// The event calendars as Flutter-friendly maps ({title, source, writable});
/// empty when access is not granted.
private func calendarCalendars() -> [[String: Any]] {
  guard calendarWriteAccessGranted() else { return [] }
  return calendarEventStore.calendars(for: .event).map { calendar in
    [
      "title": calendar.title,
      "source": calendar.source.title,
      "writable": calendar.allowsContentModifications,
    ]
  }
}

/// Compact recurrence summary for the `events` map: {frequency, interval,
/// daysOfWeek?, daysOfMonth?, untilMs?|count?} — the Dart side renders it.
private func calendarRecurrenceSummary(_ rule: EKRecurrenceRule) -> [String: Any] {
  var summary: [String: Any] = ["interval": max(1, rule.interval)]
  switch rule.frequency {
  case .daily: summary["frequency"] = "daily"
  case .weekly: summary["frequency"] = "weekly"
  case .monthly: summary["frequency"] = "monthly"
  case .yearly: summary["frequency"] = "yearly"
  @unknown default: summary["frequency"] = "daily"
  }
  if let days = rule.daysOfTheWeek, !days.isEmpty {
    summary["daysOfWeek"] = days.map { calendarWeekdayCode($0.dayOfTheWeek) }
  }
  if let days = rule.daysOfTheMonth, !days.isEmpty {
    summary["daysOfMonth"] = days.map { $0.intValue }
  }
  if let end = rule.recurrenceEnd {
    if let date = end.endDate {
      summary["untilMs"] = Int64(date.timeIntervalSince1970 * 1000)
    } else if end.occurrenceCount > 0 {
      summary["count"] = end.occurrenceCount
    }
  }
  return summary
}

/// Two-letter weekday code (`MO`..`SU`) matching the Dart-side convention.
private func calendarWeekdayCode(_ weekday: EKWeekday) -> String {
  switch weekday {
  case .monday: return "MO"
  case .tuesday: return "TU"
  case .wednesday: return "WE"
  case .thursday: return "TH"
  case .friday: return "FR"
  case .saturday: return "SA"
  case .sunday: return "SU"
  @unknown default: return "MO"
  }
}

/// Whether the store may write events — the same full-access check the
/// read path applies (iOS 17+ API; legacy status on older systems).
private func calendarWriteAccessGranted() -> Bool {
  let status = EKEventStore.authorizationStatus(for: .event)
  if #available(iOS 17.0, *) {
    return status == .fullAccess
  }
  return status == .authorized
}

/// Applies the shared write fields ({title, startMs, endMs, allDay,
/// calendar, location, notes, url, alarms, recurrence|removeRecurrence}) to
/// [event]; only present keys are applied. A present alarms list REPLACES
/// the alarms ([] clears them); a present recurrence map replaces the rule
/// and removeRecurrence=true drops it.
private func calendarApplyWriteFields(args: [String: Any], to event: EKEvent) {
  if let title = args["title"] as? String { event.title = title }
  if let startMs = (args["startMs"] as? NSNumber)?.int64Value {
    event.startDate = Date(timeIntervalSince1970: TimeInterval(startMs) / 1000)
  }
  if let endMs = (args["endMs"] as? NSNumber)?.int64Value {
    event.endDate = Date(timeIntervalSince1970: TimeInterval(endMs) / 1000)
  }
  if let allDay = args["allDay"] as? Bool { event.isAllDay = allDay }
  if let location = args["location"] as? String { event.location = location }
  if let notes = args["notes"] as? String { event.notes = notes }
  if let urlString = args["url"] as? String {
    event.url = urlString.isEmpty ? nil : URL(string: urlString)
  }
  if let minutes = args["alarms"] as? [NSNumber] {
    event.alarms = minutes.map { EKAlarm(relativeOffset: -$0.doubleValue * 60) }
  }
  if let recurrence = args["recurrence"] as? [String: Any] {
    if let rule = calendarRecurrenceRule(args: recurrence) {
      event.recurrenceRules = [rule]
    }
  } else if args["removeRecurrence"] as? Bool == true {
    event.recurrenceRules = nil
  }
  if let name = args["calendar"] as? String,
    let match = calendarEventStore.calendars(for: .event)
      .first(where: { $0.title == name })
  {
    event.calendar = match
  }
}

/// Builds an EKRecurrenceRule from {frequency, interval?, daysOfWeek?,
/// daysOfMonth?, untilMs?|count?}; nil when the frequency is unknown (the
/// Dart side validates the combinations before they get here).
private func calendarRecurrenceRule(args: [String: Any]) -> EKRecurrenceRule? {
  let frequency: EKRecurrenceFrequency
  switch args["frequency"] as? String {
  case "daily": frequency = .daily
  case "weekly": frequency = .weekly
  case "monthly": frequency = .monthly
  case "yearly": frequency = .yearly
  default: return nil
  }
  let interval = max(1, (args["interval"] as? NSNumber)?.intValue ?? 1)
  var daysOfWeek: [EKRecurrenceDayOfWeek]? = nil
  if let codes = args["daysOfWeek"] as? [String], !codes.isEmpty {
    daysOfWeek = codes.compactMap { code -> EKRecurrenceDayOfWeek? in
      switch code {
      case "MO": return EKRecurrenceDayOfWeek(.monday)
      case "TU": return EKRecurrenceDayOfWeek(.tuesday)
      case "WE": return EKRecurrenceDayOfWeek(.wednesday)
      case "TH": return EKRecurrenceDayOfWeek(.thursday)
      case "FR": return EKRecurrenceDayOfWeek(.friday)
      case "SA": return EKRecurrenceDayOfWeek(.saturday)
      case "SU": return EKRecurrenceDayOfWeek(.sunday)
      default: return nil
      }
    }
  }
  let daysOfMonth = (args["daysOfMonth"] as? [NSNumber])?.filter {
    $0.intValue >= 1 && $0.intValue <= 31
  }
  var end: EKRecurrenceEnd? = nil
  if let untilMs = (args["untilMs"] as? NSNumber)?.int64Value {
    end = EKRecurrenceEnd(
      end: Date(timeIntervalSince1970: TimeInterval(untilMs) / 1000),
    )
  } else if let count = (args["count"] as? NSNumber)?.intValue, count > 0 {
    end = EKRecurrenceEnd(occurrenceCount: count)
  }
  return EKRecurrenceRule(
    recurrenceWith: frequency,
    interval: interval,
    daysOfTheWeek: daysOfWeek,
    daysOfTheMonth: daysOfMonth,
    monthsOfTheYear: nil,
    weeksOfTheYear: nil,
    daysOfTheYear: nil,
    setPositions: nil,
    end: end,
  )
}

/// Creates an event from {title, startMs, endMs, allDay?, calendar?,
/// location?, notes?, url?, alarms?, recurrence?} and returns the new event
/// id (or a FlutterError).
private func calendarCreateEvent(args: [String: Any]) -> Any {
  guard calendarWriteAccessGranted() else {
    return FlutterError(
      code: "denied",
      message: "calendar access was not granted",
      details: nil,
    )
  }
  guard let title = args["title"] as? String, !title.isEmpty else {
    return FlutterError(
      code: "bad_args",
      message: "title is required",
      details: nil,
    )
  }
  let event = EKEvent(eventStore: calendarEventStore)
  calendarApplyWriteFields(args: args, to: event)
  if event.startDate == nil {
    event.startDate = Date()
  }
  if event.endDate == nil {
    event.endDate = event.startDate.addingTimeInterval(3600)
  }
  if event.calendar == nil {
    event.calendar = calendarEventStore.defaultCalendarForNewEvents
  }
  do {
    try calendarEventStore.save(event, span: .thisEvent, commit: true)
    return event.eventIdentifier ?? ""
  } catch {
    return FlutterError(
      code: "save_failed",
      message: error.localizedDescription,
      details: nil,
    )
  }
}

/// Updates the event with args["id"]; returns true or a FlutterError.
private func calendarUpdateEvent(args: [String: Any]) -> Any {
  guard calendarWriteAccessGranted() else {
    return FlutterError(
      code: "denied",
      message: "calendar access was not granted",
      details: nil,
    )
  }
  guard let id = args["id"] as? String,
    let event = calendarEventStore.event(withIdentifier: id)
  else {
    return FlutterError(
      code: "not_found",
      message: "no event with this id",
      details: nil,
    )
  }
  calendarApplyWriteFields(args: args, to: event)
  let span: EKSpan = (args["span"] as? String) == "future" ? .futureEvents : .thisEvent
  do {
    try calendarEventStore.save(event, span: span, commit: true)
    return true
  } catch {
    return FlutterError(
      code: "save_failed",
      message: error.localizedDescription,
      details: nil,
    )
  }
}

/// Deletes the event with args["id"]; returns true or a FlutterError.
/// args["span"] "future" also removes the later occurrences of a recurring
/// event (default: only this one).
private func calendarDeleteEvent(args: [String: Any]) -> Any {
  guard calendarWriteAccessGranted() else {
    return FlutterError(
      code: "denied",
      message: "calendar access was not granted",
      details: nil,
    )
  }
  guard let id = args["id"] as? String,
    let event = calendarEventStore.event(withIdentifier: id)
  else {
    return FlutterError(
      code: "not_found",
      message: "no event with this id",
      details: nil,
    )
  }
  do {
    let span: EKSpan = (args["span"] as? String) == "future" ? .futureEvents : .thisEvent
    try calendarEventStore.remove(event, span: span, commit: true)
    return true
  } catch {
    return FlutterError(
      code: "delete_failed",
      message: error.localizedDescription,
      details: nil,
    )
  }
}

/// Shared store for the `fah/contacts` channel (CNContactStore wants a
/// long-lived instance).
private let contactStore = CNContactStore()

/// The keys every contacts fetch shares. CNContactNoteKey is deliberately
/// absent — reading notes requires Apple's notes entitlement; writing a
/// note on a mutable contact works without it.
private let contactKeys: [CNKeyDescriptor] = [
  CNContactIdentifierKey as CNKeyDescriptor,
  CNContactGivenNameKey as CNKeyDescriptor,
  CNContactFamilyNameKey as CNKeyDescriptor,
  CNContactPhoneNumbersKey as CNKeyDescriptor,
  CNContactEmailAddressesKey as CNKeyDescriptor,
]

/// The `fah/contacts` method channel: access to the user's system contacts
/// via Contacts.framework. Methods: `isAvailable`, `requestAccess`,
/// `searchContacts` with {query} returning a list of contact maps
/// ({id, name, phones, emails}), the write methods `createContact` /
/// `updateContact` / `deleteContact`, and `openUrl` ({url}) which opens
/// `tel:`/`sms:` URLs for the call/SMS flows.
private func registerContactsChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fah/contacts",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "isAvailable":
      result(true)
    case "requestAccess":
      contactStore.requestAccess(for: .contacts) { granted, _ in
        DispatchQueue.main.async { result(granted) }
      }
    case "searchContacts":
      let args = call.arguments as? [String: Any] ?? [:]
      result(contactsSearch(
        query: args["query"] as? String ?? "",
        limit: args["limit"] as? Int ?? 200,
        offset: args["offset"] as? Int ?? 0,
      ))
    case "createContact":
      let args = call.arguments as? [String: Any] ?? [:]
      result(contactsCreate(args: args))
    case "updateContact":
      let args = call.arguments as? [String: Any] ?? [:]
      result(contactsUpdate(args: args))
    case "deleteContact":
      let args = call.arguments as? [String: Any] ?? [:]
      result(contactsDelete(args: args))
    case "openUrl":
      let args = call.arguments as? [String: Any] ?? [:]
      result(contactsOpenUrl(args["url"] as? String ?? ""))
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

/// Whether the store may read contacts (iOS 18's limited access counts —
/// the selected contacts can be read and new ones created).
private func contactsAccessGranted() -> Bool {
  let status = CNContactStore.authorizationStatus(for: .contacts)
  if #available(iOS 18.0, *) {
    return status == .authorized || status == .limited
  }
  return status == .authorized
}

/// One contact as a Flutter-friendly map: {id, name, phones[], emails[]}.
private func contactMap(_ contact: CNContact) -> [String: Any] {
  let name = "\(contact.givenName) \(contact.familyName)"
    .trimmingCharacters(in: .whitespaces)
  return [
    "id": contact.identifier,
    "name": name.isEmpty ? "(no name)" : name,
    "phones": contact.phoneNumbers.map { $0.value.stringValue },
    "emails": contact.emailAddresses.map { $0.value as String },
  ]
}

/// Name matches as Flutter-friendly maps (capped at 50); an empty query
/// lists the first contacts. Empty when access is not granted (the Dart
/// side requests access before calling).
private func contactsSearch(
  query: String,
  limit: Int,
  offset: Int,
) -> [[String: Any]] {
  guard contactsAccessGranted() else { return [] }
  var matches: [[String: Any]] = []
  let digits = String(query.filter { $0.isNumber })
  do {
    if query.isEmpty {
      // Full address book, paged — the dedup/cleanup workflow needs it.
      let request = CNContactFetchRequest(keysToFetch: contactKeys)
      var index = 0
      try contactStore.enumerateContacts(with: request) { contact, stop in
        if index >= offset {
          matches.append(contactMap(contact))
          if matches.count >= limit { stop.pointee = true }
        }
        index += 1
      }
    } else if digits.count >= 3 {
      // Digit queries match names AND phone-number digits (dedup by number).
      let request = CNContactFetchRequest(keysToFetch: contactKeys)
      try contactStore.enumerateContacts(with: request) { contact, stop in
        let nameMatch =
          contact.givenName.localizedCaseInsensitiveContains(query)
          || contact.familyName.localizedCaseInsensitiveContains(query)
        let phoneMatch = contact.phoneNumbers.contains {
          String($0.value.stringValue.filter { $0.isNumber }).contains(digits)
        }
        if nameMatch || phoneMatch {
          matches.append(contactMap(contact))
          if matches.count >= limit { stop.pointee = true }
        }
      }
    } else {
      let predicate = CNContact.predicateForContacts(matchingName: query)
      matches = try contactStore.unifiedContacts(
        matching: predicate,
        keysToFetch: contactKeys,
      ).dropFirst(offset).prefix(limit).map(contactMap)
    }
  } catch {
    return []
  }
  return matches
}

private func contactsDeniedError() -> FlutterError {
  FlutterError(
    code: "denied",
    message: "contacts access was not granted",
    details: nil,
  )
}

/// Splits a full name into given/family parts (last word is the family).
private func contactsApplyName(_ name: String, to contact: CNMutableContact) {
  let parts = name.split(separator: " ").map(String.init)
  if parts.count > 1 {
    contact.givenName = parts.dropLast().joined(separator: " ")
    contact.familyName = parts.last ?? ""
  } else {
    contact.givenName = name
    contact.familyName = ""
  }
}

/// Applies the shared write fields ({name, phones, emails, note}) to
/// [contact]; only present keys are applied, and a present phones/emails
/// list REPLACES the existing entries.
private func contactsApplyWriteFields(
  args: [String: Any],
  to contact: CNMutableContact,
) {
  if let name = args["name"] as? String { contactsApplyName(name, to: contact) }
  if let phones = args["phones"] as? [String] {
    contact.phoneNumbers = phones.map {
      CNLabeledValue(label: CNLabelPhoneNumberMain, value: CNPhoneNumber(stringValue: $0))
    }
  }
  if let emails = args["emails"] as? [String] {
    contact.emailAddresses = emails.map {
      CNLabeledValue(label: CNLabelHome, value: $0 as NSString)
    }
  }
  if let note = args["note"] as? String { contact.note = note }
}

/// Creates a contact from {name, phones?, emails?, note?} and returns the
/// new contact id (or a FlutterError).
private func contactsCreate(args: [String: Any]) -> Any {
  guard contactsAccessGranted() else { return contactsDeniedError() }
  guard let name = args["name"] as? String, !name.isEmpty else {
    return FlutterError(
      code: "bad_args",
      message: "name is required",
      details: nil,
    )
  }
  let contact = CNMutableContact()
  contactsApplyWriteFields(args: args, to: contact)
  let request = CNSaveRequest()
  request.add(contact, toContainerWithIdentifier: nil)
  do {
    try contactStore.execute(request)
    return contact.identifier
  } catch {
    return FlutterError(
      code: "save_failed",
      message: error.localizedDescription,
      details: nil,
    )
  }
}

/// Updates the contact with args["id"]; returns true or a FlutterError.
private func contactsUpdate(args: [String: Any]) -> Any {
  guard contactsAccessGranted() else { return contactsDeniedError() }
  guard let id = args["id"] as? String,
    let existing = try? contactStore.unifiedContact(
      withIdentifier: id,
      keysToFetch: contactKeys,
    ),
    let contact = existing.mutableCopy() as? CNMutableContact
  else {
    return FlutterError(
      code: "not_found",
      message: "no contact with this id",
      details: nil,
    )
  }
  contactsApplyWriteFields(args: args, to: contact)
  let request = CNSaveRequest()
  request.update(contact)
  do {
    try contactStore.execute(request)
    return true
  } catch {
    return FlutterError(
      code: "save_failed",
      message: error.localizedDescription,
      details: nil,
    )
  }
}

/// Deletes the contact with args["id"]; returns true or a FlutterError.
private func contactsDelete(args: [String: Any]) -> Any {
  guard contactsAccessGranted() else { return contactsDeniedError() }
  guard let id = args["id"] as? String,
    let existing = try? contactStore.unifiedContact(
      withIdentifier: id,
      keysToFetch: contactKeys,
    ),
    let contact = existing.mutableCopy() as? CNMutableContact
  else {
    return FlutterError(
      code: "not_found",
      message: "no contact with this id",
      details: nil,
    )
  }
  let request = CNSaveRequest()
  request.delete(contact)
  do {
    try contactStore.execute(request)
    return true
  } catch {
    return FlutterError(
      code: "delete_failed",
      message: error.localizedDescription,
      details: nil,
    )
  }
}

/// Opens a `tel:`/`sms:` URL with the system handler; false when the URL
/// is malformed (the open itself completes asynchronously).
private func contactsOpenUrl(_ urlString: String) -> Any {
  guard let url = URL(string: urlString) else {
    return FlutterError(
      code: "bad_url",
      message: "Cannot parse URL: \(urlString)",
      details: nil,
    )
  }
  guard UIApplication.shared.canOpenURL(url) else {
    return FlutterError(
      code: "no_handler",
      message:
        "No app on this device can open \(url.scheme ?? urlString) links "
        + "(the Phone/Messages app is unavailable — e.g. on the Simulator)",
      details: nil,
    )
  }
  UIApplication.shared.open(url, options: [:]) { _ in }
  return true
}

/// Shared store for the `fah/health` channel (HKHealthStore is meant to be
/// long-lived).
private let healthStore = HKHealthStore()

/// The types the `summary` method reads: daily step counts, resting heart
/// rate, and sleep analysis. Read-only — the app never writes samples.
private let healthReadTypes: Set<HKObjectType> = [
  HKQuantityType(.stepCount),
  HKQuantityType(.restingHeartRate),
  HKCategoryType(.sleepAnalysis),
]

/// Day labels for the `summary` entries ("yyyy-MM-dd", local calendar).
private let healthDayFormatter: DateFormatter = {
  let formatter = DateFormatter()
  formatter.calendar = Calendar(identifier: .gregorian)
  formatter.locale = Locale(identifier: "en_US_POSIX")
  formatter.dateFormat = "yyyy-MM-dd"
  return formatter
}()

/// The `fah/health` method channel: read-only access to the user's HealthKit
/// data (iOS only — there is no HealthKit on macOS). Methods: `isAvailable`,
/// `requestAccess`, and `summary` with {days} answering {steps,
/// restingHeartRate, sleepHours} — each a list of {date, value} day entries.
private func registerHealthChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fah/health",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "isAvailable":
      result(HKHealthStore.isHealthDataAvailable())
    case "requestAccess":
      healthStore.requestAuthorization(toShare: [], read: healthReadTypes) { granted, _ in
        DispatchQueue.main.async { result(granted) }
      }
    case "summary":
      let args = call.arguments as? [String: Any] ?? [:]
      let days = (args["days"] as? NSNumber)?.intValue ?? 7
      healthSummary(days: days, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

/// An empty summary map in the channel's result shape.
private func healthEmptySummary() -> [String: Any] {
  [
    "steps": [[String: Any]](),
    "restingHeartRate": [[String: Any]](),
    "sleepHours": [[String: Any]](),
  ]
}

/// Daily summaries for the last [days] days (clamped to 1–31): cumulative
/// step counts, average resting heart rate, and asleep hours per night.
/// Runs the three HealthKit queries in parallel and answers once; days
/// without data are omitted from each series.
private func healthSummary(days: Int, result: @escaping FlutterResult) {
  guard HKHealthStore.isHealthDataAvailable() else {
    result(healthEmptySummary())
    return
  }
  let span = min(max(days, 1), 31)
  let calendar = Calendar.current
  let today = calendar.startOfDay(for: Date())
  guard let start = calendar.date(byAdding: .day, value: -(span - 1), to: today) else {
    result(healthEmptySummary())
    return
  }
  let end = Date()
  let group = DispatchGroup()
  var steps: [[String: Any]] = []
  var resting: [[String: Any]] = []
  var sleep: [[String: Any]] = []

  group.enter()
  healthQuantitySeries(
    type: HKQuantityType(.stepCount),
    unit: .count(),
    options: .cumulativeSum,
    start: start,
    end: end,
  ) { entries in
    steps = entries
    group.leave()
  }

  group.enter()
  healthQuantitySeries(
    type: HKQuantityType(.restingHeartRate),
    unit: HKUnit.count().unitDivided(by: .minute()),
    options: .discreteAverage,
    start: start,
    end: end,
  ) { entries in
    resting = entries
    group.leave()
  }

  group.enter()
  healthSleepSeries(start: start) { entries in
    sleep = entries
    group.leave()
  }

  group.notify(queue: .main) {
    result([
      "steps": steps,
      "restingHeartRate": resting,
      "sleepHours": sleep,
    ])
  }
}

/// Per-day statistics for one quantity type as {date, value} entries; days
/// without samples are omitted. Steps come out as whole counts, resting
/// heart rate as whole bpm.
private func healthQuantitySeries(
  type: HKQuantityType,
  unit: HKUnit,
  options: HKStatisticsOptions,
  start: Date,
  end: Date,
  completion: @escaping ([[String: Any]]) -> Void,
) {
  var interval = DateComponents()
  interval.day = 1
  let query = HKStatisticsCollectionQuery(
    quantityType: type,
    quantitySamplePredicate: nil,
    options: options,
    anchorDate: start,
    intervalComponents: interval,
  )
  query.initialResultsHandler = { _, collection, _ in
    var entries: [[String: Any]] = []
    collection?.enumerateStatistics(from: start, to: end) { statistics, _ in
      let quantity =
        options == .cumulativeSum ? statistics.sumQuantity() : statistics.averageQuantity()
      guard let quantity = quantity else { return }
      entries.append([
        "date": healthDayFormatter.string(from: statistics.startDate),
        "value": quantity.doubleValue(for: unit).rounded(),
      ])
    }
    completion(entries)
  }
  healthStore.execute(query)
}

/// Asleep hours per night as {date, value} entries (one decimal). A night is
/// attributed to the day it ends on — technically the calendar day after
/// (sample end − 12 h). Days without asleep samples are omitted.
private func healthSleepSeries(
  start: Date,
  completion: @escaping ([[String: Any]]) -> Void,
) {
  let calendar = Calendar.current
  // Include the previous evening — the night ending on the first window day
  // starts before midnight.
  let rangeStart = calendar.date(byAdding: .hour, value: -12, to: start) ?? start
  let predicate = HKQuery.predicateForSamples(
    withStart: rangeStart,
    end: nil,
    options: .strictEndDate,
  )
  let query = HKSampleQuery(
    sampleType: HKCategoryType(.sleepAnalysis),
    predicate: predicate,
    limit: HKObjectQueryNoLimit,
    sortDescriptors: nil,
  ) { _, samples, _ in
    var secondsByDay: [String: Double] = [:]
    for case let sample as HKCategorySample in samples ?? [] {
      guard sample.value != HKCategoryValueSleepAnalysis.awake.rawValue else {
        continue
      }
      if #available(iOS 16.0, *) {
        guard sample.value != HKCategoryValueSleepAnalysis.inBed.rawValue else {
          continue
        }
      }
      let shifted = sample.endDate.addingTimeInterval(-12 * 3600)
      guard
        let morning = calendar.date(
          byAdding: .day,
          value: 1,
          to: calendar.startOfDay(for: shifted),
        )
      else { continue }
      let key = healthDayFormatter.string(from: morning)
      secondsByDay[key, default: 0] += sample.endDate.timeIntervalSince(sample.startDate)
    }
    let earliest = healthDayFormatter.string(from: start)
    let latest = healthDayFormatter.string(from: Date())
    let entries =
      secondsByDay
      .filter { $0.key >= earliest && $0.key <= latest }
      .map { ["date": $0.key, "value": ($0.value / 3600 * 10).rounded() / 10] as [String: Any] }
      .sorted { ($0["date"] as? String ?? "") < ($1["date"] as? String ?? "") }
    completion(entries)
  }
  healthStore.execute(query)
}


/// Shared manager for the `fah/home` channel (HMHomeManager is meant to be
/// long-lived). Created LAZILY on the first home call: instantiating
/// HMHomeManager is what triggers the OS home-data prompt, and that prompt
/// must never appear at app start before the user has touched anything
/// home-related (the home JS app, a home agent tool). The channel
/// registration itself must not force this property.
/// NOT named `homeManager`: HMHomeManagerDelegate's members
/// (`homeManager(_:didAdd:…)`) shadow a global with that name inside the
/// delegate class — Swift then fails with "cannot find in scope".
private var _homeKitManager: HMHomeManager?

private var homeKitManager: HMHomeManager {
  if let manager = _homeKitManager { return manager }
  NSLog("[fah/home] creating HMHomeManager (first home call)")
  let manager = HMHomeManager()
  manager.delegate = homeChannelDelegate
  _homeKitManager = manager
  return manager
}

/// Delegate for the `fah/home` channel: homes load asynchronously after the
/// user answers the access prompt, so pending Flutter results wait here for
/// `homeManagerDidUpdateHomes` — and a deny, which reports `.determined`
/// without `.authorized` and may never deliver a homes update, is caught by
/// polling the authorization status.
private final class HomeChannelDelegate: NSObject, HMHomeManagerDelegate {
  /// `requestAccess` results waiting for the prompt answer.
  var pendingResults: [FlutterResult] = []
  /// Closures waiting for the first homes load: with access granted long
  /// ago `requestAccess` answers immediately while `homeKitManager.homes` is
  /// still empty, so the first list call waits here (answered with what we
  /// have after [homesWaitTimeout]).
  var homesWaiters: [() -> Void] = []
  /// Remaining half-second polls while waiting for the prompt answer.
  private var accessPollsLeft = 0

  /// How long a read call waits for the first homes load before answering
  /// with what we have (usually an empty list). The first delivery after a
  /// fresh grant can take a while (HomeKit syncs the home graph from iCloud),
  /// so this is deliberately generous — a fast delegate flush wins anyway.
  let homesWaitTimeout: TimeInterval = 15

  func homeManagerDidUpdateHomes(_ manager: HMHomeManager) {
    NSLog(
      "[fah/home] homeManagerDidUpdateHomes: \(manager.homes.count) home(s), "
        + "authorizationStatus=\(manager.authorizationStatus.rawValue)",
    )
    answerAccessResults()
    flushHomesWaiters()
  }

  /// Adds [result] to the pending `requestAccess` answers and polls for the
  /// prompt outcome — without the poll a deny would hang the Flutter side
  /// forever (no homes update fires).
  func waitForAccessAnswer(result: @escaping FlutterResult) {
    pendingResults.append(result)
    accessPollsLeft = 240 // two minutes of half-second polls
    pollAccessAnswer()
  }

  /// Runs [work] once the homes have loaded, or after [homesWaitTimeout]
  /// with whatever is there (the delegate's homes update flushes early).
  func whenHomesLoaded(_ work: @escaping () -> Void) {
    let first = homesWaiters.isEmpty
    homesWaiters.append(work)
    guard first else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + homesWaitTimeout) { [self] in
      if !homesWaiters.isEmpty {
        NSLog(
          "[fah/home] homes wait timed out — answering with "
            + "\(homeKitManager.homes.count) home(s)",
        )
      }
      flushHomesWaiters()
    }
  }

  private func flushHomesWaiters() {
    let waiters = homesWaiters
    homesWaiters = []
    for waiter in waiters {
      DispatchQueue.main.async(execute: waiter)
    }
  }

  private func pollAccessAnswer() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
      guard !pendingResults.isEmpty else { return }
      if homeKitManager.authorizationStatus.contains(.determined) {
        // The prompt was answered — granted or denied, answer either way.
        answerAccessResults()
        return
      }
      accessPollsLeft -= 1
      if accessPollsLeft <= 0 {
        NSLog("[fah/home] requestAccess timed out waiting for the prompt")
        let results = pendingResults
        pendingResults = []
        for result in results {
          result(false)
        }
        return
      }
      pollAccessAnswer()
    }
  }

  private func answerAccessResults() {
    let results = pendingResults
    pendingResults = []
    for result in results {
      DispatchQueue.main.async { result(homeAccessGranted()) }
    }
  }
}

private let homeChannelDelegate = HomeChannelDelegate()

/// Whether the user granted home-data access. `.determined` only means the
/// prompt was answered — access itself is the `.authorized` flag.
private func homeAccessGranted() -> Bool {
  homeKitManager.authorizationStatus.contains(.authorized)
}

/// The `fah/home` method channel: HomeKit home control (iOS only — there is
/// no HomeKit framework on macOS). Methods: `isAvailable`, `requestAccess`,
/// `listHomes` → [{id, name, primary, roomCount, accessoryCount}],
/// `listRooms` {homeId?} → [{id, name, homeName, accessoryCount}],
/// `listAccessories` {homeId?, roomId?} → [{id, name, room, homeName,
/// category, reachable, isOn?, brightness?, targetTemperature?, services:
/// [{type, name, characteristics: [{type, value?, readable, writable}]}]}],
/// `readAccessory` {id} → one accessory map with freshly-read values,
/// `writeCharacteristic` {id, type, value} writing ANY writable
/// characteristic by its HomeKit type string, `listScenes` {homeId?} →
/// [{id, name, homeName, actionCount, executing}], `executeScene` {id}, and
/// the convenience writes `setPower` {id, on}, `setBrightness` {id, value},
/// `setTargetTemperature` {id, celsius}. All four writes accept optional
/// {name, room} narrowing for duplicate bridge ids (see
/// homeWriteCharacteristic). NSHomeKitUsageDescription is
/// declared in Info.plist.
private func registerHomeChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fah/home",
    binaryMessenger: messenger,
  )
  // Do NOT touch homeKitManager here: creating it prompts for home-data
  // access, and the prompt must wait for the first real home call.
  channel.setMethodCallHandler { call, result in
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "isAvailable":
      // Pure capability answer — no manager access (that would prompt).
      result(true)
    case "requestAccess":
      homeRequestAccess(result: result)
    case "listHomes":
      homeRunWhenHomesReady { result(homeListHomes()) }
    case "listRooms":
      homeRunWhenHomesReady {
        result(homeListRooms(homeId: args["homeId"] as? String))
      }
    case "listAccessories":
      homeRunWhenHomesReady {
        homeListAccessories(
          homeId: args["homeId"] as? String,
          roomId: args["roomId"] as? String,
          result: result,
        )
      }
    case "readAccessory":
      homeRunWhenHomesReady {
        homeReadAccessory(id: args["id"] as? String ?? "", result: result)
      }
    case "writeCharacteristic":
      guard
        let type = args["type"] as? String,
        !type.isEmpty,
        let value = args["value"]
      else {
        result(
          FlutterError(
            code: "bad_args",
            message: "type and value are required",
            details: nil,
          ),
        )
        return
      }
      homeRunWhenHomesReady {
        homeWriteCharacteristic(
          id: args["id"] as? String ?? "",
          types: [type],
          value: value,
          name: args["name"] as? String,
          room: args["room"] as? String,
          serviceIndex: (args["serviceIndex"] as? NSNumber)?.intValue,
          serviceName: args["serviceName"] as? String,
          serviceType: args["serviceType"] as? String,
          result: result,
        )
      }
    case "listScenes":
      homeRunWhenHomesReady {
        result(homeListScenes(homeId: args["homeId"] as? String))
      }
    case "executeScene":
      homeRunWhenHomesReady {
        homeExecuteScene(id: args["id"] as? String ?? "", result: result)
      }
    case "setPower":
      // gh-2874: a Television service has no On — Active is the power
      // characteristic there; the resolved service picks the first it
      // carries.
      homeRunWhenHomesReady {
        homeWriteCharacteristic(
          id: args["id"] as? String ?? "",
          types: [HMCharacteristicTypePowerState, HMCharacteristicTypeActive],
          value: args["on"] as? Bool ?? false,
          name: args["name"] as? String,
          room: args["room"] as? String,
          serviceIndex: (args["serviceIndex"] as? NSNumber)?.intValue,
          serviceName: args["serviceName"] as? String,
          serviceType: args["serviceType"] as? String,
          result: result,
        )
      }
    case "setBrightness":
      let value = (args["value"] as? NSNumber)?.intValue ?? -1
      guard (0...100).contains(value) else {
        result(
          FlutterError(
            code: "bad_args",
            message: "value must be between 0 and 100",
            details: nil,
          ),
        )
        return
      }
      homeRunWhenHomesReady {
        homeWriteCharacteristic(
          id: args["id"] as? String ?? "",
          types: [HMCharacteristicTypeBrightness],
          value: value,
          name: args["name"] as? String,
          room: args["room"] as? String,
          serviceIndex: (args["serviceIndex"] as? NSNumber)?.intValue,
          serviceName: args["serviceName"] as? String,
          serviceType: args["serviceType"] as? String,
          result: result,
        )
      }
    case "setTargetTemperature":
      guard let celsius = (args["celsius"] as? NSNumber)?.doubleValue else {
        result(
          FlutterError(
            code: "bad_args",
            message: "celsius is required",
            details: nil,
          ),
        )
        return
      }
      homeRunWhenHomesReady {
        homeWriteCharacteristic(
          id: args["id"] as? String ?? "",
          types: [HMCharacteristicTypeTargetTemperature],
          value: celsius,
          name: args["name"] as? String,
          room: args["room"] as? String,
          serviceIndex: (args["serviceIndex"] as? NSNumber)?.intValue,
          serviceName: args["serviceName"] as? String,
          serviceType: args["serviceType"] as? String,
          result: result,
        )
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

/// Answers a `requestAccess` call. HomeKit has no explicit request API:
/// touching `homes` on the manager is what makes the OS show its prompt
/// (once), and the homes arrive via the delegate afterwards.
private func homeRequestAccess(result: @escaping FlutterResult) {
  NSLog(
    "[fah/home] requestAccess: "
      + "authorizationStatus=\(homeKitManager.authorizationStatus.rawValue)",
  )
  if homeAccessGranted() {
    result(true)
    return
  }
  let status = homeKitManager.authorizationStatus
  if status.contains(.determined) {
    // The prompt was already answered (and denied or restricted).
    result(false)
    return
  }
  _ = homeKitManager.homes // triggers the OS prompt on first access
  homeChannelDelegate.waitForAccessAnswer(result: result)
}

/// Runs [work] once the homes have loaded. HMHomeManager delivers the homes
/// asynchronously, so with access granted long ago (requestAccess answers
/// immediately) the first read call would otherwise see `homes == []` —
/// wait for the first `homeManagerDidUpdateHomes` instead (the delegate
/// answers with what we have after a timeout).
private func homeRunWhenHomesReady(_ work: @escaping () -> Void) {
  if homeAccessGranted(), homeKitManager.homes.isEmpty {
    NSLog("[fah/home] access granted but homes not loaded yet — waiting")
    homeChannelDelegate.whenHomesLoaded(work)
  } else {
    work()
  }
}

/// The homes matching [homeId] (all of them when nil).
private func homeHomes(homeId: String?) -> [HMHome] {
  guard let homeId else { return homeKitManager.homes }
  return homeKitManager.homes.filter { $0.uniqueIdentifier.uuidString == homeId }
}

/// Answers `listHomes`: one map per home. Empty when access is not granted.
private func homeListHomes() -> [[String: Any]] {
  guard homeAccessGranted() else { return [] }
  NSLog("[fah/home] listHomes: \(homeKitManager.homes.count) home(s)")
  return homeKitManager.homes.map { home in
    [
      "id": home.uniqueIdentifier.uuidString,
      "name": home.name,
      "primary": home.isPrimary,
      "roomCount": home.rooms.count,
      "accessoryCount": home.accessories.count,
    ]
  }
}

/// Answers `listRooms`: one map per room across the matching homes. Empty
/// when access is not granted.
private func homeListRooms(homeId: String?) -> [[String: Any]] {
  guard homeAccessGranted() else { return [] }
  var out: [[String: Any]] = []
  for home in homeHomes(homeId: homeId) {
    for room in home.rooms {
      out.append([
        "id": room.uniqueIdentifier.uuidString,
        "name": room.name,
        "homeName": home.name,
        "accessoryCount": room.accessories.count,
      ])
    }
  }
  NSLog("[fah/home] listRooms: \(out.count) room(s)")
  return out
}

/// Answers `listScenes`: one map per action set across the matching homes.
/// Empty when access is not granted.
private func homeListScenes(homeId: String?) -> [[String: Any]] {
  guard homeAccessGranted() else { return [] }
  var out: [[String: Any]] = []
  for home in homeHomes(homeId: homeId) {
    for actionSet in home.actionSets {
      out.append([
        "id": actionSet.uniqueIdentifier.uuidString,
        "name": actionSet.name,
        "homeName": home.name,
        "actionCount": actionSet.actions.count,
        "executing": actionSet.isExecuting,
      ])
    }
  }
  NSLog("[fah/home] listScenes: \(out.count) scene(s)")
  return out
}

/// Answers `executeScene`: runs the action set with [id]; true or a
/// FlutterError (denied / not_found / execute_failed).
private func homeExecuteScene(id: String, result: @escaping FlutterResult) {
  guard homeAccessGranted() else {
    result(
      FlutterError(
        code: "denied",
        message: "home access was not granted",
        details: nil,
      ),
    )
    return
  }
  for home in homeKitManager.homes {
    guard
      let actionSet = home.actionSets.first(where: {
        $0.uniqueIdentifier.uuidString == id
      })
    else { continue }
    home.executeActionSet(actionSet) { error in
      DispatchQueue.main.async {
        if let error {
          NSLog(
            "[fah/home] executeActionSet \(actionSet.name) failed: "
              + error.localizedDescription,
          )
          result(
            FlutterError(
              code: "execute_failed",
              message: error.localizedDescription,
              details: nil,
            ),
          )
        } else {
          NSLog("[fah/home] executeActionSet \(actionSet.name): ok")
          result(true)
        }
      }
    }
    return
  }
  result(
    FlutterError(
      code: "not_found",
      message: "no scene with this id",
      details: nil,
    ),
  )
}

/// One accessory as a Flutter-friendly map with the static fields only —
/// [homeFullAccessoryMap] adds the state conveniences and the services
/// breakdown from the (possibly just-refreshed) characteristic values.
private func homeAccessoryMap(
  _ accessory: HMAccessory,
  room: String,
  homeName: String,
) -> [String: Any] {
  [
    "id": accessory.uniqueIdentifier.uuidString,
    "name": accessory.name,
    "room": room,
    "homeName": homeName,
    "category": homeCategory(accessory),
    "reachable": accessory.isReachable,
  ]
}

/// The category label the Dart side switches on: one of lightbulb / switch /
/// outlet / thermostat, or the raw HomeKit category type otherwise.
private func homeCategory(_ accessory: HMAccessory) -> String {
  switch accessory.category.categoryType {
  case HMAccessoryCategoryTypeLightbulb:
    return "lightbulb"
  case HMAccessoryCategoryTypeSwitch:
    return "switch"
  case HMAccessoryCategoryTypeOutlet:
    return "outlet"
  case HMAccessoryCategoryTypeThermostat:
    return "thermostat"
  default:
    return accessory.category.categoryType
  }
}

/// The lowercase base chunk of a HomeKit type UUID (`0008C-000-100-800-…`
/// → `0008c`) — identical across the Apple short and HAP long spellings.
private func homeUuidBase(_ uuid: String) -> String {
  uuid.split(separator: "-").first.map { $0.lowercased() } ?? ""
}

/// The comparison key of a UUID: the base chunk without leading zeros.
private func homeUuidKey(_ uuid: String) -> String {
  let base = homeUuidBase(uuid).drop { $0 == "0" }
  return base.isEmpty ? "0" : String(base)
}

/// Whether two HomeKit type strings denote the same UUID (the Apple short
/// `0008C-000-100-800-…` and the HAP long `0000008C-0000-1000-8000-…`
/// spellings both resolve).
private func homeSameUuid(_ a: String, _ b: String) -> Bool {
  if a.count == b.count { return a.lowercased() == b.lowercased() }
  return homeUuidKey(a) == homeUuidKey(b)
}

/// Friendly aliases the JS bridge contract (and legacy callers) use for
/// characteristic types (`jsr.fa.home.write({type: "powerState"})`).
private let homeCharacteristicAliases: [String: String] = [
  "powerstate": HMCharacteristicTypePowerState,
  "on": HMCharacteristicTypePowerState,
  "brightness": HMCharacteristicTypeBrightness,
  "hue": HMCharacteristicTypeHue,
  "saturation": HMCharacteristicTypeSaturation,
  "colortemperature": HMCharacteristicTypeColorTemperature,
  "targetposition": HMCharacteristicTypeTargetPosition,
  "position": HMCharacteristicTypeTargetPosition,
  "currentposition": HMCharacteristicTypeCurrentPosition,
  "positionstate": HMCharacteristicTypePositionState,
  "obstructiondetected": HMCharacteristicTypeObstructionDetected,
  "active": HMCharacteristicTypeActive,
  "activeidentifier": homeActiveIdentifierCharacteristicType,
  "input": homeActiveIdentifierCharacteristicType,
  "identifier": homeIdentifierCharacteristicType,
  "targettemperature": HMCharacteristicTypeTargetTemperature,
  "temperature": HMCharacteristicTypeTargetTemperature,
]

/// Whether [requested] addresses the characteristic [actual]: UUID equality
/// in either spelling plus the friendly alias names.
private func homeSameCharacteristicType(
  _ requested: String,
  _ actual: String,
) -> Bool {
  if homeSameUuid(requested, actual) { return true }
  guard let alias = homeCharacteristicAliases[requested.lowercased()] else {
    return false
  }
  return homeSameUuid(alias, actual)
}

/// Finds the characteristic of [type] within one service.
private func homeServiceCharacteristic(
  _ service: HMService,
  type: String,
) -> HMCharacteristic? {
  service.characteristics.first {
    homeSameCharacteristicType(type, $0.characteristicType)
  }
}

/// Finds the characteristic of [type] across the accessory's services when
/// exactly one service carries it (the flat state conveniences only exist
/// for unambiguous accessories — multi-service ones expose state per
/// service, gh-2874).
private func homeUniqueCharacteristic(
  _ accessory: HMAccessory,
  type: String,
) -> HMCharacteristic? {
  let matches = accessory.services.compactMap {
    homeServiceCharacteristic($0, type: type)
  }
  return matches.count == 1 ? matches[0] : nil
}

/// Whether [service] (at payload position [index]) satisfies the endpoint
/// selector: exact index, exact name (case-insensitive), type UUID in
/// either spelling — every provided part must match.
private func homeServiceMatchesSelector(
  _ service: HMService,
  index: Int,
  serviceIndex: Int?,
  serviceName: String?,
  serviceType: String?,
) -> Bool {
  if let serviceIndex, index != serviceIndex { return false }
  if let serviceName, !serviceName.isEmpty,
     service.name.lowercased() != serviceName.lowercased() {
    return false
  }
  if let serviceType, !serviceType.isEmpty,
     !homeSameUuid(service.serviceType, serviceType) {
    return false
  }
  return true
}

/// The payload-index/service candidates of [accessory].
private func homeServiceCandidates(
  _ accessory: HMAccessory,
) -> [(index: Int, service: HMService)] {
  accessory.services.enumerated().map { (index: $0.offset, service: $0.element) }
}

/// The endpoint list for the ambiguity error: `idx 0: Left (00049-…)`.
private func homeEndpointList(
  _ candidates: [(index: Int, service: HMService)],
) -> String {
  candidates
    .map {
      "idx \($0.index): \($0.service.name.isEmpty ? "(unnamed)" : $0.service.name) (\($0.service.serviceType))"
    }
    .joined(separator: ", ")
}

/// All accessories across the matching homes and rooms (including the room
/// for the entire home) as (accessory, map) pairs. Empty when access is not
/// granted (the Dart side requests access before calling).
private func homeAllAccessories(
  homeId: String? = nil,
  roomId: String? = nil,
) -> [(HMAccessory, [String: Any])] {
  guard homeAccessGranted() else { return [] }
  var out: [(HMAccessory, [String: Any])] = []
  let homes = homeHomes(homeId: homeId)
  for home in homes {
    var rooms = home.rooms
    rooms.append(home.roomForEntireHome())
    for room in rooms {
      if let roomId, room.uniqueIdentifier.uuidString != roomId { continue }
      for accessory in room.accessories {
        out.append((accessory, homeAccessoryMap(accessory, room: room.name, homeName: home.name)))
      }
    }
    NSLog(
      "[fah/home] home \"\(home.name)\": \(home.accessories.count) "
        + "accessory(ies), \(home.rooms.count) room(s)",
    )
  }
  NSLog(
    "[fah/home] accessories: \(out.count) across \(homes.count) home(s)",
  )
  return out
}

/// The `Identifier` characteristic of an `InputSource` service (no public
/// HomeKit.h constant — the HAP base is 000E6, Apple short form).
private let homeIdentifierCharacteristicType = "000E6-000-100-800-0026BB765291"

/// The `ActiveIdentifier` characteristic of a `Television` service (HAP
/// base 000E7, Apple short form). The typed
/// `HMCharacteristicTypeActiveIdentifier` constant is iOS 18.0+ only and
/// red'd the CI iOS build; the raw UUID is spelled the same way HomeKit
/// reports `characteristicType`, so it matches on every deployment target.
private let homeActiveIdentifierCharacteristicType =
  "000E7-000-100-800-0026BB765291"

/// One service with its characteristics as a Flutter-friendly map. `index`
/// is the position in the accessory's service payload (the preferred
/// selector); `state` carries the per-service endpoint state computed from
/// that service's characteristics (gh-2874). Characteristic values are
/// included when [includeValues] (reachable accessories only) and
/// channel-safe (Bool/Number/String).
private func homeServiceMap(
  _ service: HMService,
  index: Int,
  includeValues: Bool,
) -> [String: Any] {
  [
    "index": index,
    "type": service.serviceType,
    "name": service.name,
    "state": homeServiceStateMap(service, includeValues: includeValues),
    "characteristics": service.characteristics.map { characteristic in
      var map: [String: Any] = [
        "type": characteristic.characteristicType,
        "readable": characteristic.properties.contains(
          HMCharacteristicPropertyReadable,
        ),
        "writable": characteristic.properties.contains(
          HMCharacteristicPropertyWritable,
        ),
      ]
      if includeValues, let value = homeFlutterValue(characteristic.value) {
        map["value"] = value
      }
      return map
    },
  ]
}

/// The per-service endpoint state (gh-2874): power/brightness/hue/
/// saturation/colorTemperature/currentPosition/targetPosition/positionState/
/// obstructionDetected/active/activeIdentifier/identifier — every field the
/// service carries a read value for, omitted otherwise.
private func homeServiceStateMap(
  _ service: HMService,
  includeValues: Bool,
) -> [String: Any] {
  var map: [String: Any] = [:]
  func add(_ key: String, _ type: String, transform: (NSNumber) -> Any) {
    guard
      includeValues,
      let characteristic = service.characteristics.first(
        where: { $0.characteristicType == type }
      ),
      let number = characteristic.value as? NSNumber
    else { return }
    map[key] = transform(number)
  }
  add("power", HMCharacteristicTypePowerState) { $0.boolValue }
  add("brightness", HMCharacteristicTypeBrightness) { $0.intValue }
  add("hue", HMCharacteristicTypeHue) { $0.doubleValue }
  add("saturation", HMCharacteristicTypeSaturation) { $0.doubleValue }
  add("colorTemperature", HMCharacteristicTypeColorTemperature) { $0.doubleValue }
  add("currentPosition", HMCharacteristicTypeCurrentPosition) { $0.doubleValue }
  add("targetPosition", HMCharacteristicTypeTargetPosition) { $0.doubleValue }
  add("positionState", HMCharacteristicTypePositionState) { $0.intValue }
  add("obstructionDetected", HMCharacteristicTypeObstructionDetected) { $0.boolValue }
  add("active", HMCharacteristicTypeActive) { $0.boolValue }
  add("activeIdentifier", homeActiveIdentifierCharacteristicType) { $0.intValue }
  add("identifier", homeIdentifierCharacteristicType) { $0.intValue }
  return map
}

/// Converts a characteristic value to a channel-safe type (Number/String —
/// boolean NSNumbers cross the standard codec as Dart bools); anything else
/// is dropped (the map then omits `value`).
private func homeFlutterValue(_ value: Any?) -> Any? {
  if let number = value as? NSNumber { return number }
  if let string = value as? String { return string }
  return nil
}

/// The full accessory map: the static fields, the flat isOn / brightness /
/// targetTemperature conveniences — derived only when exactly ONE service
/// carries the matching characteristic (multi-service accessories expose
/// their state per service instead, gh-2874) — and the whole `services`
/// breakdown with per-service index/state.
private func homeFullAccessoryMap(
  _ accessory: HMAccessory,
  room: String,
  homeName: String,
) -> [String: Any] {
  var map = homeAccessoryMap(accessory, room: room, homeName: homeName)
  if let characteristic = homeUniqueCharacteristic(
    accessory,
    type: HMCharacteristicTypePowerState,
  ), let number = characteristic.value as? NSNumber {
    map["isOn"] = number.boolValue
  }
  if let characteristic = homeUniqueCharacteristic(
    accessory,
    type: HMCharacteristicTypeBrightness,
  ), let number = characteristic.value as? NSNumber {
    map["brightness"] = number
  }
  if let characteristic = homeUniqueCharacteristic(
    accessory,
    type: HMCharacteristicTypeTargetTemperature,
  ), let number = characteristic.value as? NSNumber {
    map["targetTemperature"] = number
  }
  map["services"] = accessory.services.enumerated().map { entry in
    homeServiceMap(
      entry.element,
      index: entry.offset,
      includeValues: accessory.isReachable,
    )
  }
  return map
}

/// Every readable characteristic of [accessory].
private func homeReadableCharacteristics(
  _ accessory: HMAccessory,
) -> [HMCharacteristic] {
  accessory.services.flatMap { service in
    service.characteristics.filter {
      $0.properties.contains(HMCharacteristicPropertyReadable)
    }
  }
}

/// Answers `listAccessories`: collects every accessory, then reads every
/// readable characteristic of the reachable ones in parallel (the maps are
/// built from the refreshed values once the reads land). Empty when access
/// is not granted.
private func homeListAccessories(
  homeId: String?,
  roomId: String?,
  result: @escaping FlutterResult,
) {
  let entries = homeAllAccessories(homeId: homeId, roomId: roomId)
  guard !entries.isEmpty else {
    result([[String: Any]]())
    return
  }
  let group = DispatchGroup()
  for (accessory, _) in entries {
    guard accessory.isReachable else { continue }
    for characteristic in homeReadableCharacteristics(accessory) {
      group.enter()
      characteristic.readValue { error in
        if let error {
          NSLog(
            "[fah/home] readValue \(characteristic.characteristicType) on "
              + "\(accessory.name) failed: \(error.localizedDescription)",
          )
        }
        group.leave()
      }
    }
  }
  group.notify(queue: .main) {
    result(
      entries.map { entry in
        homeFullAccessoryMap(
          entry.0,
          room: entry.1["room"] as? String ?? "",
          homeName: entry.1["homeName"] as? String ?? "",
        )
      },
    )
  }
}

/// Answers `readAccessory`: re-reads every readable characteristic of the
/// accessory with [id] and answers its full map with fresh values, or a
/// FlutterError (denied / not_found).
private func homeReadAccessory(id: String, result: @escaping FlutterResult) {
  guard homeAccessGranted() else {
    result(
      FlutterError(
        code: "denied",
        message: "home access was not granted",
        details: nil,
      ),
    )
    return
  }
  guard
    let (accessory, map) = homeAllAccessories()
      .first(where: { $0.0.uniqueIdentifier.uuidString == id })
  else {
    result(
      FlutterError(
        code: "not_found",
        message: "no accessory with this id",
        details: nil,
      ),
    )
    return
  }
  let group = DispatchGroup()
  if accessory.isReachable {
    for characteristic in homeReadableCharacteristics(accessory) {
      group.enter()
      characteristic.readValue { error in
        if let error {
          NSLog(
            "[fah/home] readValue \(characteristic.characteristicType) on "
              + "\(accessory.name) failed: \(error.localizedDescription)",
          )
        }
        group.leave()
      }
    }
  }
  group.notify(queue: .main) {
    result(
      homeFullAccessoryMap(
        accessory,
        room: map["room"] as? String ?? "",
        homeName: map["homeName"] as? String ?? "",
      ),
    )
  }
}

/// Narrows [candidates] by a case-insensitive [text] against [field]; an
/// exact match wins over partial (contains) matches.
private func homeNarrowAccessories(
  _ candidates: [(HMAccessory, [String: Any])],
  text: String,
  by field: ((HMAccessory, [String: Any])) -> String,
) -> [(HMAccessory, [String: Any])] {
  let needle = text.lowercased()
  let exact = candidates.filter {
    field($0).lowercased() == needle
  }
  if !exact.isEmpty { return exact }
  return candidates.filter { field($0).lowercased().contains(needle) }
}

/// Writes [value] to the characteristic [types.first] of an accessory;
/// answers true or a FlutterError (denied / not_found / ambiguous /
/// unsupported / write_failed).
///
/// Routing: candidates are the accessories whose `uniqueIdentifier` equals
/// [id] (bridge sub-devices — Aqara/Mi — can share ONE id across many
/// accessories). More than one candidate narrows by [name], then by [room]
/// (case-insensitive, an exact match wins over partial). An id matching
/// nothing falls back to a name+room match, so a renamed/re-paired
/// accessory still resolves. The write only proceeds on a single survivor.
///
/// gh-2874: the resolved accessory's service is then selected with the
/// endpoint selector — [serviceIndex] (preferred), [serviceName],
/// [serviceType]; every provided part must match. Without a selector
/// exactly ONE service may carry any of [types] (the first listed type wins
/// on a service carrying several — the `setPower` On→Active preference);
/// several matchers answer `ambiguous` listing every endpoint, a selected
/// service without the characteristic answers `unsupported` — never a
/// first-match write into a sibling service.
private func homeWriteCharacteristic(
  id: String,
  types: [String],
  value: Any,
  name: String? = nil,
  room: String? = nil,
  serviceIndex: Int? = nil,
  serviceName: String? = nil,
  serviceType: String? = nil,
  result: @escaping FlutterResult,
) {
  guard homeAccessGranted() else {
    result(
      FlutterError(
        code: "denied",
        message: "home access was not granted",
        details: nil,
      ),
    )
    return
  }
  let all = homeAllAccessories()
  var candidates = all.filter { $0.0.uniqueIdentifier.uuidString == id }
  if candidates.count > 1, let name, !name.isEmpty {
    let narrowed = homeNarrowAccessories(candidates, text: name) { $0.0.name }
    if !narrowed.isEmpty { candidates = narrowed }
  }
  if candidates.count > 1, let room, !room.isEmpty {
    let narrowed = homeNarrowAccessories(candidates, text: room) {
      $0.1["room"] as? String ?? ""
    }
    if !narrowed.isEmpty { candidates = narrowed }
  }
  if candidates.isEmpty {
    // The id matched nothing (renamed/re-paired accessory) — fall back to
    // the name+room match the caller resolved when listing.
    var named = all
    if let name, !name.isEmpty {
      named = homeNarrowAccessories(named, text: name) { $0.0.name }
    }
    if let room, !room.isEmpty {
      named = homeNarrowAccessories(named, text: room) {
        $0.1["room"] as? String ?? ""
      }
    }
    candidates = named
  }
  guard candidates.count <= 1 else {
    NSLog(
      "[fah/home] write \(types.first ?? "-"): id \(id) matches \(candidates.count) "
        + "accessories (name: \(name ?? "-"), room: \(room ?? "-"))",
    )
    result(
      FlutterError(
        code: "ambiguous",
        message: "this id matches several accessories — pass name/room",
        details: nil,
      ),
    )
    return
  }
  guard let accessory = candidates.first?.0 else {
    result(
      FlutterError(
        code: "not_found",
        message: "no accessory with this id",
        details: nil,
      ),
    )
    return
  }

  // ── gh-2874: service (endpoint) resolution ──
  let hasSelector = serviceIndex != nil
    || (serviceName != nil && !serviceName!.isEmpty)
    || (serviceType != nil && !serviceType!.isEmpty)
  let allServices = homeServiceCandidates(accessory)
  let withCharacteristic = allServices.filter { entry in
    types.contains { type in
      homeServiceCharacteristic(entry.service, type: type) != nil
    }
  }
  var target: HMService?
  if hasSelector {
    let selected = allServices.filter { entry in
      homeServiceMatchesSelector(
        entry.service,
        index: entry.index,
        serviceIndex: serviceIndex,
        serviceName: serviceName,
        serviceType: serviceType,
      )
    }
    guard !selected.isEmpty else {
      result(
        FlutterError(
          code: "not_found",
          message:
            "service not found on \(accessory.name) (serviceIndex: \(serviceIndex ?? -1), "
            + "serviceName: \(serviceName ?? "-"), serviceType: \(serviceType ?? "-"))",
          details: nil,
        ),
      )
      return
    }
    let usable = selected.filter { entry in
      types.contains { type in
        homeServiceCharacteristic(entry.service, type: type) != nil
      }
    }
    guard !usable.isEmpty else {
      NSLog(
        "[fah/home] write \(types.first ?? "-"): selected service "
          + "\(selected[0].service.name) (idx \(selected[0].index)) on "
          + "\(accessory.name) has no such characteristic",
      )
      result(
        FlutterError(
          code: "unsupported",
          message:
            "service \"\(selected[0].service.name)\" (idx \(selected[0].index)) has no "
            + "such characteristic",
          details: nil,
        ),
      )
      return
    }
    guard usable.count == 1 else {
      NSLog(
        "[fah/home] write \(types.first ?? "-"): \(usable.count) services of "
          + "\(accessory.name) match the selector",
      )
      result(
        FlutterError(
          code: "ambiguous",
          message:
            "\(accessory.name) has \(usable.count) endpoints with this characteristic "
            + "— pass serviceIndex (or serviceName/serviceType): "
            + homeEndpointList(usable),
          details: nil,
        ),
      )
      return
    }
    target = usable[0].service
  } else {
    guard !withCharacteristic.isEmpty else {
      result(
        FlutterError(
          code: "unsupported",
          message: "this accessory has no such characteristic",
          details: nil,
        ),
      )
      return
    }
    guard withCharacteristic.count == 1 else {
      NSLog(
        "[fah/home] write \(types.first ?? "-"): \(withCharacteristic.count) services of "
          + "\(accessory.name) carry it — no selector given",
      )
      result(
        FlutterError(
          code: "ambiguous",
          message:
            "\(accessory.name) has \(withCharacteristic.count) endpoints with this "
            + "characteristic — pass serviceIndex (or serviceName/serviceType): "
            + homeEndpointList(withCharacteristic),
          details: nil,
        ),
      )
      return
    }
    target = withCharacteristic[0].service
  }

  // The write characteristic: the first of [types] the target service
  // actually carries.
  var characteristic: HMCharacteristic?
  for type in types {
    if let found = homeServiceCharacteristic(target!, type: type) {
      characteristic = found
      break
    }
  }
  guard let writeTarget = characteristic else {
    result(
      FlutterError(
        code: "unsupported",
        message: "this accessory has no such characteristic",
        details: nil,
      ),
    )
    return
  }
  writeTarget.writeValue(value) { error in
    DispatchQueue.main.async {
      if let error = error {
        NSLog(
          "[fah/home] writeValue \(types.first ?? "-") on \(accessory.name) failed: "
            + error.localizedDescription,
        )
        result(
          FlutterError(
            code: "write_failed",
            message: error.localizedDescription,
            details: nil,
          ),
        )
      } else {
        result(true)
      }
    }
  }
}

/// The `fah/mic` method channel: microphone capture to a temporary .wav
/// file (AVAudioEngine voice-processing input, PCM16 16 kHz mono, auto-stop
/// at 120 s) with acoustic echo cancellation for live voice barge-in.
/// Methods: `isAvailable`, `requestAccess`, `startRecording`,
/// `stopRecording` → {path, durationMs, sampleRate}, `recordingLevel`,
/// `recordingPath` (used by the Dart live-PCM file tap while recording).
/// The usage string (NSMicrophoneUsageDescription) lives in Info.plist.
private func registerMicChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fah/mic",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "isAvailable":
      result(true)
    case "requestAccess":
      AVAudioSession.sharedInstance().requestRecordPermission { granted in
        DispatchQueue.main.async { result(granted) }
      }
    case "startRecording":
      result(micStartRecording())
    case "stopRecording":
      result(micStopRecording())
    case "recordingLevel":
      result(micRecordingLevel())
    case "recordingPath":
      result(micFileURL?.path ?? NSNull())
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

private var micEngine: AVAudioEngine?
private var micFileHandle: FileHandle?
private var micFileURL: URL?
private var micStartedAt: Date?
private var micSampleCount = 0
private var micLastLevel: Float = 0
private var micResamplePos: Double = 0
private var micInputFormat: AVAudioFormat?
private var micTapInstalled = false
private var micRouteObserver: NSObjectProtocol?
private var micRebuilding = false
private var micConfigWork: DispatchWorkItem?
private var micRebuildWork: DispatchWorkItem?
private var micInputDeviceID = ""

private let micWriteQueue = DispatchQueue(label: "fa.mic.aec.write")
private let micTargetFormat = AVAudioFormat(
  commonFormat: .pcmFormatInt16,
  sampleRate: 16000,
  channels: 1,
  interleaved: true,
)!

/// Longest single take in seconds — the engine auto-stops there.
private let micMaxRecordSeconds: TimeInterval = 120
private var micAutoStopWork: DispatchWorkItem?

private func micWavHeader(dataBytes: UInt32) -> Data {
  var header = Data()
  func appendLE<T: FixedWidthInteger>(_ value: T) {
    var v = value.littleEndian
    withUnsafeBytes(of: &v) { header.append(contentsOf: $0) }
  }
  header.append(contentsOf: Array("RIFF".utf8))
  appendLE(UInt32(36 + dataBytes))
  header.append(contentsOf: Array("WAVEfmt ".utf8))
  appendLE(UInt32(16))
  appendLE(UInt16(1))
  appendLE(UInt16(1))
  appendLE(UInt32(16000))
  appendLE(UInt32(32000))
  appendLE(UInt16(2))
  appendLE(UInt16(16))
  header.append(contentsOf: Array("data".utf8))
  appendLE(dataBytes)
  return header
}

private func micCurrentInputUID() -> String {
  AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid ?? ""
}

/// Configures the shared session for AEC capture + TTS playback.
private func micConfigureSession() -> Error? {
  let session = AVAudioSession.sharedInstance()
  do {
    // Voice-call session mode (card C6): `.voiceChat` switches on the
    // telephony-grade signal processing chain (AEC + noise suppression +
    // gain control) that pairs with the voice-processing input node below,
    // so the microphone does not hear our own TTS playback.
    do {
      try session.setCategory(
        .playAndRecord,
        mode: .voiceChat,
        options: [.allowBluetooth, .defaultToSpeaker]
      )
    } catch {
      // Some routes reject `.voiceChat`; keep the call alive in the plain
      // play-and-record mode instead of failing the recording.
      NSLog("fa.mic voiceChat mode rejected (\(error)); using .default")
      try session.setCategory(
        .playAndRecord,
        mode: .default,
        options: [.allowBluetooth, .defaultToSpeaker]
      )
    }
    try session.setPreferredIOBufferDuration(0.02)
    try session.setActive(true)
    return nil
  } catch {
    return error
  }
}

/// Creates an AVAudioEngine wired for acoustic echo cancellation (channel 0
/// is the mic; the remaining channels carry Apple's far-end reference).
private func micCreateEngine() -> (AVAudioEngine, AVAudioFormat)? {
  let created = AVAudioEngine()
  let input = created.inputNode
  // Validate the hardware format BEFORE enabling voice processing: during an
  // audio-route transition (AirPods plug-in) the input node can report an
  // invalid format, and -[AVAudioIONode setVoiceProcessingEnabled:error:]
  // raises an ObjC NSException (SIGABRT) instead of returning an error.
  let rawIn = input.inputFormat(forBus: 0)
  let rawOut = input.outputFormat(forBus: 0)
  let rawUsable =
    rawIn.sampleRate > 0 && rawIn.channelCount > 0 &&
    rawOut.sampleRate > 0 && rawOut.channelCount > 0
  if !rawUsable {
    NSLog(
      "fa.mic input format not ready yet (in=\(rawIn.sampleRate)Hz/\(rawIn.channelCount)ch "
        + "out=\(rawOut.sampleRate)Hz/\(rawOut.channelCount)ch)"
    )
    return nil
  }
  // AVFAudio can still raise NSException here on some route transitions
  // (Bluetooth/AirPods voice-processing IO creation). Catch it in ObjC so
  // the app falls back to a plain input graph instead of aborting.
  var vpError: NSString?
  let vpEnabled = FACatchException({
    do {
      try input.setVoiceProcessingEnabled(true)
      if #available(iOS 17.0, *) {
        input.voiceProcessingOtherAudioDuckingConfiguration =
          AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
            enableAdvancedDucking: false,
            duckingLevel: .min
          )
      }
    } catch {
      NSLog("fa.mic voice processing unavailable: \(error)")
    }
  }, &vpError)
  if !vpEnabled {
    NSLog(
      "fa.mic voice processing exception: "
        + (vpError.map { String(describing: $0) } ?? "unknown")
    )
  }
  let fmt = input.outputFormat(forBus: 0)
  guard fmt.sampleRate > 0, fmt.channelCount > 0 else { return nil }
  created.prepare()
  return (created, fmt)
}

private func micInstallTap(_ engine: AVAudioEngine, _ fmt: AVAudioFormat) {
  if micTapInstalled {
    engine.inputNode.removeTap(onBus: 0)
  }
  engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: fmt) {
    buffer, _ in
    micConsumeInput(buffer, sampleRate: fmt.sampleRate)
  }
  micTapInstalled = true
}

private func micRemoveConfigObserver() {
  if let observer = micRouteObserver {
    NotificationCenter.default.removeObserver(observer)
    micRouteObserver = nil
  }
}

private func micAddConfigObserver(_ engine: AVAudioEngine) {
  micRemoveConfigObserver()
  micRouteObserver = NotificationCenter.default.addObserver(
    forName: AVAudioSession.routeChangeNotification,
    object: AVAudioSession.sharedInstance(),
    queue: .main
  ) { _ in
    // AirPods/route switches fire a burst of notifications; debounce the
    // rebuild so the graph is not torn down mid-transition.
    micConfigWork?.cancel()
    let work = DispatchWorkItem { micHandleConfigurationChange() }
    micConfigWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
  }
}

/// Rebuilds the graph when the audio route or hardware format changes so a
/// stale engine does not keep running and delivering silence.
private func micHandleConfigurationChange() {
  guard micFileURL != nil, !micRebuilding else { return }
  let currentDevice = micCurrentInputUID()
  if let engine = micEngine,
    engine.isRunning,
    currentDevice == micInputDeviceID,
    let fmt = micInputFormat
  {
    let current = engine.inputNode.outputFormat(forBus: 0)
    if abs(current.sampleRate - fmt.sampleRate) < 0.5,
      current.channelCount == fmt.channelCount
    {
      return
    }
  }
  micRebuilding = true
  defer { micRebuilding = false }
  NSLog("fa.mic config change — rebuilding engine")
  micCleanupEngine(removeTap: micTapInstalled)
  guard let (engine, fmt) = micCreateEngine() else {
    NSLog("fa.mic rebuild failed: invalid microphone format; retrying")
    micRebuildWork?.cancel()
    let retry = DispatchWorkItem {
      guard micFileURL != nil else { return }
      micHandleConfigurationChange()
    }
    micRebuildWork = retry
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: retry)
    return
  }
  micEngine = engine
  micInputFormat = fmt
  micInputDeviceID = micCurrentInputUID()
  micResamplePos = 0
  micLastLevel = 0
  micInstallTap(engine, fmt)
  micAddConfigObserver(engine)
  do {
    try engine.start()
  } catch {
    NSLog("fa.mic rebuild start failed: \(error)")
    return
  }
  NSLog(
    "fa.mic rebuilt fmt=\(fmt.channelCount)ch@\(Int(fmt.sampleRate)) "
      + "running=\(engine.isRunning)"
  )
}

private func micStartRecording() -> Any {
  guard micFileURL == nil else {
    return FlutterError(
      code: "busy",
      message: "a recording is already in progress",
      details: nil,
    )
  }
  if let sessionError = micConfigureSession() {
    return FlutterError(
      code: "audio_session",
      message: sessionError.localizedDescription,
      details: nil,
    )
  }
  micRebuildWork?.cancel()
  micRebuildWork = nil
  let url = FileManager.default.temporaryDirectory
    .appendingPathComponent("fah-mic-\(UUID().uuidString).wav")
  do {
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let handle = try FileHandle(forWritingTo: url)
    handle.write(micWavHeader(dataBytes: 0))
    let engine: AVAudioEngine
    let tapFormat: AVAudioFormat
    let deviceID = micCurrentInputUID()
    var reuse = false
    if let existing = micEngine, let existingFormat = micInputFormat {
      let current = existing.inputNode.outputFormat(forBus: 0)
      reuse =
        deviceID == micInputDeviceID &&
        current.sampleRate > 0 &&
        current.sampleRate == existingFormat.sampleRate &&
        current.channelCount == existingFormat.channelCount
    }
    if reuse, let existing = micEngine, let existingFormat = micInputFormat {
      engine = existing
      tapFormat = existingFormat
    } else {
      micCleanupEngine(removeTap: micTapInstalled)
      guard let (created, fmt) = micCreateEngine() else {
        try? handle.close()
        try? FileManager.default.removeItem(at: url)
        micRestorePlaybackSession()
        return FlutterError(
          code: "record_failed",
          message: "invalid microphone audio format",
          details: nil,
        )
      }
      micEngine = created
      micInputFormat = fmt
      micInputDeviceID = deviceID
      engine = created
      tapFormat = fmt
    }
    // Voice processing changes the input format to a multichannel format
    // (mic on channel 0 + echo-reference metadata channels); the tap reads
    // channel 0 directly and resamples it to 16 kHz mono.
    micFileHandle = handle
    micFileURL = url
    micStartedAt = Date()
    micSampleCount = 0
    micLastLevel = 0
    micResamplePos = 0
    micInstallTap(engine, tapFormat)
    micAddConfigObserver(engine)
    if !engine.isRunning {
      try engine.start()
    }
    NSLog(
      "fa.mic start fmt=\(tapFormat.channelCount)ch@\(Int(tapFormat.sampleRate)) "
        + "running=\(engine.isRunning) reuse=\(reuse)"
    )
    let work = DispatchWorkItem { _ = micStopRecording() }
    micAutoStopWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + micMaxRecordSeconds, execute: work)
    return true
  } catch {
    micCleanupEngine(removeTap: micTapInstalled)
    try? micFileHandle?.close()
    micFileHandle = nil
    micFileURL = nil
    try? FileManager.default.removeItem(at: url)
    micRestorePlaybackSession()
    return FlutterError(
      code: "record_failed",
      message: error.localizedDescription,
      details: nil,
    )
  }
}

private func micCleanupEngine(removeTap: Bool) {
  micRemoveConfigObserver()
  if let engine = micEngine {
    if removeTap && micTapInstalled {
      engine.inputNode.removeTap(onBus: 0)
    }
    engine.stop()
  }
  micTapInstalled = false
}

private func micConsumeInput(
  _ buffer: AVAudioPCMBuffer,
  sampleRate: Double
) {
  let frames = Int(buffer.frameLength)
  guard frames > 0 else { return }
  let floats = buffer.floatChannelData?[0]
  let ints = buffer.int16ChannelData?[0]
  guard floats != nil || ints != nil else { return }
  func sampleAt(_ index: Int) -> Float {
    let i = max(0, min(frames - 1, index))
    if let f = floats {
      return f[i]
    }
    return Float(ints![i]) / 32768.0
  }
  let step = sampleRate / micTargetFormat.sampleRate
  var pos = micResamplePos
  var out = [Int16]()
  out.reserveCapacity(Int(Double(frames) / max(1, step)) + 2)
  while pos < Double(frames) {
    let idx = Int(pos)
    let frac = Float(pos - Double(idx))
    let a = sampleAt(idx)
    let b = sampleAt(idx + 1)
    let value = max(-1.0, min(1.0, a + (b - a) * frac))
    out.append(Int16(value * 32767.0))
    pos += step
  }
  micResamplePos = pos - Double(frames)
  guard !out.isEmpty else { return }
  let data = out.withUnsafeBufferPointer { Data(buffer: $0) }
  var sum = 0.0
  for sample in out {
    let v = Double(sample) / 32768.0
    sum += v * v
  }
  let rms = Float(min(1.0, sqrt(sum / Double(out.count)) * 4.0))
  micWriteQueue.async {
    guard let handle = micFileHandle else { return }
    handle.write(data)
    micSampleCount += out.count
    micLastLevel = rms
  }
}

/// Keeps the shared session in `.playAndRecord` after a mic take instead of
/// dropping to `.playback`: a barge-in monitor take ends while TTS playback
/// is still active, and switching the category there would reconfigure the
/// audio graph mid-stream. `.playAndRecord` keeps speaker output audible;
/// no `.record`-style mute occurs (the old `.record` category muted media).
private func micRestorePlaybackSession() {
  let session = AVAudioSession.sharedInstance()
  try? session.setActive(true)
}

private func micRecordingLevel() -> Any {
  guard micFileURL != nil else { return NSNull() }
  return Double(micLastLevel)
}

private func micStopRecording() -> Any {
  micAutoStopWork?.cancel()
  micAutoStopWork = nil
  guard let engine = micEngine, let url = micFileURL else {
    return FlutterError(
      code: "not_recording",
      message: "no recording is in progress",
      details: nil,
    )
  }
  _ = engine
  micCleanupEngine(removeTap: true)
  let durationMs = Int(((micStartedAt.map { Date().timeIntervalSince($0) }) ?? 0) * 1000)
  micStartedAt = nil
  micWriteQueue.sync {
    let dataBytes = UInt32(max(0, micSampleCount) * 2)
    if let handle = micFileHandle {
      try? handle.seek(toOffset: 0)
      try? handle.write(contentsOf: micWavHeader(dataBytes: dataBytes))
      try? handle.close()
    }
    micFileHandle = nil
  }
  micFileURL = nil
  micRestorePlaybackSession()
  return [
    "path": url.path,
    "durationMs": durationMs,
    "sampleRate": 16000,
  ]
}

/// The `fah/video` method channel: video frame extraction via
/// AVAssetImageGenerator for the `read_video` tool / JS bridge.
/// `extractFrames` {path, count} → [{bytes (jpeg, base64), positionMs}]
/// sampled at the centers of `count` equal timeline slices (exact times,
/// ±0.5 s tolerance). An unreadable/unseekable asset answers an empty list;
/// individual frame failures are skipped (the Dart side treats an empty
/// list as "not a readable video").
private func registerVideoChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fah/video",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "extractFrames":
      let args = call.arguments as? [String: Any] ?? [:]
      let path = args["path"] as? String ?? ""
      let count = (args["count"] as? NSNumber)?.intValue ?? 6
      extractVideoFrames(path: path, count: count) { frames in
        result(frames)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

private func extractVideoFrames(
  path: String,
  count: Int,
  completion: @escaping ([[String: Any]]) -> Void,
) {
  DispatchQueue.global(qos: .userInitiated).async {
    guard FileManager.default.fileExists(atPath: path) else {
      completion([])
      return
    }
    let asset = AVAsset(url: URL(fileURLWithPath: path))
    let durationSeconds = CMTimeGetSeconds(asset.duration)
    guard durationSeconds.isFinite, durationSeconds > 0 else {
      completion([])
      return
    }
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
    generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
    // Cap the frame size: each jpeg rides the vision request as base64.
    generator.maximumSize = CGSize(width: 768, height: 768)
    let n = max(1, min(count, 12))
    var frames: [[String: Any]] = []
    for index in 0..<n {
      // Center of each equal slice — avoids the often-black first frame.
      let position = durationSeconds * (Double(index) + 0.5) / Double(n)
      let time = CMTime(seconds: position, preferredTimescale: 600)
      guard let image = try? generator.copyCGImage(at: time, actualTime: nil),
        let data = UIImage(cgImage: image).jpegData(compressionQuality: 0.8)
      else { continue }
      frames.append([
        "bytes": data.base64EncodedString(),
        "positionMs": Int((position * 1000).rounded()),
      ])
    }
    completion(frames)
  }
}

/// The `fah/notify` method channel: LOCAL user notifications via
/// Shows banners for notifications delivered while the app is in the
/// foreground — iOS/macOS suppress them by default, which made scheduled
/// reminders look like they never fired.
private final class FaNotificationDelegate: NSObject,
  UNUserNotificationCenterDelegate
{
  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler:
      @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .sound, .badge])
  }
}

private let faNotificationDelegate = FaNotificationDelegate()

/// UNUserNotificationCenter — no remote pushes, no background modes.
/// Methods: `requestAccess`, `schedule` {title, body, id?, delaySeconds?}
/// answering the scheduled id (immediate when delaySeconds is absent/zero,
/// otherwise a one-shot UNTimeIntervalNotificationTrigger — no repeats),
/// `cancel` {id}, and `cancelAll`.
private func registerNotifyChannel(messenger: FlutterBinaryMessenger) {
  UNUserNotificationCenter.current().delegate = faNotificationDelegate
  let channel = FlutterMethodChannel(
    name: "fah/notify",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "requestAccess":
      // The OS shows its prompt at most once; later calls return the stored
      // decision without prompting again.
      UNUserNotificationCenter.current().requestAuthorization(
        options: [.alert, .sound, .badge],
      ) { granted, _ in
        DispatchQueue.main.async { result(granted) }
      }
    case "schedule":
      let args = call.arguments as? [String: Any] ?? [:]
      notifySchedule(args: args, result: result)
    case "cancel":
      let args = call.arguments as? [String: Any] ?? [:]
      notifyCancel(id: args["id"] as? String ?? "")
      result(true)
    case "cancelAll":
      let center = UNUserNotificationCenter.current()
      center.removeAllPendingNotificationRequests()
      center.removeAllDeliveredNotifications()
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

/// Adds a local notification request and answers its id (or a FlutterError).
/// A nil trigger delivers immediately; a positive delaySeconds schedules a
/// one-shot time-interval trigger.
private func notifySchedule(args: [String: Any], result: @escaping FlutterResult) {
  guard let title = args["title"] as? String, !title.isEmpty else {
    result(
      FlutterError(
        code: "bad_args",
        message: "title is required",
        details: nil,
      ),
    )
    return
  }
  let id = (args["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
  let content = UNMutableNotificationContent()
  content.title = title
  if let body = args["body"] as? String, !body.isEmpty { content.body = body }
  content.sound = .default
  let delay = (args["delaySeconds"] as? NSNumber)?.doubleValue ?? 0
  let trigger =
    delay > 0
    ? UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
    : nil
  let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
  UNUserNotificationCenter.current().add(request) { error in
    DispatchQueue.main.async {
      if let error = error {
        result(
          FlutterError(
            code: "schedule_failed",
            message: error.localizedDescription,
            details: nil,
          ),
        )
      } else {
        result(id)
      }
    }
  }
}

/// Cancels a scheduled (and already-delivered) notification by id.
private func notifyCancel(id: String) {
  guard !id.isEmpty else { return }
  let center = UNUserNotificationCenter.current()
  center.removePendingNotificationRequests(withIdentifiers: [id])
  center.removeDeliveredNotifications(withIdentifiers: [id])
}

/// Presentation anchor for ASWebAuthenticationSession: the key window of any
/// active window scene (falls back to the first window of any scene).
private final class FaWebAuthPresentationContext: NSObject,
  ASWebAuthenticationPresentationContextProviding
{
  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else { continue }
      if let keyWindow = windowScene.windows.first(where: { $0.isKeyWindow }) {
        return keyWindow
      }
    }
    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else { continue }
      if let window = windowScene.windows.first { return window }
    }
    return ASPresentationAnchor()
  }
}

private let faWebAuthPresentationContext = FaWebAuthPresentationContext()
private var faActiveWebAuthSession: ASWebAuthenticationSession?

/// The `fah/web_auth_session` method channel: a system-browser auth session
/// (ASWebAuthenticationSession) for SSO flows that need Safari-grade web
/// capabilities — most notably WebAuthn/passkeys (Face ID), which embedded
/// WKWebViews cannot use without a `webcredentials` associated-domain
/// relationship with the relying party (impossible for arbitrary IdPs like
/// the CodeMie SSO page). `authenticate {url, callbackScheme}` presents the
/// session and answers the intercepted callback URL (or nil when the user
/// cancels); a start failure answers an `auth_session_unavailable`
/// FlutterError so the Dart side can fall back to the in-app WebView.
private func registerWebAuthSessionChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fah/web_auth_session",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "authenticate":
      let args = call.arguments as? [String: Any] ?? [:]
      guard let urlString = args["url"] as? String, let url = URL(string: urlString)
      else {
        result(
          FlutterError(code: "bad_args", message: "url is required", details: nil)
        )
        return
      }
      faActiveWebAuthSession?.cancel()
      let session = ASWebAuthenticationSession(
        url: url,
        callbackURLScheme: args["callbackScheme"] as? String,
      ) { callbackURL, error in
        faActiveWebAuthSession = nil
        if let authError = error as? ASWebAuthenticationSessionError,
          authError.code == .canceledLogin
        {
          result(nil)
          return
        }
        if let error = error {
          result(
            FlutterError(
              code: "auth_session_failed",
              message: error.localizedDescription,
              details: nil,
            )
          )
          return
        }
        result(callbackURL?.absoluteString)
      }
      session.presentationContextProvider = faWebAuthPresentationContext
      // Share the Safari cookie store — the user may already have a session
      // with the IdP, and passkeys require the non-ephemeral context.
      session.prefersEphemeralWebBrowserSession = false
      faActiveWebAuthSession = session
      if !session.start() {
        faActiveWebAuthSession = nil
        result(
          FlutterError(
            code: "auth_session_unavailable",
            message: "ASWebAuthenticationSession could not start",
            details: nil,
          )
        )
      }
    case "cancel":
      faActiveWebAuthSession?.cancel()
      faActiveWebAuthSession = nil
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

/// The `fa/clipboard_files` method channel: thin native clipboard FILE
/// reading for the composer's smart paste (issue #1979 — owner decision:
/// our own ~100-line reader instead of the super_native_extensions chain).
/// `readClipboardFiles` walks `UIPasteboard.general.items`, picks the
/// `public.file-url` flavors (what the Files app puts on the clipboard for
/// "Copy" and share-sheet copies), and reads each file's bytes through its
/// staged security-scoped URL. Answers
/// `{files: [{name, bytes}], unsupported: bool}` — `unsupported` fires when
/// file-shaped flavors were present but could not be staged (so the Dart
/// side can show the explicit hint instead of silence).
private func registerClipboardFilesChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fa/clipboard_files",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "readClipboardFiles":
      result(FaClipboardFilesReader.read())
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

private enum FaClipboardFilesReader {
  static let maxFileBytes = 32 * 1024 * 1024

  static func read() -> [String: Any] {
    let pasteboard = UIPasteboard.general
    var files: [[String: Any]] = []
    var unsupported = false
    for item in pasteboard.items {
      for (uti, value) in item {
        if uti == UTType.fileURL.identifier || uti == "public.file-url",
          let entry = readFileValue(value) {
          files.append(entry)
        } else if uti == UTType.data.identifier || uti == "public.data" {
          // Raw data flavor without a usable file URL: visible file-ish
          // content we cannot stage → the unsupported hint.
          unsupported = true
        }
      }
    }
    return ["files": files, "unsupported": unsupported]
  }

  /// Reads one pasteboard value: an NSURL (bridged file URL) or an archived
  /// URL data blob, through its security-scoped access.
  static func readFileValue(_ value: Any) -> [String: Any]? {
    let url: URL?
    if let direct = value as? URL {
      url = direct
    } else if let data = value as? Data {
      url = try? NSKeyedUnarchiver.unarchivedObject(
        ofClass: NSURL.self, from: data) as URL?
    } else {
      url = nil
    }
    guard let fileURL = url, fileURL.isFileURL else { return nil }
    let scoped = fileURL.startAccessingSecurityScopedResource()
    defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
    guard
      let data = try? Data(contentsOf: fileURL),
      data.count <= maxFileBytes
    else { return nil }
    return [
      "name": fileURL.lastPathComponent,
      "bytes": data,
    ]
  }
}


// ── Streaming PCM player (`fah/stream_audio`) ─────────────────────────────
// One AVAudioEngine graph per utterance: PCM16 LE 24 kHz mono frames are
// scheduled on an AVAudioPlayerNode and play back-to-back; `drain` resolves
// when every scheduled buffer finished; `AVAudioUnitTimePitch` applies the
// live speed slider without restarting playback (pitch-preserving).
private final class StreamAudioEnginePlayer {
  private var engine: AVAudioEngine?
  private var player: AVAudioPlayerNode?
  private var varispeed: AVAudioUnitTimePitch?
  private var format: AVAudioFormat?
  private var pending = 0
  private var generation = 0
  private var paused = false
  private var volume: Float = 1.0
  private var drainResults: [FlutterResult] = []

  func start(sampleRate: Double, channels: AVAudioChannelCount, speed: Double) throws {
    stop()
    generation += 1
    guard let format = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: sampleRate,
      channels: channels,
      interleaved: false,
    ) else {
      throw NSError(domain: "fah/stream_audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "invalid PCM format"])
    }
    #if os(iOS)
    // Keep the AEC-capable category for the whole live-voice call: the
    // barge-in mic starts while TTS is already playing, and switching from
    // `.playback` to `.playAndRecord` mid-stream reconfigures the graph.
    let session = AVAudioSession.sharedInstance()
    // Same voice-call mode as the capture path (card C6): one session mode
    // for the whole call, so the barge-in mic and the TTS graph share the
    // telephony signal-processing chain.
    if (try? session.setCategory(
      .playAndRecord,
      mode: .voiceChat,
      options: [.allowBluetooth, .defaultToSpeaker]
    )) == nil {
      try? session.setCategory(
        .playAndRecord,
        mode: .default,
        options: [.allowBluetooth, .defaultToSpeaker]
      )
    }
    try? session.setActive(true)
    #endif
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let varispeed = AVAudioUnitTimePitch()
    engine.attach(player)
    engine.attach(varispeed)
    engine.connect(player, to: varispeed, format: format)
    engine.connect(varispeed, to: engine.mainMixerNode, format: format)
    varispeed.rate = Float(max(0.5, min(2.0, speed)))
    player.volume = volume
    engine.prepare()
    try engine.start()
    player.play()
    self.engine = engine
    self.player = player
    self.varispeed = varispeed
    self.format = format
    self.pending = 0
    self.paused = false
  }

  func push(_ data: Data) {
    guard let player = player, let format = format else { return }
    let frameCount = data.count / 2
    guard frameCount > 0,
      let buffer = AVAudioPCMBuffer(
        pcmFormat: format,
        frameCapacity: AVAudioFrameCount(frameCount),
      )
    else { return }
    buffer.frameLength = AVAudioFrameCount(frameCount)
    data.withUnsafeBytes { raw in
      guard let src = raw.bindMemory(to: Int16.self).baseAddress else { return }
      guard let dst = buffer.floatChannelData?[0] else { return }
      for i in 0..<frameCount {
        dst[i] = Float(Int16(littleEndian: src[i])) / 32768.0
      }
    }
    pending += 1
    let gen = generation
    player.scheduleBuffer(buffer) { [weak self] in
      DispatchQueue.main.async {
        guard let self = self, self.generation == gen else { return }
        if self.pending > 0 { self.pending -= 1 }
        self.flushDrains()
      }
    }
    if !paused && !player.isPlaying { player.play() }
  }

  func drain(_ result: @escaping FlutterResult) {
    if pending == 0 || player == nil {
      result(nil)
      return
    }
    drainResults.append(result)
  }

  private func flushDrains() {
    guard pending == 0 else { return }
    let results = drainResults
    drainResults.removeAll()
    for result in results { result(nil) }
  }

  func setSpeed(_ speed: Double) {
    varispeed?.rate = Float(max(0.5, min(2.0, speed)))
  }

  func setVolume(_ value: Double) {
    volume = Float(max(0.0, min(1.0, value)))
    player?.volume = volume
  }

  func pause() {
    paused = true
    player?.pause()
  }

  func resume() {
    paused = false
    if let engine = self.engine, !engine.isRunning { try? engine.start() }
    player?.play()
  }

  func stop() {
    paused = false
    generation += 1
    pending = 0
    player?.stop()
    engine?.stop()
    engine = nil
    player = nil
    varispeed = nil
    format = nil
    let results = drainResults
    drainResults.removeAll()
    for result in results { result(nil) }
  }
}

/// Owns one independent [StreamAudioEnginePlayer] per `streamId`. Live voice
/// agents each push their own stream, so their TTS graphs run in parallel
/// (mixed by the OS/audio engine) instead of interleaving frames into a
/// single sequential queue. `stop` without a streamId tears down all streams
/// for older Dart callers.
private final class StreamAudioHub {
  private var players: [String: StreamAudioEnginePlayer] = [:]

  private func player(_ streamId: String) -> StreamAudioEnginePlayer {
    if let existing = players[streamId] { return existing }
    let created = StreamAudioEnginePlayer()
    players[streamId] = created
    return created
  }

  func start(
    streamId: String,
    sampleRate: Double,
    channels: AVAudioChannelCount,
    speed: Double
  ) throws {
    try player(streamId).start(sampleRate: sampleRate, channels: channels, speed: speed)
  }

  func push(streamId: String, data: Data) {
    players[streamId]?.push(data)
  }

  func drain(streamId: String, _ result: @escaping FlutterResult) {
    if let existing = players[streamId] {
      existing.drain(result)
    } else {
      result(nil)
    }
  }

  func setSpeed(streamId: String, speed: Double) {
    players[streamId]?.setSpeed(speed)
  }

  func setVolume(streamId: String, volume: Double) {
    players[streamId]?.setVolume(volume)
  }

  func pause(streamId: String) {
    players[streamId]?.pause()
  }

  func resume(streamId: String) {
    players[streamId]?.resume()
  }

  func stop(streamId: String?) {
    guard let streamId else {
      for player in players.values { player.stop() }
      players.removeAll()
      return
    }
    players.removeValue(forKey: streamId)?.stop()
  }
}

private func registerStreamAudioChannel(messenger: FlutterBinaryMessenger) {
  let audio = StreamAudioHub()
  let channel = FlutterMethodChannel(
    name: "fah/stream_audio",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "start":
      let args = call.arguments as? [String: Any] ?? [:]
      let streamId = args["streamId"] as? String ?? "default"
      let sampleRate = (args["sampleRate"] as? NSNumber)?.doubleValue ?? 24000
      let channels = AVAudioChannelCount((args["channels"] as? NSNumber)?.intValue ?? 1)
      let speed = (args["speed"] as? NSNumber)?.doubleValue ?? 1.0
      do {
        try audio.start(streamId: streamId, sampleRate: sampleRate, channels: channels, speed: speed)
        result(nil)
      } catch {
        result(FlutterError(code: "start_failed", message: "\(error)", details: nil))
      }
    case "push":
      if let map = call.arguments as? [String: Any],
        let typed = map["pcm"] as? FlutterStandardTypedData
      {
        let streamId = map["streamId"] as? String ?? "default"
        audio.push(streamId: streamId, data: typed.data)
        result(nil)
        return
      }
      // Legacy raw-bytes payload.
      guard let typed = call.arguments as? FlutterStandardTypedData else {
        result(FlutterError(code: "bad_args", message: "push expects pcm bytes", details: nil))
        return
      }
      audio.push(streamId: "default", data: typed.data)
      result(nil)
    case "drain":
      let args = call.arguments as? [String: Any] ?? [:]
      let streamId = args["streamId"] as? String ?? "default"
      audio.drain(streamId: streamId, result)
    case "setVolume":
      let args = call.arguments as? [String: Any] ?? [:]
      let streamId = args["streamId"] as? String ?? "default"
      let volume = (args["volume"] as? NSNumber)?.doubleValue ?? 1.0
      audio.setVolume(streamId: streamId, volume: volume)
      result(nil)
    case "setSpeed":
      let args = call.arguments as? [String: Any] ?? [:]
      let streamId = args["streamId"] as? String ?? "default"
      let speed = (args["speed"] as? NSNumber)?.doubleValue ?? 1.0
      audio.setSpeed(streamId: streamId, speed: speed)
      result(nil)
    case "pause":
      let args = call.arguments as? [String: Any] ?? [:]
      let streamId = args["streamId"] as? String ?? "default"
      audio.pause(streamId: streamId)
      result(nil)
    case "resume":
      let args = call.arguments as? [String: Any] ?? [:]
      let streamId = args["streamId"] as? String ?? "default"
      audio.resume(streamId: streamId)
      result(nil)
    case "stop":
      let args = call.arguments as? [String: Any] ?? [:]
      audio.stop(streamId: args["streamId"] as? String)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
