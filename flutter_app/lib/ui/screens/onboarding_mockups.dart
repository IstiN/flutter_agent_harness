import 'package:flutter/material.dart';

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/ui/widgets/fa_mark.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa_ui/fa_ui.dart' as faui;

import 'onboarding_screen.dart';

// Mockup widgets for the onboarding pages (chat bubbles, the Focus Timer
// card, app tiles, the My Apps widgets) — split out to keep
// onboarding_screen.dart under the repo's 2800-line file limit.

/// The lavender user chat bubble from the reference.
class UserBubble extends StatelessWidget {
  const UserBubble({super.key, required this.wide});
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Align(
      alignment: Alignment.centerRight,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 300),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
              decoration: BoxDecoration(
                // Theme-following surface, not the hardcoded lavender:
                // with the ink token the label reads white-on-white in
                // dark mode (gh-2131 dark-theme pass).
                color: onbCard(context),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    l10n.onboardingMockupFocusRequest,
                    style: TextStyle(
                      fontSize: 13,
                      color: onbInk(context),
                      height: 1.35,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        wide
                            ? l10n.onboardingMockupJustNow
                            : l10n.onboardingMockupTimeMorning,
                        style: TextStyle(
                          fontSize: 10,
                          color: onbGrayLight(context),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        Icons.done_all,
                        size: 12,
                        color: onbPrimary(context),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Fa "typing" response: brand avatar + title + typing dots in a light bubble.
class TypingBubble extends StatelessWidget {
  const TypingBubble({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: onbCard(context),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              _FaAvatar(size: 26),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  context.l10n.onboardingMockupUnderstanding,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: onbInk(context),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              _dot(const Color(0xFF293FF2)),
              _dot(const Color(0xFF7C88F7)),
              _dot(const Color(0xFFC3C9FB)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _dot(Color c) {
    return Container(
      width: 8,
      height: 8,
      margin: const EdgeInsets.only(right: 6, left: 2),
      decoration: BoxDecoration(color: c, shape: BoxShape.circle),
    );
  }
}

class _FaAvatar extends StatelessWidget {
  const _FaAvatar({this.size = 26});
  final double size;

  @override
  Widget build(BuildContext context) {
    final product = ProductConfigScope.of(context);
    if (product.isStock) return FaBrandTile(size: size, dark: true);
    return ProductBrandMark(productConfig: product, size: size);
  }
}

/// Chat input mockup: "+ Ask anything…" and a blue send button.
class ChatInput extends StatelessWidget {
  const ChatInput({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: onbCard(context),
        borderRadius: BorderRadius.circular(24),
      ),
      child: Row(
        children: [
          Icon(Icons.add, size: 18, color: onbGrayLight(context)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              context.l10n.onboardingMockupAskAnything,
              style: TextStyle(fontSize: 12.5, color: onbGrayLight(context)),
            ),
          ),
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: onbPrimary(context),
              shape: BoxShape.circle,
            ),
            child: const Icon(
              Icons.send_rounded,
              size: 14,
              color: Colors.white,
            ),
          ),
        ],
      ),
    );
  }
}

/// The dark Focus Timer card.
class FocusCard extends StatelessWidget {
  const FocusCard({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: kNavy,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Text(
                l10n.onboardingMockupFocusTimer,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
              const Spacer(),
              const Icon(Icons.more_horiz, size: 16, color: Colors.white54),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              const Icon(Icons.circle, size: 6, color: Color(0xFF34D399)),
              const SizedBox(width: 5),
              Text(
                l10n.onboardingMockupActive,
                style: const TextStyle(
                  fontSize: 10.5,
                  color: Color(0xFF34D399),
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          const _FocusRing(size: 128, timeSize: 30),
          const SizedBox(height: 16),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Center(
              child: Text(
                l10n.onboardingMockupStartSession,
                style: const TextStyle(
                  fontSize: 12.5,
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            l10n.onboardingMockupWorkBreak,
            style: const TextStyle(fontSize: 10, color: Colors.white54),
          ),
        ],
      ),
    );
  }
}

class _FocusRing extends StatelessWidget {
  const _FocusRing({required this.size, required this.timeSize});

  final double size;
  final double timeSize;

  @override
  Widget build(BuildContext context) {
    // Fixed-size art in a width-flexible slot: when the slot is narrower
    // than [size], scale the ring down uniformly instead of overflowing
    // the card (issue #1824, the 7.3px right overflow on page 1).
    return FittedBox(
      fit: BoxFit.scaleDown,
      child: SizedBox(
        width: size,
        height: size,
        child: Stack(
          alignment: Alignment.center,
          children: [
            SizedBox(
              width: size,
              height: size,
              child: CircularProgressIndicator(
                value: 0.75,
                strokeWidth: size * 0.05,
                backgroundColor: Colors.white.withValues(alpha: 0.12),
                valueColor: const AlwaysStoppedAnimation(Color(0xFF5B8DEF)),
                strokeCap: StrokeCap.round,
              ),
            ),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '25:00',
                    style: TextStyle(
                      fontSize: timeSize,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                      letterSpacing: -0.5,
                    ),
                  ),
                  Text(
                    context.l10n.onboardingMockupFocusTime,
                    style: TextStyle(
                      fontSize: timeSize * 0.38,
                      color: Colors.white70,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// App tiles (iOS-style icons)
// ---------------------------------------------------------------------------

/// Internal: shared across the onboarding facade files.
enum AppKind {
  calendar,
  notes,
  utilities,
  files,
  calculator,
  maps,
  focusTimer,
  settings,
  addApp,
  habitGarden,
  createWithFa,
}

/// Internal: shared across the onboarding facade files.
class AppTile extends StatelessWidget {
  const AppTile(
    this.kind,
    this.label, {
    super.key,
    this.badge,
    this.size = 48,
    this.mutedBadge = false,
  });

  final AppKind kind;
  final String label;
  final String? badge;
  final double size;

  /// The "Demo" badge renders grey instead of blue. A flag, not a string
  /// compare — the badge text is localized.
  final bool mutedBadge;

  @override
  Widget build(BuildContext context) {
    final icon = Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            color: _tileBg,
            borderRadius: BorderRadius.circular(size * 0.28),
            boxShadow: kCardShadow,
          ),
          child: Center(child: _glyph(size / 48)),
        ),
        if (badge != null)
          Positioned(
            top: -4,
            right: -4,
            child: badge == '1'
                ? Container(
                    width: 16,
                    height: 16,
                    decoration: BoxDecoration(
                      color: onbPrimary(context),
                      shape: BoxShape.circle,
                    ),
                    child: const Center(
                      child: Text(
                        '1',
                        style: TextStyle(
                          fontSize: 9,
                          color: Colors.white,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  )
                : Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: mutedBadge
                          ? const Color(0xFF9AA0B4)
                          : onbPrimary(context),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      badge!,
                      style: const TextStyle(
                        fontSize: 7.5,
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
          ),
      ],
    );
    if (label.isEmpty) return icon;
    return SizedBox(
      width: size + 18,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          icon,
          const SizedBox(height: 5),
          Text(
            label,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 9.5,
              color: onbGray(context),
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }

  Color get _tileBg => switch (kind) {
    AppKind.files => const Color(0xFF2F7CF6),
    AppKind.calculator => const Color(0xFF1B1D2A),
    AppKind.focusTimer => kNavy,
    AppKind.settings => const Color(0xFFEEF0F5),
    AppKind.addApp || AppKind.createWithFa => const Color(0xFFF3F4F8),
    AppKind.habitGarden => const Color(0xFFE8F9F1),
    _ => Colors.white,
  };

  /// Per-kind mock glyphs (gh-1848 tier-4 split): a static route table —
  /// the #558 route-dispatch pattern, so the switch arms' loop/ternary
  /// complexity moves into small named builders.
  static final Map<AppKind, Widget Function(double)> _glyphBuilders = {
    AppKind.calendar: _calendarGlyph,
    AppKind.notes: _notesGlyph,
    AppKind.utilities: _utilitiesGlyph,
    AppKind.files: _filesGlyph,
    AppKind.calculator: _calculatorGlyph,
    AppKind.maps: _mapsGlyph,
    AppKind.focusTimer: _focusTimerGlyph,
    AppKind.settings: _settingsGlyph,
    AppKind.addApp: _addAppGlyph,
    AppKind.createWithFa: _addAppGlyph,
    AppKind.habitGarden: _habitGardenGlyph,
  };

  Widget _glyph(double s) => _glyphBuilders[kind]!(s);

  static Widget _calendarGlyph(double s) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 20 * s,
        height: 4 * s,
        decoration: BoxDecoration(
          color: const Color(0xFF2F7CF6),
          borderRadius: BorderRadius.circular(2),
        ),
      ),
      SizedBox(height: 2 * s),
      Text(
        '31',
        style: TextStyle(
          fontSize: 15 * s,
          fontWeight: FontWeight.w800,
          color: const Color(0xFF2F7CF6),
          height: 1,
        ),
      ),
    ],
  );

  static Widget _notesGlyph(double s) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 22 * s,
        height: 6 * s,
        decoration: BoxDecoration(
          color: const Color(0xFFFBBF24),
          borderRadius: BorderRadius.circular(3),
        ),
      ),
      SizedBox(height: 3 * s),
      for (var i = 0; i < 3; i++)
        Container(
          width: 18 * s,
          height: 2 * s,
          margin: EdgeInsets.symmetric(vertical: 1.4 * s),
          decoration: BoxDecoration(
            color: const Color(0xFFD8DBE6),
            borderRadius: BorderRadius.circular(1),
          ),
        ),
    ],
  );

  static Widget _utilitiesGlyph(double s) => Wrap(
    spacing: 2.5 * s,
    runSpacing: 2.5 * s,
    children: [
      for (final c in const [
        Color(0xFF5B8DEF),
        Color(0xFFFBBF24),
        Color(0xFF2EBD9E),
        Color(0xFF9AA0B4),
      ])
        Container(
          width: 9 * s,
          height: 9 * s,
          decoration: BoxDecoration(
            color: c,
            borderRadius: BorderRadius.circular(2.5 * s),
          ),
        ),
    ],
  );

  static Widget _filesGlyph(double s) =>
      Icon(Icons.folder, size: 24 * s, color: Colors.white);

  static Widget _calculatorGlyph(double s) => SizedBox(
    width: 19 * s,
    height: 19 * s,
    child: Wrap(
      spacing: 2 * s,
      runSpacing: 2 * s,
      children: [
        for (var i = 0; i < 9; i++)
          Container(
            width: 5 * s,
            height: 5 * s,
            decoration: BoxDecoration(
              color: i == 7 ? const Color(0xFFF59E0B) : const Color(0xFF8A8FA8),
              shape: BoxShape.circle,
            ),
          ),
      ],
    ),
  );

  static Widget _mapsGlyph(double s) =>
      Icon(Icons.place, size: 24 * s, color: const Color(0xFFEA4335));

  static Widget _focusTimerGlyph(double s) => SizedBox(
    width: 24 * s,
    height: 24 * s,
    child: CircularProgressIndicator(
      value: 0.75,
      strokeWidth: 2.5 * s,
      backgroundColor: Colors.white.withValues(alpha: 0.2),
      valueColor: const AlwaysStoppedAnimation(Color(0xFF5B8DEF)),
    ),
  );

  static Widget _settingsGlyph(double s) =>
      Icon(Icons.settings, size: 24 * s, color: const Color(0xFF7A7F96));

  static Widget _addAppGlyph(double s) =>
      Icon(Icons.add, size: 24 * s, color: const Color(0xFF9AA0B4));

  static Widget _habitGardenGlyph(double s) =>
      Icon(Icons.eco, size: 22 * s, color: const Color(0xFF10B981));
}

/// Internal: shared across the onboarding facade files.
class FlowCard extends StatelessWidget {
  const FlowCard({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return card(
      context,
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: const BoxDecoration(
              color: Color(0xFFE3F7EE),
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.check, size: 18, color: kGreen),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.onboardingMockupFocusRequest,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: onbInk(context),
                    height: 1.3,
                  ),
                ),
                const SizedBox(height: 5),
                Row(
                  children: [
                    Icon(
                      Icons.timer_outlined,
                      size: 13,
                      color: onbGray(context),
                    ),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(
                              text: l10n.onboardingMockupFocusTimer,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: onbInk(context),
                              ),
                            ),
                            TextSpan(
                              text: '  ·  ${l10n.onboardingNoAccessNeeded}',
                              style: TextStyle(
                                fontSize: 11,
                                color: kGreen,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Desktop page-3 flow: request pill → arrow → app pill (like the reference).
class FlowDiagram extends StatelessWidget {
  const FlowDiagram({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Row(
      children: [
        Expanded(
          child: card(
            context,
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Icon(Icons.auto_awesome, size: 16, color: onbPrimary(context)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l10n.onboardingMockupFocusRequest,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: onbInk(context),
                      height: 1.3,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        Padding(
          padding: EdgeInsets.symmetric(horizontal: 10),
          child: Icon(
            Icons.arrow_forward,
            size: 18,
            color: onbGrayLight(context),
          ),
        ),
        Expanded(
          child: card(
            context,
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Icon(
                  Icons.timer_outlined,
                  size: 16,
                  color: onbPrimary(context),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.onboardingMockupFocusTimer,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: onbInk(context),
                        ),
                      ),
                      Text(
                        l10n.onboardingNoAccessNeededCaption,
                        style: TextStyle(
                          fontSize: 10,
                          color: kGreen,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(Icons.check_circle, size: 16, color: kGreen),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Internal: shared across the onboarding facade files.
class PermCard extends StatelessWidget {
  const PermCard({
    super.key,
    required this.icon,
    required this.tint,
    required this.tintBg,
    required this.title,
    required this.desc,
    this.vertical = false,
  });

  final IconData icon;
  final Color tint;
  final Color tintBg;
  final String title;
  final String desc;
  final bool vertical;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final iconBox = Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: tintBg,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Icon(icon, size: 21, color: tint),
    );
    final askPill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: onbSelBg(context),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        l10n.onboardingAskWhenNeeded,
        style: TextStyle(
          fontSize: 9.5,
          fontWeight: FontWeight.w600,
          color: onbPrimary(context),
        ),
      ),
    );
    final allow = Container(
      width: 62,
      height: 32,
      decoration: BoxDecoration(
        color: onbSelBg(context),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Center(
        child: Text(
          l10n.skillsAccessAllow,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: onbPrimary(context),
          ),
        ),
      ),
    );
    final later = Container(
      width: 62,
      height: 32,
      decoration: BoxDecoration(
        // Recessed theme surface: the hardcoded near-white washed the
        // ink2 label out in dark mode (gh-2131 dark-theme pass).
        color: faui.FaDesignTokens.of(context).surface2,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Center(
        child: Text(
          l10n.onboardingPermLater,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w500,
            color: onbGray(context),
          ),
        ),
      ),
    );

    if (vertical) {
      return card(
        context,
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            iconBox,
            const SizedBox(height: 10),
            Text(
              title,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: onbInk(context),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              desc,
              style: TextStyle(
                fontSize: 11,
                color: onbGray(context),
                height: 1.35,
              ),
            ),
            const SizedBox(height: 8),
            askPill,
            const SizedBox(height: 14),
            // Fixed-width pair in a narrow card: scale down uniformly when
            // the card is tighter than the pair instead of clipping its
            // right edge (issue #1824, the 8.2px right overflow on page 3).
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(children: [allow, const SizedBox(width: 10), later]),
            ),
          ],
        ),
      );
    }
    return card(
      context,
      padding: const EdgeInsets.all(12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          iconBox,
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: onbInk(context),
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  desc,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: onbGray(context),
                    height: 1.35,
                  ),
                ),
                const SizedBox(height: 7),
                askPill,
              ],
            ),
          ),
          const SizedBox(width: 10),
          Column(children: [allow, const SizedBox(height: 8), later]),
        ],
      ),
    );
  }
}

/// Right "What you'll get" panel (desktop page 3).
class WhatYouGet extends StatelessWidget {
  const WhatYouGet({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          l10n.onboardingWhatYouGet,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: onbGray(context),
          ),
        ),
        const SizedBox(height: 10),
        card(
          context,
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '25:00',
                    style: TextStyle(
                      fontSize: 26,
                      fontWeight: FontWeight.w800,
                      color: onbInk(context),
                      letterSpacing: -0.5,
                    ),
                  ),
                  Text(
                    l10n.onboardingFocus,
                    style: TextStyle(fontSize: 11, color: onbGray(context)),
                  ),
                ],
              ),
              const Spacer(),
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: onbPrimary(context),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.play_arrow,
                  size: 20,
                  color: Colors.white,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Text(
          l10n.appsMyApps,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: onbGray(context),
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _mini(AppKind.calendar), _mini(AppKind.files),
            _mini(AppKind.notes), _mini(AppKind.maps),
            _mini(AppKind.calculator), _mini(AppKind.focusTimer),
            // Weather chip.
            Container(
              width: 56,
              height: 32,
              decoration: BoxDecoration(
                gradient: onbAccentGradient(context),
                borderRadius: BorderRadius.circular(9),
              ),
              child: const Center(
                child: Text(
                  '24°',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _mini(AppKind kind) {
    return SizedBox(
      width: 32,
      height: 32,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: AppTile(kind, '', size: 32),
      ),
    );
  }
}

/// Bottom "My Apps" mini panel (mobile page 3).
class MyAppsMini extends StatelessWidget {
  const MyAppsMini({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return card(
      context,
      padding: const EdgeInsets.all(12),
      child: Row(
        children: [
          // Mini focus widget.
          Container(
            width: 92,
            height: 104,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: kNavy,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  l10n.onboardingMockupFocusTimer,
                  style: const TextStyle(fontSize: 7.5, color: Colors.white54),
                ),
                const SizedBox(height: 4),
                const _FocusRing(size: 40, timeSize: 12),
                const SizedBox(height: 4),
                const Icon(
                  Icons.play_circle,
                  size: 16,
                  color: Color(0xFF5B8DEF),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      l10n.appsMyApps,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: onbInk(context),
                      ),
                    ),
                    const Spacer(),
                    Icon(Icons.tune, size: 11, color: onbGrayLight(context)),
                    const SizedBox(width: 3),
                    Text(
                      l10n.onboardingMockupCustomize,
                      style: TextStyle(
                        fontSize: 9,
                        color: onbGrayLight(context),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final k in const [
                      AppKind.calendar,
                      AppKind.files,
                      AppKind.notes,
                      AppKind.maps,
                      AppKind.calculator,
                      AppKind.settings,
                      AppKind.utilities,
                      AppKind.addApp,
                    ])
                      SizedBox(
                        width: 24,
                        height: 24,
                        child: FittedBox(child: AppTile(k, '', size: 24)),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Internal: shared across the onboarding facade files.
class CreatedColumn extends StatelessWidget {
  const CreatedColumn({super.key});

  @override
  Widget build(BuildContext context) {
    return const Column(
      mainAxisSize: MainAxisSize.min,
      children: [_TimelineCard(), SizedBox(height: 14), _NavyAppCard()],
    );
  }
}

/// Desktop page-4 left card: 3 timeline entries with "Just now" stamps.
class _TimelineCard extends StatelessWidget {
  const _TimelineCard();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final product = ProductConfigScope.of(context).displayName;
    final entries = [
      (
        Icons.auto_awesome,
        l10n.onboardingTimelineFocusCreated,
        l10n.onboardingTimelineFaBuilt(product),
      ),
      (
        Icons.person_outline,
        l10n.onboardingTimelineYouAsked,
        l10n.onboardingMockupFocusRequest,
      ),
      (
        Icons.auto_awesome,
        l10n.onboardingTimelineFaDelivered(product),
        l10n.onboardingTimelineFaDeliveredDesc,
      ),
    ];
    return card(
      context,
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < entries.length; i++) ...[
            if (i > 0) const SizedBox(height: 14),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    // Recessed theme surface (gh-2131 dark-theme pass).
                    color: i == 1
                        ? faui.FaDesignTokens.of(context).surface2
                        : onbSelBg(context),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    entries[i].$1,
                    size: 16,
                    color: i == 1 ? onbGray(context) : onbPrimary(context),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entries[i].$2,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: onbInk(context),
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        entries[i].$3,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: onbGray(context),
                          height: 1.35,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  l10n.onboardingMockupJustNow,
                  style: TextStyle(fontSize: 10, color: onbGrayLight(context)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Internal: shared across the onboarding facade files.
class CreatedCard extends StatelessWidget {
  const CreatedCard({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return card(
      context,
      padding: const EdgeInsets.all(12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: onbSelBg(context),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Icon(
                  Icons.event_available,
                  size: 20,
                  color: onbPrimary(context),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.onboardingTimelineFocusCreated,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: onbInk(context),
                      ),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Icon(Icons.circle, size: 6, color: kGreen),
                        SizedBox(width: 5),
                        Text(
                          l10n.onboardingCompleted,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: kGreen,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              // Recessed theme surface, not the hardcoded near-white:
              // the ink token's white label was invisible in dark mode
              // (gh-2131 dark-theme pass).
              color: faui.FaDesignTokens.of(context).surface2,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.onboardingMockupFocusRequest,
                    style: TextStyle(
                      fontSize: 12,
                      color: onbInk(context),
                      height: 1.35,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: kGreen, width: 1.5),
                  ),
                  child: const Icon(Icons.check, size: 12, color: kGreen),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            height: 40,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: onbPrimary(context), width: 1.2),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.open_in_new, size: 14, color: onbPrimary(context)),
                SizedBox(width: 6),
                Text(
                  l10n.onboardingOpenFocusTimer,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: onbPrimary(context),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Navy app card under the created card (desktop page 4).
class _NavyAppCard extends StatelessWidget {
  const _NavyAppCard();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: kNavy,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          const SizedBox(
            width: 40,
            height: 40,
            child: CircularProgressIndicator(
              value: 0.75,
              strokeWidth: 3.5,
              backgroundColor: Color(0x33FFFFFF),
              valueColor: AlwaysStoppedAnimation(Color(0xFF5B8DEF)),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.onboardingMockupFocusTimer,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  l10n.onboardingNavyAppCardDesc,
                  style: const TextStyle(fontSize: 10.5, color: Colors.white60),
                ),
              ],
            ),
          ),
          Row(
            children: [
              Text(
                l10n.launcherOpenApp,
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
              const SizedBox(width: 2),
              const Icon(Icons.arrow_forward, size: 13, color: Colors.white),
            ],
          ),
        ],
      ),
    );
  }
}

/// Internal: shared across the onboarding facade files.
class MyAppsPanel extends StatelessWidget {
  const MyAppsPanel({super.key, this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final tileSize = compact ? 44.0 : 48.0;
    return card(
      context,
      padding: EdgeInsets.all(compact ? 12 : 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Text(
                l10n.appsMyApps,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: onbInk(context),
                ),
              ),
              const Spacer(),
              Icon(Icons.tune, size: 14, color: onbGrayLight(context)),
              const SizedBox(width: 4),
              Text(
                l10n.onboardingMockupCustomize,
                style: TextStyle(
                  fontSize: 11,
                  color: onbGray(context),
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
          SizedBox(height: compact ? 10 : 14),
          // Widgets row: Focus timer, Weather, Upcoming.
          const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: 10, child: _FocusWidget()),
              SizedBox(width: 10),
              Expanded(flex: 10, child: _WeatherWidget()),
              SizedBox(width: 10),
              Expanded(flex: 13, child: _UpcomingWidget()),
            ],
          ),
          SizedBox(height: compact ? 12 : 16),
          Wrap(
            spacing: 4,
            runSpacing: compact ? 8 : 12,
            children: [
              AppTile(
                AppKind.calendar,
                l10n.onboardingPermissionCalendar,
                size: tileSize,
              ),
              AppTile(AppKind.files, l10n.filesPanelTitle, size: tileSize),
              AppTile(
                AppKind.notes,
                l10n.onboardingMockupNotes,
                size: tileSize,
              ),
              AppTile(
                AppKind.maps,
                l10n.onboardingMockupMaps,
                size: tileSize,
              ),
              AppTile(
                AppKind.utilities,
                l10n.onboardingMockupUtilities,
                size: tileSize,
              ),
              AppTile(
                AppKind.calculator,
                l10n.onboardingMockupCalculator,
                size: tileSize,
              ),
              AppTile(AppKind.settings, l10n.settingsTitle, size: tileSize),
              AppTile(
                AppKind.focusTimer,
                l10n.onboardingMockupFocusTimer,
                size: tileSize,
              ),
              AppTile(
                AppKind.habitGarden,
                l10n.onboardingMockupHabitGarden,
                badge: l10n.onboardingMockupBadgeDemo,
                mutedBadge: true,
                size: tileSize,
              ),
              AppTile(
                AppKind.createWithFa,
                l10n.onboardingMockupCreateWithFa(
                  ProductConfigScope.of(context).displayName,
                ),
                size: tileSize,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _FocusWidget extends StatelessWidget {
  const _FocusWidget();

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 120,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: kNavy,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Flexible(
                child: Text(
                  context.l10n.onboardingMockupFocusTimer,
                  style: const TextStyle(fontSize: 8.5, color: Colors.white54),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const Icon(Icons.auto_awesome, size: 8, color: Colors.white38),
            ],
          ),
          const Spacer(),
          const Center(child: _FocusRing(size: 50, timeSize: 15)),
          const Spacer(),
          const Center(
            child: Icon(Icons.play_circle, size: 20, color: Color(0xFF5B8DEF)),
          ),
        ],
      ),
    );
  }
}

class _WeatherWidget extends StatelessWidget {
  const _WeatherWidget();

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 120,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        gradient: onbAccentGradient(context),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.wb_sunny, size: 12, color: Colors.white),
              Spacer(),
              Icon(Icons.auto_awesome, size: 8, color: Colors.white38),
            ],
          ),
          const Spacer(),
          const Text(
            '24°',
            style: TextStyle(
              fontSize: 24,
              fontWeight: FontWeight.w800,
              color: Colors.white,
              height: 1,
            ),
          ),
          Text(
            context.l10n.onboardingMockupSunny,
            style: const TextStyle(fontSize: 10, color: Colors.white),
          ),
          const SizedBox(height: 2),
          const Text(
            '↑ 26°  ↓ 15°',
            style: TextStyle(fontSize: 8.5, color: Colors.white70),
          ),
        ],
      ),
    );
  }
}

class _UpcomingWidget extends StatelessWidget {
  const _UpcomingWidget();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final events = [
      (
        const Color(0xFF5B8DEF),
        l10n.onboardingMockupDesignReview,
        l10n.onboardingMockupTimeDesignReview,
      ),
      (
        const Color(0xFFF59E0B),
        l10n.onboardingMockupLunchWithTeam,
        l10n.onboardingMockupTimeLunch,
      ),
      (
        const Color(0xFF2EBD9E),
        l10n.onboardingMockupProjectSync,
        l10n.onboardingMockupTimeSync,
      ),
    ];
    return Container(
      height: 120,
      padding: const EdgeInsets.all(9),
      decoration: BoxDecoration(
        color: onbCard(context),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: onbBorder(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.onboardingMockupUpcoming,
            style: TextStyle(
              fontSize: 9,
              fontWeight: FontWeight.w700,
              color: onbGray(context),
            ),
          ),
          const SizedBox(height: 6),
          for (final (c, title, time) in events)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 5,
                    height: 5,
                    margin: const EdgeInsets.only(top: 3),
                    decoration: BoxDecoration(color: c, shape: BoxShape.circle),
                  ),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: TextStyle(
                            fontSize: 8.5,
                            fontWeight: FontWeight.w600,
                            color: onbInk(context),
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          time,
                          style: TextStyle(
                            fontSize: 7.5,
                            color: onbGrayLight(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Internal: shared across the onboarding facade files.
class Suggestions extends StatelessWidget {
  const Suggestions({super.key, required this.wide});
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final items = [
      (
        Icons.auto_awesome,
        l10n.onboardingSuggestPlanDay,
        const Color(0xFFF59E0B),
      ),
      (
        Icons.fitness_center,
        l10n.onboardingSuggestWorkoutTracker,
        const Color(0xFF5B8DEF),
      ),
      (
        Icons.credit_card,
        l10n.onboardingSuggestExpenseApp,
        const Color(0xFF2EBD9E),
      ),
    ];
    final cards = [
      for (final (icon, label, color) in items)
        Container(
          width: wide ? 180 : null,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            // Theme-following surface: the hardcoded white pill rendered
            // the ink token's white label invisible in dark mode (gh-2131
            // dark-theme pass).
            color: onbCard(context),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: onbBorder(context)),
          ),
          child: Row(
            children: [
              Icon(icon, size: 16, color: color),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: onbInk(context),
                    height: 1.25,
                  ),
                ),
              ),
            ],
          ),
        ),
    ];
    if (wide) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          for (var i = 0; i < cards.length; i++) ...[
            if (i > 0) const SizedBox(width: 10),
            cards[i],
          ],
        ],
      );
    }
    return Row(
      children: [
        for (var i = 0; i < cards.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(child: cards[i]),
        ],
      ],
    );
  }
}
