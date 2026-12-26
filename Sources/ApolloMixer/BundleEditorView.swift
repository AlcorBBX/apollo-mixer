import AppKit
import ApolloMixerKit
import SwiftUI

/// The view a VST3 or CLAP plugin puts its own interface into.
final class BundleEditorView: NSView {
    let plugin: BundlePlugin
    private var timer: Timer?
    private var isOpen = false
    /// The view is in its window with the right size: from now on its size changes are the user's.
    private var following = false

    init(plugin: BundlePlugin) {
        self.plugin = plugin
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Creates the plugin's interface and returns its size; `nil` — the plugin has none.
    func open() -> NSSize? {
        plugin.onEditorResize = { [weak self] size in self?.resizeWindow(to: size) ?? false }
        guard let size = plugin.openEditor(in: Unmanaged.passUnretained(self).toOpaque()) else {
            plugin.onEditorResize = nil
            return nil
        }
        isOpen = true
        return size.width > 10 && size.height > 10 ? size : frame.size
    }

    func follow() {
        following = true
        // Meters and other values that the plugin's processor reports to its interface.
        let timer = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.plugin.idle() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func close() {
        timer?.invalidate()
        timer = nil
        following = false
        guard isOpen else { return }
        isOpen = false
        plugin.closeEditor()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if following, changed { plugin.setEditorSize(newSize) }
    }

    /// The plugin asks for another size: the window's top edge stays in place.
    private func resizeWindow(to size: NSSize) -> Bool {
        guard let window else {
            setFrameSize(size)
            return true
        }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(frame, display: true)
        return true
    }
}

/// Sliders for a VST3 or CLAP plugin without an interface of its own.
struct PluginParametersView: View {
    let parameters: [any HostParameter]
    @State private var values: [Int: Float] = [:]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(parameters.indices, id: \.self) { index in
                    let parameter = parameters[index]
                    let value = values[index] ?? parameter.currentValue
                    HStack {
                        Text(parameter.displayName).frame(width: 180, alignment: .leading).lineLimit(1)
                        Slider(value: Binding(get: { value }, set: { set($0, at: index) }),
                               in: parameter.minValue...max(parameter.maxValue, parameter.minValue + .ulpOfOne))
                            .disabled(!parameter.isWritable)
                        Text(HostToolbox.render(value, parameter)).frame(width: 100, alignment: .trailing).lineLimit(1)
                    }
                    .font(.system(size: 11))
                }
            }
            .padding(12)
        }
        .frame(minWidth: 480, minHeight: 240)
    }

    private func set(_ value: Float, at index: Int) {
        values[index] = value
        parameters[index].apply(value)
    }
}
