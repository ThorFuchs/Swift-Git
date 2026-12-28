# Swift Git

Reads files from a commit of a local Git repository, in Swift and without the `git` program. It never writes.

**Status:** early. Before 1.0, a minor version can change the API. See the [changelog](CHANGELOG.md).

```swift
.package(url: "https://github.com/ThorFuchs/Swift-Git.git", from: "0.1.0")
```

```swift
import Git

let repository = try GitRepository(at: folder)
let commit = try repository.commit("main")          // also a tag, "HEAD" or a full object name
for file in try repository.files(of: commit, in: "content") where file.kind == .regular {
    let bytes = try repository.contents(of: file)
}
```

A commit never changes, so its files fit together, whatever happens in the working directory meanwhile. Every object is compared with its name: damage is an error, never different content.

## What it reads

| | |
|---|---|
| Object names | SHA-1 and SHA-256 |
| Objects | loose, packs with deltas, shared object directories |
| References | loose, `packed-refs`, linked worktrees |
| Repositories | with a working directory, bare, shallow |
| `reftable` references | not yet, refused with an error |
| Partial clones | what is there; a missing object is an error |
| `main~1`, abbreviated names, history, differences, status | no |

Symbolic links and submodules are listed as such. A file in Git LFS is the pointer that the commit contains, and line endings are the ones in the commit. Hooks, filters and helpers never run.

All limits are finite, see the parameters named `maximum`.

## Use it for something else

For repositories on GitHub without a clone, use [Swift-GitHub](https://github.com/ThorFuchs/Swift-GitHub).

## Development

```bash
swift test                      # makes repositories with git and compares every file with it
bash Scripts/build-docs.sh      # the DocC archive
bash Scripts/make-fixtures.sh   # makes the repositories in Tests/GitTests/Fixtures again
```

Requires Swift 6.4, macOS 15 or iOS 18, or Linux with `zlib1g-dev`. The only dependency is the system's zlib. The tests need `git`; on iOS only the fixtures are read.

To release, merge a pull request that changes `VERSION` and adds the section to `CHANGELOG.md`. The workflow *Release* then creates the tag and the GitHub release.

## License

Apache-2.0
