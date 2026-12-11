import Foundation

public struct SonosError: LocalizedError {
    public let errorDescription: String?

    public init(_ message: String) {
        errorDescription = message
    }
}

// The parsed tree is for lookups. The snapshot separately retains every original DIDL page.
final class Element {
    let name: String
    let attributes: [String: String]
    var text = ""
    var children: [Element] = []

    var localName: String { String(name.split(separator: ":").last ?? "") }

    init(_ name: String, _ attributes: [String: String] = [:]) {
        self.name = name
        self.attributes = attributes
    }

    func child(_ name: String) -> Element? { children.first { $0.localName == name } }

    func value(_ name: String) throws -> String {
        guard let child = child(name) else { throw SonosError("The speaker omitted \(name).") }
        return child.text
    }

    func number(_ name: String) throws -> Int {
        guard let n = Int(try value(name)), (0...Int(UInt32.max)).contains(n) else {
            throw SonosError("The speaker returned an invalid \(name).")
        }
        return n
    }

    func descendants(_ name: String) -> [Element] {
        children.flatMap { ($0.localName == name ? [$0] : []) + $0.descendants(name) }
    }

    static func parse(_ xml: String) throws -> Element {
        try parse(Data(xml.utf8))
    }

    static func parse(_ data: Data) throws -> Element {
        let delegate = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), parser.parserError == nil, delegate.stack.isEmpty, let root = delegate.root else {
            throw SonosError("The speaker returned malformed XML.")
        }
        return root
    }

    static func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var root: Element?
        var stack: [Element] = []

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes: [String: String]) {
            let node = Element(qName ?? name, attributes)
            if let parent = stack.last { parent.children.append(node) } else { root = node }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }

        func parser(_ parser: XMLParser, foundCDATA data: Data) {
            stack.last?.text += String(decoding: data, as: UTF8.self)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                    qualifiedName qName: String?) { stack.removeLast() }
    }
}
