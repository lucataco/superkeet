import XCTest
@testable import Superkeet

/// Conventions that used to be sentences in AGENTS.md and CONTRIBUTING.md, checked against the
/// source tree. A failure message says what the convention is and how to satisfy it.
final class RepositoryConventionTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func swiftFiles(in directory: String) throws -> [URL] {
        let base = Self.root.appendingPathComponent(directory)
        let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)
        let files = (enumerator?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty, "No Swift files under \(directory); has the layout changed?")
        return files.sorted { $0.path < $1.path }
    }

    private func matches(_ pattern: String, in text: String) throws -> [String] {
        let regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: match.numberOfRanges - 1), in: text).map { String(text[$0]) }
        }
    }

    /// Model files that no test names yet. The list may only shrink: adding a file here is not
    /// how a new model gets through, and an entry that has gained a test must be removed.
    private static let modelsWithoutTests: Set<String> = [
        "ActionJSON.swift", "ActiveTabIntent.swift", "CaptureSoundStyle.swift", "EscapeHotkeyPolicy.swift",
        "IntentRouterChoice.swift", "LossyDecoding.swift", "SensitiveDataPolicy.swift", "ToggleHotkeyPolicy.swift"
    ]

    func testEveryModelFileIsExercisedByATest() throws {
        let tests = try swiftFiles(in: "Tests/SuperkeetTests")
            .filter { $0.lastPathComponent != "RepositoryConventionTests.swift" }
            .map { try String(contentsOf: $0, encoding: .utf8) }
            .joined(separator: "\n")
        var untested: Set<String> = []
        for file in try swiftFiles(in: "Sources/Superkeet/Models") {
            let source = try String(contentsOf: file, encoding: .utf8)
            let types = try matches(#"^(?:[@\w()]+ )*(?:enum|struct|class|actor|protocol) (\w+)"#, in: source)
            let named = try types.contains { try !matches(#"\b(\#($0))\b"#, in: tests).isEmpty }
            if !named { untested.insert(file.lastPathComponent) }
        }
        XCTAssertEqual(
            untested.subtracting(Self.modelsWithoutTests), [],
            "Pure logic in Sources/Superkeet/Models needs a test that uses its types. Add one under Tests/SuperkeetTests."
        )
        XCTAssertEqual(
            Self.modelsWithoutTests.subtracting(untested), [],
            "These model files are tested (or gone) now; remove them from modelsWithoutTests."
        )
    }

    func testCodeThatPersistsToApplicationSupportTakesAnInjectableFileURL() throws {
        let exempt: Set<String> = ["AppPaths.swift", "AppSettings.swift"]
        for file in try swiftFiles(in: "Sources/Superkeet") where !exempt.contains(file.lastPathComponent) {
            let source = try String(contentsOf: file, encoding: .utf8)
            guard source.contains("applicationSupportDirectory") else { continue }
            XCTAssertFalse(
                try matches(#"init\((?s:.{0,400}?)(fileURL: URL)"#, in: source).isEmpty,
                "\(file.lastPathComponent) writes under Application Support, so its initializer must take `fileURL: URL` "
                    + "(defaulting to the real path) for tests to point it at a temporary file."
            )
        }
    }

    func testTheEnginePinIsTheSameEverywhere() throws {
        func text(_ path: String) throws -> String {
            try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8)
        }
        let install = try matches(#"^PARAKEET_REF="\$\{PARAKEET_REF:-([^}]+)\}""#, in: text("install.sh"))
        let release = try matches(#"^  PARAKEET_REF: (\S+)"#, in: text(".github/workflows/release.yml"))
        XCTAssertEqual(install, [DevelopmentEngineLocator.repositoryRef], "install.sh pins a different parakeet-cli")
        XCTAssertEqual(release, [DevelopmentEngineLocator.repositoryRef], "release.yml pins a different parakeet-cli")
    }

    func testCIRunsTheSameChecksAsTheLocalScript() throws {
        let workflow = try String(contentsOf: Self.root.appendingPathComponent(".github/workflows/ci.yml"), encoding: .utf8)
        let script = try String(contentsOf: Self.root.appendingPathComponent("scripts/check.sh"), encoding: .utf8)
        let steps = try matches(#"^\s+run: \./scripts/check\.sh (\w+)"#, in: workflow)
        let known = try matches(#"^  (\w+)\)"#, in: script)
        XCTAssertFalse(known.isEmpty)
        XCTAssertEqual(steps, known, "ci.yml must run every step of scripts/check.sh, in order, and nothing else")
    }

    /// Models that reach for a UI framework. The list may only shrink.
    private static let modelsUsingUIFrameworks: Set<String> = [
        "AppReadiness.swift", "AppSettings.swift", "AppearancePreference.swift", "MenuKeyEquivalent.swift"
    ]

    func testModelsAreValueTypesWithoutUIFrameworks() throws {
        var importing: Set<String> = []
        for file in try swiftFiles(in: "Sources/Superkeet/Models") {
            let source = try String(contentsOf: file, encoding: .utf8)
            if try !matches(#"^import (SwiftUI|AppKit)\b"#, in: source).isEmpty { importing.insert(file.lastPathComponent) }
            if file.lastPathComponent != "AppSettings.swift" {
                XCTAssertEqual(
                    try matches(#"^(?:[@\w()]+ )*class (\w+)"#, in: source), [],
                    "\(file.lastPathComponent): models are structs and enums; a class with a lifecycle belongs in Services."
                )
            }
        }
        XCTAssertEqual(
            importing.subtracting(Self.modelsUsingUIFrameworks), [],
            "Models do not import SwiftUI or AppKit; put the UI-facing part in Views or Services."
        )
        XCTAssertEqual(Self.modelsUsingUIFrameworks.subtracting(importing), [], "Remove these from modelsUsingUIFrameworks.")
    }

    func testCIAndReleaseBuildOnTheSameRunner() throws {
        func runner(_ workflow: String) throws -> [String] {
            try matches(#"^\s+runs-on: (\S+)"#, in: String(contentsOf: Self.root.appendingPathComponent(".github/workflows/\(workflow)"), encoding: .utf8))
        }
        // Both must compile the Foundation Models (Actions Mode) code path, which needs the macOS 26 SDK.
        XCTAssertEqual(try runner("ci.yml"), ["macos-26"])
        XCTAssertEqual(try runner("release.yml"), try runner("ci.yml"))
    }

    func testTheAppVersionIsOneNumberWithReleaseNotes() throws {
        let plist = try String(contentsOf: Self.root.appendingPathComponent("Resources/Info.plist"), encoding: .utf8)
        let short = try matches(#"<key>CFBundleShortVersionString</key>\s*<string>([^<]+)</string>"#, in: plist)
        let build = try matches(#"<key>CFBundleVersion</key>\s*<string>([^<]+)</string>"#, in: plist)
        XCTAssertEqual(short.count, 1)
        XCTAssertEqual(build, short, "A version bump changes CFBundleVersion and CFBundleShortVersionString together.")
        let notes = Self.root.appendingPathComponent("docs/releases/v\(short.first ?? "").md")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: notes.path),
            "The release workflow publishes \(notes.lastPathComponent) for the tag; write it with the version bump."
        )
    }

    /// The guide's table is what users read to learn what they can say, and a new recipe was added
    /// without it in about half of the trial changes that had the guide in front of them.
    func testTheActionsGuideListsEveryRecipeShortcut() throws {
        let guide = try String(contentsOf: Self.root.appendingPathComponent("docs/actions-mode.md"), encoding: .utf8)
        guard let start = guide.range(of: "### Built-in keyboard shortcuts"),
              let end = guide.range(of: "\n### ", range: start.upperBound..<guide.endIndex) else {
            return XCTFail("docs/actions-mode.md has no \"Built-in keyboard shortcuts\" section")
        }
        let section = guide[start.lowerBound..<end.lowerBound]
        for shortcut in Set(NativeAppRecipe.ruleShortcuts) where !shortcut.modifiers.isEmpty {
            XCTAssertTrue(
                section.contains(shortcut.displayName),
                "NativeAppRecipe presses \(shortcut.displayName); add its spoken step to the table in docs/actions-mode.md."
            )
        }
    }
}
