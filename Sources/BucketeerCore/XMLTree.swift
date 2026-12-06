import Foundation

/// Minimal XML element tree for S3 responses (namespaces ignored).
public final class XMLElementNode: @unchecked Sendable {
    public let name: String
    public internal(set) var text: String = ""
    public internal(set) var children: [XMLElementNode] = []

    init(name: String) { self.name = name }

    public func child(_ name: String) -> XMLElementNode? {
        children.first { $0.name == name }
    }

    public func children(_ name: String) -> [XMLElementNode] {
        children.filter { $0.name == name }
    }

    /// Text of a direct child element, trimmed; nil if missing.
    public func string(_ name: String) -> String? {
        child(name)?.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parse(_ data: Data) throws -> XMLElementNode {
        let delegate = Builder()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse(), let root = delegate.root else {
            throw S3ClientError.invalidResponse("Malformed XML: \(parser.parserError?.localizedDescription ?? "no root element")")
        }
        return root
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var root: XMLElementNode?
        var stack: [XMLElementNode] = []

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let node = XMLElementNode(name: elementName)
            stack.last?.children.append(node)
            if root == nil { root = node }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            stack.removeLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            stack.last?.text += string
        }
    }
}

/// Builds small XML request bodies with correct escaping.
struct XMLWriter {
    private(set) var output = #"<?xml version="1.0" encoding="UTF-8"?>"#

    mutating func open(_ name: String, xmlns: String? = nil) {
        if let xmlns { output += "<\(name) xmlns=\"\(xmlns)\">" } else { output += "<\(name)>" }
    }

    mutating func close(_ name: String) { output += "</\(name)>" }

    mutating func element(_ name: String, _ value: String) {
        output += "<\(name)>\(Self.escape(value))</\(name)>"
    }

    static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    var data: Data { Data(output.utf8) }
}
