// A gain plugin for the tests: one parameter, 32 samples of reported latency, the state is the gain itself.
#include <clap/clap.h>
#include <stdlib.h>
#include <string.h>

typedef struct { clap_plugin_t plugin; double gain; } Gain;
static Gain *self(const clap_plugin_t *plugin) { return plugin->plugin_data; }

static void take(Gain *gain, const clap_input_events_t *events) {
    for (uint32_t i = 0; i < events->size(events); i++) {
        const clap_event_header_t *event = events->get(events, i);
        if (event->type == CLAP_EVENT_PARAM_VALUE) gain->gain = ((const clap_event_param_value_t *)event)->value;
    }
}

static uint32_t paramCount(const clap_plugin_t *p) { return 1; }
static bool paramInfo(const clap_plugin_t *p, uint32_t index, clap_param_info_t *info) {
    memset(info, 0, sizeof *info);
    info->id = 7;
    strcpy(info->name, "Gain");
    info->max_value = 2;
    info->default_value = 1;
    return index == 0;
}
static bool paramValue(const clap_plugin_t *p, clap_id id, double *value) { *value = self(p)->gain; return id == 7; }
static bool paramText(const clap_plugin_t *p, clap_id id, double value, char *text, uint32_t size) { strlcpy(text, value == 1 ? "unity" : "other", size); return true; }
static bool paramParse(const clap_plugin_t *p, clap_id id, const char *text, double *value) { *value = 1; return strcmp(text, "unity") == 0; }
static void paramFlush(const clap_plugin_t *p, const clap_input_events_t *in, const clap_output_events_t *out) { take(self(p), in); }
static const clap_plugin_params_t params = {paramCount, paramInfo, paramValue, paramText, paramParse, paramFlush};

static bool save(const clap_plugin_t *p, const clap_ostream_t *stream) { return stream->write(stream, &self(p)->gain, 8) == 8; }
static bool load(const clap_plugin_t *p, const clap_istream_t *stream) { return stream->read(stream, &self(p)->gain, 8) == 8; }
static const clap_plugin_state_t state = {save, load};

static uint32_t portCount(const clap_plugin_t *p, bool input) { return 1; }
static bool portInfo(const clap_plugin_t *p, uint32_t index, bool input, clap_audio_port_info_t *info) {
    memset(info, 0, sizeof *info);
    info->flags = CLAP_AUDIO_PORT_IS_MAIN;
    info->channel_count = 2;
    info->port_type = CLAP_PORT_STEREO;
    info->in_place_pair = CLAP_INVALID_ID;
    return true;
}
static const clap_plugin_audio_ports_t ports = {portCount, portInfo};
static uint32_t latencyGet(const clap_plugin_t *p) { return 32; }
static const clap_plugin_latency_t latency = {latencyGet};

static bool init(const clap_plugin_t *p) { return true; }
static void destroy(const clap_plugin_t *p) { free(self(p)); }
static bool activate(const clap_plugin_t *p, double rate, uint32_t min, uint32_t max) { return true; }
static void nothing(const clap_plugin_t *p) {}
static bool start(const clap_plugin_t *p) { return true; }
static clap_process_status process(const clap_plugin_t *p, const clap_process_t *data) {
    take(self(p), data->in_events);
    for (int channel = 0; channel < 2; channel++) {
        for (uint32_t i = 0; i < data->frames_count; i++) {
            data->audio_outputs[0].data32[channel][i] = data->audio_inputs[0].data32[channel][i] * (float)self(p)->gain;
        }
    }
    return CLAP_PROCESS_CONTINUE;
}
static const void *extension(const clap_plugin_t *p, const char *id) {
    if (!strcmp(id, CLAP_EXT_PARAMS)) return &params;
    if (!strcmp(id, CLAP_EXT_STATE)) return &state;
    if (!strcmp(id, CLAP_EXT_AUDIO_PORTS)) return &ports;
    if (!strcmp(id, CLAP_EXT_LATENCY)) return &latency;
    return NULL;
}

static const char *const features[] = {CLAP_PLUGIN_FEATURE_AUDIO_EFFECT, NULL};
static const clap_plugin_descriptor_t descriptor = {CLAP_VERSION_INIT, "test.gain", "Test Gain", "Test", "", "", "", "1", "", features};
static uint32_t count(const clap_plugin_factory_t *f) { return 1; }
static const clap_plugin_descriptor_t *describe(const clap_plugin_factory_t *f, uint32_t index) { return &descriptor; }
static const clap_plugin_t *create(const clap_plugin_factory_t *f, const clap_host_t *host, const char *id) {
    if (strcmp(id, descriptor.id)) return NULL;
    Gain *gain = calloc(1, sizeof *gain);
    gain->gain = 1;
    gain->plugin = (clap_plugin_t){&descriptor, gain, init, destroy, activate, nothing, start, nothing, nothing, process, extension, nothing};
    return &gain->plugin;
}
static const clap_plugin_factory_t factory = {count, describe, create};
static bool entryInit(const char *path) { return true; }
static void entryDeinit(void) {}
static const void *getFactory(const char *id) { return strcmp(id, CLAP_PLUGIN_FACTORY_ID) ? NULL : &factory; }
CLAP_EXPORT const clap_plugin_entry_t clap_entry = {CLAP_VERSION_INIT, entryInit, entryDeinit, getFactory};
