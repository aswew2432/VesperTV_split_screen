/// Shifts every timestamp in an SRT subtitle file by [offsetMs] milliseconds.
///
/// Positive [offsetMs] = subtitles appear later (delay the subtitles to
/// match audio that started earlier); negative = earlier. Used to line up
/// an external subtitle file with a stream whose clock differs from the one
/// the subtitle was timed against (very common when the audio comes from a
/// separate source).
///
/// Operates on the raw SRT text so the original download can be kept in
/// memory and re-shifted on every nudge without re-fetching it.
class SrtShifter {
  SrtShifter._();

  static final _timeRe = RegExp(
      r'(\d{2}):(\d{2}):(\d{2}),(\d{3})|(\d{1,2}):(\d{2}):(\d{2})\.(\d{3})');

  /// Returns [srt] with every `-->` timing shifted by [offsetMs].
  static String shift(String srt, int offsetMs) {
    final lines = srt.split('\n');
    final out = List<String>.filled(lines.length, '');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (!line.contains('-->')) {
        out[i] = line;
        continue;
      }
      // A cue line is "start --> end", each side trimmed.
      final parts = line.split('-->');
      if (parts.length != 2) {
        out[i] = line;
        continue;
      }
      out[i] =
          '${_shiftTime(parts[0].trim(), offsetMs)} --> ${_shiftTime(parts[1].trim(), offsetMs)}';
    }
    return out.join('\n');
  }

  static String _shiftTime(String t, int offset) {
    final m = _timeRe.firstMatch(t);
    if (m == null) return t;
    // Group 1-4 = comma form (HH:MM:SS,mmm); group 5-8 = dot form
    // (HH:MM:SS.mmm) — some IPTV subtitles use the dot variant.
    final h = int.parse(m.group(1) ?? m.group(5)!);
    final mi = int.parse(m.group(2) ?? m.group(6)!);
    final s = int.parse(m.group(3) ?? m.group(7)!);
    final ms = int.parse(m.group(4) ?? m.group(8)!);
    final total = ((h * 60 + mi) * 60 + s) * 1000 + ms + offset;
    final x = total < 0 ? 0 : total;
    final hh = x ~/ 3600000;
    final mm = (x ~/ 60000) % 60;
    final ss = (x ~/ 1000) % 60;
    final mss = x % 1000;
    final pad = (int v) => v.toString().padLeft(2, '0');
    final pad3 = (int v) => v.toString().padLeft(3, '0');
    return '${pad(hh)}:${pad(mm)}:${pad(ss)},${pad3(mss)}';
  }
}
