/// Resolve cmux's window-level Accessibility focus without guessing between panes.
public enum TerminalFocus {
    public enum Kind { case container, terminal, otherInput, ignored }

    /// A partial tree cannot establish a unique destination. Bound the walk and
    /// reject other editable controls or multiple terminal surfaces.
    public static func resolve<Element>(in root: Element,
                                        kind: (Element) -> Kind,
                                        children: (Element) -> [Element]?) -> Element? {
        var pending = [root]
        var candidate: Element?
        var visited = 0
        while let element = pending.popLast() {
            visited += 1
            guard visited <= 64 else { return nil }
            switch kind(element) {
            case .terminal:
                guard candidate == nil else { return nil }
                candidate = element
            case .otherInput: return nil
            case .container:
                guard let descendants = children(element),
                      visited + pending.count + descendants.count <= 64 else { return nil }
                pending.append(contentsOf: descendants)
            case .ignored: break
            }
        }
        return candidate
    }
}
