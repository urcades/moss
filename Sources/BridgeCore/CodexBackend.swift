import Foundation

package struct CodexBackendFailure: Error, CustomStringConvertible {
    package var message: String
    package var stdout: String
    package var stderr: String
    package var timedOut: Bool
    package var blockedText: String?

    package var description: String { message }
}

package protocol CodexBackend: AnyObject, Sendable {
    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse
}

package enum CodexStreamEvent: Equatable, Sendable {
    case processStarted(Int32)
    case sessionStarted(String)
    case turnStarted(String)
    case progress(String)
    case blocker(String)
    case question(String)
}
