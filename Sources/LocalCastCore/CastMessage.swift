import Foundation

/// The single protobuf message a Cast v2 channel carries (`CastMessage` in Chromium's
/// cast_channel.proto). Encoded by hand so the project needs no protobuf library.
public struct CastMessage: Equatable {
    public enum PayloadType: UInt64 {
        case string = 0
        case binary = 1
    }

    public var sourceId: String
    public var destinationId: String
    public var namespace: String
    public var payloadType: PayloadType
    public var payloadUTF8: String?
    public var payloadBinary: Data?

    public init(sourceId: String, destinationId: String, namespace: String, payloadUTF8: String) {
        self.sourceId = sourceId
        self.destinationId = destinationId
        self.namespace = namespace
        self.payloadType = .string
        self.payloadUTF8 = payloadUTF8
        self.payloadBinary = nil
    }

    public init(sourceId: String, destinationId: String, namespace: String, payloadBinary: Data) {
        self.sourceId = sourceId
        self.destinationId = destinationId
        self.namespace = namespace
        self.payloadType = .binary
        self.payloadUTF8 = nil
        self.payloadBinary = payloadBinary
    }

    /// The payload parsed as a JSON object, when it is one.
    public var json: [String: Any]? {
        guard payloadType == .string, let data = payloadUTF8?.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The `type` field of a JSON payload, such as "RECEIVER_STATUS".
    public var jsonType: String? { json?["type"] as? String }

    // MARK: Wire format

    public func serialized() -> Data {
        var writer = ProtoWriter()
        writer.varint(field: 1, 0) // protocol_version = CASTV2_1_0
        writer.string(field: 2, sourceId)
        writer.string(field: 3, destinationId)
        writer.string(field: 4, namespace)
        writer.varint(field: 5, payloadType.rawValue)
        if let payloadUTF8 { writer.string(field: 6, payloadUTF8) }
        if let payloadBinary { writer.bytes(field: 7, payloadBinary) }
        return writer.data
    }

    public init(serialized data: Data) throws {
        var reader = ProtoReader(data)
        var source: String?
        var destination: String?
        var namespace: String?
        var type: UInt64 = 0
        var utf8: String?
        var binary: Data?

        while !reader.isAtEnd {
            let key = try reader.varint()
            switch (key >> 3, key & 7) {
            case (1, 0): _ = try reader.varint()
            case (2, 2): source = try reader.string()
            case (3, 2): destination = try reader.string()
            case (4, 2): namespace = try reader.string()
            case (5, 0): type = try reader.varint()
            case (6, 2): utf8 = try reader.string()
            case (7, 2): binary = try reader.bytes()
            default: try reader.skip(wireType: key & 7)
            }
        }

        guard let source, let destination, let namespace else {
            throw CastError.malformed("a message is missing its source, destination or namespace")
        }
        guard let payloadType = PayloadType(rawValue: type) else {
            throw CastError.malformed("unknown payload type \(type)")
        }
        self.sourceId = source
        self.destinationId = destination
        self.namespace = namespace
        self.payloadType = payloadType
        self.payloadUTF8 = utf8
        self.payloadBinary = binary
    }
}

/// Each message travels as a 4-byte big-endian length followed by the protobuf bytes.
public enum CastFraming {
    /// Cast receivers drop anything larger than this.
    public static let maxMessageSize = 64 * 1024

    public static func frame(_ message: CastMessage) -> Data {
        let body = message.serialized()
        let n = UInt32(body.count)
        var out = Data([UInt8(n >> 24 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)])
        out.append(body)
        return out
    }

    /// Removes every complete frame from the front of `buffer` and returns its messages.
    /// A partial frame stays in the buffer until the rest arrives.
    public static func extractFrames(from buffer: inout Data) throws -> [CastMessage] {
        let bytes = [UInt8](buffer)
        var offset = 0
        var messages: [CastMessage] = []
        while bytes.count - offset >= 4 {
            let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16
                | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            guard length <= maxMessageSize else {
                throw CastError.malformed("a \(length)-byte frame is larger than Cast allows")
            }
            guard bytes.count - offset - 4 >= length else { break }
            messages.append(try CastMessage(serialized: Data(bytes[(offset + 4)..<(offset + 4 + length)])))
            offset += 4 + length
        }
        if offset > 0 { buffer = Data(bytes[offset...]) }
        return messages
    }
}

// MARK: - Minimal protobuf

struct ProtoWriter {
    var data = Data()

    mutating func rawVarint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8(v & 0x7f) | 0x80)
            v >>= 7
        }
        data.append(UInt8(v))
    }

    mutating func varint(field: UInt64, _ value: UInt64) {
        rawVarint(field << 3 | 0)
        rawVarint(value)
    }

    mutating func bytes(field: UInt64, _ value: Data) {
        rawVarint(field << 3 | 2)
        rawVarint(UInt64(value.count))
        data.append(value)
    }

    mutating func string(field: UInt64, _ value: String) {
        bytes(field: field, Data(value.utf8))
    }
}

struct ProtoReader {
    private let buffer: [UInt8]
    private var index = 0

    init(_ data: Data) { buffer = [UInt8](data) }

    var isAtEnd: Bool { index >= buffer.count }

    mutating func varint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while shift < 64 {
            guard index < buffer.count else { throw CastError.malformed("truncated varint") }
            let byte = buffer[index]
            index += 1
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
        throw CastError.malformed("varint longer than 64 bits")
    }

    mutating func bytes() throws -> Data {
        let length = try varint()
        guard length <= UInt64(buffer.count - index) else { throw CastError.malformed("field runs past the end") }
        let end = index + Int(length)
        defer { index = end }
        return Data(buffer[index..<end])
    }

    mutating func string() throws -> String {
        guard let text = String(data: try bytes(), encoding: .utf8) else { throw CastError.malformed("string isn't UTF-8") }
        return text
    }

    mutating func skip(wireType: UInt64) throws {
        switch wireType {
        case 0: _ = try varint()
        case 1: try advance(8)
        case 2: _ = try bytes()
        case 5: try advance(4)
        default: throw CastError.malformed("unsupported wire type \(wireType)")
        }
    }

    private mutating func advance(_ count: Int) throws {
        guard buffer.count - index >= count else { throw CastError.malformed("field runs past the end") }
        index += count
    }
}
