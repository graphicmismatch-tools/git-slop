import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:path/path.dart' as p;
import 'package:pinenacl/ed25519.dart' show ByteListExtension, SigningKey;

import 'models.dart';

/// Where a git URL really leads once ~/.ssh/config is taken into account.
class SshTarget {
  const SshTarget(this.url, this.user, this.host, this.port, this.path, this.identityFiles, this.alias);
  final String url, user, host, path;

  /// The host as written in the URL, which is what ~/.ssh/config goes by.
  final String alias;
  final int port;
  final List<String> identityFiles;
}

final _scp = RegExp(r'^(?:([^@/\s]+)@)?(\[[^\]]+\]|[^:/\s]+):(?!//)(.+)$');

bool isSshUrl(String url) =>
    url.startsWith('ssh://') || url.startsWith('git+ssh://') || (!url.contains('://') && !RegExp(r'^[A-Za-z]:[\\/]').hasMatch(url) && _scp.hasMatch(url));

SshTarget resolveSsh(String url, String home) {
  String? user;
  String host, path;
  int? port;
  final scp = !url.contains('://');
  if (scp) {
    final m = _scp.firstMatch(url)!;
    user = m[1];
    host = m[2]!.replaceAll(RegExp(r'[\[\]]'), '');
    path = m[3]!;
  } else {
    final u = Uri.parse(url.replaceFirst('git+ssh://', 'ssh://'));
    user = u.userInfo.isEmpty ? null : Uri.decodeComponent(u.userInfo.split(':').first);
    host = u.host;
    port = u.hasPort ? u.port : null;
    path = u.path;
  }
  final file = File(p.join(home, '.ssh', 'config'));
  final config = file.existsSync() ? sshConfig(file.readAsStringSync(), host) : const <String, List<String>>{};
  final realHost = config['hostname']?.first.replaceAll('%h', host) ?? host;
  final realUser = user ?? config['user']?.first ?? 'git';
  final realPort = port ?? int.tryParse(config['port']?.first ?? '') ?? 22;
  final shown = realHost.contains(':') ? '[$realHost]' : realHost;
  // user@host:path is relative to the home folder, which ssh:// URLs cannot express everywhere. Git hosts
  // treat both the same, so the short form is only given up when a port is needed.
  final real = scp && realPort == 22
      ? '$realUser@$shown:$path'
      : 'ssh://${Uri.encodeComponent(realUser)}@$shown:$realPort${path.startsWith('/') ? '' : '/'}$path';
  final keys = [
    for (final f in config['identityfile'] ?? const <String>[])
      f.replaceFirst(RegExp(r'^~(?=[/\\])'), home).replaceAll('%d', home).replaceAll('%h', realHost).replaceAll('%r', realUser),
  ];
  return SshTarget(real, realUser, realHost, realPort, path, keys, host);
}

/// The settings `~/.ssh/config` gives [host]. As in OpenSSH, the first value found wins.
// ponytail: Host blocks only. Include, Match, ProxyJump and ProxyCommand are ignored; libssh2 cannot proxy anyway.
Map<String, List<String>> sshConfig(String text, String host) {
  final out = <String, List<String>>{};
  var active = true;
  for (final raw in const LineSplitter().convert(text)) {
    final m = RegExp(r'^\s*([A-Za-z]+)(?:\s*=\s*|\s+)(.+?)\s*$').firstMatch(raw);
    if (m == null) continue;
    final key = m[1]!.toLowerCase(), value = m[2]!;
    if (key == 'host') {
      final patterns = value.replaceAll('"', '').split(RegExp(r'\s+'));
      active = patterns.any((x) => !x.startsWith('!') && _glob(x, host)) && !patterns.any((x) => x.startsWith('!') && _glob(x.substring(1), host));
    } else if (key == 'match') {
      active = false;
    } else if (active) {
      final clean = value.replaceAll('"', '');
      if (key == 'identityfile') {
        (out[key] ??= []).add(clean);
      } else {
        out.putIfAbsent(key, () => [clean]);
      }
    }
  }
  return out;
}

bool _glob(String pattern, String s) =>
    RegExp('^${RegExp.escape(pattern).replaceAll(r'\*', '.*').replaceAll(r'\?', '.')}\$', caseSensitive: false).hasMatch(s);

/// A server key that known_hosts does not vouch for.
class UnknownHost implements Exception {
  const UnknownHost(this.host, this.port, this.type, this.blob, {required this.changed});
  final String host, type;
  final int port;
  final Uint8List blob;

  /// Another key of the same type is on record, which is what an interception looks like.
  final bool changed;
  String get fingerprint => 'SHA256:${base64.encode(sha256.convert(blob).bytes).replaceAll('=', '')}';
}

File _knownHosts(String home) => File(p.join(home, '.ssh', 'known_hosts'));
String _hostName(String host, int port) => port == 22 ? host : '[$host]:$port';

UnknownHost inspectHost(String home, String host, int port, Uint8List blob) {
  final length = ByteData.sublistView(blob).getUint32(0);
  final type = ascii.decode(blob.sublist(4, 4 + length));
  final file = _knownHosts(home), name = _hostName(host, port);
  final changed = file.existsSync() &&
      file.readAsLinesSync().any((line) {
        final f = line.trim().split(RegExp(r'\s+'));
        return f.length >= 3 && !f[0].startsWith('#') && !f[0].startsWith('@') && f[1] == type && _hostMatches(f[0], name);
      });
  return UnknownHost(host, port, type, blob, changed: changed);
}

bool _hostMatches(String field, String name) {
  if (field.startsWith('|1|')) {
    final parts = field.split('|');
    return base64.encode(Hmac(sha1, base64.decode(parts[2])).convert(utf8.encode(name)).bytes) == parts[3];
  }
  return field.split(',').any((x) => _glob(x, name));
}

void trustHost(String home, UnknownHost h) {
  final file = _knownHosts(home);
  _sshDir(home);
  final old = file.existsSync() ? file.readAsStringSync() : '';
  final gap = old.isEmpty || old.endsWith('\n') ? '' : '\n';
  file.writeAsStringSync('$gap${_hostName(h.host, h.port)} ${h.type} ${base64.encode(h.blob)}\n', mode: FileMode.append);
}

class SshKey {
  const SshKey(this.name, this.publicKey);
  final String name, publicKey;
}

Directory _sshDir(String home) {
  final dir = Directory(p.join(home, '.ssh'));
  if (!dir.existsSync()) {
    dir.createSync(recursive: true);
    if (!Platform.isWindows) Process.runSync('chmod', ['700', dir.path]);
  }
  return dir;
}

List<SshKey> listKeys(String home) {
  final dir = Directory(p.join(home, '.ssh'));
  if (!dir.existsSync()) return const [];
  return [
    for (final f in dir.listSync().whereType<File>())
      if (f.path.endsWith('.pub') && File(f.path.substring(0, f.path.length - 4)).existsSync())
        SshKey(p.basenameWithoutExtension(f.path), f.readAsStringSync().trim()),
  ]..sort((a, b) => a.name.compareTo(b.name));
}

SshKey generateKey(String home, String name, String comment, String passphrase) {
  final key = SigningKey.generate(); // TweetNaCl Ed25519, seeded by the system's secure random
  final pair = OpenSSHEd25519KeyPair(key.verifyKey.asTypedList, key.asTypedList, comment);
  return _saveKey(home, name, pair.toPem(passphrase: passphrase.isEmpty ? null : passphrase), _publicLine(pair, comment));
}

/// Stores an existing private key as it is, keeping its passphrase.
SshKey importKey(String home, String name, String pem, String passphrase) {
  final text = '${pem.trim().replaceAll('\r\n', '\n')}\n';
  return _saveKey(home, name, text, _publicLine(unlockKey(text, passphrase), name));
}

/// Throws a [GitError] when the text is not a key or the passphrase is wrong.
SSHKeyPair unlockKey(String pem, String passphrase) {
  final bool locked;
  try {
    locked = SSHKeyPair.isEncryptedPem(pem);
  } catch (_) {
    throw const GitError('That is not a private key git-slop can read');
  }
  try {
    return SSHKeyPair.fromPem(pem, locked ? passphrase : null).first;
  } catch (_) {
    throw GitError(locked ? 'Wrong passphrase' : 'That is not a private key git-slop can read');
  }
}

String publicLineOf(SSHKeyPair pair) => _publicLine(pair, '').trim();
String _publicLine(SSHKeyPair pair, String comment) {
  final blob = pair.toPublicKey().encode();
  final type = ascii.decode(blob.sublist(4, 4 + ByteData.sublistView(blob).getUint32(0)));
  return '$type ${base64.encode(blob)} $comment';
}

SshKey _saveKey(String home, String name, String pem, String publicLine) {
  if (!RegExp(r'^[A-Za-z0-9_-][A-Za-z0-9._-]*$').hasMatch(name) || name.endsWith('.pub') || const ['config', 'known_hosts', 'authorized_keys'].contains(name)) {
    throw const GitError('Key names can use letters, digits, dots, dashes and underscores');
  }
  final dir = _sshDir(home), file = File(p.join(dir.path, name)), pub = File(p.join(dir.path, '$name.pub'));
  if (file.existsSync() || pub.existsSync()) throw GitError('A key named $name already exists');
  file.createSync(exclusive: true);
  // Restrict the empty file before the key goes in, so it is never readable by others.
  if (!Platform.isWindows) {
    final chmod = Process.runSync('chmod', ['600', file.path]);
    if (chmod.exitCode != 0) {
      file.deleteSync();
      throw const GitError('Could not restrict access to the key file, so it was not saved');
    }
  }
  file.writeAsStringSync(pem, flush: true);
  pub.writeAsStringSync('$publicLine\n');
  return SshKey(name, publicLine);
}

void deleteKey(String home, String name) {
  File(p.join(home, '.ssh', name)).deleteSync();
  File(p.join(home, '.ssh', '$name.pub')).deleteSync();
}
