import 'dart:convert';
import 'dart:developer' as developer;

import 'package:crypto/crypto.dart';

import '../drive/drive_config.dart';
import '../model_roles/media_model_slots.dart'
    show
        TranscriptionWire,
        mediaModelSlotIds,
        transcriptionWireFromName,
        transcriptionWireNames;
import '../model_roles/roles_config.dart' show modelRoleIds;
import 'fa_product_svg_icon.dart';

/// Resolves additive product text translations without changing the scalar
/// fallback consumed by older hosts: exact locale, language, English,
/// scalar fallback, then the first declared translation.
String resolveFaProductLabel(
  String fallback,
  Map<String, String> translations,
  String? locale,
) {
  String? translation(String tag) {
    for (final entry in translations.entries) {
      if (entry.key.toLowerCase() == tag) return entry.value;
    }
    return null;
  }

  if (locale != null && locale.isNotEmpty) {
    final normalized = locale.replaceAll('_', '-');
    final exact = translation(normalized.toLowerCase());
    if (exact != null) return exact;
    final dash = normalized.indexOf('-');
    if (dash > 0) {
      final language = translation(normalized.substring(0, dash).toLowerCase());
      if (language != null) return language;
    }
  }
  final english = translation('en');
  if (english != null) return english;
  if (fallback.isNotEmpty) return fallback;
  return translations.values.firstOrNull ?? fallback;
}

/// One validated, build-time action rendered after the product brand.
final class FaProductHeaderLink {
  const FaProductHeaderLink({
    required this.label,
    required this.url,
    this.icon,
    this.labelI18n = const {},
  });

  final String label;
  final Uri url;

  /// Optional locale-to-label overrides; [label] remains the default.
  final Map<String, String> labelI18n;

  String labelFor(String? locale) =>
      resolveFaProductLabel(label, labelI18n, locale);

  /// The only declarative icon currently supported is `open_in_new`.
  final String? icon;
}

/// The declarative rail-link icon names (gh-2567): snake_case Material
/// icon ids the shell can render. `flutter_app` maps each name to its
/// `Icons.*` constant; names outside this set drop the entry with a build
/// warning, exactly like the other malformed rail entries.
const Set<String> faProductRailIconNames = {
  'article',
  'bolt',
  'book',
  'build',
  'calendar_month',
  'chat',
  'code',
  'description',
  'extension',
  'favorite',
  'folder',
  'forum',
  'group',
  'help',
  'home',
  'info',
  'language',
  'link',
  'mail',
  'menu_book',
  'open_in_new',
  'payments',
  'person',
  'public',
  'rocket_launch',
  'school',
  'science',
  'sell',
  'settings',
  'shopping_cart',
  'star',
  'storefront',
  'support_agent',
  'terminal',
  'vpn_key',
  'work',
};

/// What tapping the product logo does (gh-2567 `brand.logoClick`):
/// `chat` (default — reveal/open the chat interface, today's behavior),
/// an external `url`, or nothing (`none`).
enum FaProductLogoClickKind { chat, url, none }

/// The parsed `brand.logoClick` profile value. [chat] is the stock default;
/// [url] carries the HTTPS target opened like the header links.
final class FaProductLogoClick {
  const FaProductLogoClick._(this.kind, this.url);

  static const chat = FaProductLogoClick._(FaProductLogoClickKind.chat, null);
  static const none = FaProductLogoClick._(FaProductLogoClickKind.none, null);

  final FaProductLogoClickKind kind;
  final Uri? url;

  bool get isChat => kind == FaProductLogoClickKind.chat;
}

/// One ordered entry of the product rail (gh-2567 `rail`). Unknown or
/// malformed entries are dropped with a build warning; the rest renders.
sealed class FaProductRailEntry {
  const FaProductRailEntry();
}

/// The product logo tile (moved out of the chat header); its tap honours
/// the profile's `brand.logoClick`.
final class FaProductRailBrand extends FaProductRailEntry {
  const FaProductRailBrand();
}

/// A custom icon+label entry opening an external HTTP(S) URL.
final class FaProductRailLink extends FaProductRailEntry {
  const FaProductRailLink({
    required this.label,
    required this.url,
    this.icon,
    this.labelI18n = const {},
  });

  final String label;
  final Uri url;

  /// Optional locale-to-label overrides; [label] remains the default.
  final Map<String, String> labelI18n;

  String labelFor(String? locale) =>
      resolveFaProductLabel(label, labelI18n, locale);

  /// One of [faProductRailIconNames]; null renders icon-less.
  final String? icon;
}

/// A live host-balance row: the shell reads `{hostConnection.baseUrl}/balance`
/// with the adopted host session (the JWT never leaves Dart) and shows the
/// amount in the wide rail and in the narrow More sheet. The tap opens
/// [topUpUrl] — the host's purchase page — in the external browser. Stock
/// profiles declare no such entry, render nothing and never fetch.
final class FaProductRailBalance extends FaProductRailEntry {
  const FaProductRailBalance({
    required this.topUpUrl,
    this.title,
    this.icon,
    this.appId,
  });

  /// Optional row label; the shell falls back to `Balance` when omitted.
  final String? title;

  /// One of [faProductRailIconNames]; null uses the payments glyph.
  final String? icon;

  /// Absolute http(s) purchase page opened by the top-up tap.
  final Uri topUpUrl;

  /// Optional bundled JSR app to open on the balance tap (the host's balance
  /// mini app: packages + top-up history). When null the tap opens
  /// [topUpUrl] externally instead.
  final String? appId;
}

/// The stock session-filter group (All/Unread/Local/Networks/Channels/
/// Activity/Apps semantics — whatever the shell offers today). Absent from
/// the profile's `rail` list only when the host wants a product-only rail.
final class FaProductRailSessionFilters extends FaProductRailEntry {
  const FaProductRailSessionFilters();
}

/// Which dock a rail `app` entry targets (gh-2620). `auto` lets the shell
/// pick (left on wide windows); `single` panel mode collapses both docks
/// into one (I2).
enum FaProductPanelDock { left, right, auto }

/// The product panel mode (gh-2620 `panels`): `auto` (default) keeps both
/// docks above the wide-layout threshold; `single` forces ONE dock (I2) —
/// a right-docked open replaces the left content, left wins visually.
enum FaProductPanelMode { auto, single }

/// A rail icon value (gh-2620): a Material name from
/// [faProductRailIconNames] or a build-validated SVG source (I4 — the
/// sanitized bytes are all that may ever reach the runtime).
sealed class FaProductRailIcon {
  const FaProductRailIcon();
}

/// `_parseRailIcon` result: the parsed icon (null = absent/invalid) and
/// whether the entry survives (`false` = declared but invalid — the
/// caller drops the whole entry).
typedef FaProductRailIconParse = ({FaProductRailIcon? icon, bool valid});

/// A Material icon name (gh-2567 rail contract, unchanged).
final class FaProductMaterialIcon extends FaProductRailIcon {
  const FaProductMaterialIcon(this.name);

  final String name;
}

/// A build-validated, sanitized SVG source ready for `flutter_svg`.
final class FaProductSvgIconRef extends FaProductRailIcon {
  const FaProductSvgIconRef(this.source);

  final String source;
}

/// One `{"type":"app", ...}` rail entry (gh-2620): tapping opens/toggles
/// the app (`id` — a JSR app id or a `flutterApps` id) in [dock].
final class FaProductRailApp extends FaProductRailEntry {
  const FaProductRailApp({
    required this.appId,
    this.title,
    this.titleI18n = const {},
    this.dock = FaProductPanelDock.auto,
    this.icon,
    this.present = false,
  });

  final String appId;

  /// Optional display label before the installed app's manifest is loaded.
  final String? title;

  /// Optional locale-to-title overrides; [title] remains the default.
  final Map<String, String> titleI18n;

  String? titleFor(String? locale) => title == null && titleI18n.isEmpty
      ? null
      : resolveFaProductLabel(title ?? '', titleI18n, locale);

  /// [FaProductPanelDock.auto] (the shell picks the dock on wide windows)
  /// is also the value for an omitted `dock` field.
  final FaProductPanelDock dock;

  /// Null renders icon-less (like rail links).
  final FaProductRailIcon? icon;

  /// Open the JSR app through the standard Apps presentation (icon, pin,
  /// fullscreen and app actions) instead of the dock-specific panel chrome.
  final bool present;
}

/// One declarative embedded Flutter module (gh-2620 `flutterApps`): the
/// contract ships in core; the module package is wired by the product
/// build (AIN drives the first consumers). `entry` names a build-registered
/// `WidgetBuilder` symbol the product build must provide — a
/// [FaProductFlutterApp] can never be installed at runtime (I3).
final class FaProductFlutterApp {
  const FaProductFlutterApp({
    required this.id,
    required this.entry,
    required this.title,
    this.icon,
    this.docks = const [FaProductPanelDock.left, FaProductPanelDock.right],
    this.permissions = const [],
    this.acceptsFrom = const [],
  });

  final String id;

  /// The build-registered `WidgetBuilder` symbol (validated as an
  /// identifier here; symbol existence is the product build's check).
  final String entry;

  final String title;

  /// Material name or sanitized SVG (same rules as rail icons).
  final FaProductRailIcon? icon;

  /// The docks the panel API may target; defaults to both. Enforced at
  /// the open seams (the rail entry, the `open_app` dock arg, and the
  /// app's own `jsr.fa.panels.open/dock` — a declared dock restriction
  /// is never bypassed by any of them).
  final List<FaProductPanelDock> docks;

  /// Declared bridge permission names (default denied, like every JSR
  /// manifest permission; the runtime maps known names to its gates).
  /// For an EMBEDDED module this declaration is itself the grant: the
  /// module is in-process product code (I3) that never rides the JS
  /// bridge, so there is no runtime prompt — the names gate which
  /// shell APIs the module may call (today: `panels` behind
  /// [PanelMessaging]).
  final List<String> permissions;

  /// The app ids whose panel messages this module accepts
  /// (gh-2620 I7): an undeclared sender is dropped with a host log,
  /// never delivered. Empty accepts NOTHING (deny-by-default, like
  /// every manifest gate).
  final List<String> acceptsFrom;
}

/// Immutable, host-supplied product identity for a branded Fa workspace.
///
/// The harness ships no product backends or credentials. [stock] is the only
/// configuration that preserves legacy browser storage keys and it can never
/// enable cloud synchronization. Any explicitly supplied profile is branded,
/// including one whose id happens to be `fa`.
final class FaProductConfig {
  const FaProductConfig({
    required this.productId,
    required this.displayName,
    this.agentName = 'Fa',
    this.webTools,
    this.customTools = const <CustomToolConfig>[],
    this.providerKeyAllowlist = const <String>{},
    this.providerKeyReadOnly = const <String>{},
    this.description = '',
    this.brandAssets = const {},
    this.themePackId,
    this.themePack,
    this.themeDirection,
    this.authEndpoint,
    this.apiEndpoint,
    this.driveEndpoint,
    this.sessionEndpoint,
    this.oauthCallback,
    this.defaultProviderKey,
    this.localeStorageKey,
    this.legalLinks = const {},
    this.headerLinks = const <FaProductHeaderLink>[],
    this.logoClick = FaProductLogoClick.chat,
    this.rail,
    this.flutterApps = const <FaProductFlutterApp>[],
    this.bundledApps = const <String>[],
    this.panelMode = FaProductPanelMode.auto,
    this.featureFlags = const {},
    this.driveAliases = const {},
    this.storageSchemaVersion = 1,
    this.hostConnection,
    this.providerCatalog,
    this.signInUrl,
    this.channels,
    this.themePicker,
    this.wallpaperEnabled = true,
    this.driveConfig,
    this.driveSyncConfig,
    this.driveAutoResolve = false,
  }) : _stock = false;

  const FaProductConfig._stock()
    : productId = 'fa',
      displayName = 'Fa',
      agentName = 'Fa',
      webTools = null,
      customTools = const <CustomToolConfig>[],
      providerKeyAllowlist = const <String>{},
      providerKeyReadOnly = const <String>{},
      description = 'Fa — Flutter Agent Harness: coding agent in your browser.',
      brandAssets = const {},
      themePackId = null,
      themePack = null,
      themeDirection = null,
      wallpaperEnabled = true,
      authEndpoint = null,
      apiEndpoint = null,
      driveEndpoint = null,
      sessionEndpoint = null,
      oauthCallback = null,
      defaultProviderKey = null,
      localeStorageKey = null,
      legalLinks = const {},
      headerLinks = const <FaProductHeaderLink>[],
      logoClick = FaProductLogoClick.chat,
      rail = null,
      flutterApps = const <FaProductFlutterApp>[],
      bundledApps = const <String>[],
      panelMode = FaProductPanelMode.auto,
      featureFlags = const {},
      driveAliases = const {},
      storageSchemaVersion = 1,
      hostConnection = null,
      providerCatalog = null,
      signInUrl = null,
      channels = null,
      themePicker = null,
      driveConfig = null,
      driveSyncConfig = null,
      driveAutoResolve = false,
      _stock = true;

  /// Default Fa identity. No profile file is required to retain this behavior.
  static const stock = FaProductConfig._stock();

  final String productId;
  final String displayName;

  /// The agent's display identity (gh-2391 addendum 9 item 1): the name the
  /// assistant calls itself in the system prompt, the typing indicator and
  /// the skills blurbs. Top-level `agentName` in the profile JSON; stock and
  /// profiles without the key keep "Fa".
  final String agentName;

  /// The host web-tools gateway endpoints (gh-2391 addendum 9 item 3):
  /// top-level `tools.webSearch.url` / `tools.webFetch.url`. Null = the
  /// stock DuckDuckGo/Brave/Tavily chain and client-side fetch.
  final FaHostWebTools? webTools;

  /// Product-owned JSR tools registered deferred through `others`. Only
  /// these compact declarations live in the product profile; implementation
  /// and endpoint knowledge stay in the bundled module.
  final List<CustomToolConfig> customTools;

  /// Settings Keys visibility: empty allowlist preserves the stock "show
  /// all" behavior. Names are lowercase for case-insensitive matching.
  final Set<String> providerKeyAllowlist;

  /// Visible provider keys whose values are host-managed: Settings renders
  /// their source/status without Set/Delete actions.
  final Set<String> providerKeyReadOnly;

  final String description;

  /// Logical asset slot (`icon192`, `icon512`, `favicon`, `splash`, …) to a
  /// normalized relative path inside the host's external asset directory.
  final Map<String, String> brandAssets;
  final String? themePackId;
  final Map<String, Object?>? themePack;

  /// Optional profile-owned visual direction (`glass`, `nebula`, `graphite`,
  /// `porcelain`). Applied at boot independently of the brightness choice.
  final String? themeDirection;
  final Uri? authEndpoint;
  final Uri? apiEndpoint;
  final Uri? driveEndpoint;
  final Uri? sessionEndpoint;
  final Uri? oauthCallback;

  /// Optional first-run provider preset selected by a branded product.
  final String? defaultProviderKey;

  /// Optional same-origin localStorage key carrying the host's RU/EN choice.
  final String? localeStorageKey;
  final Map<String, Uri> legalLinks;

  /// Static actions emitted by `product.json`, preserved in declaration order.
  ///
  /// Deprecated when [rail] is defined (gh-2567): the rail is the one source
  /// of truth for the WIDE-layout product navigation, so the wide header
  /// ignores these links and parsing emits a deprecation warning. The rail
  /// is a wide-only surface (ticket E3 — the narrow dock has no product
  /// slots), so NARROW form factors keep today's header contract and render
  /// these links.
  final List<FaProductHeaderLink> headerLinks;

  /// What tapping the product logo does; `chat` (the default) keeps
  /// today's reveal-active-chat behavior. Parsed from `brand.logoClick`.
  final FaProductLogoClick logoClick;

  /// The ordered product rail entries (gh-2567): `brand` tiles, custom
  /// `link` rows and the stock `sessionFilters` group. Null (absent) keeps
  /// stock behavior byte-identically — the rail renders only the stock
  /// filters and the header keeps its brand + links.
  final List<FaProductRailEntry>? rail;

  /// Whether the profile defines its own rail (the WIDE-layout header then
  /// drops the brand tile and the header links — the rail renders them;
  /// narrow form factors keep the header brand + headerLinks, ticket E3).
  bool get hasRail => rail != null;

  /// Whether the rail renders the product logo tile.
  bool get railHasBrand =>
      rail?.any((entry) => entry is FaProductRailBrand) ?? false;

  /// Whether the rail renders the stock session-filter group.
  bool get railHasSessionFilters =>
      rail?.any((entry) => entry is FaProductRailSessionFilters) ?? false;

  /// The declared host-balance row, if any (null on stock profiles — the
  /// shell then renders nothing and never fetches `/balance`).
  FaProductRailBalance? get railBalance {
    for (final entry in rail ?? const <FaProductRailEntry>[]) {
      if (entry is FaProductRailBalance) return entry;
    }
    return null;
  }

  /// The embedded Flutter modules (gh-2620 `flutterApps`): empty on stock
  /// and undeclared profiles — the block is build-time only (I3).
  final List<FaProductFlutterApp> flutterApps;

  /// JSR app ids bundled under `assets/apps/<id>` and seeded into the
  /// product's ordinary Apps directory. These remain real manifest/widget
  /// applications — never embedded Flutter modules or runtime downloads.
  final List<String> bundledApps;

  /// The panel mode (gh-2620 `panels`): stock and undeclared = [FaProductPanelMode.auto].
  final FaProductPanelMode panelMode;

  /// The rail's custom link entries in declaration order.
  List<FaProductRailLink> get railLinks => [
    for (final entry in rail ?? const <FaProductRailEntry>[])
      if (entry is FaProductRailLink) entry,
  ];

  final Set<String> featureFlags;
  final Set<String> driveAliases;
  final int storageSchemaVersion;

  /// The optional host-session bridge (issue #2391): WHERE the host page
  /// publishes a scoped, revocable API key for the signed-in user. Its
  /// presence switches the branded shell onto the host's own models. The
  /// section names a storage location, never a credential value — no
  /// credential can be expressed in a profile.
  final HostConnectionConfig? hostConnection;

  /// The provider-catalog surface policy (gh-2391 addendum 4): absent = the
  /// full stock catalog; `host-only` = a branded build with a bridge NEVER
  /// advertises third-party providers or launches Fa's own OAuth flows —
  /// the only sign-in path is the host's own (see [signInUrl]). Requires
  /// [hostConnection].
  final String? providerCatalog;

  /// True when the profile restricts the provider surface to the host
  /// connection only.
  bool get hostOnlyProviderCatalog => providerCatalog == 'host-only';

  /// The host cabinet's sign-in URL (HTTPS; the host page may encode its
  /// own return parameter). Requires [hostConnection] — the cabinet
  /// publishes the bridge key on sign-in.
  final Uri? signInUrl;

  /// The section-catalog policy (gh-2391 addendum 5): `"host-only"` hides
  /// the Networks surface in a branded build — the rail keeps Local, Apps
  /// (and Devices where an account exists), Settings. Requires
  /// [hostConnection]; absent (stock and every existing profile) all
  /// sections render byte-identically.
  final String? channels;

  /// Whether [channels] pins the host-only section set.
  bool get hostOnlyChannels => channels == 'host-only';

  /// The theme-picker policy (gh-2391 addendum 5): `"profile-locked"`
  /// locks the Theme page to the profile's pack — the stock pack list and
  /// the theme import entry are hidden. Requires [themePackId]; absent
  /// (stock) the picker renders byte-identically.
  final String? themePicker;

  /// Whether [themePicker] locks the Theme page to the profile pack.
  bool get themePickerLocked => themePicker == 'profile-locked';

  /// Keeps the profile pack but exposes System/Light/Dark brightness only.
  bool get themePickerBrightnessOnly => themePicker == 'profile-brightness';

  /// Whether the active or remembered theme-pack wallpaper may paint behind
  /// Apps and chat. Branded opaque products can disable it without changing
  /// stock Fa or wallpaper-capable packs.
  final bool wallpaperEnabled;

  /// Whether on-device (WebLLM / transformers.js) models surface in the
  /// product's model-selection UI (gh-2556): the provider pickers, the
  /// on-device provider rows and the downloaded-models quick start. Stock
  /// Fa keeps them (its long-standing behavior); a branded profile opts in
  /// with the `onDeviceModels` feature flag — absent, they stay hidden.
  bool get onDeviceModelsEnabled =>
      _stock || featureFlags.contains('onDeviceModels');

  /// Whether Settings hides tool rows whose capability is absent. This is an
  /// explicit product opt-in: stock Fa and profiles without the flag retain
  /// the explanatory unavailable rows, including their retry affordances.
  bool get settingsHideUnavailableTools =>
      featureFlags.contains('settingsHideUnavailableTools');

  /// The product default for trajectory capture. Stock Fa keeps its legacy
  /// ON behavior; branded profiles opt in with `trajectory`. A persisted
  /// user choice overrides this default in the app.
  bool get trajectoryEnabledByDefault =>
      _stock || featureFlags.contains('trajectory');

  /// The drive-provider reference (gh-2573 v4), parsed from the profile's
  /// `drive:` block: `{ provider: "jsr", extensionId, cacheBudgetBytes }` —
  /// the JSR extension owns every endpoint contract; the harness resolves
  /// [FaDriveConfig.extensionId] through the JSR drive bridge. Null when
  /// absent or dropped as malformed (parse warnings per the gh-2567
  /// conventions).
  final FaDriveConfig? driveConfig;

  /// The gh-2618 `driveSync:` block (Files = Drive lazy cross-device sync
  /// over the AIN platform routes). Null when absent or dropped as
  /// malformed (parse warnings per the gh-2567 conventions).
  final FaDriveSyncConfig? driveSyncConfig;

  /// Opt-in safe conflict handling for products whose Drive UX has no manual
  /// version picker. Stock Fa and profiles without this boolean keep the
  /// manual conflict API/UI. The engine still preserves both versions before
  /// selecting a deterministic winner.
  final bool driveAutoResolve;

  /// Files = Drive sync is active only when the profile BOTH declares a
  /// usable `driveSync:` block AND opts in with the `driveSync` feature
  /// flag. Stock Fa (no profile) never syncs and never makes a drive call.
  bool get driveSyncEnabled =>
      !_stock && driveSyncConfig != null && featureFlags.contains('driveSync');

  /// The drive UI slot is visible only when the profile BOTH declares a
  /// usable `drive:` block AND opts in with the `drive` feature flag — and
  /// NOT when driveSync owns the surface (gh-2618 invariant I7: products
  /// that enable driveSync MUST NOT render the legacy Drive rail section).
  /// Stock Fa (no profile) never renders it and never makes a drive call.
  bool get driveEnabled =>
      !_stock &&
      !driveSyncEnabled &&
      driveConfig != null &&
      featureFlags.contains('drive');

  final bool _stock;

  bool get isStock => _stock;

  /// Cloud work requires BOTH an explicit flag and a real endpoint. Merely
  /// parsing a product profile never registers a provider or starts sync.
  bool get cloudSyncEnabled =>
      !_stock &&
      featureFlags.contains('cloudSync') &&
      (driveEndpoint != null || sessionEndpoint != null);

  /// Product/schema storage namespace. `null` is the compatibility sentinel:
  /// browser stores keep their pre-product legacy keys for stock Fa.
  String? storageNamespace(int schema) {
    if (schema < 1) throw ArgumentError.value(schema, 'schema');
    return _stock ? null : 'fa-product:$productId:schema:$schema';
  }

  /// Account partition below [storageNamespace], keyed by the verified
  /// immutable tenant+subject. Device id and auth generation fence work but do
  /// not silently move an account's existing local cache on re-authentication.
  String accountNamespace(CloudIdentity identity, int schema) {
    identity.validate();
    final product = storageNamespace(schema);
    if (product == null) {
      throw StateError('stock Fa has no account cloud namespace');
    }
    return '$product:account:${identity.accountKey}';
  }

  /// Exact callback matching plus non-empty state validation. Host auth
  /// coordinators call this instead of growing product-specific forks.
  bool acceptsOAuthCallback(
    Uri callback, {
    required String expectedState,
    required String? receivedState,
  }) {
    final expected = oauthCallback;
    return expected != null &&
        callback == expected &&
        expectedState.isNotEmpty &&
        receivedState == expectedState;
  }

  /// Parses and validates an external JSON profile. Unknown fields are
  /// tolerated for forward compatibility, but credential-shaped fields are
  /// rejected recursively so secrets cannot hide in extension metadata.
  factory FaProductConfig.fromJson(
    Map<String, Object?> json, {
    void Function(String message)? onWarning,
  }) {
    void warn(String message) {
      if (onWarning != null) {
        onWarning(message);
      } else {
        developer.log(message, name: 'fa.product', level: 900);
      }
    }

    _rejectSecretFields(json);
    final rail = _parseRail(json['rail'], onWarning: onWarning);
    final flutterApps = _parseFlutterApps(
      json['flutterApps'],
      onWarning: onWarning,
    );
    final panelMode = _parsePanelMode(json['panels'], onWarning: onWarning);
    final headerLinks = _parseHeaderLinks(
      json['headerLinks'],
      onWarning: onWarning,
    );
    // gh-2567 AC6 (+ review fix): a profile defining its own rail owns the
    // WIDE-layout navigation — headerLinks are the deprecated second source
    // of truth there. The rail is a wide-only surface (the narrow dock has
    // no product slots, ticket E3), so narrow form factors keep today's
    // header contract: the header brand tile + these links.
    if (rail != null && headerLinks.isNotEmpty) {
      warn(
        'product headerLinks is deprecated when rail is defined; the rail '
        'owns the wide-layout navigation — move the links into rail link '
        'entries. headerLinks still render in the narrow-form-factor header '
        'until a narrow product surface ships',
      );
    }
    final logoClick = _parseBrand(json['brand'], onWarning: onWarning);
    final productId = _id(json['productId'], 'productId');
    final displayName = _text(json['displayName'], 'displayName');
    final description = json['description'] == null
        ? ''
        : _text(json['description'], 'description', allowEmpty: true);
    final themePackId = json['themePackId'] == null
        ? null
        : _id(json['themePackId'], 'themePackId');
    final assets = <String, String>{};
    final rawAssets = json['brandAssets'];
    if (rawAssets != null) {
      if (rawAssets is! Map) throw const FormatException('brandAssets map');
      for (final entry in rawAssets.entries) {
        final slot = _id(entry.key, 'brandAssets slot');
        assets[slot] = _assetPath(entry.value);
      }
    }
    Uri? endpoint(String name) {
      final value = json[name];
      if (value == null) return null;
      if (value is! String) throw FormatException('$name must be a URI');
      final uri = Uri.tryParse(value);
      if (uri == null || !_secureEndpoint(uri)) {
        throw FormatException('$name must be an HTTPS endpoint: $value');
      }
      return uri;
    }

    final legal = <String, Uri>{};
    final rawLegal = json['legalLinks'];
    if (rawLegal != null) {
      if (rawLegal is! Map) throw const FormatException('legalLinks map');
      for (final entry in rawLegal.entries) {
        final key = _id(entry.key, 'legalLinks key');
        final uri = Uri.tryParse(entry.value.toString());
        if (uri == null || !_secureEndpoint(uri)) {
          throw FormatException('legal link $key must use HTTPS');
        }
        legal[key] = uri;
      }
    }
    final flags = <String>{};
    final rawFlags = json['featureFlags'];
    if (rawFlags != null) {
      if (rawFlags is! List) throw const FormatException('featureFlags list');
      for (final flag in rawFlags) {
        flags.add(_featureFlag(flag));
      }
    }
    final aliases = <String>{};
    final rawAliases = json['driveAliases'];
    if (rawAliases != null) {
      if (rawAliases is! List) throw const FormatException('driveAliases list');
      for (final alias in rawAliases) {
        if (alias is! String ||
            !RegExp(r'^/[a-z][a-z0-9_-]{0,63}$').hasMatch(alias) ||
            const {
              '/drive',
              '/.dap',
              '/.env',
              '/logs',
              '/oauth',
            }.contains(alias)) {
          throw const FormatException('invalid drive alias');
        }
        aliases.add(alias);
      }
    }
    final schema = json['storageSchemaVersion'] ?? 1;
    if (schema is! int || schema < 1 || schema > 100) {
      throw const FormatException('storageSchemaVersion must be 1..100');
    }
    final apiEndpointUri = endpoint('apiEndpoint');
    final providerCatalogRaw = json['providerCatalog'];
    final signInUrlRaw = json['signInUrl'];
    if (providerCatalogRaw == null && signInUrlRaw != null) {
      // Reaching here means signInUrl parsed below would lack its
      // prerequisite — validated in full after hostConnection parses.
    }
    final hostConnection = json['hostConnection'] == null
        ? null
        : HostConnectionConfig.fromJson(
            json['hostConnection'],
            apiEndpoint: apiEndpointUri,
            displayName: () => _text(json['displayName'], 'displayName'),
          );
    if (hostConnection != null && flags.contains('cloudSync')) {
      throw const FormatException(
        'hostConnection cannot be combined with cloudSync — a bridge key '
        'grants model access, not a verified CloudIdentity',
      );
    }
    final providerCatalog = _providerCatalog(
      providerCatalogRaw,
      hasHostConnection: hostConnection != null,
    );
    final signInUrl = _signInUrl(
      signInUrlRaw,
      hasHostConnection: hostConnection != null,
    );
    final channels = _catalogPolicy(
      json['channels'],
      name: 'channels',
      allowed: const {'host-only'},
      requires: hostConnection != null,
      requirement: 'hostConnection',
    );
    final themePicker = _catalogPolicy(
      json['themePicker'],
      name: 'themePicker',
      allowed: const {'profile-locked', 'profile-brightness'},
      requires: themePackId != null,
      requirement: 'themePackId',
    );
    final rawWallpaperEnabled = json['wallpaperEnabled'];
    if (rawWallpaperEnabled != null && rawWallpaperEnabled is! bool) {
      throw const FormatException('wallpaperEnabled must be a boolean');
    }
    final rawDriveAutoResolve = json['driveAutoResolve'];
    if (rawDriveAutoResolve != null && rawDriveAutoResolve is! bool) {
      throw const FormatException('driveAutoResolve must be a boolean');
    }
    final rawThemePack = json['themePack'];
    Map<String, Object?>? themePack;
    if (rawThemePack != null) {
      if (rawThemePack is! Map ||
          rawThemePack['name'] is! String ||
          rawThemePack['version'] is! String ||
          rawThemePack['colors'] is! Map ||
          rawThemePack.containsKey('wallpaper') ||
          rawThemePack.keys.any(
            (key) =>
                const {'code', 'script', 'js', 'url', 'asset'}.contains(key),
          )) {
        throw const FormatException('invalid declarative host themePack');
      }
      _validateThemePackText(rawThemePack);
      themePack = rawThemePack.cast<String, Object?>();
    }
    if (themePack != null && themePackId == null) {
      throw const FormatException('themePack requires themePackId');
    }
    if (themePack != null) {
      final slug = (themePack['name']! as String)
          .trim()
          .toLowerCase()
          .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
          .replaceAll(RegExp(r'^-|-$'), '');
      if (slug != themePackId) {
        throw const FormatException(
          'themePackId must match the theme name slug',
        );
      }
    }
    final providerKeyPolicy = _parseProviderKeyPolicy(json['providerKeys']);
    final config = FaProductConfig(
      productId: productId,
      displayName: displayName,
      agentName: json['agentName'] == null
          ? 'Fa'
          : _text(json['agentName'], 'agentName'),
      webTools: _parseWebTools(json['tools']),
      customTools: _parseCustomTools(json['customTools']),
      providerKeyAllowlist: providerKeyPolicy.visible,
      providerKeyReadOnly: providerKeyPolicy.readOnly,
      description: description,
      brandAssets: Map.unmodifiable(assets),
      themePackId: themePackId,
      themePack: themePack,
      themeDirection: _parseThemeDirection(json['themeDirection']),
      authEndpoint: endpoint('authEndpoint'),
      apiEndpoint: apiEndpointUri,
      driveEndpoint: endpoint('driveEndpoint'),
      sessionEndpoint: endpoint('sessionEndpoint'),
      oauthCallback: endpoint('oauthCallback'),
      defaultProviderKey: json['defaultProviderKey'] == null
          ? null
          : _id(json['defaultProviderKey'], 'defaultProviderKey'),
      localeStorageKey: json['localeStorageKey'] == null
          ? null
          : _id(json['localeStorageKey'], 'localeStorageKey'),
      legalLinks: Map.unmodifiable(legal),
      headerLinks: headerLinks,
      logoClick: logoClick,
      rail: rail,
      flutterApps: flutterApps,
      bundledApps: _parseStringList(json['bundledApps']),
      panelMode: panelMode,
      featureFlags: Set.unmodifiable(flags),
      driveAliases: Set.unmodifiable(aliases),
      storageSchemaVersion: schema,
      hostConnection: hostConnection,
      providerCatalog: providerCatalog,
      channels: channels,
      themePicker: themePicker,
      wallpaperEnabled: rawWallpaperEnabled as bool? ?? true,
      driveConfig: FaDriveConfig.fromJson(json['drive'], onWarning: warn),
      driveSyncConfig: FaDriveSyncConfig.fromJson(
        json['driveSync'],
        onWarning: warn,
      ),
      driveAutoResolve: rawDriveAutoResolve as bool? ?? false,
      signInUrl: signInUrl,
    );
    if (config.oauthCallback != null && config.authEndpoint == null) {
      throw const FormatException('oauthCallback requires authEndpoint');
    }
    return config;
  }

  static Map<String, String> _localizedLabels(Object? raw) {
    if (raw is! Map) return const {};
    final labels = <String, String>{};
    for (final entry in raw.entries) {
      final locale = entry.key;
      final value = entry.value;
      if (locale is! String ||
          !RegExp(r'^[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*$').hasMatch(locale) ||
          value is! String ||
          value.trim().isEmpty) {
        continue;
      }
      labels[locale] = value.trim();
    }
    return Map.unmodifiable(labels);
  }

  static List<FaProductHeaderLink> _parseHeaderLinks(
    Object? raw, {
    void Function(String message)? onWarning,
  }) {
    void warn(String message) {
      if (onWarning != null) {
        onWarning(message);
      } else {
        developer.log(message, name: 'fa.product', level: 900);
      }
    }

    if (raw == null) return const <FaProductHeaderLink>[];
    if (raw is! List) {
      warn('product headerLinks must be a list; ignoring it');
      return const <FaProductHeaderLink>[];
    }
    final links = <FaProductHeaderLink>[];
    for (var index = 0; index < raw.length; index++) {
      final entry = raw[index];
      if (entry is! Map) {
        warn('product headerLinks[$index] dropped: expected an object');
        continue;
      }
      final link = _parseHeaderLink(entry, index: index, warn: warn);
      if (link != null) links.add(link);
    }
    return List<FaProductHeaderLink>.unmodifiable(links);
  }

  static FaProductHeaderLink? _parseHeaderLink(
    Map<dynamic, dynamic> entry, {
    required int index,
    required void Function(String message) warn,
  }) {
    final rawLabel = entry['label'];
    final rawUrl = entry['url'];
    final icon = entry['icon'];
    final label = rawLabel is String ? rawLabel.trim() : '';
    final uri = _headerLinkUri(rawUrl is String ? rawUrl.trim() : '');
    final validIcon = icon == null || icon == 'open_in_new';
    if (label.isEmpty || uri == null || !validIcon) {
      warn(
        'product headerLinks[$index] dropped: expected a non-empty label, '
        'an absolute http(s) URL, and optional open_in_new icon',
      );
      return null;
    }
    return FaProductHeaderLink(
      label: label,
      url: uri,
      icon: icon as String?,
      labelI18n: _localizedLabels(entry['labelI18n']),
    );
  }

  static Uri? _headerLinkUri(String text) {
    if (text.isEmpty) return null;
    final uri = Uri.tryParse(text);
    final scheme = uri?.scheme.toLowerCase();
    final valid =
        uri != null &&
        uri.isAbsolute &&
        uri.host.isNotEmpty &&
        !RegExp(r'\s').hasMatch(text) &&
        (scheme == 'http' || scheme == 'https');
    return valid ? uri : null;
  }

  /// The product rail (gh-2567): null = absent (stock behavior). A
  /// malformed container is ignored with a warning, never a rejection —
  /// the same philosophy as `headerLinks`.
  static List<FaProductRailEntry>? _parseRail(
    Object? raw, {
    void Function(String message)? onWarning,
  }) {
    void warn(String message) {
      if (onWarning != null) {
        onWarning(message);
      } else {
        developer.log(message, name: 'fa.product', level: 900);
      }
    }

    if (raw == null) return null;
    if (raw is! List) {
      warn('product rail must be a list; ignoring it');
      return null;
    }
    final entries = <FaProductRailEntry>[];
    final seenAppIds = <String>{};
    for (var index = 0; index < raw.length; index++) {
      final entry = raw[index];
      if (entry is! Map) {
        warn('product rail[$index] dropped: expected an object');
        continue;
      }
      final parsed = _parseRailEntry(
        entry,
        index: index,
        seenAppIds: seenAppIds,
        warn: warn,
      );
      if (parsed != null) entries.add(parsed);
    }
    return List<FaProductRailEntry>.unmodifiable(entries);
  }

  /// One rail entry by `type` (brand/sessionFilters/link/app); unknown
  /// types warn and drop. Split out of [_parseRail] for the CRAP ratchet.
  static FaProductRailEntry? _parseRailEntry(
    Map<dynamic, dynamic> entry, {
    required int index,
    required Set<String> seenAppIds,
    required void Function(String message) warn,
  }) {
    switch (entry['type']) {
      case 'brand':
        return const FaProductRailBrand();
      case 'sessionFilters':
        return const FaProductRailSessionFilters();
      case 'link':
        return _parseRailLink(entry, index: index, warn: warn);
      case 'balance':
        return _parseRailBalance(entry, index: index, warn: warn);
      case 'app':
        return _parseUniqueRailApp(
          entry,
          index: index,
          seenAppIds: seenAppIds,
          warn: warn,
        );
      default:
        warn(
          'product rail[$index] dropped: unknown type '
          '"${entry['type']}" (expected brand, app, link, or '
          'sessionFilters)',
        );
        return null;
    }
  }

  /// One `app` rail entry + the E4 single-instance rule: the FIRST rail
  /// entry for an id wins; later duplicates drop with a warning. Split
  /// out of [_parseRail] for the CRAP ratchet (CC ≤ 12).
  static FaProductRailApp? _parseUniqueRailApp(
    Map<dynamic, dynamic> entry, {
    required int index,
    required Set<String> seenAppIds,
    required void Function(String message) warn,
  }) {
    final app = _parseRailApp(entry, index: index, warn: warn);
    if (app == null) return null;
    if (!seenAppIds.add(app.appId)) {
      warn(
        'product rail[$index] app dropped: app id "${app.appId}" is '
        'already on the rail (first entry wins)',
      );
      return null;
    }
    return app;
  }

  static FaProductRailApp? _parseRailApp(
    Map<dynamic, dynamic> entry, {
    required int index,
    required void Function(String message) warn,
  }) {
    final rawId = entry['id'];
    final id = rawId is String ? rawId.trim() : '';
    if (id.isEmpty || RegExp(r'\s').hasMatch(id)) {
      warn(
        'product rail[$index] app dropped: expected a non-empty id '
        '(a JSR app id or a flutterApps id)',
      );
      return null;
    }
    final dock = _parseRailDock(entry['dock'], index: index, warn: warn);
    final (:icon, valid: iconOk) = _parseRailIcon(
      entry['icon'],
      warn: warn,
      where: 'rail[$index] app',
    );
    if (!iconOk) return null;
    final rawTitle = entry['title'];
    final title = rawTitle is String && rawTitle.trim().isNotEmpty
        ? rawTitle.trim()
        : null;
    return FaProductRailApp(
      appId: id,
      title: title,
      titleI18n: _localizedLabels(entry['titleI18n']),
      dock: dock,
      icon: icon,
      present: entry['present'] == true,
    );
  }

  /// The rail-app `dock` field: "left"/"right"/"auto" (default auto);
  /// anything else warns and falls back to auto.
  static FaProductPanelDock _parseRailDock(
    Object? raw, {
    required int index,
    required void Function(String message) warn,
  }) {
    final declaredDock = switch (raw) {
      null => FaProductPanelDock.auto,
      'left' => FaProductPanelDock.left,
      'right' => FaProductPanelDock.right,
      'auto' => FaProductPanelDock.auto,
      _ => null,
    };
    if (declaredDock != null) return declaredDock;
    warn(
      'product rail[$index] app dock must be "left", "right", or "auto" '
      '— falling back to auto',
    );
    return FaProductPanelDock.auto;
  }

  /// `_parseRailIcon` result — see [FaProductRailIconParse].
  static FaProductRailIconParse _parseRailIcon(
    Object? icon, {
    required void Function(String message) warn,
    required String where,
  }) {
    if (icon == null) return (icon: null, valid: true);
    if (icon is String) {
      if (!faProductRailIconNames.contains(icon)) {
        warn(
          'product $where icon dropped: "$icon" is not in '
          'faProductRailIconNames',
        );
        return (icon: null, valid: false);
      }
      return (icon: FaProductMaterialIcon(icon), valid: true);
    }
    if (icon is Map && icon['svg'] is String) {
      final source = (icon['svg'] as String).trim();
      try {
        // The runtime only ever sees build-staged sanitized sources (I4);
        // this re-validation is defense in depth at the 64 KiB budget.
        final sanitized = FaProductSvgIcon.sanitize(source, inline: false);
        return (icon: FaProductSvgIconRef(sanitized), valid: true);
      } on FaProductSvgIconException catch (error) {
        warn('product $where svg icon rejected: ${error.reason}');
        return (icon: null, valid: false);
      }
    }
    warn(
      'product $where icon must be a Material name from '
      'faProductRailIconNames or a {"svg": …} map',
    );
    return (icon: null, valid: false);
  }

  /// The embedded Flutter modules (gh-2620 `flutterApps`). Malformed
  /// entries drop with warnings; absent keeps stock (empty list, no
  /// warnings).
  static List<FaProductFlutterApp> _parseFlutterApps(
    Object? raw, {
    void Function(String message)? onWarning,
  }) {
    void warn(String message) {
      if (onWarning != null) {
        onWarning(message);
      } else {
        developer.log(message, name: 'fa.product', level: 900);
      }
    }

    if (raw == null) return const [];
    if (raw is! List) {
      warn('product flutterApps must be a list; ignoring it');
      return const [];
    }
    final apps = <FaProductFlutterApp>[];
    final seenIds = <String>{};
    for (var index = 0; index < raw.length; index++) {
      final entry = raw[index];
      if (entry is! Map) {
        warn('product flutterApps[$index] dropped: expected an object');
        continue;
      }
      final app = _parseFlutterAppEntry(
        entry,
        index: index,
        seenIds: seenIds,
        warn: warn,
      );
      if (app != null) apps.add(app);
    }
    return List<FaProductFlutterApp>.unmodifiable(apps);
  }

  /// One `flutterApps` entry. Malformed entries drop with a warning;
  /// duplicate ids drop (first declaration wins). Split out of
  /// [_parseFlutterApps] for the CRAP ratchet (CC ≤ 12).
  static FaProductFlutterApp? _parseFlutterAppEntry(
    Map<dynamic, dynamic> entry, {
    required int index,
    required Set<String> seenIds,
    required void Function(String message) warn,
  }) {
    final id = entry['id'] is String ? (entry['id'] as String).trim() : '';
    final entrySymbol = entry['entry'] is String
        ? (entry['entry'] as String).trim()
        : '';
    final title = entry['title'] is String
        ? (entry['title'] as String).trim()
        : '';
    final idOk = id.isNotEmpty && !RegExp(r'\s').hasMatch(id);
    final entryOk = RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*$').hasMatch(entrySymbol);
    final titleOk = title.isNotEmpty;
    if (!idOk || !entryOk || !titleOk) {
      warn(
        'product flutterApps[$index] dropped: expected a non-empty id, '
        'a build-registered WidgetBuilder symbol, and a non-empty title',
      );
      return null;
    }
    if (!seenIds.add(id)) {
      warn(
        'product flutterApps[$index] dropped: id "$id" is already '
        'declared (first declaration wins)',
      );
      return null;
    }
    final (:icon, valid: iconOk) = _parseRailIcon(
      entry['icon'],
      warn: warn,
      where: 'flutterApps[$index]',
    );
    if (!iconOk) return null;
    final docks = _parseFlutterDocks(entry['docks'], warn: warn, index: index);
    return FaProductFlutterApp(
      id: id,
      entry: entrySymbol,
      title: title,
      icon: icon,
      docks: docks,
      permissions: _parseStringList(entry['permissions']),
      acceptsFrom: _parseStringList(entry['acceptsFrom']),
    );
  }

  /// A manifest list of trimmed non-empty strings; non-string items and
  /// blanks drop silently (the field is an allowlist, a bad item never
  /// poisons the entry).
  static List<String> _parseStringList(Object? raw) => List.unmodifiable([
    for (final item in (raw as List?) ?? const <Object?>[])
      if (item is String && item.trim().isNotEmpty) item.trim(),
  ]);

  static List<FaProductPanelDock> _parseFlutterDocks(
    Object? raw, {
    required void Function(String message) warn,
    required int index,
  }) {
    const both = [FaProductPanelDock.left, FaProductPanelDock.right];
    final values = switch (raw) {
      null => const <Object?>[],
      String single => [single],
      List list => list,
      _ => null,
    };
    if (values == null) {
      warn(
        'product flutterApps[$index] docks must be a string or a list — '
        'keeping both docks',
      );
      return both;
    }
    final docks = <FaProductPanelDock>[];
    for (final value in values) {
      final dock = _parsePanelDockValue(value);
      if (dock == null) {
        warn(
          'product flutterApps[$index] docks must contain only "left" and '
          '"right" — keeping both docks',
        );
        return both;
      }
      if (!docks.contains(dock)) docks.add(dock);
    }
    if (docks.isEmpty) return both;
    return List.unmodifiable(docks);
  }

  /// One declared dock value: "left"/"right", anything else null.
  static FaProductPanelDock? _parsePanelDockValue(Object? value) =>
      switch (value) {
        'left' => FaProductPanelDock.left,
        'right' => FaProductPanelDock.right,
        _ => null,
      };

  /// The product panel mode (gh-2620 `panels`): `"single"` forces one
  /// dock (I2); anything else warns and stays auto.
  static FaProductPanelMode _parsePanelMode(
    Object? raw, {
    void Function(String message)? onWarning,
  }) {
    void warn(String message) {
      if (onWarning != null) {
        onWarning(message);
      } else {
        developer.log(message, name: 'fa.product', level: 900);
      }
    }

    if (raw == null) return FaProductPanelMode.auto;
    if (raw == 'single') return FaProductPanelMode.single;
    warn('product panels must be "single" or omitted — keeping auto mode');
    return FaProductPanelMode.auto;
  }

  static FaProductRailLink? _parseRailLink(
    Map<dynamic, dynamic> entry, {
    required int index,
    required void Function(String message) warn,
  }) {
    final rawLabel = entry['label'];
    final rawUrl = entry['url'];
    final icon = entry['icon'];
    final label = rawLabel is String ? rawLabel.trim() : '';
    final uri = _headerLinkUri(rawUrl is String ? rawUrl.trim() : '');
    final validIcon =
        icon == null ||
        (icon is String && faProductRailIconNames.contains(icon));
    if (label.isEmpty || uri == null || !validIcon) {
      warn(
        'product rail[$index] link dropped: expected a non-empty label, '
        'an absolute http(s) URL, and an icon from faProductRailIconNames',
      );
      return null;
    }
    return FaProductRailLink(
      label: label,
      url: uri,
      icon: icon as String?,
      labelI18n: _localizedLabels(entry['labelI18n']),
    );
  }

  /// One `balance` rail entry: only [FaProductRailBalance.topUpUrl] is
  /// mandatory — the amount itself is fetched at runtime, never declared in
  /// the profile. A malformed entry drops with a warning like a bad link.
  static FaProductRailBalance? _parseRailBalance(
    Map<dynamic, dynamic> entry, {
    required int index,
    required void Function(String message) warn,
  }) {
    final rawUrl = entry['topUpUrl'];
    final uri = _headerLinkUri(rawUrl is String ? rawUrl.trim() : '');
    final title = entry['title'];
    final icon = entry['icon'];
    final appId = entry['appId'];
    if (!_validRailBalance(uri, title, icon, appId)) {
      warn(
        'product rail[$index] balance dropped: expected an absolute http(s) '
        'topUpUrl, an optional non-empty title, and an icon from '
        'faProductRailIconNames',
      );
      return null;
    }
    return FaProductRailBalance(
      topUpUrl: uri!,
      title: title is String ? title.trim() : null,
      icon: icon as String?,
      appId: appId is String ? appId.trim() : null,
    );
  }

  /// The `brand` section (gh-2567): today only `logoClick`. Anything
  /// malformed warns and falls back to the stock `chat` behavior.
  static FaProductLogoClick _parseBrand(
    Object? raw, {
    void Function(String message)? onWarning,
  }) {
    void warn(String message) {
      if (onWarning != null) {
        onWarning(message);
      } else {
        developer.log(message, name: 'fa.product', level: 900);
      }
    }

    if (raw == null) return FaProductLogoClick.chat;
    if (raw is! Map) {
      warn('product brand must be a map; ignoring it');
      return FaProductLogoClick.chat;
    }
    final value = raw['logoClick'];
    if (value == null) return FaProductLogoClick.chat;
    if (value == 'chat') return FaProductLogoClick.chat;
    if (value == 'none') return FaProductLogoClick.none;
    if (value is Map) {
      final urlText = value['url'];
      final uri = _headerLinkUri(urlText is String ? urlText.trim() : '');
      if (uri != null) {
        return FaProductLogoClick._(FaProductLogoClickKind.url, uri);
      }
    }
    warn(
      'product brand.logoClick must be "chat", "none", or '
      '{"url": "https://..."}; using "chat"',
    );
    return FaProductLogoClick.chat;
  }

  /// Shared single-value catalog-policy validator (gh-2391 addendum 5):
  /// `channels` / `themePicker` — an optional string from a fixed value
  /// set with a structural prerequisite.
  static String? _catalogPolicy(
    Object? value, {
    required String name,
    required Set<String> allowed,
    required bool requires,
    required String requirement,
  }) {
    if (value == null) return null;
    if (value is! String || !allowed.contains(value)) {
      throw FormatException(
        '$name must be one of ${allowed.map((e) => '"$e"').join(', ')}',
      );
    }
    if (!requires) {
      throw FormatException('$name "$value" requires $requirement');
    }
    return value;
  }

  /// The `providerCatalog` profile field (gh-2391 addendum 4): absent =
  /// the full stock catalog; the only supported value in this card is
  /// `host-only`, and it requires the bridge section.
  static String? _providerCatalog(
    Object? value, {
    required bool hasHostConnection,
  }) {
    if (value == null) return null;
    if (value != 'host-only') {
      throw const FormatException(
        'providerCatalog must be "host-only" (the only catalog policy in '
        'this card)',
      );
    }
    if (!hasHostConnection) {
      throw const FormatException(
        'providerCatalog "host-only" requires hostConnection',
      );
    }
    return value as String;
  }

  /// The `signInUrl` profile field (gh-2391 addendum 4): the host
  /// cabinet's sign-in page (HTTPS; the host encodes its own return
  /// parameter — Fa opens the URL verbatim). Requires the bridge section.
  static Uri? _signInUrl(Object? value, {required bool hasHostConnection}) {
    if (value == null) return null;
    if (!hasHostConnection) {
      throw const FormatException('signInUrl requires hostConnection');
    }
    if (value is! String) {
      throw const FormatException('signInUrl must be a URI');
    }
    final uri = Uri.tryParse(value);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
      throw FormatException('signInUrl must be an HTTPS endpoint: $value');
    }
    return uri;
  }

  static bool _secureEndpoint(Uri uri) {
    if (!uri.hasScheme ||
        uri.host.isEmpty ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty) {
      return false;
    }
    if (uri.scheme == 'https') return true;
    return uri.scheme == 'http' &&
        (uri.host == 'localhost' ||
            uri.host == '127.0.0.1' ||
            uri.host == '[::1]' ||
            uri.host == '::1');
  }

  static String _id(Object? value, String name) {
    if (value is! String ||
        !RegExp(r'^[a-z][a-z0-9._-]{0,63}$').hasMatch(value)) {
      throw FormatException('$name must be a lowercase stable id');
    }
    return value;
  }

  static void _validateThemePackText(Object? value) {
    if (value is String) {
      _text(value, 'themePack');
      return;
    }
    if (value is Map) {
      for (final entry in value.entries) {
        _validateThemePackText(entry.key);
        _validateThemePackText(entry.value);
      }
      return;
    }
    if (value is Iterable) {
      for (final item in value) {
        _validateThemePackText(item);
      }
    }
  }

  static String _featureFlag(Object? value) {
    if (value is! String ||
        !RegExp(r'^[A-Za-z][A-Za-z0-9._-]{0,63}$').hasMatch(value)) {
      throw const FormatException('feature flag must be a stable id');
    }
    return value;
  }

  static String _text(Object? value, String name, {bool allowEmpty = false}) {
    if (value is! String ||
        (!allowEmpty && value.trim().isEmpty) ||
        value.contains(RegExp(r'[<>\x00-\x1f\x7f]'))) {
      throw FormatException('$name contains unsafe text');
    }
    return value;
  }

  static String _assetPath(Object? value) {
    if (value is! String || value.isEmpty) {
      throw const FormatException('asset path must be a string');
    }
    if (value.startsWith('/') ||
        value.contains('\\') ||
        value.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
      throw const FormatException('asset path must be relative POSIX');
    }
    final parts = value.split('/');
    if (parts.any((part) => part.isEmpty || part == '.' || part == '..')) {
      throw FormatException('invalid asset path: $value');
    }
    return parts.join('/');
  }

  /// Parses top-level `tools.webSearch.url` / `tools.webFetch.url` into
  /// [FaHostWebTools]; absent/empty section = null (stock behavior). The
  /// recursive secret rejection has already run by this point — `url` is
  /// endpoint metadata, never a credential.
  static FaHostWebTools? _parseWebTools(Object? node) {
    if (node == null) return null;
    if (node is! Map) throw const FormatException('tools map');
    Uri? endpoint(String section) {
      final child = node[section];
      if (child == null) return null;
      if (child is! Map) throw FormatException('tools.$section map');
      final value = child['url'];
      if (value == null) return null;
      if (value is! String) {
        throw FormatException('tools.$section.url must be a URI');
      }
      final uri = Uri.tryParse(value);
      if (uri == null || !_secureEndpoint(uri)) {
        throw FormatException(
          'tools.$section.url must be an HTTPS endpoint: $value',
        );
      }
      return uri;
    }

    final search = endpoint('webSearch');
    final fetch = endpoint('webFetch');
    if (search == null && fetch == null) return null;
    return FaHostWebTools(webSearchUrl: search, webFetchUrl: fetch);
  }

  static void _rejectSecretFields(Object? value) {
    if (value is Map) {
      for (final entry in value.entries) {
        final key = entry.key.toString().toLowerCase().replaceAll(
          RegExp('[^a-z]'),
          '',
        );
        if (key.contains('apikey') ||
            key.contains('token') ||
            key.contains('password') ||
            key.contains('secret') ||
            key == 'credential' ||
            key == 'credentials') {
          throw FormatException('credential field forbidden: ${entry.key}');
        }
        _rejectSecretFields(entry.value);
      }
    } else if (value is List) {
      for (final item in value) {
        _rejectSecretFields(item);
      }
    }
  }
}

/// The host web-tools endpoints (gh-2391 addendum 9 item 3), parsed from
/// top-level `tools.webSearch.url` / `tools.webFetch.url`. HTTPS-only
/// (loopback http allowed for development), no credentials — the session
/// key rides the live bridge at call time.
final class FaHostWebTools {
  const FaHostWebTools({this.webSearchUrl, this.webFetchUrl});

  /// `POST {query, max_results}` → Perplexity-shaped results JSON.
  final Uri? webSearchUrl;

  /// `POST {url}` → `{url, content_type, title?, truncated, body}`.
  final Uri? webFetchUrl;
}

/// Verified account/device identity supplied by the host auth layer.
final class CloudIdentity {
  const CloudIdentity({
    required this.tenantId,
    required this.subject,
    required this.deviceId,
    required this.authGeneration,
  });

  final String tenantId;

  /// Opaque issuer subject (gh-2657 R1: any non-empty string without
  /// control characters — Auth0/Firebase/AIN-style issuers sign
  /// `sub = <email>`, and the platform drive API keys tenancy on that raw
  /// subject), never a display name.
  final String subject;
  final String deviceId;
  final int authGeneration;

  void validate() {
    for (final (name, value) in [
      ('tenantId', tenantId),
      ('subject', subject),
      ('deviceId', deviceId),
    ]) {
      if (value.isEmpty || value.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
        throw FormatException('$name is invalid');
      }
    }
    if (authGeneration < 1) {
      throw ArgumentError.value(authGeneration, 'authGeneration');
    }
  }

  /// Stable local account key. Raw tenant/subject values are not exposed as
  /// IndexedDB, service-worker, or cache names.
  String get accountKey {
    validate();
    return sha256
        .convert(utf8.encode('tenant\u0000$tenantId\nsubject\u0000$subject'))
        .toString();
  }

  /// True only for the same live writer fence. Sign-out/account switch must
  /// advance [authGeneration], making every older in-flight operation stale.
  bool canWriteFor(CloudIdentity active) {
    validate();
    active.validate();
    return tenantId == active.tenantId &&
        subject == active.subject &&
        deviceId == active.deviceId &&
        authGeneration == active.authGeneration;
  }

  CloudIdentity nextGeneration() => CloudIdentity(
    tenantId: tenantId,
    subject: subject,
    deviceId: deviceId,
    authGeneration: authGeneration + 1,
  );
}

/// One media slot of a [HostConnectionConfig]: the opaque model id the
/// product's API serves for that modality on the bridged connection.
final class HostMediaSlotConfig {
  const HostMediaSlotConfig._({
    required this.model,
    this.voice,
    this.wire = TranscriptionWire.whisperMultipart,
  });

  /// Opaque model id (the same rule as [HostConnectionConfig.defaultModel]).
  final String model;

  /// Default TTS voice (`mediaSlots.audioTts.voice`). Omitted for every other
  /// media modality and when the model's own default should be used.
  final String? voice;

  /// Transcription transport. Omitted for every other media modality and
  /// for the legacy multipart default.
  final TranscriptionWire wire;
}

/// The quota terminal-notice configuration of a [HostConnectionConfig]: the
/// response shape (status + error code) the host uses to say "this user is
/// out of allowance". The optional [url] is the ONLY link Fa ever shows for
/// it — never a URL read out of a response body.
final class HostQuotaConfig {
  const HostQuotaConfig._({
    required this.status,
    required this.errorCode,
    this.url,
  });

  /// HTTP status the host answers with (400..599).
  final int status;

  /// The `error` code in the response body (1..64 chars).
  final String errorCode;

  /// Optional HTTPS link surfaced with the notice (host profile only).
  final Uri? url;
}

String? _parseThemeDirection(Object? raw) {
  if (raw == null) return null;
  if (raw is! String ||
      !const {'glass', 'nebula', 'graphite', 'porcelain'}.contains(raw)) {
    throw const FormatException(
      'themeDirection must be glass, nebula, graphite or porcelain',
    );
  }
  return raw;
}

typedef _ProviderKeyPolicy = ({Set<String> visible, Set<String> readOnly});

_ProviderKeyPolicy _parseProviderKeyPolicy(Object? raw) {
  if (raw == null) {
    return (visible: const <String>{}, readOnly: const <String>{});
  }
  if (raw is! Map) throw const FormatException('providerKeys map');
  Set<String> names(Object? value, String field) {
    if (value == null) return const <String>{};
    if (value is! List || value.length > 32) {
      throw FormatException('providerKeys.$field must be a list of at most 32');
    }
    final result = <String>{};
    for (final item in value) {
      if (item is! String ||
          !RegExp(r'^[A-Za-z0-9._-]{1,64}$').hasMatch(item)) {
        throw FormatException('providerKeys.$field has an invalid name');
      }
      result.add(item.toLowerCase());
    }
    return Set.unmodifiable(result);
  }

  final visible = names(raw['visible'], 'visible');
  final readOnly = names(raw['readOnly'], 'readOnly');
  if (visible.isNotEmpty && !visible.containsAll(readOnly)) {
    throw const FormatException(
      'providerKeys.readOnly must be a subset of visible',
    );
  }
  return (visible: visible, readOnly: readOnly);
}

/// One product-owned JSR tool. The initial provider schema contains only
/// its deferred name; [parameters] and the full description are mounted by
/// `others` on demand. [module] is a bundled asset, never a remote URL.
final class CustomToolConfig {
  const CustomToolConfig._({
    required this.name,
    required this.description,
    required this.module,
    required this.parameters,
    required this.discoveryHint,
    required this.approvalTier,
  });

  final String name;
  final String description;
  final String module;
  final Map<String, Object?> parameters;
  final String? discoveryHint;

  /// `read`, `write`, or `exec`; unknown custom tools default to `exec`.
  final String approvalTier;
}

List<CustomToolConfig> _parseCustomTools(Object? raw) {
  if (raw == null) return const <CustomToolConfig>[];
  if (raw is! List || raw.length > 16) {
    throw const FormatException('customTools must be a list of at most 16');
  }
  final seen = <String>{};
  final result = <CustomToolConfig>[];
  for (final item in raw) {
    if (item is! Map) throw const FormatException('customTools entry map');
    final name = _customToolName(item, seen);
    final description = _customToolDescription(item);
    final module = _customToolModule(item);
    final schema = _customToolParameters(item);
    final hint = _customToolHint(item);
    final tier = _customToolTier(item);
    result.add(
      CustomToolConfig._(
        name: name,
        description: description,
        module: module,
        parameters: Map.unmodifiable(schema),
        discoveryHint: hint,
        approvalTier: tier,
      ),
    );
  }
  return List.unmodifiable(result);
}

String _customToolName(Map<Object?, Object?> item, Set<String> seen) {
  final name = item['name'];
  if (name is! String ||
      !RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(name) ||
      !seen.add(name)) {
    throw const FormatException(
      'customTools.name must be unique lower snake case (1..64)',
    );
  }
  return name;
}

String _customToolDescription(Map<Object?, Object?> item) {
  final description = item['description'];
  if (description is! String ||
      description.trim().isEmpty ||
      description.length > 2000) {
    throw const FormatException(
      'customTools.description must be 1..2000 chars',
    );
  }
  return description.trim();
}

String _customToolModule(Map<Object?, Object?> item) {
  final module = item['module'];
  if (module is! String ||
      !module.startsWith('assets/') ||
      module.contains('..') ||
      module.contains('\\') ||
      !module.endsWith('.js')) {
    throw const FormatException(
      'customTools.module must be a bundled assets/*.js path',
    );
  }
  return module;
}

Map<String, Object?> _customToolParameters(Map<Object?, Object?> item) {
  final parameters = item['parameters'];
  if (parameters is! Map || parameters['type'] != 'object') {
    throw const FormatException(
      'customTools.parameters must be an object JSON schema',
    );
  }
  final schema = parameters.cast<String, Object?>();
  try {
    jsonEncode(schema);
  } on Object {
    throw const FormatException('customTools parameters must be JSON');
  }
  return schema;
}

String? _customToolHint(Map<Object?, Object?> item) {
  final hint = item['discoveryHint'];
  if (hint != null &&
      (hint is! String || hint.trim().isEmpty || hint.length > 500)) {
    throw const FormatException(
      'customTools.discoveryHint must be 1..500 chars',
    );
  }
  return hint is String ? hint.trim() : null;
}

String _customToolTier(Map<Object?, Object?> item) {
  final tier = item['approvalTier'] ?? 'exec';
  if (tier is! String || !const {'read', 'write', 'exec'}.contains(tier)) {
    throw const FormatException(
      'customTools.approvalTier must be read, write or exec',
    );
  }
  return tier;
}

/// The host-session bridge section of a product profile (issue #2391):
/// WHERE the signed-in host page publishes a scoped, revocable API key of
/// the product's own API, plus the product's model defaults. Names a
/// storage location — never a credential value; the recursive secret
/// rejection keeps it that way.
final class HostConnectionConfig {
  const HostConnectionConfig._({
    required this.name,
    required this.baseUrl,
    required this.sessionBridge,
    this.sessionAdopt,
    required this.defaultModel,
    required this.modelRoles,
    required this.mediaSlots,
    this.quota,
  });

  /// Parses and validates the `hostConnection` profile section. [apiEndpoint]
  /// is the already-parsed profile endpoint: its presence becomes required
  /// and its origin pins [baseUrl]'s origin. [displayName] is evaluated
  /// lazily — only when `name` is absent.
  factory HostConnectionConfig.fromJson(
    Object? json, {
    required Uri? apiEndpoint,
    required String Function() displayName,
  }) {
    if (json is! Map) throw const FormatException('hostConnection map');
    if (apiEndpoint == null) {
      throw const FormatException(
        'hostConnection requires apiEndpoint — the bridge rides the '
        "product's own API origin",
      );
    }
    final name = json['name'] == null
        ? displayName()
        : _safeText(json['name'], 'hostConnection name');
    final baseUrl = _baseUrl(json['baseUrl'], apiEndpoint);
    final bridge = json['sessionBridge'];
    if (bridge is! Map) {
      throw const FormatException('hostConnection sessionBridge map');
    }
    final storage = bridge['storage'];
    if (storage != 'localStorage') {
      throw const FormatException(
        'sessionBridge.storage must be "localStorage"',
      );
    }
    final key = bridge['key'];
    if (key is! String || !RegExp(r'^[A-Za-z0-9._-]{1,64}$').hasMatch(key)) {
      throw const FormatException(
        'sessionBridge.key must be 1..64 chars of [A-Za-z0-9._-]',
      );
    }
    final sessionAdopt = _sessionAdopt(json['sessionAdopt']);
    final defaultModel = _modelId(json['defaultModel'], 'defaultModel');
    final rawRoles = json['modelRoles'];
    final roles = <String, String>{};
    if (rawRoles != null) {
      if (rawRoles is! Map) {
        throw const FormatException('modelRoles map');
      }
      for (final entry in rawRoles.entries) {
        if (!modelRoleIds.contains(entry.key)) {
          throw FormatException(
            'unknown modelRoles key: ${entry.key} (expected one of '
            '$modelRoleIds)',
          );
        }
        roles[entry.key as String] = _modelId(
          entry.value,
          'modelRoles.${entry.key}',
        );
      }
    }
    final rawSlots = json['mediaSlots'];
    final slots = <String, HostMediaSlotConfig>{};
    if (rawSlots != null) {
      if (rawSlots is! Map) {
        throw const FormatException('mediaSlots map');
      }
      for (final entry in rawSlots.entries) {
        if (!mediaModelSlotIds.contains(entry.key)) {
          throw FormatException(
            'unknown mediaSlots key: ${entry.key} (expected one of '
            '$mediaModelSlotIds)',
          );
        }
        final value = entry.value;
        if (value is! Map || !value.containsKey('model')) {
          throw FormatException(
            'mediaSlots.${entry.key} must contain { "model": <id> }',
          );
        }
        final rawWire = value['wire'];
        final rawVoice = value['voice'];
        final allowedKeys = <String>{
          'model',
          if (entry.key == 'transcription') 'wire',
          if (entry.key == 'audioTts') 'voice',
        };
        final voiceValid =
            !value.containsKey('voice') ||
            (rawVoice is String && rawVoice.trim().isNotEmpty);
        if (value.keys.any((key) => !allowedKeys.contains(key)) ||
            !voiceValid ||
            (value.containsKey('wire') &&
                (rawWire is! String ||
                    !transcriptionWireNames.contains(rawWire)))) {
          throw FormatException(
            'mediaSlots.${entry.key} supports only model'
            '${entry.key == 'transcription' ? ' and wire (${transcriptionWireNames.join(' / ')})' : ''}'
            '${entry.key == 'audioTts' ? ' and voice' : ''}',
          );
        }
        slots[entry.key as String] = HostMediaSlotConfig._(
          model: _modelId(value['model'], 'mediaSlots.${entry.key}.model'),
          voice: rawVoice is String ? rawVoice.trim() : null,
          wire: transcriptionWireFromName(rawWire),
        );
      }
    }
    final rawQuota = json['quota'];
    HostQuotaConfig? quota;
    if (rawQuota != null) {
      if (rawQuota is! Map) throw const FormatException('quota map');
      final status = rawQuota['status'];
      if (status is! int || status < 400 || status > 599) {
        throw const FormatException('quota.status must be 400..599');
      }
      final errorCode = rawQuota['errorCode'];
      if (errorCode is! String ||
          errorCode.trim().isEmpty ||
          errorCode.length > 64 ||
          errorCode.contains(RegExp(r'[<>\x00-\x1f\x7f]'))) {
        throw const FormatException('quota.errorCode must be 1..64 safe chars');
      }
      final urlText = rawQuota['url'];
      Uri? url;
      if (urlText != null) {
        final parsed = Uri.tryParse(urlText.toString());
        if (parsed == null || parsed.scheme != 'https' || parsed.host.isEmpty) {
          throw const FormatException('quota.url must be an HTTPS link');
        }
        url = parsed;
      }
      quota = HostQuotaConfig._(status: status, errorCode: errorCode, url: url);
    }
    return HostConnectionConfig._(
      name: name,
      baseUrl: baseUrl,
      sessionBridge: HostSessionBridgeConfig._(
        storage: storage as String,
        key: key,
      ),
      sessionAdopt: sessionAdopt,
      defaultModel: defaultModel,
      modelRoles: Map.unmodifiable(roles),
      mediaSlots: Map.unmodifiable(slots),
      quota: quota,
    );
  }

  /// Parses the optional `sessionAdopt` section (gh-2657). Validation
  /// mirrors `sessionBridge`: the storage kind is `localStorage` only and
  /// the key names are strict — they name a location, never a credential.
  static HostSessionAdoptConfig? _sessionAdopt(Object? value) {
    if (value == null) return null;
    if (value is! Map) {
      throw const FormatException('sessionAdopt map');
    }
    final storage = value['storage'];
    if (storage != 'localStorage') {
      throw const FormatException(
        'sessionAdopt.storage must be "localStorage"',
      );
    }
    final accessKey = value['accessKey'];
    final refreshKey = value['refreshKey'];
    const keyPattern = r'^[A-Za-z0-9._-]{1,64}$';
    if (accessKey is! String ||
        !RegExp(keyPattern).hasMatch(accessKey) ||
        refreshKey is! String ||
        !RegExp(keyPattern).hasMatch(refreshKey)) {
      throw const FormatException(
        'sessionAdopt accessKey/refreshKey must be 1..64 chars of '
        '[A-Za-z0-9._-]',
      );
    }
    return HostSessionAdoptConfig._(
      storage: storage as String,
      accessKey: accessKey,
      refreshKey: refreshKey,
    );
  }

  /// Display name (defaults to the profile's displayName).
  final String name;

  /// OpenAI-compatible base URL of the product's API — same origin as the
  /// profile's apiEndpoint, HTTPS (loopback http for development), no
  /// query, fragment or userinfo.
  final Uri baseUrl;

  /// Where the host page publishes the scoped key (issue #2391).
  final HostSessionBridgeConfig sessionBridge;

  /// The host-session adoption contract (gh-2657): when declared, a
  /// host-only product boots by adopting the host app's own persisted
  /// session (the two same-origin storage keys) as the network account.
  /// Null (every existing profile) = stock sign-in behavior, untouched.
  final HostSessionAdoptConfig? sessionAdopt;

  /// The product's default model for new sessions.
  final String defaultModel;

  /// Per-role model defaults; keys are the harness role ids.
  final Map<String, String> modelRoles;

  /// Declared media-slot models; keys are the media slot ids. Undeclared
  /// slots stay unconfigured — nothing is inherited implicitly.
  final Map<String, HostMediaSlotConfig> mediaSlots;

  /// The terminal quota-notice shape, when declared.
  final HostQuotaConfig? quota;

  static Uri _baseUrl(Object? value, Uri apiEndpoint) {
    if (value is! String) {
      throw const FormatException('hostConnection.baseUrl must be a URI');
    }
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !_secureEndpoint(uri) ||
        uri.hasQuery ||
        uri.fragment.isNotEmpty) {
      throw FormatException(
        'hostConnection.baseUrl must be a secure endpoint without query or '
        'fragment: $value',
      );
    }
    final sameOrigin =
        uri.scheme == apiEndpoint.scheme &&
        uri.host == apiEndpoint.host &&
        _effectivePort(uri) == _effectivePort(apiEndpoint);
    if (!sameOrigin) {
      throw FormatException(
        'hostConnection.baseUrl must be same-origin with apiEndpoint '
        '(${apiEndpoint.origin}): $value',
      );
    }
    return uri;
  }

  /// Port with the scheme default applied (pure-dart Uri has no
  /// effectivePort; the http package's extension is not available here).
  static int _effectivePort(Uri uri) {
    if (uri.port != 0) return uri.port;
    return uri.scheme == 'https' ? 443 : 80;
  }

  /// The shared endpoint rule, re-exposed for this section's parse.
  static bool _secureEndpoint(Uri uri) {
    if (!uri.hasScheme ||
        uri.host.isEmpty ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty) {
      return false;
    }
    if (uri.scheme == 'https') return true;
    return uri.scheme == 'http' &&
        (uri.host == 'localhost' ||
            uri.host == '127.0.0.1' ||
            uri.host == '[::1]' ||
            uri.host == '::1');
  }

  static String _safeText(Object? value, String name) {
    if (value is! String ||
        value.trim().isEmpty ||
        value.contains(RegExp(r'[<>\x00-\x1f\x7f]'))) {
      throw FormatException('$name contains unsafe text');
    }
    return value;
  }

  static String _modelId(Object? value, String name) {
    final text = _safeText(value, name);
    if (text.length > 200) {
      throw FormatException('$name must be at most 200 chars');
    }
    return text;
  }
}

/// The same-origin browser storage the host page writes the scoped key to
/// (issue #2391). Only `localStorage` exists in this card.
final class HostSessionBridgeConfig {
  const HostSessionBridgeConfig._({required this.storage, required this.key});

  /// The storage kind: `localStorage` only in this card.
  final String storage;

  /// The same-origin storage key name the host page writes.
  final String key;
}

/// The `hostConnection.sessionAdopt` section (gh-2657): names the
/// same-origin storage keys where the host app persists its OWN session
/// (the AIN Flutter client's shared_preferences pair). Names only — the
/// recursive secret rejection keeps credential values out of the profile.
final class HostSessionAdoptConfig {
  const HostSessionAdoptConfig._({
    required this.storage,
    required this.accessKey,
    required this.refreshKey,
  });

  /// The storage kind: `localStorage` only in this card.
  final String storage;

  /// The host app's persisted access-token key.
  final String accessKey;

  /// The host app's persisted refresh-token key.
  final String refreshKey;
}

bool _validRailBalance(Uri? uri, Object? title, Object? icon, Object? appId) {
  final validTitle =
      title == null || (title is String && title.trim().isNotEmpty);
  final validIcon =
      icon == null || (icon is String && faProductRailIconNames.contains(icon));
  final validAppId =
      appId == null || (appId is String && appId.trim().isNotEmpty);
  return uri != null && validTitle && validIcon && validAppId;
}
