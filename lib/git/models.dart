/// Plain data only: everything here crosses isolate boundaries, so no native handles.
library;

import 'dart:typed_data';

import 'mesh.dart';

enum ErrorCode { other, noIdentity, unmerged, cancelled, hook }

class GitError implements Exception {
  const GitError(this.message, [this.code = ErrorCode.other]);
  final String message;
  final ErrorCode code;
  @override
  String toString() => message;
}

/// Thrown when a key has to be unlocked before the operation can be tried again.
class NeedPassphrase implements Exception {
  const NeedPassphrase(this.keyPath);
  final String keyPath;
}

class BranchInfo {
  const BranchInfo(this.name, this.sha, {this.isHead = false, this.upstream, this.ahead = 0, this.behind = 0});
  final String name, sha;
  final bool isHead;

  /// For example `origin/main`. Null when nothing is tracked or the tracked branch is gone.
  final String? upstream;
  final int ahead, behind;
}

class NamedRef {
  const NamedRef(this.name, this.sha);
  final String name, sha;
}

class StashInfo {
  const StashInfo(this.sha, this.message);
  final String sha, message;
}

class RemoteInfo {
  const RemoteInfo(this.name, this.url);
  final String name, url;
}

enum ChangeKind { added, modified, deleted, renamed, conflicted }

class FileChange {
  const FileChange(this.path, this.kind, {this.oldPath, this.staged = false, this.unstaged = false, this.untracked = false});
  final String path;
  final String? oldPath;
  final ChangeKind kind;
  final bool staged, unstaged, untracked;
}

/// What the repository is in the middle of, if anything.
enum Operation { none, merge, cherryPick, revert, rebase, foreign }

class RepoState {
  const RepoState({
    required this.path,
    required this.head,
    required this.headSha,
    required this.detached,
    required this.operation,
    required this.message,
    required this.branches,
    required this.remoteBranches,
    required this.tags,
    required this.remotes,
    required this.stashes,
    required this.files,
    required this.warnings,
    this.lfsMissing = 0,
  });
  final String path, head;
  final String? headSha;
  final bool detached;
  final Operation operation;

  /// The message git prepared for a merge, cherry-pick or revert.
  final String message;
  final List<BranchInfo> branches;
  final List<NamedRef> remoteBranches, tags;
  final List<RemoteInfo> remotes;
  final List<StashInfo> stashes;
  final List<FileChange> files;
  final List<String> warnings;

  /// Checked out files that are still Git LFS pointers.
  final int lfsMissing;

  BranchInfo? get branch => branches.where((b) => b.isHead).firstOrNull;
  bool get hasConflicts => files.any((f) => f.kind == ChangeKind.conflicted);
}

class CommitInfo {
  const CommitInfo(this.sha, this.parents, this.message, this.author, this.email, this.time);
  final String sha, message, author, email;
  final List<String> parents;

  /// Seconds since the epoch.
  final int time;
  String get short => sha.substring(0, 7);
  String get summary => message.split('\n').first;
  String get body => message.contains('\n') ? message.substring(message.indexOf('\n')).trim() : '';
}

class BlameLine {
  const BlameLine(this.text, this.sha, this.author, this.time);
  final String text, sha, author;
  final int time;
}

enum LineType { context, add, del }

/// Line numbers are one-based and null on the side where the line does not exist.
class DiffLine {
  const DiffLine(this.type, this.oldNo, this.newNo, this.text);
  final LineType type;
  final int? oldNo, newNo;
  final String text;

  /// Identifies a changed line for partial staging.
  int get key => type == LineType.del ? -oldNo! : newNo!;
}

class Hunk {
  const Hunk(this.header, this.lines);
  final String header;
  final List<DiffLine> lines;
}

class FileDiff {
  const FileDiff(this.hunks, {this.note});
  final List<Hunk> hunks;
  final String? note;
}

enum PreviewKind { image, video, model }

PreviewKind? previewKind(String path) => switch (path.split('.').last.toLowerCase()) {
  'png' || 'jpg' || 'jpeg' || 'gif' || 'webp' || 'bmp' || 'ico' || 'svg' => PreviewKind.image,
  'mp4' || 'm4v' || 'mov' || 'mkv' || 'webm' || 'avi' || 'ogv' || 'mpg' || 'mpeg' => PreviewKind.video,
  'glb' || 'gltf' || 'obj' || 'stl' => PreviewKind.model,
  _ => null,
};

/// One version of a file to look at. Videos are played from [path] if they have a file of their own.
class Preview {
  const Preview(this.key, this.size, {this.bytes, this.path, this.mesh, this.note});

  /// Same key, same content.
  final String key;
  final int size;
  final Uint8List? bytes;
  final String? path;
  final Mesh? mesh;

  /// Why there is nothing to see.
  final String? note;
}

typedef Previews = ({Preview? before, Preview? after});

enum DiffSource { commit, staged, unstaged }

enum LineAction { stage, unstage, discard }

enum StepAction { pick, reword, squash, fixup, drop }

class RebaseStep {
  const RebaseStep(this.sha, this.action, {this.message});
  RebaseStep.fromJson(Map<String, dynamic> j)
    : sha = j['sha'] as String,
      action = StepAction.values.byName(j['action'] as String),
      message = j['message'] as String?;
  final String sha;
  final StepAction action;

  /// Replacement message, for [StepAction.reword].
  final String? message;
  Map<String, dynamic> toJson() => {'sha': sha, 'action': action.name, 'message': message};
}
