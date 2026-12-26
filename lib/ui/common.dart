import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../state.dart';
import 'theme.dart';

/// One command. The same list feeds context menus and the command palette.
class Cmd {
  const Cmd(this.label, this.icon, this.run, {this.danger = false, this.group = false});
  final String label;
  final IconData icon;
  final void Function() run;
  final bool danger;

  /// Draws a separator above this one.
  final bool group;
}

Future<void> showCommands(BuildContext context, Offset at, List<Cmd> commands) async {
  final size = MediaQuery.sizeOf(context);
  final picked = await showMenu<Cmd>(
    context: context,
    position: RelativeRect.fromLTRB(at.dx, at.dy, size.width - at.dx, size.height - at.dy),
    constraints: const BoxConstraints(maxWidth: 380),
    items: [
      for (final c in commands) ...[
        if (c.group) const PopupMenuDivider(),
        PopupMenuItem(
          value: c,
          height: context.wide ? 34 : 46,
          child: Row(children: [
            Icon(c.icon, size: 17, color: c.danger ? context.colors.error : context.slop.dim),
            const SizedBox(width: 12),
            Flexible(child: Text(c.label, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13.5, color: c.danger ? context.colors.error : null))),
          ]),
        ),
      ],
    ],
  );
  picked?.run();
}

/// A list row that opens [commands] on right click, long press, or its menu button.
class SlopRow extends StatelessWidget {
  const SlopRow({super.key, required this.child, this.onTap, this.onDoubleTap, this.commands, this.selected = false, this.menuButton = false, this.height, this.padding = const EdgeInsets.symmetric(horizontal: 10)});
  final Widget child;
  final VoidCallback? onTap, onDoubleTap;
  final List<Cmd> Function()? commands;
  final bool selected, menuButton;
  final double? height;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    Offset at = Offset.zero;
    void open() => showCommands(context, at, commands!());
    return Material(
      color: selected ? context.colors.secondaryContainer : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        onDoubleTap: onDoubleTap,
        onTapDown: (d) => at = d.globalPosition,
        onSecondaryTapDown: (d) => at = d.globalPosition,
        onSecondaryTap: commands == null ? null : open,
        onLongPress: commands == null ? null : open,
        child: SizedBox(
          height: height ?? context.row,
          child: Padding(
            padding: padding,
            child: Row(children: [
              Expanded(child: child),
              if (menuButton && commands != null) MenuButton(commands: commands!),
            ]),
          ),
        ),
      ),
    );
  }
}

class MenuButton extends StatelessWidget {
  const MenuButton({super.key, required this.commands, this.icon = Icons.more_vert, this.tooltip = 'Actions'});
  final List<Cmd> Function() commands;
  final IconData icon;
  final String tooltip;

  @override
  Widget build(BuildContext context) => Builder(
    builder: (context) => IconButton(
      tooltip: tooltip,
      icon: Icon(icon, size: 17, color: context.slop.dim),
      constraints: BoxConstraints.tightFor(width: context.wide ? 26 : 44, height: context.wide ? 26 : 44),
      padding: EdgeInsets.zero,
      onPressed: () {
        final box = context.findRenderObject()! as RenderBox;
        showCommands(context, box.localToGlobal(Offset(0, box.size.height)), commands());
      },
    ),
  );
}

class Pill extends StatelessWidget {
  const Pill(this.text, {super.key, required this.color, this.icon, this.solid = false});
  final String text;
  final Color color;
  final IconData? icon;
  final bool solid;

  @override
  Widget build(BuildContext context) {
    final ink = solid ? context.colors.surface : color;
    return Container(
      margin: const EdgeInsets.only(right: 5),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      constraints: const BoxConstraints(maxWidth: 170),
      decoration: BoxDecoration(color: solid ? color : color.withValues(alpha: .13), borderRadius: BorderRadius.circular(4), border: Border.all(color: color.withValues(alpha: .55))),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (icon != null) ...[Icon(icon, size: 11, color: ink), const SizedBox(width: 3)],
        Flexible(child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, height: 1.25, fontWeight: FontWeight.w600, color: ink))),
      ]),
    );
  }
}

class Empty extends StatelessWidget {
  const Empty(this.title, this.detail, {super.key, this.child});
  final String title, detail;
  final Widget? child;
  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(28),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Text(title, style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 6),
        Text(detail, textAlign: TextAlign.center, style: TextStyle(color: context.slop.dim)),
        if (child != null) ...[const SizedBox(height: 16), child!],
      ]),
    ),
  );
}

String ago(int seconds) {
  final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(seconds * 1000));
  if (d.inMinutes < 1) return 'now';
  if (d.inHours < 1) return '${d.inMinutes}m ago';
  if (d.inDays < 1) return '${d.inHours}h ago';
  if (d.inDays < 30) return '${d.inDays}d ago';
  return date(seconds).substring(0, 10);
}

String date(int seconds) => DateTime.fromMillisecondsSinceEpoch(seconds * 1000).toString().substring(0, 16);

void copy(AppState app, String text, String what) {
  Clipboard.setData(ClipboardData(text: text));
  app.notify('Copied $what');
}

/// The dialog behind every prompt in the app.
Future<List<String>?> askDialog(BuildContext context, String title, {String? message, List<Field> fields = const [], String ok = 'OK', bool danger = false}) =>
    showDialog<List<String>>(context: context, builder: (_) => _AskDialog(title, message, fields, ok, danger));

class _AskDialog extends StatefulWidget {
  const _AskDialog(this.title, this.message, this.fields, this.ok, this.danger);
  final String title, ok;
  final String? message;
  final List<Field> fields;
  final bool danger;
  @override
  State<_AskDialog> createState() => _AskDialogState();
}

class _AskDialogState extends State<_AskDialog> {
  late final inputs = [for (final f in widget.fields) TextEditingController(text: f.initial)];
  bool get ready => [for (final (i, f) in widget.fields.indexed) f.optional || inputs[i].text.trim().isNotEmpty].every((x) => x);
  void submit() {
    if (ready) Navigator.pop(context, [for (final c in inputs) c.text]);
  }

  @override
  void dispose() {
    for (final c in inputs) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
    content: SizedBox(
      width: 420,
      child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (widget.message != null) SelectableText(widget.message!, style: TextStyle(color: context.slop.dim, height: 1.4)),
          for (final (i, f) in widget.fields.indexed)
            Padding(
              padding: const EdgeInsets.only(top: 14),
              child: TextField(
                controller: inputs[i],
                autofocus: i == 0,
                obscureText: f.secret,
                enableSuggestions: !f.secret,
                autocorrect: false,
                minLines: 1,
                maxLines: f.lines,
                decoration: InputDecoration(labelText: f.optional ? '${f.label} (optional)' : f.label),
                onChanged: (_) => setState(() {}),
                onSubmitted: f.lines > 1 ? null : (_) => submit(),
              ),
            ),
        ]),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(
        autofocus: widget.fields.isEmpty,
        style: widget.danger ? FilledButton.styleFrom(backgroundColor: context.colors.error, foregroundColor: context.colors.onError) : null,
        onPressed: ready ? submit : null,
        child: Text(widget.ok),
      ),
    ],
  );
}
