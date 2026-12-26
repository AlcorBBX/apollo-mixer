// CLAP host: process with events, params, state, gui, latency, timers.
#include "Plugin.hpp"

#include <clap/clap.h>

#include <algorithm>
#include <map>
#include <unordered_map>

namespace aph {
namespace {

/// CLAP names threads by role, not by identity: with the gate closed the main thread stands in for the audio one.
thread_local bool tAudioRole = false;

struct AudioRole {
    AudioRole() : previous(tAudioRole) { tAudioRole = true; }
    ~AudioRole() { tAudioRole = previous; }
    bool previous;
};

const clap_plugin_factory_t *factory(const char *path, std::string &error) {
    static std::map<std::string, const clap_plugin_factory_t *> factories;
    if (auto found = factories.find(path); found != factories.end()) return found->second;
    CFBundleRef bundle = loadBundle(path, error);
    if (!bundle) return nullptr;
    auto *entry = static_cast<const clap_plugin_entry_t *>(CFBundleGetDataPointerForName(bundle, CFSTR("clap_entry")));
    if (!entry || !clap_version_is_compatible(entry->clap_version) || !entry->init(path)) {
        error = "this is not a working CLAP plugin";
        return nullptr;
    }
    auto *result = static_cast<const clap_plugin_factory_t *>(entry->get_factory(CLAP_PLUGIN_FACTORY_ID));
    if (!result) {
        error = "the CLAP plugin has no factory";
        return nullptr;
    }
    factories[path] = result;
    return result;
}

bool hasFeature(const clap_plugin_descriptor_t *descriptor, const char *feature) {
    for (auto *item = descriptor->features; item && *item; item++) {
        if (strcmp(*item, feature) == 0) return true;
    }
    return false;
}

class CLAPPlugin final : public Plugin {
public:
    ~CLAPPlugin() override { close(); }

    bool load(const char *path, const char *classID, std::string &error) {
        const auto *factory = aph::factory(path, error);
        if (!factory) return false;
        host_ = {CLAP_VERSION_INIT, this, "Apollo Mixer", "Apollo Mixer", "", "1.0", getExtension, requestRestart, requestProcess, requestCallback};
        plugin_ = factory->create_plugin(factory, &host_, classID);
        if (!plugin_) {
            error = "the plugin was not created (is it installed and licensed?)";
            return false;
        }
        if (!plugin_->init(plugin_)) {
            plugin_->destroy(plugin_);
            plugin_ = nullptr;
            error = "the plugin failed to initialize";
            return false;
        }
        params_ = extension<clap_plugin_params_t>(CLAP_EXT_PARAMS);
        state_ = extension<clap_plugin_state_t>(CLAP_EXT_STATE);
        gui_ = extension<clap_plugin_gui_t>(CLAP_EXT_GUI);
        latencyExtension_ = extension<clap_plugin_latency_t>(CLAP_EXT_LATENCY);
        timers_ = extension<clap_plugin_timer_support_t>(CLAP_EXT_TIMER_SUPPORT);
        if (const auto *ports = extension<clap_plugin_note_ports_t>(CLAP_EXT_NOTE_PORTS)) {
            clap_note_port_info_t info = {};
            if (ports->count(plugin_, true) > 0 && ports->get(plugin_, 0, true, &info)) {
                acceptsMIDI_ = true;
                rawMIDI_ = info.supported_dialects & CLAP_NOTE_DIALECT_MIDI;
            }
        }
        readCookies();
        return true;
    }

    bool getState(std::vector<uint8_t> &state) override {
        if (!plugin_ || !state_) return false;
        settle();
        clap_ostream_t stream = {&state, [](const clap_ostream_t *stream, const void *buffer, uint64_t size) -> int64_t {
            auto *target = static_cast<std::vector<uint8_t> *>(stream->ctx);
            const auto *bytes = static_cast<const uint8_t *>(buffer);
            target->insert(target->end(), bytes, bytes + size);
            return int64_t(size);
        }};
        return state_->save(plugin_, &stream);
    }

    bool setState(const uint8_t *data, size_t size) override {
        if (!plugin_ || !state_) return false;
        settle();
        struct Source {
            const uint8_t *data;
            size_t left;
        } source = {data, size};
        clap_istream_t stream = {&source, [](const clap_istream_t *stream, void *buffer, uint64_t size) -> int64_t {
            auto *source = static_cast<Source *>(stream->ctx);
            const size_t count = std::min(size_t(size), source->left);
            memcpy(buffer, source->data, count);
            source->data += count;
            source->left -= count;
            return int64_t(count);
        }};
        return state_->load(plugin_, &stream);
    }

    int32_t parameterCount() override { return plugin_ && params_ ? int32_t(params_->count(plugin_)) : 0; }

    bool parameterInfo(int32_t index, APHParameterInfo &info) override {
        clap_param_info_t source = {};
        if (!plugin_ || !params_ || !params_->get_info(plugin_, uint32_t(index), &source)) return false;
        info.id = source.id;
        copyText(info.name, sizeof info.name, source.name);
        info.minimum = source.min_value;
        info.maximum = source.max_value;
        info.steps = source.flags & CLAP_PARAM_IS_STEPPED ? int32_t(std::min(source.max_value - source.min_value, 1e6)) : 0;
        info.readOnly = source.flags & CLAP_PARAM_IS_READONLY;
        info.hidden = source.flags & CLAP_PARAM_IS_HIDDEN;
        return true;
    }

    double parameterValue(uint32_t id) override {
        double value = 0;
        if (!plugin_ || !params_) return 0;
        settle();
        params_->get_value(plugin_, id, &value);
        return value;
    }

    void setParameter(uint32_t id, double value) override {
        if (!plugin_ || !params_) return;
        const auto cookie = cookies_.find(id);
        queueParameter({id, value, cookie == cookies_.end() ? nullptr : cookie->second});
    }

    bool parameterText(uint32_t id, double value, std::string &text) override {
        char buffer[256] = {};
        if (!plugin_ || !params_ || !params_->value_to_text(plugin_, id, value, buffer, sizeof buffer)) return false;
        text = buffer;
        return true;
    }

    bool parameterFromText(uint32_t id, const char *text, double &value) override {
        return plugin_ && params_ && params_->text_to_value(plugin_, id, text, &value);
    }

    bool openEditor(void *view, int32_t &width, int32_t &height) override {
        closeEditor();
        if (!plugin_ || !gui_ || !gui_->is_api_supported(plugin_, CLAP_WINDOW_API_COCOA, false) || !gui_->create(plugin_, CLAP_WINDOW_API_COCOA, false)) return false;
        editorOpen_ = true;
        uint32_t w = 0, h = 0;
        if (gui_->get_size(plugin_, &w, &h)) {
            width = int32_t(w);
            height = int32_t(h);
        }
        clap_window_t window = {};
        window.api = CLAP_WINDOW_API_COCOA;
        window.cocoa = view;
        if (!gui_->set_parent(plugin_, &window)) {
            closeEditor();
            return false;
        }
        // Some plugins show themselves in `set_parent` and return false here.
        gui_->show(plugin_);
        return true;
    }

    void closeEditor() override {
        if (!editorOpen_) return;
        editorOpen_ = false;
        gui_->hide(plugin_);
        gui_->destroy(plugin_);
    }

    bool editorResizable() override { return editorOpen_ && gui_->can_resize(plugin_); }

    void constrainEditor(int32_t &width, int32_t &height) override {
        if (!editorOpen_) return;
        auto w = uint32_t(width), h = uint32_t(height);
        if (!gui_->adjust_size(plugin_, &w, &h)) return;
        width = int32_t(w);
        height = int32_t(h);
    }

    void setEditorSize(int32_t width, int32_t height) override {
        if (editorOpen_ && !resizing_ && gui_->can_resize(plugin_)) gui_->set_size(plugin_, uint32_t(width), uint32_t(height));
    }

protected:
    bool start(double sampleRate, int32_t maxFrames, std::string &error) override {
        if (!plugin_) return false;
        silence_.assign(size_t(maxFrames), 0);
        trash_.assign(size_t(maxFrames), 0);
        const auto *ports = extension<clap_plugin_audio_ports_t>(CLAP_EXT_AUDIO_PORTS);
        preparePorts(ports, true, silence_.data(), inputs_, inputPointers_);
        preparePorts(ports, false, trash_.data(), outputs_, outputPointers_);
        inputChannels_ = inputs_.empty() ? 0 : std::min(2, int(inputs_[0].channel_count));
        outputChannels_ = outputs_.empty() ? 0 : std::min(2, int(outputs_[0].channel_count));
        if (outputChannels_ == 0) {
            error = "the plugin has no audio output";
            return false;
        }
        if (!plugin_->activate(plugin_, sampleRate, 1, uint32_t(maxFrames))) {
            error = "the plugin refused the sample rate or the buffer size";
            return false;
        }
        latency_ = latencyExtension_ ? latencyExtension_->get(plugin_) : 0;
        steadyTime_ = 0;
        AudioRole role;
        if (!plugin_->start_processing(plugin_)) {
            tAudioRole = false;
            plugin_->deactivate(plugin_);
            error = "the plugin did not start";
            return false;
        }
        return true;
    }

    void stop() override {
        {
            AudioRole role;
            plugin_->stop_processing(plugin_);
        }
        plugin_->deactivate(plugin_);
    }

    void unload() override {
        for (auto &[id, timer] : activeTimers_) {
            dispatch_source_cancel(timer);
            dispatch_release(timer);
        }
        activeTimers_.clear();
        if (plugin_) plugin_->destroy(plugin_);
        plugin_ = nullptr;
    }

    void flush() override {
        if (!params_) {
            while (toProcessor_.front()) toProcessor_.pop();
            return;
        }
        AudioRole role;
        eventCount_ = 0;
        takeParameters();
        params_->flush(plugin_, &inputEvents_, &outputEvents_);
    }

    int process(float *inLeft, float *inRight, float *outLeft, float *outRight, int frames) override {
        AudioRole role;
        eventCount_ = 0;
        takeParameters();
        for (int i = 0; i < midiCount_; i++) translate(midi_[i]);

        const size_t bytes = size_t(frames) * sizeof(float);
        memset(silence_.data(), 0, bytes);
        memset(outLeft, 0, bytes);
        memset(outRight, 0, bytes);
        if (inputChannels_ > 0) inputs_[0].data32[0] = inLeft;
        if (inputChannels_ > 1) inputs_[0].data32[1] = inRight;
        outputs_[0].data32[0] = outLeft;
        if (outputChannels_ > 1) outputs_[0].data32[1] = outRight;
        for (auto &port : outputs_) port.constant_mask = 0;

        clap_process_t data = {};
        data.steady_time = steadyTime_;
        data.frames_count = uint32_t(frames);
        data.audio_inputs = inputs_.data();
        data.audio_outputs = outputs_.data();
        data.audio_inputs_count = uint32_t(inputs_.size());
        data.audio_outputs_count = uint32_t(outputs_.size());
        data.in_events = &inputEvents_;
        data.out_events = &outputEvents_;
        const clap_process_status status = plugin_->process(plugin_, &data);
        steadyTime_ += frames;
        return status == CLAP_PROCESS_ERROR ? -1 : 0;
    }

private:
    union AnyEvent {
        clap_event_header_t header;
        clap_event_param_value_t param;
        clap_event_note_t note;
        clap_event_midi_t midi;
    };
    static constexpr uint32_t kMaxEvents = 2048;

    template <typename T>
    const T *extension(const char *id) {
        return static_cast<const T *>(plugin_->get_extension(plugin_, id));
    }

    void readCookies() {
        cookies_.clear();
        if (!plugin_ || !params_) return;
        for (uint32_t i = 0; i < params_->count(plugin_); i++) {
            clap_param_info_t info = {};
            if (params_->get_info(plugin_, i, &info)) cookies_[info.id] = info.cookie;
        }
    }

    void preparePorts(const clap_plugin_audio_ports_t *ports, bool input, float *fallback, std::vector<clap_audio_buffer_t> &buffers, std::vector<std::vector<float *>> &pointers) {
        const uint32_t count = ports ? ports->count(plugin_, input) : 0;
        buffers.assign(count, clap_audio_buffer_t{});
        pointers.assign(count, {});
        for (uint32_t i = 0; i < count; i++) {
            clap_audio_port_info_t info = {};
            ports->get(plugin_, i, input, &info);
            pointers[i].assign(std::max(1u, info.channel_count), fallback);
            buffers[i].data32 = pointers[i].data();
            buffers[i].channel_count = info.channel_count;
        }
    }

    // MARK: Audio thread

    AnyEvent *addEvent(uint32_t size, uint16_t type) {
        if (eventCount_ == kMaxEvents) return nullptr;
        AnyEvent *event = &events_[eventCount_++];
        memset(event, 0, sizeof *event);
        event->header = {size, 0, CLAP_CORE_EVENT_SPACE_ID, type, CLAP_EVENT_IS_LIVE};
        return event;
    }

    void takeParameters() {
        while (const ParameterChange *change = toProcessor_.front()) {
            // Room is left for the MIDI of the same block; the rest of the changes wait for the next one.
            if (eventCount_ >= kMaxEvents - kMaxMIDI) return;
            clap_event_param_value_t &param = addEvent(sizeof(clap_event_param_value_t), CLAP_EVENT_PARAM_VALUE)->param;
            param.param_id = change->id;
            param.cookie = change->cookie;
            param.note_id = -1;
            param.port_index = -1;
            param.channel = -1;
            param.key = -1;
            param.value = change->value;
            toProcessor_.pop();
        }
    }

    void translate(MIDIMessage message) {
        const int kind = message.status & 0xF0;
        if (rawMIDI_) {
            if (AnyEvent *event = addEvent(sizeof(clap_event_midi_t), CLAP_EVENT_MIDI)) {
                event->midi.data[0] = message.status;
                event->midi.data[1] = message.data1;
                event->midi.data[2] = message.data2;
            }
            return;
        }
        const bool on = kind == 0x90 && message.data2 > 0;
        const bool allOff = kind == 0xB0 && message.data1 == 123;
        if (!on && !allOff && kind != 0x80 && kind != 0x90) return;
        if (AnyEvent *event = addEvent(sizeof(clap_event_note_t), on ? CLAP_EVENT_NOTE_ON : CLAP_EVENT_NOTE_OFF)) {
            event->note.note_id = -1;
            event->note.port_index = 0;
            event->note.channel = message.status & 0x0F;
            event->note.key = allOff ? -1 : message.data1;
            event->note.velocity = allOff ? 0 : message.data2 / 127.0;
        }
    }

    // MARK: Host callbacks

    static CLAPPlugin &self(const clap_host_t *host) { return *static_cast<CLAPPlugin *>(host->host_data); }

    static void requestRestart(const clap_host_t *host) {
        CLAPPlugin &plugin = self(host);
        plugin.later([&plugin] { plugin.restart(); });
    }
    static void requestProcess(const clap_host_t *) {}
    static void requestCallback(const clap_host_t *host) {
        CLAPPlugin &plugin = self(host);
        if (plugin.callbackPending_.exchange(true)) return;
        plugin.later([&plugin] {
            plugin.callbackPending_ = false;
            plugin.plugin_->on_main_thread(plugin.plugin_);
        });
    }

    static const void *getExtension(const clap_host_t *, const char *id) {
        static const clap_host_thread_check_t threadCheck = {
            [](const clap_host_t *) { return pthread_main_np() != 0 && !tAudioRole; },
            [](const clap_host_t *) { return tAudioRole; }};
        static const clap_host_params_t params = {
            [](const clap_host_t *host, clap_param_rescan_flags flags) {
                if (flags & (CLAP_PARAM_RESCAN_ALL | CLAP_PARAM_RESCAN_INFO)) self(host).readCookies();
            },
            [](const clap_host_t *, clap_id, clap_param_clear_flags) {},
            [](const clap_host_t *host) {
                // The editor has changes for the processor; with sound flowing they go out with the next block.
                CLAPPlugin &plugin = self(host);
                plugin.later([&plugin] {
                    if (plugin.audioLive()) return;
                    Gate gate(plugin);
                    plugin.flush();
                });
            }};
        static const clap_host_state_t state = {[](const clap_host_t *) {}};
        // Called from `activate`, after which `start` reads the latency anyway.
        static const clap_host_latency_t latency = {[](const clap_host_t *) {}};
        static const clap_host_log_t log = {[](const clap_host_t *, clap_log_severity, const char *) {}};
        static const clap_host_gui_t gui = {
            [](const clap_host_t *) {},
            [](const clap_host_t *host, uint32_t width, uint32_t height) {
                CLAPPlugin &plugin = self(host);
                if (!pthread_main_np() || !plugin.editorOpen_ || !plugin.resizeCallback) return false;
                plugin.resizing_ = true;
                const bool accepted = plugin.resizeCallback(plugin.resizeContext, int32_t(width), int32_t(height));
                plugin.resizing_ = false;
                return accepted;
            },
            [](const clap_host_t *) { return false; },
            [](const clap_host_t *) { return false; },
            [](const clap_host_t *, bool) {}};
        static const clap_host_timer_support_t timers = {
            [](const clap_host_t *host, uint32_t period, clap_id *id) { return self(host).addTimer(period, id); },
            [](const clap_host_t *host, clap_id id) { return self(host).removeTimer(id); }};
        static const clap_host_audio_ports_t audioPorts = {
            [](const clap_host_t *, uint32_t) { return true; },
            // The ports may change only while the plugin is inactive: it asks for a restart, and `start` reads them.
            [](const clap_host_t *, uint32_t) {}};
        static const clap_host_note_ports_t notePorts = {
            [](const clap_host_t *) -> uint32_t { return CLAP_NOTE_DIALECT_CLAP | CLAP_NOTE_DIALECT_MIDI; },
            [](const clap_host_t *, uint32_t) {}};

        const std::pair<const char *, const void *> known[] = {
            {CLAP_EXT_THREAD_CHECK, &threadCheck}, {CLAP_EXT_PARAMS, &params}, {CLAP_EXT_STATE, &state}, {CLAP_EXT_LATENCY, &latency},
            {CLAP_EXT_LOG, &log}, {CLAP_EXT_GUI, &gui}, {CLAP_EXT_TIMER_SUPPORT, &timers}, {CLAP_EXT_AUDIO_PORTS, &audioPorts}, {CLAP_EXT_NOTE_PORTS, &notePorts}};
        for (const auto &[name, table] : known) {
            if (strcmp(id, name) == 0) return table;
        }
        return nullptr;
    }

    bool addTimer(uint32_t period, clap_id *id) {
        // During `init` the plugin's extensions aren't read yet, so the timer asks for the current one when it fires.
        const clap_id number = nextTimer_++;
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        const uint64_t interval = std::max(period, 10u) * NSEC_PER_MSEC;
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, int64_t(interval)), interval, interval / 10);
        dispatch_source_set_event_handler(timer, ^{
            if (timers_ && activeTimers_.count(number)) timers_->on_timer(plugin_, number);
        });
        activeTimers_[number] = timer;
        dispatch_resume(timer);
        *id = number;
        return true;
    }

    bool removeTimer(clap_id id) {
        const auto found = activeTimers_.find(id);
        if (found == activeTimers_.end()) return false;
        dispatch_source_cancel(found->second);
        dispatch_release(found->second);
        activeTimers_.erase(found);
        return true;
    }

    clap_host_t host_ = {};
    const clap_plugin_t *plugin_ = nullptr;
    const clap_plugin_params_t *params_ = nullptr;
    const clap_plugin_state_t *state_ = nullptr;
    const clap_plugin_gui_t *gui_ = nullptr;
    const clap_plugin_latency_t *latencyExtension_ = nullptr;
    const clap_plugin_timer_support_t *timers_ = nullptr;
    bool rawMIDI_ = false;
    bool editorOpen_ = false;
    bool resizing_ = false;
    std::atomic<bool> callbackPending_{false};
    std::unordered_map<clap_id, void *> cookies_;
    std::map<clap_id, dispatch_source_t> activeTimers_;
    clap_id nextTimer_ = 1;

    std::vector<clap_audio_buffer_t> inputs_, outputs_;
    std::vector<std::vector<float *>> inputPointers_, outputPointers_;
    std::vector<float> silence_, trash_;
    int64_t steadyTime_ = 0;
    AnyEvent events_[kMaxEvents];
    uint32_t eventCount_ = 0;
    clap_input_events_t inputEvents_ = {
        this,
        [](const clap_input_events_t *list) { return static_cast<CLAPPlugin *>(list->ctx)->eventCount_; },
        [](const clap_input_events_t *list, uint32_t index) -> const clap_event_header_t * {
            auto *plugin = static_cast<CLAPPlugin *>(list->ctx);
            return index < plugin->eventCount_ ? &plugin->events_[index].header : nullptr;
        }};
    /// The plugin reports the changes made in its editor; `get_value` has them already.
    clap_output_events_t outputEvents_ = {this, [](const clap_output_events_t *, const clap_event_header_t *) { return true; }};
};

} // namespace

bool listCLAP(const char *path, std::vector<APHClassInfo> &classes, std::string &error) {
    const auto *factory = aph::factory(path, error);
    if (!factory) return false;
    for (uint32_t i = 0; i < factory->get_plugin_count(factory); i++) {
        const auto *descriptor = factory->get_plugin_descriptor(factory, i);
        if (!descriptor || !descriptor->id) continue;
        APHClassInfo item = {};
        copyText(item.id, sizeof item.id, descriptor->id);
        copyText(item.name, sizeof item.name, descriptor->name ? descriptor->name : descriptor->id);
        copyText(item.vendor, sizeof item.vendor, descriptor->vendor ? descriptor->vendor : "");
        item.instrument = hasFeature(descriptor, CLAP_PLUGIN_FEATURE_INSTRUMENT);
        classes.push_back(item);
    }
    if (classes.empty()) error = "the file has no CLAP plugins";
    return !classes.empty();
}

std::unique_ptr<Plugin> createCLAP(const char *path, const char *classID, std::string &error) {
    auto plugin = std::make_unique<CLAPPlugin>();
    if (!plugin->load(path, classID, error)) return nullptr;
    return plugin;
}

} // namespace aph
