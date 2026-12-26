# Apollo Mixer

A native macOS mixer that replaces UAD Console for Universal Audio Apollo audio interfaces
(tested on the Apollo Twin X Gen 2). It talks to the same UA Mixer Engine as Console, so it
works on top of the stock driver and Universal Audio software.

> An unofficial project. It is not affiliated with or endorsed by Universal Audio, Inc. Universal
> Audio, UAD, Apollo and Unison are trademarks of their respective owners. The UAD software must
> be installed for the app to work.

![Apollo Mixer main window](docs/images/apollo-mixer.jpg)

## Features

- **Mixer:** preamps (gain, 48V, PAD, Hi-Z, phase, LC), faders, pan, mute/solo, sends to AUX and
  headphones, monitor section (DIM, MUTE, MONO), stereo pairs, meters.
- **UAD plugins:** inserts and Unison, a catalog with search and licenses, a plugin parameter window.
- **Third-party plugins on the CPU:** Audio Units, VST3 and CLAP in chains "Apollo input → plugins → VIRTUAL".
- **Speakers:** the monitor mix can also play (or play only) on another output device, such as the MacBook speakers or a USB or Bluetooth speaker. It is taken from the Apollo's MON L/R inputs through the CPU host; "only speakers" mutes the Apollo monitors. The SPK button on a strip leaves it out of the speakers and keeps it in the monitors and headphones (it borrows AUX 2).
- **MIDI instruments:** a MIDI keyboard connected to the Mac plays an AU instrument (plus effects) on the CPU; the sound arrives on a VIRTUAL strip. No microphone access is needed for that.
- **Recording devices:** a loopback driver adds inputs that Discord, Voice Memos, OBS or Zoom pick like a microphone. "Apollo Mixer Stream" carries the Stream mix (Apollo inputs such as the vocal mic plus CPU and MIDI chains, each with its own level), and every CPU chain can have an input of its own. Installed from Settings → CPU plugins (administrator password).
  The processed signal comes back to the mixer as a VIRTUAL strip, and the plugins open their
  native windows. Latency is about 5 ms at a buffer of 64.
- **AI control over MCP:** a built-in server on `127.0.0.1:17410`. You can see when an AI is
  controlling the mixer, there is an action log, you can take control back, and dangerous actions
  (48V, sample rate, an abrupt monitor volume increase) are confirmed by a human.
- **Self-update from source:** the app notices changes in the repository, rebuilds itself and
  restarts.
- **Localization:** English (base) and Russian. The language follows the system by default; Settings → General lets you force English or Russian (applied after a restart).

## Requirements

- macOS 14 or later, Apple Silicon or Intel.
- UAD software installed (the driver and the UA Mixer Engine) and an Apollo connected.
- Xcode 16 / Swift 6 to build.

## Build and run

```bash
scripts/bundle.sh release
```

```bash
open build/ApolloMixer.app
```

The first time a plugin starts working in a CPU chain, macOS asks for microphone access: it is
needed to read the Apollo inputs. While all plugins are bypassed or the chains are empty, the input
is closed and the app doesn't touch the microphone. To avoid the prompt after every rebuild, see
"Signing" below.

## Signing

macOS remembers the microphone permission against the app's *designated requirement*. For an
ad-hoc signature it consists of the hash of the code itself, so every rebuild is a new app to the
system and the microphone prompt comes back. `scripts/bundle.sh` picks the signature like this:

1. **`DEVELOPER_ID`** is set — a Developer ID signature with the hardened runtime (see below).
2. The keychain has the certificate **"Apollo Mixer Local Signing"** (or the one named in
   `SIGNING_IDENTITY`) — it signs with that. The designated requirement is tied to the certificate
   and doesn't change between builds, including updates from within the app itself.
3. Otherwise — ad-hoc, as before.

The certificate is created once and only on this machine:

```bash
scripts/make-signing-cert.sh
```

The script makes a self-signed code-signing certificate and puts it into the login keychain.
The system doesn't need to trust it: `security find-identity` will show `CSSMERR_TP_NOT_TRUSTED`,
and that's normal. If macOS asks for access to the key on the first signing, enter the login
password and click "Always Allow". After switching from ad-hoc to the certificate, macOS asks for
the microphone one more, final time. Don't delete or recreate the certificate: a new certificate is
a new designated requirement. If there are stale entries in "Privacy → Microphone", you can reset
them:

```bash
tccutil reset Microphone local.apollomixer.app
```

To check that the signature is stable: `codesign -d -r- build/ApolloMixer.app` must show the same
`designated => … certificate leaf = H"…"` line after any rebuild.

Such a build is not suitable for other people: Gatekeeper doesn't know it. A Developer ID is
needed for distribution.

### Developer ID and notarization (a stub)

An Apple Developer account is required. If you get one:

```bash
xcrun notarytool store-credentials apollo-notary --apple-id you@example.com --team-id TEAMID
```

```bash
DEVELOPER_ID="Developer ID Application: Name (TEAMID)" NOTARY_PROFILE=apollo-notary scripts/bundle.sh release
```

With `DEVELOPER_ID`, the app and `apollo-mcp` are signed with the hardened runtime, a timestamp and
the entitlements from `scripts/ApolloMixer.entitlements` (`audio-input` for the Apollo inputs and
`disable-library-validation` to load third-party plugins into the process). With
`NOTARY_PROFILE`, the build is also sent for notarization (`notarytool submit --wait`) and the
ticket is stapled with `stapler staple`. Without these variables the steps are skipped.

## Releases

Releases are automated with [release-please](https://github.com/googleapis/release-please) and
[.github/workflows/release.yml](.github/workflows/release.yml):

1. Commit to `main` with [Conventional Commits](https://www.conventionalcommits.org): `feat:` bumps
   the minor version, `fix:` and `perf:` bump the patch (while the version is below 1.0, a breaking
   change bumps the minor).
2. release-please keeps a "chore(main): release X.Y.Z" pull request open with the new `VERSION` and
   `CHANGELOG.md`.
3. Merging it tags `vX.Y.Z` and creates the GitHub Release; a macOS runner then builds a universal
   app (`UNIVERSAL=1 DISTRIBUTION=1 scripts/bundle.sh release`) and attaches the `.dmg`, the `.zip`
   and `SHA256SUMS.txt`.

To force a version, add a `Release-As: 1.0.0` line to a commit body. To rebuild the files of an
existing release, run the Release workflow by hand with its tag. Without Developer ID secrets the
downloads are ad-hoc signed; the secrets that turn on signing and notarization are listed at the top
of the workflow. Downloaded builds have no source folder, so the in-app source updater is off in them.

## Icon

The source is `Resources/AppIcon/make-icon.swift`, which draws `Resources/AppIcon/AppIcon-1024.png`.
`bundle.sh` turns the PNG into `AppIcon.icns`. To redraw after editing the script:

```bash
swift Resources/AppIcon/make-icon.swift
```

## Tests

```bash
swift test
```

## Localization

UI strings are written in English in the source (`Text("Save")`, `String(localized: "…")`), and the
English text is the localization key. Translations live in `Resources/Localization/<lang>.lproj/`:

| File | What it holds |
|---|---|
| `Localizable.strings` | UI strings: `"English key" = "Translation";` |
| `InfoPlist.strings` | System strings such as the microphone usage description |

`scripts/bundle.sh` copies every `*.lproj` folder into the app's `Contents/Resources`. To add a
language, create `Resources/Localization/<lang>.lproj/` with both files, add the language code to
`CFBundleLocalizations` in `scripts/bundle.sh`, and rebuild. A string with no translation falls back
to the English key. When run with `swift run` (no `.app` bundle) the app is always in English.

Texts that are meant for the AI (MCP tool descriptions, tool errors and the action log) are English
only and aren't localized.

## Connecting an AI

Claude Code:

```bash
claude mcp add --transport http --scope user apollo-mixer http://127.0.0.1:17410/mcp
```

For stdio-only clients (Claude Desktop), the `.app` contains the bridge
`Contents/MacOS/apollo-mcp`. Ready-made config lines are in Settings → AI.

## Project layout

| Path | What's there |
|---|---|
| `Sources/ApolloMixerKit` | Engine connection, the mixer model, MCP, the plugin catalog, the CPU plugin host, updates |
| `Sources/CPluginHost` | VST3 and CLAP behind a C API; the vendored headers are MIT-licensed |
| `Sources/ApolloMixer` | The SwiftUI app |
| `Sources/apollo-mcp` | A stdio → HTTP bridge for MCP clients |
| `Tests/ApolloMixerKitTests` | Tests (no hardware: the Engine is faked) |
| `scripts/` | `.app` build, the signing certificate, entitlements |
| `Resources/AppIcon` | The icon: the source script and the PNG |
| `Resources/Localization` | Translations (`<lang>.lproj`) |
| `docs/architecture.md` | How the app works: MCP, updates, plugins, the CPU plugin host |

## Limitations

- A VST3 file that holds several plugins is listed as one unless it has `moduleinfo.json`.
- Tested on a single device: an Apollo Twin X Gen 2 over Thunderbolt.

## License

[MIT](LICENSE).
