import Foundation

#if DEBUG
@MainActor
enum TerminalRenderDiagnostics {
    static var fullScreenBodyEvaluations: Int = 0
}
#endif
