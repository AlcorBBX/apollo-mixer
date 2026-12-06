import AudioToolbox
import AVFoundation
import Foundation

/// Всё, что аудиопоток трогает за один цикл. Строится на главном потоке целиком, потом подменяется
/// одним указателем. В аудиопотоке нет выделений памяти, замков и Objective-C кроме renderBlock плагинов.
final class RenderGraph: @unchecked Sendable {
    static let maxFrames = 4096

    /// Буфер на два канала, выделенный один раз.
    final class StereoBuffer: @unchecked Sendable {
        let left = UnsafeMutablePointer<Float>.allocate(capacity: RenderGraph.maxFrames)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: RenderGraph.maxFrames)
        init() {
            left.initialize(repeating: 0, count: RenderGraph.maxFrames)
            right.initialize(repeating: 0, count: RenderGraph.maxFrames)
        }
        deinit {
            left.deallocate()
            right.deallocate()
        }
    }

    /// Один плагин в цепочке.
    ///
    /// Рендер идёт через v2 API (`AudioUnitRender` + колбэк входа на самом юните), а не через
    /// `AUAudioUnit.renderBlock`: мост v3 для части AUv2-плагинов (Antares Auto-Tune и другие на JUCE)
    /// не вызывает pull-блок входа, и плагин обрабатывает мусор — тишина или упор в 0 dBFS.
    final class Stage: @unchecked Sendable {
        let unit: AudioUnit
        let inputChannels: Int
        let outputChannels: Int
        /// Откуда плагин тянет вход: указатели выставляются перед вызовом render.
        let source: UnsafeMutablePointer<UnsafeMutablePointer<Float>?>
        let output: UnsafeMutableAudioBufferListPointer
        let scratch = StereoBuffer()
        /// Буферы входа, если плагин просит их у нас (mData == nil): по одному на канал, чтобы
        /// обработка «на месте» не портила соседний канал.
        let inputScratch = StereoBuffer()
        /// Байпас меняется из UI без пересборки графа.
        let bypass: UnsafeMutablePointer<Bool>

        init(unit: AudioUnit, hasInput: Bool, inputChannels: Int, outputChannels: Int, bypass: UnsafeMutablePointer<Bool>) {
            self.unit = unit
            self.inputChannels = inputChannels
            self.outputChannels = outputChannels
            self.bypass = bypass
            let source = UnsafeMutablePointer<UnsafeMutablePointer<Float>?>.allocate(capacity: 2)
            source.initialize(repeating: nil, count: 2)
            self.source = source
            output = AudioBufferList.allocate(maximumBuffers: outputChannels)
            guard hasInput else { return }
            // Колбэк держит юнит, а не граф: при пересборке новый Stage просто переставляет его на себя.
            // Старый граф, если успеет сыграть ещё цикл, потянет вход из буферов нового — они живы.
            var callback = AURenderCallbackStruct(inputProc: { refCon, _, _, _, frames, ioData in
                guard let ioData else { return noErr }
                Unmanaged<Stage>.fromOpaque(refCon).takeUnretainedValue().provideInput(frames: Int(frames), ioData)
                return noErr
            }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        }

        deinit {
            source.deallocate()
            free(output.unsafeMutablePointer)
        }

        fileprivate func provideInput(frames: Int, _ ioData: UnsafeMutablePointer<AudioBufferList>) {
            let list = UnsafeMutableAudioBufferListPointer(ioData)
            let count = min(frames, RenderGraph.maxFrames)
            for index in 0..<list.count {
                if list[index].mData == nil {
                    list[index].mData = UnsafeMutableRawPointer(index == 0 ? inputScratch.left : inputScratch.right)
                }
                let target = list[index].mData!.assumingMemoryBound(to: Float.self)
                if let from = source[min(index, 1)] {
                    target.update(from: from, count: count)
                } else {
                    target.update(repeating: 0, count: count)
                }
                list[index].mDataByteSize = UInt32(count * MemoryLayout<Float>.size)
            }
        }

        /// Один вызов плагина: вход берётся из `source`, выход — в `output`.
        func render(_ timestamp: UnsafePointer<AudioTimeStamp>, frames: Int) -> OSStatus {
            var flags = AudioUnitRenderActionFlags()
            return AudioUnitRender(unit, &flags, timestamp, 0, UInt32(frames), output.unsafeMutablePointer)
        }
    }

    /// Цепочка: каналы устройства на входе → плагины → каналы устройства на выходе.
    final class Chain: @unchecked Sendable {
        let inputs: [Int]
        let outputs: [Int]
        let stages: [Stage]
        let work = StereoBuffer()
        let gain: Float
        /// Пики для UI: [вход, выход], пишет аудиопоток, читает таймер.
        let peaks = UnsafeMutablePointer<Float>.allocate(capacity: 2)

        init(inputs: [Int], outputs: [Int], stages: [Stage], gain: Float) {
            self.inputs = inputs
            self.outputs = outputs
            self.stages = stages
            self.gain = gain
            peaks.initialize(repeating: 0, count: 2)
        }

        deinit { peaks.deallocate() }
    }

    let chains: [Chain]

    init(chains: [Chain]) {
        self.chains = chains
    }

    /// Один цикл. `input` — все каналы входа устройства, `output` — все каналы выхода (уже обнулены).
    func process(input: UnsafeMutableAudioBufferListPointer, inputValid: Bool, output: UnsafeMutableAudioBufferListPointer, frames: Int, timestamp: UnsafePointer<AudioTimeStamp>) {
        let bytes = frames * MemoryLayout<Float>.size
        for chain in chains {
            let left = chain.work.left
            let right = chain.work.right
            // Вход: моно дублируется в оба канала.
            if inputValid, let first = chain.inputs.first, first < input.count, let data = input[first].mData {
                left.update(from: data.assumingMemoryBound(to: Float.self), count: frames)
                if chain.inputs.count > 1, chain.inputs[1] < input.count, let second = input[chain.inputs[1]].mData {
                    right.update(from: second.assumingMemoryBound(to: Float.self), count: frames)
                } else {
                    right.update(from: left, count: frames)
                }
            } else {
                left.update(repeating: 0, count: frames)
                right.update(repeating: 0, count: frames)
            }
            chain.peaks[0] = max(chain.peaks[0], Self.peak(left, frames))

            for stage in chain.stages where !stage.bypass.pointee {
                stage.source[0] = left
                stage.source[1] = stage.inputChannels > 1 ? right : left
                for index in 0..<stage.outputChannels {
                    stage.output[index].mNumberChannels = 1
                    stage.output[index].mDataByteSize = UInt32(bytes)
                    stage.output[index].mData = UnsafeMutableRawPointer(index == 0 ? stage.scratch.left : stage.scratch.right)
                }
                let status = stage.render(timestamp, frames: frames)
                guard status == noErr else { continue } // плагин не отработал — сигнал идёт мимо него
                if let out = stage.output[0].mData {
                    left.update(from: out.assumingMemoryBound(to: Float.self), count: frames)
                }
                if stage.outputChannels > 1, let out = stage.output[1].mData {
                    right.update(from: out.assumingMemoryBound(to: Float.self), count: frames)
                } else {
                    right.update(from: left, count: frames)
                }
            }

            if chain.gain != 1 {
                for i in 0..<frames {
                    left[i] *= chain.gain
                    right[i] *= chain.gain
                }
            }
            chain.peaks[1] = max(chain.peaks[1], max(Self.peak(left, frames), Self.peak(right, frames)))

            for (position, channel) in chain.outputs.enumerated() where channel < output.count {
                guard let data = output[channel].mData else { continue }
                let target = data.assumingMemoryBound(to: Float.self)
                let source = position == 0 ? left : right
                for i in 0..<frames { target[i] += source[i] }
            }
        }
    }

    static func peak(_ buffer: UnsafeMutablePointer<Float>, _ frames: Int) -> Float {
        var value: Float = 0
        for i in 0..<frames { value = max(value, abs(buffer[i])) }
        return value
    }
}

/// Ввод-вывод через AUHAL на одно устройство: колбэк входа забирает все каналы,
/// колбэк выхода прогоняет граф и пишет только в каналы цепочек (остальные — тишина,
/// HAL смешивает нас с другими программами).
final class HALIO: @unchecked Sendable {
    private var unit: AudioUnit?
    let device: AudioDeviceInfo
    private let inputList: UnsafeMutableAudioBufferListPointer
    private let inputStorage: [UnsafeMutablePointer<Float>]
    private var inputValid = false
    /// Текущий граф: аудиопоток читает указатель, главный поток подменяет.
    nonisolated(unsafe) private var graphPointer: UnsafeMutableRawPointer?
    /// Старые графы держатся, пока аудиопоток мог ещё их читать.
    private var retired: [(RenderGraph, Date)] = []
    private var current: RenderGraph?

    /// Нагрузка: доля времени цикла, ушедшая на обработку (0…1). Пишет аудиопоток.
    nonisolated(unsafe) var load: Double = 0
    nonisolated(unsafe) var overloads = 0
    nonisolated(unsafe) var lastFrames = 0

    init(device: AudioDeviceInfo) {
        self.device = device
        let count = device.inputChannels.count
        inputList = AudioBufferList.allocate(maximumBuffers: count)
        inputStorage = (0..<count).map { _ in
            let buffer = UnsafeMutablePointer<Float>.allocate(capacity: RenderGraph.maxFrames)
            buffer.initialize(repeating: 0, count: RenderGraph.maxFrames)
            return buffer
        }
    }

    deinit {
        stop()
        inputStorage.forEach { $0.deallocate() }
        free(inputList.unsafeMutablePointer)
    }

    func setGraph(_ graph: RenderGraph?) {
        if let current { retired.append((current, Date())) }
        current = graph
        let pointer = graph.map { Unmanaged.passUnretained($0).toOpaque() }
        graphPointer = pointer
        // Через 2 секунды старый граф точно никто не читает.
        retired.removeAll { Date().timeIntervalSince($0.1) > 2 }
    }

    func start(bufferFrames: Int) throws {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw HostError("Нет AUHAL") }
        var unit: AudioUnit?
        try check(AudioComponentInstanceNew(component, &unit), "AUHAL")
        guard let unit else { throw HostError("AUHAL не создан") }
        self.unit = unit

        var one: UInt32 = 1
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4), "вход")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, 4), "выход")
        var deviceID = device.id
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &deviceID, UInt32(MemoryLayout<AudioObjectID>.size)), "устройство")
        AudioDevices.setBufferFrames(device.id, bufferFrames)

        var inputFormat = Self.format(rate: device.sampleRate, channels: device.inputChannels.count)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &inputFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "формат входа")
        var outputFormat = Self.format(rate: device.sampleRate, channels: device.outputChannels.count)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &outputFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "формат выхода")
        var maxFrames = UInt32(RenderGraph.maxFrames)
        AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, 4)

        let context = Unmanaged.passUnretained(self).toOpaque()
        var inputCallback = AURenderCallbackStruct(inputProc: { refCon, flags, timestamp, bus, frames, _ in
            Unmanaged<HALIO>.fromOpaque(refCon).takeUnretainedValue().captureInput(flags, timestamp, bus, frames)
        }, inputProcRefCon: context)
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &inputCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "колбэк входа")
        var renderCallback = AURenderCallbackStruct(inputProc: { refCon, _, timestamp, _, frames, ioData in
            Unmanaged<HALIO>.fromOpaque(refCon).takeUnretainedValue().renderOutput(timestamp, frames, ioData)
        }, inputProcRefCon: context)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &renderCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "колбэк выхода")

        try check(AudioUnitInitialize(unit), "инициализация")
        try check(AudioOutputUnitStart(unit), "запуск")
    }

    func stop() {
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
    }

    // MARK: - Аудиопоток

    private func captureInput(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ timestamp: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard let unit, Int(frames) <= RenderGraph.maxFrames else { return noErr }
        let bytes = UInt32(Int(frames) * MemoryLayout<Float>.size)
        for index in 0..<inputStorage.count {
            inputList[index].mNumberChannels = 1
            inputList[index].mDataByteSize = bytes
            inputList[index].mData = UnsafeMutableRawPointer(inputStorage[index])
        }
        let status = AudioUnitRender(unit, flags, timestamp, 1, frames, inputList.unsafeMutablePointer)
        inputValid = status == noErr
        return noErr
    }

    private func renderOutput(_ timestamp: UnsafePointer<AudioTimeStamp>, _ frames: UInt32, _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let ioData else { return noErr }
        let start = mach_absolute_time()
        let output = UnsafeMutableAudioBufferListPointer(ioData)
        for buffer in output {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        let count = Int(frames)
        guard count <= RenderGraph.maxFrames, let pointer = graphPointer else { return noErr }
        let graph = Unmanaged<RenderGraph>.fromOpaque(pointer).takeUnretainedValue()
        graph.process(input: inputList, inputValid: inputValid, output: output, frames: count, timestamp: timestamp)
        inputValid = false

        // Нагрузка цикла: время обработки / длительность буфера.
        let elapsed = Double(mach_absolute_time() - start) * Self.ticksToSeconds
        let budget = Double(count) / max(device.sampleRate, 1)
        let ratio = elapsed / budget
        load = load * 0.9 + ratio * 0.1
        if ratio > 0.9 { overloads &+= 1 }
        lastFrames = count
        return noErr
    }

    nonisolated(unsafe) static let ticksToSeconds: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1_000_000_000
    }()

    static func format(rate: Double, channels: Int) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0
        )
    }

    private func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw HostError("\(what): OSStatus \(status)") }
    }
}

public struct HostError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}
