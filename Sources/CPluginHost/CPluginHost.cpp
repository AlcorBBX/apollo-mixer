#include "Plugin.hpp"

#include <map>

namespace aph {

// MARK: - Plugin

static double secondsSince(uint64_t ticks) {
    static const double scale = [] {
        mach_timebase_info_data_t info;
        mach_timebase_info(&info);
        return double(info.numer) / double(info.denom) / 1e9;
    }();
    return double(mach_absolute_time() - ticks) * scale;
}

bool Plugin::activate(double sampleRate, int32_t maxFrames, std::string &error) {
    if (closed_) {
        error = "the plugin is closed";
        return false;
    }
    Gate gate(*this);
    if (active_) {
        stop();
        active_ = false;
    }
    sampleRate_ = sampleRate;
    maxFrames_ = maxFrames;
    active_ = start(sampleRate, maxFrames, error);
    return active_;
}

void Plugin::restart() {
    if (!active_) return;
    std::string error;
    activate(sampleRate_, maxFrames_, error);
}

void Plugin::close() {
    if (closed_) return;
    closed_ = true;
    closeEditor();
    Gate gate(*this);
    if (active_) stop();
    active_ = false;
    unload();
}

int Plugin::render(float *inLeft, float *inRight, float *outLeft, float *outRight, int frames) {
    rendering_.store(true, std::memory_order_seq_cst);
    if (suspended_.load(std::memory_order_seq_cst) || frames > maxFrames_) {
        rendering_.store(false, std::memory_order_release);
        return -1;
    }
    const int status = process(inLeft, inRight, outLeft, outRight, frames);
    midiCount_ = 0;
    lastRender_.store(mach_absolute_time(), std::memory_order_relaxed);
    rendering_.store(false, std::memory_order_release);
    return status;
}

bool Plugin::audioLive() const {
    const uint64_t last = lastRender_.load(std::memory_order_relaxed);
    return active_ && last != 0 && secondsSince(last) < 0.15;
}

void Plugin::queueParameter(ParameterChange change) {
    if (!toProcessor_.push(change)) {
        // The queue holds seconds of knob movement: it fills up only when no sound is flowing.
        flushIfIdle();
        toProcessor_.push(change);
    }
    if (flushScheduled_) return;
    flushScheduled_ = true;
    later([this] {
        flushScheduled_ = false;
        flushIfIdle();
    }, 200);
}

void Plugin::flushIfIdle() {
    if (!active_ || toProcessor_.empty() || audioLive()) return;
    Gate gate(*this);
    while (!toProcessor_.empty()) flush();
}

void Plugin::settle() {
    if (!active_) return;
    for (int i = 0; i < 100 && audioLive() && !toProcessor_.empty(); i++) usleep(500);
    // The changes are taken at the start of a block: let that block finish.
    for (int i = 0; i < 100 && rendering_.load(std::memory_order_acquire); i++) usleep(100);
    if (toProcessor_.empty()) return;
    Gate gate(*this);
    while (!toProcessor_.empty()) flush();
}

// MARK: - Bundles

CFBundleRef loadBundle(const char *path, std::string &error) {
    static std::map<std::string, CFBundleRef> loaded;
    if (auto found = loaded.find(path); found != loaded.end()) return found->second;
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(nullptr, reinterpret_cast<const UInt8 *>(path), CFIndex(strlen(path)), true);
    CFBundleRef bundle = url ? CFBundleCreate(nullptr, url) : nullptr;
    if (url) CFRelease(url);
    if (!bundle) {
        error = "the plugin file is missing or damaged";
        return nullptr;
    }
    CFErrorRef failure = nullptr;
    if (!CFBundleLoadExecutableAndReturnError(bundle, &failure)) {
        error = "the plugin's code could not be loaded";
        if (failure) {
            CFStringRef text = CFErrorCopyDescription(failure);
            char buffer[1024];
            if (text && CFStringGetCString(text, buffer, sizeof buffer, kCFStringEncodingUTF8)) error = buffer;
            if (text) CFRelease(text);
            CFRelease(failure);
        }
        CFRelease(bundle);
        return nullptr;
    }
    loaded[path] = bundle;
    return bundle;
}

} // namespace aph

// MARK: - C API

struct APHPlugin {
    std::unique_ptr<aph::Plugin> plugin;
};

int32_t aph_list_classes(APHFormat format, const char *path, APHClassInfo *classes, int32_t capacity, char *error, size_t errorSize) {
    std::vector<APHClassInfo> found;
    std::string message;
    const bool ok = format == APHFormatVST3 ? aph::listVST3(path, found, message) : aph::listCLAP(path, found, message);
    if (!ok) {
        aph::copyText(error, errorSize, message);
        return -1;
    }
    for (size_t i = 0; i < found.size() && i < size_t(capacity); i++) classes[i] = found[i];
    return int32_t(found.size());
}

APHPlugin *aph_create(APHFormat format, const char *path, const char *classID, char *error, size_t errorSize) {
    std::string message;
    auto plugin = format == APHFormatVST3 ? aph::createVST3(path, classID, message) : aph::createCLAP(path, classID, message);
    if (!plugin) {
        aph::copyText(error, errorSize, message);
        return nullptr;
    }
    return new APHPlugin{std::move(plugin)};
}

void aph_close(APHPlugin *plugin) { plugin->plugin->close(); }

void aph_free(APHPlugin *plugin) {
    if (!plugin) return;
    plugin->plugin->close();
    delete plugin;
}

bool aph_activate(APHPlugin *plugin, double sampleRate, int32_t maxFrames, char *error, size_t errorSize) {
    std::string message;
    const bool ok = plugin->plugin->activate(sampleRate, maxFrames, message);
    if (!ok) aph::copyText(error, errorSize, message);
    return ok;
}

bool aph_is_active(APHPlugin *plugin) { return plugin->plugin->active(); }
int32_t aph_input_channels(APHPlugin *plugin) { return plugin->plugin->inputChannels(); }
int32_t aph_output_channels(APHPlugin *plugin) { return plugin->plugin->outputChannels(); }
bool aph_accepts_midi(APHPlugin *plugin) { return plugin->plugin->acceptsMIDI(); }
uint32_t aph_latency_samples(APHPlugin *plugin) { return plugin->plugin->latency(); }

void aph_send_midi(APHPlugin *plugin, uint8_t status, uint8_t data1, uint8_t data2) {
    plugin->plugin->sendMIDI({status, data1, data2});
}

int32_t aph_render(APHPlugin *plugin, float *inLeft, float *inRight, float *outLeft, float *outRight, int32_t frames) {
    return plugin->plugin->render(inLeft, inRight, outLeft, outRight, frames);
}

void aph_idle(APHPlugin *plugin) { plugin->plugin->idle(); }

uint8_t *aph_copy_state(APHPlugin *plugin, size_t *size) {
    std::vector<uint8_t> state;
    if (!plugin->plugin->getState(state) || state.empty()) return nullptr;
    auto *copy = static_cast<uint8_t *>(malloc(state.size()));
    if (!copy) return nullptr;
    memcpy(copy, state.data(), state.size());
    *size = state.size();
    return copy;
}

void aph_free_state(uint8_t *state) { free(state); }
bool aph_set_state(APHPlugin *plugin, const uint8_t *state, size_t size) { return plugin->plugin->setState(state, size); }

int32_t aph_parameter_count(APHPlugin *plugin) { return plugin->plugin->parameterCount(); }
bool aph_parameter_info(APHPlugin *plugin, int32_t index, APHParameterInfo *info) {
    *info = {};
    return plugin->plugin->parameterInfo(index, *info);
}
double aph_parameter_value(APHPlugin *plugin, uint32_t id) { return plugin->plugin->parameterValue(id); }
void aph_set_parameter(APHPlugin *plugin, uint32_t id, double value) { plugin->plugin->setParameter(id, value); }

bool aph_parameter_text(APHPlugin *plugin, uint32_t id, double value, char *text, size_t textSize) {
    std::string result;
    if (!plugin->plugin->parameterText(id, value, result)) return false;
    aph::copyText(text, textSize, result);
    return true;
}

bool aph_parameter_from_text(APHPlugin *plugin, uint32_t id, const char *text, double *value) {
    return plugin->plugin->parameterFromText(id, text, *value);
}

void aph_set_resize_callback(APHPlugin *plugin, APHResizeCallback callback, void *context) {
    plugin->plugin->resizeCallback = callback;
    plugin->plugin->resizeContext = context;
}

bool aph_editor_open(APHPlugin *plugin, void *nsView, int32_t *width, int32_t *height) {
    return plugin->plugin->openEditor(nsView, *width, *height);
}
void aph_editor_close(APHPlugin *plugin) { plugin->plugin->closeEditor(); }
bool aph_editor_resizable(APHPlugin *plugin) { return plugin->plugin->editorResizable(); }
void aph_editor_constrain(APHPlugin *plugin, int32_t *width, int32_t *height) { plugin->plugin->constrainEditor(*width, *height); }
void aph_editor_set_size(APHPlugin *plugin, int32_t width, int32_t height) { plugin->plugin->setEditorSize(width, height); }
