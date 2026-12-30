# Apollo Mixer: architecture

## AI control (MCP)

- The MCP server is built into the app: Streamable HTTP, `http://127.0.0.1:17410/mcp`, localhost only; requests with a foreign `Origin` get a 403.
- For clients that only speak stdio (Claude Desktop), the .app contains the bridge `Contents/MacOS/apollo-mcp` (`--port N`).
- Connecting:
  - Claude Code: `claude mcp add --transport http --scope user apollo-mixer http://127.0.0.1:17410/mcp`
  - Claude Desktop: add `"apollo-mixer": {"command": ".../ApolloMixer.app/Contents/MacOS/apollo-mcp"}` to `mcpServers`.
  Both lines can be copied from Settings → AI.
- Tools: `get_mixer_state`, `get_meters`, `set_preamp`, `set_channel` (with sends), `set_monitor`, `set_aux`,
  `set_talkback`, `set_insert_print`, `get_output_mix`, `set_output_mix`, `set_alt_monitor`,
  `list_plugins`, `get_inserts`, `load_plugin`, `unload_plugin`, `set_plugin`, `set_setting`, `get_property`, `set_property`.
- Every AI write goes through `AgentControl`:
  - The "… is controlling the mixer" banner shows the last action, a purple frame goes around the window, and the affected strip is highlighted.
  - The log keeps up to 500 actions, including refusals and errors.
  - "Take back control" (⌘Esc): the AI only reads until you press "Give back to AI" (⇧⌘R).
- Human confirmation in the app window is required for:
  - turning on 48V;
  - changing SampleRate or ClockSource;
  - raising the monitors by more than 10 dB above −30 dB;
  - raising the sends of an audible cue mix (source CUE) by more than 10 dB above −30 dB;
  - raising ALT TRIM by more than 10 dB.

  With no answer within 60 seconds the request is declined.
- The AI doesn't load a plugin that has no license and no running demo: only a human starts a demo.
- Everything the AI sees (tool descriptions, tool errors, action log entries) is English and isn't localized.

## Localization

- UI strings are English in the source; the English text is the localization key (`Text("Save")`,
  `String(localized: "…")`). Translations live in `Resources/Localization/<lang>.lproj/Localizable.strings`
  (`"English key" = "Translation";`), and `InfoPlist.strings` next to it holds system strings
  such as the microphone usage description.
- `scripts/bundle.sh` copies every `*.lproj` into the app's `Contents/Resources` and lists the languages in
  `CFBundleLocalizations`. `en` is the development region. Without a translation, a string falls back to its English key.
- Rules for new strings:
  - SwiftUI literals (`Text`, `Button`, `Label`, `.help`, `.alert`, `Toggle`, `Picker`, …) are localized automatically;
  - anywhere a plain `String` is expected (alerts, status messages, ternaries, helper parameters), use `String(localized: "…")`;
  - interpolations become format specifiers in the key: `Int` → `%lld`, `String` → `%@`. Wrap other integer types in `Int(...)`;
  - a code comment is always English.
- Strings that stay un-localized on purpose: MCP text (see above), diagnostic labels in `RenderGraph.swift`, file names.

## Insert REC/MON and Talkback

Code: `Sources/ApolloMixerKit/Model/TalkbackAndPrint.swift`.

- REC/MON is the strip property `inputs/N/RecordPreEffects`:
  - `true` — MON: the pre-insert signal goes to the recording, plugins are heard in monitoring only;
  - `false` — REC: inserts are printed to the recording.

  Console writes the same property (visible in a pcap). The Engine has no global property: the global switch (status bar, `set_insert_print channel=all`) writes the mode to all visible strips. For a stereo pair the Engine doesn't link the halves, so both are written. AUX has no such property. A Unison in the preamp slot is always printed.
- Talkback is `/TalkbackOn` at the root, subscribed like the global settings. For the duration of talkback the Engine itself turns on `outputs/4/DimOn` and removes it afterwards.
  - The microphone strip is the input with `IOType=TalkbackMic` (on Twin X, `inputs/20`). It is hidden from the ordinary strips and shown as a separate TALKBACK strip after AUX.
  - The level is this strip's `FaderLevel`. Where talkback goes is set by its sends (HP, LINE 3-4, AUX). CUE 3/4 are hidden.
  - The TALK button: a click shorter than 0.4 s latches, a hold works only while held. The TALK button on the hardware changes the same property.
- Left alone: `/TalkbackInPhysicalCR`, `/TalkbackMicSelect` (0…2), `/devices/0/TalkbackMaster` (−1…100), `inputs/N/TalkbackEnabled`, `Isolate`. Their meaning hasn't been verified, see the research notes.

## Updates

- `scripts/bundle.sh` writes `ApolloSourceRoot` and `ApolloBuildDate` (the build start) into Info.plist, the version from `VERSION`, and the build number `yyyyMMddHHmm`.
- Every 15 seconds `LocalSourceUpdater` looks for files newer than the build in `Sources`, `Driver`, `Package.swift`, `Package.resolved`, `scripts/bundle.sh` and `VERSION`.
- "Update" builds a release into `build/.staging`. "Restart" starts the replacer: it waits for the app to exit, swaps the bundle and opens the new one.
  An open sheet cancels `terminate`, so the sheets are closed, and after 2 seconds there is a fallback `exit(0)`.
- GitHub Releases plugs in as another `UpdateSource` implementation: download and verify the .app, return its path, then the same replacement.

## Plugin catalog

- UAD comes from the Engine: `get /plugins?recursive=1&propfilter=…`. That's 219 plugins, each with Unison and license flags.
- AU comes from `AVAudioUnitComponentManager` (system converters and outputs are excluded). VST3, VST and CLAP are searched recursively in `/Library/Audio/Plug-Ins` and `~/Library/Audio/Plug-Ins`.
  UAD puts its VST wrappers into subfolders, which is why there are 440 VSTs.
- Only UAD goes into the Apollo slots. Third-party AU, VST3 and CLAP plugins run in CPU chains (see "Third-party plugins on the CPU" below).

## Plugin window

- Opened by clicking the plugin name in a slot or the Unison label. A right-click gives "Open window / Replace… / Remove". The AI opens it with the `open_plugin_window` tool.
- The window is keyed by the slot path: `WindowGroup(id: "plugin", for: String.self)`. One window is opened per slot.
- What's inside:
  - parameters grouped by a shared name prefix ("EQ 1 Gain/Freq/Res" → the EQ 1 group);
  - continuous parameters are knobs, ⌥ for fine adjustment;
  - parameters with two options are a switch, with three or more a menu;
  - a filter if there are more than 12 parameters.
- Only Console draws the native UAD interface, so this window shows the parameters as the Engine reports them.
- A knob gesture sends `SetTouch true`, then the values, then `SetTouch false`. All writes from the UI go through a single queue in `MixerState`, so the order doesn't get mixed up.

## Catalog performance

- The search string is computed once when an entry is created (`PluginEntry.searchKey`), the per-format counters during scanning.
- The search result is kept in the window state and recomputed 120 ms after the last keystroke, not on every redraw.
- At rest the Engine sends only meters (~170 messages/s). On subscription it sends ~15k properties at once: a one-off load at startup.
- The Engine can stop pushing meters (seen after four days of uptime): `subscribe` returns only the first value, while properties
  and `MeterPulse` still come and `get` returns fresh levels. After a second without a push `MixerState` polls the shown meters
  by `get …/meters/N?recursive=1` ~15 times a second (a round takes 1–4 ms) until the pushes come back.
- Every meter is observed separately (`MeterState.shownLevel`) in steps of 0.25 dB down to −77 dBFS: a bar is redrawn only when it
  visibly changes. While no window is on screen the bars aren't updated and the polling drops to twice a second.

## Third-party plugins on the CPU (AU, VST3, CLAP)

The Apollo DSP runs only UAD, so third-party plugins run on the Mac's CPU:

```
Apollo input (ANALOG 1…) → AUHAL input → plugin chain → AUHAL output → VIRTUAL n/n+1 → the VIRTUAL strip in the mixer
```

- `Host/AudioDevices.swift` — the "Universal Audio Thunderbolt" device: 16 inputs, 10 outputs (VIRTUAL 1–4 = outputs 4–7).
- `Host/RenderGraph.swift` — `HALIO` (AUHAL on the Apollo, input and output in a single unit) and `RenderGraph`: the input callback
  takes the input into preallocated buffers, the render callback runs the chains (`AudioUnitRender` for AU, `aph_render` for VST3 and CLAP) and
  adds the result to the chain's output channels. The graph is swapped by an atomic pointer exchange, the old one lives for 2 s.
  Bypass is a flag the audio thread reads; the graph isn't rebuilt.
- `Host/AudioHost.swift` — the model (`HostSettings` → `~/Library/Application Support/ApolloMixer/host.json`),
  meters, CPU load.
- `Host/HostedPlugin.swift` — one interface over the formats: `AudioUnitPlugin` (`AVAudioUnit.instantiate`, state is `fullState`)
  and `BundlePlugin` (VST3, CLAP). Layout in all of them: stereo → mono→stereo → mono.
- When a chain is created, the VIRTUAL pair's strip in the Engine becomes stereo (`inputs/12/Stereo`).
  The dry input signal stays in the mixer — "MUTE INPUT" mutes the input strip (it doesn't affect the driver stream).
- Plugin windows: the AUv3 view controller → the AUv2 Cocoa UI → `AUGenericView`. VST3 (`IPlugView`) and CLAP (`gui`) draw into
  `BundleEditorView`; a plugin without a UI gets a list of its parameters.
- The Apollo input is opened only on demand (`AudioHost.needsInput`): the host is on and there is an enabled chain
  with at least one created, non-bypassed plugin. An enabled host without such a chain is in the `.idle` state:
  AUHAL is closed, the microphone isn't touched. When the need disappears, the input is closed
  after `closeDelay` (2 s) so a quick bypass back and forth doesn't poke the device; when it appears, the input opens immediately
  (`updateInput()` after any change to chains and bypass). While the input is closed, VIRTUAL is silent and the dry signal is on the input strip.
- Plugins are created only when they are needed (`AudioHost.isNeeded`): the chain is on and the plugin isn't bypassed. The others are
  loaded by `updateInput()` once that changes, or by `load(_:)` for their window or parameters, and stay loaded after that.
  Creating one blocks the main thread (Addictive Drums 2: 2 s, Auto-Tune Access: 1 s), and some keep timers running there.
- Microphone access (TCC) is needed and is asked for when the input is first opened, not when the host is turned on. TCC remembers the permission against the signing requirement: with the certificate from
  `scripts/make-signing-cert.sh` it is one for all builds, with ad-hoc a new one after every build (README, "Signing").
- Chain latency: the buffer (64 by default) ×2 + driver latencies + plugin latency; at 48 kHz/64 ≈ 5 ms.

### VST3 and CLAP

`Sources/CPluginHost` is a small C++ host behind a C API (`CPluginHost.h`). Only the plugin API headers are vendored
(`vendor/`, both MIT): neither the rest of the VST3 SDK nor CMake is needed.

- **The audio thread never waits.** `Plugin::Gate` is closed by the main thread around everything that can't run together with
  `process`: activation, a restart on the plugin's request, unloading, delivering parameters without sound. While it is closed
  `aph_render` returns an error and the signal passes the plugin by. The main thread waits for the block in flight, not the other way round.
- **Parameters** go to the processor through a lock-free queue. When no sound is flowing (bypass, the input is closed), the main thread
  delivers them itself, so the saved state is always current (`settle` before reading it).
- **State** in `host.json`: `HostPluginSlot.state`. For VST3 it is "APV3" + the component's size + component state + controller state,
  for CLAP the plugin's own stream. The slot's `bundle` has the format, the path and the class ID.
- **MIDI:** notes become events, controllers become parameter changes by the plugin's `IMidiMapping`. VST3 has no "all notes off",
  so the host remembers the held notes and releases them.
- **Buses:** only the main input and output are active; side chains get silence.
- **Restart:** `restartComponent` (VST3) and `request_restart` (CLAP) are handled later on the main thread; an unchanged latency doesn't
  interrupt the sound.
- **Quitting:** `AudioHost.shutdown` unloads these plugins before the process exits, otherwise some abort in their global destructors.
- The code of a loaded bundle stays in the process until it exits.
- **Catalog:** nothing is loaded while scanning. A VST3 file without `moduleinfo.json` is one entry even if it holds several plugins
  (the host then takes the one named like the file, or the first). Whether it is an instrument is taken from the AU with the same name.
- If a plugin is installed in several formats, `add_cpu_plugin` takes AU, then VST3, then CLAP; the `format` argument overrides that.
- Sonnox VoxD Thicken/Widen report 4886 samples of latency each (102 ms at 48 kHz) at any block size: fine for a mix, not for live monitoring.
- Tests build their own VST3 and CLAP plugins from `Tests/ApolloMixerKitTests/Fixtures`. `APOLLO_TEST_INSTALLED=1 swift test` also runs
  the installed Sonnox and TONE3000 plugins.

### MIDI chains (instruments)

```
MIDI keyboard → Mac (CoreMIDI) → AU instrument → AU effects → AUHAL output → VIRTUAL n/n+1 → the VIRTUAL strip in the mixer
```

- Apollo has no MIDI ports: the keyboard is connected to the Mac (USB, a USB-MIDI adapter or Bluetooth MIDI).
- A chain with `HostChainConfig.midi` (`HostMIDISource`: the source's `kMIDIPropertyUniqueID` or all sources, plus
  a channel or omni) has no audio inputs. The instrument (`aumu`) goes first; `aumf` effects get the MIDI too.
  The source is found again by name if its unique ID changed.
- `Host/MIDIInput.swift`: one CoreMIDI client and input port (MIDI 1.0 UMP) connected to every source, reconnected
  on `msgSetupChanged`. `MIDIRoutes` spreads channel voice messages over the chains' `MIDIRing` queues and is swapped
  by a pointer like the graph. The ring is written under `os_unfair_lock`; the audio thread only does `trylock`
  and, if the lock is busy, takes the messages on the next cycle.
- In `RenderGraph.process` the chain drains its queue and sends it to its MIDI stages with `MusicDeviceMIDIEvent`
  (offset 0: up to one buffer of jitter) before `AudioUnitRender`. The input meter of a MIDI chain is the note-on velocity.
- A bypassed instrument gets no messages; when it comes back, the queue gets sustain off + all notes off on all
  16 channels so that notes released meanwhile don't hang.
- A MIDI chain needs only the output: if no audio chain is active, AUHAL is opened with the input disabled
  (`HALIO.hasInput`), and microphone access isn't asked for. When an audio chain becomes active, the device is
  reopened with the input right away; when the last one goes away, the input is released after `closeDelay`.
- Latency key → sound: two buffers + output driver latency + plugin latency (≈ 3 ms at 48 kHz/64).

MCP for MIDI: `create_cpu_chain midi=<device|all> midi_channel=N`, `set_cpu_chain midi/midi_channel`,
`list_cpu_plugins instruments=true`; `get_cpu_chains` lists `midi_sources`.

MCP: `get_cpu_chains`, `create_cpu_chain`, `remove_cpu_chain`, `set_cpu_chain`, `list_cpu_plugins`, `add_cpu_plugin`,
`remove_cpu_plugin`, `get_cpu_plugin`, `set_cpu_plugin` (parameters via `AUParameterTree`), `open_cpu_plugin_window`.

## Recording devices (the loopback driver)

Apps such as Discord or Voice Memos record only the first channels of a device, so the CPU chains on VIRTUAL
(Apollo inputs 5–8) are out of their reach. Apollo Mixer installs its own HAL driver for that:

```
Apollo inputs ──┐
CPU/MIDI chains ┼→ RenderGraph.Loopback → LoopbackRing → LoopbackIO (AUHAL) → "send" device ─┐
                                                                                              │ driver ring
"Apollo Mixer Stream" (slot 0), "Apollo Mixer – <chain>" (slots 1…16) ←──────────────────────┘
```

- `Driver/ApolloMixerLoopback/` — an AudioServerPlugIn in C (no third-party code), built by `Driver/build.sh`
  into `Contents/Resources/ApolloMixerLoopback.driver`. Its build number is a hash of the source: the app offers an update when it differs from the installed one.
  - A hidden output device "send" with 17 stereo pairs (34 channels) and one visible stereo input device per configured slot.
  - All devices run on one clock (the host clock, one anchor, a stateless zero time stamp), so WriteMix and ReadInput
    at the same sample time address the same ring position. Loopback latency is the two devices' buffers.
  - The device list is the plug-in's custom property `'AMcf'` (CFPropertyList `{devices: [{slot, uid, name}]}`); the driver
    keeps it and the sample rate in the host's storage. A UID keeps its object id across renames and slot changes.
  - When the send device stops, the ring is cleared: the inputs go silent instead of looping the last lap.
  - Shared constants: `Sources/CApolloLoopback/include/ApolloLoopback.h`.
- Install / update / remove: Settings → CPU plugins → Recording devices, or the button on the Stream strip. It is
  `osascript … with administrator privileges`: copy into `/Library/Audio/Plug-Ins/HAL`, `chown root:wheel`,
  restart `coreaudiod`. The host is stopped around it and started again. The AI can't install the driver.
- `Host/Loopback.swift`:
  - `LoopbackRing` — planar, 16384 frames, the Apollo thread writes, the send device's thread reads.
    The clocks differ (the Apollo crystal and the host clock), so the reader resamples (cubic Hermite) at a ratio nudged
    by ~2 ppm per frame of fill error, within ±0.2 %. Target fill: Apollo buffer + 256 + 128 frames. After an underrun
    it is silent until the target is refilled, so nothing old is replayed.
  - `LoopbackIO` — output-only AUHAL on the send device (buffer 256), client format at the Apollo rate; the device is asked to
    switch to the same rate, otherwise AUHAL converts.
- `RenderGraph.Loopback` runs after the chains: slot 0 is the Stream mix (`StreamSource`: Apollo input channels or a chain,
  gain, mute; plus the mix level), slot N is the chain with that slot (`HostStreamConfig.slots`, stable and assigned
  lowest-free, 16 at most). Unused slots are written as silence.
- The Stream mix is independent of the monitor mix: what Discord plays back on the Apollo outputs doesn't return to Discord.
  UAD inserts of an input are in the mix only if the strip prints them (REC), see "Insert REC/MON".
- The Apollo device stays open while the Stream mix is active (`streamActive`); input sources need the input (and the microphone permission).
- Settings: `HostSettings.stream` in `host.json` (decoded with defaults, older files load).
- MCP: `get_stream_mix`, `set_stream_mix` (enabled, gain_db, chain_devices, add + stereo/add_gain_db, source + source_gain_db/source_mute/remove).
- Not done: Discord's voice channel sends mono by default and runs noise suppression; that is set in Discord.

## Speakers (the monitor mix on a second device)

```
Apollo monitor mix → MON L/R driver inputs (2, 3) → RenderGraph.Mirror → LoopbackRing (2 ch) → LoopbackIO → speakers
```

- The Apollo driver publishes the monitor mix as the inputs `MON L`/`MON R`. The host reads them in its cycle and plays
  them on another output device: the MacBook speakers, a USB or Bluetooth speaker, the system output.
- `HostSettings.speakers` (`HostSpeakersConfig`): `route` — `monitors` (off), `both`, `speakers` (only the speakers);
  `deviceUID` (`nil` = the system output); `gainDB` −60…+6. Decoded with defaults: older host.json files load.
- `AudioHost.speakersActive`: the host is on, on the Apollo, the Apollo has `MON L/R` and the device is connected. It
  makes `needsInput` true (the Apollo input opens, so the microphone permission is needed). `speakersProblem` says why
  the speakers are silent.
- `pickSpeakers` never picks the Apollo, the loopback driver, or another device in place of a chosen one that is
  unplugged. If the system output is the Apollo and no device is chosen, the speakers stay silent.
- `LoopbackIO` with `matchRate: false`: the speakers keep their rate (other apps play there too), the ring resamples.
  The HAL mixes the IOProc with other programs. Level changes write `Mirror.gain`; the graph isn't rebuilt.
- "Only speakers" mutes the Apollo MONITOR output (`outputs/4/Mute`); leaving it unmutes them
  (`HostToolbox.setSpeakers`, shared by the UI and MCP). Not verified on hardware yet: whether `MON L/R` is taken
  before the monitor mute and level. If the speakers go silent in "only" mode, the tap is post-mute.
- Without the Apollo the speakers aren't used: the chains already play on the fallback output.
- Latency: Apollo input latency + the host buffer + the ring target (host buffer + 256 + 128) + the speakers' output latency.
- **SPK on a strip** (`SpeakerStrips`, `HostSpeakersConfig.excludedStrips`): leaves a strip out of the speakers only. `MON L/R`
  is a finished mix, so the strips that are off are also sent to AUX 2 (post-fader, 0 dB, the strip's pan; a stereo pair — send pan 0)
  with the return muted, and `RenderGraph.Mirror` subtracts `AUX2 L/R` from the monitor mix.
  - Measured on a Twin X at 48 kHz: `AUX2 L/R` is taken before the return's mute, has the same level as the strip in `MON L/R`
    (0.00 dB) and is 68 samples later; subtracting leaves −88…−98 dB. The mix for the speakers is therefore delayed by 68 samples.
  - The delay is measured again on the live sound every 5 s (`estimateLag`: correlation of whitened signals, only a confident
    result is taken) and kept per sample rate in `auxLags`.
  - Muted strips and strips silenced by another strip's solo aren't sent: they aren't in the monitor mix.
  - AUX 2 is borrowed only when it is free (no sends, no plugins), otherwise `stripsProblem` says why. Its return settings are kept
    in `auxClaim` and put back when every strip is on or the speakers stop. Snapshots get the user's values (`snapshotOverrides`).
  - Everything that shares a strip is switched together: CPU chains on one VIRTUAL pair are one SPK button.
  - Limits: a stereo pair with a narrowed pan and the monitor MONO switch aren't mirrored by the send, so some of the strip may remain.
- The Mac's volume keys change the system output. While it is the Apollo, they don't reach the speakers, so the block has the
  device's own VOLUME (`speakersVolume`). `played_peak_db` in `get_speakers` is measured in the device's IOProc.
- UI: the SPEAKERS block in the monitor section (OFF / ALSO / ONLY, device, level, volume). MCP: `get_speakers`, `set_speakers`
  (a level jump of more than 6 dB, or turning the speakers on above 0 dB, needs a human's approval).

## Output mixes and ALT monitors

- Tabs above the mixer: "MIX" (the main one) and a tab for each active cue output (HP, LINE 3/4). The MIX/CUE badge
  on a tab shows what is audible on the output now. The model is `Model/OutputMixes.swift`, the view is `OutputMixViews.swift`.
- An output mix is assembled from sends by `ID` (`cue1` = HP, `cue2` = LINE 3/4), not by number: `inputs/N/sends/M`
  and `auxs/A/sends/S`. The fader is `GainTapered`, the label is `Gain`, plus `Pan`, and mute is `Bypass`. A stereo AUX return has no pan.
- The mix master: the source `outputs/K/MixInSource` (`mon` = MIX, `cue` = CUE), `MixToMono`, PRE/POST —
  the global `/devices/0/HP{K}SendPostFader`, "Copy main mix" (strip fader/pan/mute → sends).
  While the source is MIX, send edits aren't audible: a banner with a "Listen to CUE" button says so. MIX/CUE for HP is also in the monitor section.
- ALT (Twin X: `MaxAltMons = 1`, ALT is the LINE 3/4 output `outputs/6`):
  - `outputs/6/AltMonEnabled` assigns LINE 3/4 as an ALT monitor; the Engine switches off the LINE 3/4 cue output (`Active=false`),
    and the LINE 3/4 tab disappears;
  - `/devices/0/AltMonSelection`: 0 = MAIN, 1 = ALT 1; `outputs/6/AltMonTrim` −30…30 dB.
  - In the monitor section: "Assign ALT…" (with confirmation), then MAIN/ALT 1 and ALT TRIM; a right-click returns the output.
- The properties of `/devices/0` itself (ALT, PRE/POST) arrive through a non-recursive subscription to `/devices/0`.

## Sessions, scenes, presets, undo

Code: `Sources/ApolloMixerKit/Sessions/`, MCP — `MCP/SessionTools.swift`, UI — `Sources/ApolloMixer/SessionViews.swift`.

- A **snapshot** (`MixerSnapshot`) is a dictionary "Engine path → value" plus the CPU chains (`HostChainConfig` with the plugins' `fullState`).
  What goes in is decided by the `SnapshotScope` whitelist (the Engine's `readonly` flag can't be trusted — `Name`/`Type` don't have it):
  - inputs: `FaderLevel`, `Pan`, `Pan2`, `Mute`, `Solo`, `Stereo` (the left half of a pair only), `IOType` (only on inputs with a preamp);
  - preamp: `Gain`, `Pad`, `Phase`, `LowCut`, `48V` (Hi-Z isn't written: it comes from the jack);
  - sends: `Gain`, `Pan`, `Bypass`; inserts 0…3 and Unison: `EffectName`, `Power`, `parameters/N/NormalizedValue`;
  - AUX: `FaderLevel`, `Mute`, `MixToMono`, `SendPostFader`, sends `Gain`/`Bypass`, inserts;
  - outputs: `CRMonitorLevel`, `Mute`, `DimOn`, `MixToMono`, `MixInSource`.
  - Not included: talkback and N/A strips, `*Tapered`, names, meters, global settings (sample rate, clock).
- A session file is JSON `*.apollosession` (keys sorted, human-readable). By default in `~/Library/Application Support/ApolloMixer/Sessions/`.
- **Loading applies the difference** (`SnapshotDiff`, `MixerState.applyValues`):
  1. `Stereo`/`IOType`, a 300 ms pause;
  2. plugin swaps (`EffectName`), a 500 ms pause, a `refresh` of the slots; a plugin that failed to load goes into the report;
  3. the difference is computed again (new plugins now have parameters) → ordinary values → parameters (a touch around each write).
  Numbers are compared with a 1e-4 tolerance, bool and 0/1 count as equal. Properties the mixer doesn't have are skipped (`missing`).
  CPU chains: if the composition is the same, only states/bypass/gain change, otherwise the chains are recreated.
- 48V on load/scene is turned on only with consent: a human gets a dialog ("Without 48V" loads the rest), the AI gets a confirmation in the window;
  the AI is additionally asked about raising the monitors by more than 10 dB above −30 dB.
- **Scenes** are snapshots without CPU chains in `scenes.json`; recalled by a click in the status-row popover or ⌘1…⌘9, the "Scenes" menu.
  **A/B** (⌘B): the current mix is remembered in the active variant and the other one comes in; the first press copies the mix into both.
- **Strip presets** (right-click on the strip name): preamp, Unison and inserts with parameters, paths relative to the strip — they fit any strip.
  Fader, pan, sends, mute/solo, stereo and 48V aren't part of a preset. Files: `Presets/Strips/*.json`.
- **UAD plugin presets** (the "Presets" menu in the plugin window): `Presets/Plugins/<plugin>/*.json`, parameters by number,
  and if the name at that number differs, by name. Applied only to the same plugin.
- **History ⌘Z/⇧⌘Z** (`MixerHistory`) — for all writes by the human and the AI through `MixerState` (`set`, `write`, plugin parameters).
  - Writes of a single gesture are coalesced: the same paths, numbers only, less than 1 s between writes. Switches are separate steps.
  - An AI tool call, a session load, a scene, a preset are a single step.
  - When a plugin is changed, the old one's parameters and power are remembered in "before": undo puts the plugin back with its settings.
  - Undo goes through the same difference applier, so the "plugin → parameters" order is kept.
  - Not undoable: global settings (sample rate, clock), CPU chains, changes from Console/the hardware (the Engine's echo isn't written to the history).
    Undo doesn't turn on 48V.
  - In a text field ⌘Z works as usual.
- MCP: `list_sessions`, `save_session`, `load_session` (`dry_run` — the difference only), `save_scene`, `recall_scene`, `toggle_ab`,
  `list_presets`, `save_preset`, `apply_preset` (kind `strip`/`plugin`), `undo`, `redo`.
