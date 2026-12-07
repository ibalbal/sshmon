import Foundation
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalSnippetStoreTests: XCTestCase {
    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "com.airtty.tests.snippets.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        return (defaults, suiteName)
    }

    func testVariableExtractionSupportsColonEqualsAndDottedNames() {
        let template = "deploy --env {{app.env=staging}} --flag {{extra:FOO=bar}} --svc {{ service_1 }} --dup {{app.env=prod}} --bad {{invalid name}}"
        let vars = TerminalSnippet.extractVariables(from: template)
        XCTAssertEqual(
            vars,
            [
                TerminalSnippetVariable(name: "app.env", defaultValue: "staging"),
                TerminalSnippetVariable(name: "extra", defaultValue: "FOO=bar"),
                TerminalSnippetVariable(name: "service_1", defaultValue: ""),
            ]
        )

        let rendered = TerminalSnippet.renderTemplate(template, values: ["service_1": "api"])
        XCTAssertEqual(
            rendered,
            "deploy --env staging --flag FOO=bar --svc api --dup prod --bad {{invalid name}}"
        )
    }

    func testRenderSanitizesControlCharactersAndSupportsShellQuoting() {
        let snippet = TerminalSnippet(
            title: "Logs",
            commandTemplate: "docker logs --tail {{lines:50}} {{svc}}"
        )
        let injected = snippet.render(values: ["svc": "api\r\nrm -rf /\u{001B}[201~\u{009B}\u{007F}\0"])
        XCTAssertEqual(injected, "docker logs --tail 50 apirm -rf /[201~")
        XCTAssertFalse(injected.contains("\r"))
        XCTAssertFalse(injected.contains("\n"))
        XCTAssertFalse(injected.contains("\0"))
        XCTAssertFalse(injected.contains("\u{001B}"))
        XCTAssertFalse(injected.contains("\u{009B}"))
        XCTAssertFalse(injected.contains("\u{007F}"))

        let quoted = snippet.render(values: ["svc": "my'svc\n"], shellQuoteValues: true)
        XCTAssertEqual(quoted, "docker logs --tail '50' 'my'\\''svc'")
    }

    func testWireCompatibilityWithLegacyMobileSnippetJSON() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let id = UUID()
        let json = """
        [
          {
            "id": "\(id.uuidString)",
            "title": "Restart API",
            "commandTemplate": "systemctl restart {{svc=api}}",
            "category": "常用运维",
            "tags": ["systemd"],
            "autoExecute": false,
            "serverScopeIDs": [],
            "isBuiltIn": false,
            "createdAt": 1000,
            "updatedAt": 2000
          }
        ]
        """
        defaults.set(Data(json.utf8), forKey: TerminalSnippetStore.defaultStorageKey)

        let store = TerminalSnippetStore(defaults: defaults, seedDefaultsIfEmpty: true)
        XCTAssertEqual(store.snippets.count, 1)
        let item = try XCTUnwrap(store.snippet(for: id))
        XCTAssertEqual(item.title, "Restart API")
        XCTAssertFalse(item.autoExecute)
        XCTAssertEqual(item.render(), "systemctl restart api")
    }

    func testCRUDScopingMoveReloadEmptyStateAndReset() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TerminalSnippetStore(defaults: defaults, seedDefaultsIfEmpty: false)
        XCTAssertTrue(store.snippets.isEmpty)

        final class AtomicCount: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var current: Int { lock.withLock { value } }
        }
        let notifications = AtomicCount()
        let observer = NotificationCenter.default.addObserver(
            forName: TerminalSnippetStore.didChangeNotification,
            object: store,
            queue: nil
        ) { _ in
            notifications.increment()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let serverA = UUID()
        let serverB = UUID()
        let first = store.add(
            title: "  ",
            commandTemplate: "uptime -p",
            category: "  ",
            tags: ["health"],
            autoExecute: true,
            serverScopeIDs: [serverA]
        )
        XCTAssertEqual(first.title, "uptime -p")
        XCTAssertEqual(first.category, "常用运维")

        let second = store.add(
            title: "Tail Nginx",
            commandTemplate: "tail -f /var/log/nginx/error.log",
            category: "Web",
            tags: ["nginx", "logs"],
            autoExecute: false
        )
        XCTAssertEqual(store.snippets.map(\.id), [second.id, first.id])
        XCTAssertEqual(store.categories, ["Web", "常用运维"])

        // Scoping & fuzzy search
        XCTAssertEqual(store.snippets(for: serverA).count, 2)
        XCTAssertEqual(store.snippets(for: serverB).map(\.id), [second.id])
        XCTAssertEqual(store.snippets(category: "Web").map(\.id), [second.id])
        XCTAssertEqual(store.snippets(matching: "nginx").map(\.id), [second.id])
        XCTAssertEqual(store.snippets(matching: "health").map(\.id), [first.id])

        // Move & upsert
        store.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        XCTAssertEqual(store.snippets.map(\.id), [first.id, second.id])

        var edited = first
        edited.title = "Check Uptime"
        store.upsert(edited)
        XCTAssertEqual(store.snippet(for: first.id)?.title, "Check Uptime")

        // Deleting all snippets stays empty on reload (does not unexpectedly re-seed built-ins)
        store.delete(id: first.id)
        store.delete(id: second.id)
        XCTAssertTrue(store.snippets.isEmpty)

        let reloaded = TerminalSnippetStore(defaults: defaults, seedDefaultsIfEmpty: true)
        XCTAssertTrue(reloaded.snippets.isEmpty)

        // Reset restores deterministic built-in defaults
        reloaded.resetToBuiltInDefaults()
        XCTAssertEqual(reloaded.snippets.count, TerminalSnippetStore.builtInSnippets().count)
        XCTAssertEqual(
            Set(reloaded.snippets.map(\.id)).count,
            reloaded.snippets.count
        )
        XCTAssertGreaterThanOrEqual(notifications.current, 6)
    }
}
