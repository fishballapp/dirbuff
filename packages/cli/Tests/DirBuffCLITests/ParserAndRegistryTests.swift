import DirBuffCLICore
import Foundation
import Testing

@Suite("CLI Parser & Registry")
struct ParserAndRegistryTests {
  private let testHome = "/var/tmp/dirbuff-cli-home"
  private let testCwd = "/var/tmp/dirbuff-cli-cwd"

  @Test func everyCommandHasUniqueIDAndValidExamples() throws {
    let ids = CommandRegistry.commands.map(\.id)
    #expect(Set(ids).count == ids.count)
    #expect(CommandRegistry.commands.count >= 45)

    for spec in CommandRegistry.commands {
      #expect(!spec.summary.isEmpty, "Empty summary on \(spec.id)")
      #expect(!spec.examples.isEmpty, "Missing examples on \(spec.id)")
      for example in spec.examples {
        #expect(example.first == "dirbuff")
        let argv = Array(example.dropFirst())
        let outcome = try CLIParser.parse(
          arguments: argv,
          homeDirectory: testHome,
          currentDirectory: testCwd,
          readStdin: { "example-secret-123456" },
          readFile: { _ in "example-secret-123456" })
        guard case .invocation(let invocation) = outcome else {
          Issue.record("Example for '\(spec.id)' unexpectedly produced help: \(example)")
          continue
        }
        #expect(invocation.spec.id == spec.id)
        _ = try CLIParser.validateAndNormalize(params: invocation.params, spec: spec)
      }
    }
  }

  @Test func helpOutputCoversRootAndSubcommands() throws {
    for argv in [
      [], ["--help"], ["-h"], ["help"], ["backup", "on", "--help"], ["help", "folders"],
    ] {
      let outcome = try CLIParser.parse(arguments: argv)
      guard case .help(let text) = outcome else {
        Issue.record("Expected help for \(argv)")
        continue
      }
      #expect(text.contains("dirbuff"))
    }
  }

  @Test func rejectsUnknownFlagsAndUnknownInputKeys() throws {
    #expect(throws: CLIErrorPayload.self) {
      try CLIParser.parse(
        arguments: ["temporary", "on", "/var/tmp/foo", "--max-age-day", "7"],
        homeDirectory: testHome, currentDirectory: testCwd)
    }

    let unknownJSON = #"{"folder":"/var/tmp/foo","maxAgeDay":7}"#
    do {
      _ = try CLIParser.parse(
        arguments: ["temporary", "on", "--input-file", "req.json"],
        homeDirectory: testHome,
        currentDirectory: testCwd,
        readFile: { _ in unknownJSON })
      Issue.record("Expected unknown key error")
    } catch let error as CLIErrorPayload {
      #expect(error.code == .unknownParameter)
      #expect(error.message.contains("maxAgeDay"))
    }
  }

  @Test func rejectsRepeatedScalarFlagsAndMixedInputModes() throws {
    do {
      _ = try CLIParser.parse(
        arguments: [
          "temporary", "on", "/var/tmp/foo", "--max-age-days", "7", "--max-age-days", "14",
        ],
        homeDirectory: testHome, currentDirectory: testCwd)
      Issue.record("Expected repeated flag rejection")
    } catch let error as CLIErrorPayload {
      #expect(error.code == .invalidArguments)
    }

    do {
      _ = try CLIParser.parse(
        arguments: ["backup", "snapshots", "1", "--wait", "1e20"],
        homeDirectory: testHome, currentDirectory: testCwd)
      Issue.record("Expected oversized --wait rejection")
    } catch let error as CLIErrorPayload {
      #expect(error.code == .invalidArguments)
    }

    do {
      _ = try CLIParser.parse(
        arguments: ["temporary", "on", "--input-file", "req.json", "--max-age-days", "7"],
        homeDirectory: testHome,
        currentDirectory: testCwd,
        readFile: { _ in #"{"folder":"/var/tmp/foo"}"# })
      Issue.record("Expected mixed input rejection")
    } catch let error as CLIErrorPayload {
      #expect(error.code == .invalidArguments)
    }
  }

  @Test func rejectsSecretsInArgvOrInputFileAndStdinCollisions() throws {
    for secretFlag in ["--password", "--key", "--licence-key"] {
      do {
        _ = try CLIParser.parse(
          arguments: ["backup", "password", "set", secretFlag, "super-secret-password"],
          homeDirectory: testHome, currentDirectory: testCwd)
        Issue.record("Expected secret-in-argv rejection for \(secretFlag)")
      } catch let error as CLIErrorPayload {
        #expect(error.code == .invalidArguments)
      }
    }

    do {
      _ = try CLIParser.parse(
        arguments: ["backup", "password", "set", "--input-file", "req.json"],
        homeDirectory: testHome,
        currentDirectory: testCwd,
        readFile: { _ in #"{"password":"super-secret-password"}"# })
      Issue.record("Expected secret-in-input-file rejection")
    } catch let error as CLIErrorPayload {
      #expect(error.code == .invalidArguments)
    }

    do {
      _ = try CLIParser.parse(
        arguments: ["backup", "browse", "--input-file", "-", "--password-stdin"],
        homeDirectory: testHome,
        currentDirectory: testCwd,
        readStdin: { "{}" })
      Issue.record("Expected stdin collision rejection")
    } catch let error as CLIErrorPayload {
      #expect(error.code == .invalidArguments)
    }

    do {
      _ = try CLIParser.parse(
        arguments: [
          "backup", "password", "set", "--password-stdin", "--password-file", "/tmp/pw.txt",
        ],
        homeDirectory: testHome,
        currentDirectory: testCwd,
        readStdin: { "123456789012" },
        readFile: { _ in "123456789012" })
      Issue.record("Expected dual password source rejection")
    } catch let error as CLIErrorPayload {
      #expect(error.code == .invalidArguments)
    }
  }

  @Test func normalizesPathsLexicallyWithoutTouchingDisk() throws {
    // Folder reference: numeric ID stays numeric, relative/tilde paths expand lexically.
    let idOutcome = try CLIParser.parse(
      arguments: ["folders", "get", "42"],
      homeDirectory: testHome, currentDirectory: testCwd)
    guard case .invocation(let idInv) = idOutcome else {
      Issue.record("Expected invocation")
      return
    }
    #expect(idInv.params["folder"] == .string("42"))

    let tildeOutcome = try CLIParser.parse(
      arguments: ["folders", "add", "~/Downloads/../Scratch/./box"],
      homeDirectory: testHome, currentDirectory: testCwd)
    guard case .invocation(let tildeInv) = tildeOutcome else {
      Issue.record("Expected invocation")
      return
    }
    #expect(tildeInv.params["path"] == .string("\(testHome)/Scratch/box"))

    let relOutcome = try CLIParser.parse(
      arguments: ["folders", "add", "./sub/dir"],
      homeDirectory: testHome, currentDirectory: testCwd)
    guard case .invocation(let relInv) = relOutcome else {
      Issue.record("Expected invocation")
      return
    }
    #expect(relInv.params["path"] == .string("\(testCwd)/sub/dir"))

    // Leave-out path preserves plain names without expanding while expanding ~/ or / paths.
    let leaveOutOutcome = try CLIParser.parse(
      arguments: [
        "backup", "on", "~/Work", "--leave-out-name", "dist", "--leave-out-path", "~/Work/Secrets",
      ],
      homeDirectory: testHome, currentDirectory: testCwd)
    guard case .invocation(let leaveOutInv) = leaveOutOutcome else {
      Issue.record("Expected invocation")
      return
    }
    #expect(leaveOutInv.params["folder"] == .string("\(testHome)/Work"))
    #expect(leaveOutInv.params["leaveOutName"] == .array([.string("dist")]))
    #expect(leaveOutInv.params["leaveOutPath"] == .array([.string("\(testHome)/Work/Secrets")]))

    // `backup left-out remove --path` expands `~/` symmetrically with `add` while keeping
    // dotfolders like `.lume` relative to the Backup folder.
    let removeOutcome = try CLIParser.parse(
      arguments: [
        "backup", "left-out", "remove", "~", "--path", "~/.lume", "--path", ".cache",
      ],
      homeDirectory: testHome, currentDirectory: testCwd)
    guard case .invocation(let removeInv) = removeOutcome else {
      Issue.record("Expected invocation")
      return
    }
    #expect(removeInv.params["folder"] == .string(testHome))
    #expect(
      removeInv.params["paths"] == .array([.string("\(testHome)/.lume"), .string(".cache")]))

    // Empty paths MUST be rejected instead of expanding to working directory (e.g. '/').
    for badArgs in [
      ["folders", "add", ""],
      ["backup", "on", ""],
      ["backup", "left-out", "add", "1", "--path", ""],
    ] {
      do {
        _ = try CLIParser.parse(
          arguments: badArgs, homeDirectory: testHome, currentDirectory: testCwd)
        Issue.record("Expected empty path rejection for \(badArgs)")
      } catch let error as CLIErrorPayload {
        #expect(error.code == .validationError)
      }
    }
  }

  @Test func parsesSecretsFromStdinStrippingSingleTrailingNewline() throws {
    let outcome = try CLIParser.parse(
      arguments: ["backup", "password", "set", "--password-stdin"],
      homeDirectory: testHome,
      currentDirectory: testCwd,
      readStdin: { "correct-horse-battery\n" })
    guard case .invocation(let inv) = outcome else {
      Issue.record("Expected invocation")
      return
    }
    #expect(inv.secrets?.password == "correct-horse-battery")

    let keyOutcome = try CLIParser.parse(
      arguments: ["licence", "activate", "--key-file", "/tmp/k.txt", "--paused-folders", "resume"],
      homeDirectory: testHome,
      currentDirectory: testCwd,
      readFile: { _ in "DIRBUFF-KEY-123456\r\n" })
    guard case .invocation(let keyInv) = keyOutcome else {
      Issue.record("Expected invocation")
      return
    }
    #expect(keyInv.secrets?.licenceKey == "DIRBUFF-KEY-123456")
    #expect(keyInv.params["pausedFolders"] == .string("resume"))
  }

  @Test func offlineSchemaGuideAndCLIInstallLifecycle() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("dirbuff-cli-install-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // Fake bundled CLI inside a fake .app so cli install tests succeed even under `swift test`.
    let fakeBundle = tempDir.appendingPathComponent("DirBuff.app/Contents/Helpers")
    try FileManager.default.createDirectory(at: fakeBundle, withIntermediateDirectories: true)
    let fakeCLI = fakeBundle.appendingPathComponent("dirbuff")
    try Data("#!/bin/sh\n".utf8).write(to: fakeCLI)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCLI.path)

    let binDir = tempDir.appendingPathComponent("bin")

    // Offline schema & guide via CLIRunner.
    let schemaOut = await CLIRunner.run(arguments: ["schema", "backup", "on"])
    #expect(schemaOut.exitCode == .ok)
    #expect(schemaOut.stdout.contains("\"leaveOutPath\""))

    let guideOut = await CLIRunner.run(arguments: ["guide"])
    #expect(guideOut.exitCode == .ok)
    #expect(guideOut.stdout.contains("workflow"))

    // Install symlink idempotently.
    let installed = try OfflineCommands.cliInstall(
      targetDir: binDir.path, environment: ["PATH": binDir.path], executablePath: fakeCLI.path)
    #expect(installed["status"] == .string("installed"))
    #expect(installed["onPath"] == .bool(true))

    let already = try OfflineCommands.cliInstall(
      targetDir: binDir.path, environment: ["PATH": "/usr/bin"], executablePath: fakeCLI.path)
    #expect(already["status"] == .string("already_installed"))
    #expect(already["onPath"] == .bool(false))

    // Uninstall removes only DirBuff symlinks.
    let removed = try OfflineCommands.cliUninstall(targetDir: binDir.path, environment: [:])
    #expect(removed["status"] == .string("uninstalled"))

    // Refuses to overwrite an unrelated regular file.
    let unrelated = binDir.appendingPathComponent("dirbuff")
    try Data("not dirbuff".utf8).write(to: unrelated)
    do {
      _ = try OfflineCommands.cliInstall(
        targetDir: binDir.path, environment: [:], executablePath: fakeCLI.path)
      Issue.record("Expected conflict when overwriting unrelated file")
    } catch let error as CLIErrorPayload {
      #expect(error.code == .conflict)
    }

    // Refuses to install from a mounted DMG under /Volumes/.
    do {
      _ = try OfflineCommands.cliInstall(
        targetDir: binDir.path, environment: [:],
        executablePath: "/Volumes/DirBuff/DirBuff.app/Contents/Helpers/dirbuff")
      Issue.record("Expected refusal for DMG executable path")
    } catch let error as CLIErrorPayload {
      #expect(error.code == .validationError)
    }
  }
}
