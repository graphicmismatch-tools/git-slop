import 'dart:async';
import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

/// Linux and Windows have no player of their own, so libmpv is bundled there (see tool/libmpv.sh).
void setUpVideo() {
  final dir = p.dirname(Platform.resolvedExecutable);
  if (Platform.isLinux) VideoPlayerPlatform.instance = MpvPlayer(p.join(dir, 'lib', 'libmpv.so.2'));
  if (Platform.isWindows) VideoPlayerPlatform.instance = MpvPlayer(p.join(dir, 'libmpv-2.dll'));
}

final class _Event extends Struct {
  @Int32()
  external int id;
  @Int32()
  external int error;
  @Uint64()
  external int request;
  external Pointer<Void> data;
}

final class _Param extends Struct {
  @Int32()
  external int type;
  external Pointer<Void> data;
}

final class _Property extends Struct {
  external Pointer<Utf8> name;
  @Int32()
  external int format;
  external Pointer<Void> data;
}

typedef _Call = void Function(Pointer<Void>);
typedef _NativeCall = Void Function(Pointer<Void>);

/// The part of libmpv's client.h and render.h that is used here.
class _Mpv {
  _Mpv(this.path) : lib = DynamicLibrary.open(path);
  final String path;
  final DynamicLibrary lib;
  late final create = lib.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('mpv_create');
  late final initialize = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('mpv_initialize');
  late final destroy = lib.lookupFunction<_NativeCall, _Call>('mpv_terminate_destroy');
  late final option = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>), int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>)>('mpv_set_option_string');
  // Only calls that do not wait: libmpv may itself be waiting for this thread to draw.
  late final set = lib.lookupFunction<Int32 Function(Pointer<Void>, Uint64, Pointer<Utf8>, Int32, Pointer<Void>), int Function(Pointer<Void>, int, Pointer<Utf8>, int, Pointer<Void>)>('mpv_set_property_async');
  late final get = lib.lookupFunction<Int32 Function(Pointer<Void>, Uint64, Pointer<Utf8>, Int32), int Function(Pointer<Void>, int, Pointer<Utf8>, int)>('mpv_get_property_async');
  late final command = lib.lookupFunction<Int32 Function(Pointer<Void>, Uint64, Pointer<Pointer<Utf8>>), int Function(Pointer<Void>, int, Pointer<Pointer<Utf8>>)>('mpv_command_async');
  late final observe = lib.lookupFunction<Int32 Function(Pointer<Void>, Uint64, Pointer<Utf8>, Int32), int Function(Pointer<Void>, int, Pointer<Utf8>, int)>('mpv_observe_property');
  late final waitEvent = lib.lookupFunction<Pointer<_Event> Function(Pointer<Void>, Double), Pointer<_Event> Function(Pointer<Void>, double)>('mpv_wait_event');
  late final onWakeup = lib.lookupFunction<Void Function(Pointer<Void>, Pointer<NativeFunction<_NativeCall>>, Pointer<Void>), void Function(Pointer<Void>, Pointer<NativeFunction<_NativeCall>>, Pointer<Void>)>('mpv_set_wakeup_callback');
  late final renderCreate = lib.lookupFunction<Int32 Function(Pointer<Pointer<Void>>, Pointer<Void>, Pointer<_Param>), int Function(Pointer<Pointer<Void>>, Pointer<Void>, Pointer<_Param>)>('mpv_render_context_create');
  late final onFrame = lib.lookupFunction<Void Function(Pointer<Void>, Pointer<NativeFunction<_NativeCall>>, Pointer<Void>), void Function(Pointer<Void>, Pointer<NativeFunction<_NativeCall>>, Pointer<Void>)>('mpv_render_context_set_update_callback');
  late final renderUpdate = lib.lookupFunction<Uint64 Function(Pointer<Void>), int Function(Pointer<Void>)>('mpv_render_context_update');
  late final render = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<_Param>), int Function(Pointer<Void>, Pointer<_Param>)>('mpv_render_context_render');
  late final renderFree = lib.lookupFunction<_NativeCall, _Call>('mpv_render_context_free');
}

class MpvPlayer extends VideoPlayerPlatform {
  MpvPlayer(this.path);
  final String path;
  late final _mpv = _Mpv(path);
  final _videos = <int, _MpvVideo>{};
  var _next = 0;

  @override
  Future<void> init() async {
    for (final id in [..._videos.keys]) {
      await dispose(id);
    }
  }

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    _videos[_next] = _MpvVideo(_mpv, Uri.parse(options.dataSource.uri!).toFilePath());
    return _next++;
  }

  @override
  Future<void> dispose(int playerId) async => await _videos.remove(playerId)?.close();
  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => _videos[playerId]!.events.stream;
  @override
  Future<void> play(int playerId) async => _videos[playerId]?.set('pause', 'no');
  @override
  Future<void> pause(int playerId) async => _videos[playerId]?.set('pause', 'yes');
  @override
  Future<void> setVolume(int playerId, double volume) async => _videos[playerId]?.set('volume', '${volume * 100}');
  @override
  Future<void> setLooping(int playerId, bool looping) async => _videos[playerId]?.set('loop-file', looping ? 'inf' : 'no');
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async => _videos[playerId]?.set('speed', '$speed');
  @override
  Future<void> seekTo(int playerId, Duration position) async => _videos[playerId]?.seek(position);
  @override
  Future<Duration> getPosition(int playerId) async => _videos[playerId]?.position ?? Duration.zero;
  @override
  Widget buildViewWithOptions(VideoViewOptions options) {
    final video = _videos[options.playerId]!;
    return ValueListenableBuilder(
      valueListenable: video.image,
      builder: (context, image, _) => RotatedBox(quarterTurns: video.turns, child: RawImage(image: image, fit: BoxFit.fill, filterQuality: FilterQuality.medium)),
    );
  }
}

class _MpvVideo {
  _MpvVideo(this.mpv, String path) {
    // libmpv refuses to start when numbers are written with commas, as GTK sets it up in some languages.
    if (Platform.isLinux) using((a) => DynamicLibrary.process().lookupFunction<Pointer<Void> Function(Int32, Pointer<Utf8>), Pointer<Void> Function(int, Pointer<Utf8>)>('setlocale')(1, 'C'.toNativeUtf8(allocator: a)));
    player = mpv.create();
    if (player == nullptr) throw PlatformException(code: 'mpv', message: 'Cannot start the video player');
    const {
      'vo': 'libmpv', 'hwdec': 'no', 'pause': 'yes', 'idle': 'yes', 'keep-open': 'yes', 'hr-seek': 'yes', 'sws-fast': 'yes', 'sws-scaler': 'fast-bilinear', 'audio-client-name': 'git-slop',
      // Only the given file: not a playlist, whatever it claims to be, and nothing lying next to it.
      'demuxer': 'lavf', 'sub-auto': 'no', 'audio-file-auto': 'no', 'cover-art-auto': 'no', 'sid': 'no', 'audio-display': 'no',
    }.forEach((name, value) => using((a) {
      final result = mpv.option(player, name.toNativeUtf8(allocator: a), value.toNativeUtf8(allocator: a));
      assert(result >= 0, 'libmpv refused $name=$value');
    }));
    wakeup = NativeCallable<_NativeCall>.listener((Pointer<Void> _) => _handleEvents());
    frame = NativeCallable<_NativeCall>.listener((Pointer<Void> _) => _draw());
    if (mpv.initialize(player) < 0) throw PlatformException(code: 'mpv', message: 'Cannot start the video player');
    using((a) {
      final params = a<_Param>(2), out = a<Pointer<Void>>();
      params[0]
        ..type = 1 // API type
        ..data = 'sw'.toNativeUtf8(allocator: a).cast();
      params[1].type = 0;
      if (mpv.renderCreate(out, player, params) < 0) throw PlatformException(code: 'mpv', message: 'Cannot show videos');
      renderer = out.value;
      const {'pause': _string, 'eof-reached': _string, 'time-pos': _double}.forEach((name, format) => mpv.observe(player, 0, name.toNativeUtf8(allocator: a), format));
    });
    mpv.onFrame(renderer, frame.nativeFunction, nullptr);
    mpv.onWakeup(player, wakeup.nativeFunction, nullptr);
    _command(['loadfile', path]);
  }

  final _Mpv mpv;
  late final Pointer<Void> player;
  Pointer<Void> renderer = nullptr;
  late final NativeCallable<_NativeCall> wakeup, frame;
  final events = StreamController<VideoEvent>();
  final image = ValueNotifier<ui.Image?>(null);
  Pointer<Uint8> pixels = nullptr;
  int width = 0, height = 0, stride = 0, turns = 0;
  bool ready = false, drawing = false, stale = false, closed = false;

  static const _string = 1, _double = 5;
  void set(String name, String value) => using((a) {
    final text = a<Pointer<Utf8>>()..value = value.toNativeUtf8(allocator: a);
    mpv.set(player, 0, name.toNativeUtf8(allocator: a), _string, text.cast());
  });

  void _command(List<String> words) => using((a) {
    final list = a<Pointer<Utf8>>(words.length + 1);
    for (final (i, word) in words.indexed) {
      list[i] = word.toNativeUtf8(allocator: a);
    }
    list[words.length] = nullptr;
    mpv.command(player, 0, list);
  });

  static Duration _time(double seconds) => Duration(microseconds: (seconds * 1e6).round());
  void seek(Duration to) => _command(['seek', '${to.inMicroseconds / 1e6}', 'absolute']);

  void _handleEvents() {
    while (!closed) {
      final event = mpv.waitEvent(player, 0).ref;
      switch (event.id) {
        case 0:
          return;
        case 7 when event.data.cast<Int32>().value == 4: // the file ended with an error
          events.addError(PlatformException(code: 'mpv', message: 'Cannot play this video'));
        case 21 when !ready: // playback can start, so ask for what is needed to show it
          using((a) {
            for (final name in _facts) {
              mpv.get(player, 0, name.toNativeUtf8(allocator: a), _double);
            }
          });
        case 3 when !ready: // the answers, in that order
          found.add(event.error < 0 ? 0 : event.data.cast<_Property>().ref.data.cast<Double>().value);
          if (found.length == _facts.length) _start();
        case 22: // a property changed
          final property = event.data.cast<_Property>().ref;
          final value = switch (property.format) {
            _string => property.data.cast<Pointer<Utf8>>().value.toDartString(),
            _double => property.data.cast<Double>().value,
            _ => null, // not known right now
          };
          switch (property.name.toDartString()) {
            case 'time-pos' when value is double:
              position = _time(value);
            case 'pause' when ready:
              events.add(VideoEvent(eventType: VideoEventType.isPlayingStateUpdate, isPlaying: value == 'no'));
            case 'eof-reached' when ready && value == 'yes':
              events.add(VideoEvent(eventType: VideoEventType.completed));
          }
      }
    }
  }

  static const _facts = ['video-out-params/dw', 'video-out-params/dh', 'video-out-params/rotate', 'duration'];
  final found = <double>[];
  Duration position = Duration.zero;

  void _start() {
    ready = true;
    final [w, h, rotate, duration] = found;
    turns = rotate ~/ 90; // phones film upright videos sideways
    if (w > 0 && h > 0) {
      // ponytail: frames are drawn on the UI thread, so large videos are shown in 1280 pixels. Use a texture if that is not enough.
      final scale = math.min(1, 1280 / math.max(w, h));
      width = math.max(1, (w * scale).round());
      height = math.max(1, (h * scale).round());
      stride = (width * 4 + 63) & ~63; // what libmpv asks for
      pixels = calloc<Uint8>(stride * height);
    }
    events.add(VideoEvent(eventType: VideoEventType.initialized, duration: _time(duration), size: turns.isOdd ? Size(h, w) : Size(w, h)));
    _draw(always: true);
  }

  Future<void> drawn = Future.value();

  void _draw({bool always = false}) {
    if (closed) return;
    final isNew = mpv.renderUpdate(renderer) & 1 != 0;
    if (!isNew && !always || pixels == nullptr) return;
    if (drawing) {
      stale = true;
      return;
    }
    drawing = true;
    drawn = _paint();
  }

  Future<void> _paint() async {
    do {
      stale = false;
      using((a) {
        final params = a<_Param>(6), size = a<Int32>(2), rowBytes = a<UintPtr>(), wait = a<Int32>();
        size[0] = width;
        size[1] = height;
        rowBytes.value = stride;
        for (final (i, (type, data)) in <(int, Pointer)>[(17, size), (18, 'rgba'.toNativeUtf8(allocator: a)), (19, rowBytes), (20, pixels), (12, wait), (0, nullptr)].indexed) {
          params[i]
            ..type = type
            ..data = data.cast();
        }
        mpv.render(renderer, params);
      });
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(pixels.asTypedList(stride * height), width, height, ui.PixelFormat.rgba8888, done.complete, rowBytes: stride);
      final next = await done.future;
      if (closed) return next.dispose();
      final last = image.value;
      image.value = next;
      last?.dispose();
    } while (stale);
    drawing = false;
  }

  Future<void> close() async {
    closed = true;
    final last = image.value;
    image.value = null;
    last?.dispose();
    mpv.onFrame(renderer, nullptr, nullptr);
    mpv.onWakeup(player, nullptr, nullptr);
    // Waits for libmpv's own threads, so not on this one.
    final (path, rendererAt, playerAt) = (mpv.path, renderer.address, player.address);
    await Isolate.run(() {
      final mpv = _Mpv(path);
      mpv.renderFree(Pointer.fromAddress(rendererAt));
      mpv.destroy(Pointer.fromAddress(playerAt));
    });
    wakeup.close();
    frame.close();
    await drawn;
    calloc.free(pixels);
    unawaited(events.close());
  }
}
