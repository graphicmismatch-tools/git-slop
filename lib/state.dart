import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

import 'git/graph.dart';
import 'git/models.dart';
import 'git/native.dart';
import 'git/remote.dart';
import 'git/repo.dart';
import 'git/ssh.dart';

class Field {
  const Field(this.label, {this.initial = '', this.secret = false, this.optional = false, this.lines = 1});
  final String label, initial;
  final bool secret, optional;
  final int lines;
}

/// Shows a dialog and returns the field values, or null when dismissed. Without fields it is a yes/no question.
typedef Ask = Future<List<String>?> Function(String title, {String? message, List<Field> fields, String ok, bool danger});

enum Tab { history, changes, refs }

class AppState extends ChangeNotifier {
  AppState({required this.home, required this.dataDir, required this.cloneDir});

  /// Where .ssh and .gitconfig live.
  final String home, dataDir;
  String cloneDir;
  late Ask ask;
  late void Function(String message, {bool error}) notify;

  List<String> recent = [];
  RepoState? repo;
  List<CommitInfo> commits = [];
  List<GraphRow> graph = [];
  Map<String, List<({String name, RefKind kind, bool head})>> refs = {};

  Tab tab = Tab.history;
  String? busy;
  double? progress;
  bool cancellable = false;

  // History filters
  String query = '';
  String? fileFilter;
  bool allBranches = true;
  int _limit = 1000;
  bool get hasMore => commits.length >= _limit;
  bool get filtered => query.isNotEmpty || fileFilter != null;

  // Selection
  CommitInfo? commit;
  List<FileChange> commitFiles = [];
  FileChange? file;
  DiffSource source = DiffSource.unstaged;
  FileDiff? diff;
  Previews? preview;

  /// For files that are both text and something to look at, like SVG.
  bool asText = false;
  final Set<int> lines = {};

  // Commit box
  final summary = TextEditingController(), description = TextEditingController();
  bool amend = false;
  String _prepared = '';
  String get message => [summary.text.trim(), description.text.trim()].where((s) => s.isNotEmpty).join('\n\n');
  void _setMessage(String text) {
    final at = text.indexOf('\n');
    summary.text = at < 0 ? text : text.substring(0, at);
    description.text = at < 0 ? '' : text.substring(at).trim();
  }

  // ---- Saved list of repositories ----

  File get _recentFile => File(p.join(dataDir, 'recent.json'));

  void load() {
    try {
      recent = (jsonDecode(_recentFile.readAsStringSync()) as List).cast<String>().where((d) => Directory(d).existsSync()).toList();
    } catch (_) {
      recent = []; // first run, or unreadable
    }
  }

  void _remember(String path) {
    recent = [path, ...recent.where((r) => r != path)];
    _saveRecent();
  }

  void forget(String path) {
    recent = recent.where((r) => r != path).toList();
    _saveRecent();
    notifyListeners();
  }

  void _saveRecent() {
    try {
      _recentFile.writeAsStringSync(jsonEncode(recent));
    } catch (e) {
      notify('Could not save the repository list: $e', error: true);
    }
  }

  // ---- Running work ----

  /// Runs [body] with the busy bar up. Returns null if it failed, after telling the user.
  Future<T?> _run<T>(String label, Future<T> Function() body, {bool network = false}) async {
    if (busy != null) {
      notify('Still busy: $busy');
      return null;
    }
    busy = label;
    progress = null;
    cancellable = network;
    notifyListeners();
    try {
      return await body();
    } on GitError catch (e) {
      if (e.code == ErrorCode.noIdentity) {
        await editIdentity(e.message);
      } else {
        notify(e.message, error: e.code != ErrorCode.cancelled);
      }
    } catch (e) {
      notify('$e', error: true);
    } finally {
      busy = null;
      progress = null;
      notifyListeners();
    }
    return null;
  }

  /// Runs a git operation and refreshes. Returns null on failure.
  ///
  /// [body] must not capture anything: hand it values through [arg]. See [background].
  Future<({T value})?> act<A, T>(String label, FutureOr<T> Function(Git git, A arg) body, A arg) async {
    final path = repo!.path, missing = repo!.lfsMissing;
    final result = await _run(label, () => _insist((skipHooks) async => (
      value: await background((a) => a.$1(Git(a.$2, passphrases: a.$3, skipHooks: a.$4), a.$5), (body, path, _passphrases, skipHooks, arg)),
    )));
    await _settle(missing);
    return result;
  }

  /// Repeats [body] while a key has to be unlocked, or once more without hooks if the user overrules one.
  Future<T> _insist<T>(Future<T> Function(bool skipHooks) body) async {
    var skipHooks = false;
    while (true) {
      try {
        return await body(skipHooks);
      } on NeedPassphrase catch (n) {
        await _unlock(n);
      } on GitError catch (e) {
        if (e.code != ErrorCode.hook) rethrow;
        if (await ask('Stopped by a git hook', message: e.message, ok: 'Skip hooks and continue', danger: true) == null) throw _cancelled;
        skipHooks = true;
      }
    }
  }

  /// Refreshes, and downloads large files if the operation checked out some that are not here yet.
  Future<void> _settle(int missingBefore) async {
    await refresh();
    if ((repo?.lfsMissing ?? 0) > missingBefore) await downloadLfs();
  }

  Future<void> downloadLfs() => online('Downloading Git LFS files', (g, s, _) => g.lfs.pull(s), null);

  /// For operations that return false when they stop on conflicts.
  Future<void> combine<A>(String label, bool Function(Git git, A arg) body, A arg) async {
    final result = await act(label, body, arg);
    if (result != null) _afterCombine(result.value);
  }

  void _afterCombine(bool finished) {
    if (finished) return;
    tab = Tab.changes;
    commit = null;
    notify('There are conflicts to resolve');
    notifyListeners();
  }

  int _ticket = 0;
  Future<void> refresh() async {
    final path = repo?.path;
    if (path == null) return;
    final ticket = ++_ticket;
    try {
      final (state, log) = await background((a) {
        final git = Git(a.$1);
        return (git.snapshot(), git.log(limit: a.$2, all: a.$3, query: a.$4, file: a.$5));
      }, (path, _limit, allBranches, query, fileFilter));
      if (repo?.path != path || ticket != _ticket) return; // something newer is on its way
      // Offer git's prepared message, and take it back when the merge ends, but never touch the user's own words.
      if (state.message != _prepared) {
        if (message.isEmpty || message == _prepared) _setMessage(state.message);
        _prepared = state.message;
      }
      repo = state;
      commits = log;
      graph = layoutGraph(log.map((c) => (sha: c.sha, parents: c.parents)));
      refs = {};
      void add(String sha, String name, RefKind kind, [bool head = false]) => (refs[sha] ??= []).add((name: name, kind: kind, head: head));
      if (state.detached) add(state.headSha!, 'HEAD', RefKind.branch, true);
      for (final b in state.branches) {
        add(b.sha, b.name, RefKind.branch, b.isHead && !state.detached);
      }
      for (final b in state.remoteBranches) {
        add(b.sha, b.name, RefKind.remote);
      }
      for (final t in state.tags) {
        add(t.sha, t.name, RefKind.tag);
      }
      if (file != null && commit == null) await _reloadFile();
    } on GitError catch (e) {
      notify(e.message, error: true);
    }
    notifyListeners();
  }

  // ---- Network ----

  final _passphrases = <String, String>{};
  final _logins = <String, (String, String)>{};
  final _worked = <String, String>{};
  final _cancel = CancelFlag();
  void cancel() => _cancel.cancel();

  static const _cancelled = GitError('Cancelled', ErrorCode.cancelled);

  Future<void> _unlock(NeedPassphrase n) async {
    var note = 'The key ${p.basename(n.keyPath)} is protected.';
    while (true) {
      final answer = await ask('Unlock SSH key', message: note, fields: const [Field('Passphrase', secret: true)], ok: 'Unlock');
      if (answer == null) throw _cancelled;
      try {
        await background((a) => unlockKey(File(a.$1).readAsStringSync(), a.$2).name, (n.keyPath, answer[0]));
        _passphrases[n.keyPath] = answer[0];
        return;
      } on GitError catch (e) {
        note = e.message;
      }
    }
  }

  /// Retries [body] until it works, answering what the server or the keys ask for in between.
  Future<T> _connect<A, T>(FutureOr<T> Function(Session s, A arg) body, A arg) async {
    final fromHelper = <String>{};
    _cancel.clear();
    final port = ReceivePort()
      ..listen((v) {
        if (v case (final String server, final String key)) {
          _worked[server] = key;
          return;
        }
        progress = v as double;
        notifyListeners();
      });
    try {
      while (true) {
        final session = Session(home: home, passphrases: _passphrases, logins: _logins, worked: _worked, cancelFlag: _cancel.address, progress: port.sendPort);
        try {
          final result = await background((a) => a.$1(a.$2, a.$3), (body, session, arg));
          for (final MapEntry(key: host, value: login) in _logins.entries) {
            if (!fromHelper.contains(host)) unawaited(_credentialHelper('approve', host, login));
          }
          return result;
        } on UnknownHost catch (h) {
          if (h.changed) {
            throw GitError('The identity of ${h.host} has changed. Someone may be intercepting the connection, so git-slop stopped.\n\n'
                'New ${h.type} key: ${h.fingerprint}\n\n'
                'If you know the server was reinstalled, remove its old line from ${p.join(home, '.ssh', 'known_hosts')} and try again.');
          }
          final yes = await ask('Trust ${h.host}?',
              message: 'This is your first connection to this server. Check that its fingerprint matches the one it publishes.\n\n${h.type}\n${h.fingerprint}',
              ok: 'Trust and connect');
          if (yes == null) throw _cancelled;
          trustHost(home, h);
        } on NeedPassphrase catch (n) {
          await _unlock(n);
        } on NeedLogin catch (n) {
          _logins.remove(n.host);
          final saved = fromHelper.add(n.host) ? await _credentialHelper('fill', n.host, (n.username, '')) : null;
          if (saved != null) {
            _logins[n.host] = saved;
            continue;
          }
          fromHelper.remove(n.host);
          final answer = await ask('Sign in to ${Uri.parse(n.host).host}',
              message: '${n.rejected ? 'That was not accepted. ' : ''}Most hosts want an access token here, not your account password.',
              fields: [Field('User name', initial: n.username), const Field('Token or password', secret: true)],
              ok: 'Sign in');
          if (answer == null) throw _cancelled;
          _logins[n.host] = (answer[0], answer[1]);
          fromHelper.remove(n.host);
        }
      }
    } finally {
      port.close();
    }
  }

  /// Shares logins with the git command line through its own credential helpers. Does nothing without git.
  Future<(String, String)?> _credentialHelper(String action, String host, (String, String) login) async {
    if (Platform.isAndroid || [login.$1, login.$2].any((s) => s.contains(RegExp(r'[\n\r\x00]')))) return null;
    try {
      final uri = Uri.parse(host);
      final process = await Process.start('git', ['credential', action], environment: {
        'GIT_TERMINAL_PROMPT': '0',
        'GIT_ASKPASS': '',
        'SSH_ASKPASS': '',
        'GCM_INTERACTIVE': 'Never',
      });
      process.stdin.write('protocol=${uri.scheme}\nhost=${uri.authority}\n'
          '${login.$1.isEmpty ? '' : 'username=${login.$1}\n'}${action == 'fill' ? '' : 'password=${login.$2}\n'}\n');
      await process.stdin.close();
      unawaited(process.stderr.drain<void>());
      final text = await process.stdout.transform(utf8.decoder).join().timeout(const Duration(seconds: 10), onTimeout: () {
        process.kill();
        return '';
      });
      String? value(String key) => RegExp('^$key=(.*)\$', multiLine: true).firstMatch(text)?[1];
      final user = value('username'), password = value('password');
      return user == null || password == null || password.isEmpty ? null : (user, password);
    } catch (_) {
      return null;
    }
  }

  Future<({T value})?> online<A, T>(String label, FutureOr<T> Function(Git git, Session s, A arg) body, A arg) async {
    final path = repo!.path, missing = repo!.lfsMissing;
    final result = await _run(label, () => _insist((skipHooks) async => (
      value: await _connect((s, a) => a.$1(Git(a.$2, passphrases: s.passphrases, skipHooks: a.$3), s, a.$4), (body, path, skipHooks, arg)),
    )), network: true);
    await _settle(missing);
    return result;
  }

  Future<void> fetch() => online('Fetching', (g, s, _) => g.fetch(s), null);

  Future<void> pull({bool? rebase}) async {
    final result = await online('Pulling', (g, s, bool? rebase) {
      g.fetch(s);
      return g.integrate(rebase: rebase);
    }, rebase);
    if (result != null) _afterCombine(result.value);
  }

  Future<void> push({bool force = false}) async {
    final branch = repo?.branch;
    if (branch == null) return notify('Check out a branch to push', error: true);
    if (force) {
      final yes = await ask('Force push ${branch.name}?',
          message: 'This replaces the branch on the remote with yours. It is refused if someone else pushed since your last fetch.', ok: 'Force push', danger: true);
      if (yes == null) return;
    }
    await online('Pushing ${branch.name}', (g, s, a) => g.pushBranch(s, a.$1, force: a.$2), (branch.name, force));
  }

  Future<void> pushTags(String remote) async {
    final result = await online('Pushing tags', (g, s, String remote) => g.pushAllTags(s, remote), remote);
    if (result != null) notify(result.value == 0 ? '$remote already has every tag' : 'Pushed ${result.value} tag${result.value == 1 ? '' : 's'} to $remote');
  }

  // ---- Opening ----

  Future<bool> open(String path) async {
    final found = await _run('Opening', () => background(Git.locate, path));
    if (found == null) return false;
    await _show(found);
    return true;
  }

  Future<void> create(String path) async {
    final made = await _run('Creating', () => background(Git.init, path));
    if (made != null) await open(made);
  }

  Future<bool> clone(String url, String path) async {
    final made = await _run('Cloning', () => _connect((s, a) => cloneRepo(s, a.$1, a.$2), (url, path)), network: true);
    if (made == null) return false;
    await _show(made);
    await _settle(0);
    return true;
  }

  Future<void> _show(String path) async {
    close();
    tab = Tab.history;
    _remember(path);
    // An empty shell, so the screen changes at once while the real state loads.
    repo = RepoState(
      path: path, head: '', headSha: null, detached: false, operation: Operation.none, message: '', branches: const [], //
      remoteBranches: const [], tags: const [], remotes: const [], stashes: const [], files: const [], warnings: const [],
    );
    notifyListeners();
    await refresh();
  }

  void close() {
    repo = null;
    commits = [];
    graph = [];
    refs = {};
    query = '';
    fileFilter = null;
    _limit = 1000;
    amend = false;
    _prepared = '';
    _setMessage('');
    commit = null;
    closeFile();
  }

  Future<void> editIdentity([String? note]) async {
    final now = Git.identity();
    final answer = await ask('Your identity',
        message: note ?? 'Your name and email are recorded in every commit you make.',
        fields: [Field('Name', initial: now.name), Field('Email', initial: now.email)], ok: 'Save');
    if (answer == null) return;
    try {
      Git.setIdentity(home, answer[0].trim(), answer[1].trim());
      notify('Saved');
    } catch (e) {
      notify('Could not save: $e', error: true);
    }
  }

  // ---- Selection ----

  void show(Tab t) {
    tab = t;
    commit = null;
    closeFile();
    if (t == Tab.changes) unawaited(refresh());
  }

  Future<void> selectCommit(CommitInfo c) async {
    tab = Tab.history;
    commit = c;
    commitFiles = [];
    closeFile();
    final path = repo!.path;
    try {
      final files = await background((a) => Git(a.$1).commitFiles(a.$2), (path, c.sha));
      if (commit == c) commitFiles = files;
    } on GitError catch (e) {
      notify(e.message, error: true);
    }
    notifyListeners();
  }

  /// Selects a commit that may not be loaded, such as a stash or the tip of a branch.
  Future<void> reveal(String sha) async {
    final loaded = commits.where((c) => c.sha == sha).firstOrNull;
    try {
      await selectCommit(loaded ?? await background((a) => Git(a.$1).commitInfo(a.$2), (repo!.path, sha)));
    } on GitError catch (e) {
      notify(e.message, error: true);
    }
  }

  void closeCommit() {
    commit = null;
    closeFile();
  }

  void closeFile() {
    file = null;
    diff = null;
    preview = null;
    lines.clear();
    notifyListeners();
  }

  Future<void> selectFile(FileChange f, [DiffSource? from]) async {
    file = f;
    source = commit != null ? DiffSource.commit : from ?? (f.unstaged ? DiffSource.unstaged : DiffSource.staged);
    diff = null;
    preview = null;
    await _loadDiff();
  }

  Future<void> _reloadFile() async {
    final now = repo!.files.where((f) => f.path == file!.path).firstOrNull;
    if (now == null) return closeFile();
    file = now;
    if (source == DiffSource.staged && !now.staged) source = DiffSource.unstaged;
    if (source == DiffSource.unstaged && !now.unstaged) source = DiffSource.staged;
    await _loadDiff();
  }

  Future<void> _loadDiff() async {
    lines.clear();
    notifyListeners();
    final f = file!, from = source, sha = commit?.sha;
    try {
      final loaded = await background((a) => Git(a.$1).diff(a.$2, a.$3, oldPath: a.$4, sha: a.$5), (repo!.path, from, f.path, f.oldPath, sha));
      if (file == f && source == from && commit?.sha == sha) diff = loaded;
    } on GitError catch (e) {
      if (file == f) diff = FileDiff(const [], note: e.message);
    }
    notifyListeners();
    if (previewKind(f.path) == null) return;
    Previews loaded;
    try {
      loaded = await background((a) => Git(a.$1).preview(a.$2, a.$3, oldPath: a.$4, sha: a.$5), (repo!.path, from, f.path, f.oldPath, sha));
    } on GitError catch (e) {
      loaded = (before: null, after: Preview('', 0, note: e.message));
    }
    if (file != f || source != from || commit?.sha != sha) return;
    // Keep what did not change, so that a refresh does not restart a video.
    Preview? keep(Preview? old, Preview? now) => old?.key == now?.key ? old : now;
    preview = (before: keep(preview?.before, loaded.before), after: keep(preview?.after, loaded.after));
    notifyListeners();
  }

  void toggleText() {
    asText = !asText;
    lines.clear();
    notifyListeners();
  }

  void toggleLine(int key) {
    lines.contains(key) ? lines.remove(key) : lines.add(key);
    notifyListeners();
  }

  Future<void> applyLines(Set<int> keys, LineAction action) =>
      act('Updating', (g, a) => g.applySelection(a.$1, a.$2, a.$3), (file!.path, {...keys}, action));

  // ---- History filters ----

  Timer? _debounce;
  void search(String text) {
    query = text;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), refresh);
    notifyListeners();
  }

  void filterFile(String? path) {
    fileFilter = path;
    show(Tab.history);
    unawaited(refresh());
  }

  void toggleAllBranches() {
    allBranches = !allBranches;
    unawaited(refresh());
  }

  bool _loadingMore = false;
  Future<void> loadMore() async {
    if (_loadingMore || !hasMore) return;
    _loadingMore = true;
    _limit += 1000;
    await refresh();
    _loadingMore = false;
  }

  // ---- Committing ----

  void setAmend(bool on) {
    amend = on;
    final last = commits.where((c) => c.sha == repo?.headSha).firstOrNull;
    if (on && message.isEmpty && last != null) _setMessage(last.message);
    if (!on && message == last?.message) _setMessage('');
    notifyListeners();
  }

  Future<void> makeCommit() async {
    final everything = !amend && !repo!.files.any((f) => f.staged) && repo!.operation == Operation.none;
    final done = await act('Committing', (g, a) => g.commit(a.$1, amend: a.$2, everything: a.$3), (message, amend, everything));
    if (done == null) return;
    amend = false;
    _setMessage('');
    closeFile();
  }

  Future<void> undoCommit() async {
    final undone = await act('Undoing', (g, _) => g.undoCommit(), null);
    if (undone == null) return;
    if (message.isEmpty) _setMessage(undone.value);
    show(Tab.changes);
  }
}

enum RefKind { branch, remote, tag }
