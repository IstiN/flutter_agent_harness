// Copyright (c) 2026, the Flutter Agent Harness authors.

import 'package:fa/ui/widgets/fa_mark.dart' show FaBrandTile;
import 'package:fa/services/host_balance.dart';
import 'package:fa/ui/widgets/messenger_nav_rail.dart' show MessengerNavRail;
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// Maps a declarative rail icon name (one of `faProductRailIconNames`,
/// validated in the product profile) to its Material icon. A data table, not
/// a switch: the lookup keeps the function trivial (the CRAP ratchet reads
/// complexity, and 35 cases in one expression red-lined it). Unknown names
/// return null — parsing drops unknown names before rendering, so this is a
/// defensive guard; the shell renders a link pictogram as the fallback
/// rather than crashing.
const Map<String, IconData> _productRailIcons = {
  'article': Icons.article_outlined,
  'bolt': Icons.bolt,
  'book': Icons.book_outlined,
  'build': Icons.build_outlined,
  'calendar_month': Icons.calendar_month_outlined,
  'chat': Icons.chat_bubble_outline_rounded,
  'code': Icons.code,
  'description': Icons.description_outlined,
  'extension': Icons.extension_outlined,
  'favorite': Icons.favorite_border_rounded,
  'folder': Icons.folder_outlined,
  'forum': Icons.forum_outlined,
  'group': Icons.group_outlined,
  'help': Icons.help_outline_rounded,
  'home': Icons.home_outlined,
  'info': Icons.info_outline_rounded,
  'language': Icons.language,
  'link': Icons.link,
  'mail': Icons.mail_outline_rounded,
  'menu_book': Icons.menu_book_outlined,
  'open_in_new': Icons.open_in_new,
  'payments': Icons.payments_outlined,
  'person': Icons.person_outline_rounded,
  'public': Icons.public_outlined,
  'rocket_launch': Icons.rocket_launch_outlined,
  'school': Icons.school_outlined,
  'science': Icons.science_outlined,
  'sell': Icons.sell_outlined,
  'settings': Icons.settings_outlined,
  'shopping_cart': Icons.shopping_cart_outlined,
  'star': Icons.star_border_rounded,
  'storefront': Icons.storefront_outlined,
  'support_agent': Icons.support_agent_outlined,
  'terminal': Icons.terminal,
  'vpn_key': Icons.vpn_key_outlined,
  'work': Icons.work_outline_rounded,
};

IconData? productRailIcon(String? name) =>
    name == null ? null : _productRailIcons[name];

/// The plain [IconData] for a gh-2620 app entry's Material icon name —
/// needed where only an [IconData] fits: the narrow bottom navigation
/// renders `Icon(destination.icon)` and never sees [productRailIconWidget],
/// so a product app with `icon: "sell"` showed the generic fallback glyph
/// there while the wide rail drew the declared one. SVG artwork and unknown
/// names resolve to null, letting the caller use its generic app glyph.
IconData? productRailIconData(FaProductRailIcon? icon) => switch (icon) {
  FaProductMaterialIcon(:final name) => productRailIcon(name),
  _ => null,
};

/// The live host-balance row (a `balance` rail entry): the product icon and
/// title sit above the amount fetched by [HostBalanceController], and the
/// whole row is the top-up action (the host's purchase page opens
/// externally). Rendered only when the profile declares the entry, so stock
/// shells never see it and never fetch.
class ProductRailBalanceRow extends StatelessWidget {
  const ProductRailBalanceRow({
    super.key,
    required this.entry,
    required this.controller,
    required this.onTopUp,
  });

  final FaProductRailBalance entry;
  final HostBalanceController controller;
  final VoidCallback onTopUp;

  @override
  Widget build(BuildContext context) {
    final tokens = FaDesignTokens.of(context);
    final title = entry.title ?? 'Balance';
    return SizedBox(
      key: const ValueKey('productRailBalanceRow'),
      width: MessengerNavRail.width,
      child: Semantics(
        button: true,
        label: title,
        child: InkWell(
          onTap: onTopUp,
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  productRailIcon(entry.icon ?? 'payments') ??
                      productRailIcon('payments')!,
                  size: 22,
                  color: tokens.ink2,
                ),
                const SizedBox(height: 4),
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: tokens.ink2, fontSize: 11),
                ),
                const SizedBox(height: 2),
                ListenableBuilder(
                  listenable: controller,
                  builder: (context, _) => Text(
                    controller.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: tokens.ink1,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The rail icon for a gh-2620 app entry: a Material name resolves through
/// [productRailIcon]; a `{svg}` source renders through `flutter_svg` —
/// the source is the build-staged sanitized markup (I4: nothing else ever
/// reaches this call). Null renders the rail-link pictogram fallback.
///
/// SVG widgets are CACHED by source: re-parsing on every hover rebuild
/// made the recent-apps strip flicker badly on web. Reusing one instance
/// per source keeps the parsed glyph stable across hover repaints.
final _railSvgIconCache = <String, Widget>{};

Widget? productRailIconWidget(FaProductRailIcon? icon, {Color? color}) {
  return switch (icon) {
    null => null,
    FaProductMaterialIcon() => Icon(
      productRailIcon(icon.name) ?? Icons.extension_outlined,
      size: MessengerNavRail.iconSize,
      color: color,
    ),
    // The sanitized source embeds its own geometry; the shell scales it
    // to the rail's icon size.
    FaProductSvgIconRef() => _railSvgIconCache.putIfAbsent(
      icon.source,
      () => SvgPicture.string(
        icon.source,
        width: MessengerNavRail.iconSize,
        height: MessengerNavRail.iconSize,
      ),
    ),
  };
}

/// The product logo tile in the left rail (gh-2567): the brand block moved
/// out of the chat header. The row reuses the rail's row geometry (78pt
/// wide, 64pt pitch — a whole-row ≥44px tap target) and renders the same
/// [FaBrandTile] the header used, so branded builds keep the host mark and
/// stock keeps the Fa tile. The tap honours the profile's
/// `brand.logoClick` — the SHELL decides the handler (chat reveal, external
/// URL, or null/inert); this widget stays declarative.
class ProductRailBrandRow extends StatelessWidget {
  const ProductRailBrandRow({super.key, this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final product = ProductConfigScope.of(context);
    final row = SizedBox(
      key: const ValueKey('productRailBrandRow'),
      width: MessengerNavRail.width,
      height: MessengerNavRail.rowPitch,
      child: Semantics(
        button: onTap != null,
        label: product.displayName,
        child: Center(
          child: onTap == null
              ? const FaBrandTile(size: 30)
              : Material(
                  color: Colors.transparent,
                  child: InkWell(
                    onTap: onTap,
                    child: const FaBrandTile(size: 30),
                  ),
                ),
        ),
      ),
    );
    // Keep the row above any host-profile branding drift: the brand tile
    // consults [ProductConfigScope] itself (addendum 8 item 1).
    return row;
  }
}
