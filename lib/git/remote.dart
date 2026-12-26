import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';

import 'package:dartssh2/dartssh2.dart' show SSHAuthFailError, SSHClient, SSHError, SSHKeyPair, SSHKnownHostStatus, SSHKnownHosts, SSHSocket;
import 'package:git2dart/git2dart.dart';
import 'package:git2dart_binaries/git2dart_binaries.dart' show LibGit2Error;
import 'package:path/path.dart' as p;

import 'models.dart';
import 'repo.dart';
import 'ssh.dart';

/// Thrown when the user has to answer something before the connection can be retried.
class NeedLogin implements Exception {
  const NeedLogin(this.host, this.username, {required this.rejected});
  final String host, username;
  final bool rejected;
}

/// Everything a connection needs, gathered up front because libgit2 runs on another isolate.
/// The SSH and TLS work itself is libssh2's and OpenSSL's.
class Session {
  const Session({required this.home, required this.passphrases, required this.logins, required this.worked, required this.cancelFlag, this.progress});
  final String home;

  /// Private key path to passphrase. Kept in memory only.
  final Map<String, String> passphrases;

  /// `https://host` to user name and password or token. Kept in memory only.
  final Map<String, (String, String)> logins;

  /// `user@host:port` to the key that last got in. It goes first next time, because every refused key costs a
  /// connection and OpenSSH servers block clients that fail too often. New entries are also sent to [progress].
  final Map<String, String> worked;

  /// Address of a native byte. Isolates share native memory, so setting it cancels a running transfer.
  final int cancelFlag;
  final SendPort? progress;
}

typedef _Connect<T> = T Function(String url, Callbacks callbacks);

String loginHost(String url) {
  final u = Uri.parse(url);
  return '${u.scheme}://${u.host}${u.hasPort ? ':${u.port}' : ''}';
}

T _connect<T>(Session s, String url, _Connect<T> run, {List<String>? rejected}) {
  final cancel = ffi.Pointer<ffi.Uint8>.fromAddress(s.cancelFlag);
  UnknownHost? unknown;
  SshTarget? target;
  var last = DateTime(0);

  Callbacks callbacks(Credentials? credentials) => Callbacks(
    credentials: credentials,
    certificateCheck: (cert, host, {required valid}) {
      if (valid) return true;
      final blob = cert.hostkey?.rawHostkey;
      if (blob != null && target != null) unknown = inspectHost(s.home, target.host, target.port, blob);
      return false;
    },
    transferProgress: (t) {
      if (cancel.value != 0) throw const GitError('Cancelled', ErrorCode.cancelled); // aborts the transfer
      final now = DateTime.now();
      if (t.totalObjects == 0 || now.difference(last).inMilliseconds < 80 && t.receivedObjects < t.totalObjects) return;
      last = now;
      s.progress?.send(t.receivedObjects / t.totalObjects);
    },
    pushUpdateReference: rejected == null
        ? null
        : (ref, message) {
            if (message.isNotEmpty) rejected.add('${ref.replaceFirst(RegExp('^refs/(heads|tags)/'), '')}: $message');
          },
  );

  /// Runs one attempt. Returns null when the server refused these credentials.
  (T,)? attempt(String url, Credentials? credentials) {
    try {
      return (run(url, callbacks(credentials)),);
    } on LibGit2Error catch (e) {
      final message = e.message;
      if (cancel.value != 0) throw const GitError('Cancelled', ErrorCode.cancelled);
      if (unknown case final h?) throw h;
      if (_isAuthFailure(message)) return null;
      throw GitError(friendly(message));
    }
  }

  if (isSshUrl(url)) {
    target = resolveSsh(url, s.home);
    final locked = <String>[];
    final tried = <String>[];
    final server = '${target.user}@${target.host}:${target.port}', last = s.worked[server];
    final all = _identities(s, target, locked).toList();
    for (final (name, credentials) in [...all.where((i) => i.$1 == last), ...all.where((i) => i.$1 != last)]) {
      final result = attempt(target.url, credentials);
      if (result != null) {
        s.worked[server] = name;
        s.progress?.send((server, name));
        return result.$1;
      }
      tried.add(name);
    }
    if (locked.isNotEmpty) throw NeedPassphrase(locked.first);
    throw GitError(tried.isEmpty
        ? 'No SSH key found. Create or import one under SSH keys, then add its public key to ${target.host}.'
        : '${target.host} accepted none of your SSH keys (tried ${tried.join(', ')}). Add a public key to your account there.');
  }

  if (url.startsWith('http://') || url.startsWith('https://')) {
    final host = loginHost(url), login = s.logins[host];
    final result = attempt(url, login == null ? null : UserPass(username: login.$1, password: login.$2));
    if (result != null) return result.$1;
    throw NeedLogin(host, Uri.parse(url).userInfo.split(':').first, rejected: login != null);
  }
  final result = attempt(url, null);
  if (result == null) throw const GitError('The remote refused access');
  return result.$1; // null is a valid result here, since pushes return nothing
}

bool _isAuthFailure(String m) => RegExp(
  r'credential|authenticat|401|403|publickey|public key|private key|passphrase|ssh agent|identit|no auth sock',
  caseSensitive: false,
).hasMatch(m);

/// An empty agent, which macOS always runs, would cost a connection that never signs in. OpenSSH servers
/// block clients that do that too often.
bool _agentHasKeys() {
  if (!Platform.isWindows && !Platform.environment.containsKey('SSH_AUTH_SOCK')) return false;
  try {
    return Process.runSync('ssh-add', ['-l']).exitCode == 0;
  } on ProcessException {
    return true; // cannot tell, so let libssh2 ask
  }
}

/// Keys to offer, in OpenSSH's order: those named in the config, the agent, the standard files, then any others.
Iterable<(String, Credentials)> _identities(Session s, SshTarget t, List<String> locked) sync* {
  Iterable<(String, Credentials)> files(Iterable<String> paths) sync* {
    for (final path in paths) {
      final file = File(path);
      if (!file.existsSync()) continue;
      final (:pem, :public, :passphrase) = _load(file, s.passphrases[path], locked);
      if (pem == null) continue;
      yield (p.basename(path), KeypairFromMemory(username: t.user, pubKey: public!, privateKey: pem, passPhrase: passphrase));
    }
  }

  final dir = p.join(s.home, '.ssh');
  yield* files(t.identityFiles);
  if (_agentHasKeys()) yield ('SSH agent', KeypairFromAgent(t.user));
  final standard = [for (final n in const ['id_ed25519', 'id_ecdsa', 'id_rsa']) p.join(dir, n)];
  final others = [for (final k in listKeys(s.home)) p.join(dir, k.name)];
  yield* files({...standard, ...others}.where((f) => !t.identityFiles.contains(f)));
}

/// Runs a command on an SSH server, which libgit2 has no way to do. Returns null when the server refuses it.
///
/// OpenSSH goes first where it exists. dartssh2 covers Android, and keys only unlocked in the app.
Future<String?> sshRun(Session s, SshTarget t, String command) async {
  if (!Platform.isAndroid) {
    try {
      final r = await Process.run('ssh', [
        '-oBatchMode=yes', '-oStrictHostKeyChecking=yes', '-oConnectTimeout=20', '-p', '${t.port}', '-l', t.user, '--', t.alias, command, //
      ]);
      if (r.exitCode == 0) return r.stdout as String;
    } on ProcessException {
      // not installed
    }
  }
  final locked = <String>[], keys = <SSHKeyPair>[];
  final dir = p.join(s.home, '.ssh');
  for (final path in {...t.identityFiles, for (final k in listKeys(s.home)) p.join(dir, k.name)}) {
    if (!File(path).existsSync()) continue;
    final (:pem, public: _, :passphrase) = _load(File(path), s.passphrases[path], locked);
    if (pem != null) keys.add(unlockKey(pem, passphrase));
  }
  UnknownHost? unknown;
  SSHClient? client;
  try {
    client = SSHClient(
      await SSHSocket.connect(t.host, t.port, timeout: const Duration(seconds: 20)),
      username: t.user,
      identities: keys,
      onVerifyHostKeyBlob: (type, fingerprint, blob) {
        final known = File(p.join(dir, 'known_hosts'));
        if (known.existsSync() && SSHKnownHosts.parse(known.readAsStringSync()).verify(t.host, blob, port: t.port) == SSHKnownHostStatus.known) return true;
        unknown = inspectHost(s.home, t.host, t.port, blob);
        return false;
      },
    );
    final r = await client.runWithResult(command).timeout(const Duration(seconds: 60));
    return r.exitCode == 0 ? utf8.decode(r.stdout) : null;
  } on SSHAuthFailError {
    if (locked.isNotEmpty) throw NeedPassphrase(locked.first);
    return null;
  } on SSHError catch (e) {
    if (unknown case final h?) throw h;
    throw GitError('Could not reach ${t.host} for Git LFS: $e');
  } on SocketException catch (e) {
    throw GitError('Could not reach ${t.host} for Git LFS: ${e.message}');
  } finally {
    client?.close();
  }
}

({String? pem, String? public, String passphrase}) _load(File file, String? passphrase, List<String> locked) {
  const skip = (pem: null, public: null, passphrase: '');
  try {
    final pem = file.readAsStringSync();
    if (passphrase == null && SSHKeyPair.isEncryptedPem(pem)) {
      locked.add(file.path);
      return skip;
    }
    final pub = File('${file.path}.pub');
    return (
      pem: pem,
      public: pub.existsSync() ? pub.readAsStringSync().trim() : publicLineOf(unlockKey(pem, passphrase ?? '')),
      passphrase: passphrase ?? '',
    );
  } catch (_) {
    return skip; // not a readable key
  }
}

extension RemoteGit on Git {
  T _on<T>(Session s, String remote, T Function(Remote remote, Callbacks callbacks) run, {List<String>? rejected}) {
    if (!r.remotes.contains(remote)) throw GitError('There is no remote named $remote');
    return _connect(s, Remote.lookup(repo: r, name: remote).url, (url, callbacks) {
      return run(Remote.lookup(repo: r, name: remote)..url = url, callbacks);
    }, rejected: rejected);
  }

  void fetch(Session s, [String? only]) {
    if (r.remotes.isEmpty) throw const GitError('This repository has no remote. Add one first.');
    for (final name in only == null ? r.remotes : [only]) {
      _on(s, name, (remote, callbacks) => remote.fetch(prune: GitFetchPrune.prune, callbacks: callbacks));
    }
  }

  Future<void> _push(Session s, String remote, List<String> refspecs) async {
    if (refspecs.isEmpty) return;
    _prePush(remote, refspecs);
    final sources = [for (final spec in refspecs) spec.replaceFirst('+', '').split(':').first].where((x) => x.isNotEmpty);
    if (sources.isNotEmpty) await lfs.push(s, remote, sources); // first, so nobody can fetch a pointer to nothing
    final rejected = <String>[];
    _on(s, remote, (r, callbacks) {
      rejected.clear();
      r.push(refspecs: refspecs, callbacks: callbacks);
    }, rejected: rejected);
    if (rejected.isNotEmpty) throw GitError('The remote refused the push.\n${rejected.join('\n')}');
  }

  void _prePush(String remote, List<String> refspecs) {
    if (!hasHook('pre-push')) return;
    const none = '0000000000000000000000000000000000000000';
    String at(String ref) => r.references.contains(ref) ? Reference.lookup(repo: r, name: ref).target.sha : none;
    final lines = StringBuffer();
    for (final spec in refspecs) {
      final [from, to] = spec.replaceFirst('+', '').split(':');
      final there = at(to.replaceFirst('refs/heads/', 'refs/remotes/$remote/'));
      lines.writeln('${from.isEmpty ? '(delete)' : from} ${from.isEmpty ? none : at(from)} $to ${to.startsWith('refs/heads/') ? there : none}');
    }
    hook('pre-push', [remote, Remote.lookup(repo: r, name: remote).url], stdin: '$lines');
  }

  Map<String, String> _remoteRefs(Session s, String remote) =>
      _on(s, remote, (r, callbacks) => {for (final ref in r.ls(callbacks: callbacks)) ref.name: ref.oid.sha});

  /// Pushes a branch and starts tracking it if it was not tracked yet.
  Future<void> pushBranch(Session s, String name, {String? remote, bool force = false}) async {
    final branch = Branch.lookup(repo: r, name: name);
    var destination = 'refs/heads/$name', to = remote;
    var tracked = false;
    try {
      final upstreamRemote = branch.upstreamRemote;
      if (to == null || to == upstreamRemote) {
        destination = branch.upstreamMerge;
        to = upstreamRemote;
        tracked = true;
      }
    } catch (_) {
      // not tracked yet
    }
    to ??= defaultRemote;
    if (to == null) throw const GitError('This repository has no remote. Add one first.');
    if (force) _checkLease(s, to, destination);
    await _push(s, to, ['${force ? '+' : ''}refs/heads/$name:$destination']);
    if (!tracked) Branch.lookup(repo: r, name: name).setUpstream('$to/$name');
  }

  /// Like `--force-with-lease`: only overwrite the remote branch if it is still what we last fetched.
  // ponytail: checked just before pushing, so a push landing in between is missed. git2dart exposes no atomic lease.
  void _checkLease(Session s, String remote, String destination) {
    final actual = _remoteRefs(s, remote)[destination];
    String? known;
    try {
      known = Reference.lookup(repo: r, name: 'refs/remotes/$remote/${destination.replaceFirst('refs/heads/', '')}').target.sha;
    } catch (_) {
      known = null;
    }
    if (actual != null && actual != known) {
      throw const GitError('Someone else has pushed to this branch since you last fetched. Fetch and look at their commits before forcing.');
    }
  }

  Future<void> pushTag(Session s, String remote, String tag) => _push(s, remote, ['refs/tags/$tag:refs/tags/$tag']);

  /// Pushes the tags the remote lacks and returns how many that was.
  Future<int> pushAllTags(Session s, String remote) async {
    final there = _remoteRefs(s, remote);
    final missing = [for (final t in r.tags) if (!there.containsKey('refs/tags/$t')) 'refs/tags/$t:refs/tags/$t'];
    await _push(s, remote, missing);
    return missing.length;
  }

  Future<void> deleteRemoteRef(Session s, String remote, String ref) => _push(s, remote, [':$ref']);

  Future<void> deleteRemoteBranch(Session s, String remoteBranch) async {
    final remote = r.remotes.firstWhere((n) => remoteBranch.startsWith('$n/'));
    await deleteRemoteRef(s, remote, 'refs/heads/${remoteBranch.substring(remote.length + 1)}');
    if (r.references.contains('refs/remotes/$remoteBranch')) Reference.delete(repo: r, name: 'refs/remotes/$remoteBranch');
  }
}

String cloneRepo(Session s, String url, String path) {
  final dir = Directory(path);
  if (dir.existsSync() && dir.listSync().isNotEmpty) throw GitError('$path already exists and is not empty');
  _connect(s, url, (real, callbacks) => Repository.clone(url: real, localPath: path, callbacks: callbacks));
  // Keep the address as typed, so host aliases from ~/.ssh/config stay in charge.
  final repo = Repository.open(path);
  Remote.setUrl(repo: repo, remote: 'origin', url: url);
  if (repo.isBranchUnborn && !repo.config.any((e) => e.name == 'init.defaultbranch')) repo.setHead('refs/heads/main');
  return Git.locate(path);
}
