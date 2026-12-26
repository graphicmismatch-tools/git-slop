enum EdgeKind { pass, top, bottom }

/// A line in one graph row. Top edges run from the row's top to its dot, bottom edges from the dot down.
class Edge {
  const Edge(this.from, this.to, this.kind, this.color);
  final int from, to;

  /// The lane whose colour to use, so a side branch looks the same from fork to merge.
  final int color;
  final EdgeKind kind;
}

class GraphRow {
  const GraphRow(this.lane, this.edges, this.width);
  final int lane, width;
  final List<Edge> edges;
}

/// Assigns commits (children before parents) to lanes.
List<GraphRow> layoutGraph(Iterable<({String sha, List<String> parents})> commits) {
  final lanes = <String?>[]; // the sha each lane is waiting for
  int free() {
    final i = lanes.indexOf(null);
    if (i >= 0) return i;
    lanes.add(null);
    return lanes.length - 1;
  }

  return [
    for (final c in commits)
      () {
        final edges = <Edge>[];
        final waiting = lanes.indexOf(c.sha);
        final lane = waiting >= 0 ? waiting : free();
        for (var i = 0; i < lanes.length; i++) {
          if (lanes[i] == c.sha) {
            edges.add(Edge(i, lane, EdgeKind.top, i));
            lanes[i] = null;
          } else if (lanes[i] != null) {
            edges.add(Edge(i, i, EdgeKind.pass, i));
          }
        }
        var width = lanes.length;
        for (final parent in c.parents) {
          var target = lanes.indexOf(parent);
          final joins = target >= 0;
          if (!joins) target = lanes[lane] == null ? lane : free();
          lanes[target] = parent;
          edges.add(Edge(lane, target, EdgeKind.bottom, joins ? lane : target));
        }
        if (lanes.length > width) width = lanes.length;
        while (lanes.isNotEmpty && lanes.last == null) {
          lanes.removeLast();
        }
        return GraphRow(lane, edges, width);
      }(),
  ];
}
