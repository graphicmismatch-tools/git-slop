import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart' show SSHKeyPair;
import 'package:path/path.dart' as p;

import 'models.dart';
import 'repo.dart';
import 'ssh.dart';

typedef Signer = String Function(String payload);

/// How this repository's git config says to sign, or null when [flag] (`commit.gpgsign`, `tag.gpgsign`) is off.
/// Throws [NeedPassphrase] right away for a locked key, so nothing has happened yet when the user is asked.
Signer? signerFor(Git git, String flag, Map<String, String> passphrases) {
  if (!git.flag(flag)) return null;
  final format = git.setting('gpg.format', 'openpgp'), key = git.setting('user.signingkey');
  if (format != 'ssh') {
    if (Platform.isAndroid) throw const GitError('GPG signing does not work on Android. Choose an SSH key under Commit signing.');
    final fallback = format == 'x509' ? 'gpgsm' : 'gpg';
    final program = git.setting('gpg.$format.program', git.setting('gpg.program', fallback));
    final who = key.isEmpty ? Git.identity().email : key;
    return (payload) => _withFile(git, payload, (file) => _run(program, ['-bsa', '-u', who, '-o', '-', file]));
  }

  if (key.isEmpty) throw const GitError('Commits are set to be signed, but no key is chosen. Pick one under Commit signing.');
  final literal = key.startsWith('ssh-') || key.startsWith('key::');
  final path = git.expand(key), private = File(path.endsWith('.pub') ? path.substring(0, path.length - 4) : path);
  if (!literal && private.existsSync()) {
    final pem = private.readAsStringSync(), passphrase = passphrases[private.path];
    var locked = false;
    try {
      locked = SSHKeyPair.isEncryptedPem(pem);
    } catch (_) {
      // Not a format we read. ssh-keygen gets its chance below.
    }
    if (locked && passphrase == null) throw NeedPassphrase(private.path);
    try {
      final pair = unlockKey(pem, passphrase ?? '');
      return (payload) => sshSignature(pair, utf8.encode(payload));
    } on GitError {
      if (Platform.isAndroid) rethrow; // hardware keys, for example
    }
  }
  if (Platform.isAndroid) throw GitError('The signing key $key is not on this device. Pick another under Commit signing.');
  // The private half is in the agent or on a security key, which OpenSSH knows how to reach.
  final program = git.setting('gpg.ssh.program', 'ssh-keygen');
  return (payload) => _withFile(git, payload, (file) {
    var keyFile = path;
    if (literal) keyFile = (File('$file.pub')..writeAsStringSync('${key.replaceFirst('key::', '')}\n')).path;
    _run(program, ['-Y', 'sign', '-n', 'git', '-f', keyFile, file]);
    return File('$file.sig').readAsStringSync();
  });
}

String _withFile(Git git, String payload, String Function(String path) run) {
  final dir = Directory(git.r.path).createTempSync('git-slop-sign');
  try {
    return run((File(p.join(dir.path, 'payload'))..writeAsStringSync(payload)).path);
  } finally {
    dir.deleteSync(recursive: true);
  }
}

String _run(String program, List<String> args) {
  final ProcessResult result;
  try {
    result = Process.runSync(program, args);
  } on ProcessException {
    throw GitError('Commits are set to be signed, but $program was not found');
  }
  if (result.exitCode != 0) throw GitError('Signing failed, so nothing was committed.\n\n${(result.stderr as String).trim()}');
  return result.stdout as String;
}

/// The signature format of `ssh-keygen -Y sign`, described in OpenSSH's PROTOCOL.sshsig.
String sshSignature(SSHKeyPair pair, Uint8List message) {
  Uint8List string(List<int> bytes) => (BytesBuilder()
        ..add((ByteData(4)..setUint32(0, bytes.length)).buffer.asUint8List())
        ..add(bytes))
      .takeBytes();
  final context = [...string(ascii.encode('git')), ...string(const []), ...string(ascii.encode('sha512'))];
  final magic = ascii.encode('SSHSIG');
  final signature = pair.sign(Uint8List.fromList([...magic, ...context, ...string(sha512.convert(message).bytes)]));
  final blob = base64.encode([...magic, 0, 0, 0, 1, ...string(pair.toPublicKey().encode()), ...context, ...string(signature.encode())]);
  final lines = [for (var i = 0; i < blob.length; i += 70) blob.substring(i, i + 70 > blob.length ? blob.length : i + 70)];
  return '-----BEGIN SSH SIGNATURE-----\n${lines.join('\n')}\n-----END SSH SIGNATURE-----\n';
}
