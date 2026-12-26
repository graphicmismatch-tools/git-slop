import 'dart:io';

import 'package:material_ui/material_ui.dart' hide Tab;
import 'package:flutter/services.dart';
import 'package:git2dart/git2dart.dart' show Libgit2;
import 'package:git2dart_binaries/git2dart_binaries.dart' show AndroidSSLHelper;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

import 'git/native.dart';
import 'state.dart';
import 'ui/changes.dart';
import 'ui/commands.dart';
import 'ui/common.dart';
import 'ui/dialogs.dart';
import 'ui/history.dart';
import 'ui/mpv.dart';
import 'ui/sidebar.dart';
import 'ui/theme.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  setUpVideo();
  final data = await getApplicationSupportDirectory();
  final String home, clones;
  if (Platform.isAndroid) {
    home = data.path; // private to the app, so keys cannot be read by others
    setNativeHome(home);
    Libgit2.setSSLCertLocations(file: await AndroidSSLHelper.initialize());
    // Files in shared storage belong to a system user, which git's ownership check would reject.
    Libgit2.ownerValidation = false;
    clones = await Permission.manageExternalStorage.isGranted ? sharedCloneDir : p.join((await getExternalStorageDirectory() ?? data).path, 'repositories');
  } else {
    home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE']!; // the order git uses on Windows
    clones = p.join(home, 'git-slop');
  }
  final app = AppState(home: home, dataDir: data.path, cloneDir: clones)..load();
  runApp(SlopApp(app));
  if (args.isNotEmpty) await app.open(args.first);
}

class SlopApp extends StatefulWidget {
  const SlopApp(this.app, {super.key});
  final AppState app;
  @override
  State<SlopApp> createState() => _SlopAppState();
}

class _SlopAppState extends State<SlopApp> {
  final navigator = GlobalKey<NavigatorState>();
  final messenger = GlobalKey<ScaffoldMessengerState>();
  AppState get app => widget.app;

  // Files are usually edited elsewhere, so look again whenever the window comes back.
  late final lifecycle = AppLifecycleListener(onResume: () => app.busy == null ? app.refresh() : null);

  @override
  void initState() {
    super.initState();
    lifecycle;
    app.ask = (title, {message, fields = const [], ok = 'OK', danger = false}) =>
        askDialog(navigator.currentContext!, title, message: message, fields: fields, ok: ok, danger: danger);
    app.notify = (message, {error = false}) {
      if (error) {
        showDialog<void>(
          context: navigator.currentContext!,
          builder: (context) => AlertDialog(
            title: const Text('That did not work', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
            content: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 460), child: SingleChildScrollView(child: SelectableText(message))),
            actions: [FilledButton(autofocus: true, onPressed: () => Navigator.pop(context), child: const Text('OK'))],
          ),
        );
      } else {
        messenger.currentState!
          ..clearSnackBars()
          ..showSnackBar(SnackBar(content: Text(message), width: 420, duration: const Duration(seconds: 3)));
      }
    };
  }

  @override
  void dispose() {
    lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'git-slop',
    debugShowCheckedModeBanner: false,
    navigatorKey: navigator,
    scaffoldMessengerKey: messenger,
    theme: slopTheme(Brightness.light),
    darkTheme: slopTheme(Brightness.dark),
    home: ListenableBuilder(listenable: app, builder: (context, _) => app.repo == null ? StartPage(app) : RepoPage(app)),
  );
}

class StartPage extends StatelessWidget {
  const StartPage(this.app, {super.key});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    Future<void> pick(String confirm, Future<void> Function(String) then) async {
      final path = await pickFolder(context, app, confirm);
      if (path != null) await then(path);
    }

    return Scaffold(
      body: SafeArea(
        child: Column(children: [
          _BusyBar(app),
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: ListView(shrinkWrap: true, padding: const EdgeInsets.all(24), children: [
                  Row(children: [
                    const Logo(size: 40),
                    const SizedBox(width: 14),
                    const Expanded(child: Text('git-slop', style: TextStyle(fontSize: 30, fontWeight: FontWeight.w700, letterSpacing: -.6))),
                    MenuButton(commands: Commands(context, app).settings, icon: Icons.settings_outlined, tooltip: 'Settings'),
                  ]),
                  const SizedBox(height: 24),
                  Wrap(spacing: 10, runSpacing: 10, children: [
                    FilledButton.icon(onPressed: () => showClone(context, app), icon: const Icon(Icons.download, size: 18), label: const Text('Clone')),
                    OutlinedButton.icon(onPressed: () => pick('Open', app.open), icon: const Icon(Icons.folder_open, size: 18), label: const Text('Open')),
                    OutlinedButton.icon(onPressed: () => pick('Create here', app.create), icon: const Icon(Icons.add, size: 18), label: const Text('Create')),
                    if (Platform.isAndroid && app.cloneDir != sharedCloneDir)
                      OutlinedButton.icon(onPressed: () => useSharedStorage(app), icon: const Icon(Icons.sd_storage_outlined, size: 18), label: const Text('Let other apps edit files')),
                  ]),
                  const SizedBox(height: 28),
                  if (app.recent.isEmpty)
                    Text('Repositories you open are listed here.', style: TextStyle(color: context.slop.dim))
                  else
                    for (final r in app.recent)
                      SlopRow(
                        height: 52,
                        onTap: () => app.open(r),
                        menuButton: true,
                        commands: () => [Cmd('Remove from this list', Icons.close, () => app.forget(r))],
                        child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(p.basename(r), style: const TextStyle(fontWeight: FontWeight.w600)),
                          Text(r, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: context.slop.dim)),
                        ]),
                      ),
                ]),
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

/// Two lanes merging into a drip.
class Logo extends StatelessWidget {
  const Logo({super.key, required this.size});
  final double size;
  @override
  Widget build(BuildContext context) => CustomPaint(size: Size.square(size), painter: LogoPainter(context.colors.primary));
}

class LogoPainter extends CustomPainter {
  LogoPainter(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 24);
    final line = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 2.6;
    canvas.drawPath(
      Path()
        ..moveTo(7, 5)
        ..lineTo(7, 16)
        ..moveTo(17, 5)
        ..cubicTo(17, 11, 7, 9, 7, 15),
      line,
    );
    final fill = Paint()..color = color;
    canvas
      ..drawCircle(const Offset(7, 4.5), 2.8, fill)
      ..drawCircle(const Offset(17, 4.5), 2.8, fill)
      ..drawPath(
        Path()
          ..moveTo(7, 13)
          ..cubicTo(8, 16, 10.6, 17.2, 10.6, 19.4)
          ..arcToPoint(const Offset(3.4, 19.4), radius: const Radius.circular(3.6))
          ..cubicTo(3.4, 17.2, 6, 16, 7, 13),
        fill,
      );
  }

  @override
  bool shouldRepaint(LogoPainter old) => old.color != color;
}

class _BusyBar extends StatelessWidget {
  const _BusyBar(this.app);
  final AppState app;
  @override
  Widget build(BuildContext context) => app.busy == null
      ? const SizedBox(height: 2)
      : Column(mainAxisSize: MainAxisSize.min, children: [
          LinearProgressIndicator(value: app.progress, minHeight: 2),
          if (app.cancellable)
            Container(
              color: context.colors.surfaceContainer,
              padding: const EdgeInsets.only(left: 14),
              child: Row(children: [Expanded(child: Text('${app.busy}…')), TextButton(onPressed: app.cancel, child: const Text('Cancel'))]),
            ),
        ]);
}

class RepoPage extends StatelessWidget {
  const RepoPage(this.app, {super.key});
  final AppState app;

  /// Returns false when there is nothing left to go back from.
  bool _back() {
    if (app.file != null) {
      app.closeFile();
    } else if (app.commit != null) {
      app.closeCommit();
    } else if (app.tab != Tab.history) {
      app.show(Tab.history);
    } else {
      return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final body = context.wide ? _Wide(app) : _Narrow(app);
    return CallbackShortcuts(
      bindings: {
        for (final meta in [true, false]) ...{
          SingleActivator(LogicalKeyboardKey.keyP, control: !meta, meta: meta): () => showPalette(context, app),
          SingleActivator(LogicalKeyboardKey.keyR, control: !meta, meta: meta): app.refresh,
          SingleActivator(LogicalKeyboardKey.enter, control: !meta, meta: meta): () {
            if (app.tab == Tab.changes && app.message.isNotEmpty) app.makeCommit();
          },
        },
        const SingleActivator(LogicalKeyboardKey.f5): app.refresh,
        const SingleActivator(LogicalKeyboardKey.f1): () => showHelp(context),
        const SingleActivator(LogicalKeyboardKey.escape): _back,
      },
      child: Focus(
        autofocus: true,
        child: PopScope(
          canPop: false,
          onPopInvokedWithResult: (popped, _) {
            if (!popped && !_back()) app.close();
          },
          child: Scaffold(
            body: SafeArea(child: Column(children: [_Toolbar(app), _BusyBar(app), const Divider(), Expanded(child: body)])),
            bottomNavigationBar: context.wide
                ? null
                : NavigationBar(
                    height: 62,
                    selectedIndex: app.tab.index,
                    onDestinationSelected: (i) => app.show(Tab.values[i]),
                    destinations: [
                      const NavigationDestination(icon: Icon(Icons.history), label: 'History'),
                      NavigationDestination(
                        icon: Badge(isLabelVisible: app.repo!.files.isNotEmpty, label: Text('${app.repo!.files.length}'), child: const Icon(Icons.edit_note)),
                        label: 'Changes',
                      ),
                      const NavigationDestination(icon: Icon(Icons.sell_outlined), label: 'Branches'),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

class _Toolbar extends StatelessWidget {
  const _Toolbar(this.app);
  final AppState app;

  /// One button that always offers the next sensible step with the remote.
  (String, IconData, VoidCallback) _sync(BuildContext context) {
    final repo = app.repo!, b = repo.branch;
    if (repo.remotes.isEmpty) return ('Add remote', Icons.cloud_outlined, () => showRemotes(context, app));
    if (b == null) return ('Fetch', Icons.sync, app.fetch);
    if (b.upstream == null) return ('Publish branch', Icons.upload, app.push);
    if (b.behind > 0) return ('Pull ${b.behind}', Icons.download, app.pull);
    if (b.ahead > 0) return ('Push ${b.ahead}', Icons.upload, app.push);
    return ('Fetch', Icons.sync, app.fetch);
  }

  @override
  Widget build(BuildContext context) {
    final repo = app.repo!, commands = Commands(context, app), wide = context.wide;
    final (label, icon, run) = _sync(context);
    Widget tool(String tip, IconData icon, VoidCallback run) => IconButton(tooltip: tip, icon: Icon(icon, size: 19), onPressed: app.busy == null ? run : null);

    Widget picker(IconData icon, String text, List<Cmd> Function() items, String tip) => Flexible(
      child: Builder(
        builder: (context) => Tooltip(
          message: tip,
          child: TextButton(
            style: TextButton.styleFrom(foregroundColor: context.colors.onSurface, padding: EdgeInsets.symmetric(horizontal: wide ? 10 : 6)),
            onPressed: () {
              final box = context.findRenderObject()! as RenderBox;
              showCommands(context, box.localToGlobal(Offset(0, box.size.height)), items());
            },
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, size: 16, color: context.slop.dim),
              const SizedBox(width: 6),
              Flexible(child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600))),
              Icon(Icons.expand_more, size: 16, color: context.slop.dim),
            ]),
          ),
        ),
      ),
    );

    return Container(
      height: 50,
      color: context.colors.surfaceContainerLow,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Row(children: [
        Expanded(
          child: Row(children: [
            picker(Icons.folder_outlined, p.basename(repo.path), () => [
              for (final r in app.recent.take(12)) if (r != repo.path) Cmd(p.basename(r), Icons.folder_outlined, () => app.open(r)),
              Cmd('Clone', Icons.download, () => showClone(context, app), group: app.recent.length > 1),
              Cmd('All repositories', Icons.home_outlined, app.close),
            ], 'Switch repository'),
            picker(repo.detached ? Icons.link_off : Icons.commit, repo.detached ? 'Detached at ${repo.head}' : repo.head, () => [
              for (final b in repo.branches.take(25)) if (!b.isHead) Cmd(b.name, Icons.commit, () => app.act('Checking out', (g, String n) => g.checkoutBranch(n), b.name)),
              Cmd('New branch', Icons.add, commands.newBranch, group: repo.branches.length > 1),
            ], 'Switch branch'),
          ]),
        ),
        if (wide) ...[
          if (app.busy != null) Padding(padding: const EdgeInsets.only(right: 10), child: Text('${app.busy}…', style: TextStyle(color: context.slop.dim))),
          tool('New branch', Icons.add, commands.newBranch),
          tool('Stash changes', Icons.archive_outlined, commands.stash),
          tool('Pop latest stash', Icons.unarchive_outlined, () => repo.stashes.isEmpty ? app.notify('There are no stashes') : commands.stashed(repo.stashes.first).first.run()),
          tool('Fetch', Icons.sync, app.fetch),
          tool('Command palette (Ctrl+P)', Icons.keyboard_command_key, () => showPalette(context, app)),
          const SizedBox(width: 4),
        ],
        if (wide)
          FilledButton.icon(onPressed: app.busy == null ? run : null, icon: Icon(icon, size: 17), label: Text(label))
        else
          Badge(
            isLabelVisible: RegExp(r'\d').hasMatch(label),
            label: Text(label.split(' ').last),
            child: IconButton.filled(tooltip: label, onPressed: app.busy == null ? run : null, icon: Icon(icon, size: 19)),
          ),
        MenuButton(commands: commands.general, tooltip: 'More'),
      ]),
    );
  }
}

class _Wide extends StatelessWidget {
  const _Wide(this.app);
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final changes = app.tab == Tab.changes, panel = context.colors.surfaceContainerLow;
    final width = MediaQuery.sizeOf(context).width;
    Widget tab(String label, Tab t, bool on) => Expanded(
      child: InkWell(
        onTap: () => app.show(t),
        child: Container(
          alignment: Alignment.center,
          decoration: BoxDecoration(border: Border(bottom: BorderSide(width: 2, color: on ? context.colors.primary : context.slop.line))),
          child: Text(label, style: TextStyle(fontWeight: on ? FontWeight.w700 : FontWeight.w400, color: on ? null : context.slop.dim)),
        ),
      ),
    );
    return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Container(
        width: changes ? 340 : 256,
        color: panel,
        child: Column(children: [
          SizedBox(
            height: 38,
            child: Row(children: [
              tab(app.repo!.files.isEmpty ? 'Changes' : 'Changes ${app.repo!.files.length}', Tab.changes, changes),
              tab('History', Tab.history, !changes),
            ]),
          ),
          Expanded(child: changes ? ChangesView(app) : Sidebar(app)),
        ]),
      ),
      const VerticalDivider(width: 1),
      Expanded(
        child: app.file != null
            ? DiffView(app)
            : changes
            ? const Empty('No file selected', 'Pick a file on the left to see what changed. Click single lines to stage just those.')
            : HistoryView(app),
      ),
      if (!changes && app.commit != null) ...[
        const VerticalDivider(width: 1),
        Container(width: width > 1200 ? 380 : 300, color: panel, child: CommitDetail(app)),
      ],
    ]);
  }
}

class _Narrow extends StatelessWidget {
  const _Narrow(this.app);
  final AppState app;
  @override
  Widget build(BuildContext context) {
    if (app.file != null) return DiffView(app);
    if (app.commit != null) return CommitDetail(app);
    return switch (app.tab) {
      Tab.history => HistoryView(app),
      Tab.changes => ChangesView(app),
      Tab.refs => Sidebar(app),
    };
  }
}
