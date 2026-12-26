import 'package:material_ui/material_ui.dart' hide Tab;

import '../git/models.dart';
import '../state.dart';
import 'commands.dart';
import 'common.dart';
import 'dialogs.dart';
import 'theme.dart';

/// Branches, remotes, tags and stashes.
class Sidebar extends StatefulWidget {
  const Sidebar(this.app, {super.key});
  final AppState app;
  @override
  State<Sidebar> createState() => _SidebarState();
}

class _SidebarState extends State<Sidebar> {
  String filter = '';
  final closed = <String>{};

  @override
  Widget build(BuildContext context) {
    final app = widget.app, repo = app.repo!, commands = Commands(context, app), slop = context.slop;
    bool match(String s) => s.toLowerCase().contains(filter.toLowerCase());

    List<Widget> section(String title, List<Widget> rows, {(String, VoidCallback)? action}) => [
      SlopRow(
        height: context.wide ? 32 : 46,
        onTap: () => setState(() => closed.contains(title) ? closed.remove(title) : closed.add(title)),
        padding: const EdgeInsets.only(left: 6, right: 6),
        child: Row(children: [
          Icon(closed.contains(title) ? Icons.chevron_right : Icons.expand_more, size: 17, color: slop.dim),
          const SizedBox(width: 4),
          Expanded(child: Text('$title  ${rows.length}', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: slop.dim))),
          if (action != null)
            IconButton(
              tooltip: action.$1,
              onPressed: action.$2,
              icon: const Icon(Icons.add, size: 17),
              padding: EdgeInsets.zero,
              constraints: BoxConstraints.tightFor(width: context.wide ? 26 : 44, height: context.wide ? 26 : 44),
            ),
        ]),
      ),
      if (!closed.contains(title)) ...rows,
    ];

    Widget item(String name, IconData icon, String sha, List<Cmd> Function() menu, {bool bold = false, Widget? trailing, VoidCallback? open}) => SlopRow(
      selected: app.commit?.sha == sha,
      onTap: () => app.reveal(sha),
      onDoubleTap: context.wide ? open : null,
      commands: menu,
      menuButton: true,
      padding: const EdgeInsets.only(left: 14, right: 6),
      child: Row(children: [
        Icon(icon, size: 15, color: bold ? context.colors.primary : slop.dim),
        const SizedBox(width: 8),
        Expanded(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: bold ? const TextStyle(fontWeight: FontWeight.w700) : null)),
        ?trailing,
      ]),
    );

    return Column(children: [
      Padding(
        padding: const EdgeInsets.all(8),
        child: TextField(onChanged: (v) => setState(() => filter = v), decoration: const InputDecoration(hintText: 'Filter', prefixIcon: Icon(Icons.filter_list, size: 16))),
      ),
      Expanded(
        child: ListView(children: [
          ...section('Branches', [
            for (final b in repo.branches)
              if (match(b.name))
                item(b.name, b.isHead ? Icons.check_circle : Icons.commit, b.sha, () => commands.branch(b),
                    bold: b.isHead,
                    trailing: b.ahead + b.behind == 0 ? null : _Counts(b),
                    open: b.isHead ? null : () => app.act('Checking out', (g, String n) => g.checkoutBranch(n), b.name)),
          ], action: ('New branch', commands.newBranch)),
          ...section('Remotes', [
            for (final b in repo.remoteBranches)
              if (match(b.name)) item(b.name, Icons.cloud_outlined, b.sha, () => commands.remoteBranch(b), open: () => app.act('Checking out', (g, String n) => g.checkoutRemote(n), b.name)),
          ], action: ('Manage remotes', () => showRemotes(context, app))),
          ...section('Tags', [
            for (final t in repo.tags.reversed)
              if (match(t.name)) item(t.name, Icons.sell_outlined, t.sha, () => commands.tag(t)),
          ], action: repo.headSha == null ? null : ('New tag', () => commands.newTag(repo.headSha!, commands.here))),
          ...section('Stashes', [
            for (final s in repo.stashes)
              if (match(s.message)) item(s.message, Icons.archive_outlined, s.sha, () => commands.stashed(s)),
          ], action: ('Stash changes', commands.stash)),
        ]),
      ),
    ]);
  }
}

class _Counts extends StatelessWidget {
  const _Counts(this.b);
  final BranchInfo b;
  @override
  Widget build(BuildContext context) => Tooltip(
    message: '${b.ahead} to push, ${b.behind} to pull',
    child: Text([if (b.ahead > 0) '↑${b.ahead}', if (b.behind > 0) '↓${b.behind}'].join(' '), style: TextStyle(fontSize: 12, color: context.colors.primary)),
  );
}
