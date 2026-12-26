// A small C API over VST3 and CLAP plugins for the CPU host.
//
// Threads: everything is called on the main thread, except the functions marked "audio thread".
// The audio thread never waits, locks or allocates here: while the main thread restarts a plugin,
// `aph_render` returns a non-zero status and the caller passes the signal through.
#ifndef C_PLUGIN_HOST_H
#define C_PLUGIN_HOST_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct APHPlugin APHPlugin;

typedef enum {
    APHFormatVST3 = 0,
    APHFormatCLAP = 1,
} APHFormat;

/// A plugin inside a bundle.
typedef struct {
    /// VST3: the class ID as 32 hex digits. CLAP: the plugin ID.
    char id[256];
    char name[256];
    char vendor[256];
    bool instrument;
} APHClassInfo;

typedef struct {
    uint32_t id;
    char name[256];
    char unit[64];
    /// The range in the plugin's own ("plain") units.
    double minimum;
    double maximum;
    /// 0 — continuous, otherwise the number of steps (options − 1).
    int32_t steps;
    bool readOnly;
    bool hidden;
} APHParameterInfo;

/// The plugin asks for another editor size: the callback resizes the window and returns whether it did.
typedef bool (*APHResizeCallback)(void *context, int32_t width, int32_t height);

// MARK: Loading

/// Loads the bundle's code (it stays loaded until the process exits) and lists its plugins.
/// Returns how many there are (at most `capacity` are written), or −1 with a message in `error`.
int32_t aph_list_classes(APHFormat format, const char *path, APHClassInfo *classes, int32_t capacity, char *error, size_t errorSize);

/// Creates a plugin. `classID` as in `APHClassInfo.id`. The plugin isn't active yet.
APHPlugin *aph_create(APHFormat format, const char *path, const char *classID, char *error, size_t errorSize);
/// Tears the plugin down. The handle stays valid: the audio thread may still hold it, and `aph_render` just refuses.
void aph_close(APHPlugin *plugin);
/// Frees the handle: nobody may use it any more.
void aph_free(APHPlugin *plugin);

// MARK: Audio

/// Chooses the channel layout (stereo, then mono variants) and starts processing. Called again to change the rate.
bool aph_activate(APHPlugin *plugin, double sampleRate, int32_t maxFrames, char *error, size_t errorSize);
bool aph_is_active(APHPlugin *plugin);
/// Channels of the main buses: 0, 1 or 2 (a wider bus is used through its first two channels).
int32_t aph_input_channels(APHPlugin *plugin);
int32_t aph_output_channels(APHPlugin *plugin);
bool aph_accepts_midi(APHPlugin *plugin);
uint32_t aph_latency_samples(APHPlugin *plugin);

/// Audio thread. Queues a MIDI 1.0 channel message for the next `aph_render`.
void aph_send_midi(APHPlugin *plugin, uint8_t status, uint8_t data1, uint8_t data2);
/// Audio thread. Processes one block; 0 — `outLeft`/`outRight` are filled, otherwise they must be ignored.
int32_t aph_render(APHPlugin *plugin, float *inLeft, float *inRight, float *outLeft, float *outRight, int32_t frames);

/// Hands the parameter changes made by the plugin's processor to its editor. Call ~10–30 times a second.
void aph_idle(APHPlugin *plugin);

// MARK: State

/// The plugin's whole state; free it with `aph_free_state`. NULL if the plugin gives none.
uint8_t *aph_copy_state(APHPlugin *plugin, size_t *size);
void aph_free_state(uint8_t *state);
bool aph_set_state(APHPlugin *plugin, const uint8_t *state, size_t size);

// MARK: Parameters

int32_t aph_parameter_count(APHPlugin *plugin);
bool aph_parameter_info(APHPlugin *plugin, int32_t index, APHParameterInfo *info);
double aph_parameter_value(APHPlugin *plugin, uint32_t id);
void aph_set_parameter(APHPlugin *plugin, uint32_t id, double value);
bool aph_parameter_text(APHPlugin *plugin, uint32_t id, double value, char *text, size_t textSize);
bool aph_parameter_from_text(APHPlugin *plugin, uint32_t id, const char *text, double *value);

// MARK: Editor

void aph_set_resize_callback(APHPlugin *plugin, APHResizeCallback callback, void *context);
/// Puts the plugin's own editor into `nsView` and returns its size. `false` — the plugin has no editor.
bool aph_editor_open(APHPlugin *plugin, void *nsView, int32_t *width, int32_t *height);
void aph_editor_close(APHPlugin *plugin);
bool aph_editor_resizable(APHPlugin *plugin);
/// Adjusts a size the user drags to to the nearest one the editor allows.
void aph_editor_constrain(APHPlugin *plugin, int32_t *width, int32_t *height);
void aph_editor_set_size(APHPlugin *plugin, int32_t width, int32_t height);

#ifdef __cplusplus
}
#endif

#endif
