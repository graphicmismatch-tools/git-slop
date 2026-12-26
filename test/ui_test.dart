import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:git_slop/main.dart';
import 'package:git_slop/git/models.dart';
import 'package:git_slop/state.dart';
import 'package:git_slop/ui/theme.dart';
import 'package:material_ui/material_ui.dart' hide Tab;

void main() {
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
