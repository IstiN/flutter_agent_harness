import AVFoundation
import Cocoa
import Contacts
import CoreAudio
import EventKit
import FlutterMacOS
import UserNotifications

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame

    // Modern unified titlebar: the native traffic lights float over
    // Flutter content — no solid title-bar band and no duplicated text
    // title (it stays for Dock/Mission Control only). Use the regular
    // unified geometry rather than unifiedCompact: the latter collapses
    // the titlebar vertically and makes the controls feel cramped against
    // the messenger's own header. The neutral background matches the glass
    // messenger palette without making the Flutter scaffold transparent.
    titlebarAppearsTransparent = true
    titleVisibility = .hidden
    styleMask.insert(.fullSizeContentView)
    if #available(macOS 11.0, *) {
      toolbarStyle = .unified
    }
    // The toolbar is invisible chrome: it hosts the traffic lights at the
    // stock position and keeps the titlebar's SafeArea geometry stable
    // (without it the lights drift and full-size content gets clipped under
    // the window controls). Its baseline separator stays off so no strip
    // is painted over the messenger chrome.
    toolbar = NSToolbar(identifier: "FaToolbar")
    toolbar?.showsBaselineSeparator = false
    isMovableByWindowBackground = true
    // A neutral (not dark) window background: rounded-corner slivers and
    // any pre-first-frame flash must not tint against light themes.
    backgroundColor = NSColor.windowBackgroundColor

    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    // Custom channels register against the ENGINE's binary messenger — in
    // current Flutter macOS, FlutterViewController conforms only to
    // FlutterPluginRegistry, so casting it to FlutterBinaryMessenger fails
    // and silently dropped every custom channel (permissions, keychain,
    // mic, …) on macOS.
    let messenger = flutterViewController.engine.binaryMessenger
    registerProjectFolderChannel(messenger: messenger)
    registerCalendarChannel(messenger: messenger)
    registerContactsChannel(messenger: messenger)
    registerHealthChannel(messenger: messenger)
    registerHomeChannel(messenger: messenger)
    registerICloudChannel(messenger: messenger)
    registerKeychainChannel(messenger: messenger)
    registerMicChannel(messenger: messenger)
    registerNotifyChannel(messenger: messenger)
    registerVideoChannel(messenger: messenger)
    registerClipboardFilesChannel(messenger: messenger)
    registerStreamAudioChannel(messenger: messenger)

    super.awakeFromNib()

    if ProcessInfo.processInfo.arguments.contains("--request-calendar-access") {
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
        NSApp.activate(ignoringOtherApps: true)
        requestCalendarAccess { response in
          NSLog("Calendar access bootstrap result: \(String(describing: response))")
          let calendars = calendarEventStore.calendars(for: .event)
          let start = Calendar.current.date(byAdding: .year, value: -1, to: Date()) ?? Date()
          let end = Calendar.current.date(byAdding: .year, value: 1, to: Date()) ?? Date()
          let predicate = calendarEventStore.predicateForEvents(
            withStart: start,
            end: end,
            calendars: nil,
          )
          let events = calendarEventStore.events(matching: predicate)
          NSLog(
            "Calendar diagnostics: status=\(calendarAuthorizationStatus()), "
              + "calendars=\(calendars.map(\.title)), eventsInTwoYears=\(events.count)",
          )
        }
      }
    }
  }

}

/// The `fah/project_folder` method channel: native directory picking via
/// NSOpenPanel plus security-scoped bookmark lifecycle, so a user-selected
/// project folder stays accessible to the sandboxed app across restarts.
private func registerProjectFolderChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fah/project_folder",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "pickDirectory":
      let initial = (call.arguments as? [String: Any])?["path"] as? String
      result(pickDirectoryWithBookmark(initialPath: initial))
    case "startAccessing":
      let bookmark = call.arguments as? String ?? ""
      result(startAccessing(bookmarkBase64: bookmark))
    case "stopAccessing":
      let bookmark = call.arguments as? String ?? ""
      stopAccessing(bookmarkBase64: bookmark)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

/// Opens an NSOpenPanel for a single directory and returns the chosen path
/// plus a security-scoped bookmark for it, or nil when cancelled.
private func pickDirectoryWithBookmark(initialPath: String? = nil) -> [String: String]? {
  let panel = NSOpenPanel()
  panel.canChooseDirectories = true
  panel.canChooseFiles = false
  panel.allowsMultipleSelection = false
  panel.canCreateDirectories = true
  panel.prompt = "Open"
  panel.message = "Choose a project folder the agent may work in"
  if let initialPath, !initialPath.isEmpty {
    // Allow-access for a known session folder: the panel opens AT it, so
    // Open grants exactly that folder without any navigation.
    panel.directoryURL = URL(fileURLWithPath: initialPath, isDirectory: true)
    panel.prompt = "Allow Access"
  }
  guard panel.runModal() == .OK, let url = panel.url else { return nil }
  guard let bookmark = try? url.bookmarkData(
    options: .withSecurityScope,
    includingResourceValuesForKeys: nil,
    relativeTo: nil,
  ) else {
    NSLog("pickDirectoryWithBookmark: failed to create security-scoped bookmark for %@", url.path)
    return nil
  }
  return [
    "path": url.path,
    "bookmark": bookmark.base64EncodedString(),
  ]
}

/// Resolves a security-scoped bookmark and starts accessing the resource.
/// False when the bookmark is stale or the folder is gone.
private func startAccessing(bookmarkBase64: String) -> Bool {
  guard let data = Data(base64Encoded: bookmarkBase64) else { return false }
  var stale = false
  guard
    let url = try? URL(
      resolvingBookmarkData: data,
      options: [.withSecurityScope],
      relativeTo: nil,
      bookmarkDataIsStale: &stale,
    ), !stale
  else { return false }
  return url.startAccessingSecurityScopedResource()
}

/// Best-effort stop of a previously started security-scoped access.
private func stopAccessing(bookmarkBase64: String) {
  guard let data = Data(base64Encoded: bookmarkBase64) else { return }
  var stale = false
  guard
    let url = try? URL(
      resolvingBookmarkData: data,
      options: [.withSecurityScope],
      relativeTo: nil,
      bookmarkDataIsStale: &stale,
    )
  else { return }
  url.stopAccessingSecurityScopedResource()
}

/// The `fah/icloud` method channel: iCloud Drive ubiquity container access
/// for the session/apps sync. `containerUrl` → the absolute path of the
/// container's Documents directory, or nil when iCloud is unavailable (not
/// signed in, or the iCloud capability/container id missing from the
/// provisioning profile). `syncStatus` → {available, containerUrl?}. The
/// file copy itself happens Dart-side once the container URL is known.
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
    default:
      result(FlutterMethodNotImplemented)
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

/// Requests full access to events (macOS 14+ API; the legacy requestAccess
/// on older systems). The OS shows its prompt at most once.
private func requestCalendarAccess(result: @escaping FlutterResult) {
  if #available(macOS 14.0, *) {
    calendarEventStore.requestFullAccessToEvents { granted, error in
      DispatchQueue.main.async {
        if let error {
          result(
            FlutterError(
              code: "calendar_access_failed",
              message: error.localizedDescription,
              details: calendarAuthorizationStatus(),
            ),
          )
        } else {
          result(granted)
        }
      }
    }
  } else {
    calendarEventStore.requestAccess(to: .event) { granted, error in
      DispatchQueue.main.async {
        if let error {
          result(
            FlutterError(
              code: "calendar_access_failed",
              message: error.localizedDescription,
              details: calendarAuthorizationStatus(),
            ),
          )
        } else {
          result(granted)
        }
      }
    }
  }
}

private func calendarAuthorizationStatus() -> String {
  switch EKEventStore.authorizationStatus(for: .event) {
  case .notDetermined: return "notDetermined"
  case .restricted: return "restricted"
  case .denied: return "denied"
  case .fullAccess: return "fullAccess"
  case .writeOnly: return "writeOnly"
  case .authorized: return "authorized"
  @unknown default: return "unknown"
  }
}

/// Events overlapping [startMs, endMs) as Flutter-friendly maps; empty when
/// access is not granted (the Dart side requests access before calling).
private func calendarEvents(startMs: Int64, endMs: Int64) -> [[String: Any]] {
  let status = EKEventStore.authorizationStatus(for: .event)
  let authorized: Bool
  if #available(macOS 14.0, *) {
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
/// read path applies (macOS 14+ API; legacy status on older systems).
private func calendarWriteAccessGranted() -> Bool {
  let status = EKEventStore.authorizationStatus(for: .event)
  if #available(macOS 14.0, *) {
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

/// The `fah/keychain` method channel: app-scoped Keychain storage for API
/// keys (service `fa.app`). Methods: `isAvailable`, `readAll` (every entry
/// as a name→value map), `set` {name, value}, and `delete` {name}. Values
/// never leave the device (AfterFirstUnlockThisDeviceOnly — no iCloud
/// backup of secrets). Works inside the app sandbox for app-private items.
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
  // macOS's file-based keychain rejects kSecReturnData combined with
  // kSecMatchLimitAll (errSecParam -50), so list attributes first and fetch
  // each value with a single-item data query.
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

/// Whether the store may read contacts.
private func contactsAccessGranted() -> Bool {
  CNContactStore.authorizationStatus(for: .contacts) == .authorized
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
/// is malformed or the system refuses it.
private func contactsOpenUrl(_ urlString: String) -> Any {
  guard let url = URL(string: urlString) else {
    return FlutterError(
      code: "bad_url",
      message: "Cannot parse URL: \(urlString)",
      details: nil,
    )
  }
  guard NSWorkspace.shared.urlForApplication(toOpen: url) != nil else {
    return FlutterError(
      code: "no_handler",
      message:
        "No app on this Mac can open \(url.scheme ?? urlString) links "
        + "(no phone/messaging handler configured)",
      details: nil,
    )
  }
  return NSWorkspace.shared.open(url)
}

/// The `fah/home` method channel: HomeKit is not part of the macOS SDK,
/// so the channel is registered but reports every call as unsupported.
private func registerHomeChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(
    name: "fah/home",
    binaryMessenger: messenger,
  )
  channel.setMethodCallHandler { call, result in
    switch call.method {
    case "isAvailable", "requestAccess":
      result(false)
    case "listHomes", "listRooms", "listAccessories", "readAccessory",
      "writeCharacteristic", "listScenes", "executeScene", "setPower",
      "setBrightness", "setTargetTemperature":
      result(
        FlutterError(
          code: "unsupported",
          message: "HomeKit is not available on macOS",
          details: nil,
        ),
      )
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

/// The `fah/mic` method channel: microphone capture to a temporary .wav
/// file (AVAudioRecorder, PCM16 16 kHz mono, auto-stop at 120 s — no
/// streaming). Methods: `isAvailable`, `requestAccess`, `startRecording`,
/// and `stopRecording` → {path, durationMs, sampleRate}. Needs the
/// `com.apple.security.device.audio-input` entitlement (sandbox) and the
/// NSMicrophoneUsageDescription Info.plist string.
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
      switch AVCaptureDevice.authorizationStatus(for: .audio) {
      case .authorized:
        result(true)
      case .notDetermined:
        AVCaptureDevice.requestAccess(for: .audio) { granted in
          DispatchQueue.main.async { result(granted) }
        }
      default:
        result(false)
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
private var micConfigObserver: NSObjectProtocol?
private var micRebuilding = false
private var micConfigWork: DispatchWorkItem?
private var micRebuildWork: DispatchWorkItem?
private var micInputDeviceID: AudioDeviceID = 0

private func micDefaultInputDeviceID() -> AudioDeviceID {
  var deviceID = AudioDeviceID(0)
  var size = UInt32(MemoryLayout<AudioDeviceID>.size)
  var address = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDefaultInputDevice,
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain
  )
  let status = AudioObjectGetPropertyData(
    AudioObjectID(kAudioObjectSystemObject),
    &address,
    0,
    nil,
    &size,
    &deviceID
  )
  return status == noErr ? deviceID : 0
}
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
      if #available(macOS 14.0, *) {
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
  if let observer = micConfigObserver {
    NotificationCenter.default.removeObserver(observer)
    micConfigObserver = nil
  }
}

private func micAddConfigObserver(_ engine: AVAudioEngine) {
  micRemoveConfigObserver()
  micConfigObserver = NotificationCenter.default.addObserver(
    forName: .AVAudioEngineConfigurationChange,
    object: engine,
    queue: .main
  ) { _ in
    // AirPods/route switches fire a burst of config-change notifications;
    // debounce the rebuild so the graph is not torn down mid-transition.
    micConfigWork?.cancel()
    let work = DispatchWorkItem { micHandleConfigurationChange() }
    micConfigWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
  }
}

/// macOS fires AVAudioEngineConfigurationChange when the default input
/// device changes (e.g. switching to headphones) or the hardware format
/// changes. The old engine/tap keeps "running" but delivers silence, so
/// rebuild the graph with the new input format and keep recording into the
/// same take file.
private func micHandleConfigurationChange() {
  guard micFileURL != nil, !micRebuilding else { return }
  // Enabling voice processing / starting the engine can itself post
  // AVAudioEngineConfigurationChange for the freshly created graph. If the
  // input device and format are unchanged and the engine is running, that
  // is a self-triggered notification: rebuilding here would loop forever
  // (tearing the tap down every ~0.3 s and recording only silence).
  let currentDevice = micDefaultInputDeviceID()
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
    // AirPods may still be switching the route: retry until the input
    // format is usable (or the take ends).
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
  micInputDeviceID = micDefaultInputDeviceID()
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
      + "running=\(engine.isRunning) device=\(micInputDeviceID)"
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
    let deviceID = micDefaultInputDeviceID()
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
        + "running=\(engine.isRunning) reuse=\(reuse) device=\(deviceID)"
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

private func micRecordingLevel() -> Any {
  guard micFileURL != nil else { return NSNull() }
  return micLastLevel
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
      guard let image = try? generator.copyCGImage(at: time, actualTime: nil) else {
        continue
      }
      let bitmap = NSBitmapImageRep(cgImage: image)
      guard
        let data = bitmap.representation(
          using: .jpeg,
          properties: [.compressionFactor: 0.8],
        )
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
/// `cancel` {id}, and `cancelAll`. UserNotifications works inside the app
/// sandbox — no entitlement is needed (unlike calendar/contacts/mic).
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

/// The `fa/clipboard_files` method channel: thin native clipboard FILE
/// reading for the composer's smart paste (issue #1979 — owner decision:
/// our own ~50-line reader instead of the super_native_extensions chain).
/// `readClipboardFiles` pulls the file URLs Finder puts on the pasteboard
/// (`public.file-url` / the legacy `NSFilenamesPboardType`, both surfaced
/// by `readObjects(forClasses: [NSURL.self])`) and reads each file's
/// bytes. Answers `{files: [{name, bytes}], unsupported: bool}` — same
/// contract as the iOS reader.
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
    guard let urls = NSPasteboard.general.readObjects(
      forClasses: [NSURL.self],
      options: [NSPasteboard.ReadingOptionKey.urlReadingFileURLsOnly: true],
    ) as? [URL] else {
      return ["files": [[String: Any]](), "unsupported": false]
    }
    var files: [[String: Any]] = []
    for url in urls {
      if let entry = readFile(at: url) {
        files.append(entry)
      }
    }
    // macOS clipboard file reads of user-intent copies are permitted by
    // the sandbox; a rare failure surfaces as plain silence with the text
    // rules intact.
    return ["files": files, "unsupported": false]
  }

  static func readFile(at url: URL) -> [String: Any]? {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    guard
      let data = try? Data(contentsOf: url),
      data.count <= maxFileBytes
    else { return nil }
    return [
      "name": url.lastPathComponent,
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
  private var pendingPcm = Data()
  private var configObserver: NSObjectProtocol?
  private let minBufferBytes = 24 * 1024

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
    // Voice-call session mode (card C6): `.voiceChat` enables the telephony
    // signal-processing chain (AEC/NS/AGC) for the whole call.
    if (try? AVAudioSession.sharedInstance().setCategory(
      .playAndRecord,
      mode: .voiceChat,
      options: [.allowBluetooth, .defaultToSpeaker]
    )) == nil {
      try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
    }
    try? AVAudioSession.sharedInstance().setActive(true)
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
    if let observer = configObserver {
      NotificationCenter.default.removeObserver(observer)
    }
    // Output-route changes (AirPods plug-in/out) stop the AVAudioEngine
    // silently; rebuild the graph and keep playing the next chunks.
    configObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: engine,
      queue: .main
    ) { [weak self] _ in
      self?.handleConfigurationChange()
    }
  }

  private func handleConfigurationChange() {
    guard let fmt = format, engine != nil, player != nil else { return }
    let speed = Double(varispeed?.rate ?? 1.0)
    NSLog(
      "fa.stream_audio config change — rebuilding graph "
        + "(fmt=\(fmt.channelCount)ch@\(Int(fmt.sampleRate)) speed=\(speed))"
    )
    // Keep pendingPcm (not yet scheduled); already scheduled frames are
    // dropped when the old engine stops. Any waiting drain completes so the
    // Dart turn can finish and the next utterance uses the new route.
    do {
      try start(
        sampleRate: fmt.sampleRate,
        channels: fmt.channelCount,
        speed: speed
      )
    } catch {
      NSLog("fa.stream_audio rebuild failed: \(error)")
    }
  }

  func push(_ data: Data) {
    guard player != nil, format != nil else { return }
    pendingPcm.append(data)
    // Coalesce the ~8 KB frames from the TTS websocket into ~0.5 s buffers
    // before scheduling: scheduling hundreds of tiny buffers on
    // AVAudioPlayerNode (and dispatching a completion per buffer) sounded
    // choppy. The first Dart jitter batch is already 24 KB, so the first
    // scheduled buffer still fires immediately.
    while pendingPcm.count >= minBufferBytes {
      let chunk = Data(pendingPcm.prefix(minBufferBytes))
      pendingPcm.removeFirst(minBufferBytes)
      scheduleChunk(chunk)
    }
  }

  private func scheduleChunk(_ data: Data) {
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
    // Always kick playback: after a buffer underrun AVAudioPlayerNode can
    // report isPlaying == true while it has nothing scheduled/rendering, so
    // an `if !isPlaying` guard left later chunks silently queued and their
    // completion handlers never fired (voice stuck in speaking until stop).
    if let engine = self.engine, !engine.isRunning { try? engine.start() }
    // Always kick playback on every scheduled buffer: after an underrun the
    // player can report isPlaying == true while silently rendering nothing,
    // so the old pending<=1 guard could leave later chunks muted forever.
    if !paused { player.play() }
  }

  private func flushPendingPcm() {
    if pendingPcm.isEmpty { return }
    let remainder = Data(pendingPcm)
    pendingPcm.removeAll(keepingCapacity: true)
    scheduleChunk(remainder)
  }

  func drain(_ result: @escaping FlutterResult) {
    flushPendingPcm()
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
    if let observer = configObserver {
      NotificationCenter.default.removeObserver(observer)
      configObserver = nil
    }
    pendingPcm.removeAll(keepingCapacity: true)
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
