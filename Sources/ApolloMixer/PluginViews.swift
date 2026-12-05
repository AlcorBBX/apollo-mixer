import AppKit
import ApolloMixerKit
import SwiftUI

/// Окно «Плагины»: всё, что установлено на компьютере.
struct PluginBrowser: View {
    @Environment(AppModel.self) private var app
    @State private var query = ""
    @State private var format: PluginFormat?
    @State private var usableOnly = false
    @State private var selection: PluginEntry.ID?
    /// Результат поиска хранится, а не считается в body: иначе любая перерисовка окна
    /// заново фильтровала весь каталог.
    @State private var found: [PluginEntry] = []

    private struct SearchKey: Equatable {
        var query: String
        var format: PluginFormat?
        var usableOnly: Bool
        var scan: Date?
    }

    var body: some View {
        let catalog = app.catalog
        let counts = catalog.counts()
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("Формат", selection: $format) {
                    Text("Все").tag(PluginFormat?.none)
                    ForEach(PluginFormat.allCases, id: \.self) { item in
                        Text("\(item.rawValue) \(counts[item] ?? 0)").tag(Optional(item))
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 420)
                Toggle("Только доступные UAD", isOn: $usableOnly)
                    .toggleStyle(.checkbox)
                Spacer()
                if catalog.isScanning {
                    ProgressView().controlSize(.small)
                }
                Button {
                    Task { await app.rescanPlugins() }
                } label: {
                    Label("Пересканировать", systemImage: "arrow.clockwise")
                }
                .disabled(catalog.isScanning)
            }
            .padding(10)

            Table(found, selection: $selection) {
                TableColumn("Плагин") { entry in
                    HStack(spacing: 6) {
                        Text(entry.name)
                        if entry.uad?.unison == true {
                            Text("UNISON").font(.system(size: 8, weight: .bold)).padding(.horizontal, 3)
                                .background(RoundedRectangle(cornerRadius: 2).fill(Theme.accent.opacity(0.3)))
                        }
                    }
                }
                TableColumn("Вендор", value: \.vendor)
                    .width(min: 100, ideal: 150)
                TableColumn("Формат") { entry in
                    Text(entry.format.rawValue)
                        .foregroundStyle(entry.runsOnApolloDSP ? Theme.accent : .secondary)
                }
                .width(56)
                TableColumn("Категория") { entry in
                    Text(entry.category ?? "")
                        .foregroundStyle(.secondary)
                }
                .width(min: 80, ideal: 140)
                TableColumn("Где работает") { entry in
                    if let uad = entry.uad {
                        Text("DSP Apollo · " + uad.licenseText)
                            .foregroundStyle(uad.isUsable ? Color.green : .secondary)
                    } else {
                        Text("CPU · в Apollo не ставится")
                            .foregroundStyle(.secondary)
                    }
                }
                .width(min: 140, ideal: 200)
            }
            .contextMenu(forSelectionType: PluginEntry.ID.self) { ids in
                if let id = ids.first, let entry = catalog.entries.first(where: { $0.id == id }), let path = entry.path {
                    Button("Показать в Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                    }
                }
            }

            HStack {
                Text("Найдено: \(found.count) из \(catalog.entries.count)")
                if let date = catalog.lastScan {
                    Text("· скан \(date.formatted(date: .omitted, time: .shortened))")
                }
                if let error = catalog.lastError {
                    Text("· \(error)").foregroundStyle(Theme.danger)
                }
                Spacer()
                Text("Сторонние плагины пока только в каталоге: на DSP Apollo работают только UAD.")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(8)
        }
        .searchable(text: $query, placement: .toolbar, prompt: "Название, вендор, категория")
        .task(id: SearchKey(query: query, format: format, usableOnly: usableOnly, scan: catalog.lastScan)) {
            // Пока печатают, не фильтруем на каждую букву.
            if !found.isEmpty, !query.isEmpty { try? await Task.sleep(for: .milliseconds(120)) }
            guard !Task.isCancelled else { return }
            found = catalog.search(query, formats: format.map { [$0] }, usableOnly: usableOnly)
        }
        .frame(minWidth: 820, minHeight: 480)
    }
}

/// Поповер выбора UAD-плагина для слота.
struct PluginPicker: View {
    @Environment(AppModel.self) private var app
    let unison: Bool
    let onPick: (PluginEntry) -> Void
    @State private var query = ""
    @State private var showAll = false

    var body: some View {
        let list = app.catalog.search(query, formats: [.uad], usableOnly: !showAll, unisonOnly: unison)
        VStack(alignment: .leading, spacing: 8) {
            TextField(unison ? "Unison-преамп" : "Поиск UAD-плагина", text: $query)
                .textFieldStyle(.roundedBorder)
            Toggle("Показать без лицензии", isOn: $showAll)
                .toggleStyle(.checkbox)
                .font(.caption)
            List(list) { entry in
                let usable = entry.uad?.isUsable == true
                Button {
                    onPick(entry)
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.name)
                        Text([entry.category, entry.uad?.licenseText].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!usable)
                .opacity(usable ? 1 : 0.45)
            }
            .listStyle(.plain)
            if app.catalog.uad.isEmpty {
                Text(app.catalog.isScanning ? "Сканирую…" : "Каталог UAD пуст — нет связи с Engine?")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(width: 300, height: 380)
    }
}

extension AppModel {
    /// Ставит UAD-плагин в слот (или убирает при `nil`) и перечитывает слот, чтобы появились параметры.
    func setPlugin(_ entry: PluginEntry?, at effectPath: String) {
        mixer.set(effectPath + "/EffectName", .string(entry?.uad?.engineName ?? ""))
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            try? await mixer.refresh(effectPath)
        }
    }
}
