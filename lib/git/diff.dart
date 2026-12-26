import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:git2dart/git2dart.dart' show Blob;
import 'package:git2dart_binaries/git2dart_binaries.dart';

import 'models.dart';

const _maxBytes = 2000000;
const _maxLines = 20000;

void _check(int code) {
  if (code < 0) throw libgit2Runtime.bindings.getLastError() ?? const GitError('Could not compare the files');
}

typedef _Line = ({int origin, int oldNo, int newNo});
typedef _Hunk = ({int oldStart, int oldLines, int newStart, int newLines, List<_Line> lines});

/// Calls libgit2 directly: git2dart's `Patch.fromBuffers` frees the buffers while the patch still needs
/// them, and decodes every line as UTF-8. Only positions are read here, so any encoding works.
List<_Hunk> _hunks(Uint8List a, Uint8List b, int context) => using((arena) {
  final git = libgit2Runtime.bindings;
  Pointer<Void> copy(Uint8List bytes) {
    final out = arena<Uint8>(bytes.length + 1);
    out.asTypedList(bytes.length).setAll(0, bytes);
    return out.cast();
  }

  final options = arena<git_diff_options>();
  _check(git.git_diff_options_init(options, GIT_DIFF_OPTIONS_VERSION));
  options.ref.context_lines = context;
  final out = arena<Pointer<git_patch>>();
  _check(git.git_patch_from_buffers(out, copy(a), a.length, nullptr, copy(b), b.length, nullptr, options));
  final patch = out.value;
  try {
    final hunk = arena<Pointer<git_diff_hunk>>();
    final count = arena<Size>();
    final line = arena<Pointer<git_diff_line>>();
    return [
      for (var h = 0; h < git.git_patch_num_hunks(patch); h++)
        () {
          _check(git.git_patch_get_hunk(hunk, count, patch, h));
          final info = hunk.value.ref;
          return (
            oldStart: info.old_start,
            oldLines: info.old_lines,
            newStart: info.new_start,
            newLines: info.new_lines,
            lines: [
              for (var i = 0; i < count.value; i++)
                () {
                  _check(git.git_patch_get_line_in_hunk(line, patch, h, i));
                  final l = line.value.ref;
                  return (origin: l.origin, oldNo: l.old_lineno, newNo: l.new_lineno);
                }(),
            ],
          );
        }(),
    ];
  } finally {
    git.git_patch_free(patch);
  }
});

const _context = 0x20, _add = 0x2b, _del = 0x2d; // ' ', '+' and '-'; other origins are end-of-file markers

FileDiff diffBytes(Uint8List? a, Uint8List? b) {
  final left = a ?? Uint8List(0), right = b ?? Uint8List(0);
  if (Blob.dataIsBinary(left) || Blob.dataIsBinary(right)) {
    return FileDiff(const [], note: 'Binary file (${left.length} → ${right.length} bytes)');
  }
  if (left.length > _maxBytes || right.length > _maxBytes) return const FileDiff([], note: 'File is too large to display');

  final hunks = <Hunk>[];
  final oldText = _split(left), newText = _split(right);
  var total = 0;
  for (final h in _hunks(left, right, 3)) {
    final lines = <DiffLine>[];
    for (final l in h.lines) {
      final type = switch (l.origin) {
        _context => LineType.context,
        _add => LineType.add,
        _del => LineType.del,
        _ => null,
      };
      if (type == null) continue;
      final bytes = type == LineType.del ? oldText[l.oldNo - 1] : newText[l.newNo - 1];
      lines.add(DiffLine(
        type,
        type == LineType.add ? null : l.oldNo,
        type == LineType.del ? null : l.newNo,
        utf8.decode(bytes, allowMalformed: true).replaceFirst(RegExp(r'\r?\n$'), ''),
      ));
    }
    hunks.add(Hunk('@@ -${h.oldStart},${h.oldLines} +${h.newStart},${h.newLines} @@', lines));
    total += lines.length;
    if (total > _maxLines) return FileDiff(hunks, note: 'Diff truncated: too many lines');
  }
  if (hunks.isEmpty) return FileDiff(const [], note: a == null || b == null ? 'Empty file' : 'No content changes');
  return FileDiff(hunks);
}

List<Uint8List> _split(Uint8List bytes) {
  final out = <Uint8List>[];
  var start = 0;
  for (var i = 0; i < bytes.length; i++) {
    if (bytes[i] == 10) {
      out.add(Uint8List.sublistView(bytes, start, i + 1));
      start = i + 1;
    }
  }
  if (start < bytes.length) out.add(Uint8List.sublistView(bytes, start));
  return out;
}

/// Moves [a] towards [b], taking only the changed lines whose [DiffLine.key] satisfies [take].
Uint8List applyLines(Uint8List a, Uint8List b, bool Function(int key) take) {
  final la = _split(a), lb = _split(b);
  final out = BytesBuilder();
  var last = 10;
  void emit(Uint8List line) {
    if (last != 10) out.addByte(10); // the previous line had no newline at end of file
    out.add(line);
    last = line.last;
  }

  var pa = 0;
  for (final h in _hunks(a, b, 0)) {
    // With no context, a pure insertion reports the line before it as its start.
    final start = h.oldLines == 0 ? h.oldStart : h.oldStart - 1;
    while (pa < start) {
      emit(la[pa++]);
    }
    for (final l in h.lines) {
      if (l.origin == _del) {
        if (!take(-l.oldNo)) emit(la[pa]);
        pa++;
      } else if (l.origin == _add && take(l.newNo)) {
        emit(lb[l.newNo - 1]);
      }
    }
  }
  while (pa < la.length) {
    emit(la[pa++]);
  }
  return out.takeBytes();
}
