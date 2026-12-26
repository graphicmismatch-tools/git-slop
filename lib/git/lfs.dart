import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:git2dart/git2dart.dart';
import 'package:path/path.dart' as p;

import 'models.dart';
import 'remote.dart';
import 'repo.dart';
import 'ssh.dart';

/// The small text git stores in place of a large file.
class LfsPointer {
  const LfsPointer(this.oid, this.size);
  final String oid;
  final int size;

  static final _format = RegExp(r'^version https://(?:git-lfs|hawser)\.github\.com/spec/v1\n(?:ext-[^\n]*\n)*oid sha256:([0-9a-f]{64})\nsize (\d{1,18})\n?$');
  static LfsPointer? parse(Uint8List? bytes) {
    if (bytes == null || bytes.length > 1024) return null;
    final m = _format.firstMatch(latin1.decode(bytes));
    return m == null ? null : LfsPointer(m[1]!, int.parse(m[2]!));
  }

  /// Empty files are stored as they are.
  Uint8List get bytes => size == 0 ? Uint8List(0) : utf8.encode('version https://git-lfs.github.com/spec/v1\noid sha256:$oid\nsize $size\n');
}

String fileSize(int bytes) {
  const units = ['bytes', 'KB', 'MB', 'GB', 'TB'];
  var n = bytes.toDouble(), i = 0;
  while (n >= 1000 && i < units.length - 1) {
    n /= 1000;
    i++;
  }
  return '${i == 0 || n >= 100 ? n.round() : n.toStringAsFixed(1)} ${units[i]}';
}

/// Git LFS, spoken directly so that it works without the git-lfs program and on Android.
///
/// libgit2 has no LFS filter and would compare the real files with their pointers. So [asPointers] puts pointers
/// in the working folder while libgit2 changes it, and brings the real files back afterwards.
class Lfs {
  Lfs(this.git);
  final Git git;
  Repository get r => git.r;

  late final String _store = () {
    final custom = git.setting('lfs.storage');
    return custom.isEmpty ? p.join(r.commonDir, 'lfs') : p.join(r.commonDir, git.expand(custom));
  }();
  File object(String oid) => File(p.join(_store, 'objects', oid.substring(0, 2), oid.substring(2, 4), oid));
  File _work(String path) => File(p.join(r.workdir, path));
  Directory get _aside => Directory(p.join(r.path, 'git-slop-lfs'));

  bool tracks(String path) => r.getAttribute(path: path, name: 'filter') == 'lfs';

  /// Every committed or staged file that LFS looks after.
  // ponytail: walks the whole index each time. Cache by index checksum if repositories with 100k files drag.
  List<String> tracked() {
    bool mentions(File f) => f.existsSync() && f.readAsStringSync().contains('filter=lfs');
    final paths = {for (final e in r.index) e.path};
    final used = mentions(_work('.gitattributes')) ||
        mentions(File(p.join(r.commonDir, 'info', 'attributes'))) ||
        paths.any((f) => f.endsWith('/.gitattributes') && mentions(_work(f)));
    return used ? [for (final f in paths) if (tracks(f)) f] : const [];
  }

  /// Adds a pattern like `*.psd` to .gitattributes.
  void track(String pattern) {
    final file = _work('.gitattributes'), line = '$pattern filter=lfs diff=lfs merge=lfs -text';
    final old = file.existsSync() ? file.readAsStringSync() : '';
    if (const LineSplitter().convert(old).contains(line)) return;
    file.writeAsStringSync('$old${old.isEmpty || old.endsWith('\n') ? '' : '\n'}$line\n');
  }

  // ---- Between files and pointers ----

  static LfsPointer? _pointerIn(File f) => FileSystemEntity.typeSync(f.path, followLinks: false) == FileSystemEntityType.file && f.lengthSync() <= 1024
      ? LfsPointer.parse(f.readAsBytesSync())
      : null;

  /// Hashes seen before, so that large files are only read again after they change.
  late final File _cacheFile = File(p.join(r.path, 'git-slop-lfs.json'));
  late final Map<String, dynamic> _cache = () {
    try {
      return jsonDecode(_cacheFile.readAsStringSync()) as Map<String, dynamic>;
    } catch (_) {
      return <String, dynamic>{};
    }
  }();

  /// What git should store for the file as it is now.
  LfsPointer pointerOf(String path) {
    final file = _work(path);
    if (_pointerIn(file) case final p?) return p;
    final stat = file.statSync(), time = stat.modified.microsecondsSinceEpoch;
    if (_cache[path] case [final int size, final int at, final String oid] when size == stat.size && at == time) return LfsPointer(oid, size);
    final oid = _hash(file);
    // A file written just now could change again without its time moving, so it is not worth remembering yet.
    if (DateTime.now().difference(stat.modified).inSeconds > 2) {
      _cache[path] = [stat.size, time, oid];
      File('${_cacheFile.path}.$pid.${identityHashCode(this)}')
        ..writeAsStringSync(jsonEncode(_cache))
        ..renameSync(_cacheFile.path);
    }
    return LfsPointer(oid, stat.size);
  }

  static String _hash(File file) {
    final out = _Digest();
    final hash = sha256.startChunkedConversion(out);
    _chunks(file, hash.add);
    hash.close();
    return out.value.toString();
  }

  static void _chunks(File file, void Function(Uint8List) use) {
    final input = file.openSync();
    try {
      for (var chunk = input.readSync(1 << 20); chunk.isNotEmpty; chunk = input.readSync(1 << 20)) {
        use(chunk);
      }
    } finally {
      input.closeSync();
    }
  }

  File _temp() => File(p.join((Directory(p.join(_store, 'tmp'))..createSync(recursive: true)).path, '$pid-${DateTime.now().microsecondsSinceEpoch}-${_counter++}'));
  static int _counter = 0;

  /// Moves a finished download or copy into the store, refusing anything that is not what its name says.
  void _keep(File temp, String oid) {
    if (_hash(temp) != oid) {
      temp.deleteSync();
      throw const GitError('A Git LFS file was damaged on the way. Try again.');
    }
    final to = object(oid)..parent.createSync(recursive: true);
    to.existsSync() ? temp.deleteSync() : temp.renameSync(to.path);
  }

  /// Copies the file's content into the store and returns its pointer.
  LfsPointer store(String path) {
    final file = _work(path);
    final known = pointerOf(path);
    if (known.size == 0 || object(known.oid).existsSync() || _pointerIn(file) != null) return known;
    final temp = file.copySync(_temp().path);
    final oid = _hash(temp), size = temp.lengthSync(); // of the copy, in case the file changes meanwhile
    _keep(temp, oid);
    return LfsPointer(oid, size);
  }

  bool _busy = false;

  /// Runs once the real files are back, for hooks that look at them.
  final afterwards = <void Function()>[];

  /// Runs [body] with pointers in the working folder, then puts the real files back, whatever happens.
  T asPointers<T>(T Function() body) {
    if (_busy) return body();
    final conflicts = r.index.conflicts.keys.toSet(); // these hold conflict markers, not content
    final paths = tracked().where((f) => !conflicts.contains(f)).toList();
    if (paths.isNotEmpty) paths.addAll([for (final f in git.changes()) if (f.untracked && tracks(f.path)) f.path]);
    // Leftovers of a crash. Their content is in the store, which is checked before anything is moved here.
    if (_aside.existsSync()) _aside.deleteSync(recursive: true);
    final aside = <String, File>{};
    _busy = true;
    final T result;
    try {
      for (final path in paths) {
        final file = _work(path);
        if (FileSystemEntity.typeSync(file.path, followLinks: false) != FileSystemEntityType.file || _pointerIn(file) != null) continue;
        final pointer = store(path);
        if (pointer.size == 0) continue;
        final executable = file.statSync().mode & 0x40 != 0;
        final to = File(p.join((_aside..createSync()).path, '${aside.length}-${pointer.oid}'));
        file.renameSync(to.path); // keeps the file's time, so it does not have to be hashed again
        aside[path] = to;
        file.writeAsBytesSync(pointer.bytes);
        if (executable && !Platform.isWindows) Process.runSync('chmod', ['+x', file.path]);
      }
      if (aside.isNotEmpty) {
        // The index still has the real files' sizes, by which libgit2 would call the pointers modified.
        final index = r.index;
        for (final path in aside.keys) {
          if (index.find(path)) index.add(git.withoutTimes(index[path], _work(path).lengthSync()));
        }
        index.write();
      }
      result = translate(body); // at once, since the work below replaces libgit2's last error
    } finally {
      _busy = false;
      Git(git.path).lfs._restore(aside); // reopened, because attributes and index may be different now
    }
    for (final run in afterwards) {
      run();
    }
    afterwards.clear();
    return result;
  }

  void _restore(Map<String, File> aside) {
    final paths = {...tracked(), ...aside.keys};
    // A popped stash brings back files git does not track yet.
    if (paths.isNotEmpty) paths.addAll([for (final f in git.changes()) if (f.untracked && tracks(f.path)) f.path]);
    final written = <String>[];
    Object? failure;
    for (final path in paths) {
      try {
        final file = _work(path), pointer = _pointerIn(file);
        if (pointer == null || pointer.size == 0) continue;
        final moved = aside[path];
        if (moved != null && moved.path.endsWith(pointer.oid)) {
          if (Platform.isWindows) file.deleteSync();
          moved.renameSync(file.path);
          written.add(path);
        } else if (object(pointer.oid).existsSync()) {
          final out = file.openSync(mode: FileMode.write); // in place, to keep the file's permissions
          try {
            _chunks(object(pointer.oid), out.writeFromSync);
          } finally {
            out.closeSync();
          }
          written.add(path);
        }
      } on FileSystemException catch (e) {
        failure ??= e;
      }
    }
    if (_aside.existsSync() && failure == null) _aside.deleteSync(recursive: true);
    settle(written);
    if (failure != null) throw failure;
  }

  /// Makes the git command line look at these files again instead of trusting the pointer's size and time.
  void settle(List<String> paths) {
    if (paths.isEmpty || !Git.hasGit) return;
    final index = r.index;
    for (final path in paths) {
      if (!index.find(path) || index.conflicts.containsKey(path)) continue;
      index.add(git.withoutTimes(index[path], 0));
    }
    index.write();
    // Only updates cached times, never content. Fails harmlessly when files really changed.
    Process.runSync('git', ['update-index', '-q', '--refresh'], workingDirectory: r.workdir);
    index.read();
  }

  /// Checked out files whose content is not here yet.
  Map<String, LfsPointer> missing([List<String>? paths]) => {
    for (final path in paths ?? tracked())
      if (_pointerIn(_work(path)) case final pointer? when pointer.size > 0) path: pointer,
  };

  // ---- Transfers ----

  /// Downloads what the checked out files need and puts it in place.
  Future<void> pull(Session s) async {
    final want = {
      for (final f in missing().entries)
        if (!object(f.value.oid).existsSync()) f.value.oid: (size: f.value.size, path: f.key),
    };
    if (want.isNotEmpty) {
      final remote = git.defaultRemote;
      if (remote == null) throw const GitError('Some Git LFS files are missing, and there is no remote to get them from');
      await _transfer(s, remote, 'download', want);
    }
    _restore(const {});
  }

  /// Uploads the content behind the pointers in commits that [remote] does not have yet.
  Future<void> push(Session s, String remote, Iterable<String> refs) async {
    if (!Directory(_store).existsSync()) return; // LFS was never used here
    final walk = RevWalk(r);
    for (final ref in refs) {
      walk.push((Reference.lookup(repo: r, name: ref).peel(GitObject.commit) as Commit).oid);
    }
    for (final ref in r.references) {
      if (ref.startsWith('refs/remotes/$remote/') && !ref.endsWith('/HEAD')) walk.hide(Reference.lookup(repo: r, name: ref).target);
    }
    final want = <String, ({int size, String path})>{};
    for (final c in walk.walk()) {
      final diff = Diff.treeToTree(repo: r, oldTree: c.parents.isEmpty ? null : c.parent(0).tree, newTree: c.tree);
      for (final d in diff.deltas) {
        if (d.status == GitDelta.deleted || d.newFile.mode == GitFilemode.commit) continue;
        final blob = Blob.lookup(repo: r, oid: d.newFile.oid);
        final pointer = blob.size > 1024 ? null : LfsPointer.parse(blob.contentBytes);
        blob.free();
        if (pointer != null && pointer.size > 0) want[pointer.oid] = (size: pointer.size, path: d.newFile.path);
      }
    }
    await _transfer(s, remote, 'upload', want);
  }

  Future<void> _transfer(Session s, String remote, String operation, Map<String, ({int size, String path})> want) async {
    if (want.isEmpty) return;
    final url = Remote.lookup(repo: r, name: remote).url, upload = operation == 'upload';
    final total = want.values.fold(0, (sum, w) => sum + w.size);
    var done = 0;
    void count(int bytes) {
      if (ffi.Pointer<ffi.Uint8>.fromAddress(s.cancelFlag).value != 0) throw const GitError('Cancelled', ErrorCode.cancelled);
      done += bytes;
      s.progress?.send((done / total).clamp(0.0, 1.0));
    }

    GitError absent(String path) => GitError(upload
        ? 'The content of $path (Git LFS) is on neither this device nor the remote, so it cannot be pushed.'
        : 'The remote does not have the content of $path (Git LFS).');

    final custom = git.setting('remote.$remote.lfsurl', git.setting('lfs.url', _sharedUrl()));
    if (custom.isEmpty && !isSshUrl(url) && !url.startsWith('http')) {
      // A folder on this device: its store has the same layout.
      final other = Lfs(Git(url.startsWith('file://') ? Uri.parse(url).toFilePath() : url));
      for (final MapEntry(key: oid, value: w) in want.entries) {
        final (from, to) = upload ? (this, other) : (other, this);
        if (to.object(oid).existsSync()) continue;
        if (!from.object(oid).existsSync()) throw absent(w.path);
        to._keep(from.object(oid).copySync(to._temp().path), oid);
        count(w.size);
      }
      return;
    }

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
    try {
      final (endpoint, given) = custom.startsWith('http') ? (custom.replaceFirst(RegExp(r'/+$'), ''), const <String, String>{}) : await _endpoint(s, custom.isEmpty ? url : custom, operation);
      final host = loginHost(endpoint), login = s.logins[host];
      final headers = {
        if (login != null) 'authorization': 'Basic ${base64.encode(utf8.encode('${login.$1}:${login.$2}'))}',
        ...given,
      };

      Future<HttpClientResponse> send(String method, String url, Map<String, String> headers, {String? json, File? file}) async {
        final request = await client.openUrl(method, Uri.parse(url));
        headers.forEach(request.headers.set);
        if (json != null) {
          request.headers.set('accept', _json);
          request.headers.set('content-type', _json);
          request.add(utf8.encode(json));
        } else if (file != null) {
          if (request.headers.value('content-type') == null) request.headers.set('content-type', 'application/octet-stream');
          if (request.headers.value('transfer-encoding') != 'chunked') request.contentLength = file.lengthSync();
          await request.addStream(file.openRead().map((chunk) {
            count(chunk.length);
            return chunk;
          }));
        }
        final response = await request.close();
        if (response.statusCode < 300) return response;
        final text = await utf8.decodeStream(response).catchError((_) => '');
        if (response.statusCode == 401 && loginHost(url) == host && given.isEmpty) {
          throw NeedLogin(host, Uri.parse(endpoint).userInfo.split(':').first, rejected: login != null);
        }
        String? reason;
        try {
          reason = (jsonDecode(text) as Map<String, dynamic>)['message'] as String?;
        } catch (_) {
          // not JSON
        }
        throw GitError('The Git LFS server at ${Uri.parse(url).host} answered ${response.statusCode}. ${reason ?? ''}'.trim());
      }

      final ids = want.keys.toList();
      for (var i = 0; i < ids.length; i += 100) {
        final response = await send('POST', '$endpoint/objects/batch', headers, json: jsonEncode({
          'operation': operation,
          'transfers': ['basic'],
          'objects': [for (final oid in ids.skip(i).take(100)) {'oid': oid, 'size': want[oid]!.size}],
        }));
        final answer = jsonDecode(await utf8.decodeStream(response)) as Map<String, dynamic>;
        for (final o in (answer['objects'] as List).cast<Map<String, dynamic>>()) {
          final oid = o['oid'] as String, wanted = want[oid];
          if (wanted == null) continue;
          if (o['error'] case {'message': final String message}) throw GitError('Git LFS could not $operation ${wanted.path}: $message');
          final actions = o['actions'] as Map<String, dynamic>?;
          (String, Map<String, String>) action(Map<String, dynamic> a) {
            final href = a['href'] as String;
            final own = {for (final h in (a['header'] as Map<String, dynamic>? ?? const {}).entries) h.key.toLowerCase(): '${h.value}'};
            // Storage often lives on another host, which must not see the login for this one.
            return (href, own.containsKey('authorization') || o['authenticated'] == true || loginHost(href) != host ? own : {...headers, ...own});
          }

          if (actions?[operation] case final Map<String, dynamic> a) {
            final (href, own) = action(a);
            if (upload) {
              if (!object(oid).existsSync()) throw absent(wanted.path);
              await (await send('PUT', href, own, file: object(oid))).drain<void>();
              if (actions!['verify'] case final Map<String, dynamic> v) {
                final (href, own) = action(v);
                await (await send('POST', href, own, json: jsonEncode({'oid': oid, 'size': wanted.size}))).drain<void>();
              }
            } else {
              final temp = _temp(), out = temp.openSync(mode: FileMode.write);
              try {
                await for (final chunk in await send('GET', href, own)) {
                  count(chunk.length);
                  out.writeFromSync(chunk);
                }
              } catch (_) {
                out.closeSync();
                temp.deleteSync();
                rethrow;
              }
              out.closeSync();
              _keep(temp, oid);
            }
          } else if (upload) {
            count(wanted.size); // already there
          } else {
            throw absent(wanted.path);
          }
        }
      }
    } on GitError {
      rethrow;
    } on IOException catch (e) {
      throw GitError('The Git LFS transfer failed: $e');
    } on FormatException {
      throw const GitError('The server did not answer like a Git LFS server');
    } finally {
      client.close(force: true);
    }
  }

  static const _json = 'application/vnd.git-lfs+json';

  /// `lfs.url` from the .lfsconfig a project can share.
  String _sharedUrl() {
    final file = _work('.lfsconfig');
    try {
      return file.existsSync() ? Config.open(file.path).getString('lfs.url') : '';
    } catch (_) {
      return '';
    }
  }

  /// The API address and headers for it. SSH servers hand out both to whoever can sign in.
  static Future<(String, Map<String, String>)> _endpoint(Session s, String url, String operation) async {
    if (!isSshUrl(url)) {
      final clean = url.replaceFirst(RegExp(r'/+$'), '');
      return ('${clean.endsWith('.git') ? clean : '$clean.git'}/info/lfs', const <String, String>{});
    }
    final target = resolveSsh(url, s.home);
    final answer = await sshRun(s, target, 'git-lfs-authenticate ${_quote(target.path)} $operation');
    if (answer != null) {
      try {
        final json = jsonDecode(answer) as Map<String, dynamic>;
        if (json['href'] case final String href when href.isNotEmpty) {
          return (href.replaceFirst(RegExp(r'/+$'), ''), {for (final h in (json['header'] as Map<String, dynamic>? ?? const {}).entries) h.key.toLowerCase(): '${h.value}'});
        }
      } catch (_) {
        // Not an LFS server. Try the web address, as git-lfs does.
      }
    }
    final clean = target.path.replaceFirst(RegExp('^/+'), '');
    return ('https://${target.host}/${clean.endsWith('.git') ? clean : '$clean.git'}/info/lfs', const <String, String>{});
  }

  static String _quote(String s) => RegExp(r'^[\w@%+=:,./-]+$').hasMatch(s) ? s : "'${s.replaceAll("'", r"'\''")}'";
}

class _Digest implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
