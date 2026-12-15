import Darwin
import DirBuffCore

/// What a backup of one folder leaves out, as patterns for restic's exclude file (with
/// `--exclude-caches`, which leaves out `CACHEDIR.TAG` folders itself).
///
/// restic can't see an extended attribute or a file that's only in iCloud, so a walk of the folder
/// finds those first: what Time Machine is told to skip, and what reading would download. The walk
/// doesn't go into what's left out anyway.
struct Exclusions: Equatable {
  var patterns: [String]
  /// What the walk found to leave out besides the patterns', each as an absolute path.
  var found: Found

  /// What a walk of a folder leaves out that no rule names by its path: what the What's Left Out
  /// page lists. `.DS_Store` and macOS's drive folders are left out by rule alone, never listed.
  struct Found: Equatable {
    /// Only in iCloud: reading one would download it.
    var onlyInICloud: [String] = []
    /// Carrying Time Machine's attribute.
    var timeMachine: [String] = []
    /// Folders holding a `CACHEDIR.TAG`.
    var caches: [String] = []
    /// Folders named in `BackupDefaults.buildFolderNames`.
    var buildFolders: [String] = []
    /// Subdirectories the walk could not open (permissions, TCC), so previews never mistake an
    /// unreadable subtree for an empty one.
    var unreadableDirectories: [String] = []
  }

  /// `folder`, `home` and `own` (DirBuff's own folders, left out wherever they are) are canonical
  /// paths, as restic sees them. A cancelled scan stops at the next folder it would list.
  static func scan(
    _ folder: String, leftOut: [LeaveOut], home: String, own: [String],
    isCancelled: () -> Bool = { false }
  ) -> Exclusions {
    let names = Set(
      BackupDefaults.leftOutNames + BackupDefaults.volumeMetadataNames
        + leftOut.compactMap { item in if case .name(let name) = item { name } else { nil } })
    let paths = Set(excludedPaths(folder: folder, leftOut: leftOut, home: home, own: own))
    let found = walk(folder, skippingNames: names, skippingPaths: paths, isCancelled: isCancelled)
    let byName = uniqueUTF8(names.sorted().flatMap { Self.namePatterns($0, below: folder) })
    let byPath =
      paths.union(found.timeMachine).union(found.onlyInICloud)
      .filter { !hasLineBreak($0) }
      .sorted()
      .map(escaped)
    return Exclusions(patterns: byName + byPath, found: found)
  }

  /// The folders and files inside `folder` left out by their path: Home's defaults, DirBuff's own
  /// folders and what the user left out by path. A watcher ignores changes under them, so these are
  /// the same paths the scan leaves out.
  static func excludedPaths(folder: String, leftOut: [LeaveOut], home: String, own: [String])
    -> [String]
  {
    BackupDefaults.homeExclusions(inside: folder, home: home).map(\.path)
      + own.filter { BackupDefaults.isPath($0, inside: folder) }
      + leftOut.compactMap { item in
        if case .path(let path) = item {
          BackupDefaults.joining(folder, relativePath: path)
        } else {
          nil
        }
      }
  }

  /// Patterns for every file or folder of `name` below `folder`, emitting both composed (NFC) and
  /// decomposed (NFD) UTF-8 forms when they differ so byte-comparing restic matches macOS filenames
  /// regardless of how they were written. Drops anything containing a line break, which restic's
  /// line-split `--exclude-file` cannot represent safely.
  static func namePatterns(_ name: String, below folder: String) -> [String] {
    guard !hasLineBreak(folder), !hasLineBreak(name) else { return [] }
    let variants = uniqueUTF8([
      name,
      name.precomposedStringWithCanonicalMapping,
      name.decomposedStringWithCanonicalMapping,
    ])
    return variants.map { namePattern($0, below: folder) }
  }

  /// Deduplicates strings by exact UTF-8 bytes so NFC and NFD spellings stay separate (Swift's
  /// `Set<String>` collapses canonically equivalent strings).
  private static func uniqueUTF8(_ strings: [String]) -> [String] {
    var seen = Set<[UInt8]>()
    return strings.filter { seen.insert(Array($0.utf8)).inserted }
  }

  /// A name as a pattern for every file or folder of that name below `folder`, at any depth.
  /// Anchored there, it never matches `folder` itself or a folder above it (a backup of
  /// `…/target` leaving out `target` would otherwise leave out everything), and never begins
  /// with `!` (restic's negation) or `#`.
  static func namePattern(_ name: String, below folder: String) -> String {
    let root = BackupDefaults.trimmedPath(folder)
    let prefix = root == "/" ? "" : escaped(root)
    return "\(prefix)/**/\(escaped(name))"
  }

  /// A name or an absolute path as a pattern that matches only itself: restic reads `*`, `?`, `[`
  /// and `\` as a glob, `$` as a variable, a line starting with `#` as a comment and one starting
  /// with `!` as a negation. Operates on Unicode scalars so a combining mark can never swallow a
  /// metacharacter.
  static func escaped(_ text: String) -> String {
    var escaped = ""
    escaped.reserveCapacity(text.utf8.count)
    for scalar in text.unicodeScalars {
      switch scalar {
      case "*", "?", "[", "]", "\\":
        escaped.append("\\")
        escaped.unicodeScalars.append(scalar)
      case "$":
        escaped.append("$$")
      default:
        escaped.unicodeScalars.append(scalar)
      }
    }
    if escaped.unicodeScalars.first == "#" || escaped.unicodeScalars.first == "!" {
      return "\\" + escaped
    }
    return escaped
  }

  private static func hasLineBreak(_ text: String) -> Bool {
    text.unicodeScalars.contains { $0 == "\n" || $0 == "\r" }
  }

  /// Visits every entry under `folder` (a link is listed, never followed, as restic does) except
  /// inside what is left out, found, or a `CACHEDIR.TAG` folder. What is left out by name or by
  /// path, file or folder, is passed over before anything else is asked of it, so it lands in no
  /// category: only a build folder left out by its name alone is counted, as one. Once
  /// `isCancelled`, it lists no more folders and returns what it found so far.
  static func walk(
    _ folder: String, skippingNames names: Set<String>, skippingPaths paths: Set<String>,
    isCancelled: () -> Bool = { false }
  ) -> Found {
    let buildFolderNames = Set(BackupDefaults.buildFolderNames)
    // Only an entry of these folders can be one left out by path, so no other entry's path is
    // built just to look it up.
    let pathParents = Set(paths.map(parent))
    var found = Found()
    var pending = [folder]
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: listingSize, alignment: 8)
    defer { buffer.deallocate() }
    while let directory = pending.popLast() {
      guard !isCancelled() else { break }
      let mayHoldPaths = pathParents.contains(BackupDefaults.trimmedPath(directory))
      guard let listed = listEntries(in: directory, buffer: buffer) else {
        found.unreadableDirectories.append(directory)
        continue
      }
      for entry in listed {
        let path = { BackupDefaults.joining(directory, relativePath: entry.name) }
        let isLeftOutByPath = mayHoldPaths && paths.contains(path())
        if isLeftOutByPath || names.contains(entry.name) {
          if entry.isFolder, !isLeftOutByPath, buildFolderNames.contains(entry.name) {
            found.buildFolders.append(path())
          }
          continue
        }
        if entry.isFolder, isCache(path()) {
          found.caches.append(path())
          continue
        }
        if entry.isCloudOnly {
          found.onlyInICloud.append(path())
        } else if entry.mayHaveExtendedAttributes && hasTimeMachineExclusion(path()) {
          found.timeMachine.append(path())
        } else if entry.isFolder {
          pending.append(path())
        }
      }
    }
    return found
  }

  /// The folder `path` is in: "/" for one at the top of the disk.
  private static func parent(_ path: String) -> String {
    let trimmed = BackupDefaults.trimmedPath(path)
    guard let slash = trimmed.lastIndex(of: "/") else { return "" }
    return slash == trimmed.startIndex ? "/" : String(trimmed[..<slash])
  }

  /// Whether `path` itself (a link is not followed) carries Time Machine's attribute.
  ///
  /// It lists the names instead of asking for one: on APFS that is several times cheaper for an
  /// entry that lacks the attribute, which most do, and the length alone rules out an entry
  /// whose attributes are too short to include it.
  static func hasTimeMachineExclusion(_ path: String) -> Bool {
    let attribute = BackupDefaults.timeMachineExclusionAttribute
    let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
    guard size > attribute.utf8.count else { return false }
    var names = [CChar](repeating: 0, count: size)
    let length = listxattr(path, &names, size, XATTR_NOFOLLOW)
    guard length > 0 else { return false }
    return String(decoding: names.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
      .split(separator: "\0").contains(Substring(attribute))
  }

  /// What a folder's listing says about one entry: all the walk needs to know without a call of
  /// its own for each.
  struct Entry: Equatable {
    var name: String
    var isFolder: Bool
    /// The BSD flags (`st_flags`).
    var flags: UInt32
    /// `nil` when the volume doesn't report them.
    var extendedFlags: UInt32? = nil

    /// Only in iCloud: reading it would download it.
    var isCloudOnly: Bool { flags & UInt32(SF_DATALESS) != 0 }

    /// Whether to ask for the entry's attributes: not when the volume says it has none.
    var mayHaveExtendedAttributes: Bool { (extendedFlags ?? 0) & UInt32(EF_NO_XATTRS) == 0 }
  }

  static let listingSize = 128 * 1024

  /// The entries of `directory`: name, type, flags and extended flags together, one call for each
  /// `listingSize` of them. What can't be read is left out, as `fts` does.
  static func entries(in directory: String, buffer: UnsafeMutableRawPointer) -> [Entry] {
    listEntries(in: directory, buffer: buffer) ?? []
  }

  /// Like `entries(in:buffer:)`, returning nil when `directory` itself cannot be opened.
  private static func listEntries(in directory: String, buffer: UnsafeMutableRawPointer)
    -> [Entry]?
  {
    let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.commonattr =
      ATTR_CMN_RETURNED_ATTRS | attrgroup_t(ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS)
    request.forkattr = attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)
    var entries: [Entry] = []
    while true {
      let count = getattrlistbulk(
        descriptor, &request, buffer, listingSize, UInt64(FSOPT_ATTR_CMN_EXTENDED))
      guard count > 0 else { return entries }
      var record = UnsafeRawPointer(buffer)
      for _ in 0..<count {
        if let entry = entry(at: record, in: directory) { entries.append(entry) }
        record += Int(record.loadUnaligned(as: UInt32.self))
      }
    }
  }

  /// One record of a listing: its length, the attributes it carries, then each of them in the
  /// order of the request. A volume that leaves out the type or the flags gets a `lstat` instead.
  static func entry(at record: UnsafeRawPointer, in directory: String) -> Entry? {
    var field = record + MemoryLayout<UInt32>.size
    let returned = field.loadUnaligned(as: attribute_set_t.self)
    field += MemoryLayout<attribute_set_t>.size
    let nameReferenceStart = field
    func next<Value>(_ attribute: Int32, of group: attrgroup_t) -> Value? {
      guard group & attrgroup_t(attribute) != 0 else { return nil }
      defer { field += MemoryLayout<Value>.size }
      return field.loadUnaligned(as: Value.self)
    }
    guard let nameReference: attrreference_t = next(ATTR_CMN_NAME, of: returned.commonattr)
    else { return nil }
    let name = String(
      cString: (nameReferenceStart + Int(nameReference.attr_dataoffset))
        .assumingMemoryBound(to: CChar.self))
    let type: fsobj_type_t? = next(ATTR_CMN_OBJTYPE, of: returned.commonattr)
    let flags: UInt32? = next(ATTR_CMN_FLAGS, of: returned.commonattr)
    let extendedFlags: UInt32? = next(ATTR_CMNEXT_EXT_FLAGS, of: returned.forkattr)
    if let type, let flags {
      return Entry(
        name: name, isFolder: type == UInt32(VDIR.rawValue), flags: flags,
        extendedFlags: extendedFlags)
    }
    var status = stat()
    guard lstat("\(directory)/\(name)", &status) == 0 else { return nil }
    return Entry(
      name: name, isFolder: status.st_mode & S_IFMT == S_IFDIR, flags: status.st_flags,
      extendedFlags: extendedFlags)
  }

  /// Whether the folder holds a `CACHEDIR.TAG` that begins with the signature. A tag that's only in
  /// iCloud isn't read, which would download it.
  static func isCache(_ folder: UnsafePointer<CChar>) -> Bool {
    let tag = String(cString: folder) + "/" + BackupDefaults.cacheDirectoryTag
    var status = stat()
    guard lstat(tag, &status) == 0, status.st_flags & UInt32(SF_DATALESS) == 0 else {
      return false
    }
    let descriptor = open(tag, O_RDONLY)
    guard descriptor >= 0 else { return false }
    defer { close(descriptor) }
    let signature = Array(BackupDefaults.cacheDirectorySignature.utf8)
    var start = [UInt8](repeating: 0, count: signature.count)
    return read(descriptor, &start, start.count) == start.count && start == signature
  }
}
