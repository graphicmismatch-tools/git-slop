import 'dart:io';

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:git_slop/main.dart';
import 'package:git_slop/git/models.dart';
import 'package:git_slop/state.dart';
import 'package:git_slop/ui/dialogs.dart';
import 'package:git_slop/ui/theme.dart';
import 'package:material_ui/material_ui.dart' hide Tab;
import 'package:path/path.dart' as p;

class _Picker extends FileSelectorPlatform {
  _Picker(this.path);
  final String path;
  @override
  Future<String?> getDirectoryPath({String? initialDirectory, String? confirmButtonText}) async => path;
  @override
  Future<String?> getDirectoryPathWithOptions(FileDialogOptions options) async => path;
}

class _App extends AppState {
  _App(String dir) : super(home: dir, dataDir: dir, cloneDir: p.join(dir, 'clones'));
  (String, String)? cloned;
  @override
  Future<bool> clone(String url, String path) async {
    cloned = (url, path);
    return true;
  }
}

void main() {
  testWidgets('Clone goes to exactly the folder shown', (tester) async {
    final root = Directory.systemTemp.createTempSync('slop');
    addTearDown(() => root.deleteSync(recursive: true));
    String at(String a, [String? b]) => p.join(root.path, a, b);
    Directory(at('empty')).createSync();
    Directory(at('full', 'x')).createSync(recursive: true);
    final app = _App(root.path);
    await tester.pumpWidget(MaterialApp(
      theme: slopTheme(Brightness.light),
      home: Scaffold(body: Builder(builder: (c) => TextButton(onPressed: () => showClone(c, app), child: const Text('go')))),
    ));
    final url = find.byType(TextField).first, folder = find.byType(TextField).last;
    String shown() => tester.widget<TextField>(folder).controller!.text;
    Future<void> pick(String path) async {
      FileSelectorPlatform.instance = _Picker(path);
      await tester.tap(find.byTooltip('Choose a folder'));
      await tester.pumpAndSettle();
    }

    Future<void> submit() async {
      await tester.tap(find.widgetWithText(FilledButton, 'Clone'));
      await tester.pumpAndSettle();
    }

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    await submit(); // nothing typed yet, so nothing happens
    await tester.enterText(url, 'git@host:you/project.git');
    expect(shown(), at('clones', 'project'));
    await pick(at('full'));
    expect(shown(), at('full', 'project'));
    await pick(at('empty'));
    expect(shown(), at('empty'));
    await tester.enterText(folder, 'relative');
    await submit();
    expect(find.text('Enter the full path'), findsOneWidget);
    await tester.enterText(folder, at('full'));
    await submit();
    expect(find.textContaining('not an empty folder'), findsOneWidget);
    expect(app.cloned, isNull);
    await tester.enterText(folder, '~/deep/My Place');
    await tester.enterText(url, 'git@host:you/other.git'); // a typed folder stays
    await submit();
    expect(app.cloned, ('git@host:you/other.git', at('deep', 'My Place')));
  });


  testWidgets('F1 opens the help, and every topic fits', (tester) async {
    final app = AppState(home: Directory.systemTemp.path, dataDir: Directory.systemTemp.path, cloneDir: Directory.systemTemp.path)
      ..repo = const RepoState(
        path: '/x', head: 'main', headSha: null, detached: false, operation: Operation.none, message: '', branches: [], //
        remoteBranches: [], tags: [], remotes: [], stashes: [], files: [], warnings: [],
      );
    await tester.pumpWidget(MaterialApp(theme: slopTheme(Brightness.light), home: Scaffold(body: RepoPage(app))));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.f1);
    await tester.pumpAndSettle();
    expect(find.text('Getting started'), findsOneWidget);
    for (final topic in ['Finding commands', 'SSH keys and signing in', 'Large files (Git LFS)', 'Hooks']) {
      await tester.scrollUntilVisible(find.text(topic), 100, scrollable: find.byType(Scrollable).last);
      await tester.tap(find.text(topic));
      await tester.pumpAndSettle();
    }
    expect(find.textContaining('scripts a project runs'), findsOneWidget);
  });
}
