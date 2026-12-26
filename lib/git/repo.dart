import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha1;
import 'package:ffi/ffi.dart';
import 'package:git2dart/git2dart.dart' hide DiffLine;
import 'package:git2dart_binaries/git2dart_binaries.dart' show GetLastError, LibGit2Error, git_index_entry, git_object_t, git_oid, libgit2Runtime;
import 'package:path/path.dart' as p;

import 'diff.dart';
import 'lfs.dart';
import 'mesh.dart';
import 'models.dart';
import 'sign.dart';

/// Runs [body] on another isolate, because every libgit2 call blocks. Pass everything it needs as [arg]:
/// a closure that captures its surroundings may drag along objects that cannot leave the isolate.
Future<T> background<A, T>(FutureOr<T> Function(A) body, A arg) => Isolate.run(() async {
  try {
    return await body(arg);
  } catch (e) {
    return translate(() => throw e);
  } finally {
    // git2dart waits for the garbage collector, which never comes for an isolate this short-lived.
    for (final r in Git._opened) {
      r.free();
    }
  }
});

/// Native errors point into thread-local memory, so they become plain ones before leaving the isolate.
T translate<T>(T Function() body) {
  try {
    return body();
  } on LibGit2Error catch (e) {
    throw GitError(friendly(e.message));
  } on Git2DartError catch (e) {
    throw GitError(e.message);
  } on FileSystemException catch (e) {
    throw GitError('${e.message}: ${e.path ?? ''}');
  }
}

String friendly(String m) {
  if (m.contains('prevents checkout') || m.contains('prevent checkout')) {
    return 'Local changes would be overwritten. Commit, stash or discard them first.\n($m)';
  }
  return m.isEmpty ? 'git failed without saying why' : m[0].toUpperCase() + m.substring(1);
}

const _safe = {GitCheckout.safe, GitCheckout.recreateMissing};
const _force = {GitCheckout.force, GitCheckout.recreateMissing, GitCheckout.disablePathspecMatch};
const _tempRef = 'refs/git-slop/rebase';

/// Every operation on one local repository. All methods block, so call them through [background].
class Git {
  Git(this.path, {this.passphrases = const {}, this.skipHooks = false}) : r = Repository.open(path) {
    _opened.add(r);
  }
  static final _opened = <Repository>[]; // on this isolate
  final String path;
  final Repository r;
  late final lfs = Lfs(this);

  /// Unlocked SSH keys, for signing.
  final Map<String, String> passphrases;
  final bool skipHooks;

  static String init(String path) {
    Repository.init(path: path, initialHead: 'main');
    return path;
  }

  /// The top folder of the repository containing [path].
  static String locate(String path) {
    final String found;
    try {
      found = Repository.discover(startPath: path);
    } catch (_) {
      throw GitError('$path is not a git repository');
    }
    final repo = Repository.open(found);
    if (repo.isBare) throw const GitError('Bare repositories have no files to show and are not supported');
    return p.normalize(repo.workdir);
  }

  // ---- Reading ----

  Commit _commit(String sha) => Commit.lookup(repo: r, oid: r[sha]);
  Commit? get _head => r.isBranchUnborn ? null : Commit.lookup(repo: r, oid: r.head.target);
  Commit get _headOrFail => _head ?? (throw const GitError('This repository has no commits yet'));
  File get _rebaseFile => File(p.join(r.path, 'git-slop-rebase.json'));

  Operation get operation {
    if (_rebaseFile.existsSync()) return Operation.rebase;
    return switch (r.state) {
      GitRepositoryState.none => Operation.none,
      GitRepositoryState.merge => Operation.merge,
      GitRepositoryState.cherrypick => Operation.cherryPick,
      GitRepositoryState.revert => Operation.revert,
      _ => Operation.foreign,
    };
  }

  /// A git config value, or [fallback] when it is not set.
  String setting(String key, [String fallback = '']) {
    try {
      return r.config.getString(key);
    } catch (_) {
      return fallback;
    }
  }

  bool flag(String key) {
    try {
      return r.config.getBool(key);
    } catch (_) {
      return false;
    }
  }

  /// Resolves `~/` in a configured path.
  String expand(String path) => path.startsWith('~/') ? Config.parsePath(path) : path;

  String? get defaultRemote => r.remotes.contains('origin') ? 'origin' : r.remotes.firstOrNull;

  RepoState snapshot() {
    final unborn = r.isBranchUnborn, detached = !unborn && r.isHeadDetached;
    final headSha = _head?.oid.sha;
    final op = operation;
    final branches = [for (final b in r.branchesLocal) _branch(b)];
    return RepoState(
      path: path,
      head: detached
          ? headSha!.substring(0, 7)
          : unborn
          ? File(p.join(r.path, 'HEAD')).readAsStringSync().trim().replaceFirst('ref: refs/heads/', '')
          : r.head.shorthand,
      headSha: headSha,
      detached: detached,
      operation: op,
      message: op == Operation.none ? '' : _preparedMessage(),
      branches: branches,
      remoteBranches: [
        for (final b in r.branchesRemote)
          if (!b.name.endsWith('/HEAD')) NamedRef(b.name, b.target.sha),
      ],
      tags: _tags(),
      remotes: [for (final n in r.remotes) RemoteInfo(n, Remote.lookup(repo: r, name: n).url)],
      stashes: [for (final s in r.stashes) StashInfo(s.oid.sha, s.message)],
      files: changes(),
      warnings: _warnings(),
      lfsMissing: lfs.missing().length,
    );
  }

  String _preparedMessage() {
    try {
      return r.message.split('\n').where((l) => !l.startsWith('#')).join('\n').trim();
    } catch (_) {
      return '';
    }
  }

  BranchInfo _branch(Branch b) {
    String? upstream;
    var counts = const [0, 0];
    try {
      final u = b.upstream;
      upstream = u.shorthand;
      counts = r.aheadBehind(local: b.target, upstream: u.target);
    } catch (_) {
      upstream = null; // nothing tracked, or the remote branch was deleted
    }
    return BranchInfo(b.name, b.target.sha, isHead: b.isHead, upstream: upstream, ahead: counts[0], behind: counts[1]);
  }

  List<NamedRef> _tags() {
    final out = <NamedRef>[];
    for (final name in r.tags) {
      try {
        final target = Reference.lookup(repo: r, name: 'refs/tags/$name').peel(GitObject.commit) as Commit;
        out.add(NamedRef(name, target.oid.sha));
      } catch (_) {
        // A tag can point at a tree or a blob. Those have no place in the history.
      }
    }
    return out;
  }

  /// Things the git command line would do here that libgit2 does not.
  List<String> _warnings() {
    final hooks = const ['pre-commit', 'commit-msg', 'prepare-commit-msg', 'pre-push'].any((h) => _hookFile(h) != null);
    return [
      if (hooks && !hasGit) Platform.isAndroid ? 'This repository has git hooks. They do not run on Android.' : 'This repository has git hooks. Install git to have them run.',
    ];
  }

  // ---- Hooks ----

  static final bool hasGit = () {
    if (Platform.isAndroid) return false;
    try {
      return Process.runSync('git', ['--version']).exitCode == 0;
    } on ProcessException {
      return false;
    }
  }();

  File? _hookFile(String name) {
    final custom = setting('core.hookspath');
    final file = File(custom.isEmpty ? p.join(r.commonDir, 'hooks', name) : p.join(r.workdir, expand(custom), name));
    return file.existsSync() && (Platform.isWindows || file.statSync().mode & 0x49 != 0) ? file : null;
  }

  bool hasHook(String name) => !skipHooks && _hookFile(name) != null && hasGit;

  /// Runs a hook and returns whether there was one. Unless it only [reports], its refusal stops the operation.
  bool hook(String name, List<String> args, {String stdin = '', bool reports = false}) {
    if (!hasHook(name)) return false;
    final input = File(p.join(r.path, 'git-slop-hook.tmp'))..writeAsStringSync(stdin);
    try {
      // A git alias runs in git's own shell, which is what makes hook scripts work on Windows too.
      final result = Process.runSync('git', ['-c', r'alias.slop-hook=!exec <"$SLOP_INPUT" "$SLOP_HOOK"', 'slop-hook', ...args], workingDirectory: r.workdir, environment: {
        'SLOP_HOOK': _hookFile(name)!.absolute.path.replaceAll(r'\', '/'),
        'SLOP_INPUT': input.path.replaceAll(r'\', '/'),
        'GIT_INDEX_FILE': p.join(r.path, 'index'),
        'GIT_EDITOR': ':',
        'GIT_TERMINAL_PROMPT': '0',
        'GIT_LFS_SKIP_PUSH': '1', // git-slop has uploaded those files itself
      }, stdoutEncoding: const Utf8Codec(allowMalformed: true), stderrEncoding: const Utf8Codec(allowMalformed: true));
      if (result.exitCode != 0 && !reports) {
        final said = '${result.stdout}${result.stderr}'.trim();
        throw GitError('The $name hook refused.\n\n${said.length > 4000 ? '…${said.substring(said.length - 4000)}' : said}'.trim(), ErrorCode.hook);
      }
      return true;
    } finally {
      input.deleteSync();
    }
  }

  /// Lets the message hooks edit or refuse a commit message.
  String _hookMessage(String message, List<String> source) {
    if (!hasHook('prepare-commit-msg') && !hasHook('commit-msg')) return message;
    final file = File(p.join(r.path, 'COMMIT_EDITMSG'))..writeAsStringSync(message);
    hook('prepare-commit-msg', [file.path, ...source]);
    hook('commit-msg', [file.path]);
    final edited = file.readAsStringSync().trim();
    if (edited.isEmpty) throw const GitError('A hook emptied the commit message, so nothing was committed');
    return '$edited\n';
  }

  Diff _unstagedDiff() => Diff.indexToWorkdir(repo: r, index: r.index, flags: const {
    GitDiff.includeUntracked,
    GitDiff.recurseUntrackedDirs,
    GitDiff.includeTypechange,
  });
  Diff _stagedDiff() => Diff.treeToIndex(repo: r, tree: _head?.tree, index: r.index, flags: const {GitDiff.includeTypechange});

  static ChangeKind _kind(GitDelta d) => switch (d) {
    GitDelta.added || GitDelta.untracked || GitDelta.copied => ChangeKind.added,
    GitDelta.deleted => ChangeKind.deleted,
    GitDelta.renamed => ChangeKind.renamed,
    GitDelta.conflicted => ChangeKind.conflicted,
    _ => ChangeKind.modified,
  };

  /// libgit2 compares large files with their pointers and so calls them all modified. This is the real answer.
  bool _sameLfs(String path) {
    if (!lfs.tracks(path)) return false;
    final stored = _indexBytes(path);
    return stored != null && _same(stored, lfs.pointerOf(path).bytes);
  }

  List<FileChange> changes() {
    final out = <String, FileChange>{};
    final staged = _stagedDiff(), unstaged = _unstagedDiff();
    for (final d in staged.deltas) {
      if (d.status == GitDelta.conflicted) continue;
      out[d.newFile.path] = FileChange(d.newFile.path, _kind(d.status), staged: true);
    }
    for (final d in unstaged.deltas) {
      if (d.status == GitDelta.conflicted) continue;
      if (d.status == GitDelta.modified && _sameLfs(d.newFile.path)) continue;
      final path = d.newFile.path, before = out[path];
      out[path] = FileChange(path, before?.kind == ChangeKind.added ? ChangeKind.added : _kind(d.status),
          staged: before != null, unstaged: true, untracked: d.status == GitDelta.untracked);
    }
    for (final path in r.index.conflicts.keys) {
      out[path] = FileChange(path, ChangeKind.conflicted, unstaged: true);
    }
    return out.values.toList()..sort((a, b) => a.path.compareTo(b.path));
  }

  CommitInfo _info(Commit c) {
    final author = c.author;
    final info = CommitInfo(c.oid.sha, [for (final o in c.parents) o.sha], c.message.trim(), author.name, author.email, author.time);
    author.free();
    return info;
  }

  CommitInfo commitInfo(String sha) => _info(_commit(sha));

  /// Newest first. [query] matches message, author or sha; [file] keeps only commits that changed it.
  // ponytail: topological order makes libgit2 visit all of history first. Use a commit-graph if huge repos drag.
  List<CommitInfo> log({int limit = 1000, bool all = true, String query = '', String? file}) {
    final head = _head;
    final walk = RevWalk(r)..sorting(const {GitSort.topological, GitSort.time});
    if (head != null) walk.push(head.oid);
    if (all) {
      for (final b in [...r.branchesLocal, ...r.branchesRemote]) {
        if (!b.name.endsWith('/HEAD')) walk.push(b.target);
      }
      for (final t in _tags()) {
        walk.push(r[t.sha]);
      }
    }
    final q = query.trim().toLowerCase();
    final out = <CommitInfo>[];
    while (out.length < limit) {
      final chunk = walk.walk(limit: 500);
      for (final c in chunk) {
        if (out.length == limit) break;
        if (file != null && !_touches(c, file)) continue;
        final info = _info(c);
        if (q.isEmpty || '${info.sha} ${info.author} ${info.email} ${info.message}'.toLowerCase().contains(q)) out.add(info);
      }
      for (final c in chunk) {
        c.free();
      }
      if (chunk.length < 500) break;
    }
    return out;
  }

  static String? _entry(Tree tree, String path) {
    try {
      return tree[path].oid.sha;
    } catch (_) {
      return null;
    }
  }

  bool _touches(Commit c, String file) {
    final mine = _entry(c.tree, file);
    if (c.parents.isEmpty) return mine != null;
    return [for (var i = 0; i < c.parents.length; i++) _entry(c.parent(i).tree, file)].every((o) => o != mine);
  }

  /// Files changed by a commit, against its first parent.
  List<FileChange> commitFiles(String sha) {
    final c = _commit(sha);
    final diff = Diff.treeToTree(repo: r, oldTree: c.parents.isEmpty ? null : c.parent(0).tree, newTree: c.tree)
      ..findSimilar(flags: const {GitDiffFind.renames});
    return [
      for (final d in diff.deltas)
        FileChange(d.newFile.path, _kind(d.status), oldPath: d.status == GitDelta.renamed ? d.oldFile.path : null),
    ];
  }

  Uint8List? _blobBytes(Oid oid, GitFilemode mode) => mode == GitFilemode.commit
      ? utf8.encode('Submodule at ${oid.sha}\n')
      : _read(oid);

  Uint8List _read(Oid oid) {
    final blob = Blob.lookup(repo: r, oid: oid), bytes = blob.contentBytes;
    blob.free();
    return bytes;
  }

  Uint8List? _treeBytes(Tree? tree, String path) {
    if (tree == null || _entry(tree, path) == null) return null;
    final e = tree[path];
    return _blobBytes(e.oid, e.filemode);
  }

  Uint8List? _indexBytes(String path) {
    final index = r.index;
    if (index.conflicts[path]?.our case final IndexEntry ours) return _blobBytes(ours.oid, ours.mode);
    try {
      final e = index[path];
      return _blobBytes(e.oid, e.mode);
    } catch (_) {
      return null;
    }
  }

  /// File content the way git would store it, after line ending and other filters.
  // This writes a loose blob, exactly like `git add` does. Unused ones are cleaned up by gc.
  Uint8List? _workBytes(String path) {
    final full = p.join(r.workdir, path);
    final type = FileSystemEntity.typeSync(full, followLinks: false);
    if (type == FileSystemEntityType.notFound) return null;
    if (type == FileSystemEntityType.directory) return utf8.encode('Submodule or nested repository\n');
    if (type == FileSystemEntityType.file && lfs.tracks(path)) return lfs.pointerOf(path).bytes;
    return _read(Blob.createFromWorkdir(repo: r, relativePath: path));
  }

  static FileDiff _compare(Uint8List? a, Uint8List? b) {
    final before = LfsPointer.parse(a), after = LfsPointer.parse(b);
    if (before == null && after == null) return diffBytes(a, b);
    String size(LfsPointer? pointer, Uint8List? raw) => raw == null ? 'nothing' : fileSize(pointer?.size ?? raw.length);
    return FileDiff(const [], note: 'Git LFS file (${size(before, a)} → ${size(after, b)})');
  }

  FileDiff diff(DiffSource source, String path, {String? oldPath, String? sha}) {
    switch (source) {
      case DiffSource.commit:
        final c = _commit(sha!);
        return _compare(_treeBytes(c.parents.isEmpty ? null : c.parent(0).tree, oldPath ?? path), _treeBytes(c.tree, path));
      case DiffSource.staged:
        return _compare(_treeBytes(_head?.tree, path), _indexBytes(path));
      case DiffSource.unstaged:
        final file = File(p.join(r.workdir, path));
        if (FileSystemEntity.isFileSync(file.path) && file.lengthSync() > 20000000 && !lfs.tracks(path)) {
          return const FileDiff([], note: 'File is too large to display');
        }
        return _compare(_indexBytes(path), _workBytes(path));
    }
  }

  /// The versions [diff] compares, to look at instead.
  Previews preview(DiffSource source, String path, {String? oldPath, String? sha}) {
    switch (source) {
      case DiffSource.commit:
        final c = _commit(sha!), parent = c.parents.isEmpty ? null : c.parent(0).tree;
        return (before: _preview(oldPath ?? path, (f) => _treeBytes(parent, f)), after: _preview(path, (f) => _treeBytes(c.tree, f)));
      case DiffSource.staged:
        return (before: _preview(path, (f) => _treeBytes(_head?.tree, f)), after: _preview(path, _indexBytes));
      case DiffSource.unstaged:
        return (before: _preview(path, _indexBytes), after: _preview(path, null));
    }
  }

  /// [stored] reads what git has. Without it the file in the working folder is used.
  Preview? _preview(String path, Uint8List? Function(String path)? stored) {
    // The real content, from its own file where there is one so that large videos stay out of memory.
    ({Uint8List? bytes, File? file})? content(String path) {
      final own = stored == null ? File(p.join(r.workdir, path)) : null;
      if (own != null && FileSystemEntity.typeSync(own.path, followLinks: false) != FileSystemEntityType.file) return null;
      final bytes = own == null ? stored!(path) : own.lengthSync() <= 1024 ? own.readAsBytesSync() : null;
      if (own == null && bytes == null) return null;
      final pointer = LfsPointer.parse(bytes);
      if (pointer == null) return (bytes: bytes, file: own);
      final large = lfs.object(pointer.oid);
      if (!large.existsSync()) throw const GitError('This version is in Git LFS and has not been downloaded');
      return (bytes: null, file: large);
    }

    var key = '', size = 0;
    Uint8List? load(String path) {
      final c = content(path);
      if (c == null) return null;
      if ((c.file?.lengthSync() ?? 0) > 200000000) throw const GitError('File is too large to preview');
      final bytes = c.bytes ?? c.file!.readAsBytesSync();
      key += sha1.convert(bytes).toString(); // also covers the files a model refers to
      return bytes;
    }

    try {
      if (previewKind(path) == PreviewKind.video) {
        final c = content(path);
        if (c == null) return null;
        if (c.file case final file?) {
          final stat = file.statSync();
          return Preview('${file.path} ${stat.size} ${stat.modified.microsecondsSinceEpoch}', stat.size, path: file.path);
        }
        return Preview(sha1.convert(c.bytes!).toString(), c.bytes!.length, bytes: c.bytes);
      }
      final bytes = load(path);
      if (bytes == null) return null;
      size = bytes.length;
      if (previewKind(path) == PreviewKind.image) return Preview(key, size, bytes: bytes);
      final mesh = parseMesh(path, bytes, load);
      return Preview(key, size, mesh: mesh);
    } on GitError catch (e) {
      return Preview('$key ${e.message}', size, note: e.message);
    }
  }

  /// Who last changed each line, as of HEAD.
  List<BlameLine> blame(String path) {
    final bytes = _treeBytes(_headOrFail.tree, path);
    if (bytes == null) throw GitError('$path is not in the latest commit');
    if (Blob.dataIsBinary(bytes)) throw const GitError('Binary files have no lines to blame');
    final lines = const LineSplitter().convert(utf8.decode(bytes, allowMalformed: true));
    final out = <BlameLine>[];
    final infos = <String, CommitInfo>{};
    for (final h in Blame.file(repo: r, path: path)) {
      final sha = h.finalCommitOid.sha;
      final info = infos[sha] ??= commitInfo(sha);
      for (var i = 0; i < h.linesCount; i++) {
        final n = h.finalStartLineNumber - 1 + i;
        if (n < lines.length) out.add(BlameLine(lines[n], sha, info.author, info.time));
      }
    }
    return out;
  }

  // ---- Staging ----

  void stage(List<String> paths) {
    final index = r.index, large = <String>[];
    for (final path in paths) {
      if (FileSystemEntity.typeSync(p.join(r.workdir, path), followLinks: false) == FileSystemEntityType.notFound) {
        index.removeAll([_literal(path)]);
        if (index.conflicts.containsKey(path)) index.conflict(path).remove();
      } else if (FileSystemEntity.isFileSync(p.join(r.workdir, path)) && lfs.tracks(path)) {
        _stageLfs(index, path);
        large.add(path);
      } else {
        index.add(path);
      }
    }
    index.write();
    lfs.settle(large);
  }

  /// Puts the content in the LFS store and only its pointer in git.
  void _stageLfs(Index index, String path) {
    final pointer = lfs.store(path).bytes, blob = Blob.create(repo: r, content: ascii.decode(pointer));
    final executable = !Platform.isWindows && File(p.join(r.workdir, path)).statSync().mode & 0x40 != 0;
    if (index.conflicts.containsKey(path)) index.conflict(path).remove();
    final known = index.find(path);
    final IndexEntry entry;
    if (known) {
      entry = withoutTimes(index[path], pointer.length);
    } else {
      entry = using((a) {
        final blank = a<git_index_entry>()..ref.path = path.toNativeUtf8(allocator: a).cast();
        // ignore: invalid_use_of_internal_member
        return IndexEntry(blank); // copies it
      }, calloc);
    }
    entry.oid = blob;
    if (!Platform.isWindows || !known) entry.mode = executable ? GitFilemode.blobExecutable : GitFilemode.blob;
    index.add(entry);
  }

  /// Forgets the cached file time of [entry]. With it, git would believe the working file matches this content.
  IndexEntry withoutTimes(IndexEntry entry, int size) {
    // ignore: invalid_use_of_internal_member
    final native = entry.pointer.ref;
    native.mtime.seconds = 0;
    native.mtime.nanoseconds = 0;
    native.file_size = size;
    return entry;
  }

  /// Pathspecs treat these characters as wildcards, but file names may contain them.
  static String _literal(String path) => path.replaceAllMapped(RegExp(r'[\\*?\[\]]'), (m) => '\\${m[0]}');

  void unstage(List<String> paths) {
    if (paths.isEmpty) return;
    final head = _head;
    if (head != null) {
      r.resetDefault(oid: head.oid, pathspec: [for (final f in paths) _literal(f)]);
    } else {
      final index = r.index;
      for (final f in paths) {
        index.remove(f);
      }
      index.write();
    }
  }

  /// Puts files back to their last committed state. New files are deleted.
  void discard(List<String> paths) => lfs.asPointers(() {
    final tree = _head?.tree;
    final known = [for (final f in paths) if (tree != null && _entry(tree, f) != null) f];
    final staged = {for (final f in changes()) if (f.staged) f.path};
    unstage([for (final f in paths) if (staged.contains(f)) f]);
    if (known.isNotEmpty) Checkout.head(repo: r, strategy: _force, paths: known);
    for (final f in paths) {
      if (known.contains(f)) continue;
      final full = p.join(r.workdir, f);
      if (FileSystemEntity.typeSync(full, followLinks: false) != FileSystemEntityType.directory) File(full).deleteSync();
    }
  });

  /// Stages, unstages or discards single lines. [keys] are [DiffLine.key]s from the matching diff.
  void applySelection(String path, Set<int> keys, LineAction action) {
    if (lfs.tracks(path)) throw const GitError('Git LFS files can only be staged or discarded as a whole');
    final index = _indexBytes(path) ?? Uint8List(0);
    switch (action) {
      case LineAction.stage:
        _writeIndex(path, applyLines(index, _workBytes(path)!, keys.contains));
      case LineAction.unstage:
        final head = _treeBytes(_head?.tree, path);
        final result = applyLines(head ?? Uint8List(0), index, (k) => !keys.contains(k));
        if (head == null && result.isEmpty) return unstage([path]);
        _writeIndex(path, result);
      case LineAction.discard:
        final file = File(p.join(r.workdir, path));
        final raw = file.readAsBytesSync();
        final stored = _workBytes(path)!;
        var result = applyLines(index, stored, (k) => !keys.contains(k));
        // The working file may use CRLF while git stores LF. Keep whichever the file already uses.
        if (!_same(raw, stored)) {
          final crlf = latin1.encode(latin1.decode(stored).replaceAll('\n', '\r\n'));
          if (!_same(raw, crlf)) throw const GitError('Lines of this file cannot be discarded one by one. Discard the whole file instead.');
          result = latin1.encode(latin1.decode(result).replaceAll('\n', '\r\n'));
        }
        file.writeAsBytesSync(result);
    }
  }

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _writeIndex(String path, Uint8List bytes) {
    final temp = File(p.join(r.path, 'git-slop-stage.tmp'))..writeAsBytesSync(bytes);
    try {
      final index = r.index;
      if (!index.find(path)) index.add(path);
      final entry = withoutTimes(index[path], bytes.length)..oid = Blob.createFromDisk(repo: r, path: temp.path);
      index
        ..add(entry)
        ..write();
    } finally {
      temp.deleteSync();
    }
  }

  // ---- Committing ----

  Signature get _me {
    try {
      return r.defaultSignature;
    } catch (_) {
      throw const GitError('Set your name and email first, so commits can be attributed to you.', ErrorCode.noIdentity);
    }
  }

  /// The committer, once the signing key is known to be usable too. Call it before changing anything.
  Signature get _committer {
    _signer;
    return _me;
  }

  late final Signer? _signer = signerFor(this, 'commit.gpgsign', passphrases);

  /// Writes a commit, signed if the config says so, without moving a branch to it.
  Commit _write({required Signature author, required String message, required Tree tree, required List<Commit> parents}) {
    var data = Commit.createBuffer(repo: r, author: author, committer: _committer, message: message, tree: tree, parents: parents);
    if (_signer case final sign?) {
      final signature = sign(data).trimRight().replaceAll('\r', '').replaceAll('\n', '\n ');
      data = data.replaceFirst('\n\n', '\ngpgsig $signature\n\n');
    }
    return _commit(_object(git_object_t.GIT_OBJECT_COMMIT, data).sha);
  }

  /// Calls libgit2 directly: git2dart's `Odb.write` counts characters instead of bytes and cuts off the rest.
  Oid _object(git_object_t type, String data) => using((a) {
    final git = libgit2Runtime.bindings, oid = a<git_oid>(), bytes = utf8.encode(data), native = a<Uint8>(bytes.length);
    native.asTypedList(bytes.length).setAll(0, bytes);
    // ignore: invalid_use_of_internal_member
    if (git.git_odb_write(oid, r.odb.pointer, native.cast(), bytes.length, type) < 0) throw git.getLastError()!;
    // ignore: invalid_use_of_internal_member
    return Oid.fromRaw(oid.ref);
  });

  /// Moves the current branch to [to]. Works for the first commit too.
  void _advance(Commit to, String reason) {
    final head = File(p.join(r.path, 'HEAD')).readAsStringSync().trim();
    if (head.startsWith('ref: ')) {
      Reference.create(repo: r, name: head.substring(5), target: to.oid, force: true, logMessage: '$reason: ${to.summary}');
    } else {
      r.setHead(to.oid);
    }
  }

  static ({bool on, String format, String key}) signing() {
    try {
      final c = Config.open();
      String read(String key) => c.any((e) => e.name == key) ? c.getString(key) : '';
      return (on: read('commit.gpgsign') == 'true', format: read('gpg.format'), key: read('user.signingkey'));
    } catch (_) {
      return (on: false, format: '', key: '');
    }
  }

  /// Turns signing on with [key], for commits and annotated tags, or off with null.
  static void setSigning(String home, String format, String? key) {
    final file = File(p.join(home, '.gitconfig'));
    if (!file.existsSync()) file.createSync();
    final c = Config.open(file.path)
      ..['commit.gpgsign'] = key != null
      ..['tag.gpgsign'] = key != null;
    if (key == null) return;
    c
      ..['gpg.format'] = format
      ..['user.signingkey'] = key;
  }

  static ({String name, String email}) identity() {
    String read(Config c, String key) {
      try {
        return c.getString(key);
      } catch (_) {
        return '';
      }
    }

    try {
      final c = Config.open();
      return (name: read(c, 'user.name'), email: read(c, 'user.email'));
    } catch (_) {
      return (name: '', email: '');
    }
  }

  static void setIdentity(String home, String name, String email) {
    final file = File(p.join(home, '.gitconfig'));
    if (!file.existsSync()) file.createSync();
    Config.open(file.path)
      ..['user.name'] = name
      ..['user.email'] = email;
  }

  /// Commits the index. When [everything] is set, all changes are staged first.
  void commit(String message, {bool amend = false, bool everything = false}) {
    if (message.trim().isEmpty) throw const GitError('Write a commit message first');
    final me = _committer, op = operation;
    if (r.index.hasConflicts) throw const GitError('Resolve the conflicts first');
    if (op == Operation.rebase || op == Operation.foreign) throw const GitError('Finish the rebase first');
    if (everything) stage([for (final f in changes()) if (f.unstaged) f.path]);

    if (amend && op != Operation.none) throw const GitError('A commit cannot be amended in the middle of a merge');

    if (hook('pre-commit', const [])) r.index.read(); // formatters stage what they changed
    final head = _head;
    final tree = Tree.lookup(repo: r, oid: r.index.writeTree());
    if (amend) {
      final last = _headOrFail;
      final text = _hookMessage('${message.trim()}\n', const ['commit', 'HEAD']);
      _advance(_write(author: last.author, message: text, tree: tree, parents: [for (var i = 0; i < last.parents.length; i++) last.parent(i)]), 'commit (amend)');
      hook('post-commit', const [], reports: true);
      return;
    }
    if (op == Operation.none && head?.treeOid == tree.oid) throw const GitError('There is nothing to commit');
    var author = me;
    if (op == Operation.cherryPick) {
      author = _commit(File(p.join(r.path, 'CHERRY_PICK_HEAD')).readAsStringSync().trim()).author;
    }
    final text = _hookMessage('${message.trim()}\n', [op == Operation.merge ? 'merge' : 'message']);
    final parents = [?head, if (op == Operation.merge) for (final sha in r.mergeHeadOids) _commit(sha)];
    _advance(_write(author: author, message: text, tree: tree, parents: parents), head == null ? 'commit (initial)' : 'commit');
    r.stateCleanup();
    hook('post-commit', const [], reports: true);
  }

  /// Takes back the last commit but keeps its changes staged. Returns its message.
  String undoCommit() {
    _requireIdle();
    final head = _headOrFail;
    if (head.parents.isEmpty) throw const GitError('The first commit cannot be undone');
    r.reset(oid: head.parents.first, resetType: GitReset.soft);
    return head.message.trim();
  }

  // ---- Branches and tags ----

  void _requireIdle() {
    if (operation != Operation.none) throw const GitError('Finish or abort the operation in progress first');
  }

  void _requireClean() {
    _requireIdle();
    if (changes().any((f) => !f.untracked)) throw const GitError('You have uncommitted changes. Commit or stash them first.');
  }

  void checkoutBranch(String name) => lfs.asPointers(() {
    _requireIdle();
    final from = _head?.oid.sha;
    Checkout.reference(repo: r, name: 'refs/heads/$name', strategy: _safe);
    r.setHead('refs/heads/$name');
    _checkedOut(from);
  });

  void _checkedOut(String? from) {
    if (!hasHook('post-checkout')) return;
    final now = _headOrFail.oid.sha;
    lfs.afterwards.add(() => hook('post-checkout', [from ?? now, now, '1'], reports: true));
  }

  /// Checks out `origin/name` as a local branch tracking it.
  void checkoutRemote(String remoteBranch) {
    final name = _localName(remoteBranch);
    if (!r.branchesLocal.any((b) => b.name == name)) {
      final remote = Branch.lookup(repo: r, name: remoteBranch, type: GitBranch.remote);
      Branch.create(repo: r, name: name, target: Commit.lookup(repo: r, oid: remote.target)).setUpstream(remoteBranch);
    }
    checkoutBranch(name);
  }

  /// Remote names may contain slashes, so the prefix has to be matched rather than split.
  String _localName(String remoteBranch) =>
      remoteBranch.substring(r.remotes.firstWhere((n) => remoteBranch.startsWith('$n/')).length + 1);

  void checkoutCommit(String sha) => lfs.asPointers(() {
    _requireIdle();
    final c = _commit(sha), from = _head?.oid.sha;
    Checkout.commit(repo: r, commit: c, strategy: _safe);
    r.setHead(c.oid);
    _checkedOut(from);
  });

  void createBranch(String name, {String? at, bool checkout = true}) {
    if (!Branch.isNameValid(name)) throw GitError('"$name" is not a valid branch name');
    if (_head == null) throw const GitError('Make a first commit before creating branches');
    Branch.create(repo: r, name: name, target: at == null ? _headOrFail : _commit(at));
    if (checkout) checkoutBranch(name);
  }

  void renameBranch(String from, String to) {
    if (!Branch.isNameValid(to)) throw GitError('"$to" is not a valid branch name');
    Branch.rename(repo: r, oldName: from, newName: to);
  }

  /// Refuses with [ErrorCode.unmerged] if commits would be lost, unless [force] is set.
  void deleteBranch(String name, {bool force = false}) {
    final b = Branch.lookup(repo: r, name: name);
    if (!force) {
      final others = [
        for (final o in [...r.branchesLocal, ...r.branchesRemote])
          if (o.name != name && !o.name.endsWith('/HEAD')) o.target,
      ];
      if (!others.any((o) => o == b.target || Commit.lookup(repo: r, oid: o).descendantOf(b.target))) {
        throw GitError('$name has commits that are on no other branch. Deleting it would lose them.', ErrorCode.unmerged);
      }
    }
    Branch.delete(repo: r, name: name);
  }

  void createTag(String name, String sha, String message) {
    if (!Tag.isNameValid(name)) throw GitError('"$name" is not a valid tag name');
    if (message.trim().isEmpty) {
      Tag.createLightweight(repo: r, tagName: name, target: r[sha], targetType: GitObject.commit);
    } else if (signerFor(this, 'tag.gpgsign', passphrases) case final sign?) {
      // libgit2 cannot sign tags. The text of a tag object is that of a commit's committer line and message.
      final head = _headOrFail;
      final stamp = Commit.createBuffer(repo: r, author: _me, committer: _me, message: '', tree: head.tree, parents: const []);
      final tagger = RegExp(r'^committer (.*)$', multiLine: true).firstMatch(stamp)![1];
      final data = 'object $sha\ntype commit\ntag $name\ntagger $tagger\n\n${message.trim()}\n';
      if (r.references.contains('refs/tags/$name')) throw GitError('There is already a tag named $name');
      Reference.create(repo: r, name: 'refs/tags/$name', target: _object(git_object_t.GIT_OBJECT_TAG, data + sign(data)));
    } else {
      Tag.createAnnotated(repo: r, tagName: name, target: r[sha], targetType: GitObject.commit, tagger: _me, message: '${message.trim()}\n');
    }
  }

  void deleteTag(String name) => Tag.delete(repo: r, tagName: name);

  void addRemote(String name, String url) => Remote.create(repo: r, name: name, url: url);
  void removeRemote(String name) => Remote.delete(repo: r, name: name);
  void setRemoteUrl(String name, String url) => Remote.setUrl(repo: r, remote: name, url: url);

  // ---- Stash ----

  void stashSave(String message) => lfs.asPointers(() {
    _requireIdle();
    if (_head == null) throw const GitError('Make a first commit before stashing');
    if (changes().isEmpty) throw const GitError('There is nothing to stash');
    Stash.create(repo: r, stasher: _me, message: message.trim().isEmpty ? null : message.trim(), flags: const {GitStash.includeUntracked});
  });

  /// Positions shift when stashes come and go elsewhere, so they are always looked up by id.
  int _stashIndex(String sha) =>
      r.stashes.where((s) => s.oid.sha == sha).firstOrNull?.index ?? (throw const GitError('That stash no longer exists'));

  void stashApply(String sha, {bool drop = false}) => lfs.asPointers(() {
    _requireIdle();
    Stash.apply(repo: r, index: _stashIndex(sha));
    // Like git, keep the stash if applying it conflicted.
    if (drop && !Repository.open(path).index.hasConflicts) stashDrop(sha);
  });

  void stashDrop(String sha) => Stash.drop(repo: r, index: _stashIndex(sha));

  // ---- Combining history ----
  // Each of these returns true when done and false when it stopped on conflicts.

  /// Resolves a branch, tag or commit id. Branches keep their name, which git puts in conflict markers.
  AnnotatedCommit _annotated(String ref) {
    for (final full in ['refs/heads/$ref', 'refs/remotes/$ref', 'refs/tags/$ref']) {
      if (r.references.contains(full)) return AnnotatedCommit.fromReference(repo: r, reference: Reference.lookup(repo: r, name: full));
    }
    return AnnotatedCommit.fromRevSpec(repo: r, spec: ref);
  }

  bool merge(String ref, {bool squash = false}) => lfs.asPointers(() {
    _requireClean();
    final theirs = _annotated(ref);
    final result = Merge.analysis(repo: r, theirHead: theirs.oid).result;
    if (result.contains(GitMergeAnalysis.upToDate)) throw const GitError('Already up to date');
    if (!squash && result.contains(GitMergeAnalysis.fastForward)) {
      _moveBranch(_commit(theirs.oid.sha), 'merge $ref: Fast-forward');
      _merged();
      return true;
    }
    _committer;
    Merge.commit(repo: r, commit: theirs);
    if (squash) {
      r.stateCleanup(); // forgets the second parent, leaving the changes staged for an ordinary commit
      _merged('1');
      return !r.index.hasConflicts;
    }
    final message = "Merge '$ref' into ${r.isHeadDetached ? 'HEAD' : r.head.shorthand}\n";
    if (r.index.hasConflicts) {
      File(p.join(r.path, 'MERGE_MSG')).writeAsStringSync(message);
      return false;
    }
    final String text;
    try {
      if (hook('pre-merge-commit', const [])) r.index.read();
      text = _hookMessage(message, const ['merge']);
    } on GitError catch (e) {
      // Like git, stay in the merge, so the problem can be fixed and committed.
      File(p.join(r.path, 'MERGE_MSG')).writeAsStringSync(message);
      throw GitError('${e.message}\n\nThe merge is waiting under Changes. Fix the problem and commit to finish it.');
    }
    final parents = [_headOrFail, _commit(theirs.oid.sha)];
    _advance(_write(author: _me, message: text, tree: Tree.lookup(repo: r, oid: r.index.writeTree()), parents: parents), 'merge $ref');
    r.stateCleanup();
    _merged();
    return true;
  });

  void _merged([String squashed = '0']) => lfs.afterwards.add(() => hook('post-merge', [squashed], reports: true));

  bool cherryPick(String sha) => lfs.asPointers(() {
    _requireClean();
    final c = _commit(sha);
    _committer;
    if (c.parents.length > 1) throw const GitError('Merge commits cannot be cherry-picked');
    Merge.cherryPick(repo: r, commit: c);
    return _finishPick(c.author, c.message, 'cherry-pick');
  });

  bool revert(String sha) => lfs.asPointers(() {
    _requireClean();
    final c = _commit(sha), me = _committer;
    c.revert(mainline: c.parents.length > 1 ? 1 : 0);
    return _finishPick(me, 'Revert "${c.summary}"\n\nThis reverts commit $sha.\n', 'revert');
  });

  bool _finishPick(Signature author, String message, String reason) {
    if (r.index.hasConflicts) return false;
    final tree = Tree.lookup(repo: r, oid: r.index.writeTree());
    final head = _headOrFail;
    r.stateCleanup();
    if (tree.oid == head.treeOid) throw const GitError('Those changes are already here');
    _advance(_write(author: author, message: message, tree: tree, parents: [head]), reason);
    return true;
  }

  void reset(String sha, GitReset type) {
    if (type != GitReset.hard) _requireIdle();
    // The other kinds leave files alone, and large ones must not be put back over them.
    type == GitReset.hard ? lfs.asPointers(() => r.reset(oid: r[sha], resetType: type)) : r.reset(oid: r[sha], resetType: type);
  }

  /// Moves files, index and the current branch to [target], refusing if local changes are in the way.
  void _moveBranch(Commit target, String reason) {
    Checkout.commit(repo: r, commit: target, strategy: _safe);
    if (r.isHeadDetached) {
      r.setHead(target.oid);
    } else {
      Reference.setTarget(repo: r, name: r.head.name, target: target.oid, logMessage: reason);
    }
  }

  /// Fast-forwards, merges or rebases onto the tracked branch, after a fetch.
  bool integrate({bool? rebase}) => lfs.asPointers(() {
    final b = _branch(Branch.lookup(repo: r, name: r.head.shorthand));
    if (b.upstream == null) throw GitError('${b.name} does not track a remote branch yet. Push it first.');
    if (b.behind == 0) return true;
    if (b.ahead == 0) {
      _requireIdle();
      _moveBranch(_commit(Branch.lookup(repo: r, name: b.upstream!, type: GitBranch.remote).target.sha), 'pull: Fast-forward');
      _merged();
      return true;
    }
    return (rebase ?? _pullRebases(b.name)) ? this.rebase(b.upstream!) : merge(b.upstream!);
  });

  bool _pullRebases(String branch) {
    for (final key in ['branch.$branch.rebase', 'pull.rebase']) {
      try {
        return r.config.getString(key) != 'false';
      } catch (_) {
        continue;
      }
    }
    return false;
  }

  /// Leaves a merge, cherry-pick, revert or rebase. Uncommitted work is lost.
  void abort() => lfs.asPointers(() {
    if (operation == Operation.foreign) throw const GitError('This was started by another tool. Finish or abort it there.');
    if (operation == Operation.rebase) {
      final s = jsonDecode(_rebaseFile.readAsStringSync()) as Map<String, dynamic>;
      final branch = s['branch'] as String?;
      r.reset(oid: r[s['original'] as String], resetType: GitReset.hard);
      if (branch != null) r.setHead(branch);
      _rebaseFile.deleteSync();
      _dropTempRef();
    } else {
      r.reset(oid: _headOrFail.oid, resetType: GitReset.hard);
    }
    r.stateCleanup();
  });

  void resolve(String path, {required bool ours}) => lfs.asPointers(() {
    final c = r.index.conflicts[path] ?? (throw GitError('$path is not in conflict'));
    final side = ours ? c.our : c.their;
    final full = File(p.join(r.workdir, path));
    if (side == null) {
      if (full.existsSync()) full.deleteSync();
    } else {
      Checkout.index(repo: r, paths: [path], strategy: {..._force, ours ? GitCheckout.useOurs : GitCheckout.useTheirs});
    }
    Git(this.path).stage([path]);
  });

  // ---- Rebase ----
  // libgit2 can only replay commits one to one, so squash, reorder and reword are done here. Commits are
  // rebuilt in memory and the branch moves once at the end, so nothing changes unless a conflict needs help.

  /// Commits that [upstream] lacks, oldest first.
  List<CommitInfo> rebaseCandidates(String upstream) {
    final walk = RevWalk(r)
      ..sorting(const {GitSort.topological, GitSort.time})
      ..push(_headOrFail.oid)
      ..hide(_annotated(upstream).oid);
    return [for (final c in walk.walk()) _info(c)].reversed.toList();
  }

  /// Replays the current branch on top of [upstream]. Without [steps], every commit is kept as it is.
  bool rebase(String upstream, {List<RebaseStep>? steps}) => lfs.asPointers(() {
    _requireClean();
    _committer;
    hook('pre-rebase', [upstream]);
    final onto = _annotated(upstream).oid.sha;
    final candidates = rebaseCandidates(upstream);
    if (steps != null && candidates.any((c) => c.parents.length > 1)) {
      throw const GitError('That range contains merge commits, which cannot be rebased interactively');
    }
    final plan = [
      ...?steps?.where((s) => s.action != StepAction.drop),
      if (steps == null) for (final c in candidates) if (c.parents.length < 2) RebaseStep(c.sha, StepAction.pick),
    ];
    if (plan.isNotEmpty && (plan.first.action == StepAction.squash || plan.first.action == StepAction.fixup)) {
      throw const GitError('The oldest commit has nothing before it to be squashed into');
    }
    return _replay(r.isHeadDetached ? null : r.head.name, _headOrFail.oid.sha, onto, plan);
  });

  bool continueRebase() => lfs.asPointers(() {
    if (operation != Operation.rebase) throw const GitError('No rebase is in progress');
    _committer;
    if (r.index.hasConflicts) throw const GitError('Resolve the conflicts first');
    if (changes().any((f) => f.unstaged && !f.untracked)) throw const GitError('Stage or discard your remaining changes first');
    final s = jsonDecode(_rebaseFile.readAsStringSync()) as Map<String, dynamic>;
    final todo = [for (final t in s['todo'] as List) RebaseStep.fromJson(t as Map<String, dynamic>)];
    final tip = _record(todo.removeAt(0), _headOrFail, Tree.lookup(repo: r, oid: r.index.writeTree()));
    r.stateCleanup();
    // The files already match this commit, so later checkouts compare against the right base.
    r.setHead(tip.oid);
    return _replay(s['branch'] as String?, s['original'] as String, tip.oid.sha, todo);
  });

  bool _replay(String? branch, String original, String start, List<RebaseStep> todo) {
    var tip = _commit(start);
    _setTempRef(tip);
    while (todo.isNotEmpty) {
      final step = todo.first, c = _commit(step.sha);
      if (step.action == StepAction.pick && c.parents.length == 1 && c.parents.single == tip.oid) {
        tip = c; // already in place, so keep the same commit
        _setTempRef(tip);
      } else {
        final merged = Merge.trees(
          repo: r,
          ancestorTree: c.parents.isEmpty ? null : c.parent(0).tree,
          ourTree: tip.tree,
          theirTree: c.tree,
        );
        if (merged.hasConflicts) {
          Checkout.commit(repo: r, commit: tip, strategy: _safe);
          r.setHead(tip.oid);
          _rebaseFile.writeAsStringSync(jsonEncode({'branch': branch, 'original': original, 'todo': todo}));
          Merge.cherryPick(repo: r, commit: c);
          return false;
        }
        tip = _record(step, tip, Tree.lookup(repo: r, oid: merged.writeTree(r)));
      }
      todo.removeAt(0);
    }
    Checkout.commit(repo: r, commit: tip, strategy: _safe);
    if (branch == null) {
      r.setHead(tip.oid);
    } else {
      Reference.setTarget(repo: r, name: branch, target: tip.oid, logMessage: 'rebase: finished');
      r.setHead(branch);
    }
    if (_rebaseFile.existsSync()) _rebaseFile.deleteSync();
    _dropTempRef();
    return true;
  }

  /// Adds one replayed commit after [tip], or folds it into [tip]. Returns the new tip.
  Commit _record(RebaseStep step, Commit tip, Tree tree) {
    final c = _commit(step.sha);
    final Commit made;
    if (step.action == StepAction.squash || step.action == StepAction.fixup) {
      final message = step.action == StepAction.fixup ? tip.message : '${tip.message.trim()}\n\n${c.message.trim()}\n';
      made = _write(author: tip.author, message: message, tree: tree, parents: [for (var i = 0; i < tip.parents.length; i++) tip.parent(i)]);
    } else {
      final emptied = tree.oid == tip.treeOid && !(c.parents.isNotEmpty && c.parent(0).treeOid == c.treeOid);
      if (emptied) return tip; // the change is already there
      made = _write(author: c.author, message: step.message == null ? c.message : '${step.message!.trim()}\n', tree: tree, parents: [tip]);
    }
    _setTempRef(made); // keeps it safe from garbage collection
    return made;
  }

  void _setTempRef(Commit c) => Reference.create(repo: r, name: _tempRef, target: c.oid, force: true);
  void _dropTempRef() {
    try {
      Reference.delete(repo: r, name: _tempRef);
    } catch (_) {
      // already gone
    }
  }
}
