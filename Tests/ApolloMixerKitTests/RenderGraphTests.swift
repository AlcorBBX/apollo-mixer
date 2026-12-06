@testable import ApolloMixerKit
import AVFoundation
import AudioToolbox
import Foundation
import Testing

/// Прогоняет синус через цепочку из одного плагина так же, как аудиопоток хоста, и возвращает пики
/// второй половины прогона: [вход, левый выход, правый выход].
@MainActor
private func renderSine(through codes: [UInt32]) async throws -> [Float]? {
    let description = AudioComponentDescription(componentType: codes[0], componentSubType: codes[1], componentManufacturer: codes[2], componentFlags: 0, componentFlagsMask: 0)
    var lookup = description
    guard AudioComponentFindNext(nil, &lookup) != nil else { return nil }
    let unit = try await AVAudioUnit.instantiate(with: description, options: [])
    let au = unit.auAudioUnit
    try AudioHost.configure(au, sampleRate: 48000)
    let bypass = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
    bypass.initialize(to: false)
    defer { bypass.deallocate() }
    let inputChannels = au.inputBusses.count > 0 ? Int(au.inputBusses[0].format.channelCount) : 0
    let stage = RenderGraph.Stage(unit: unit.audioUnit, hasInput: inputChannels > 0, inputChannels: max(1, inputChannels), outputChannels: min(2, Int(au.outputBusses[0].format.channelCount)), bypass: bypass)
    let chain = RenderGraph.Chain(inputs: [0], outputs: [0, 1], stages: [stage], gain: 1)
    let graph = RenderGraph(chains: [chain])

    let frames = 64
    let input = AudioBufferList.allocate(maximumBuffers: 1)
    let output = AudioBufferList.allocate(maximumBuffers: 2)
    let source = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let left = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let right = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer {
        free(input.unsafeMutablePointer); free(output.unsafeMutablePointer)
        source.deallocate(); left.deallocate(); right.deallocate()
    }
    input[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: source)
    var timestamp = AudioTimeStamp()
    timestamp.mFlags = .sampleTimeValid
    var phase = 0.0
    var peaks: [Float] = [0, 0, 0]
    let cycles = 48000 * 2 / frames
    for cycle in 0..<cycles {
        for i in 0..<frames {
            source[i] = Float(0.06 * sin(phase))
            phase += 2 * .pi * 220 / 48000
        }
        left.update(repeating: 0, count: frames)
        right.update(repeating: 0, count: frames)
        output[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: left)
        output[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: right)
        timestamp.mSampleTime = Double(cycle * frames)
        graph.process(input: input, inputValid: true, output: output, frames: frames, timestamp: &timestamp)
        guard cycle > cycles / 2 else { continue }
        peaks[0] = max(peaks[0], RenderGraph.peak(source, frames))
        peaks[1] = max(peaks[1], RenderGraph.peak(left, frames))
        peaks[2] = max(peaks[2], RenderGraph.peak(right, frames))
    }
    _ = unit
    return peaks
}

@MainActor @Test func appleEffectPassesSignalThroughChain() async throws {
    // AUDelay с настройками по умолчанию: сухой + эхо, сигнал на выходе есть и не клипует.
    let peaks = try #require(try await renderSine(through: [0x6175_6678, 0x6465_6C79, 0x6170_706C]))
    #expect(peaks[1] > 0.01 && peaks[1] < 0.5)
    #expect(peaks[2] > 0.01 && peaks[2] < 0.5)
}

/// Auto-Tune (AUv2 на JUCE) через мост v3 не тянул вход: на выходе была тишина в стерео и 0 dBFS в моно.
/// Тест идёт, только если плагин установлен.
@MainActor @Test func autoTunePullsInputThroughChain() async throws {
    guard let peaks = try await renderSine(through: [1_635_083_896, 1_096_048_995, 1_097_757_810]) else { return }
    #expect(peaks[1] > 0.02 && peaks[1] < 0.5, "левый выход \(peaks[1])")
    #expect(peaks[2] > 0.02 && peaks[2] < 0.5, "правый выход \(peaks[2])")
}
