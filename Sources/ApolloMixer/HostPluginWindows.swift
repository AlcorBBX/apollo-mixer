@preconcurrency import AVFoundation
import AppKit
import ApolloMixerKit
import AudioToolbox
import AudioToolbox.AUCocoaUIView
import CoreAudioKit
import SwiftUI

/// Native windows of third-party plugins. Order: AUv3 view controller → Cocoa UI from AUv2 →
/// the standard parameters window from macOS (AUGenericView) if the plugin has no UI of its own.
/// VST3 and CLAP plugins draw into a view of ours (`BundleEditorView`); without their own UI — a list of parameters.
@MainActor
final class HostPluginWindows: NSObject, NSWindowDelegate {
    static let shared = HostPluginWindows()

    private var windows: [UUID: NSWindow] = [:]
    private weak var host: AudioHost?
    /// Windows waiting for their plugin to load.
    private var opening: Set<UUID> = []

    func open(_ pluginID: UUID, host: AudioHost) {
        self.host = host
        if let window = windows[pluginID] {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        host.onPluginRemoved = { [weak self] in self?.close($0) }
        guard opening.insert(pluginID).inserted else { return }
        Task {
            // A bypassed plugin or one of a switched-off chain isn't loaded yet.
            let plugin = await host.load(pluginID)
            opening.remove(pluginID)
            guard let plugin, let info = host.plugin(pluginID) else {
                NSSound.beep()
                return
            }
            open(plugin, info: info, id: pluginID)
        }
    }

    private func open(_ plugin: any HostedPlugin, info: (chain: HostChainConfig, slot: HostPluginSlot), id pluginID: UUID) {
        let title = "\(info.slot.name) — \(info.chain.name)"
        if let bundle = plugin as? BundlePlugin {
            open(bundle, title: title, id: pluginID)
            return
        }
        guard let unit = (plugin as? AudioUnitPlugin)?.unit else { return }
        unit.auAudioUnit.requestViewController { [weak self] controller in
            Task { @MainActor in
                guard let self else { return }
                if let controller {
                    self.present(controller.view, controller: controller, title: title, id: pluginID)
                } else if let view = Self.cocoaView(unit.audioUnit) {
                    self.present(view, controller: nil, title: title, id: pluginID)
                } else {
                    let generic = AUGenericView(audioUnit: unit.audioUnit, displayFlags: AUGenericViewDisplayFlags(rawValue: 0b111))
                    generic.showsExpertParameters = true
                    self.present(generic, controller: nil, title: title + String(localized: " (parameters)"), id: pluginID)
                }
            }
        }
    }

    func close(_ pluginID: UUID) {
        windows[pluginID]?.close()
    }

    private func open(_ plugin: BundlePlugin, title: String, id: UUID) {
        let editor = BundleEditorView(plugin: plugin)
        guard let size = editor.open() else {
            let parameters = NSHostingView(rootView: PluginParametersView(parameters: plugin.parameters))
            present(parameters, controller: nil, title: title + String(localized: " (parameters)"), id: id)
            return
        }
        editor.setFrameSize(size)
        present(editor, controller: nil, title: title, id: id, resizable: plugin.editorResizable)
        editor.follow()
    }

    private func present(_ view: NSView, controller: NSViewController?, title: String, id: UUID, resizable: Bool = true) {
        var size = view.frame.size
        if let preferred = controller?.preferredContentSize, preferred.width > 10, preferred.height > 10 { size = preferred }
        if size.width < 50 || size.height < 50 { size = NSSize(width: 640, height: 420) }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: resizable ? [.titled, .closable, .miniaturizable, .resizable] : [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        if let controller {
            window.contentViewController = controller
            window.setContentSize(size)
        } else {
            window.contentView = view
        }
        window.title = title
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.identifier = NSUserInterfaceItemIdentifier(id.uuidString)
        window.center()
        windows[id] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            guard let window = notification.object as? NSWindow, let raw = window.identifier?.rawValue, let id = UUID(uuidString: raw) else { return }
            windows[id] = nil
            (window.contentView as? BundleEditorView)?.close()
            // Whatever was tweaked in the plugin window goes straight to disk.
            host?.captureStates()
        }
    }

    /// While the user drags the window's edge, a VST3/CLAP editor chooses the nearest size it can draw.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard let editor = sender.contentView as? BundleEditorView else { return frameSize }
        let content = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
        let allowed = editor.plugin.constrainEditor(content)
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: allowed)).size
    }

    /// AUv2 interface from `kAudioUnitProperty_CocoaUI`.
    static func cocoaView(_ unit: AudioUnit) -> NSView? {
        var size: UInt32 = 0
        var writable: DarwinBoolean = false
        guard AudioUnitGetPropertyInfo(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, &size, &writable) == noErr, size > 0 else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioUnitCocoaViewInfo>.alignment)
        defer { raw.deallocate() }
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, raw, &size) == noErr else { return nil }
        let info = raw.assumingMemoryBound(to: AudioUnitCocoaViewInfo.self).pointee
        let bundleURL = info.mCocoaAUViewBundleLocation.takeUnretainedValue() as URL
        let className = info.mCocoaAUViewClass.takeUnretainedValue() as String
        guard let bundle = Bundle(url: bundleURL), bundle.load(),
              let type = bundle.classNamed(className) as? NSObject.Type,
              let factory = type.init() as? AUCocoaUIBase else { return nil }
        return factory.uiView(forAudioUnit: unit, with: NSSize(width: 640, height: 420))
    }
}
