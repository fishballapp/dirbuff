import CoreServices
import DirBuffCore
import Foundation
import os

/// An FSEvents stream on one folder: tells when something in it changed. A change while DirBuff
/// wasn't running is told as soon as the stream starts, if the stream resumes from the event ID
/// it was left at (`resuming`).
final class FolderChangeStream: @unchecked Sendable {
  /// Where a stream can pick up again: the newest event it need not tell, on the volume whose
  /// journal gave the ID. Another volume UUID means the journal was reset, so the ID means nothing.
  struct Place: Codable, Equatable, Sendable {
    var eventID: UInt64
    var volumeUUID: String
  }

  /// What a batch of events tells the driver.
  enum Event: Sendable, Equatable {
    /// Something inside changed; the newest event ID of the batch.
    case changed(UInt64)
    /// The watched folder itself was moved, renamed or deleted.
    case rootChanged
    /// A volume was mounted or unmounted under the folder.
    case topologyChanged
  }

  /// Hears each batch, and holds the paths whose changes it doesn't tell.
  private final class Handler: @unchecked Sendable {
    private struct ExcludedPrefix: Sendable {
      let exact: String
      let prefix: String

      init?(_ path: String) {
        let trimmed = BackupDefaults.trimmedPath(path)
        guard !trimmed.isEmpty else { return nil }
        exact = trimmed
        prefix = trimmed == "/" ? "/" : trimmed + "/"
      }

      func matches(_ eventPath: String) -> Bool {
        eventPath == exact || eventPath.hasPrefix(prefix)
      }
    }

    let onEvent: @Sendable (Event) -> Void
    private let excludedPrefixes: OSAllocatedUnfairLock<[ExcludedPrefix]>

    init(excludedPaths: [String], onEvent: @escaping @Sendable (Event) -> Void) {
      self.onEvent = onEvent
      self.excludedPrefixes = OSAllocatedUnfairLock(
        initialState: excludedPaths.compactMap(ExcludedPrefix.init))
    }

    func updateExcludedPaths(_ paths: [String]) {
      let prefixes = paths.compactMap(ExcludedPrefix.init)
      excludedPrefixes.withLock { $0 = prefixes }
    }

    func handle(
      count: Int, paths: UnsafePointer<UnsafePointer<CChar>>,
      flags: UnsafePointer<FSEventStreamEventFlags>, ids: UnsafePointer<FSEventStreamEventId>
    ) {
      let excludedPrefixes = excludedPrefixes.withLock { $0 }
      var isRootChanged = false
      var isTopologyChanged = false
      var newestChange: UInt64?
      for index in 0..<count {
        let eventFlags = flags[index]
        // The end of a replay marks no change.
        if eventFlags & Self.historyDone != 0 { continue }
        // Told whatever their path and ID: macOS gives a root change the event ID 0.
        if eventFlags & Self.rootChanged != 0 {
          isRootChanged = true
          continue
        }
        if eventFlags & Self.mountOrUnmount != 0 {
          isTopologyChanged = true
          continue
        }
        let eventPath = String(cString: paths[index])
        if excludedPrefixes.contains(where: { $0.matches(eventPath) }) {
          continue
        }
        newestChange = max(newestChange ?? ids[index], ids[index])
      }
      if isRootChanged { onEvent(.rootChanged) }
      if isTopologyChanged { onEvent(.topologyChanged) }
      if let newestChange { onEvent(.changed(newestChange)) }
    }

    private static let historyDone = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)
    private static let rootChanged = FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)
    private static let mountOrUnmount = FSEventStreamEventFlags(
      kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
  }

  private let handler: Handler
  private var stream: FSEventStreamRef?
  private let queue = DispatchQueue(label: "app.fishball.dirbuff.folder-changes", qos: .utility)

  /// Nil if macOS won't watch the path. `resuming` replays what changed since that event; nil
  /// watches from now on. A change at or inside one of `excludedPaths` (canonical paths) isn't
  /// told.
  init?(
    path: String, resuming eventID: UInt64? = nil, excludedPaths: [String] = [],
    onEvent: @escaping @Sendable (Event) -> Void
  ) {
    handler = Handler(excludedPaths: excludedPaths, onEvent: onEvent)
    var context = FSEventStreamContext(
      version: 0, info: Unmanaged.passUnretained(handler).toOpaque(), retain: nil, release: nil,
      copyDescription: nil)
    let callback: FSEventStreamCallback = { _, info, count, eventPaths, flags, ids in
      guard let info, count > 0 else { return }
      let handler = Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue()
      // Without `kFSEventStreamCreateFlagUseCFTypes`, the paths are a C array of C strings.
      handler.handle(
        count: count,
        paths: UnsafePointer(eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)),
        flags: flags, ids: ids)
    }
    guard
      let stream = FSEventStreamCreate(
        nil, callback, &context, [path] as CFArray,
        eventID ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 2.0,
        FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot))
    else { return nil }
    self.stream = stream
    FSEventStreamSetDispatchQueue(stream, queue)
    guard FSEventStreamStart(stream) else {
      stop()
      return nil
    }
  }

  /// Changes which paths' changes aren't told, from the next batch on, without restarting the
  /// stream: a restart could miss what changed in between.
  func updateExcludedPaths(_ paths: [String]) {
    handler.updateExcludedPaths(paths)
  }

  func stop() {
    guard let stream else { return }
    FSEventStreamStop(stream)
    FSEventStreamInvalidate(stream)
    // Drain any callback already running on `queue` before releasing the stream and `handler`.
    queue.sync {}
    FSEventStreamRelease(stream)
    self.stream = nil
  }

  deinit { stop() }

  /// The newest event ID on this Mac: a backup that starts now has seen every change up to it.
  static func currentEventID() -> UInt64 {
    FSEventsGetCurrentEventId()
  }

  /// The journal the folder's volume keeps its events in.
  static func volumeUUID(ofPath path: String) -> String? {
    var info = stat()
    guard stat(path, &info) == 0, let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else {
      return nil
    }
    return CFUUIDCreateString(nil, uuid) as String
  }
}
