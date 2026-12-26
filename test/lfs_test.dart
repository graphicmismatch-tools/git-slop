// Git LFS against the real git-lfs program and a small LFS server. Skipped where git-lfs is missing.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:git_slop/git/lfs.dart';
import 'package:git_slop/git/models.dart';
import 'package:git_slop/git/native.dart';
import 'package:git_slop/git/remote.dart';
import 'package:git_slop/git/repo.dart';

final hasLfs = () {
  try {
    return Process.runSync('git', ['lfs', 'version']).exitCode == 0;
  } catch (_) {
    return false;
  }
}();

void main() {
  late Directory root;
  late String dir;
  final flag = CancelFlag();
  Session session([Map<String, (String, String)> logins = const {}]) => Session(home: root.path, passphrases: const {}, logins: logins, worked: {}, cancelFlag: flag.address);
  Git git() => Git(dir);
  String sh(List<String> args, [String? at]) {
    final r = Process.runSync('git', args, workingDirectory: at ?? dir, environment: {'HOME': root.path, 'USERPROFILE': root.path, 'GIT_TERMINAL_PROMPT': '0'});
    if (r.exitCode != 0) fail('git $args: ${r.stdout}${r.stderr}');
    return (r.stdout as String).trimRight();
  }

  Uint8List content(int seed, [int size = 300000]) => Uint8List.fromList([for (var i = 0; i < size; i++) (i * seed + i ~/ 251) & 255]);
  void write(String name, List<int> bytes) => File('$dir/$name').writeAsBytesSync(bytes);
  Uint8List read(String name) => File('$dir/$name').readAsBytesSync();

  setUpAll(() {
    root = Directory.systemTemp.createTempSync('git-slop-lfs');
    setNativeHome(root.path);
    File('${root.path}/.gitconfig').writeAsStringSync('[core]\n\tautocrlf = false\n'); // Git for Windows turns it on
    Git.setIdentity(root.path, 'Tester', 'tester@example.com');
    if (hasLfs) sh(['lfs', 'install', '--skip-repo'], root.path);
  });
  tearDownAll(() => root.deleteSync(recursive: true));
  setUp(() => dir = Git.init(root.createTempSync('repo').path));

  test('commits, branches, merges and stashes keep real files, and git-lfs agrees', () {
    final one = content(3), two = content(7);
    git().lfs.track('*.bin');
    git().lfs.track('*.bin');
    write('a.bin', one);
    write('empty.bin', const []);
    write('b.txt', utf8.encode('text\n'));
    if (!Platform.isWindows) Process.runSync('chmod', ['+x', '$dir/a.bin']);
    git().commit('first', everything: true);
    expect(sh(['cat-file', '-p', 'HEAD:a.bin']), 'version https://git-lfs.github.com/spec/v1\noid sha256:${sha256.convert(one)}\nsize ${one.length}');
    expect(sh(['lfs', 'ls-files', '-n']), 'a.bin');
    if (!Platform.isWindows) expect(sh(['ls-files', '-s', 'a.bin']), startsWith('100755'));
    expect(sh(['status', '--porcelain']), '');
    expect(git().changes(), isEmpty);
    sh(['lfs', 'fsck']);

    write('a.bin', two);
    expect(git().changes().single.kind, ChangeKind.modified);
    expect(git().diff(DiffSource.unstaged, 'a.bin').note, 'Git LFS file (300 KB → 300 KB)');
    git().createBranch('other', checkout: false);
    git().stashSave('wip');
    expect(read('a.bin'), one);
    git().stashApply(git().snapshot().stashes.single.sha, drop: true);
    expect(read('a.bin'), two);
    git().commit('second', everything: true);

    git().checkoutBranch('other');
    expect(read('a.bin'), one);
    if (!Platform.isWindows) expect(File('$dir/a.bin').statSync().mode & 0x40, isNot(0));
    expect([git().changes().length, sh(['status', '--porcelain'])], [0, '']);
    write('c.txt', utf8.encode('c\n'));
    git().commit('third', everything: true);

    // A file changed here and on the other branch: refused, with the user's version still in place.
    final mine = content(11);
    write('a.bin', mine);
    expect(() => translate(() => git().checkoutBranch('main')), throwsA(isA<GitError>().having((e) => e.message, 'm', contains('Local changes'))));
    expect(read('a.bin'), mine);
    git().discard(['a.bin']);
    expect(read('a.bin'), one);

    expect(git().merge('main'), isTrue);
    expect(read('a.bin'), two);
    expect(sh(['status', '--porcelain']), '');

    // Both sides change the file.
    write('a.bin', content(5));
    git().commit('ours', everything: true);
    git().checkoutBranch('main');
    write('a.bin', content(13));
    git().commit('theirs', everything: true);
    expect(git().merge('other'), isFalse);
    git().resolve('a.bin', ours: false);
    expect(read('a.bin'), content(5));
    git().commit('merged');
    expect(sh(['status', '--porcelain']), '');
    sh(['fsck', '--strict']);
    sh(['lfs', 'fsck']);
    expect(Directory('$dir/.git/git-slop-lfs').existsSync(), isFalse);
  }, skip: hasLfs ? null : 'git-lfs not found');

  test('transfers: upload, download, sign in, damage and folders', () async {
    // The batch API as the Git LFS specification describes it.
    final stored = <String, List<int>>{};
    var corrupt = false, puts = 0;
    final server = await HttpServer.bind('127.0.0.1', 0);
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((q) async {
      final body = await q.fold(BytesBuilder(), (b, d) => b..add(d)).then((b) => b.takeBytes());
      final oid = q.uri.pathSegments.last;
      if (q.uri.path.endsWith('/info/lfs/objects/batch')) {
        if (q.headers.value('authorization') != 'Basic ${base64.encode(utf8.encode('me:token'))}') {
          q.response.statusCode = 401;
        } else {
          final ask = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
          final op = ask['operation'] as String;
          q.response.write(jsonEncode({
            'objects': [
              for (final o in (ask['objects'] as List).cast<Map<String, dynamic>>())
                {
                  ...o,
                  if (op == 'download' && !stored.containsKey(o['oid'])) 'error': {'code': 404, 'message': 'gone'}
                  else if (op == 'download' || !stored.containsKey(o['oid']))
                    'actions': {
                      op: {'href': '$base/data/${o['oid']}', 'header': {'X-Key': 'k'}},
                      if (op == 'upload') 'verify': {'href': '$base/verify/${o['oid']}'},
                    },
                },
            ],
          }));
        }
      } else if (q.method == 'POST') {
        q.response.statusCode = stored.containsKey(oid) ? 200 : 404;
      } else if (q.headers.value('x-key') != 'k') {
        q.response.statusCode = 403;
      } else if (q.method == 'PUT') {
        puts++;
        stored[oid] = body;
      } else {
        q.response.add(corrupt ? [...stored[oid]!.reversed] : stored[oid]!);
      }
      await q.response.close();
    });
    addTearDown(() => server.close(force: true));
    final login = session({base: ('me', 'token')});

    git().lfs.track('*.bin');
    write('a.bin', content(3));
    git().commit('one', everything: true);
    write('a.bin', content(9));
    git().commit('two', everything: true);
    git().addRemote('origin', '$base/me/repo');
    await expectLater(git().lfs.push(session(), 'origin', ['refs/heads/main']), throwsA(isA<NeedLogin>()));
    await git().lfs.push(login, 'origin', ['refs/heads/main']);
    expect([stored.length, puts], [2, 2]);
    await git().lfs.push(login, 'origin', ['refs/heads/main']);
    expect(puts, 2);

    // A clone made without the content, as libgit2 leaves it.
    final source = dir;
    dir = '${root.path}/clone';
    cloneRepo(session(), source, dir);
    Git(dir).setRemoteUrl('origin', '$base/me/repo');
    expect(git().snapshot().lfsMissing, 1);
    expect(git().changes(), isEmpty);
    corrupt = true;
    await expectLater(git().lfs.pull(login), throwsA(isA<GitError>().having((e) => e.message, 'm', contains('damaged'))));
    expect(git().snapshot().lfsMissing, 1);
    corrupt = false;
    await git().lfs.pull(login);
    expect(read('a.bin'), content(9));
    expect([git().snapshot().lfsMissing, git().changes().length, sh(['status', '--porcelain'])], [0, 0, '']);

    // Missing on both sides: refuse to push a pointer nobody can resolve.
    stored.clear();
    git().lfs.object('${sha256.convert(content(9))}').deleteSync();
    git().addRemote('empty', '$base/me/empty');
    await expectLater(git().lfs.push(login, 'empty', ['refs/heads/main']), throwsA(isA<GitError>().having((e) => e.message, 'm', contains('neither'))));

    // A remote that is a folder on this device, read back by git-lfs.
    dir = source;
    final bare = '${root.path}/bare.git';
    sh(['init', '-q', '--bare', '-b', 'main', bare]);
    git().setRemoteUrl('origin', bare);
    await git().pushBranch(session(), 'main');
    sh(['clone', '-q', bare, '${root.path}/again']);
    expect(File('${root.path}/again/a.bin').readAsBytesSync(), content(9));
  }, skip: hasLfs ? null : 'git-lfs not found');

  test('pointers', () {
    const text = 'version https://git-lfs.github.com/spec/v1\noid sha256:4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393\nsize 12345\n';
    expect(utf8.decode(LfsPointer.parse(utf8.encode(text))!.bytes), text);
    expect(LfsPointer.parse(utf8.encode('${text}extra\n')), isNull);
    expect([fileSize(999), fileSize(1500), fileSize(250000000)], ['999 bytes', '1.5 KB', '250 MB']);
  });
}
