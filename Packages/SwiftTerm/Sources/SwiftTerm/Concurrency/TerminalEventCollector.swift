import Foundation

/// Only called synchronously by the guarded parser. No callbacks into the
/// transport or UI are permitted until the parser has released the lock.
///
/// NOTE: Do NOT override `setCursorColor`, `setForegroundColor`, `setBackgroundColor`,
/// or `getColors` with no-ops — `TerminalDelegate` defaults keep OSC 112 reset and
/// OSC 10/11/12 queries aligned with `TerminalFramePalette`.
final class TerminalEventCollector: TerminalDelegate {
    private var pending: [TerminalParseEvent] = []
    var alternate = false
    weak var stateOwner: TerminalStateGuard?

    func drain() -> [TerminalParseEvent] {
        defer { pending = [] }
        return pending
    }

    func send(source: Terminal, data: ArraySlice<UInt8>) {
        pending.append(.send(Data(data)))
    }

    func setTerminalTitle(source: Terminal, title: String) {
        pending.append(.title(title))
    }

    func hostCurrentDirectoryUpdated(source: Terminal) {
        if let path = source.hostCurrentDirectory, let url = URL(string: path) {
            pending.append(.workingDirectory(url))
        }
    }

    func semanticMark(source: Terminal, _ mark: TerminalSemanticMark) {
        pending.append(.semanticMark(mark))
    }

    func semanticCommandFinished(source: Terminal, _ completion: TerminalSemanticCommandFinished) {
        pending.append(.semanticCommandFinished(completion))
    }

    func progressReport(source: Terminal, report: Terminal.ProgressReport) {
        pending.append(.progress(report))
    }

    func bufferActivated(source: Terminal) {
        guard alternate != source.isCurrentBufferAlternate else { return }
        alternate = source.isCurrentBufferAlternate
        pending.append(.alternateScreen(alternate))
    }

    func synchronizedOutputChanged(source: Terminal, active: Bool) {
        pending.append(.synchronizedOutput(active))
    }

    func bell(source: Terminal) {
        pending.append(.bell)
    }

    func clipboardCopy(source: Terminal, content: Data) {
        pending.append(.clipboardCopy(content))
    }

    func notify(source: Terminal, title: String, body: String) {
        pending.append(.notification(title: title, body: body))
    }

    func sizeChanged(source: Terminal) {
        pending.append(.sizeChanged(cols: source.cols, rows: source.rows))
    }

    func cellSizeInPixels(source: Terminal) -> (width: Int, height: Int)? {
        stateOwner?.cellSizeInPixelsLocked()
    }

    func createImageFromBitmap(source: Terminal, bytes: inout [UInt8], width: Int, height: Int) {
        stateOwner?.handleCreateImageFromBitmapLocked(source: source, bytes: &bytes, width: width, height: height)
    }

    func createImage(
        source: Terminal,
        data: Data,
        width: ImageSizeRequest,
        height: ImageSizeRequest,
        preserveAspectRatio: Bool
    ) {
        stateOwner?.handleCreateImageLocked(
            source: source,
            data: data,
            width: width,
            height: height,
            preserveAspectRatio: preserveAspectRatio
        )
    }
}
