import 'dart:io';

import 'package:material_ui/material_ui.dart' hide Tab;
import 'package:git2dart/git2dart.dart' show GitReset;

import '../git/models.dart';
import '../git/remote.dart';
import '../state.dart';
import 'common.dart';
import 'dialogs.dart';

/// What can be done to a commit, branch, tag or stash, wherever it is shown.
class Commands {
  Commands(this.context, this.app);
  final BuildContext context;
  final AppState app;
  RepoState get repo => app.repo!;
  String get here => repo.detached ? 'HEAD' : repo.head;

  Future<bool> _sure(String title, String message, String ok) async => await app.ask(title, message: message, ok: ok, danger: true) != null;

  Future<void> newBranch([String? sha, String? from]) async {
    final a = await app.ask('New branch', message: 'Starts at ${from ?? 'your current commit'} and is checked out.', fields: const [Field('Name')], ok: 'Create');
    if (a != null) await app.act('Creating branch', (g, a) => g.createBranch(a.$1, at: a.$2), (a[0].trim().replaceAll(' ', '-'), sha));
  }

  Future<void> newTag(String sha, String at) async {
    final a = await app.ask('New tag', message: 'Tags $at. Add a message to make it an annotated tag.',
        fields: const [Field('Name'), Field('Message', optional: true, lines: 4)], ok: 'Create');
    if (a == null) return;
    final name = a[0].trim();
    final made = await app.act('Creating tag', (g, a) => g.createTag(a.$1, a.$2, a.$3), (name, sha, a[1]));
    if (made == null || repo.remotes.isEmpty) return;
    final remote = _mainRemote;
    if (await app.ask('Push $name to $remote?', message: 'Tags stay on this device until they are pushed.', ok: 'Push tag') != null) pushTag(remote, name);
  }

  String get _mainRemote => repo.remotes.any((r) => r.name == 'origin') ? 'origin' : repo.remotes.first.name;
  void pushTag(String remote, String tag) => app.online('Pushing $tag', (g, s, a) => g.pushTag(s, a.$1, a.$2), (remote, tag));

  Future<void> stash() async {
    final a = await app.ask('Stash changes', message: 'Sets all changes aside, new files included.', fields: const [Field('Message', optional: true)], ok: 'Stash');
    if (a != null) await app.act('Stashing', (g, String m) => g.stashSave(m), a[0]);
  }

  Future<void> discard(List<FileChange> files) async {
    if (files.isEmpty) return;
    final what = files.length == 1 ? files.single.path : '${files.length} files';
    if (await _sure('Discard changes?', '$what will go back to the last commit. New files are deleted. This cannot be undone.', 'Discard')) {
      await app.act('Discarding', (g, List<String> p) => g.discard(p), [for (final f in files) f.path]);
    }
  }

  Future<void> abort() async {
    if (await _sure('Abort?', 'Your branch goes back to how it was before. Conflict fixes and other uncommitted changes are lost.', 'Abort')) {
      await app.act('Aborting', (g, _) => g.abort(), null);
      app.closeFile();
    }
  }

  List<Cmd> _integrate(String ref) => [
    Cmd('Merge into $here', Icons.merge, () => app.combine('Merging', (g, String r) => g.merge(r), ref), group: true),
    Cmd('Squash and merge into $here', Icons.compress, () => app.combine('Merging', (g, String r) => g.merge(r, squash: true), ref)),
    Cmd('Rebase $here onto this', Icons.move_up, () => app.combine('Rebasing', (g, String r) => g.rebase(r), ref)),
  ];

  List<Cmd> branch(BranchInfo b) => [
    if (!b.isHead || repo.detached) Cmd('Check out', Icons.check, () => app.act('Checking out', (g, String n) => g.checkoutBranch(n), b.name)),
    if (repo.remotes.isNotEmpty)
      Cmd(b.upstream == null ? 'Publish' : 'Push', Icons.upload, () => app.online('Pushing ${b.name}', (g, s, String n) => g.pushBranch(s, n), b.name)),
    Cmd('New branch from here', Icons.add, () => newBranch(b.sha, b.name)),
    if (!b.isHead) ..._integrate(b.name),
    Cmd('Rename', Icons.edit_outlined, () async {
      final a = await app.ask('Rename ${b.name}', fields: [Field('Name', initial: b.name)], ok: 'Rename');
      if (a != null) await app.act('Renaming', (g, a) => g.renameBranch(a.$1, a.$2), (b.name, a[0].trim()));
    }, group: true),
    if (!b.isHead) Cmd('Delete', Icons.delete_outline, () => _deleteBranch(b.name), danger: true),
  ];

  Future<void> _deleteBranch(String name) async {
    if (!await _sure('Delete $name?', 'Only the local branch is deleted.', 'Delete')) return;
    // The unmerged case comes back as a value, so it can be asked about instead of shown as a failure.
    final result = await app.act('Deleting', (g, String n) {
      try {
        g.deleteBranch(n);
        return null;
      } on GitError catch (e) {
        if (e.code != ErrorCode.unmerged) rethrow;
        return e.message;
      }
    }, name);
    if (result?.value case final String message when await _sure('Delete anyway?', message, 'Delete and lose commits')) {
      await app.act('Deleting', (g, String n) => g.deleteBranch(n, force: true), name);
    }
  }

  List<Cmd> remoteBranch(NamedRef b) => [
    Cmd('Check out', Icons.check, () => app.act('Checking out', (g, String n) => g.checkoutRemote(n), b.name)),
    Cmd('New branch from here', Icons.add, () => newBranch(b.sha, b.name)),
    ..._integrate(b.name),
    Cmd('Delete from remote', Icons.delete_outline, () async {
      if (await _sure('Delete ${b.name}?', 'This deletes the branch on the remote, for everyone.', 'Delete')) {
        await app.online('Deleting ${b.name}', (g, s, String n) => g.deleteRemoteBranch(s, n), b.name);
      }
    }, danger: true, group: true),
  ];

  List<Cmd> tag(NamedRef t) => [
    for (final r in repo.remotes) Cmd('Push to ${r.name}', Icons.upload, () => pushTag(r.name, t.name)),
    Cmd('Check out', Icons.check, () => app.act('Checking out', (g, String s) => g.checkoutCommit(s), t.sha)),
    Cmd('New branch from here', Icons.add, () => newBranch(t.sha, t.name)),
    Cmd('Copy name', Icons.copy, () => copy(app, t.name, t.name)),
    Cmd('Delete here', Icons.delete_outline, () async {
      if (await _sure('Delete tag ${t.name}?', 'Only the tag on this device is deleted.', 'Delete')) {
        await app.act('Deleting', (g, String n) => g.deleteTag(n), t.name);
      }
    }, danger: true, group: true),
    for (final r in repo.remotes)
      Cmd('Delete from ${r.name}', Icons.delete_outline, () async {
        if (await _sure('Delete ${t.name} from ${r.name}?', 'This deletes the tag on the remote, for everyone.', 'Delete')) {
          await app.online('Deleting ${t.name}', (g, s, a) => g.deleteRemoteRef(s, a.$1, 'refs/tags/${a.$2}'), (r.name, t.name));
        }
      }, danger: true),
  ];

  List<Cmd> stashed(StashInfo s) => [
    Cmd('Pop', Icons.unarchive_outlined, () => app.act('Popping stash', (g, String x) => g.stashApply(x, drop: true), s.sha)),
    Cmd('Apply and keep', Icons.content_copy, () => app.act('Applying stash', (g, String x) => g.stashApply(x), s.sha)),
    Cmd('Drop', Icons.delete_outline, () async {
      if (await _sure('Drop this stash?', '${s.message}\n\nThis cannot be undone.', 'Drop')) await app.act('Dropping', (g, String x) => g.stashDrop(x), s.sha);
    }, danger: true, group: true),
  ];

  List<Cmd> commit(CommitInfo c) {
    void reset(String label, String what, GitReset type) async {
      if (await _sure('$label reset $here to ${c.short}?', what, 'Reset')) await app.act('Resetting', (g, a) => g.reset(a.$1, a.$2), (c.sha, type));
    }

    return [
      Cmd('New branch here', Icons.add, () => newBranch(c.sha, c.short)),
      Cmd('New tag here', Icons.sell_outlined, () => newTag(c.sha, c.short)),
      Cmd('Check out this commit', Icons.check, () => app.act('Checking out', (g, String s) => g.checkoutCommit(s), c.sha)),
      if (c.parents.length < 2) Cmd('Cherry-pick onto $here', Icons.south_west, () => app.combine('Cherry-picking', (g, String s) => g.cherryPick(s), c.sha), group: true),
      Cmd('Revert', Icons.undo, () => app.combine('Reverting', (g, String s) => g.revert(s), c.sha), group: c.parents.length > 1),
      if (c.parents.length == 1) Cmd('Interactive rebase from here', Icons.reorder, () => editRebase(context, app, c.parents.single)),
      Cmd('Soft reset to here (keep changes staged)', Icons.history, () => reset('Soft', 'Later commits leave the branch, and their changes stay staged.', GitReset.soft), group: true),
      Cmd('Mixed reset to here (keep files)', Icons.history, () => reset('Mixed', 'Later commits leave the branch, and their changes stay in your files.', GitReset.mixed)),
      Cmd('Hard reset to here (lose changes)', Icons.history, () => reset('Hard', 'Later commits leave the branch and all uncommitted changes are lost for good.', GitReset.hard), danger: true),
      Cmd('Copy commit ID', Icons.copy, () => copy(app, c.sha, c.short), group: true),
    ];
  }

  List<Cmd> file(FileChange f) => [
    if (f.kind != ChangeKind.conflicted) ...[
      if (f.unstaged) Cmd('Stage', Icons.add, () => app.act('Staging', (g, String p) => g.stage([p]), f.path)),
      if (f.staged) Cmd('Unstage', Icons.remove, () => app.act('Unstaging', (g, String p) => g.unstage([p]), f.path)),
    ],
    if (!f.untracked) ...inspect(f.path),
    if (RegExp(r'\.[A-Za-z0-9_-]+$').stringMatch(f.path) case final ext? when f.kind == ChangeKind.added)
      Cmd('Store *$ext files with Git LFS', Icons.cloud_queue, () => _trackLfs(f, '*$ext')),
    if (f.kind != ChangeKind.conflicted) Cmd('Discard changes', Icons.delete_outline, () => discard([f]), danger: true, group: true),
  ];

  Future<void> _trackLfs(FileChange f, String pattern) async {
    final done = await app.act('Updating', (g, a) {
      g.lfs.track(a.$1);
      if (a.$3) g.stage([a.$2]); // it was staged as an ordinary file
    }, (pattern, f.path, f.staged));
    if (done != null) app.notify('Commit .gitattributes too, so everyone else stores $pattern the same way');
  }

  List<Cmd> inspect(String path) => [
    Cmd('File history', Icons.history, () => app.filterFile(path)),
    Cmd('Blame', Icons.person_search_outlined, () => showBlame(context, app, path)),
    Cmd('Copy path', Icons.copy, () => copy(app, path, 'path')),
  ];

  /// The overflow menu. With [palette], also everything reachable by a button elsewhere.
  List<Cmd> general({bool palette = false}) {
    final b = repo.branch;
    return [
      if (palette) ...[
        Cmd('Fetch', Icons.sync, app.fetch),
        Cmd('Pull', Icons.download, app.pull),
        Cmd('Push', Icons.upload, app.push),
        Cmd('New branch', Icons.add, newBranch),
        Cmd('Stash changes', Icons.archive_outlined, stash),
        Cmd('Show changes', Icons.edit_note, () => app.show(Tab.changes)),
        Cmd('Show history', Icons.history, () => app.show(Tab.history)),
      ],
      Cmd('Pull with rebase', Icons.download, () => app.pull(rebase: true)),
      Cmd('Pull with merge', Icons.download, () => app.pull(rebase: false)),
      if (b?.upstream != null) Cmd('Force push', Icons.upload, () => app.push(force: true), danger: true),
      for (final r in repo.remotes) Cmd('Push all tags to ${r.name}', Icons.sell_outlined, () => app.pushTags(r.name), group: r == repo.remotes.first),
      if (repo.headSha != null) Cmd('Tag the current commit', Icons.sell_outlined, () => newTag(repo.headSha!, here)),
      // Rewriting a pushed commit is what the force push warning is for, so only offer the harmless case.
      if (b != null && (b.upstream == null || b.ahead > 0)) Cmd('Undo last commit', Icons.undo, app.undoCommit),
      Cmd('Refresh', Icons.refresh, app.refresh, group: true),
      if (!Platform.isAndroid) Cmd('Open folder', Icons.folder_open, () => _openFolder(repo.path)),
      ...settings(),
      Cmd('Close repository', Icons.close, app.close, group: true),
    ];
  }

  List<Cmd> settings() => [
    if (app.repo != null) Cmd('Remotes', Icons.cloud_outlined, () => showRemotes(context, app)),
    Cmd('SSH keys', Icons.key, () => showKeys(context, app)),
    Cmd('Your identity', Icons.badge_outlined, app.editIdentity),
    Cmd('Commit signing', Icons.verified_outlined, () => showSigning(context, app)),
    Cmd('Help', Icons.help_outline, () => showHelp(context)),
    Cmd('About and licenses', Icons.info_outline, () => showLicensePage(context: context, applicationName: 'git-slop', applicationLegalese: '© 2026 graphicmismatch. MIT licensed.')),
  ];

  void _openFolder(String path) {
    final exe = Platform.isWindows ? 'explorer' : Platform.isMacOS ? 'open' : 'xdg-open';
    Process.start(exe, [path]).then((_) {}, onError: (Object e) => app.notify('Could not open the folder: $e', error: true));
  }

  List<Cmd> palette() => [
    for (final b in repo.branches)
      if (!b.isHead) Cmd('Check out ${b.name}', Icons.check, () => app.act('Checking out', (g, String n) => g.checkoutBranch(n), b.name)),
    for (final b in repo.remoteBranches) Cmd('Check out ${b.name}', Icons.cloud_outlined, () => app.act('Checking out', (g, String n) => g.checkoutRemote(n), b.name)),
  ];
}
