// Shared between the Apollo Mixer app and its loopback HAL driver (Driver/ApolloMixerLoopback).
//
// The driver publishes:
//   - one hidden output device, "send": AL_MAX_SLOTS stereo pairs (slot N = channels 2N+1, 2N+2);
//   - one visible stereo input device per configured slot. What the app plays into a slot of the send
//     device comes out of that slot's input device (Discord, Voice Memos, OBS… record it).
// Slot 0 is the Stream mix, slots 1… are the CPU chains.
#ifndef APOLLO_LOOPBACK_H
#define APOLLO_LOOPBACK_H

#include <stdint.h>

#define AL_BUNDLE_ID "local.apollomixer.loopback"
#define AL_DRIVER_NAME "ApolloMixerLoopback.driver"
#define AL_SEND_DEVICE_UID "ApolloMixerLoopback:send"
#define AL_DEVICE_UID_PREFIX "ApolloMixerLoopback:"
#define AL_STREAM_DEVICE_UID "ApolloMixerLoopback:stream"
#define AL_MANUFACTURER "Apollo Mixer"

/// Stereo pairs of the send device: the Stream mix plus 16 chains.
#define AL_MAX_SLOTS 17

/// Custom property of the plug-in object, a CFPropertyList:
/// { "devices": [ { "slot": <int>, "uid": <string>, "name": <string> }, … ] }.
/// Setting it publishes, renames and removes the input devices; the driver keeps it across restarts.
#define AL_CONFIG_SELECTOR 0x414D6366 /* 'AMcf' */

/// Atomics for the app's lock-free ring (Swift on macOS 14 has no Synchronization.Atomic).
static inline int64_t al_atomic_load_i64(const int64_t *value) {
    return __atomic_load_n(value, __ATOMIC_ACQUIRE);
}

static inline void al_atomic_store_i64(int64_t *value, int64_t newValue) {
    __atomic_store_n(value, newValue, __ATOMIC_RELEASE);
}

#endif
