// What the VST3 and CLAP hosts share: the gate between the main and the audio thread, queues, the interface.
#pragma once

#include "CPluginHost.h"

#include <CoreFoundation/CoreFoundation.h>
#include <array>
#include <atomic>
#include <cstring>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <memory>
#include <pthread.h>
#include <string>
#include <unistd.h>
#include <vector>

namespace aph {

inline void copyText(char *target, size_t size, const std::string &text) {
    if (!target || size == 0) return;
    strlcpy(target, text.c_str(), size);
}

/// Lock-free queue: one writer thread, one reader thread.
template <typename T, uint32_t Capacity>
class Queue {
    static_assert((Capacity & (Capacity - 1)) == 0, "power of two");

public:
    bool push(const T &item) {
        const uint32_t tail = tail_.load(std::memory_order_relaxed);
        if (tail - head_.load(std::memory_order_acquire) == Capacity) return false;
        items_[tail & (Capacity - 1)] = item;
        tail_.store(tail + 1, std::memory_order_release);
        return true;
    }
    /// The next item without taking it: the reader can leave it for the next cycle.
    const T *front() const {
        const uint32_t head = head_.load(std::memory_order_relaxed);
        if (head == tail_.load(std::memory_order_acquire)) return nullptr;
        return &items_[head & (Capacity - 1)];
    }
    void pop() { head_.store(head_.load(std::memory_order_relaxed) + 1, std::memory_order_release); }
    bool empty() const { return head_.load(std::memory_order_acquire) == tail_.load(std::memory_order_acquire); }

private:
    std::array<T, Capacity> items_{};
    std::atomic<uint32_t> head_{0};
    std::atomic<uint32_t> tail_{0};
};

struct ParameterChange {
    uint32_t id = 0;
    double value = 0;
    void *cookie = nullptr;
};

struct MIDIMessage {
    uint8_t status = 0;
    uint8_t data1 = 0;
    uint8_t data2 = 0;
};

class Plugin {
public:
    static constexpr int kMaxMIDI = 1024;

    Plugin() = default;
    Plugin(const Plugin &) = delete;
    Plugin &operator=(const Plugin &) = delete;
    virtual ~Plugin() = default;

    // Main thread.
    bool activate(double sampleRate, int32_t maxFrames, std::string &error);
    void close();
    bool active() const { return active_; }
    int inputChannels() const { return inputChannels_; }
    int outputChannels() const { return outputChannels_; }
    bool acceptsMIDI() const { return acceptsMIDI_; }
    uint32_t latency() const { return latency_; }

    virtual void idle() {}
    virtual bool getState(std::vector<uint8_t> &state) = 0;
    virtual bool setState(const uint8_t *state, size_t size) = 0;

    virtual int32_t parameterCount() = 0;
    virtual bool parameterInfo(int32_t index, APHParameterInfo &info) = 0;
    virtual double parameterValue(uint32_t id) = 0;
    virtual void setParameter(uint32_t id, double value) = 0;
    virtual bool parameterText(uint32_t id, double value, std::string &text) = 0;
    virtual bool parameterFromText(uint32_t id, const char *text, double &value) = 0;

    virtual bool openEditor(void *view, int32_t &width, int32_t &height) = 0;
    virtual void closeEditor() = 0;
    virtual bool editorResizable() = 0;
    virtual void constrainEditor(int32_t &width, int32_t &height) = 0;
    virtual void setEditorSize(int32_t width, int32_t height) = 0;

    APHResizeCallback resizeCallback = nullptr;
    void *resizeContext = nullptr;

    // Audio thread.
    void sendMIDI(MIDIMessage message) {
        if (midiCount_ < kMaxMIDI) midi_[midiCount_++] = message;
    }
    int render(float *inLeft, float *inRight, float *outLeft, float *outRight, int frames);

protected:
    /// While it exists, the audio thread doesn't touch the plugin: `render` refuses instead of waiting.
    /// Main thread only; the audio thread's current block is waited for here.
    class Gate {
    public:
        explicit Gate(Plugin &plugin) : plugin_(plugin) {
            if (plugin_.gateDepth_++ > 0) return;
            plugin_.suspended_.store(true, std::memory_order_seq_cst);
            while (plugin_.rendering_.load(std::memory_order_seq_cst)) usleep(50);
        }
        ~Gate() {
            if (--plugin_.gateDepth_ == 0) plugin_.suspended_.store(!plugin_.active_, std::memory_order_seq_cst);
        }

    private:
        Plugin &plugin_;
    };

    /// Runs `body` on the main thread later, unless the plugin is closed by then. Any thread.
    template <typename Body>
    void later(Body body, int64_t delayMS = 0) {
        std::weak_ptr<const char> alive = alive_;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMS * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (alive.lock() && !closed_) body();
        });
    }

    /// Queues a parameter change for the processor. If no sound is flowing, the processor gets it from the main thread.
    void queueParameter(ParameterChange change);
    /// Waits until the processor has taken the queued changes: before its state is read or replaced.
    void settle();
    /// Stops and starts the plugin on its request (the latency or the buses have changed).
    void restart();
    /// Whether the audio thread is calling the plugin now.
    bool audioLive() const;

    // Implemented by the formats. The gate is closed around all of them except `process`.
    virtual bool start(double sampleRate, int32_t maxFrames, std::string &error) = 0;
    virtual void stop() = 0;
    virtual void unload() = 0;
    /// Delivers the queued parameter changes without sound.
    virtual void flush() = 0;
    /// Audio thread.
    virtual int process(float *inLeft, float *inRight, float *outLeft, float *outRight, int frames) = 0;

    int inputChannels_ = 0;
    int outputChannels_ = 0;
    bool acceptsMIDI_ = false;
    uint32_t latency_ = 0;
    double sampleRate_ = 48000;
    int32_t maxFrames_ = 0;

    Queue<ParameterChange, 4096> toProcessor_;
    /// Audio thread only: messages for the next block.
    MIDIMessage midi_[kMaxMIDI];
    int midiCount_ = 0;

private:
    void flushIfIdle();

    bool active_ = false;
    bool closed_ = false;
    int gateDepth_ = 0;
    bool flushScheduled_ = false;
    std::atomic<bool> suspended_{true};
    std::atomic<bool> rendering_{false};
    std::atomic<uint64_t> lastRender_{0};
    const std::shared_ptr<const char> alive_ = std::make_shared<const char>(0);
};

/// Loads a bundle's executable once per process. NULL with a message on failure.
CFBundleRef loadBundle(const char *path, std::string &error);

bool listVST3(const char *path, std::vector<APHClassInfo> &classes, std::string &error);
bool listCLAP(const char *path, std::vector<APHClassInfo> &classes, std::string &error);
std::unique_ptr<Plugin> createVST3(const char *path, const char *classID, std::string &error);
std::unique_ptr<Plugin> createCLAP(const char *path, const char *classID, std::string &error);

} // namespace aph
