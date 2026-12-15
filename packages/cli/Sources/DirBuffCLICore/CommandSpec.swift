import DirBuffCore
import Foundation

/// How a CLI parameter value is parsed and validated from flags or `--input-file`.
public enum ParamKind: String, Codable, Sendable, Equatable {
  case string
  case int
  case double
  case bool
  case stringArray
  case intArray
}

/// How a path parameter is normalized lexically on the CLI side before crossing IPC.
public enum PathNormalization: String, Codable, Sendable, Equatable {
  /// Not a path, or relative to a snapshot / stored leave-out value (sent verbatim).
  case none
  /// Always a local filesystem path: expand `~` and relative paths against the CLI's cwd.
  case localPath
  /// Folder identifier: numeric folder ID stays verbatim, otherwise expand lexically as a path.
  case folderReference
  /// Expands lexically when starting with `/`, `~`, or `~/`; otherwise stays verbatim (so
  /// folder-relative paths and dotfolders like `.lume` stay relative to the Backup folder).
  case optionalLocalOrRelativePath
}

/// Positional argument specification.
public struct ArgumentSpec: Codable, Sendable, Equatable {
  public var name: String
  public var paramKey: String
  public var kind: ParamKind
  public var isRequired: Bool
  public var pathNormalization: PathNormalization
  public var allowedValues: [String]?
  public var description: String

  public init(
    name: String,
    paramKey: String? = nil,
    kind: ParamKind = .string,
    isRequired: Bool = true,
    pathNormalization: PathNormalization = .none,
    allowedValues: [String]? = nil,
    description: String
  ) {
    self.name = name
    self.paramKey = paramKey ?? name
    self.kind = kind
    self.isRequired = isRequired
    self.pathNormalization = pathNormalization
    self.allowedValues = allowedValues
    self.description = description
  }
}

/// Named flag/option specification.
public struct OptionSpec: Codable, Sendable, Equatable {
  public var flag: String
  public var paramKey: String
  public var kind: ParamKind
  public var isRequired: Bool
  public var pathNormalization: PathNormalization
  public var allowedValues: [String]?
  public var description: String

  public init(
    flag: String,
    paramKey: String? = nil,
    kind: ParamKind = .string,
    isRequired: Bool = false,
    pathNormalization: PathNormalization = .none,
    allowedValues: [String]? = nil,
    description: String
  ) {
    self.flag = flag
    self.paramKey = paramKey ?? Self.camelCase(flag)
    self.kind = kind
    self.isRequired = isRequired
    self.pathNormalization = pathNormalization
    self.allowedValues = allowedValues
    self.description = description
  }

  public static func camelCase(_ kebab: String) -> String {
    let parts = kebab.split(separator: "-")
    guard let first = parts.first else { return kebab }
    return String(first)
      + parts.dropFirst().map { part in
        part.prefix(1).uppercased() + part.dropFirst()
      }.joined()
  }
}

/// Which secret inputs a command accepts (strictly via stdin or file, never argv or `--input-file`).
public enum SecretRequirement: String, Codable, Sendable, Equatable {
  case none
  case optionalPassword
  case requiredPassword
  case requiredLicenceKey
}

/// Whether a command runs locally without `DirBuff.app`, through the access gate, or over IPC.
public enum CommandExecutionMode: String, Codable, Sendable, Equatable {
  /// Runs completely offline inside the `dirbuff` executable.
  case offline
  /// Sent over IPC and permitted even when "Allow command-line access" is off.
  case accessGate
  /// Sent over IPC; requires "Allow command-line access" enabled in Settings.
  case appIPC
}

/// Declarative specification of one CLI command. This single source of truth drives argument
/// parsing, strict unknown-key validation, `--help`, and `dirbuff schema`.
public struct CommandSpec: Codable, Sendable, Equatable {
  public var path: [String]
  public var summary: String
  public var mode: CommandExecutionMode
  public var arguments: [ArgumentSpec]
  public var options: [OptionSpec]
  public var secret: SecretRequirement
  public var supportsConfirm: Bool
  public var isJobCapable: Bool
  public var returnsJobImmediately: Bool
  public var examples: [[String]]

  public var id: String { path.joined(separator: " ") }

  public init(
    _ path: [String],
    summary: String,
    mode: CommandExecutionMode = .appIPC,
    arguments: [ArgumentSpec] = [],
    options: [OptionSpec] = [],
    secret: SecretRequirement = .none,
    supportsConfirm: Bool = false,
    isJobCapable: Bool = false,
    returnsJobImmediately: Bool = false,
    examples: [[String]] = []
  ) {
    self.path = path
    self.summary = summary
    self.mode = mode
    self.arguments = arguments
    self.options = options
    self.secret = secret
    self.supportsConfirm = supportsConfirm
    self.isJobCapable = isJobCapable
    self.returnsJobImmediately = returnsJobImmediately
    self.examples = examples
  }

  /// Every parameter key accepted in `params` (from flags or `--input-file`).
  public var allowedParamKeys: Set<String> {
    Set(arguments.map(\.paramKey) + options.map(\.paramKey))
  }
}

/// Single authoritative catalog of every command supported by `dirbuff`.
public enum CommandRegistry {
  public static let temporaryRules = ["age", "size", "automatic", "empty-on-restart"]
  public static let temporaryDisposals = ["bin", "delete"]
  public static let backupHistories = ["forever", "one-year", "thirty-days"]
  public static let setupPanes = [
    "finder-extensions", "login-items", "notifications", "files-and-folders",
    "checkout", "portal", "google-storage",
  ]
  public static let appSurfaces = [
    "main", "settings", "welcome", "key-entry", "folder", "files", "backup",
    "left-out", "unread", "history", "run", "reveal-folder", "restore-from-drive",
  ]

  public static let commands: [CommandSpec] = [
    // MARK: Offline & discovery
    CommandSpec(
      ["schema"],
      summary:
        "Output the machine-readable JSON schema manifest of CLI commands, flags and exit codes.",
      mode: .offline,
      arguments: [
        ArgumentSpec(
          name: "command", paramKey: "command", kind: .stringArray, isRequired: false,
          description: "Optional command path prefix to filter (e.g. 'backup left-out').")
      ],
      examples: [["dirbuff", "schema"], ["dirbuff", "schema", "backup", "on"]]
    ),
    CommandSpec(
      ["guide"],
      summary: "Output a concise agent setup playbook and the resolved path to this CLI binary.",
      mode: .offline,
      examples: [["dirbuff", "guide"]]
    ),
    CommandSpec(
      ["cli", "status"],
      summary:
        "Report the bundled CLI path, enclosing DirBuff.app bundle, protocol version and PATH symlink status.",
      mode: .offline,
      options: [
        OptionSpec(
          flag: "dir", kind: .string, pathNormalization: .localPath,
          description: "Directory to inspect for the 'dirbuff' symlink (default: ~/.local/bin).")
      ],
      examples: [["dirbuff", "cli", "status"]]
    ),
    CommandSpec(
      ["cli", "install"],
      summary:
        "Install an idempotent symlink to the bundled dirbuff CLI (default: ~/.local/bin/dirbuff).",
      mode: .offline,
      options: [
        OptionSpec(
          flag: "dir", kind: .string, pathNormalization: .localPath,
          description:
            "Target bin directory (default: ~/.local/bin). Refuses to overwrite unrelated files.")
      ],
      examples: [
        ["dirbuff", "cli", "install"], ["dirbuff", "cli", "install", "--dir", "/usr/local/bin"],
      ]
    ),
    CommandSpec(
      ["cli", "uninstall"],
      summary: "Remove a DirBuff CLI symlink if it points to a DirBuff binary.",
      mode: .offline,
      options: [
        OptionSpec(
          flag: "dir", kind: .string, pathNormalization: .localPath,
          description: "Target bin directory (default: ~/.local/bin).")
      ],
      examples: [["dirbuff", "cli", "uninstall"]]
    ),
    CommandSpec(
      ["app", "start"],
      summary:
        "Explicitly start DirBuff.app in the background (idempotent; resumes hourly clean-ups and due backups).",
      mode: .offline,
      options: [
        OptionSpec(
          flag: "wait", paramKey: "waitSeconds", kind: .double,
          description: "Seconds to wait for the CLI socket to become ready (default: 10).")
      ],
      examples: [["dirbuff", "app", "start"]]
    ),

    // MARK: Access gate
    CommandSpec(
      ["access", "request"],
      summary:
        "Open DirBuff Settings so the user can turn on 'Allow command-line access'. Allowed while CLI access is off.",
      mode: .accessGate,
      examples: [["dirbuff", "access", "request"]]
    ),

    // MARK: Overview, setup, settings, updates & app UI handoffs
    CommandSpec(
      ["status"],
      summary:
        "Return a cheap, single-call overview of app, licence, setup, Google account, live jobs and folders.",
      examples: [["dirbuff", "status"]]
    ),
    CommandSpec(
      ["setup", "status"],
      summary:
        "Return the Welcome setup checklist: Finder extension, login item, notifications, usual folders and protected roots.",
      examples: [["dirbuff", "setup", "status"]]
    ),
    CommandSpec(
      ["setup", "request-notifications"],
      summary:
        "Trigger macOS's first-time notification permission request (returns status or advises 'setup open notifications' if denied).",
      examples: [["dirbuff", "setup", "request-notifications"]]
    ),
    CommandSpec(
      ["setup", "open"],
      summary: "Open a macOS System Settings pane or DirBuff web link that requires human action.",
      arguments: [
        ArgumentSpec(
          name: "pane", allowedValues: setupPanes,
          description:
            "Target pane or URL: finder-extensions, login-items, notifications, files-and-folders, checkout, portal, google-storage."
        )
      ],
      examples: [["dirbuff", "setup", "open", "finder-extensions"]]
    ),
    CommandSpec(
      ["settings", "get"],
      summary: "Read all DirBuff app settings, version info and Sparkle update capability.",
      examples: [["dirbuff", "settings", "get"]]
    ),
    CommandSpec(
      ["settings", "set"],
      summary: "Update one or more DirBuff app settings.",
      options: [
        OptionSpec(
          flag: "open-at-login", kind: .bool,
          description: "Start DirBuff at macOS login."),
        OptionSpec(
          flag: "show-in-menu-bar", kind: .bool,
          description: "Show DirBuff's menu-bar icon."),
        OptionSpec(
          flag: "get-dev-builds", kind: .bool,
          description:
            "Opt in to signed dev builds on the Sparkle dev channel (triggers a background check when turned on)."
        ),
      ],
      examples: [["dirbuff", "settings", "set", "--open-at-login", "true"]]
    ),
    CommandSpec(
      ["updates", "check"],
      summary:
        "Start a Sparkle update check (interactive UI by default, or silent background check with --background).",
      options: [
        OptionSpec(
          flag: "background", kind: .bool,
          description:
            "Run Sparkle's silent background check instead of opening the interactive updater window."
        )
      ],
      examples: [
        ["dirbuff", "updates", "check"], ["dirbuff", "updates", "check", "--background"],
      ]
    ),
    CommandSpec(
      ["app", "open"],
      summary: "Open a specific DirBuff window/page or reveal a folder in Finder.",
      arguments: [
        ArgumentSpec(
          name: "surface", allowedValues: appSurfaces,
          description:
            "Target surface: main, settings, welcome, key-entry, folder, files, backup, left-out, unread, history, run, reveal-folder, restore-from-drive."
        )
      ],
      options: [
        OptionSpec(
          flag: "folder", kind: .string, pathNormalization: .folderReference,
          description:
            "Folder ID or path (required for folder, files, backup, left-out, unread, reveal-folder; optional for history)."
        ),
        OptionSpec(
          flag: "run", paramKey: "runId", kind: .int,
          description: "History run ID (required for 'run')."),
      ],
      examples: [
        ["dirbuff", "app", "open", "settings"],
        ["dirbuff", "app", "open", "folder", "--folder", "~/Downloads"],
      ]
    ),
    CommandSpec(
      ["app", "quit"],
      summary: "Quit DirBuff.app (stops scheduled clean-ups and backups until reopened).",
      supportsConfirm: true,
      examples: [["dirbuff", "app", "quit"]]
    ),

    // MARK: Jobs
    CommandSpec(
      ["job", "list"],
      summary: "List active and recent completed CLI jobs in this app session.",
      examples: [["dirbuff", "job", "list"]]
    ),
    CommandSpec(
      ["job", "get"],
      summary: "Get the current state, progress, result or error of a CLI job.",
      arguments: [ArgumentSpec(name: "job-id", paramKey: "jobId", description: "Job ID.")],
      examples: [["dirbuff", "job", "get", "job-id"]]
    ),
    CommandSpec(
      ["job", "wait"],
      summary:
        "Wait up to --timeout seconds for a CLI job to finish; returns current state if still running without cancelling.",
      arguments: [ArgumentSpec(name: "job-id", paramKey: "jobId", description: "Job ID.")],
      options: [
        OptionSpec(
          flag: "timeout", paramKey: "timeoutSeconds", kind: .double,
          description: "Seconds to wait before returning the current running state (default: 30).")
      ],
      examples: [["dirbuff", "job", "wait", "job-id", "--timeout", "60"]]
    ),
    CommandSpec(
      ["job", "cancel"],
      summary:
        "Cancel a running or queued CLI job if still cancellable; returns 'cancelled' or 'too_late'.",
      arguments: [ArgumentSpec(name: "job-id", paramKey: "jobId", description: "Job ID.")],
      examples: [["dirbuff", "job", "cancel", "job-id"]]
    ),

    // MARK: Folders
    CommandSpec(
      ["folders", "list"],
      summary:
        "List every folder added to DirBuff with its location status, buffs, settings and fixes.",
      examples: [["dirbuff", "folders", "list"]]
    ),
    CommandSpec(
      ["folders", "get"],
      summary:
        "Inspect a single folder in DirBuff by numeric ID or path (works for missing or unplugged folders).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      examples: [["dirbuff", "folders", "get", "~/Downloads"]]
    ),
    CommandSpec(
      ["folders", "add"],
      summary: "Add an existing directory to DirBuff wearing no buffs yet (idempotent).",
      arguments: [
        ArgumentSpec(
          name: "path", pathNormalization: .localPath,
          description: "Path to an existing plain directory (not a file, package or Bin item).")
      ],
      examples: [["dirbuff", "folders", "add", "~/Downloads"]]
    ),
    CommandSpec(
      ["folders", "locate"],
      summary: "Relocate a missing DirBuff folder to a new directory path.",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Existing folder ID or stored path."),
        ArgumentSpec(
          name: "new-path", paramKey: "newPath", pathNormalization: .localPath,
          description: "New directory path on disk."),
      ],
      examples: [["dirbuff", "folders", "locate", "1", "~/NewDownloads"]]
    ),
    CommandSpec(
      ["folders", "remove"],
      summary:
        "Remove a folder from DirBuff (forgets its buffs and History; leaves files on disk untouched).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      supportsConfirm: true,
      examples: [["dirbuff", "folders", "remove", "~/Downloads"]]
    ),

    // MARK: Temporary buff
    CommandSpec(
      ["temporary", "on"],
      summary:
        "Enable Temporary on a folder (auto-adds folder and installs optional rule/settings atomically).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      options: [
        OptionSpec(
          flag: "rule", allowedValues: temporaryRules,
          description: "Clean-up rule: age, size, automatic, empty-on-restart (default: age)."),
        OptionSpec(
          flag: "max-age-days", kind: .int,
          description:
            "Age limit in days (\(TemporarySettings.ageDaysRange.lowerBound)...\(TemporarySettings.ageDaysRange.upperBound), default: \(TemporarySettings.defaultMaxAgeDays))."
        ),
        OptionSpec(
          flag: "size-limit-gb", kind: .int,
          description:
            "Size limit in decimal GB (\(TemporarySettings.sizeLimitGigabytesRange.lowerBound)...\(TemporarySettings.sizeLimitGigabytesRange.upperBound), default: 10)."
        ),
        OptionSpec(
          flag: "disposal", allowedValues: temporaryDisposals,
          description:
            "Where cleared items go: bin or delete (automatic always deletes permanently)."),
      ],
      supportsConfirm: true,
      examples: [
        ["dirbuff", "temporary", "on", "~/Downloads", "--rule", "age", "--max-age-days", "30"]
      ]
    ),
    CommandSpec(
      ["temporary", "set"],
      summary: "Change Temporary settings on a folder already wearing Temporary.",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      options: [
        OptionSpec(
          flag: "rule", allowedValues: temporaryRules,
          description: "Clean-up rule: age, size, automatic, empty-on-restart."),
        OptionSpec(
          flag: "max-age-days", kind: .int,
          description:
            "Age limit in days (\(TemporarySettings.ageDaysRange.lowerBound)...\(TemporarySettings.ageDaysRange.upperBound))."
        ),
        OptionSpec(
          flag: "size-limit-gb", kind: .int,
          description:
            "Size limit in decimal GB (\(TemporarySettings.sizeLimitGigabytesRange.lowerBound)...\(TemporarySettings.sizeLimitGigabytesRange.upperBound))."
        ),
        OptionSpec(
          flag: "disposal", allowedValues: temporaryDisposals,
          description: "Disposal: bin or delete."),
      ],
      supportsConfirm: true,
      examples: [
        ["dirbuff", "temporary", "set", "~/Downloads", "--max-age-days", "14"]
      ]
    ),
    CommandSpec(
      ["temporary", "off"],
      summary: "Take Temporary off a folder (forgets its Temporary settings).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      supportsConfirm: true,
      examples: [["dirbuff", "temporary", "off", "~/Downloads"]]
    ),
    CommandSpec(
      ["temporary", "preview"],
      summary:
        "Forecast what Temporary will clear next (works on any folder, with optional proposed rule overrides).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or any directory path.")
      ],
      options: [
        OptionSpec(
          flag: "rule", allowedValues: temporaryRules,
          description: "Proposed rule override for dry-run preview."),
        OptionSpec(
          flag: "max-age-days", kind: .int,
          description: "Proposed max-age-days override."),
        OptionSpec(
          flag: "size-limit-gb", kind: .int,
          description: "Proposed size-limit-gb override."),
        OptionSpec(
          flag: "disposal", allowedValues: temporaryDisposals,
          description: "Proposed disposal override."),
      ],
      examples: [
        ["dirbuff", "temporary", "preview", "~/Downloads", "--rule", "age", "--max-age-days", "30"]
      ]
    ),

    // MARK: Backup buff — configuration, triggers & exclusions
    CommandSpec(
      ["backup", "status"],
      summary:
        "Show Backup account/drive state, last check, active job, unread files and recent attempts.",
      arguments: [
        ArgumentSpec(
          name: "folder", isRequired: false, pathNormalization: .folderReference,
          description: "Optional folder ID or path to filter to one Backup folder.")
      ],
      options: [
        OptionSpec(
          flag: "attempts-limit", kind: .int,
          description: "Maximum recent backup attempts to return per folder (1-200, default 10).")
      ],
      examples: [
        ["dirbuff", "backup", "status"],
        ["dirbuff", "backup", "status", "~", "--attempts-limit", "50"],
      ]
    ),
    CommandSpec(
      ["backup", "on"],
      summary:
        "Enable Backup on a folder (atomically installs folder, history and initial leave-outs before watching/uploading).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      options: [
        OptionSpec(
          flag: "history", allowedValues: backupHistories,
          description: "Retention policy: forever (default), one-year, thirty-days."),
        OptionSpec(
          flag: "leave-out-path", kind: .stringArray,
          pathNormalization: .optionalLocalOrRelativePath,
          description: "Existing file or folder inside the target to exclude by path (repeatable)."),
        OptionSpec(
          flag: "leave-out-name", kind: .stringArray,
          description: "File or folder name to exclude anywhere inside the target (repeatable)."),
      ],
      supportsConfirm: true,
      examples: [
        [
          "dirbuff", "backup", "on", "~", "--leave-out-path", ".ollama", "--leave-out-name",
          "DerivedData",
        ]
      ]
    ),
    CommandSpec(
      ["backup", "set"],
      summary: "Change Backup history retention on a folder already wearing Backup.",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      options: [
        OptionSpec(
          flag: "history", isRequired: true, allowedValues: backupHistories,
          description: "Retention policy: forever, one-year, thirty-days.")
      ],
      supportsConfirm: true,
      examples: [["dirbuff", "backup", "set", "~", "--history", "one-year"]]
    ),
    CommandSpec(
      ["backup", "off"],
      summary:
        "Take Backup off a folder (optionally schedule deletion of its Google Drive snapshots at next daily upkeep).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      options: [
        OptionSpec(
          flag: "delete-backup", kind: .bool,
          description:
            "Also schedule deletion of this folder's snapshots from Google Drive at the next daily upkeep."
        )
      ],
      supportsConfirm: true,
      examples: [["dirbuff", "backup", "off", "~/Documents"]]
    ),
    CommandSpec(
      ["backup", "now"],
      summary:
        "Request an immediate backup of all Backup folders and return the exact scheduler disposition.",
      examples: [["dirbuff", "backup", "now"]]
    ),
    CommandSpec(
      ["backup", "check"],
      summary:
        "Run the Backup repository integrity check (lists Drive, restic check, reads 100 MB subset, verifies a sample file).",
      isJobCapable: true,
      examples: [["dirbuff", "backup", "check"]]
    ),
    CommandSpec(
      ["backup", "preview"],
      summary:
        "Dry-run Backup's exclusion walk on any folder (reports skipped categories, unreadable subtrees and defaults; does not measure upload size).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or any directory path.")
      ],
      options: [
        OptionSpec(
          flag: "leave-out-path", kind: .stringArray,
          pathNormalization: .optionalLocalOrRelativePath,
          description:
            "Additional existing path inside the folder to simulate excluding (repeatable)."),
        OptionSpec(
          flag: "leave-out-name", kind: .stringArray,
          description: "Additional name to simulate excluding (repeatable)."),
      ],
      isJobCapable: true,
      examples: [["dirbuff", "backup", "preview", "~", "--leave-out-path", ".ollama"]]
    ),
    CommandSpec(
      ["backup", "left-out", "list"],
      summary:
        "List user leave-outs, Home defaults, DirBuff folders, latest walk findings and rule-only exclusions for a Backup folder.",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      examples: [["dirbuff", "backup", "left-out", "list", "~"]]
    ),
    CommandSpec(
      ["backup", "left-out", "add"],
      summary:
        "Add one or more path or name exclusions to a Backup folder (cancels any active backup of it so excluded files stop uploading).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      options: [
        OptionSpec(
          flag: "path", paramKey: "paths", kind: .stringArray,
          pathNormalization: .optionalLocalOrRelativePath,
          description:
            "Existing file or folder inside the Backup folder (exact on-disk casing resolved; repeatable)."
        ),
        OptionSpec(
          flag: "name", paramKey: "names", kind: .stringArray,
          description:
            "Exact file or folder name to leave out anywhere inside the Backup folder (repeatable)."
        ),
      ],
      examples: [
        ["dirbuff", "backup", "left-out", "add", "~", "--path", ".lume", "--name", "DerivedData"]
      ]
    ),
    CommandSpec(
      ["backup", "left-out", "remove"],
      summary:
        "Bring back previously left-out paths or names (matches stored values even if deleted or unplugged; fails with not_found if absent).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      options: [
        OptionSpec(
          flag: "path", paramKey: "paths", kind: .stringArray,
          pathNormalization: .optionalLocalOrRelativePath,
          description:
            "Stored relative path or full path inside the Backup folder to bring back (repeatable)."
        ),
        OptionSpec(
          flag: "name", paramKey: "names", kind: .stringArray,
          description: "Stored name to bring back (repeatable)."),
      ],
      examples: [["dirbuff", "backup", "left-out", "remove", "~", "--path", ".lume"]]
    ),

    // MARK: Backup buff — browse & restore
    CommandSpec(
      ["backup", "snapshots"],
      summary: "List kept backup snapshots for a folder (newest first).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      secret: .optionalPassword,
      isJobCapable: true,
      examples: [["dirbuff", "backup", "snapshots", "~/Documents"]]
    ),
    CommandSpec(
      ["backup", "browse"],
      summary:
        "List one directory level of a folder's backup snapshot (binds 'latest' once and returns the resolved snapshotId).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      options: [
        OptionSpec(
          flag: "snapshot", kind: .string,
          description: "Snapshot ID or 'latest' (default: latest)."),
        OptionSpec(
          flag: "path", kind: .string,
          description: "Relative path inside the backed-up folder (default: root)."),
      ],
      secret: .optionalPassword,
      isJobCapable: true,
      examples: [["dirbuff", "backup", "browse", "~/Documents", "--snapshot", "latest"]]
    ),
    CommandSpec(
      ["backup", "file-history"],
      summary:
        "Show a file's recorded versions across kept backups (from the local database; works offline).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path."),
        ArgumentSpec(
          name: "relpath", paramKey: "path",
          description: "Relative path to the file inside the backed-up folder."),
      ],
      examples: [["dirbuff", "backup", "file-history", "~/Documents", "Taxes/2026.pdf"]]
    ),
    CommandSpec(
      ["backup", "restore-item"],
      summary:
        "Restore a backed-up file or subfolder back where it was (or beside an existing item, or into --into; never overwrites).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path."),
        ArgumentSpec(
          name: "relpath", paramKey: "path",
          description: "Non-empty relative path to the file or subfolder inside the backup."),
      ],
      options: [
        OptionSpec(
          flag: "snapshot", kind: .string,
          description: "Snapshot ID or 'latest' (default: latest)."),
        OptionSpec(
          flag: "into", kind: .string, pathNormalization: .localPath,
          description:
            "Optional destination directory (required when the backed-up folder is away/unplugged)."
        ),
      ],
      secret: .optionalPassword,
      isJobCapable: true,
      examples: [["dirbuff", "backup", "restore-item", "~/Documents", "Taxes/2026.pdf"]]
    ),
    CommandSpec(
      ["backup", "download-item"],
      summary:
        "Download a backed-up file or folder to an exact non-existing destination path (drag-out / copy parity).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path."),
        ArgumentSpec(
          name: "relpath", paramKey: "path",
          description:
            "Relative path inside the backup (or empty string via --input-file for the folder root)."
        ),
      ],
      options: [
        OptionSpec(
          flag: "to", kind: .string, isRequired: true, pathNormalization: .localPath,
          description: "Exact destination path (must not already exist)."),
        OptionSpec(
          flag: "snapshot", kind: .string,
          description: "Snapshot ID or 'latest' (default: latest)."),
      ],
      secret: .optionalPassword,
      isJobCapable: true,
      examples: [
        [
          "dirbuff", "backup", "download-item", "~/Documents", "Taxes/2026.pdf", "--to",
          "/tmp/2026.pdf",
        ]
      ]
    ),
    CommandSpec(
      ["backup", "restore-folder"],
      summary:
        "Restore a whole backed-up folder into a new dated folder beside it (or into --into).",
      arguments: [
        ArgumentSpec(
          name: "folder", pathNormalization: .folderReference,
          description: "Folder ID or path.")
      ],
      options: [
        OptionSpec(
          flag: "snapshot", kind: .string,
          description: "Snapshot ID or 'latest' (default: latest)."),
        OptionSpec(
          flag: "into", kind: .string, pathNormalization: .localPath,
          description: "Optional parent directory for the restored folder."),
      ],
      secret: .optionalPassword,
      isJobCapable: true,
      examples: [["dirbuff", "backup", "restore-folder", "~/Documents", "--into", "~/Desktop"]]
    ),

    // MARK: Backup buff — Restore from Google Drive & Keep Backing Up Here
    CommandSpec(
      ["backup", "drive", "macs"],
      summary: "List all Macs' backups stored in the signed-in Google Drive.",
      isJobCapable: true,
      examples: [["dirbuff", "backup", "drive", "macs"]]
    ),
    CommandSpec(
      ["backup", "drive", "folders"],
      summary:
        "List backed-up folders and snapshots inside a specific Mac's backup in Google Drive.",
      options: [
        OptionSpec(
          flag: "mac", paramKey: "macId", isRequired: true,
          description: "Mac repository ID from 'backup drive macs'.")
      ],
      secret: .optionalPassword,
      isJobCapable: true,
      examples: [["dirbuff", "backup", "drive", "folders", "--mac", "<mac-id>"]]
    ),
    CommandSpec(
      ["backup", "drive", "restore"],
      summary:
        "Restore a folder snapshot from any Mac's backup in Google Drive (returns jobId receipt usable by 'backup drive adopt').",
      options: [
        OptionSpec(
          flag: "mac", paramKey: "macId", isRequired: true,
          description: "Mac repository ID from 'backup drive macs'."),
        OptionSpec(
          flag: "series", isRequired: true,
          description: "Folder series ID from 'backup drive folders'."),
        OptionSpec(
          flag: "snapshot", kind: .string,
          description: "Snapshot ID or 'latest' (default: latest)."),
        OptionSpec(
          flag: "into", kind: .string, isRequired: true, pathNormalization: .localPath,
          description: "Existing writable destination directory."),
      ],
      secret: .optionalPassword,
      isJobCapable: true,
      examples: [
        [
          "dirbuff", "backup", "drive", "restore", "--mac", "<mac-id>", "--series", "<series>",
          "--into", "~/Restored",
        ]
      ]
    ),
    CommandSpec(
      ["backup", "drive", "adopt"],
      summary:
        "Keep Backing Up Here: adopt another Mac's repository using completed 'backup drive restore' job IDs as receipts.",
      options: [
        OptionSpec(
          flag: "restore", paramKey: "restoreJobIds", kind: .stringArray, isRequired: true,
          description:
            "Completed 'backup drive restore' job ID(s) from this app session (repeatable).")
      ],
      secret: .optionalPassword,
      supportsConfirm: true,
      isJobCapable: true,
      examples: [["dirbuff", "backup", "drive", "adopt", "--restore", "<restore-job-id>"]]
    ),

    // MARK: Backup buff — Google account & password
    CommandSpec(
      ["backup", "account", "status"],
      summary:
        "Show Google Drive sign-in state, confirmed owner, account problems, upload pause and storage URL.",
      examples: [["dirbuff", "backup", "account", "status"]]
    ),
    CommandSpec(
      ["backup", "account", "check"],
      summary: "Refresh Google Drive account status and repository visibility now.",
      examples: [["dirbuff", "backup", "account", "check"]]
    ),
    CommandSpec(
      ["backup", "account", "sign-in"],
      summary:
        "Start Google Drive OAuth in the browser and return a jobId immediately so you can instruct the user to finish sign-in.",
      options: [
        OptionSpec(
          flag: "purpose", allowedValues: ["backup", "restore"],
          description:
            "Sign-in intent: 'backup' (default) or 'restore' (read another Mac's backup without changing owner)."
        ),
        OptionSpec(
          flag: "expect-email", kind: .string,
          description:
            "Optional email to auto-confirm only if the browser sign-in matches this exact Google account and has no conflict."
        ),
      ],
      isJobCapable: true,
      returnsJobImmediately: true,
      examples: [["dirbuff", "backup", "account", "sign-in"]]
    ),
    CommandSpec(
      ["backup", "account", "confirm"],
      summary:
        "Confirm the currently signed-in Google account as this Mac's backup owner (requires exact --email match).",
      options: [
        OptionSpec(
          flag: "email", isRequired: true,
          description: "Exact Google account email reviewed with the user.")
      ],
      examples: [["dirbuff", "backup", "account", "confirm", "--email", "user@example.com"]]
    ),
    CommandSpec(
      ["backup", "account", "sign-out"],
      summary:
        "Sign out of Google Drive and revoke the refresh token (stops backups; leaves existing Drive backup untouched).",
      supportsConfirm: true,
      examples: [["dirbuff", "backup", "account", "sign-out"]]
    ),
    CommandSpec(
      ["backup", "account", "put-back"],
      summary: "Restore this Mac's backup folder out of Google Drive's Bin.",
      examples: [["dirbuff", "backup", "account", "put-back"]]
    ),
    CommandSpec(
      ["backup", "account", "start-again"],
      summary:
        "Start a new empty repository in Drive when the previous backup is gone (requires driveState == backupGone).",
      supportsConfirm: true,
      isJobCapable: true,
      examples: [["dirbuff", "backup", "account", "start-again"]]
    ),
    CommandSpec(
      ["backup", "account", "start-new-backup"],
      summary:
        "Start a new repository in the currently signed-in Google account when this Mac's previous backup belongs to another account.",
      supportsConfirm: true,
      isJobCapable: true,
      examples: [["dirbuff", "backup", "account", "start-new-backup"]]
    ),
    CommandSpec(
      ["backup", "password", "status"],
      summary:
        "Report whether this Mac's backup is password-protected and whether a key change is running (never prints the password).",
      examples: [["dirbuff", "backup", "password", "status"]]
    ),
    CommandSpec(
      ["backup", "password", "set"],
      summary:
        "Set or change this Mac's backup password (min 12 chars, no leading/trailing space; pauses/restarts running backup).",
      secret: .requiredPassword,
      isJobCapable: true,
      examples: [["dirbuff", "backup", "password", "set", "--password-stdin"]]
    ),
    CommandSpec(
      ["backup", "password", "remove"],
      summary:
        "Remove the backup password so the repository opens without one (pauses/restarts running backup).",
      supportsConfirm: true,
      isJobCapable: true,
      examples: [["dirbuff", "backup", "password", "remove"]]
    ),
    CommandSpec(
      ["backup", "password", "check"],
      summary:
        "Verify whether a password opens this Mac's backup repository without touching the Keychain.",
      secret: .requiredPassword,
      isJobCapable: true,
      examples: [["dirbuff", "backup", "password", "check", "--password-stdin"]]
    ),

    // MARK: History
    CommandSpec(
      ["history", "list"],
      summary: "List clean-up runs in History (newest first).",
      options: [
        OptionSpec(
          flag: "folder", kind: .string, pathNormalization: .folderReference,
          description: "Optional folder ID or path to filter runs."),
        OptionSpec(
          flag: "limit", kind: .int,
          description: "Maximum number of runs to return (default: 50, max: 500)."),
      ],
      examples: [
        ["dirbuff", "history", "list"], ["dirbuff", "history", "list", "--folder", "~/Downloads"],
      ]
    ),
    CommandSpec(
      ["history", "show"],
      summary:
        "Show one clean-up run and all of its journal entries (including whether each binned item is still in the Bin).",
      arguments: [
        ArgumentSpec(name: "run-id", paramKey: "runId", kind: .int, description: "History run ID.")
      ],
      examples: [["dirbuff", "history", "show", "42"]]
    ),
    CommandSpec(
      ["history", "put-back"],
      summary:
        "Put back binned items by journal entry ID(s) or by clean-up run ID (returns per-entry results).",
      options: [
        OptionSpec(
          flag: "entry", paramKey: "entryIds", kind: .intArray,
          description: "Journal entry ID to put back (repeatable)."),
        OptionSpec(
          flag: "run", paramKey: "runId", kind: .int,
          description: "Clean-up run ID to put back all still-binned entries from."),
        OptionSpec(
          flag: "folder", kind: .string, pathNormalization: .folderReference,
          description: "Optional folder ID or path filter when using --run."),
      ],
      examples: [
        ["dirbuff", "history", "put-back", "--entry", "101"],
        ["dirbuff", "history", "put-back", "--run", "42"],
      ]
    ),
    CommandSpec(
      ["history", "clear"],
      summary: "Clear finished clean-up runs from History (items in the Bin stay there).",
      supportsConfirm: true,
      examples: [["dirbuff", "history", "clear"]]
    ),

    // MARK: Licence
    CommandSpec(
      ["licence", "status"],
      summary:
        "Show trial or licence state, masked key, paused Temporary folders and checkout/portal URLs.",
      examples: [["dirbuff", "licence", "status"]]
    ),
    CommandSpec(
      ["licence", "activate"],
      summary: "Activate a Polar licence key on this Mac (read from --key-stdin or --key-file).",
      options: [
        OptionSpec(
          flag: "paused-folders", allowedValues: ["keep", "resume", "forget"],
          description:
            "What to do with Temporary folders paused by an ended trial/licence: keep (default), resume, or forget."
        )
      ],
      secret: .requiredLicenceKey,
      examples: [["dirbuff", "licence", "activate", "--key-stdin", "--paused-folders", "resume"]]
    ),
    CommandSpec(
      ["licence", "check"],
      summary: "Validate the active licence with Polar right now.",
      examples: [["dirbuff", "licence", "check"]]
    ),
    CommandSpec(
      ["licence", "deactivate"],
      summary: "Deactivate this Mac's Polar licence activation.",
      supportsConfirm: true,
      examples: [["dirbuff", "licence", "deactivate"]]
    ),
  ]

  public static let byID: [String: CommandSpec] = Dictionary(
    uniqueKeysWithValues: commands.map { ($0.id, $0) })

  /// Finds the longest matching command prefix in `tokens`.
  public static func match(_ tokens: [String]) -> (spec: CommandSpec, rest: [String])? {
    var best: (CommandSpec, [String])?
    for spec in commands {
      guard tokens.count >= spec.path.count else { continue }
      if Array(tokens.prefix(spec.path.count)) == spec.path {
        if best == nil || spec.path.count > best!.0.path.count {
          best = (spec, Array(tokens.dropFirst(spec.path.count)))
        }
      }
    }
    return best
  }

  /// Commands whose path starts with `prefix` (used for group `--help` and filtered `schema`).
  public static func matching(prefix: [String]) -> [CommandSpec] {
    guard !prefix.isEmpty else { return commands }
    return commands.filter {
      $0.path.count >= prefix.count && Array($0.path.prefix(prefix.count)) == prefix
    }
  }
}
