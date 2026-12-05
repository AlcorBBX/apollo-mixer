import Foundation

/// Собирает TCP-фрагменты в сообщения, разделённые байтом 0x00.
public struct FrameBuffer: Sendable {
    private var storage = Data()

    public init() {}

    /// Возвращает все завершённые кадры. Хвост без NUL остаётся в буфере.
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
