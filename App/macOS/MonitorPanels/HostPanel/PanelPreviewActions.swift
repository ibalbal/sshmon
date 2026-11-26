struct PanelPreviewActions {
    let detach: () -> Void
    let dismiss: () -> Void
    let openTerminal: () -> Void
    var openSFTP: () -> Void = {}
    var resetPosition: (() -> Void)? = nil
}
