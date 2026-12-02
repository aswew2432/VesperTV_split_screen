import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';

import '../l10n/l10n.dart';
import '../services/desktop_stream_setup.dart';
import '../services/srt_shifter.dart';
import '../widgets/tv_text_field_gate.dart';

/// A standalone player that plays a channel's *video* and lets the viewer
/// supply a *separate audio* source (e.g. the same news channel dubbed in
/// another language, or a radio simulcast) plus an *external subtitle* file.
///
/// The two sources are independent streams, so they drift: the picture and
/// the audio each arrive on their own network path with their own latency.
/// The "Timeshift" controls here are the manual sync tools for that:
///
///  * **Audio delay** (`audio-delay` on mpv) nudges the audio forward or
///    back in 0.1 s steps to line it up with the picture.
///  * **Subtitle offset** rewrites the SRT's timings by N milliseconds so an
///    external subtitle matches the (possibly delayed) audio.
///  * **Seek ±** and **Go Live** give live pause/rewind within whatever DVR
///    window the source exposes.
///
/// Everything runs on `media_kit` (mpv), which is the only engine here that
/// can add an external audio track and an external SRT at the same time.
class DualSourcePlayerScreen extends StatefulWidget {
  const DualSourcePlayerScreen({
    super.key,
    required this.videoUrl,
    required this.title,
    this.initialAudioUrl,
    this.subtitleUrl,
    this.httpHeaders = const {},
  });

  /// The channel's own stream (the picture).
  final String videoUrl;
  final String title;

  /// Optional external audio the viewer wants instead of the channel's audio.
  final String? initialAudioUrl;

  /// Optional external SRT/WebVTT subtitle the viewer wants shown.
  final String? subtitleUrl;

  /// Headers the video stream needs (playlist headers, DRM-less auth, …).
  final Map<String, String> httpHeaders;

  @override
  State<DualSourcePlayerScreen> createState() => _DualSourcePlayerScreenState();
}

class _DualSourcePlayerScreenState extends State<DualSourcePlayerScreen> {
  // Registered with `disposeAllDesktopPlayers` too, so a crash or a leak
  // still closes mpv when the app quits. [dispose] releases it first.
  final Player _player = newDesktopPlayer(bigCache: true);
  // Plain `VideoController` renders a white hole through media_kit_video's
  // default Material controls on Android TV; this factory is what every
  // other media_kit surface in the app uses (no Material controls, Apple
  // TV render-size fallback).
  late final VideoController _controller =
      desktopVideoController(_player, tag: 'dual source');

  String? _audioUrl;
  String? _subtitleUrl;

  // Raw SRT text as downloaded — kept so subtitle offsets can be re-applied
  // without re-fetching the file.
  String? _rawSubtitle;
  String? _subtitlePath;
  int _subtitleOffsetMs = 0;

  // Audio sync: positive = audio is delayed (plays later) relative to video.
  double _audioDelaySec = 0;

  bool _busy = false;
  bool _errored = false;

  @override
  void initState() {
    super.initState();
    _audioUrl = widget.initialAudioUrl;
    _subtitleUrl = widget.subtitleUrl;
    _open();
  }

  @override
  void dispose() {
    // Paired with newDesktopPlayer: unregisters from the app-quit sweep.
    disposeDesktopPlayer(_player);
    super.dispose();
  }

  bool get _isLive => _player.state.duration <= Duration.zero;

  NativePlayer get _native => _player.platform as NativePlayer;

  // ----------------------------------------------------------- open / sync

  Future<void> _open({Duration? startAt}) async {
    setState(() => _errored = false);
    try {
      await _player.open(
        Media(widget.videoUrl,
            start: startAt, httpHeaders: widget.httpHeaders.isEmpty ? null : widget.httpHeaders),
        play: false,
      );
      if (_audioUrl != null) {
        await _player.setAudioTrack(AudioTrack.uri(_audioUrl!));
      } else {
        // Restore the channel's own audio.
        await _player.setAudioTrack(AudioTrack.auto());
      }
      await _applyAudioDelay();
      if (_subtitlePath != null) {
        await _applySubtitleTrack();
      } else if (_subtitleUrl != null && _rawSubtitle == null) {
        await _loadSubtitle(_subtitleUrl!);
      }
      if (startAt != null) await _player.seek(startAt);
      await _player.play();
    } catch (e) {
      if (mounted) {
        setState(() => _errored = true);
        _snack('تعذّر فتح البث: $e');
      }
    }
  }

  Future<void> _applyAudioDelay() async {
    try {
      await _native.setProperty('audio-delay', _audioDelaySec.toStringAsFixed(3));
    } catch (_) {
      // Property unavailable on this build; sync still works via reopen.
    }
  }

  Future<void> _applySubtitleTrack() async {
    if (_subtitlePath == null) return;
    try {
      await _player.setSubtitleTrack(
        SubtitleTrack.uri(_subtitlePath!, title: 'External', language: 'ar'),
      );
    } catch (e) {
      _snack('تعذّر تطبيق الترجمة: $e');
    }
  }

  // ------------------------------------------------------- external audio

  Future<void> _nudgeAudio(double deltaSec) async {
    if (!mounted) return;
    setState(() {
      _audioDelaySec = double.parse((_audioDelaySec + deltaSec).toStringAsFixed(1));
    });
    await _applyAudioDelay();
  }

  Future<void> _askAudioUrl() async {
    final value = await _askText('رابط الصوت الخارجي', _audioUrl ?? '');
    if (value == null) return;
    final url = value.isEmpty ? null : value;
    if (!mounted) return;
    setState(() => _audioUrl = url);
    // Reopen to attach the new external track cleanly (mpv drops it on open).
    final pos = _player.state.position;
    await _open(startAt: _isLive ? null : pos);
  }

  // ------------------------------------------------------ external subtitles

  Future<void> _loadSubtitle(String url) async {
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      final res = await http.get(Uri.parse(url));
      if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
      _rawSubtitle = utf8.decode(res.bodyBytes, allowMalformed: true);
      _subtitleOffsetMs = 0;
      await _writeSubtitle();
    } catch (e) {
      if (mounted) _snack('تعذّر تحميل الترجمة: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Writes the currently-shifted SRT to a temp file and points mpv at it.
  Future<void> _writeSubtitle() async {
    final raw = _rawSubtitle;
    if (raw == null) return;
    final dir = await getTemporaryDirectory();
    final file = File(
      '${dir.path}/vesper_sub_${DateTime.now().microsecondsSinceEpoch}.srt',
    );
    await file.writeAsString(SrtShifter.shift(raw, _subtitleOffsetMs));
    final old = _subtitlePath;
    _subtitlePath = file.path;
    await _applySubtitleTrack();
    if (old != null) {
      try {
        await File(old).delete();
      } catch (_) {
        // Best-effort cleanup of the previous temp file.
      }
    }
  }

  Future<void> _shiftSubtitle(int deltaMs) async {
    if (_rawSubtitle == null) return;
    if (!mounted) return;
    setState(() => _subtitleOffsetMs += deltaMs);
    await _writeSubtitle();
  }

  Future<void> _askSubtitleUrl() async {
    final value = await _askText('رابط ملف الترجمة (SRT)', _subtitleUrl ?? '');
    if (value == null) return;
    if (value.isEmpty) {
      if (!mounted) return;
      setState(() => _subtitleUrl = null);
      await _player.setSubtitleTrack(SubtitleTrack.no());
      return;
    }
    if (!mounted) return;
    setState(() => _subtitleUrl = value);
    await _loadSubtitle(value);
  }

  // ------------------------------------------------------------- transport

  Future<void> _seekBy(int seconds) async {
    final target = _player.state.position + Duration(seconds: seconds);
    await _player.seek(target.isNegative ? Duration.zero : target);
  }

  Future<void> _goLive() async => _open();

  // ----------------------------------------------------------------- UI

  /// A plain `TextField` with `autofocus: true` raises the system keyboard
  /// the moment it gains focus, so on Android TV / Fire TV the dialog opens
  /// straight into the IME: the remote's arrows belong to the keyboard,
  /// nothing else on the dialog can be focused or pressed ("white screen,
  /// nothing I can press"), and Back leaves Flutter with no focus at all.
  /// [TvTextFieldGate] keeps the field `readOnly` (no input connection, no
  /// keyboard) until OK/Select is pressed on it — the same pattern as the
  /// playlist dialogs (`askGroupName`). The clipboard button still works
  /// without opening the keyboard.
  Future<String?> _askText(String label, String initial) async {
    final ctrl = TextEditingController(text: initial);
    // The gate's keyboard handling can pop the dialog (Back during editing);
    // guard every button/submit pop so a second one never escapes past the
    // route's own PoppedFuture barrier.
    var closed = false;

    final value = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(label),
        content: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              FocusNodeOwner(
                builder: (context, node) => TvTextFieldGate(
                  focusNode: node,
                  builder: (context, readOnly) => TextField(
                    controller: ctrl,
                    focusNode: node,
                    readOnly: readOnly,
                    autofocus: true,
                    keyboardType: TextInputType.url,
                    decoration: InputDecoration(hintText: label),
                    onSubmitted: (v) {
                      if (closed) return;
                      closed = true;
                      Navigator.of(ctx).pop(v);
                    },
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: OutlinedButton.icon(
                  autofocus: true,
                  onPressed: () async {
                    final data = await Clipboard.getData(Clipboard.kTextPlain);
                    final text = data?.text?.trim();
                    if (text != null && text.isNotEmpty) ctrl.text = text;
                  },
                  icon: const Icon(Icons.content_paste, size: 18),
                  label: Text(tr('Paste from clipboard')),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              if (closed) return;
              closed = true;
              Navigator.of(ctx).pop();
            },
            child: Text(tr('Cancel')),
          ),
          FilledButton(
            onPressed: () {
              if (closed) return;
              closed = true;
              Navigator.of(ctx).pop(ctrl.text.trim());
            },
            child: Text(tr('Save')),
          ),
        ],
      ),
    );
    ctrl.dispose();
    return value;
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final subSec = (_subtitleOffsetMs / 1000).toStringAsFixed(1);
    final audioSec = _audioDelaySec.toStringAsFixed(1);
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text(widget.title),
        backgroundColor: Colors.black54,
      ),
      body: Column(
        children: [
          Expanded(
            child: Stack(
              alignment: Alignment.center,
              children: [
                Video(controller: _controller, controls: NoVideoControls),
                if (_busy) const CircularProgressIndicator(),
                if (_errored)
                  const Positioned(
                    top: 12,
                    child: Chip(
                      label: Text('تعذّر تشغيل البث',
                          style: TextStyle(color: Colors.white)),
                      backgroundColor: Colors.redAccent,
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Wrap(
              alignment: WrapAlignment.center,
              spacing: 10,
              runSpacing: 10,
              children: [
                FilledButton(
                  onPressed: () => _seekBy(-30),
                  child: const Text('⏪ 30s'),
                ),
                FilledButton(
                  onPressed: () => _seekBy(-10),
                  child: const Text('⏪ 10s'),
                ),
                FilledButton(
                  onPressed: () => _player.playOrPause(),
                  child: const Text('تشغيل/إيقاف'),
                ),
                FilledButton(
                  onPressed: () => _seekBy(10),
                  child: const Text('10s ⏩'),
                ),
                FilledButton(
                  onPressed: () => _seekBy(30),
                  child: const Text('30s ⏩'),
                ),
                FilledButton(
                  onPressed: _isLive ? null : _goLive,
                  child: const Text('🔴 مباشر'),
                ),
                FilledButton.tonal(
                  onPressed: _askAudioUrl,
                  child: const Text('🎵 صوت خارجي'),
                ),
                FilledButton.tonal(
                  onPressed: _askSubtitleUrl,
                  child: const Text('💬 ترجمة'),
                ),
                FilledButton.tonal(
                  onPressed: () => _nudgeAudio(-0.1),
                  child: const Text('الصوت -0.1s'),
                ),
                FilledButton.tonal(
                  onPressed: () => _nudgeAudio(0.1),
                  child: const Text('الصوت +0.1s'),
                ),
                FilledButton.tonal(
                  onPressed: () => _shiftSubtitle(-500),
                  child: const Text('الترجمة -0.5s'),
                ),
                FilledButton.tonal(
                  onPressed: () => _shiftSubtitle(500),
                  child: const Text('الترجمة +0.5s'),
                ),
                Text(
                  'صوت: ${audioSec}s  |  ترجمة: ${subSec}s',
                  style: const TextStyle(color: Colors.white),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
