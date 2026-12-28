# Changelog

## 0.2.0

- Reads repositories whose references are stored as `reftable`, which Git 3.0 is to use for new repositories.
- `commit(_:)` accepts shortened object names from four digits on. If they fit several commits, it throws the new `GitError.ambiguousName`.
- `commit(_:)` accepts the endings `~`, `~3`, `^`, `^2`, `^0`, `^{commit}` and `^{}`, and `@` for `HEAD`.
- In a SHA-256 repository, 40 digits are a shortened name and no longer an unknown one.
- Accepts the repository extensions `objectStorage = files` and `submodulePathConfig` of newer Git versions.

## 0.1.0

The first version.

- `GitRepository` opens a local repository, resolves a branch, tag or commit, and reads the files of a commit. It supports SHA-1 and SHA-256, loose and packed objects, linked worktrees, bare, shallow and shared clones.
