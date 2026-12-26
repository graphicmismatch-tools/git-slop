import 'package:material_ui/material_ui.dart' hide Tab;

import '../git/graph.dart';
import '../state.dart';
import 'changes.dart';
import 'commands.dart';
import 'common.dart';
import 'theme.dart';

class HistoryView extends StatelessWidget {
  const HistoryView(this.app, {super.key});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final repo = app.repo!, wip = repo.files.isNotEmpty && !app.filtered;
    final extra = wip ? 1 : 0;
    // Wide graphs would push the messages off a phone, so lanes past the limit are clipped.
    final maxLanes = context.wide ? 16 : 5;
    final lanes = app.filtered ? 0 : app.graph.take(400).fold(1, (m, r) => r.width > m ? r.width : m).clamp(1, maxLanes);
    return Column(children: [
      Padding(
        padding: const EdgeInsets.all(8),
        child: Row(children: [
          Expanded(child: _Search(app)),
          const SizedBox(width: 6),
          if (app.fileFilter != null)
            InputChip(label: Text(app.fileFilter!.split('/').last), onDeleted: () => app.filterFile(null))
          else
            FilterChip(label: const Text('All branches'), selected: app.allBranches, onSelected: (_) => app.toggleAllBranches()),
        ]),
      ),
      const Divider(),
      Expanded(
        child: app.commits.isEmpty && !wip
            ? (app.filtered ? const Empty('No matches', 'Try a word from the message, an author, or a commit ID.') : const Empty('No commits yet', 'Add some files, then make your first commit.'))
            : ListView.builder(
                itemExtent: context.wide ? 30 : 56,
                itemCount: app.commits.length + extra + (app.hasMore ? 1 : 0),
                itemBuilder: (context, i) {
                  if (wip && i == 0) return _wip(context, lanes);
                  final n = i - extra;
                  if (n >= app.commits.length) {
                    WidgetsBinding.instance.addPostFrameCallback((_) => app.loadMore());
                    return const Center(child: SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)));
                  }
                  return _CommitRow(app, n, lanes);
                },
              ),
      ),
    ]);
  }

  Widget _wip(BuildContext context, int lanes) => SlopRow(
    onTap: () => app.show(Tab.changes),
    padding: const EdgeInsets.only(right: 10),
    child: Row(children: [
      SizedBox(width: 16 + lanes * 14, child: Icon(Icons.edit_note, size: 17, color: context.slop.warn)),
      Text('${app.repo!.files.length} uncommitted ${app.repo!.files.length == 1 ? 'change' : 'changes'}', style: TextStyle(color: context.slop.warn, fontWeight: FontWeight.w600)),
    ]),
  );
}

class _Search extends StatefulWidget {
  const _Search(this.app);
  final AppState app;
  @override
  State<_Search> createState() => _SearchState();
}

class _SearchState extends State<_Search> {
  late final text = TextEditingController(text: widget.app.query);
  @override
  void dispose() {
    text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TextField(
    controller: text,
    onChanged: widget.app.search,
    decoration: InputDecoration(
      hintText: 'Search messages, authors, IDs',
      prefixIcon: const Icon(Icons.search, size: 17),
      suffixIcon: widget.app.query.isEmpty
          ? null
          : IconButton(
              tooltip: 'Clear',
              icon: const Icon(Icons.close, size: 16),
              onPressed: () {
                text.clear();
                widget.app.search('');
              },
            ),
    ),
  );
}

class _CommitRow extends StatelessWidget {
  const _CommitRow(this.app, this.index, this.lanes);
  final AppState app;
  final int index, lanes;

  @override
  Widget build(BuildContext context) {
    final c = app.commits[index], wide = context.wide, slop = context.slop;
    final row = app.graph[index];
    final laneColor = slop.lanes[row.lane % slop.lanes.length];
    final pills = [
      for (final r in app.refs[c.sha] ?? const <({String name, RefKind kind, bool head})>[])
        Pill(
          r.name,
          solid: r.head,
          color: r.kind == RefKind.tag ? slop.warn : r.kind == RefKind.remote ? slop.dim : laneColor,
          icon: switch (r.kind) { RefKind.tag => Icons.sell, RefKind.remote => Icons.cloud, _ => null },
        ),
    ];
    final title = Text(c.summary, maxLines: 1, overflow: TextOverflow.ellipsis);
    final meta = TextStyle(fontSize: 12, color: slop.dim);
    return SlopRow(
      selected: app.commit?.sha == c.sha,
      onTap: () => app.selectCommit(c),
      commands: () => Commands(context, app).commit(c),
      height: double.infinity,
      padding: const EdgeInsets.only(right: 10),
      child: Row(children: [
        if (app.filtered)
          const SizedBox(width: 12)
        else
          SizedBox(
            width: 16 + lanes * 14,
            height: double.infinity,
            child: ClipRect(child: CustomPaint(painter: _GraphPainter(row, slop.lanes, context.colors.surface, head: c.sha == app.repo!.headSha))),
          ),
        Expanded(
          child: wide
              ? Row(children: [...pills.take(4), if (pills.length > 4) Text('+${pills.length - 4} ', style: meta), Expanded(child: title)])
              : Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  title,
                  const SizedBox(height: 3),
                  Row(children: [...pills.take(2).map((p) => Flexible(child: p)), Flexible(child: Text('${c.author}, ${ago(c.time)}', maxLines: 1, overflow: TextOverflow.ellipsis, style: meta))]),
                ]),
        ),
        if (wide) ...[
          SizedBox(width: 130, child: Padding(padding: const EdgeInsets.only(left: 12), child: Text(c.author, maxLines: 1, overflow: TextOverflow.ellipsis, style: meta))),
          SizedBox(width: 76, child: Text(ago(c.time), textAlign: TextAlign.right, style: meta)),
        ],
      ]),
    );
  }
}

class _GraphPainter extends CustomPainter {
  _GraphPainter(this.row, this.lanes, this.background, {required this.head});
  final GraphRow row;
  final List<Color> lanes;
  final Color background;
  final bool head;

  static double _x(int lane) => 15.0 + lane * 14;

  @override
  void paint(Canvas canvas, Size size) {
    final mid = size.height / 2;
    for (final e in row.edges) {
      final paint = Paint()
        ..color = lanes[e.color % lanes.length]
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2;
      final a = _x(e.from), b = _x(e.to);
      final (top, bottom) = switch (e.kind) { EdgeKind.pass => (0.0, size.height), EdgeKind.top => (0.0, mid), EdgeKind.bottom => (mid, size.height) };
      final path = Path()..moveTo(a, top);
      // Leave the dot sideways and arrive at the row edge vertically, so neighbouring rows join smoothly.
      if (a == b) {
        path.lineTo(b, bottom);
      } else if (e.kind == EdgeKind.top) {
        path.quadraticBezierTo(a, mid, b, mid);
      } else {
        path.quadraticBezierTo(b, mid, b, bottom);
      }
      canvas.drawPath(path, paint);
    }
    final center = Offset(_x(row.lane), mid), color = lanes[row.lane % lanes.length];
    canvas.drawCircle(center, head ? 6 : 4.5, Paint()..color = color);
    if (head) canvas.drawCircle(center, 3, Paint()..color = background);
  }

  @override
  bool shouldRepaint(_GraphPainter old) => old.row != row || old.lanes != lanes || old.head != head;
}

/// Message, author and changed files of the selected commit.
class CommitDetail extends StatelessWidget {
  const CommitDetail(this.app, {super.key});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final c = app.commit!, dim = TextStyle(color: context.slop.dim, fontSize: 12.5);
    return ListView(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 4, 0),
        child: Row(children: [
          Expanded(child: SelectableText(c.short, style: mono.copyWith(color: context.colors.primary))),
          MenuButton(commands: () => Commands(context, app).commit(c)),
          IconButton(tooltip: 'Close', icon: const Icon(Icons.close, size: 17), onPressed: app.closeCommit),
        ]),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(14, 2, 14, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SelectableText(c.summary, style: Theme.of(context).textTheme.titleMedium),
          if (c.body.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: SelectableText(c.body, style: const TextStyle(height: 1.45))),
          const SizedBox(height: 10),
          SelectableText('${c.author} <${c.email}>\n${date(c.time)}', style: dim),
          if (c.parents.isNotEmpty)
            Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
              Text(c.parents.length == 1 ? 'Parent' : 'Parents', style: dim),
              for (final s in c.parents) TextButton(onPressed: () => app.reveal(s), child: Text(s.substring(0, 7), style: mono)),
            ]),
        ]),
      ),
      const Divider(),
      Padding(padding: const EdgeInsets.fromLTRB(14, 10, 14, 6), child: Text('${app.commitFiles.length} changed ${app.commitFiles.length == 1 ? 'file' : 'files'}', style: dim)),
      for (final f in app.commitFiles)
        SlopRow(
          selected: app.file?.path == f.path,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          onTap: () => app.selectFile(f),
          commands: () => Commands(context, app).inspect(f.path),
          child: FileLabel(f),
        ),
    ]);
  }
}
