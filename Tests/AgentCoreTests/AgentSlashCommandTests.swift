import XCTest
@testable import AgentCore

final class AgentSlashCommandTests: XCTestCase {
    func testCommandArgumentsAndPathsRemainDistinct() throws {
        let command = try XCTUnwrap(AgentSlashCommand(text: "  /skill:plugin.review  check tests\n"))
        XCTAssertEqual(command.name, "skill:plugin.review")
        XCTAssertEqual(command.arguments, "check tests")
        for path in ["/Users/me/App.swift crashes", "/tmp/log", "/ hello"] { XCTAssertNil(AgentSlashCommand(text: path)) }
        XCTAssertEqual(AgentSlashCommand(text: "/tmp is full")?.isPath, true)
    }

    func testRecognizedCommandsNeverFallThroughWithArguments() throws {
        for text in ["/compact instructions", "/review main", "/model opus", "/clear named", "/unknown argument", "/heapdump"] {
            let command = try XCTUnwrap(AgentSlashCommand(text: text))
            XCTAssertNotNil(command.validationError(provider: .codex, commands: ["compact", "review"]), text)
        }
        for text in ["/compact", "/review", "/review branch main", "/review commit abc123"] {
            let command = try XCTUnwrap(AgentSlashCommand(text: text))
            XCTAssertNil(command.validationError(provider: .codex, commands: ["compact", "review"]), text)
            XCTAssertNotNil(command.validationError(provider: .codex, commands: ["compact", "review"], hasAttachments: true), text)
        }
        XCTAssertNil(AgentSlashCommand(text: "/compact preserve decisions")?.validationError(provider: .claude, commands: ["compact"]))
    }

    func testProviderAliasesCannotBypassUnavailableOrLocalCommands() throws {
        let descriptors: [AgentCommandDescriptor] = [
            .init(name: "config", description: "Settings", aliases: ["settings", "preferences"]),
            .init(name: "clear", description: "Reset", aliases: ["reset", "fresh"]),
            .init(name: "code-review", description: "Review code", aliases: ["review"])
        ]
        for text in ["/settings theme dark", "/preferences theme dark", "/reset", "/fresh"] {
            XCTAssertNotNil(try XCTUnwrap(AgentSlashCommand(text: text)).validationError(provider: .claude,
                commands: descriptors.flatMap(\.names), descriptors: descriptors))
        }
        XCTAssertNil(try XCTUnwrap(AgentSlashCommand(text: "/review change")).validationError(provider: .claude,
            commands: descriptors.flatMap(\.names), descriptors: descriptors))
    }

    func testPluginCommandsAreRefusedOnlyWhenTheHostListsThem() throws {
        let setup = try XCTUnwrap(AgentSlashCommand(text: "/status-plugin:setup"))
        XCTAssertFalse(AgentSlashCommand.unavailableNames.contains { $0.contains(":") }, "The built-in list names no plugin")
        XCTAssertNil(setup.validationError(provider: .claude, commands: ["status-plugin:setup"]))
        XCTAssertNotNil(setup.validationError(provider: .claude, commands: ["status-plugin:setup"], unavailable: ["status-plugin:setup"]))
        let alias = AgentCommandDescriptor(name: "status-plugin:setup", description: "Set up", aliases: ["hud"])
        XCTAssertNotNil(try XCTUnwrap(AgentSlashCommand(text: "/hud")).validationError(provider: .claude, commands: alias.names,
            descriptors: [alias], unavailable: ["status-plugin:setup"]), "An alias can't bypass the host's list")
    }
}
