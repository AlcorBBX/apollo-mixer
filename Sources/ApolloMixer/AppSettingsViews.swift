import AppKit
import ApolloMixerKit
import SwiftUI

/// Настройки → ИИ: MCP-сервер и как к нему подключиться.
struct AISettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var portText = ""

    var body: some View {
        let agent = app.mixer.agent
        Form {
            Section {
                Toggle("Разрешить ИИ управлять микшером", isOn: Binding(
                    get: { app.aiEnabled },
                    set: { value in Task { await app.setAIEnabled(value) } }
                ))
                LabeledContent("Сервер") {
                    switch app.server {
                    case .running(let port): Text("работает · 127.0.0.1:\(port)").foregroundStyle(.green)
                    case .stopped: Text("выключен").foregroundStyle(.secondary)
                    case .failed(let reason): Text(reason).foregroundStyle(Theme.danger)
                    }
                }
                HStack {
                    TextField("Порт", text: $portText)
                        .frame(width: 90)
                    Button("Применить") {
                        if let port = UInt16(portText) { Task { await app.applyPort(port) } }
                    }
                    .disabled(UInt16(portText) == nil || UInt16(portText) == app.port)
                }
                LabeledContent("Доступ") {
                    switch agent.access {
                    case .allowed:
                        Button("Забрать управление") { agent.takeBack() }
                    case .paused:
                        Button("Вернуть ИИ") { agent.giveBack() }
                    case .off:
                        Text("выключен")
                    }
                }
            } header: {
                Text("MCP-сервер")
            } footer: {
                Text("Сервер слушает только этот компьютер. 48V, смена частоты/клока и резкий подъём громкости мониторов ИИ делает только после вашего «Разрешить».")
            }

            Section("Claude Code") {
                CopyRow(text: "claude mcp add --transport http --scope user apollo-mixer \(app.endpoint)")
            }

            Section {
                CopyRow(text: desktopConfig, lines: 7)
            } header: {
                Text("Claude Desktop")
            } footer: {
                Text("Добавьте в ~/Library/Application Support/Claude/claude_desktop_config.json в раздел mcpServers и перезапустите Claude. Мост apollo-mcp лежит внутри приложения.")
            }
        }
        .formStyle(.grouped)
        .onAppear { portText = String(app.port) }
    }

    private var desktopConfig: String {
        """
        "apollo-mixer": {
          "command": "\(app.bridgePath)",
          "args": ["--port", "\(app.port)"]
        }
        """
    }
}

struct CopyRow: View {
    let text: String
    var lines = 1
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top) {
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(lines...max(lines, 10))
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(copied ? "Скопировано" : "Копировать") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
        }
    }
}

/// Настройки → Обновления.
struct UpdateSettingsView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let updates = app.updates
        Form {
            Section("Эта сборка") {
                LabeledContent("Версия", value: "\(updates.current.version) (\(updates.current.build))")
                if let date = updates.current.builtAt {
                    LabeledContent("Собрана", value: date.formatted(date: .abbreviated, time: .shortened))
                }
                LabeledContent("Исходники", value: updates.current.sourceRoot?.path ?? "неизвестно")
                LabeledContent("Источник обновлений", value: updates.source.name)
            }
            Section {
                UpdateStatusRow()
            } footer: {
                Text("Приложение раз в 15 секунд сверяет исходники со своей сборкой. «Обновить» собирает release через scripts/bundle.sh, подменяет приложение и перезапускает его. Позже сюда добавится GitHub Releases.")
            }
        }
        .formStyle(.grouped)
    }
}

/// Строка статуса с кнопками — общая для настроек и окна обновления.
struct UpdateStatusRow: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let updates = app.updates
        VStack(alignment: .leading, spacing: 8) {
            switch updates.phase {
            case .idle, .checking:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Проверяю…")
                }
            case .upToDate:
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("Сборка свежая")
                    Spacer()
                    Button("Проверить") { Task { await updates.check() } }
                    Button("Пересобрать всё равно") { Task { await updates.build() } }
                }
            case .available(let offer):
                HStack {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green)
                    Text(offer.title)
                    Spacer()
                    Button("Обновить") { Task { await updates.build() } }
                        .buttonStyle(.borderedProminent)
                }
                Text(offer.details.joined(separator: "\n"))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            case .building:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Собираю release… Приложение работает как обычно.")
                }
            case .ready:
                HStack {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                    Text("Новая сборка готова")
                    Spacer()
                    Button("Перезапустить") { app.installUpdate() }
                        .buttonStyle(.borderedProminent)
                }
            case .failed(let reason):
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(reason).font(.caption)
                    Spacer()
                    Button("Ещё раз") { Task { await updates.check() } }
                }
            }
        }
    }
}

/// Окно обновления из статус-бара: статус и журнал сборки.
struct UpdateView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Обновление Apollo Mixer").font(.headline)
                Spacer()
                Button("Закрыть") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            UpdateStatusRow()
            if !app.updates.buildLog.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(app.updates.buildLog.enumerated()), id: \.offset) { item in
                                Text(item.element)
                                    .font(.system(size: 10, design: .monospaced))
                                    .textSelection(.enabled)
                                    .id(item.offset)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    }
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.35)))
                    .onChange(of: app.updates.buildLog.count) { _, count in
                        proxy.scrollTo(count - 1, anchor: .bottom)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 620, height: app.updates.buildLog.isEmpty ? 200 : 460)
    }
}
