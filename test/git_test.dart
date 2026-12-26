// Exercises the git layer on real repositories and cross-checks results with the git command line.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:git2dart/git2dart.dart' show GitReset;
import 'package:git_slop/git/diff.dart';
import 'package:git_slop/git/graph.dart';
import 'package:git_slop/git/models.dart';
import 'package:git_slop/git/native.dart';
import 'package:git_slop/git/remote.dart';
import 'package:git_slop/git/repo.dart';

late Directory root;
late String dir;

Git get git => Git(dir); // always reopened, like the app does
void write(String name, String text) => File('$dir/$name')
  ..createSync(recursive: true)
  ..writeAsStringSync(text);
String read(String name) => File('$dir/$name').readAsStringSync();
String sh(String args) {
  final r = Process.runSync('git', args.split(' '), workingDirectory: dir, environment: {'HOME': root.path}, stdoutEncoding: utf8);
  if (r.exitCode != 0) fail('git $args: ${r.stderr}');
  return (r.stdout as String).trimRight();
}

String commit(String name, String text, [String? message]) {
  write(name, text);
  git.commit(message ?? 'change $name', everything: true);
  return sh('rev-parse HEAD');
}

Matcher failsWith(String part) => throwsA(isA<GitError>().having((e) => e.message, 'message', contains(part)));

/// Translates native errors the way [background] does.
void Function() plain(void Function() body) => () => translate(body);

void main() {
  setUpAll(() {
    root = Directory.systemTemp.createTempSync('git-slop-test');
    setNativeHome(root.path);
    File('${root.path}/.gitconfig').writeAsStringSync('[core]\n\tautocrlf = false\n'); // Git for Windows turns it on
    Git.setIdentity(root.path, 'Tester', 'tester@example.com');
  });
  tearDownAll(() => root.deleteSync(recursive: true));
  setUp(() => dir = Git.init(root.createTempSync('repo').path));

  test('identity is stored and read back', () => expect(Git.identity().name, 'Tester'));

  test('status, staging and committing agree with git', () {
    commit('a.txt', 'one\n');
    write('a.txt', 'two\n');
    write('sub/new [1].txt', 'x\n');
    File('$dir/gone.txt').writeAsStringSync('bye\n');
    git.stage(['gone.txt']);
    git.commit('gone');
    File('$dir/gone.txt').deleteSync();
    expect({for (final f in git.changes()) f.path: f.kind}, {
      'a.txt': ChangeKind.modified,
      'gone.txt': ChangeKind.deleted,
      'sub/new [1].txt': ChangeKind.added,
    });
    git.stage(['gone.txt', 'sub/new [1].txt']);
    expect(sh('diff --cached --name-status'), 'D\tgone.txt\nA\tsub/new [1].txt');
    git.unstage(['sub/new [1].txt']);
    expect(sh('diff --cached --name-status'), 'D\tgone.txt');
    git.discard([for (final f in git.changes()) f.path]);
    expect(sh('status --porcelain'), '');
    expect(read('a.txt'), 'one\n');
    expect(() => git.commit('empty'), failsWith('nothing to commit'));
  });

  test('first commit, amend and undo', () {
    write('a', '1\n');
    git.stage(['a']);
    git.unstage(['a']);
    expect(sh('status --porcelain'), '?? a');
    git.commit('first', everything: true);
    commit('a', '2\n', 'second');
    git.commit('second, better', amend: true);
    expect(sh('log --format=%s'), 'second, better\nfirst');
    expect(git.undoCommit(), 'second, better');
    expect(sh('status --porcelain'), 'M  a');
  });

  test('single lines can be staged, unstaged and discarded', () {
    commit('f', 'a\nb\nc\nd\n');
    write('f', 'a\nB\nc\nD\nE\n');
    var lines = git.diff(DiffSource.unstaged, 'f').hunks.expand((h) => h.lines);
    git.applySelection('f', {for (final l in lines) if (l.text.toLowerCase() == 'b') l.key}, LineAction.stage);
    expect(sh('show :f'), 'a\nB\nc\nd');
    expect(git.changes().single.staged && git.changes().single.unstaged, isTrue);

    git.stage(['f']);
    lines = git.diff(DiffSource.staged, 'f').hunks.expand((h) => h.lines);
    git.applySelection('f', {for (final l in lines) if (l.text == 'E') l.key}, LineAction.unstage);
    expect(sh('show :f'), 'a\nB\nc\nD');
    expect(sh('status --porcelain'), 'MM f');

    git.applySelection('f', {5}, LineAction.discard);
    expect(read('f'), 'a\nB\nc\nD\n');
  });

  test('staging part of a new file leaves the rest unstaged', () {
    commit('x', 'x\n');
    write('n', '1\n2\n3\n');
    git.applySelection('n', {2}, LineAction.stage);
    expect(sh('show :n'), '2');
    expect(sh('status --porcelain'), 'AM n');
  });

  test('line selection survives other encodings and missing final newlines', () {
    final a = latin1.encode('caf\u00e9\nx'), b = latin1.encode('caf\u00ea\nx\ny');
    expect(applyLines(a, b, (_) => true), b);
    expect(applyLines(a, b, (_) => false), a);
    expect(diffBytes(a, b).hunks, isNotEmpty);
    expect(diffBytes(Uint8List.fromList([0, 1]), a).note, contains('Binary'));
  });

  test('discarding a line keeps CRLF', () {
    sh('config core.autocrlf true');
    commit('w', 'a\r\nb\r\n');
    write('w', 'a\r\nb\r\nc\r\nd\r\n');
    git.applySelection('w', {3}, LineAction.discard);
    expect(read('w'), 'a\r\nb\r\nd\r\n');
  });

  test('branches, tags and safe deletion', () {
    commit('a', '1\n');
    git.createBranch('feature/x');
    final sha = commit('b', '2\n');
    git.createTag('v1', sha, '');
    git.createTag('v2', sha, 'Release');
    expect(sh('cat-file -t v1') + sh('cat-file -t v2'), 'committag');
    git.checkoutBranch('main');
    expect(File('$dir/b').existsSync(), isFalse);
    expect(() => git.deleteBranch('feature/x'), throwsA(isA<GitError>().having((e) => e.code, 'code', ErrorCode.unmerged)));
    git.renameBranch('feature/x', 'y');
    git.merge('y');
    git.deleteBranch('y');
    expect(git.snapshot().branches.single.sha, sha);
    expect(git.snapshot().tags.map((t) => t.name), ['v1', 'v2']);
  });

  test('checkout never overwrites local work', () {
    commit('a', '1\n');
    git.createBranch('other');
    commit('a', '2\n');
    commit('u', 'tracked\n');
    git.checkoutBranch('main');
    write('a', 'mine\n');
    expect(plain(() => git.checkoutBranch('other')), failsWith('Local changes'));
    write('a', '1\n');
    write('u', 'untracked\n');
    expect(plain(() => git.merge('other')), failsWith('Local changes'));
    expect(read('u'), 'untracked\n');
    expect(sh('rev-parse --abbrev-ref HEAD'), 'main');
  });

  void diverge() {
    commit('f', 'base\n');
    git.createBranch('other');
    commit('f', 'theirs\n', 'their change');
    git.checkoutBranch('main');
    commit('f', 'ours\n', 'our change');
  }

  test('merge: clean, conflicting, resolved and aborted', () {
    diverge();
    final before = sh('rev-parse HEAD');
    expect(git.merge('other'), isFalse);
    expect(git.snapshot().operation, Operation.merge);
    expect(read('f'), allOf(contains('<<<<<<<'), contains('>>>>>>> other')));
    expect(git.snapshot().message, "Merge 'other' into main");
    git.abort();
    expect([sh('rev-parse HEAD'), sh('status --porcelain'), read('f')], [before, '', 'ours\n']);

    git.merge('other');
    git.resolve('f', ours: false);
    expect(read('f'), 'theirs\n');
    git.commit('merged');
    expect(sh('rev-list --parents -1 HEAD').split(' ').length, 3);

    git.createBranch('clean', at: before);
    commit('g', 'g\n');
    git.checkoutBranch('main');
    expect(git.merge('clean'), isTrue);
    expect(sh('fsck'), isNot(contains('error')));
  });

  test('squash merge leaves staged changes and no second parent', () {
    commit('a', '1\n');
    git.createBranch('s');
    commit('b', 'b\n');
    commit('c', 'c\n');
    git.checkoutBranch('main');
    git.merge('s', squash: true);
    git.commit('squashed');
    expect(sh('rev-list --count HEAD'), '2');
    expect(read('c'), 'c\n');
  });

  test('cherry-pick keeps the author, revert undoes', () {
    commit('a', '1\n');
    git.createBranch('o');
    write('b', 'b\n');
    sh('add b');
    sh('-c user.name=Ann commit -q -m pick-me');
    final sha = sh('rev-parse HEAD');
    git.checkoutBranch('main');
    expect(git.cherryPick(sha), isTrue);
    expect(sh('log -1 --format=%an/%s'), 'Ann/pick-me');
    git.revert(sh('rev-parse HEAD'));
    expect(File('$dir/b').existsSync(), isFalse);
    expect(git.snapshot().operation, Operation.none);
  });

  test('interactive rebase: reorder, reword, squash, drop', () {
    final base = commit('base', '0\n');
    final a = commit('a', 'a\n', 'A'), b = commit('b', 'b\n', 'B'), c = commit('c', 'c\n', 'C'), d = commit('d', 'd\n', 'D');
    expect(git.rebaseCandidates(base).map((x) => x.summary), ['A', 'B', 'C', 'D']);
    expect(
      git.rebase(base, steps: [
        RebaseStep(c, StepAction.reword, message: 'C2'),
        RebaseStep(a, StepAction.pick),
        RebaseStep(d, StepAction.squash),
        RebaseStep(b, StepAction.drop),
      ]),
      isTrue,
    );
    expect(sh('log --format=%s'), 'A\nC2\nchange base');
    expect(sh('log -1 --format=%B'), 'A\n\nD');
    expect([sh('ls-files'), sh('status --porcelain'), sh('rev-parse --abbrev-ref HEAD')], ['a\nbase\nc\nd', '', 'main']);
  });

  test('rebase stops on conflicts, continues and aborts', () {
    diverge();
    commit('g', 'g\n', 'after');
    final before = sh('rev-parse HEAD');
    expect(git.rebase('other'), isFalse);
    expect(git.snapshot().operation, Operation.rebase);
    git.abort();
    expect([sh('rev-parse main'), sh('status --porcelain'), sh('rev-parse --abbrev-ref HEAD')], [before, '', 'main']);

    git.rebase('other');
    expect(() => git.continueRebase(), failsWith('Resolve'));
    write('f', 'both\n');
    git.stage(['f']);
    expect(git.continueRebase(), isTrue);
    expect(sh('log --format=%s'), 'after\nour change\ntheir change\nchange f');
    expect([read('f'), read('g'), sh('status --porcelain'), sh('rev-parse --abbrev-ref HEAD')], ['both\n', 'g\n', '', 'main']);
    expect(git.snapshot().operation, Operation.none);
  });

  test('stash keeps untracked files, and survives a conflicting pop', () {
    commit('a', '1\n');
    write('a', '2\n');
    write('new', 'n\n');
    git.stashSave('wip');
    expect(sh('status --porcelain'), '');
    git.stashApply(git.snapshot().stashes.single.sha, drop: true);
    expect([read('a'), read('new'), sh('stash list')], ['2\n', 'n\n', '']);

    git.stashSave('');
    commit('a', '3\n');
    try {
      git.stashApply(git.snapshot().stashes.single.sha, drop: true);
    } catch (_) {
      // refusing outright is fine too, as long as the stash is still there
    }
    expect(sh('stash list'), isNotEmpty);
  });

  test('history, search, file history, blame and reset', () {
    commit('a', '1\n', 'first');
    final second = commit('b', 'x\n', 'second');
    commit('a', '1\n2\n', 'third');
    expect(git.log().map((c) => c.summary), ['third', 'second', 'first']);
    expect(git.log(query: 'SECOND').single.sha, second);
    expect(git.log(file: 'a').map((c) => c.summary), ['third', 'first']);
    expect(git.blame('a').map((l) => l.text), ['1', '2']);
    expect(git.commitFiles(second).single.path, 'b');
    git.reset(second, GitReset.hard);
    expect(read('a'), '1\n');
  });

  test('hooks run, change commits and can refuse them', () async {
    void hook(String name, String body) {
      final f = File('$dir/.git/hooks/$name')
        ..createSync(recursive: true)
        ..writeAsStringSync('#!/bin/sh\n$body\n');
      if (!Platform.isWindows) Process.runSync('chmod', ['+x', f.path]);
    }

    hook('pre-commit', r'if grep -q bad a; then echo "a is bad"; exit 1; fi; echo formatted > b; git add b');
    hook('commit-msg', r'grep -q "#1" "$1" || echo "Ticket: #1" >> "$1"');
    hook('post-commit', 'echo x >> .git/after');
    hook('post-checkout', r'echo "$3" > .git/checked');
    write('a', 'bad\n');
    expect(() => git.commit('no', everything: true), throwsA(isA<GitError>().having((e) => e.code, 'code', ErrorCode.hook).having((e) => e.message, 'm', contains('a is bad'))));
    expect(git.snapshot().headSha, isNull);
    Git(dir, skipHooks: true).commit('forced', everything: true);
    commit('a', 'good\n', 'ünïcode');
    expect(sh('show -s --format=%B'), 'ünïcode\nTicket: #1');
    expect([sh('show HEAD:b'), sh('status --porcelain')], ['formatted', '']);
    expect(read('.git/after'), 'x\n');
    git.createBranch('topic');
    expect(read('.git/checked'), '1\n');

    // pre-push gets the remote and the refs, and stops the push.
    final bare = Directory('${root.path}/hooked.git')..createSync();
    sh('init -q --bare ${bare.path}');
    git.addRemote('origin', bare.path);
    hook('pre-push', r'cat > .git/pushed; test ! -e .git/no');
    write('.git/no', '');
    final flag = CancelFlag();
    final session = Session(home: root.path, passphrases: const {}, logins: const {}, worked: {}, cancelFlag: flag.address);
    await expectLater(git.pushBranch(session, 'topic'), throwsA(isA<GitError>().having((e) => e.code, 'code', ErrorCode.hook)));
    File('$dir/.git/no').deleteSync();
    await git.pushBranch(session, 'topic');
    expect(read('.git/pushed'), 'refs/heads/topic ${sh('rev-parse HEAD')} refs/heads/topic ${'0' * 40}\n');
  });

  test('signatures verify with git', () {
    for (final type in ['ed25519', 'rsa', 'ecdsa']) {
      dir = Git.init(root.createTempSync('signed').path);
      final key = '${root.path}/sign_$type';
      final passphrase = type == 'ed25519' ? 'pw' : ''; // unlocking is slow on purpose
      Process.runSync('ssh-keygen', ['-q', '-t', type, '-N', passphrase, '-f', key]);
      File('${root.path}/allowed').writeAsStringSync('tester@example.com ${File('$key.pub').readAsStringSync()}');
      sh('config gpg.ssh.allowedSignersFile ${root.path}/allowed');
      Git.setSigning(root.path, 'ssh', '$key.pub');
      expect(Git.signing(), (on: true, format: 'ssh', key: '$key.pub'));
      expect(git.expand('~/x').replaceAll(r'\', '/'), '${root.path}/x');
      write('a', '1\n');
      if (passphrase.isNotEmpty) expect(() => git.commit('locked', everything: true), throwsA(isA<NeedPassphrase>()));
      Git signed() => Git(dir, passphrases: {key: passphrase});
      signed().commit('öne', everything: true);
      signed().commit('öne, amended', amend: true);
      signed().createBranch('side', checkout: false);
      write('b', '1\n');
      signed().commit('two', everything: true);
      signed().checkoutBranch('side');
      write('c', '1\n');
      signed().commit('three', everything: true);
      expect(signed().merge('main'), isTrue);
      signed().createTag('v1', sh('rev-parse HEAD'), 'tägged');
      for (final sha in sh('rev-list HEAD').split('\n')) {
        sh('verify-commit $sha');
      }
      sh('verify-tag v1');
      sh('fsck --strict');
      signed().checkoutBranch('main');
      expect(signed().rebase('side~1'), isTrue);
      sh('verify-commit HEAD');
    }
    Git.setSigning(root.path, '', null);
    expect(Git.signing().on, isFalse);
  }, skip: Platform.isWindows ? 'needs ssh-keygen with known paths' : null);

  test('GPG signatures verify with git', () {
    final home = Directory('/tmp').createTempSync('gpg'); // agent sockets need a short path
    Process.runSync('chmod', ['700', home.path]);
    // Through a wrapper, so the test never touches the real key ring.
    final gpg = File('${home.path}/gpg.sh')..writeAsStringSync('#!/bin/sh\nexec gpg --homedir ${home.path} --batch "\$@"\n');
    Process.runSync('chmod', ['+x', gpg.path]);
    final made = Process.runSync(gpg.path, ['--passphrase', '', '--quick-gen-key', 'Tester <tester@example.com>', 'ed25519', 'sign']);
    expect(made.exitCode, 0, reason: '${made.stderr}');
    sh('config gpg.program ${gpg.path}');
    sh('config gpg.format openpgp');
    sh('config user.signingkey tester@example.com');
    sh('config commit.gpgsign true');
    commit('a', '1\n');
    sh('verify-commit HEAD');
    sh('config user.signingkey nobody@example.com');
    expect(() => commit('a', '2\n'), failsWith('Signing failed'));
    Process.runSync('gpgconf', ['--homedir', home.path, '--kill', 'all']);
    home.deleteSync(recursive: true);
  }, skip: Platform.isLinux && Process.runSync('which', ['gpg']).exitCode == 0 ? null : 'gpg not found');

  test('graph lanes join up', () {
    final rows = layoutGraph([
      (sha: 'm', parents: ['a', 'b']),
      (sha: 'a', parents: ['r']),
      (sha: 'b', parents: ['r']),
      (sha: 'r', parents: <String>[]),
    ]);
    expect(rows.map((r) => r.lane), [0, 0, 1, 0]);
    // Every line leaving the bottom of a row enters the top of the next one.
    for (var i = 0; i + 1 < rows.length; i++) {
      final out = {for (final e in rows[i].edges) if (e.kind != EdgeKind.top) e.to};
      final into = {for (final e in rows[i + 1].edges) if (e.kind != EdgeKind.bottom) e.from};
      expect(into, out, reason: 'row $i');
    }
  });
}
