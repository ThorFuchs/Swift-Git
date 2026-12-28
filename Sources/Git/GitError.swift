/// Why something could not be read. No case contains an absolute path or the content of an object.
@nonexhaustive
public enum GitError: Error, Sendable, Hashable, CustomStringConvertible {
    /// There is no Git repository at this place, or it cannot be read.
    case notARepository
    /// The repository uses a feature that this version does not read, such as an extension that is newer.
    case unsupported(String)
    /// There is no such branch, tag or commit.
    case unknownRevision(String)
    /// Several commits have a name that starts with these digits.
    case ambiguousName(String)
    /// The commit has no directory at this path.
    case directoryNotFound(String)
    /// The repository does not contain this object, for example because it is a partial clone.
    case missingObject(ObjectID)
    /// A file of the repository is damaged.
    case damaged(String)
    /// A file of the repository cannot be read, for example because `git gc` just replaced it or the app may not.
    case unreadable(String)
    /// Something is larger than the caller allows.
    case tooLarge(String)

    public var description: String {
        switch self {
        case .notARepository: "there is no readable Git repository here"
        case .unsupported(let feature): "the repository uses \(feature), which is not supported"
        case .unknownRevision(let name): "there is no branch, tag or commit named \(name.debugDescription)"
        case .ambiguousName(let name): "several commits have a name that starts with \(name)"
        case .directoryNotFound(let path): "the commit has no directory \(path.debugDescription)"
        case .missingObject(let id): "the object \(id) is not in the repository"
        case .damaged(let what): "\(what) is damaged"
        case .unreadable(let what): "\(what) cannot be read"
        case .tooLarge(let what): "\(what) is too large"
        }
    }
}
