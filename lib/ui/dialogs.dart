import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart' hide Tab;
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';

import '../git/models.dart';
import '../git/repo.dart';
import '../git/ssh.dart';
import '../state.dart';
import 'commands.dart';
import 'common.dart';
import 'theme.dart';

Widget _frame(BuildContext context, String title, Widget child, {List<Widget> actions = const [], double width = 620}) => Dialog(
  insetPadding: EdgeInsets.all(context.wide ? 40 : 12),
  child: ConstrainedBox(
    constraints: BoxConstraints(maxWidth: width, maxHeight: 640),
    child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 8, 8),
        child: Row(children: [
          Expanded(child: Text(title, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600))),
          IconButton(tooltip: 'Close', icon: const Icon(Icons.close, size: 20), onPressed: () => Navigator.pop(context)),
        ]),
      ),
      const Divider(),
      Flexible(child: child),
      if (actions.isNotEmpty) ...[
        const Divider(),
        Padding(padding: const EdgeInsets.all(12), child: Wrap(alignment: WrapAlignment.end, spacing: 8, runSpacing: 8, children: actions)),
      ],
    ]),
  ),
);

// ---- Command palette ----

Future<void> showPalette(BuildContext context, AppState app) async {
  final commands = Commands(context, app);
  final all = [...commands.general(palette: true), ...commands.palette()];
  final picked = await showDialog<Cmd>(context: context, builder: (_) => _Palette(all));
  picked?.run();
}

class _Palette extends StatefulWidget {
  const _Palette(this.all);
  final List<Cmd> all;
  @override
  State<_Palette> createState() => _PaletteState();
}

class _PaletteState extends State<_Palette> {
  String query = '';
  @override
  Widget build(BuildContext context) {
    final words = query.toLowerCase().split(' ');
    final found = widget.all.where((c) => words.every(c.label.toLowerCase().contains)).toList();
    return Dialog(
      alignment: const Alignment(0, -.5),
      child: SizedBox(
        width: 520,
        height: 420,
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              autofocus: true,
              decoration: const InputDecoration(hintText: 'Type a command or branch', prefixIcon: Icon(Icons.search, size: 18)),
              onChanged: (v) => setState(() => query = v),
              onSubmitted: (_) => found.isEmpty ? null : Navigator.pop(context, found.first),
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: found.length,
              itemBuilder: (context, i) => SlopRow(
                height: 38,
                selected: i == 0,
                padding: const EdgeInsets.symmetric(horizontal: 18),
                onTap: () => Navigator.pop(context, found[i]),
                child: Row(children: [
                  Icon(found[i].icon, size: 17, color: found[i].danger ? context.colors.error : context.slop.dim),
                  const SizedBox(width: 12),
                  Expanded(child: Text(found[i].label, overflow: TextOverflow.ellipsis)),
                ]),
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

// ---- Clone and open ----

Future<void> showClone(BuildContext context, AppState app) async {
  final a = await showDialog<(String, String)>(context: context, builder: (_) => _Clone(app));
  if (a != null) await app.clone(a.$1, a.$2);
}

class _Clone extends StatefulWidget {
  const _Clone(this.app);
  final AppState app;
  @override
  State<_Clone> createState() => _CloneState();
}

class _CloneState extends State<_Clone> {
  final url = TextEditingController();
  late String parent = widget.app.cloneDir;
  late final folder = TextEditingController(text: parent);
  bool exact = false; // the user chose this very folder, so the address no longer changes it
  String? error;

  /// The folder name git would use, or nothing if the address has none yet.
  String get name {
    final last = url.text.trim().split(RegExp(r'[/:\\]')).lastWhere((s) => s.isNotEmpty, orElse: () => '').replaceFirst(RegExp(r'\.git$'), '');
    return last == '.' || last == '..' ? '' : last;
  }

  bool get ready => url.text.trim().isNotEmpty && folder.text.trim().isNotEmpty && (exact || name.isNotEmpty);

  void suggest() => setState(() {
    if (exact) return;
    folder.text = p.join(parent, name);
    error = null;
  });

  static bool isEmpty(String path) {
    try {
      return Directory(path).listSync().isEmpty;
    } on FileSystemException {
      return false;
    }
  }

  Future<void> choose() async {
    final picked = await pickFolder(context, widget.app, 'Choose');
    if (picked == null || !mounted) return;
    // An empty folder was most likely made for this repository. Others get a new folder inside.
    exact = isEmpty(picked);
    if (exact) folder.text = picked;
    parent = picked;
    error = null;
    suggest();
  }

  void submit() {
    if (!ready) return;
    var path = folder.text.trim();
    if (path == '~' || path.startsWith('~/')) path = p.join(widget.app.home, path.substring(path.length > 1 ? 2 : 1));
    path = p.normalize(path);
    if (!p.isAbsolute(path)) return setState(() => error = 'Enter the full path');
    final type = FileSystemEntity.typeSync(path);
    if (type != FileSystemEntityType.notFound && !isEmpty(path)) return setState(() => error = 'This already exists and is not an empty folder');
    Navigator.pop(context, (url.text.trim(), path));
  }

  @override
  void dispose() {
    url.dispose();
    folder.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Clone a repository', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
    content: SizedBox(
      width: 520,
      child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: TextField(
              controller: url,
              autofocus: true,
              autocorrect: false,
              decoration: const InputDecoration(labelText: 'SSH or HTTPS address', hintText: 'git@github.com:you/project.git'),
              onChanged: (_) => suggest(),
              onSubmitted: (_) => submit(),
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: folder,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: 'Clone into this folder',
              errorText: error,
              suffixIcon: IconButton(tooltip: 'Choose a folder', icon: const Icon(Icons.folder_open, size: 18), onPressed: choose),
            ),
            onChanged: (_) => setState(() {
              exact = true;
              error = null;
            }),
            onSubmitted: (_) => submit(),
          ),
        ]),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(onPressed: ready ? submit : null, child: const Text('Clone')),
    ],
  );
}

Future<String?> pickFolder(BuildContext context, AppState app, String confirm) => Platform.isAndroid
    ? showDialog<String>(context: context, builder: (_) => _FolderPicker(app.cloneDir, confirm))
    : getDirectoryPath(confirmButtonText: confirm);

/// Android's own picker returns document handles, which libgit2 cannot open. This browses real paths.
class _FolderPicker extends StatefulWidget {
  const _FolderPicker(this.start, this.confirm);
  final String start, confirm;
  @override
  State<_FolderPicker> createState() => _FolderPickerState();
}

class _FolderPickerState extends State<_FolderPicker> {
  late Directory dir = Directory(widget.start)..createSync(recursive: true);
  @override
  Widget build(BuildContext context) {
    List<Directory> children;
    try {
      children = dir.listSync().whereType<Directory>().where((d) => !p.basename(d.path).startsWith('.')).toList()..sort((a, b) => a.path.compareTo(b.path));
    } catch (_) {
      children = [];
    }
    return _frame(
      context,
      'Choose a folder',
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(padding: const EdgeInsets.all(12), child: Text(dir.path, style: mono)),
        Expanded(
          child: ListView(children: [
            SlopRow(onTap: () => setState(() => dir = dir.parent), child: const Row(children: [Icon(Icons.arrow_upward, size: 18), SizedBox(width: 10), Text('Up')])),
            for (final d in children)
              SlopRow(
                onTap: () => setState(() => dir = d),
                child: Row(children: [
                  Icon(Directory('${d.path}/.git').existsSync() ? Icons.commit : Icons.folder_outlined, size: 18, color: context.slop.dim),
                  const SizedBox(width: 10),
                  Expanded(child: Text(p.basename(d.path), overflow: TextOverflow.ellipsis)),
                ]),
              ),
          ]),
        ),
      ]),
      actions: [FilledButton(onPressed: () => Navigator.pop(context, dir.path), child: Text(widget.confirm))],
    );
  }
}

/// App folders are invisible to other apps on Android, so editors need repositories in shared storage.
Future<void> useSharedStorage(AppState app) async {
  if (await Permission.manageExternalStorage.request().isGranted) {
    app.cloneDir = sharedCloneDir;
    app.notify('New clones go to $sharedCloneDir');
  }
}

const sharedCloneDir = '/storage/emulated/0/git-slop';

// ---- SSH keys ----

Future<void> showKeys(BuildContext context, AppState app) => showDialog(context: context, builder: (_) => _Keys(app));

class _Keys extends StatefulWidget {
  const _Keys(this.app);
  final AppState app;
  @override
  State<_Keys> createState() => _KeysState();
}

class _KeysState extends State<_Keys> {
  AppState get app => widget.app;
  Future<void> attempt(Future<SshKey> Function() make) async {
    try {
      final key = await make();
      if (!mounted) return;
      copy(app, key.publicKey, 'the public key. Paste it into your git host.');
      setState(() {});
    } on GitError catch (e) {
      app.notify(e.message, error: true);
    }
  }

  Future<void> generate() async {
    final a = await app.ask('Create an SSH key',
        message: 'Makes an Ed25519 key in ${p.join(app.home, '.ssh')}. A passphrase protects it if someone gets hold of the file.',
        fields: [
          Field('Name', initial: listKeys(app.home).isEmpty ? 'id_ed25519' : 'git-slop'),
          Field('Comment', initial: Git.identity().email, optional: true),
          const Field('Passphrase', secret: true, optional: true),
          const Field('Repeat passphrase', secret: true, optional: true),
        ],
        ok: 'Create');
    if (a == null) return;
    if (a[2] != a[3]) return app.notify('The passphrases differ', error: true);
    await attempt(() => background((a) => generateKey(a.$1, a.$2, a.$3, a.$4), (app.home, a[0].trim(), a[1].trim(), a[2])));
  }

  Future<void> import() async {
    final a = await app.ask('Import a private key',
        fields: const [Field('Name'), Field('Private key', lines: 6), Field('Passphrase, if it has one', secret: true, optional: true)], ok: 'Import');
    if (a != null) await attempt(() => background((a) => importKey(a.$1, a.$2, a.$3, a.$4), (app.home, a[0].trim(), a[1], a[2])));
  }

  @override
  Widget build(BuildContext context) {
    final keys = listKeys(app.home);
    return _frame(
      context,
      'SSH keys',
      keys.isEmpty
          ? const Empty('No keys yet', 'Create one, then paste its public half into GitHub, GitLab or your own server.')
          : ListView(shrinkWrap: true, children: [
              for (final k in keys)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 10, 10, 10),
                  child: Row(children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(k.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                        Text(k.publicKey, maxLines: 1, overflow: TextOverflow.ellipsis, style: mono.copyWith(color: context.slop.dim)),
                      ]),
                    ),
                    TextButton(onPressed: () => copy(app, k.publicKey, 'the public key'), child: const Text('Copy public key')),
                    IconButton(
                      tooltip: 'Delete key',
                      icon: Icon(Icons.delete_outline, size: 18, color: context.colors.error),
                      onPressed: () async {
                        final yes = await app.ask('Delete ${k.name}?', message: 'The private key file is deleted for good, for every program on this device that uses it.', ok: 'Delete', danger: true);
                        if (yes == null || !mounted) return;
                        try {
                          deleteKey(app.home, k.name);
                        } catch (e) {
                          app.notify('Could not delete it: $e', error: true);
                        }
                        setState(() {});
                      },
                    ),
                  ]),
                ),
            ]),
      actions: [OutlinedButton(onPressed: import, child: const Text('Import')), FilledButton(onPressed: generate, child: const Text('Create key'))],
    );
  }
}

// ---- Help ----

/// Topics as (title, paragraphs). Menus open differently by touch and by mouse.
List<(String, List<String>)> _help(bool touch) {
  final menu = touch ? 'Long-press' : 'Right-click', tap = touch ? 'Tap' : 'Click', ctrl = Platform.isMacOS ? 'Cmd' : 'Ctrl';
  return [
    ('Getting started', [
      'Clone downloads a repository from an SSH or HTTPS address into the folder you choose. Open uses one already on this device. Create starts a new, empty one.',
      'Edit your files in any editor. What you changed shows up under Changes: write a summary and commit.',
      'The big button at the top always offers the next step: publish, pull, push or fetch.',
      if (touch) 'Other apps can only see repositories in shared storage. Choose "Let other apps edit files" on the start page before you clone.',
    ]),
    ('Finding commands', [
      '$menu a commit, branch, tag, stash or file to see everything you can do with it.',
      'The menu at the top right has the rest.${touch ? '' : ' $ctrl+P searches all commands by name.'}',
    ]),
    if (!touch)
      ('Keyboard shortcuts', [
        '$ctrl+P: command palette',
        '$ctrl+Enter: commit',
        'F5 or $ctrl+R: refresh',
        'Esc: go back',
        'F1: this help',
      ]),
    ('Choosing what to commit', [
      'With nothing ticked, a commit takes every change. Tick files to commit only those.',
      'For part of a file, open it, pick the changed lines and stage them, or stage a whole hunk.',
      'Amend last commit replaces your latest commit. Undo last commit takes it back and keeps its changes staged.',
    ]),
    ('Images, videos and 3D models', [
      'Open one of these files to see it before and after the change. SVG and other text files have a button at the top to switch to their lines.',
      '${touch ? 'Pinch' : 'Scroll'} to zoom. Drag a 3D model to turn it, and double-${touch ? 'tap' : 'click'} to go back.',
      '3D models can be GLB, glTF, OBJ or STL. Animations are not played.',
      if (Platform.isAndroid || Platform.isMacOS) 'Videos are played by this device, so MP4 always works, but some other formats may not.',
    ]),
    ('SSH keys and signing in', [
      'Create a key under SSH keys and paste its public half into your account on GitHub, GitLab or your own server. The private half never leaves this device.',
      'The first time you reach a server you are asked to trust it. Compare the fingerprint with the one the server publishes.',
      'HTTPS addresses usually need an access token instead of your password.',
    ]),
    ('Branches and merging', [
      'Merge joins two branches with a merge commit. Rebase moves your commits on top of the other branch, for a straight history. Squash and merge brings everything over as one change to commit.',
      'Interactive rebase, in the menu of a commit, reorders, rewords, combines or drops the commits after it.',
      'Avoid rewriting commits that others already have. Pushing them again needs a force push, which is refused if there are commits you have not fetched.',
    ]),
    ('Conflicts', [
      'When both sides changed the same lines, the file is marked with ! under Changes. $tap it and pick a side, or fix it in your editor and mark it resolved.',
      'Then commit or continue to finish. Abort goes back to how things were before you started, and drops uncommitted work.',
    ]),
    ('Tags', [
      'Create a tag from the menu of a commit. With a message it becomes an annotated tag, which records who made it and when.',
      'Tags stay on this device until you push them, one by one or all together.',
    ]),
    ('Stashes', ['A stash sets your uncommitted changes aside. Pop brings them back and removes the stash. Apply brings them back and keeps it.']),
    ('Large files (Git LFS)', [
      'Git LFS keeps large files such as images and video out of the history. In the menu of a new file, choose to store its type with Git LFS, then commit .gitattributes too.',
      'Files download by themselves when you clone, pull or switch branches. If that failed, Changes offers to try again.',
    ]),
    ('Commit signing', ['A signature proves a commit is yours. Turn it on under Commit signing, and add the same public key to your git host as a signing key.']),
    ('Hooks', [
      touch
          ? 'Hooks are scripts a project runs before commits and pushes. They do not run on Android.'
          : 'Hooks are scripts a project runs before commits and pushes, if git is installed. When one refuses, you see its message and can skip it.',
    ]),
  ];
}

Future<void> showHelp(BuildContext context) => showDialog(
  context: context,
  builder: (context) => _frame(
    context,
    'Help',
    ListView(shrinkWrap: true, children: [
      for (final (i, (title, paragraphs)) in _help(Platform.isAndroid).indexed)
        ExpansionTile(
          title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
          initiallyExpanded: i == 0,
          shape: const Border(),
          tilePadding: const EdgeInsets.symmetric(horizontal: 20),
          childrenPadding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          children: [for (final t in paragraphs) Padding(padding: const EdgeInsets.only(bottom: 8), child: Text(t, style: const TextStyle(height: 1.4)))],
        ),
    ]),
  ),
);

// ---- Commit signing ----

Future<void> showSigning(BuildContext context, AppState app) => showDialog(
  context: context,
  builder: (_) => StatefulBuilder(builder: (context, setState) {
    final now = Git.signing(), keys = listKeys(app.home), ssh = now.on && now.format == 'ssh';
    String file(SshKey k) => p.join(app.home, '.ssh', '${k.name}.pub');
    final listed = ssh && keys.any((k) => file(k) == now.key);
    void choose(String format, String? key) {
      try {
        Git.setSigning(app.home, format, key);
      } catch (e) {
        app.notify('Could not save: $e', error: true);
      }
      setState(() {});
    }

    Widget row(String title, String about, bool on, VoidCallback pick) => SlopRow(
      height: 56,
      padding: const EdgeInsets.symmetric(horizontal: 20),
      onTap: pick,
      child: Row(children: [
        Icon(on ? Icons.radio_button_checked : Icons.radio_button_off, size: 18, color: on ? context.colors.primary : context.slop.dim),
        const SizedBox(width: 12),
        Expanded(
          child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
            Text(about, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: context.slop.dim)),
          ]),
        ),
      ]),
    );
    return _frame(
      context,
      'Commit signing',
      ListView(shrinkWrap: true, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
          child: Text('A signature proves that a commit or annotated tag came from you. Add the same public key to your git host as a signing key to get its verified badge.${Platform.isAndroid ? '' : ' This changes your git config, so the git command line signs too.'}', style: TextStyle(color: context.slop.dim)),
        ),
        row('Off', 'Commits are not signed', !now.on, () => choose('', null)),
        for (final k in keys) row(k.name, 'SSH key', ssh && now.key == file(k), () => choose('ssh', file(k))),
        if (ssh && !listed) row(now.key, 'SSH key from your git config', true, () {}),
        if (!Platform.isAndroid)
          row('GPG key', now.on && !ssh ? (now.key.isEmpty ? 'The key for your email address' : now.key) : 'Signs with the gpg program', now.on && !ssh, () async {
            final a = await app.ask('Sign with GPG', message: 'The ID or email address of a key that gpg already has.', fields: [Field('Key', initial: now.format == 'ssh' ? '' : now.key)], ok: 'Use this key');
            if (a != null) choose('openpgp', a[0].trim());
          }),
      ]),
    );
  }),
);

// ---- Remotes ----

Future<void> showRemotes(BuildContext context, AppState app) => showDialog(
  context: context,
  builder: (context) => ListenableBuilder(
    listenable: app,
    builder: (context, _) {
      final remotes = app.repo?.remotes ?? const <RemoteInfo>[];
      Future<void> add() async {
        final a = await app.ask('Add a remote', fields: [Field('Name', initial: remotes.isEmpty ? 'origin' : ''), const Field('Address')], ok: 'Add');
        if (a != null) await app.act('Adding', (g, a) => g.addRemote(a.$1, a.$2), (a[0].trim(), a[1].trim()));
      }

      return _frame(
        context,
        'Remotes',
        remotes.isEmpty
            ? const Empty('No remotes', 'Add the address of a repository on a server to push there.')
            : ListView(shrinkWrap: true, children: [
                for (final r in remotes)
                  SlopRow(
                    height: 54,
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    menuButton: true,
                    commands: () => [
                      Cmd('Change address', Icons.edit_outlined, () async {
                        final a = await app.ask('Address of ${r.name}', fields: [Field('Address', initial: r.url)], ok: 'Save');
                        if (a != null) await app.act('Saving', (g, a) => g.setRemoteUrl(a.$1, a.$2), (r.name, a[0].trim()));
                      }),
                      Cmd('Remove', Icons.delete_outline, () async {
                        final yes = await app.ask('Remove ${r.name}?', message: 'Nothing is deleted on the server.', ok: 'Remove', danger: true);
                        if (yes != null) await app.act('Removing', (g, String n) => g.removeRemote(n), r.name);
                      }, danger: true),
                    ],
                    child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(r.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                      Text(r.url, maxLines: 1, overflow: TextOverflow.ellipsis, style: mono.copyWith(color: context.slop.dim)),
                    ]),
                  ),
              ]),
        actions: [FilledButton(onPressed: add, child: const Text('Add remote'))],
      );
    },
  ),
);

// ---- Blame ----

Future<void> showBlame(BuildContext context, AppState app, String path) async {
  final List<BlameLine> lines;
  try {
    lines = await background((a) => Git(a.$1).blame(a.$2), (app.repo!.path, path));
  } on GitError catch (e) {
    return app.notify(e.message, error: true);
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (context) => _frame(
      context,
      'Blame: $path',
      ListView.builder(
        itemCount: lines.length,
        itemBuilder: (context, i) {
          final l = lines[i], first = i == 0 || lines[i - 1].sha != l.sha;
          return InkWell(
            onTap: () {
              Navigator.pop(context);
              app.reveal(l.sha);
            },
            child: Container(
              decoration: first && i > 0 ? BoxDecoration(border: Border(top: BorderSide(color: context.slop.line))) : null,
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(
                  width: context.wide ? 210 : 96,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Text(first ? '${l.sha.substring(0, 7)} ${context.wide ? '${l.author}, ${ago(l.time)}' : ''}' : '', maxLines: 1, overflow: TextOverflow.ellipsis, style: mono.copyWith(color: context.slop.dim)),
                  ),
                ),
                SizedBox(width: 42, child: Text('${i + 1}', textAlign: TextAlign.right, style: mono.copyWith(color: context.slop.dim))),
                const SizedBox(width: 12),
                Expanded(child: Text(l.text, style: mono)),
              ]),
            ),
          );
        },
      ),
      width: 1000,
    ),
  );
}

// ---- Interactive rebase ----

Future<void> editRebase(BuildContext context, AppState app, String upstream) async {
  final List<CommitInfo> commits;
  try {
    commits = await background((a) => Git(a.$1).rebaseCandidates(a.$2), (app.repo!.path, upstream));
  } on GitError catch (e) {
    return app.notify(e.message, error: true);
  }
  if (!context.mounted) return;
  if (commits.isEmpty) return app.notify('There is nothing to rebase from there');
  final steps = await showDialog<List<RebaseStep>>(context: context, builder: (_) => _RebaseEditor(commits));
  if (steps != null) await app.combine('Rebasing', (g, a) => g.rebase(a.$1, steps: a.$2), (upstream, steps));
}

class _RebaseEditor extends StatefulWidget {
  const _RebaseEditor(this.commits);
  final List<CommitInfo> commits;
  @override
  State<_RebaseEditor> createState() => _RebaseEditorState();
}

class _RebaseEditorState extends State<_RebaseEditor> {
  late final rows = [for (final c in widget.commits) (commit: c, message: TextEditingController(text: c.message))];
  late final actions = {for (final c in widget.commits) c.sha: StepAction.pick};
  static const _names = {
    StepAction.pick: 'Keep',
    StepAction.reword: 'Reword',
    StepAction.squash: 'Squash into above',
    StepAction.fixup: 'Fixup into above',
    StepAction.drop: 'Drop',
  };

  @override
  void dispose() {
    for (final r in rows) {
      r.message.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final kept = rows.where((r) => actions[r.commit.sha] != StepAction.drop);
    final folds = {StepAction.squash, StepAction.fixup};
    final problem = kept.isEmpty
        ? 'Keep at least one commit'
        : folds.contains(actions[kept.first.commit.sha])
        ? 'The first commit has nothing above it to go into'
        : null;
    return _frame(
      context,
      'Interactive rebase',
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(padding: const EdgeInsets.fromLTRB(20, 10, 20, 6), child: Text('Oldest first. Drag to reorder.', style: TextStyle(color: context.slop.dim))),
        Expanded(
          child: ReorderableListView(
            buildDefaultDragHandles: false,
            onReorderItem: (from, to) => setState(() => rows.insert(to, rows.removeAt(from))),
            children: [
              for (final (i, r) in rows.indexed)
                Material(
                  key: ValueKey(r.commit.sha),
                  color: Colors.transparent,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
                    child: Row(children: [
                      ReorderableDragStartListener(index: i, child: const Padding(padding: EdgeInsets.all(8), child: Icon(Icons.drag_indicator, size: 18))),
                      SizedBox(
                        width: context.wide ? 170 : 120,
                        child: DropdownButton(
                          isExpanded: true,
                          isDense: true,
                          underline: const SizedBox(),
                          value: actions[r.commit.sha],
                          style: TextStyle(fontSize: 13, color: context.colors.onSurface),
                          items: [for (final a in StepAction.values) DropdownMenuItem(value: a, child: Text(_names[a]!, overflow: TextOverflow.ellipsis))],
                          onChanged: (a) => setState(() => actions[r.commit.sha] = a!),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: actions[r.commit.sha] == StepAction.reword
                            ? TextField(controller: r.message, minLines: 1, maxLines: 6)
                            : Text(
                                r.commit.summary,
                                overflow: TextOverflow.ellipsis,
                                style: actions[r.commit.sha] == StepAction.drop ? TextStyle(decoration: TextDecoration.lineThrough, color: context.slop.dim) : null,
                              ),
                      ),
                    ]),
                  ),
                ),
            ],
          ),
        ),
        if (problem != null) Padding(padding: const EdgeInsets.fromLTRB(20, 4, 20, 8), child: Text(problem, style: TextStyle(color: context.colors.error))),
      ]),
      width: 760,
      actions: [
        FilledButton(
          onPressed: problem != null
              ? null
              : () => Navigator.pop(context, [
                  for (final r in rows)
                    if (actions[r.commit.sha] == StepAction.reword)
                      // An emptied or untouched message means the commit stays as it is.
                      r.message.text.trim().isEmpty || r.message.text.trim() == r.commit.message
                          ? RebaseStep(r.commit.sha, StepAction.pick)
                          : RebaseStep(r.commit.sha, StepAction.reword, message: r.message.text)
                    else
                      RebaseStep(r.commit.sha, actions[r.commit.sha]!),
                ]),
          child: const Text('Rebase'),
        ),
      ],
    );
  }
}
