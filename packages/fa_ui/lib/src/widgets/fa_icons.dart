// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT-style license that can be
// found in the LICENSE file.

import 'package:flutter/material.dart';

/// Semantic glyphs used by Fa chrome instead of app-side Material/Cupertino
/// icon constants.
enum FaSemanticIcon {
  memory,
  search,
  back,
  close,
  edit,
  expandMore,
  radioUnchecked,
  checkCircle,
  phone,
  more,
  moreVert,
  devices,
  chat,
  chevronRight,
  download,
  openInNew,
  apps,
  folder,
  laptop,
  send,
  sync,
  recordVoiceOver,
  mic,
  micOff,
  micNone,
  tune,
  playArrow,
  pause,
  stop,
  call,
  callEnd,
  build,
  graphicEq,
  history,
  forum,
  volumeUp,
  errorOutline,
  checkCircleOutline,
  shield,
  refresh,
}

/// Theme-owned glyph mapping for [FaIcon].
///
/// Applications render semantic icons; a theme can replace any subset of the
/// glyph set without changing app widgets. Unspecified icons retain the Fa
/// defaults.
@immutable
class FaIconThemeData extends ThemeExtension<FaIconThemeData> {
  const FaIconThemeData({this.icons = const {}});

  final Map<FaSemanticIcon, IconData> icons;

  static const Map<FaSemanticIcon, IconData> _defaults = {
    FaSemanticIcon.memory: Icons.memory,
    FaSemanticIcon.search: Icons.search_rounded,
    FaSemanticIcon.back: Icons.chevron_left_rounded,
    FaSemanticIcon.close: Icons.close_rounded,
    FaSemanticIcon.edit: Icons.edit_outlined,
    FaSemanticIcon.expandMore: Icons.expand_more_rounded,
    FaSemanticIcon.radioUnchecked: Icons.radio_button_unchecked,
    FaSemanticIcon.checkCircle: Icons.check_circle,
    FaSemanticIcon.phone: Icons.phone_iphone,
    FaSemanticIcon.more: Icons.more_horiz_rounded,
    FaSemanticIcon.moreVert: Icons.more_vert_rounded,
    FaSemanticIcon.devices: Icons.devices_outlined,
    FaSemanticIcon.chat: Icons.chat_bubble_outline_rounded,
    FaSemanticIcon.chevronRight: Icons.chevron_right_rounded,
    FaSemanticIcon.folder: Icons.folder_outlined,
    FaSemanticIcon.download: Icons.download_rounded,
    FaSemanticIcon.openInNew: Icons.open_in_new,
    FaSemanticIcon.apps: Icons.apps_rounded,
    FaSemanticIcon.laptop: Icons.laptop_mac_rounded,
    FaSemanticIcon.send: Icons.send_rounded,
    FaSemanticIcon.sync: Icons.sync,
    FaSemanticIcon.recordVoiceOver: Icons.record_voice_over_rounded,
    FaSemanticIcon.mic: Icons.mic_rounded,
    FaSemanticIcon.micOff: Icons.mic_off_rounded,
    FaSemanticIcon.micNone: Icons.mic_none_rounded,
    FaSemanticIcon.tune: Icons.tune_rounded,
    FaSemanticIcon.playArrow: Icons.play_arrow_rounded,
    FaSemanticIcon.pause: Icons.pause_rounded,
    FaSemanticIcon.stop: Icons.stop_rounded,
    FaSemanticIcon.call: Icons.call_rounded,
    FaSemanticIcon.callEnd: Icons.call_end_rounded,
    FaSemanticIcon.build: Icons.build_rounded,
    FaSemanticIcon.graphicEq: Icons.graphic_eq_rounded,
    FaSemanticIcon.history: Icons.history_rounded,
    FaSemanticIcon.forum: Icons.forum_rounded,
    FaSemanticIcon.volumeUp: Icons.volume_up_rounded,
    FaSemanticIcon.errorOutline: Icons.error_outline_rounded,
    FaSemanticIcon.checkCircleOutline: Icons.check_circle_outline_rounded,
    FaSemanticIcon.shield: Icons.shield_outlined,
    FaSemanticIcon.refresh: Icons.refresh,
  };

  static FaIconThemeData of(BuildContext context) =>
      Theme.of(context).extension<FaIconThemeData>() ?? const FaIconThemeData();

  IconData resolve(FaSemanticIcon icon) => icons[icon] ?? _defaults[icon]!;

  @override
  FaIconThemeData copyWith({Map<FaSemanticIcon, IconData>? icons}) =>
      FaIconThemeData(icons: {...this.icons, ...?icons});

  @override
  FaIconThemeData lerp(FaIconThemeData? other, double t) {
    if (other == null) return this;
    return t < 0.5 ? this : other;
  }
}

/// An icon whose concrete glyph is resolved by [FaIconThemeData].
///
/// Size and color inherit the surrounding [IconTheme] unless explicitly
/// supplied, so Fa buttons keep ownership of glyph geometry and token ink.
class FaIcon extends StatelessWidget {
  const FaIcon(
    this.icon, {
    super.key,
    this.size,
    this.color,
    this.semanticLabel,
  });

  final FaSemanticIcon icon;
  final double? size;
  final Color? color;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) => Icon(
    FaIconThemeData.of(context).resolve(icon),
    size: size,
    color: color,
    semanticLabel: semanticLabel,
  );
}
