# ``Git``

Read files from a commit of a local Git repository.

## Overview

A checkout is a moving target: files change while they are read, and they contain work that nobody committed. A commit
never changes, and its name stands for the exact state of all files. ``GitRepository`` reads that state directly from the
repository's database, without the `git` program and without a checkout.

```swift
import Git

let repository = try GitRepository(at: folder)
let commit = try repository.commit("main")
for file in try repository.files(of: commit, in: "content") where file.kind == .regular {
    let bytes = try repository.contents(of: file)
    print(file.path, bytes.count)
}
```

Nothing is written, and nothing that a repository configures is run. Every object is compared with its name, so damage
is an error and never different content.

A commit can be named in the ways that people know from Git: by a branch or tag, by the first digits of its name, or from
there with `~` and `^`, such as `v1~2`. See ``GitRepository/commit(_:)``.

A branch moves on. To follow one, make a new ``GitRepository`` and compare the ``GitCommit/id`` with the last one.

### What the bytes are

The bytes of a file are the ones in the commit. A checkout can differ, because Git may convert line endings or run a
filter. A file in Git LFS is a short pointer in the commit, and that pointer is what you get.

### In the App Sandbox

The app needs access to the folder of the repository. A linked worktree and a shared clone keep their data in another
folder, to which the app needs access as well. Without it, the error is ``GitError/unreadable(_:)``.

## Topics

### Reading

- ``GitRepository``
- ``GitCommit``
- ``GitFile``
- ``ObjectID``

### Errors

- ``GitError``
