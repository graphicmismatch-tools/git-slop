import 'package:material_ui/material_ui.dart' hide Tab;

import '../git/models.dart';
import '../state.dart';
import 'commands.dart';
import 'common.dart';
import 'preview.dart';
import 'theme.dart';

class FileLabel extends StatelessWidget {
  const FileLabel(this.file, {super.key});
  final FileChange file;

  @override
  Widget build(BuildContext context) {
    final slop = context.slop;
    final (letter, color, name) = switch (file.kind) {
      ChangeKind.added => ('A', slop.add, 'Added'),
      ChangeKind.modified => ('M', slop.warn, 'Modified'),
      ChangeKind.deleted => ('D', slop.del, 'Deleted'),
      ChangeKind.renamed => ('R', slop.warn, 'Renamed from ${file.oldPath}'),
      ChangeKind.conflicted => ('!', slop.del, 'Conflicted'),
    };
    final cut = file.path.lastIndexOf('/') + 1;
    return Row(children: [
      Tooltip(message: name, child: SizedBox(width: 18, child: Text(letter, style: mono.copyWith(color: color, fontWeight: FontWeight.w700)))),
      // The name matters most, so the folder is what gets shortened.
      Flexible(child: Text(file.path.substring(cut), maxLines: 1, overflow: TextOverflow.ellipsis)),
      if (cut > 0)
        Flexible(child: Padding(padding: const EdgeInsets.only(left: 8), child: Text(file.path.substring(0, cut - 1), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: slop.dim)))),
    ]);
  }
}

class ChangesView extends StatelessWidget {
  const ChangesView(this.app, {super.key});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final repo = app.repo!, files = repo.files, usable = [for (final f in files) if (f.kind != ChangeKind.conflicted) f];
    final staged = files.where((f) => f.staged).length;
    final commands = Commands(context, app);
    final all = usable.isNotEmpty && usable.every((f) => f.staged && !f.unstaged);
    return Column(children: [
      if (repo.operation != Operation.none) _OperationBar(app),
      for (final w in repo.warnings) _Note(w),
      if (repo.lfsMissing > 0) _Note('${repo.lfsMissing} Git LFS ${repo.lfsMissing == 1 ? 'file is' : 'files are'} not downloaded yet.', action: TextButton(onPressed: app.downloadLfs, child: const Text('Download'))),
      SlopRow(
        height: context.wide ? 36 : 48,
        padding: const EdgeInsets.only(right: 6),
        child: Row(children: [
          Checkbox(
            tristate: true,
            value: all ? true : staged == 0 ? false : null,
            semanticLabel: 'Stage everything',
            onChanged: usable.isEmpty
                ? null
                : (_) => all
                      ? app.act('Unstaging', (g, List<String> p) => g.unstage(p), [for (final f in usable) f.path])
                      : app.act('Staging', (g, List<String> p) => g.stage(p), [for (final f in usable) if (f.unstaged) f.path]),
          ),
          Expanded(child: Text('${files.length} changed ${files.length == 1 ? 'file' : 'files'}${staged > 0 ? ', $staged staged' : ''}', style: TextStyle(color: context.slop.dim))),
          if (files.isNotEmpty)
            MenuButton(
              commands: () => [
                Cmd('Stash all changes', Icons.archive_outlined, commands.stash),
                Cmd('Discard all changes', Icons.delete_outline, () => commands.discard(usable), danger: true),
              ],
            ),
        ]),
      ),
      const Divider(),
      Expanded(
        child: files.isEmpty
            ? const Empty('Nothing to commit', 'Changes you make to files in this repository show up here.')
            : ListView.builder(
                itemCount: files.length,
                itemExtent: context.row,
                itemBuilder: (context, i) {
                  final f = files[i], conflicted = f.kind == ChangeKind.conflicted;
                  return SlopRow(
                    selected: app.file?.path == f.path,
                    onTap: () => app.selectFile(f),
                    commands: () => commands.file(f),
                    padding: const EdgeInsets.only(right: 10),
                    child: Row(children: [
                      Checkbox(
                        tristate: true,
                        value: f.staged ? (f.unstaged ? null : true) : false,
                        semanticLabel: 'Stage ${f.path}',
                        onChanged: conflicted
                            ? null
                            : (_) => f.unstaged
                                  ? app.act('Staging', (g, String p) => g.stage([p]), f.path)
                                  : app.act('Unstaging', (g, String p) => g.unstage([p]), f.path),
                      ),
                      Expanded(child: FileLabel(f)),
                    ]),
                  );
                },
              ),
      ),
      const Divider(),
      _CommitBox(app, staged),
    ]);
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text, {this.action});
  final String text;
  final Widget? action;
  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    color: context.slop.warn.withValues(alpha: .12),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
    child: Row(children: [Expanded(child: Text(text, style: TextStyle(fontSize: 12.5, color: context.slop.warn))), ?action]),
  );
}

class _OperationBar extends StatelessWidget {
  const _OperationBar(this.app);
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final repo = app.repo!, conflicts = repo.files.where((f) => f.kind == ChangeKind.conflicted).length;
    final name = switch (repo.operation) {
      Operation.merge => 'Merging',
      Operation.cherryPick => 'Cherry-picking',
      Operation.revert => 'Reverting',
      Operation.rebase => 'Rebasing',
      _ => 'Busy in another tool',
    };
    final next = switch (repo.operation) {
      Operation.foreign => 'Finish this operation in the tool that started it.',
      _ when conflicts > 0 => '$conflicts ${conflicts == 1 ? 'file has' : 'files have'} conflicts. Open each one to resolve it.',
      Operation.rebase => 'Conflicts resolved. Continue when ready.',
      _ => 'Conflicts resolved. Commit to finish.',
    };
    return Container(
      color: context.colors.secondaryContainer,
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(name, style: const TextStyle(fontWeight: FontWeight.w700)),
            Text(next, style: const TextStyle(fontSize: 12.5)),
          ]),
        ),
        if (repo.operation != Operation.foreign) TextButton(onPressed: Commands(context, app).abort, child: const Text('Abort')),
        if (repo.operation == Operation.rebase)
          FilledButton(onPressed: conflicts > 0 ? null : () => app.combine('Rebasing', (g, _) => g.continueRebase(), null), child: const Text('Continue')),
      ]),
    );
  }
}

class _CommitBox extends StatelessWidget {
  const _CommitBox(this.app, this.staged);
  final AppState app;
  final int staged;

  @override
  Widget build(BuildContext context) {
    final repo = app.repo!, op = repo.operation;
    final blocked = op == Operation.rebase || op == Operation.foreign || repo.hasConflicts || app.busy != null;
    final count = repo.files.length;
    final label = app.amend
        ? 'Amend last commit'
        : op != Operation.none
        ? 'Commit and finish'
        : staged > 0 || count == 0
        ? 'Commit to ${repo.head}'
        : 'Commit all $count ${count == 1 ? 'file' : 'files'} to ${repo.head}';
    return Padding(
      padding: const EdgeInsets.all(10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        TextField(controller: app.summary, decoration: const InputDecoration(hintText: 'Summary'), textCapitalization: TextCapitalization.sentences),
        const SizedBox(height: 6),
        TextField(controller: app.description, minLines: context.wide ? 3 : 1, maxLines: 6, decoration: const InputDecoration(hintText: 'Description')),
        if (repo.headSha != null && op == Operation.none)
          Row(children: [
            Checkbox(value: app.amend, semanticLabel: 'Amend last commit', onChanged: (v) => app.setAmend(v!)),
            GestureDetector(onTap: () => app.setAmend(!app.amend), child: const Text('Amend last commit')),
          ])
        else
          const SizedBox(height: 8),
        ListenableBuilder(
          listenable: app.summary,
          builder: (context, _) => FilledButton(
            onPressed: blocked || app.summary.text.trim().isEmpty || (count == 0 && !app.amend && op == Operation.none) ? null : app.makeCommit,
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ),
      ]),
    );
  }
}

class DiffView extends StatelessWidget {
  const DiffView(this.app, {super.key});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final f = app.file!, diff = app.diff, commit = app.source == DiffSource.commit;
    final conflicted = f.kind == ChangeKind.conflicted;
    // Partial work on deletions, conflicts and history makes no sense.
    final canPick = !commit && !conflicted && f.kind != ChangeKind.deleted;
    final unstaged = app.source == DiffSource.unstaged;
    final action = unstaged ? LineAction.stage : LineAction.unstage;
    final verb = unstaged ? 'Stage' : 'Unstage';
    Future<void> discard(Set<int> keys, String what) async {
      final yes = await app.ask('Discard $what?', message: 'This cannot be undone.', ok: 'Discard', danger: true);
      if (yes != null) await app.applyLines(keys, LineAction.discard);
    }

    final rows = <Object>[
      for (final h in diff?.hunks ?? const <Hunk>[]) ...[h, ...h.lines],
    ];
    final kind = previewKind(f.path), looking = kind != null && (rows.isEmpty || !app.asText);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        child: Row(children: [
          IconButton(tooltip: 'Close file', icon: Icon(context.wide ? Icons.close : Icons.arrow_back, size: 18), onPressed: app.closeFile),
          Expanded(child: FileLabel(f)),
          if (kind != null && rows.isNotEmpty)
            IconButton(tooltip: looking ? 'Show text' : 'Show preview', icon: Icon(looking ? Icons.notes : Icons.visibility_outlined, size: 18), onPressed: app.toggleText),
          if (!f.untracked) MenuButton(commands: () => Commands(context, app).inspect(f.path)),
        ]),
      ),
      // Always there when lines can be picked, so picking one does not move the others.
      if (conflicted || canPick && !looking || f.staged && f.unstaged)
        Container(
          constraints: const BoxConstraints(minHeight: 48),
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          child: Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
            if (f.staged && f.unstaged)
              SegmentedButton(
                showSelectedIcon: false,
                style: const ButtonStyle(visualDensity: VisualDensity.compact),
                segments: const [ButtonSegment(value: DiffSource.unstaged, label: Text('Unstaged')), ButtonSegment(value: DiffSource.staged, label: Text('Staged'))],
                selected: {app.source},
                onSelectionChanged: (s) => app.selectFile(f, s.first),
              ),
            if (conflicted) ...[
              // During a rebase git's own "ours" is the branch being rebased onto, so say what each side is.
              OutlinedButton(
                onPressed: () => app.act('Resolving', (g, String p) => g.resolve(p, ours: true), f.path),
                child: Text(app.repo!.operation == Operation.rebase ? 'Use the new base' : 'Use current branch'),
              ),
              OutlinedButton(
                onPressed: () => app.act('Resolving', (g, String p) => g.resolve(p, ours: false), f.path),
                child: Text(app.repo!.operation == Operation.rebase ? 'Use my commit' : 'Use incoming'),
              ),
              FilledButton(onPressed: () => _markResolved(f), child: const Text('Mark resolved')),
            ],
            if (!looking && canPick && app.lines.isEmpty && (diff?.hunks.isNotEmpty ?? false)) Text('Pick changed lines to ${verb.toLowerCase()} just those.', style: TextStyle(color: context.slop.dim)),
            if (app.lines.isNotEmpty) ...[
              FilledButton(onPressed: () => app.applyLines(app.lines, action), child: Text('$verb ${_lines(app.lines.length)}')),
              if (unstaged) OutlinedButton(onPressed: () => discard({...app.lines}, _lines(app.lines.length)), child: Text('Discard ${_lines(app.lines.length)}')),
            ],
          ]),
        ),
      const Divider(),
      if (diff?.note != null && !looking) Padding(padding: const EdgeInsets.all(14), child: Text(diff!.note!, style: TextStyle(color: context.slop.dim))),
      Expanded(
        child: looking && app.preview != null
            ? PreviewView(kind, app.preview!, svg: f.path.toLowerCase().endsWith('.svg'))
            : diff == null || looking
            ? const Center(child: SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)))
            : ListView.builder(
                itemCount: rows.length,
                itemBuilder: (context, i) => switch (rows[i]) {
                  final Hunk h => _HunkHeader(
                    h,
                    buttons: !canPick
                        ? const []
                        : [
                            (label: '$verb hunk', run: () => app.applyLines(_keys(h), action)),
                            if (unstaged) (label: 'Discard hunk', run: () => discard(_keys(h), 'this hunk')),
                          ],
                  ),
                  final DiffLine l => _Line(l, selected: app.lines.contains(l.type == LineType.context ? 0 : l.key), onTap: canPick && l.type != LineType.context ? () => app.toggleLine(l.key) : null),
                  _ => const SizedBox(),
                },
              ),
      ),
    ]);
  }

  static String _lines(int n) => n == 1 ? '1 line' : '$n lines';
  static Set<int> _keys(Hunk h) => {for (final l in h.lines) if (l.type != LineType.context) l.key};

  Future<void> _markResolved(FileChange f) async {
    final leftover = app.diff?.hunks.expand((h) => h.lines).any((l) => l.type != LineType.del && RegExp(r'^(<{7} |>{7} )').hasMatch(l.text)) ?? false;
    if (leftover && await app.ask('Conflict markers remain', message: '${f.path} still contains <<<<<<< or >>>>>>> lines. Edit the file first, unless they belong there.', ok: 'Mark anyway', danger: true) == null) return;
    await app.act('Resolving', (g, String p) => g.stage([p]), f.path);
  }
}

class _HunkHeader extends StatelessWidget {
  const _HunkHeader(this.hunk, {required this.buttons});
  final Hunk hunk;
  final List<({String label, VoidCallback run})> buttons;
  @override
  Widget build(BuildContext context) => Container(
    color: context.colors.surfaceContainer,
    constraints: const BoxConstraints(minHeight: 32),
    padding: const EdgeInsets.only(left: 12, right: 6),
    child: Row(children: [
      Expanded(child: Text(hunk.header, maxLines: 1, overflow: TextOverflow.ellipsis, style: mono.copyWith(color: context.slop.dim))),
      for (final b in buttons) TextButton(style: TextButton.styleFrom(visualDensity: VisualDensity.compact), onPressed: b.run, child: Text(b.label, style: const TextStyle(fontSize: 12.5))),
    ]),
  );
}

class _Line extends StatelessWidget {
  const _Line(this.line, {required this.selected, this.onTap});
  final DiffLine line;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final slop = context.slop, wide = context.wide;
    final (mark, color, background) = switch (line.type) {
      LineType.add => ('+', slop.add, slop.addBg),
      LineType.del => ('-', slop.del, slop.delBg),
      LineType.context => (' ', slop.dim, null),
    };
    Widget number(int? n) => SizedBox(width: wide ? 46 : 34, child: Text(n == null ? '' : '$n', textAlign: TextAlign.right, style: mono.copyWith(fontSize: 11, height: 1.65, color: slop.dim)));
    return Material(
      color: selected ? context.colors.secondaryContainer : background ?? Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(border: Border(left: BorderSide(width: 3, color: selected ? context.colors.primary : Colors.transparent))),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (wide || line.type == LineType.del) number(line.oldNo),
            if (wide || line.type != LineType.del) number(line.newNo),
            SizedBox(width: 24, child: Text(mark, textAlign: TextAlign.center, style: mono.copyWith(color: color, fontWeight: FontWeight.w700))),
            Expanded(child: Text(line.text.replaceAll('\t', '    '), style: mono)),
            const SizedBox(width: 8),
          ]),
        ),
      ),
    );
  }
}
