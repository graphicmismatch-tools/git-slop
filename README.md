# git-slop

A visual git client for Android, Linux, Windows and macOS, from one Flutter codebase. No web view, and it works without the `git` command, though hooks need it.

## What it does

- **Everyday work:** clone into any folder, commit, and one button that offers the next step (publish, pull, push or fetch)
- **Staging:** by file, hunk or single line, plus amend, undo and stash
- **Previews:** images, videos and 3D models (GLB, glTF, OBJ, STL), before and after a change
- **History:** commit graph with search, file history and blame
- **Branches:** merge, squash merge, rebase, cherry-pick, revert and reset
- **Interactive rebase:** reorder, reword, squash, fixup and drop
- **Tags:** create, push one or all, delete locally or on the remote
- **Force push** that refuses to overwrite commits you have not fetched
- **Git LFS** on every platform, without installing `git-lfs`. Large files download when you check them out, and right-clicking a new file can put its type in LFS
- **Commit signing** with an SSH key, or with GPG on desktop
- **Hooks** on desktop. If one refuses, you see what it said and can skip it
- **Conflicts:** pick a side per file or fix it in your editor, then continue or abort
- **Command palette:** Ctrl+P. Commit with Ctrl+Enter, refresh with F5, open the in-app help with F1

Right-click (or long-press) a commit, branch, tag, stash or file to see what you can do with it.

## Signing in

SSH goes through libssh2 and OpenSSL, inside libgit2. Git LFS over SSH uses your system's OpenSSH, or dartssh2 on Android. git-slop offers the keys named in `~/.ssh/config`, then your SSH agent, then the other keys in `~/.ssh`. Unknown servers are shown with their fingerprint before anything is sent, and a server whose key changed is refused.

Keys can be created and imported in the app. On Android they live in private app storage and are left out of backups. Passphrases and HTTPS tokens are kept in memory only. On desktop, HTTPS also uses git's own credential helper if git is installed.

## Limits

- Hooks need `git` installed and do not run on Android. These run: `pre-commit`, `prepare-commit-msg`, `commit-msg`, `post-commit`, `pre-merge-commit`, `post-merge`, `post-checkout`, `pre-rebase` and `pre-push`. Commits replayed by a rebase, cherry-pick or revert do not trigger the commit hooks.
- Signatures are made but not checked: history does not show whether a commit is verified.
- Git LFS file locking and the `git-lfs-transfer` SSH protocol are not supported. Servers that offer LFS over HTTPS, like GitHub and GitLab, work with SSH remotes too.
- 3D previews show shape, colors and textures, not animations, vertex colors or Draco/meshopt/Basis compression.
- Android and macOS play videos with the system's own player, so some formats do not play there: Android lacks MPEG-2 and Ogg, macOS most besides MP4 and MOV.
- Submodules are shown but not updated.
- From `~/.ssh/config`, only `Host`, `HostName`, `User`, `Port` and `IdentityFile` are read. Jump hosts do not work.
- macOS builds are Apple Silicon only, and Linux and Windows builds are x64 only, because of the bundled libgit2.

## Building

Install [Flutter](https://docs.flutter.dev/get-started/install). Linux also needs `clang cmake ninja-build libgtk-3-dev`. For Linux and Windows, build the video decoder once with `tool/libmpv.sh` or `tool/libmpv.sh windows`, on Linux or WSL; what it needs is listed at its top.

```sh
flutter run                    # this computer
flutter build linux            # or windows, macos, apk
flutter test                   # tests that need sshd, git-lfs or gpg are skipped without them
```

Windows and macOS apps have to be built on those systems. Pushing a tag like `v1.0.0` makes GitHub Actions test and build all four and publish them as a release.

Without the signing secrets listed in `.github/workflows/release.yml`, each APK is signed with a throwaway key, so Android will not install one over another.

## License

MIT, © graphicmismatch. The Linux and Windows apps bundle [mpv](https://mpv.io) and [FFmpeg](https://ffmpeg.org) to play videos, under the LGPL 2.1. `tool/libmpv.sh` names the exact sources and builds them, and the licenses are in the app's `data/licenses` folder.
