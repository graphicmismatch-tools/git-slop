import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:video_player/video_player.dart';

import '../git/lfs.dart' show fileSize;
import '../git/mesh.dart';
import '../git/models.dart';
import 'theme.dart';

/// Whether a file starts like a video. Players also open playlists, whatever their name, and those can point
/// to servers and other files, so nothing else may reach a player.
bool looksLikeVideo(Uint8List start) {
  String at(int from, int to) => start.length < to ? '' : latin1.decode(Uint8List.sublistView(start, from, to));
  bool begins(List<int> bytes) => start.length >= bytes.length && Iterable<int>.generate(bytes.length).every((i) => start[i] == bytes[i]);
  return const {'ftyp', 'moov', 'mdat', 'wide', 'free', 'skip', 'pnot'}.contains(at(4, 8)) // MP4 and MOV
      || begins([0x1a, 0x45, 0xdf, 0xa3]) // Matroska and WebM
      || at(0, 4) == 'RIFF' && at(8, 12) == 'AVI '
      || at(0, 4) == 'OggS'
      || begins([0, 0, 1, 0xba]) || begins([0, 0, 1, 0xb3]) // MPEG
      || start.length > 188 && start[0] == 0x47 && start[188] == 0x47; // MPEG transport stream
}

typedef _Camera = ({double yaw, double pitch, double zoom});

/// The old and the new version next to each other, or the only one there is.
class PreviewView extends StatefulWidget {
  const PreviewView(this.kind, this.previews, {super.key, this.svg = false});
  final PreviewKind kind;
  final Previews previews;
  final bool svg;
  @override
  State<PreviewView> createState() => _PreviewViewState();
}

class _PreviewViewState extends State<PreviewView> {
  // Shared, so that both versions of a model are seen from the same side.
  static const _start = (yaw: -.6, pitch: .4, zoom: 1.0);
  final camera = ValueNotifier<_Camera>(_start);

  @override
  void dispose() {
    camera.dispose();
    super.dispose();
  }

  Widget _content(Preview v) {
    if (v.note != null) return _Failed(v.note!);
    final key = ValueKey(v.key);
    const failed = _Failed('Cannot show this image: it is damaged or in a format this device does not know');
    return switch (widget.kind) {
      PreviewKind.video => _Video(v, key: key),
      PreviewKind.model => _Model(v.mesh!, camera, () => camera.value = _start, key: key),
      PreviewKind.image => InteractiveViewer(
        key: key,
        maxScale: 20,
        child: Center(
          child: widget.svg
              ? SvgPicture.memory(v.bytes!, errorBuilder: (_, _, _) => failed)
              : _Picture(v.bytes!, failed),
        ),
      ),
    };
  }

  @override
  Widget build(BuildContext context) {
    final (:before, :after) = widget.previews;
    if (before == null && after == null) return const _Failed('Nothing to preview');
    final both = before != null && after != null && before.key != after.key;
    Widget side(String title, Color color, Preview v) => Expanded(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
          child: Text([title, if (v.size > 0) fileSize(v.size), if (v.mesh case final m?) '${m.triangles} triangles'].join(' · '), style: TextStyle(color: color, fontWeight: FontWeight.w600)),
        ),
        Expanded(child: ColoredBox(color: context.colors.surfaceContainerHighest, child: ClipRect(child: _content(v)))),
      ]),
    );
    return Flex(direction: context.wide ? Axis.horizontal : Axis.vertical, crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 1, children: [
      if (both) side('Before', context.slop.del, before),
      if (after != null) side(both ? 'After' : before == null ? 'Added' : 'Unchanged', both || before == null ? context.slop.add : context.slop.dim, after)
      else side('Deleted', context.slop.del, before!),
    ]);
  }
}

class _Picture extends StatefulWidget {
  const _Picture(this.bytes, this.failed);
  final Uint8List bytes;
  final Widget failed;
  @override
  State<_Picture> createState() => _PictureState();
}

class _PictureState extends State<_Picture> {
  // Never decoded larger than this, since a small file can hold an enormous picture.
  late final picture = ResizeImage(MemoryImage(widget.bytes), width: 4096, height: 4096, policy: ResizeImagePolicy.fit);

  @override
  void dispose() {
    picture.evict(); // the cache would keep it, but never find it again
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Image(image: picture, errorBuilder: (_, _, _) => widget.failed);
}

class _Failed extends StatelessWidget {
  const _Failed(this.message);
  final String message;
  @override
  Widget build(BuildContext context) => Center(
    child: Padding(padding: const EdgeInsets.all(20), child: Text(message, textAlign: TextAlign.center, style: TextStyle(color: context.slop.dim))),
  );
}

class _Video extends StatefulWidget {
  const _Video(this.preview, {super.key});
  final Preview preview;
  @override
  State<_Video> createState() => _VideoState();
}

class _VideoState extends State<_Video> {
  VideoPlayerController? player;
  Directory? temp;
  Object? error;
  late final Future<void> opening;

  @override
  void initState() {
    super.initState();
    opening = _open();
  }

  Future<void> _open() async {
    try {
      var path = widget.preview.path;
      if (path == null) {
        temp = await Directory.systemTemp.createTemp('git-slop-video');
        path = p.join(temp!.path, 'video');
        await File(path).writeAsBytes(widget.preview.bytes!);
      }
      final start = BytesBuilder(copy: false);
      await File(path).openRead(0, 512).forEach(start.add);
      if (!looksLikeVideo(start.takeBytes())) throw const FormatException();
      if (!mounted) return;
      player = VideoPlayerController.file(File(path));
      // Some damaged files are never reported as such.
      await player!.initialize().timeout(const Duration(seconds: 15));
    } catch (e) {
      error = e;
    }
    if (!mounted) return;
    setState(() {});
    // Shows the first picture, once there is something to draw it on.
    if (error == null) WidgetsBinding.instance.addPostFrameCallback((_) => mounted ? player!.seekTo(Duration.zero) : null);
  }

  @override
  void dispose() {
    // Windows cannot delete a file that is still open.
    unawaited(opening.then((_) => player?.dispose()).whenComplete(() => temp?.delete(recursive: true)).catchError((_) => null));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = this.player;
    if (error != null) return const _Failed('Cannot play this video: it is damaged or in a format this device does not know');
    if (player == null || !player.value.isInitialized) return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    return ValueListenableBuilder(
      valueListenable: player,
      builder: (context, v, _) {
        if (v.hasError) return const _Failed('Cannot play this video');
        void toggle() => v.isPlaying ? player.pause() : player.play();
        String time(Duration d) => '${d.inMinutes}:${'${d.inSeconds % 60}'.padLeft(2, '0')}';
        return Column(children: [
          Expanded(child: GestureDetector(onTap: toggle, behavior: HitTestBehavior.opaque, child: Stack(alignment: Alignment.center, children: [
            AspectRatio(aspectRatio: v.aspectRatio, child: VideoPlayer(player)),
            if (!v.isPlaying) const Icon(Icons.play_circle, size: 56, color: Colors.white, shadows: [Shadow(blurRadius: 12)]),
          ]))),
          Row(children: [
            IconButton(tooltip: v.isPlaying ? 'Pause' : 'Play', icon: Icon(v.isPlaying ? Icons.pause : Icons.play_arrow), onPressed: toggle),
            Expanded(child: VideoProgressIndicator(player, allowScrubbing: true, padding: const EdgeInsets.symmetric(vertical: 14), colors: VideoProgressColors(playedColor: context.colors.primary))),
            const SizedBox(width: 10),
            Text('${time(v.position)} / ${time(v.duration)}', style: mono.copyWith(fontSize: 11)),
            IconButton(tooltip: v.volume == 0 ? 'Unmute' : 'Mute', icon: Icon(v.volume == 0 ? Icons.volume_off : Icons.volume_up, size: 18), onPressed: () => player.setVolume(v.volume == 0 ? 1 : 0)),
          ]),
        ]);
      },
    );
  }
}

class _Model extends StatefulWidget {
  const _Model(this.mesh, this.camera, this.reset, {super.key});
  final Mesh mesh;
  final ValueNotifier<_Camera> camera;
  final VoidCallback reset;
  @override
  State<_Model> createState() => _ModelState();
}

class _ModelState extends State<_Model> {
  List<MeshTexture?>? textures;
  ui.Image? image;
  Size size = Size.zero;
  bool drawing = false, stale = false;
  double pinched = 1;

  @override
  void initState() {
    super.initState();
    widget.camera.addListener(_draw);
    _load();
  }

  Future<void> _load() async {
    final loaded = [for (final m in widget.mesh.materials) m.image == null ? null : await _decode(m.image!)];
    if (!mounted) return;
    textures = loaded;
    await _draw();
  }

  static Future<MeshTexture?> _decode(Uint8List bytes) async {
    try {
      final codec = await ui.instantiateImageCodecWithSize(await ui.ImmutableBuffer.fromUint8List(bytes), getTargetSize: (w, h) {
        final scale = math.min(1, 1024 / math.max(w, h));
        return ui.TargetImageSize(width: math.max(1, (w * scale).round()), height: math.max(1, (h * scale).round()));
      });
      final image = (await codec.getNextFrame()).image, data = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
      final out = (width: image.width, height: image.height, pixels: data!.buffer.asUint32List());
      image.dispose();
      codec.dispose();
      return out;
    } catch (_) {
      return null; // plain color instead
    }
  }

  Future<void> _draw() async {
    if (drawing || textures == null || size.isEmpty) {
      stale = true;
      return;
    }
    drawing = true;
    do {
      stale = false;
      final scale = math.min(MediaQuery.devicePixelRatioOf(context), 1000 / size.longestSide);
      final width = math.max(1, (size.width * scale).round()), height = math.max(1, (size.height * scale).round());
      final (:yaw, :pitch, :zoom) = widget.camera.value;
      final pixels = renderMesh(widget.mesh, textures!, width, height, yaw: yaw, pitch: pitch, zoom: zoom);
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(pixels.buffer.asUint8List(), width, height, ui.PixelFormat.rgba8888, done.complete);
      final next = await done.future;
      if (!mounted) return next.dispose();
      setState(() {
        image?.dispose();
        image = next;
      });
    } while (stale);
    drawing = false;
  }

  void _turn(Offset by, [double zoom = 1]) {
    final c = widget.camera.value;
    widget.camera.value = (yaw: c.yaw + by.dx * .01, pitch: (c.pitch + by.dy * .01).clamp(-math.pi / 2, math.pi / 2), zoom: (c.zoom * zoom).clamp(.2, 30));
  }

  @override
  void dispose() {
    widget.camera.removeListener(_draw);
    image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      if (box.biggest != size) {
        size = box.biggest;
        WidgetsBinding.instance.addPostFrameCallback((_) => mounted ? _draw() : null);
      }
      return Listener(
        onPointerSignal: (e) => e is PointerScrollEvent ? _turn(Offset.zero, math.exp(-e.scrollDelta.dy / 400)) : null,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onScaleStart: (_) => pinched = 1,
          onScaleUpdate: (d) {
            _turn(d.focalPointDelta, d.scale / pinched);
            pinched = d.scale;
          },
          onDoubleTap: widget.reset,
          child: Semantics(
            label: '3D model',
            child: image == null ? const Center(child: CircularProgressIndicator(strokeWidth: 2)) : RawImage(image: image, fit: BoxFit.fill, filterQuality: FilterQuality.medium),
          ),
        ),
      );
    },
  );
}
