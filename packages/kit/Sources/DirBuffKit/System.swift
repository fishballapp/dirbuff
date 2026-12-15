import DirBuffCore
import Foundation

/// Facts about the Mac a run depends on.
public enum System {
  public struct Capacity: Sendable, Equatable {
    public var available: Int64
    public var total: Int64

    public init(available: Int64, total: Int64) {
      self.available = available
      self.total = total
    }
  }

  enum Failure: Error {
    case unknownCapacity(URL)
    case unknownBootTime(errno: Int32)
  }

  /// `volumeAvailableCapacityForImportantUsageKey` would read 0 on exFAT and FAT32, so the
  /// Automatic rule would clear every Temporary folder on a USB stick.
  public static func capacity(of url: URL) throws -> Capacity {
    let values = try url.resourceValues(forKeys: [
      .volumeAvailableCapacityKey, .volumeTotalCapacityKey,
    ])
    guard let available = values.volumeAvailableCapacity, let total = values.volumeTotalCapacity
    else {
      throw Failure.unknownCapacity(url)
    }
    return Capacity(available: Int64(available), total: Int64(total))
  }

  static func bootTime() throws -> Date {
    var mib = [CTL_KERN, KERN_BOOTTIME]
    var boot = timeval()
    var size = MemoryLayout<timeval>.size
    guard sysctl(&mib, u_int(mib.count), &boot, &size, nil, 0) == 0 else {
      throw Failure.unknownBootTime(errno: errno)
    }
    return Date(timeIntervalSince1970: TimeInterval(boot.tv_sec) + TimeInterval(boot.tv_usec) / 1e6)
  }

  public static func protectedFolderPaths(
    home: URL = FileManager.default.homeDirectoryForCurrentUser,
    volumes: [URL] = FileManager.default.mountedVolumeURLs(
      includingResourceValuesForKeys: nil, options: []) ?? []
  ) -> [String] {
    Array(
      Set(protectedRoots(home: home, volumes: volumes).map { $0.resolvingSymlinksInPath().path })
    )
    .sorted()
  }

  /// The folders at the top of each volume: hidden items, files and packages left out. A volume
  /// that can't be listed (unplugged as it's read) has none.
  public static func topFolderPaths(of volumes: [URL]) -> [String] {
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey]
    return volumes.flatMap { volume in
      let items =
        (try? FileManager.default.contentsOfDirectory(
          at: volume, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
      return items.filter { item in
        let values = try? item.resourceValues(forKeys: keys)
        return values?.isDirectory == true && values?.isPackage != true
      }
    }
    .map { $0.resolvingSymlinksInPath().path }
    .sorted()
  }

  public static func isProtected(
    _ folder: URL,
    home: URL = FileManager.default.homeDirectoryForCurrentUser,
    volumes: [URL] = FileManager.default.mountedVolumeURLs(
      includingResourceValuesForKeys: nil, options: []) ?? []
  ) -> Bool {
    let resolved = folder.resolvingSymlinksInPath().path
    return protectedFolderPaths(home: home, volumes: volumes).contains(resolved)
  }
}
