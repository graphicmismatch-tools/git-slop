import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:vector_math/vector_math.dart' hide Triangle;

import 'models.dart';

typedef MeshMaterial = ({int color, Uint8List? image, bool cutout});

/// Triangles to draw, with nothing shared between them: 9 position, 9 normal and 6 texture values each.
class Mesh {
  Mesh(this.positions, this.normals, this.uvs, this.material, this.materials);
  final Float32List positions, normals, uvs;
  final Uint16List material;
  final List<MeshMaterial> materials;
  int get triangles => material.length;

  /// Middle and size, to fit any model in view.
  late final (double, double, double, double) sphere = () {
    final low = Vector3.all(double.infinity), high = Vector3.all(double.negativeInfinity), v = Vector3.zero();
    for (var i = 0; i < positions.length; i += 3) {
      v.setValues(positions[i], positions[i + 1], positions[i + 2]);
      Vector3.min(low, v, low);
      Vector3.max(high, v, high);
    }
    final middle = (low + high) * .5;
    return (middle.x, middle.y, middle.z, math.max((high - low).length / 2, 1e-9));
  }();
}

const _maxTriangles = 1000000;
const _plain = (color: 0xffc8ccd4, image: null, cutout: false);

class _Builder {
  final _positions = <double>[], _normals = <double>[], _uvs = <double>[];
  final _material = <int>[];
  final materials = <MeshMaterial>[_plain];

  void add(List<Vector3> at, List<Vector3?> normals, List<Vector2?> uvs, int material) {
    if (_material.length >= _maxTriangles) throw const GitError('Model has too many triangles to preview');
    if (at.any((v) => !v.storage.every((x) => x.isFinite))) return;
    final flat = (at[1] - at[0]).cross(at[2] - at[0])..normalize();
    for (var i = 0; i < 3; i++) {
      _positions.addAll(at[i].storage);
      _normals.addAll((normals[i] ?? flat).storage);
      _uvs.addAll(uvs[i]?.storage ?? const [0, 0]);
    }
    _material.add(material);
  }

  Mesh build() {
    if (_material.isEmpty) throw const GitError('Nothing to show: the model has no triangles');
    return Mesh(Float32List.fromList(_positions), Float32List.fromList(_normals), Float32List.fromList(_uvs), Uint16List.fromList(_material), materials);
  }
}

/// Reads a GLB, glTF, OBJ or STL file. [read] fetches files it refers to, by path relative to the repository.
// ponytail: no animation, skinning, vertex colors or compressed glTF. A real engine if previews need them.
Mesh parseMesh(String path, Uint8List bytes, Uint8List? Function(String path) read) {
  Uint8List? near(String uri) {
    final file = p.posix.normalize(p.posix.join(p.posix.dirname(path), uri.replaceAll(r'\', '/')));
    return file.startsWith('..') || p.posix.isAbsolute(file) ? null : read(file);
  }

  try {
    return switch (p.extension(path).toLowerCase()) {
      '.stl' => _stl(bytes),
      '.obj' => _obj(utf8.decode(bytes, allowMalformed: true), near),
      _ => _gltf(bytes, near),
    };
  } on GitError {
    rethrow;
  } catch (_) {
    throw const GitError('Cannot read this model: it is damaged or not what its name says'); // bad offsets, bad JSON and so on
  }
}

Mesh _stl(Uint8List bytes) {
  final out = _Builder(), data = ByteData.sublistView(bytes);
  // STL has z pointing up.
  void add(List<Vector3> v) => out.add([for (final a in v) Vector3(a.x, a.z, -a.y)], const [null, null, null], const [null, null, null], 0);
  if (bytes.length >= 84 && bytes.length == 84 + 50 * data.getUint32(80, Endian.little)) {
    double f(int at) => data.getFloat32(at, Endian.little);
    for (var i = 96; i < bytes.length; i += 50) {
      add([for (var c = i; c < i + 36; c += 12) Vector3(f(c), f(c + 4), f(c + 8))]);
    }
  } else {
    var corners = <Vector3>[];
    for (final line in const LineSplitter().convert(utf8.decode(bytes, allowMalformed: true))) {
      final w = line.trim().split(RegExp(r'\s+'));
      if (w.first.toLowerCase() != 'vertex') continue;
      corners.add(Vector3(double.parse(w[1]), double.parse(w[2]), double.parse(w[3])));
      if (corners.length == 3) {
        add(corners);
        corners = [];
      }
    }
  }
  return out.build();
}

int _color(num r, num g, num b) {
  int c(num v) => (v.clamp(0, 1) * 255).round();
  return 0xff000000 | c(r) << 16 | c(g) << 8 | c(b);
}

Mesh _obj(String text, Uint8List? Function(String) near) {
  final out = _Builder(), v = <Vector3>[], vn = <Vector3>[], vt = <Vector2>[];
  final names = <String, int>{};
  var material = 0;
  Iterable<(String, List<String>)> lines(String s) => const LineSplitter().convert(s.replaceAll(RegExp(r'\\\r?\n'), ' ')).map((l) {
    final w = l.trim().split(RegExp(r'\s+'));
    return (w.first, w.sublist(1));
  });
  for (final (word, args) in lines(text)) {
    double n(int i) => double.parse(args[i]);
    switch (word) {
      case 'v':
        v.add(Vector3(n(0), n(1), n(2)));
      case 'vn':
        vn.add(Vector3(n(0), n(1), n(2)));
      case 'vt':
        vt.add(Vector2(n(0), 1 - (args.length > 1 ? n(1) : 0)));
      case 'usemtl':
        material = names[args.join(' ')] ?? 0;
      case 'mtllib':
        final library = near(args.join(' '));
        if (library == null) continue;
        for (final (key, values) in lines(utf8.decode(library, allowMalformed: true))) {
          if (key == 'newmtl') {
            names[values.join(' ')] = out.materials.length;
            out.materials.add(_plain);
          } else if (out.materials.length > 1) {
            final m = out.materials.last;
            if (key == 'Kd') out.materials.last = (color: _color(double.parse(values[0]), double.parse(values[1]), double.parse(values[2])), image: m.image, cutout: false);
            // Options come before the file name. Names with spaces are rare enough.
            if (key == 'map_Kd') out.materials.last = (color: m.color, image: near(values.last), cutout: false);
          }
        }
      case 'f':
        T? at<T>(List<T> list, String corner, int part) {
          final i = int.tryParse(corner.split('/').elementAtOrNull(part) ?? '');
          return i == null ? null : list[i < 0 ? list.length + i : i - 1];
        }

        for (var i = 2; i < args.length; i++) {
          final c = [args[0], args[i - 1], args[i]];
          out.add([for (final x in c) at(v, x, 0)!], [for (final x in c) at(vn, x, 2)], [for (final x in c) at(vt, x, 1)], material);
        }
    }
  }
  return out.build();
}

Mesh _gltf(Uint8List bytes, Uint8List? Function(String) near) {
  Uint8List? chunk;
  var json = bytes;
  final data = ByteData.sublistView(bytes);
  if (bytes.length > 20 && data.getUint32(0, Endian.little) == 0x46546c67) {
    for (var at = 12; at + 8 <= bytes.length;) {
      final size = data.getUint32(at, Endian.little), type = data.getUint32(at + 4, Endian.little);
      final body = Uint8List.sublistView(bytes, at + 8, at + 8 + size);
      if (type == 0x4e4f534a) json = body;
      if (type == 0x004e4942) chunk ??= body;
      at += 8 + size;
    }
  }
  final doc = jsonDecode(utf8.decode(json)) as Map<String, dynamic>;
  final needs = [...?doc['extensionsRequired'] as List?].where((e) => '$e'.contains('compression') || '$e'.contains('basisu'));
  if (needs.isNotEmpty) throw GitError('Cannot preview models that use ${needs.join(' or ')}');
  List<Map<String, dynamic>> all(String key) => [...?doc[key] as List?].cast();

  Uint8List load(String uri) =>
      (uri.startsWith('data:') ? UriData.parse(uri).contentAsBytes() : near(Uri.decodeComponent(uri))) ?? (throw GitError('Cannot preview: $uri is missing'));
  final buffers = [for (final b in all('buffers')) b['uri'] == null ? chunk! : load(b['uri'] as String)];
  final views = all('bufferViews'), accessors = all('accessors'), meshes = all('meshes'), nodes = all('nodes'), images = all('images');
  Uint8List view(int i) {
    final start = views[i]['byteOffset'] as int? ?? 0;
    return Uint8List.sublistView(buffers[views[i]['buffer'] as int], start, start + (views[i]['byteLength'] as int));
  }

  List<double> numbers(int i, int width) {
    final a = accessors[i], count = a['count'] as int;
    if (count > _maxTriangles * 3) throw const GitError('Model has too many triangles to preview');
    if (a['bufferView'] == null) return Float64List(count * width);
    final type = a['componentType'] as int, d = ByteData.sublistView(view(a['bufferView'] as int));
    final size = switch (type) { 5120 || 5121 => 1, 5122 || 5123 => 2, _ => 4 };
    final stride = views[a['bufferView'] as int]['byteStride'] as int? ?? size * width, from = a['byteOffset'] as int? ?? 0;
    final scale = a['normalized'] != true ? 1.0 : switch (type) { 5120 => 1 / 127, 5121 => 1 / 255, 5122 => 1 / 32767, _ => 1 / 65535 };
    final out = Float64List(count * width);
    for (var k = 0; k < out.length; k++) {
      final at = from + k ~/ width * stride + k % width * size;
      out[k] = scale *
          switch (type) {
            5120 => d.getInt8(at),
            5121 => d.getUint8(at),
            5122 => d.getInt16(at, Endian.little),
            5123 => d.getUint16(at, Endian.little),
            5125 => d.getUint32(at, Endian.little),
            _ => d.getFloat32(at, Endian.little),
          };
    }
    return out;
  }

  final out = _Builder(), textures = all('textures');
  for (final m in all('materials')) {
    final pbr = m['pbrMetallicRoughness'] as Map<String, dynamic>? ?? const {};
    final f = [...?pbr['baseColorFactor'] as List?].cast<num>();
    double srgb(int i) => math.pow(f.isEmpty ? 0.8 : f[i], 1 / 2.2).toDouble(); // glTF colors are linear
    final texture = (pbr['baseColorTexture'] as Map?)?['index'] as int?;
    final source = texture == null ? null : textures[texture]['source'] as int?;
    final image = source == null ? null : images[source];
    out.materials.add((
      color: f.isEmpty && image != null ? 0xffffffff : _color(srgb(0), srgb(1), srgb(2)),
      image: image == null
          ? null
          : image['uri'] == null
          ? view(image['bufferView'] as int)
          : load(image['uri'] as String),
      cutout: (m['alphaMode'] ?? 'OPAQUE') != 'OPAQUE',
    ));
  }

  void draw(Map<String, dynamic> mesh, Matrix4 place) {
    final turn = Matrix3.zero()..copyNormalMatrix(place);
    for (final part in (mesh['primitives'] as List).cast<Map<String, dynamic>>()) {
      final mode = part['mode'] as int? ?? 4, attributes = part['attributes'] as Map<String, dynamic>;
      if (mode < 4 || attributes['POSITION'] == null) continue; // points and lines
      List<double>? of(String name, int width) => attributes[name] == null ? null : numbers(attributes[name] as int, width);
      final at = of('POSITION', 3)!, normals = of('NORMAL', 3), uvs = of('TEXCOORD_0', 2);
      final index = part['indices'] == null ? null : numbers(part['indices'] as int, 1);
      final count = index?.length ?? at.length ~/ 3;
      for (var i = 0; mode == 4 ? i + 2 < count : i < count - 2; i += mode == 4 ? 3 : 1) {
        final corners = switch (mode) {
          5 => [i, i + 1 + i % 2, i + 2 - i % 2], // strip
          6 => [0, i + 1, i + 2], // fan
          _ => [i, i + 1, i + 2],
        }.map((c) => index == null ? c : index[c].toInt()).toList();
        out.add(
          [for (final c in corners) place.transform3(Vector3(at[c * 3], at[c * 3 + 1], at[c * 3 + 2]))],
          [for (final c in corners) normals == null ? null : (turn.transform(Vector3(normals[c * 3], normals[c * 3 + 1], normals[c * 3 + 2]))..normalize())],
          [for (final c in corners) uvs == null ? null : Vector2(uvs[c * 2], uvs[c * 2 + 1])],
          part['material'] == null ? 0 : 1 + (part['material'] as int),
        );
      }
    }
  }

  final seen = <int>{};
  void visit(int i, Matrix4 parent) {
    if (!seen.add(i)) return; // a tree has no loops, but a broken file might
    final node = nodes[i];
    List<double>? list(String key) => (node[key] as List?)?.map((e) => (e as num).toDouble()).toList();
    final t = list('translation') ?? const [0, 0, 0], r = list('rotation') ?? const [0, 0, 0, 1], s = list('scale') ?? const [1, 1, 1];
    final matrix = list('matrix');
    final local = matrix != null
        ? Matrix4.fromList(matrix)
        : Matrix4.compose(Vector3(t[0], t[1], t[2]), Quaternion(r[0], r[1], r[2], r[3]), Vector3(s[0], s[1], s[2]));
    final place = parent * local as Matrix4;
    // Skinned meshes ignore where their node is.
    if (node['mesh'] != null) draw(meshes[node['mesh'] as int], node['skin'] == null ? place : Matrix4.identity());
    for (final child in [...?node['children'] as List?].cast<int>()) {
      visit(child, place);
    }
  }

  final scenes = all('scenes');
  final roots = scenes.isEmpty ? [for (var i = 0; i < nodes.length; i++) i] : [...?scenes[doc['scene'] as int? ?? 0]['nodes'] as List?].cast<int>();
  for (final root in roots) {
    visit(root, Matrix4.identity());
  }
  return out.build();
}

typedef MeshTexture = ({int width, int height, Uint32List pixels});

/// Draws the mesh into RGBA pixels, transparent where there is nothing. [textures] match [Mesh.materials].
// ponytail: on the processor, which is plenty for a preview and works the same everywhere.
Uint32List renderMesh(Mesh mesh, List<MeshTexture?> textures, int width, int height, {double yaw = 0, double pitch = 0, double zoom = 1}) {
  final out = Uint32List(width * height), depth = Float32List(width * height)..fillRange(0, width * height, double.negativeInfinity);
  final (cx, cy, cz, radius) = mesh.sphere;
  final scale = math.min(width, height) / 2 * .95 / radius * zoom;
  final siny = math.sin(yaw), cosy = math.cos(yaw), sinp = math.sin(pitch), cosp = math.cos(pitch);
  final x = Float64List(3), y = Float64List(3), z = Float64List(3), light = Float64List(3);
  final at = mesh.positions, normals = mesh.normals, uvs = mesh.uvs;
  for (var t = 0; t < mesh.triangles; t++) {
    for (var i = 0; i < 3; i++) {
      final k = t * 9 + i * 3;
      final px = at[k] - cx, py = at[k + 1] - cy, pz = at[k + 2] - cz, back = cosy * pz - siny * px;
      x[i] = width / 2 + (cosy * px + siny * pz) * scale - .5;
      y[i] = height / 2 - (cosp * py - sinp * back) * scale - .5;
      z[i] = sinp * py + cosp * back;
      final nx = normals[k], ny = normals[k + 1], nz = normals[k + 2], nb = cosy * nz - siny * nx;
      final lit = .3 * (cosy * nx + siny * nz) + .5 * (cosp * ny - sinp * nb) + .81 * (sinp * ny + cosp * nb);
      light[i] = .3 + .35 * (1 + (sinp * ny + cosp * nb < 0 ? -lit : lit)); // both sides are lit
    }
    final area = (x[1] - x[0]) * (y[2] - y[0]) - (y[1] - y[0]) * (x[2] - x[0]);
    if (area.abs() < 1e-9) continue;
    final top = math.max(0, math.min(y[0], math.min(y[1], y[2])).ceil()), bottom = math.min(height - 1, math.max(y[0], math.max(y[1], y[2])).floor());
    if (top > bottom) continue;
    // How much of corners 1 and 2 is in a pixel, which changes evenly along a row and from row to row.
    final bx = (y[2] - y[0]) / area, by = -(x[2] - x[0]) / area, ax = -(y[1] - y[0]) / area, ay = (x[1] - x[0]) / area;
    final material = mesh.materials[mesh.material[t]], texture = textures[mesh.material[t]];
    final r = material.color >> 16 & 255, g = material.color >> 8 & 255, b = material.color & 255, uv = t * 6;
    for (var row = top; row <= bottom; row++) {
      final b0 = (0 - x[0]) * bx + (row - y[0]) * by, a0 = (0 - x[0]) * ax + (row - y[0]) * ay;
      var from = 0.0, to = width - 1.0;
      for (final (slope, start) in [(bx, b0), (ax, a0), (-bx - ax, 1 - b0 - a0)]) {
        if (slope > 0) {
          from = math.max(from, (-start - 1e-6) / slope);
        } else if (slope < 0) {
          to = math.min(to, (-start - 1e-6) / slope);
        } else if (start < 0) {
          to = -1;
        }
      }
      if (from > to) continue;
      for (var col = from.ceil(), end = to.floor(); col <= end; col++) {
        final w1 = b0 + col * bx, w2 = a0 + col * ax, w0 = 1 - w1 - w2, pixel = row * width + col;
        final near = w0 * z[0] + w1 * z[1] + w2 * z[2];
        if (near <= depth[pixel]) continue;
        final shade = w0 * light[0] + w1 * light[1] + w2 * light[2];
        var pr = r, pg = g, pb = b;
        if (texture != null) {
          final u = w0 * uvs[uv] + w1 * uvs[uv + 2] + w2 * uvs[uv + 4], v = w0 * uvs[uv + 1] + w1 * uvs[uv + 3] + w2 * uvs[uv + 5];
          final tx = ((u - u.floorToDouble()) * texture.width).toInt(), ty = ((v - v.floorToDouble()) * texture.height).toInt();
          final c = texture.pixels[math.min(ty, texture.height - 1) * texture.width + math.min(tx, texture.width - 1)];
          if (material.cutout && c >>> 24 < 128) continue;
          pr = pr * (c & 255) ~/ 255;
          pg = pg * (c >> 8 & 255) ~/ 255;
          pb = pb * (c >> 16 & 255) ~/ 255;
        }
        depth[pixel] = near;
        out[pixel] = 0xff000000 | (pb * shade).toInt().clamp(0, 255) << 16 | (pg * shade).toInt().clamp(0, 255) << 8 | (pr * shade).toInt().clamp(0, 255);
      }
    }
  }
  return out;
}
