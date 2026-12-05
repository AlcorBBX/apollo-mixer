# Apollo Mixer: архитектура

## ИИ-управление (MCP)

- Сервер MCP встроен в приложение: Streamable HTTP, `http://127.0.0.1:17410/mcp`, только localhost; запросы с чужим `Origin` получают 403.
- Для клиентов, которые умеют только stdio (Claude Desktop), есть мост `Contents/MacOS/apollo-mcp` внутри .app (`--port N`).
- Подключение:
  - Claude Code: `claude mcp add --transport http --scope user apollo-mixer http://127.0.0.1:17410/mcp`
  - Claude Desktop: в `mcpServers` добавить `"apollo-mixer": {"command": ".../ApolloMixer.app/Contents/MacOS/apollo-mcp"}`.
  Обе строки можно скопировать в Настройки → ИИ.
- Инструменты: `get_mixer_state`, `get_meters`, `set_preamp`, `set_channel` (с посылами), `set_monitor`, `set_aux`,
  `list_plugins`, `get_inserts`, `load_plugin`, `unload_plugin`, `set_plugin`, `set_setting`, `get_property`, `set_property`.
- Каждая запись ИИ идёт через `AgentControl`:
  - Плашка «… управляет микшером» показывает последнее действие, фиолетовая рамка вокруг окна, подсветка затронутой полосы.
  - Журнал хранит до 500 действий, с отказами и ошибками.
  - «Забрать управление» (⌘Esc): ИИ только читает, пока не нажать «Вернуть ИИ» (⇧⌘R).
- Подтверждение человеком в окне приложения нужно для:
  - включения 48V;
  - смены SampleRate или ClockSource;
  - подъёма мониторов больше чем на 10 dB выше −30 dB.

  Без ответа за 60 секунд запрос отклоняется.
- Плагин без лицензии и без идущего демо ИИ не ставит: демо включает только человек.

## Обновления

- `scripts/bundle.sh` пишет в Info.plist `ApolloSourceRoot` и `ApolloBuildDate` (начало сборки), версию из `VERSION`, номер сборки `yyyyMMddHHmm`.
- `LocalSourceUpdater` раз в 15 секунд ищет файлы новее сборки в `Sources`, `Package.swift`, `Package.resolved`, `scripts/bundle.sh` и `VERSION`.
- «Обновить» собирает release в `build/.staging`. «Перезапустить» запускает заменщик: он ждёт выхода приложения, меняет бандл и открывает новый.
  Открытый sheet отменяет `terminate`, поэтому листы закрываются, а через 2 секунды есть страховочный `exit(0)`.
- GitHub Releases подключается как ещё одна реализация `UpdateSource`: скачать и проверить .app, вернуть путь, дальше та же замена.

## Каталог плагинов

- UAD берётся из Engine: `get /plugins?recursive=1&propfilter=…`. Это 219 плагинов, у каждого флаги Unison и лицензия.
- AU берутся из `AVAudioUnitComponentManager` (системные конвертеры и выходы исключены). VST3, VST и CLAP ищутся в `/Library/Audio/Plug-Ins` и `~/Library/Audio/Plug-Ins` рекурсивно.
  UAD раскладывает свои VST-обёртки по подпапкам, поэтому VST получилось 440.
- В слоты Apollo ставятся только UAD. Сторонние AU работают в CPU-цепочках (см. «Сторонние плагины на CPU» ниже).

## Окно плагина

- Открывается кликом по имени плагина в слоте или по надписи Unison. Правый клик даёт «Открыть / Заменить / Убрать». ИИ открывает его инструментом `open_plugin_window`.
- Окно по пути слота: `WindowGroup(id: "plugin", for: String.self)`. Для одного слота открывается одно окно.
- Что внутри:
  - параметры, сгруппированные по общему началу имени («EQ 1 Gain/Freq/Res» → группа EQ 1);
  - плавные параметры — ручки, ⌥ для точной подстройки;
  - параметры с двумя вариантами — переключатель, с тремя и больше — меню;
  - фильтр, если параметров больше 12.
- Родной интерфейс UAD рисует только Console, поэтому здесь показаны параметры так, как их отдаёт Engine.
- Жест ручки шлёт `SetTouch true`, затем значения, затем `SetTouch false`. Все записи из UI идут через одну очередь в `MixerState`, чтобы порядок не перемешивался.

## Производительность каталога

- Строка поиска считается один раз при создании записи (`PluginEntry.searchKey`), счётчики по форматам — при сканировании.
- Результат поиска хранится в состоянии окна и пересчитывается через 120 мс после последней буквы, а не при каждой перерисовке.
- Engine в покое шлёт только метры (~170 сообщений/с). При подписке он разом присылает ~15 тыс. свойств: это разовая нагрузка на старте.

## Сторонние плагины на CPU (AU-хост)

Apollo DSP исполняет только UAD, поэтому сторонние плагины работают на процессоре Mac:

```
вход Apollo (ANALOG 1…) → AUHAL input → цепочка AU → AUHAL output → VIRTUAL n/n+1 → полоса VIRTUAL в микшере
```

- `Host/AudioDevices.swift` — устройство «Universal Audio Thunderbolt»: 16 входов, 10 выходов (VIRTUAL 1–4 = выходы 4–7).
- `Host/RenderGraph.swift` — `HALIO` (AUHAL на Apollo, вход и выход одним юнитом) и `RenderGraph`: input callback
  снимает вход в заранее выделенные буферы, render callback прогоняет цепочки (`AUAudioUnit.renderBlock`) и
  складывает результат в выходные каналы цепочки. Граф меняется атомарной подменой указателя, старый живёт 2 с.
  Обход — флаг, который читает аудиопоток, граф не пересобирается.
- `Host/AudioHost.swift` — модель (`HostSettings` → `~/Library/Application Support/ApolloMixer/host.json`),
  загрузка AU (`AVAudioUnit.instantiate`, формат стерео → моно→стерео → моно), `fullState` плагинов, метры, загрузка CPU.
- При создании цепочки полоса VIRTUAL-пары в Engine становится стерео (`inputs/12/Stereo`).
  Сухой сигнал входа в микшере остаётся — «ГЛУШИТЬ ВХОД» глушит полосу входа (на поток драйвера это не влияет).
- Окна плагинов: AUv3 view controller → AUv2 Cocoa UI → `AUGenericView`.
- Нужен доступ к микрофону (TCC). Приложение подписано ad-hoc, поэтому после пересборки macOS может спросить снова;
  стабильный самоподписанный сертификат это убирает.
- Задержка цепочки: буфер (по умолчанию 64) ×2 + задержки драйвера + задержка плагинов; при 48 кГц/64 ≈ 5 мс.
- Не поддерживаются пока плагины только в VST3/CLAP (из найденных — Sonnox VoxD Thicken/Widen).

MCP: `get_cpu_chains`, `create_cpu_chain`, `remove_cpu_chain`, `set_cpu_chain`, `list_cpu_plugins`, `add_cpu_plugin`,
`remove_cpu_plugin`, `get_cpu_plugin`, `set_cpu_plugin` (параметры через `AUParameterTree`), `open_cpu_plugin_window`.
