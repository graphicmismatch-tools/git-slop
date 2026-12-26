import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:git_slop/git/mesh.dart';
import 'package:git_slop/git/models.dart';
import 'package:git_slop/git/native.dart';
import 'package:git_slop/git/repo.dart';
import 'package:git_slop/ui/mpv.dart';
import 'package:git_slop/ui/preview.dart';
import 'package:git_slop/ui/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart' show VideoPlayerPlatform;

final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==');
Uint8List text(String s) => utf8.encode(s);
Uint8List? nothing(String _) => null;

/// Two triangles facing the viewer: a small red one in front of a large blue one.
Map<String, dynamic> gltf(String uri) => {
  'buffers': [{'uri': uri, 'byteLength': 72}],
  'bufferViews': [{'buffer': 0, 'byteLength': 72}],
  'accessors': [
    {'bufferView': 0, 'componentType': 5126, 'count': 3, 'type': 'VEC3'},
    {'bufferView': 0, 'byteOffset': 36, 'componentType': 5126, 'count': 3, 'type': 'VEC3'},
  ],
  'materials': [
    {'pbrMetallicRoughness': {'baseColorFactor': [1, 0, 0, 1]}},
    {'pbrMetallicRoughness': {'baseColorFactor': [0, 0, 1, 1]}},
  ],
  'meshes': [
    {'primitives': [{'attributes': {'POSITION': 0}, 'material': 0}]},
    {'primitives': [{'attributes': {'POSITION': 1}, 'material': 1}]},
  ],
  'nodes': [
    {'mesh': 0, 'translation': [0, 0, 1], 'children': [1]},
    {'mesh': 1, 'translation': [0, 0, -2]},
  ],
  'scenes': [{'nodes': [0]}],
};
final points = Float32List.fromList([-1, -1, 0, 1, -1, 0, 0, 1, 0, -4, -4, 0, 4, -4, 0, 0, 4, 0]).buffer.asUint8List();

void main() {
  test('models: every format, depth and broken files', () {
    final mesh = parseMesh('a/m.gltf', text(jsonEncode(gltf('p%20q.bin'))), (path) => path == 'a/p q.bin' ? points : null);
    expect(mesh.triangles, 2);
    List<int> middle(double yaw) {
      final c = renderMesh(mesh, List.filled(3, null), 101, 101, yaw: yaw)[50 * 101 + 50];
      return [c & 255, c >> 16 & 255];
    }

    expect(middle(0)[0], greaterThan(150)); // red in front
    expect(middle(0)[1], 0);
    expect(middle(math.pi)[1], greaterThan(60)); // and hidden from behind
    expect(middle(math.pi)[0], 0);
    expect(renderMesh(mesh, List.filled(3, null), 101, 101).first, 0);

    // The same as GLB
    final json = text(jsonEncode(gltf('')..['buffers'] = [{'byteLength': 72}]).padRight(1200));
    final glb = BytesBuilder()
      ..add(Uint32List.fromList([0x46546c67, 2, 12 + 8 + json.length + 8 + 72, json.length, 0x4e4f534a]).buffer.asUint8List())
      ..add(json)
      ..add(Uint32List.fromList([72, 0x004e4942]).buffer.asUint8List())
      ..add(points);
    expect(parseMesh('m.glb', glb.toBytes(), nothing).positions, mesh.positions);

    final obj = parseMesh('x/m.obj', text('mtllib m.mtl\nv 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\nvt 0 0\nusemtl red\nf 1/1 2/1 3/1 -1/1\n'), (path) => path == 'x/m.mtl' ? text('newmtl red\nKd 1 0 0\n') : null);
    expect(obj.triangles, 2);
    expect(obj.materials[obj.material.first].color, 0xffff0000);

    final ascii = parseMesh('m.stl', text('solid a\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid'), nothing);
    final binary = ByteData(134)..setUint32(80, 1, Endian.little)..setFloat32(108, 1, Endian.little)..setFloat32(124, 1, Endian.little);
    expect(parseMesh('m.stl', binary.buffer.asUint8List(), nothing).positions, ascii.positions);

    for (final (name, bytes) in [('m.glb', glb.toBytes().sublist(0, 900)), ('m.gltf', text('{')), ('m.obj', text('v 0 0 0\nf 1 2 3')), ('m.stl', Uint8List(0)), ('m.gltf', text(jsonEncode(gltf('../../etc/x'))))]) {
      expect(() => parseMesh(name, bytes, (path) => fail('read $path')), throwsA(isA<GitError>()), reason: name);
    }
  });

  test('only videos reach the video player', () {
    for (final s in ['\x00\x00\x00\x20ftypisom', '\x1a\x45\xdf\xa3', 'RIFF\x00\x00\x00\x00AVI ', 'OggS', '\x00\x00\x01\xba', 'G${'x' * 187}G']) {
      expect(looksLikeVideo(latin1.encode(s)), isTrue, reason: s);
    }
    for (final s in ['', '#EXTM3U\nhttp://127.0.0.1/a.ts', '[playlist]\nFile1=http://a', '# mpv EDL v0\n/etc/x', '<?xml version="1.0"?><MPD/>', 'ffconcat version 1.0', 'RIFF\x00\x00\x00\x00WAVE']) {
      expect(looksLikeVideo(latin1.encode(s)), isFalse, reason: s);
    }
  });

  // Android and macOS play videos themselves.
  final library = {'linux': 'linux/libmpv/libmpv.so.2', 'windows': 'windows/libmpv/libmpv-2.dll'}[Platform.operatingSystem];
  testWidgets('videos play, damaged ones say so', skip: library == null, (tester) async {
    VideoPlayerPlatform.instance = MpvPlayer(File(library!).absolute.path);
    await tester.runAsync(() async {
      // Half red, half blue, a second long and stored sideways
      final video = VideoPlayerController.file(File('test/clip.mp4').absolute);
      await video.initialize();
      expect(video.value.size, const Size(32, 64));
      expect(video.value.duration, const Duration(seconds: 1));
      await tester.pumpWidget(Directionality(textDirection: TextDirection.ltr, child: VideoPlayer(video)));
      Uint8List? pixels;
      for (var i = 0; i < 100 && pixels == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        pixels = (await tester.widgetList<RawImage>(find.byType(RawImage)).firstOrNull?.image?.toByteData())?.buffer.asUint8List();
      }
      expect(tester.widget<RotatedBox>(find.byType(RotatedBox)).quarterTurns, 3);
      final left = pixels!.sublist((16 * 64 + 8) * 4), right = pixels.sublist((16 * 64 + 56) * 4);
      expect([left[0] > 200, left[2] < 50, left[3], right[0] < 50, right[2] > 200, right[3]], [true, true, 255, true, true, 255]);
      await video.setVolume(0);
      await video.play();
      for (var i = 0; i < 150 && !video.value.isCompleted; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(video.value.isCompleted, isTrue);
      expect(video.value.isPlaying, isFalse);
      await tester.pumpWidget(const SizedBox());
      await video.dispose();

      final temp = Directory.systemTemp.createTempSync('git-slop-clip');
      addTearDown(() => temp.deleteSync(recursive: true));
      final bytes = File('test/clip.mp4').readAsBytesSync();
      final cut = File('${temp.path}/cut.mp4')..writeAsBytesSync(bytes.sublist(0, bytes.length ~/ 2));
      final damaged = VideoPlayerController.file(cut);
      await expectLater(damaged.initialize(), throwsA(isA<PlatformException>()));
      await damaged.dispose();
    });
  });

  test('versions of a file, from the folder, the index, history and LFS', () {
    final root = Directory.systemTemp.createTempSync('git-slop-preview');
    addTearDown(() => root.deleteSync(recursive: true));
    setNativeHome(root.path);
    File('${root.path}/.gitconfig').writeAsStringSync('[user]\n\tname = Me\n\temail = me@test\n');
    final dir = Git.init('${root.path}/r');
    void write(String name, List<int> bytes) => File('$dir/$name').writeAsBytesSync(bytes);
    write('a.png', png);
    write('v.mp4', [1, 2, 3]);
    write('m.gltf', text(jsonEncode(gltf('p.bin'))));
    write('p.bin', points);
    write('.gitattributes', text('*.webm filter=lfs diff=lfs merge=lfs -text\n'));
    write('big.webm', [4, 5, 6]);
    Git(dir).commit('one', everything: true);
    write('a.png', [...png, 0]);
    write('v.mp4', [1, 2, 3, 4]);

    var v = Git(dir).preview(DiffSource.unstaged, 'a.png');
    expect(v.before!.bytes, png);
    expect(v.after!.size, png.length + 1);
    v = Git(dir).preview(DiffSource.staged, 'a.png');
    expect(v.before!.key, v.after!.key);
    v = Git(dir).preview(DiffSource.unstaged, 'v.mp4');
    expect(v.before!.bytes, [1, 2, 3]);
    expect(File(v.after!.path!).readAsBytesSync(), [1, 2, 3, 4]);

    final sha = Git(dir).snapshot().headSha!;
    v = Git(dir).preview(DiffSource.commit, 'm.gltf', sha: sha);
    expect(v.before, isNull);
    expect(v.after!.mesh!.triangles, 2);
    v = Git(dir).preview(DiffSource.commit, 'big.webm', sha: sha);
    expect(File(v.after!.path!).readAsBytesSync(), [4, 5, 6]);
    File(v.after!.path!).deleteSync();
    expect(Git(dir).preview(DiffSource.commit, 'big.webm', sha: sha).after!.note, contains('not been downloaded'));
    File('$dir/a.png').deleteSync();
    expect(Git(dir).preview(DiffSource.unstaged, 'a.png').after, isNull);
  });

  testWidgets('images and models are shown, damaged images say so', (tester) async {
    Future<void> show(PreviewKind kind, Preview? before, Preview after, {bool svg = false}) => tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(theme: slopTheme(Brightness.light), home: Scaffold(body: PreviewView(kind, (before: before, after: after), svg: svg))));
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
    });
    await show(PreviewKind.image, Preview('a', 1, bytes: png), Preview('b', 1, bytes: png));
    expect(find.textContaining('Before'), findsOneWidget);
    expect(find.textContaining('After'), findsOneWidget);
    expect(tester.widgetList<RawImage>(find.byType(RawImage)).every((i) => i.image != null), isTrue);
    await show(PreviewKind.image, null, Preview('c', 1, bytes: text('no')));
    expect(find.textContaining('Cannot show this image'), findsOneWidget);
    await show(PreviewKind.image, null, Preview('d', 1, bytes: text('<svg')), svg: true);
    expect(find.textContaining('Cannot show this image'), findsOneWidget);

    expect(imageCache.currentSize, 0); // closed pictures are not kept

    final mesh = parseMesh('m.gltf', text(jsonEncode(gltf('data:application/octet-stream;base64,${base64Encode(points)}'))), nothing);
    await show(PreviewKind.model, null, Preview('e', 1, mesh: mesh));
    expect(find.byType(RawImage), findsOneWidget);
    await tester.drag(find.byType(RawImage), const Offset(40, 10));
    await tester.pump(const Duration(seconds: 1)); // the wait for a second tap
    await show(PreviewKind.model, null, const Preview('f', 1, note: 'why'));
    expect(find.text('why'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
