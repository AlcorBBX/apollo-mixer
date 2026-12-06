# Apollo Mixer

Нативный микшер для macOS вместо UAD Console для звуковых карт Universal Audio Apollo
(проверялся на Apollo Twin X Gen 2). Говорит с тем же UA Mixer Engine, что и Console, поэтому
работает поверх штатного драйвера и ПО Universal Audio.

> Неофициальный проект. Не связан с Universal Audio, Inc. и не одобрен ею. Universal Audio, UAD,
> Apollo и Unison — товарные знаки их владельцев. Для работы нужно установленное ПО UAD.

## Что умеет

- **Микшер:** преампы (gain, 48V, PAD, Hi-Z, фаза, LC), фейдеры, pan, mute/solo, посылы в AUX и
  наушники, монитор (DIM, MUTE, MONO), стереопары, метры.
- **UAD-плагины:** вставки и Unison, каталог с поиском и лицензиями, окно параметров плагина.
- **Сторонние плагины на CPU:** любые Audio Units в цепочках «вход Apollo → плагины → VIRTUAL».
  Обработанный сигнал приходит в микшер полосой VIRTUAL, у плагинов открываются их родные окна.
  Задержка около 5 мс при буфере 64.
- **ИИ-управление по MCP:** встроенный сервер на `127.0.0.1:17410`, видно, когда ИИ управляет
  микшером, есть журнал, управление можно забрать, опасные действия (48V, частота, резкий подъём
  громкости) подтверждает человек.
- **Обновление из исходников:** приложение замечает изменения в репозитории, пересобирает себя и
  перезапускается.

## Требования

- macOS 14 или новее, Apple Silicon или Intel.
- Установленное ПО UAD (драйвер и UA Mixer Engine) и подключённый Apollo.
- Xcode 16 / Swift 6 для сборки.

## Сборка и запуск

```bash
scripts/bundle.sh release
```

```bash
open build/ApolloMixer.app
```

Когда в CPU-цепочке впервые заработает плагин, macOS спросит доступ к микрофону: он нужен, чтобы
читать входы Apollo. Пока все плагины в байпасе или цепочки пусты, вход закрыт и к микрофону
приложение не обращается. Чтобы вопрос не повторялся после каждой пересборки, см. «Подпись» ниже.

## Подпись

macOS запоминает разрешение на микрофон за *требованием подписи* приложения (designated
requirement). У ad-hoc-подписи оно состоит из хэша самого кода, поэтому каждая пересборка для
системы — новое приложение, и вопрос про микрофон приходит снова. `scripts/bundle.sh` выбирает
подпись так:

1. **`DEVELOPER_ID`** задан — подпись Developer ID с hardened runtime (см. ниже).
2. В связке ключей есть сертификат **«Apollo Mixer Local Signing»** (или тот, что в
   `SIGNING_IDENTITY`) — подпись им. Требование подписи привязано к сертификату и не меняется
   между сборками, в том числе при обновлении из самого приложения.
3. Иначе — ad-hoc, как раньше.

Сертификат создаётся один раз и только на этой машине:

```bash
scripts/make-signing-cert.sh
```

Скрипт делает самоподписанный сертификат для подписи кода и кладёт его в связку ключей входа.
Доверять ему в системе не нужно: `security find-identity` покажет `CSSMERR_TP_NOT_TRUSTED`, это
нормально. Если при первой подписи macOS спросит доступ к ключу, введите пароль входа и нажмите
«Разрешить всегда». После перехода с ad-hoc на сертификат macOS спросит микрофон ещё один,
последний раз. Не удаляйте и не пересоздавайте сертификат: новый сертификат — новое требование
подписи. Если в списке «Конфиденциальность → Микрофон» висят старые записи, их можно сбросить:

```bash
tccutil reset Microphone local.apollomixer.app
```

Проверить, что подпись стабильна: `codesign -d -r- build/ApolloMixer.app` должен показывать
одинаковую строку `designated => … certificate leaf = H"…"` после любой пересборки.

Другим людям такая сборка не подходит: Gatekeeper её не знает. Для раздачи нужен Developer ID.

### Developer ID и нотаризация (заготовка)

Нужен аккаунт Apple Developer. Если он появится:

```bash
xcrun notarytool store-credentials apollo-notary --apple-id you@example.com --team-id TEAMID
```

```bash
DEVELOPER_ID="Developer ID Application: Имя (TEAMID)" NOTARY_PROFILE=apollo-notary scripts/bundle.sh release
```

С `DEVELOPER_ID` приложение и `apollo-mcp` подписываются с hardened runtime, timestamp и
entitlements из `scripts/ApolloMixer.entitlements` (`audio-input` для входов Apollo и
`disable-library-validation`, чтобы грузить чужие Audio Units в процесс). С `NOTARY_PROFILE`
сборка ещё и уходит на нотаризацию (`notarytool submit --wait`), а билет пришивается
`stapler staple`. Без этих переменных шаги пропускаются.

## Иконка

Исходник — `Resources/AppIcon/make-icon.swift`, он рисует `Resources/AppIcon/AppIcon-1024.png`.
`bundle.sh` делает из PNG `AppIcon.icns`. Перерисовать после правки скрипта:

```bash
swift Resources/AppIcon/make-icon.swift
```

Тесты:

```bash
swift test
```

## Подключение ИИ

Claude Code:

```bash
claude mcp add --transport http --scope user apollo-mixer http://127.0.0.1:17410/mcp
```

Для клиентов только со stdio (Claude Desktop) внутри `.app` лежит мост
`Contents/MacOS/apollo-mcp`. Готовые строки есть в Настройках → ИИ.

## Устройство проекта

| Путь | Что там |
|---|---|
| `Sources/ApolloMixerKit` | Связь с Engine, модель микшера, MCP, каталог плагинов, AU-хост, обновления |
| `Sources/ApolloMixer` | Приложение SwiftUI |
| `Sources/apollo-mcp` | Мост stdio → HTTP для MCP-клиентов |
| `Tests/ApolloMixerKitTests` | Тесты (без железа: Engine подменяется) |
| `scripts/` | Сборка `.app`, сертификат для подписи, entitlements |
| `Resources/AppIcon` | Иконка: скрипт-исходник и PNG |
| `docs/architecture.md` | Как устроено приложение: MCP, обновления, плагины, AU-хост |

## Ограничения

- Плагины только в формате VST3 или CLAP пока не поддерживаются (хост работает с Audio Units).
- Проверено на одном устройстве: Apollo Twin X Gen 2 по Thunderbolt.

## Лицензия

[MIT](LICENSE).
