import GhosttyKit
@testable import GhosttyTerminal
import Testing

@MainActor
struct TerminalControllerRuntimeInitTests {
    @Test
    func `initializeRuntime returns success and is idempotent`() {
        let first = TerminalController.initializeRuntime()
        let second = TerminalController.initializeRuntime()

        #expect(first == Int32(GHOSTTY_SUCCESS))
        #expect(second == first)
        #expect(TerminalController.runtimeInitializationResult == first)
    }

    @Test
    func `controller init keeps the recorded result`() {
        let result = TerminalController.initializeRuntime()

        _ = TerminalController()

        #expect(TerminalController.runtimeInitializationResult == result)
    }
}
