import Foundation

/// A `multipart/form-data` body: text fields and files, in the order they were added (the clones
/// API takes `display_name`, `icon` and `_method` this way).
nonisolated struct MultipartForm: Equatable, Sendable {
    struct Field: Equatable, Sendable {
        let name: String
        let value: String
    }

    struct File: Equatable, Sendable {
        let name: String
        let filename: String
        let contentType: String
        let data: Data
    }

    private(set) var fields: [Field] = []
    private(set) var files: [File] = []

    var isEmpty: Bool { fields.isEmpty && files.isEmpty }

    mutating func append(_ name: String, _ value: String) {
        fields.append(Field(name: name, value: value))
    }

    mutating func append(file data: Data, name: String, filename: String, contentType: String) {
        files.append(File(name: name, filename: filename, contentType: contentType, data: data))
    }

    /// The `Content-Type` header value for a body built with `boundary`.
    static func contentType(boundary: String) -> String {
        "multipart/form-data; boundary=\(boundary)"
    }

    /// A boundary no field value is likely to contain.
    static func makeBoundary() -> String {
        "ruappstore-\(UUID().uuidString)"
    }

    /// The encoded body: fields first, then files, CRLF line endings.
    func body(boundary: String) -> Data {
        var body = Data()
        func line(_ text: String = "") {
            body.append(Data("\(text)\r\n".utf8))
        }
        for field in fields {
            line("--\(boundary)")
            line("Content-Disposition: form-data; name=\"\(Self.quoted(field.name))\"")
            line()
            line(field.value)
        }
        for file in files {
            line("--\(boundary)")
            line("Content-Disposition: form-data; name=\"\(Self.quoted(file.name))\"; filename=\"\(Self.quoted(file.filename))\"")
            line("Content-Type: \(file.contentType)")
            line()
            body.append(file.data)
            line()
        }
        line("--\(boundary)--")
        return body
    }

    /// A parameter value inside double quotes: no quote, no line break (RFC 7578 §2 percent-encodes them).
    private static func quoted(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\"", with: "%22")
            .replacingOccurrences(of: "\r", with: "%0D")
            .replacingOccurrences(of: "\n", with: "%0A")
    }
}
