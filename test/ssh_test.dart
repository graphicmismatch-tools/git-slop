// Talks to a real OpenSSH server on localhost. Skipped where sshd is missing (set SSHD to its path).
@TestOn('linux || mac-os')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:git_slop/git/models.dart';
import 'package:git_slop/git/native.dart';
import 'package:git_slop/git/remote.dart';
import 'package:git_slop/git/repo.dart';
import 'package:git_slop/git/ssh.dart';

final sshd = Platform.environment['SSHD'] ?? '/usr/sbin/sshd';

void main() {
  test('ssh config: first match wins, globs and negation', () {
    const text = '''
Host work !bad*
  HostName git.example.com
  Port 2222
  IdentityFile ~/.ssh/work
Host *
  User = fallback
  Port 22
Match user x
  Port 1
''';
    final home = Directory.systemTemp.createTempSync('cfg');
    File('${home.path}/.ssh/config')
      ..createSync(recursive: true)
      ..writeAsStringSync(text);
    final t = resolveSsh('work:me/repo.git', home.path);
    expect([t.url, t.identityFiles], ['ssh://fallback@git.example.com:2222/me/repo.git', ['${home.path}/.ssh/work']]);
    expect(resolveSsh('git@github.com:me/repo.git', home.path).url, 'git@github.com:me/repo.git');
    expect(isSshUrl('https://x/y') || isSshUrl('/tmp/x') || isSshUrl(r'C:\x'), isFalse);
    home.deleteSync(recursive: true);
  });

  group('against sshd', () {
    late Directory root;
    late String home, server;
    late int port;
    Process? daemon;
    final log = StringBuffer();
    final flag = CancelFlag();
    final passphrases = <String, String>{}, worked = <String, String>{};

    Session session() => Session(home: home, passphrases: passphrases, logins: const {}, worked: worked, cancelFlag: flag.address);
    String run(String exe, List<String> args, [String? dir]) {
      final r = Process.runSync(exe, args, workingDirectory: dir, environment: {'HOME': home});
      if (r.exitCode != 0) fail('$exe $args: ${r.stderr}');
      return (r.stdout as String).trim();
    }

    void authorize(SshKey k) => File('${root.path}/authorized').writeAsStringSync('${k.publicKey}\n');
    Future<void> start(String hostKey) async {
      daemon?.kill();
      await daemon?.exitCode;
      daemon = await Process.start(sshd, [
        '-D', '-e', '-f', '/dev/null', '-p', '$port', '-h', hostKey, //
        for (final o in ['ListenAddress=127.0.0.1', 'PidFile=none', 'UsePAM=no', 'StrictModes=no', 'PasswordAuthentication=no', 'LogLevel=VERBOSE', 'KbdInteractiveAuthentication=no', 'AuthorizedKeysFile=${root.path}/authorized'])
          ...['-o', o],
      ]);
      daemon!.stderr.transform(utf8.decoder).listen(log.write);
      for (var i = 0; ; i++) {
        try {
          (await Socket.connect('127.0.0.1', port)).destroy();
          return;
        } catch (_) {
          if (i > 50) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    }

    setUpAll(() async {
      root = Directory.systemTemp.createTempSync('git-slop-ssh');
      home = '${root.path}/home';
      Directory(home).createSync();
      setNativeHome(home);
      Git.setIdentity(home, 'Tester', 'tester@example.com');
      final s = await ServerSocket.bind('127.0.0.1', 0);
      port = s.port;
      await s.close();
      for (final n in ['host1', 'host2']) {
        run('ssh-keygen', ['-q', '-t', 'ed25519', '-N', '', '-f', '${root.path}/$n']);
      }
      server = '${root.path}/server.git';
      run('git', ['init', '-q', '--bare', '-b', 'main', server]);
      await start('${root.path}/host1');
    });
    tearDownAll(() async {
      daemon?.kill();
      root.deleteSync(recursive: true);
    });

    test('keys, trust, clone, push, tags and force', () async {
      addTearDown(() => printOnFailure('sshd said:\n$log'));
      final url = 'ssh://${Platform.environment['USER']}@127.0.0.1:$port$server';
      final work = '${root.path}/work';

      // With keys in an agent there is something to offer, so the unknown host comes up first.
      if (Process.runSync('ssh-add', ['-l']).exitCode != 0) {
        expect(() => cloneRepo(session(), url, work), throwsA(isA<GitError>().having((e) => e.message, 'm', contains('No SSH key'))));
      }

      final plain = generateKey(home, 'id_ed25519', 'me@test', '');
      expect(FileStat.statSync('$home/.ssh/id_ed25519').modeString(), 'rw-------');
      expect(run('ssh-keygen', ['-y', '-f', '$home/.ssh/id_ed25519']), plain.publicKey);
      expect(() => generateKey(home, 'id_ed25519', '', ''), throwsA(isA<GitError>()));
      authorize(plain);

      // An unknown server is refused until its key is trusted.
      late UnknownHost unknown;
      try {
        cloneRepo(session(), url, work);
        fail('trusted an unknown host');
      } on UnknownHost catch (e) {
        unknown = e;
      }
      expect(unknown.changed, isFalse);
      expect(run('ssh-keygen', ['-lf', '${root.path}/host1.pub']), contains(unknown.fingerprint));
      trustHost(home, unknown);
      cloneRepo(session(), url, work);

      Git git() => Git(work);
      File('$work/a').writeAsStringSync('1\n');
      git().commit('first', everything: true);
      await git().pushBranch(session(), 'main');
      expect(git().snapshot().branch!.upstream, 'origin/main');

      // One connection per operation, whatever the agent holds: OpenSSH servers block clients that keep
      // connecting without getting in.
      Future<int> connections() async {
        await Future<void>.delayed(const Duration(milliseconds: 300)); // for the log to arrive
        return 'Connection from'.allMatches('$log').length;
      }

      final before = await connections();
      git().fetch(session());
      expect(await connections(), before + 1);

      final sha = run('git', ['rev-parse', 'HEAD'], work);
      git().createTag('v1', sha, 'one');
      git().createTag('v2', sha, '');
      await git().pushTag(session(), 'origin', 'v1');
      expect(run('git', ['tag'], server), 'v1');
      expect(await git().pushAllTags(session(), 'origin'), 1);
      await git().deleteRemoteRef(session(), 'origin', 'refs/tags/v1');
      expect(run('git', ['tag'], server), 'v2');

      // Someone else pushes.
      final other = '${root.path}/other';
      run('git', ['clone', '-q', server, other]);
      File('$other/b').writeAsStringSync('b\n');
      run('git', ['add', '.'], other);
      run('git', ['commit', '-qm', 'theirs'], other);
      run('git', ['push', '-q'], other);

      File('$work/c').writeAsStringSync('c\n');
      git().commit('ours', everything: true);
      await expectLater(git().pushBranch(session(), 'main'), throwsA(anything));
      await expectLater(git().pushBranch(session(), 'main', force: true), throwsA(isA<GitError>().having((e) => e.message, 'm', contains('Someone else'))));
      git().fetch(session());
      expect(git().snapshot().branch!.behind, 1);
      expect(git().integrate(rebase: true), isTrue);
      await git().pushBranch(session(), 'main');
      git().commit('ours, amended', amend: true);
      await git().pushBranch(session(), 'main', force: true);
      expect(run('git', ['log', '--format=%s', 'main'], server), 'ours, amended\ntheirs\nfirst');

      // Commands on the server, which is how SSH remotes hand out Git LFS logins.
      final target = resolveSsh(url, home);
      expect(await sshRun(session(), target, 'echo hello'), 'hello\n');
      expect(await sshRun(session(), target, 'exit 3'), isNull);

      git().createBranch('topic');
      await git().pushBranch(session(), 'topic');
      await git().deleteRemoteBranch(session(), 'origin/topic');
      expect(run('git', ['branch', '--format=%(refname:short)'], server), 'main');
      expect(git().snapshot().remoteBranches.map((b) => b.name), ['origin/main']);

      // A passphrase is requested for a locked key, and works with every common key type.
      for (final type in ['ed25519', 'rsa', 'ecdsa']) {
        await start('${root.path}/host1'); // forgets the logins that fail here on purpose
        for (final k in listKeys(home)) {
          deleteKey(home, k.name);
        }
        run('ssh-keygen', ['-q', '-t', type, '-N', 'secret', '-f', '${root.path}/$type']);
        final pem = File('${root.path}/$type').readAsStringSync();
        expect(() => importKey(home, 'mine', pem, 'wrong'), throwsA(isA<GitError>()));
        final key = importKey(home, 'mine', pem, 'secret');
        authorize(key);
        passphrases.clear();
        expect(() => git().fetch(session()), throwsA(isA<NeedPassphrase>()), reason: type);
        await expectLater(sshRun(session(), resolveSsh(url, home), 'true'), throwsA(isA<NeedPassphrase>()));
        passphrases['$home/.ssh/mine'] = 'secret';
        git().fetch(session());
        expect(await sshRun(session(), resolveSsh(url, home), 'echo $type'), '$type\n');
      }
      await start('${root.path}/host1');
      deleteKey(home, 'mine');
      final locked = generateKey(home, 'mine', 'x', 'pass phrase');
      expect(run('ssh-keygen', ['-y', '-P', 'pass phrase', '-f', '$home/.ssh/mine']).split(' ')[1], locked.publicKey.split(' ')[1]);
      authorize(locked);
      passphrases['$home/.ssh/mine'] = 'pass phrase';
      git().fetch(session());

      // An alias from ~/.ssh/config, run on another isolate like the app does.
      File('$home/.ssh/config').writeAsStringSync('Host box\n HostName 127.0.0.1\n Port $port\n User ${Platform.environment['USER']}\n IdentityFile ~/.ssh/mine\n');
      final s = session(), path = '${root.path}/alias';
      await background((a) => cloneRepo(a.$1, a.$2, a.$3), (s, 'box:$server', path));
      expect(run('git', ['remote', 'get-url', 'origin'], path), 'box:$server');

      authorize(plain);
      expect(() => git().fetch(session()), throwsA(isA<GitError>().having((e) => e.message, 'm', contains('none of your SSH keys'))));
      authorize(locked);

      flag.cancel();
      expect(() => cloneRepo(session(), url, '${root.path}/cancelled'), throwsA(isA<GitError>().having((e) => e.code, 'c', ErrorCode.cancelled)));
      flag.clear();

      // The server's key changes: that must be reported as a change, not as a new host.
      await start('${root.path}/host2');
      expect(() => git().fetch(session()), throwsA(isA<UnknownHost>().having((e) => e.changed, 'changed', isTrue)));
      await expectLater(sshRun(session(), resolveSsh(url, home), 'true'), throwsA(isA<UnknownHost>().having((e) => e.changed, 'changed', isTrue)));
    });
  }, skip: File(sshd).existsSync() ? null : 'sshd not found');
}
