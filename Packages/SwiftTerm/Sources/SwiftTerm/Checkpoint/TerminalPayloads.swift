extension Terminal {
    /// Atom identifiers are global. Only a terminal's own identifiers may be
    /// collected when its two buffers are scanned.
    func allocatePayload(_ text: String) -> TinyAtom? {
        guard let atom = TinyAtom.lookup(value: text) else { return nil }
        ownedPayloads.insert(atom.code)
        return atom
    }

    func collectOwnedPayloads() {
        guard !ownedPayloads.isEmpty else { return }
        var unused = ownedPayloads
        for buffer in [normalBuffer, altBuffer] {
            for line in buffer.lines.getArray() {
                guard let line else { continue }
                for cell in line.getData() where cell.hasPayload {
                    unused.remove(cell.payload.code)
                }
                if unused.isEmpty { return }
            }
        }
        for code in unused { TinyAtom.release(code: code) }
        ownedPayloads.subtract(unused)
    }
}
