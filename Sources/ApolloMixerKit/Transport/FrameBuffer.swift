import Foundation

/// Assembles TCP fragments into messages separated by the 0x00 byte.
public struct FrameBuffer: Sendable {
    private var storage = Data()

    public init() {}

    /// Returns all completed frames. A tail without NUL stays in the buffer.
    public mutating func append(_ chunk: Data) -> [Data] {
        guard !chunk.isEmpty else { return [] }
        storage.append(chunk)
        var frames: [Data] = []
        while let index = storage.firstIndex(of: 0) {
            frames.append(Data(storage[..<index]))
            storage.removeSubrange(...index)
        }
        return frames
    }

    public var remainder: Data { storage }
}
