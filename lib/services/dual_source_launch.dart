import 'package:flutter/material.dart';

import '../models/channel.dart';
import '../screens/dual_source_player_screen.dart';

/// Opens [channel] in the dual-source / Timeshift player: the channel's own
/// stream is the picture, and the viewer can then add a separate audio
/// source and an external subtitle, and nudge the audio/subtitle to sync.
///
/// Used from the channel options menu ("Open with dual source / Timeshift").
Future<void> openDualSourcePlayer(BuildContext context, Channel channel) async {
  if (!context.mounted) return;
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => DualSourcePlayerScreen(
        videoUrl: channel.url,
        title: channel.name,
        subtitleUrl: channel.subtitleUrl,
        httpHeaders: channel.httpHeaders,
      ),
    ),
  );
}
