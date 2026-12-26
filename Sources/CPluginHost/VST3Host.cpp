// VST3 host: component + edit controller, parameter changes, MIDI, state, IPlugView.
#include "Plugin.hpp"

#include "pluginterfaces/base/ibstream.h"
#include "pluginterfaces/base/ipluginbase.h"
#include "pluginterfaces/gui/iplugview.h"
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivstcomponent.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"
#include "pluginterfaces/vst/ivstevents.h"
#include "pluginterfaces/vst/ivsthostapplication.h"
#include "pluginterfaces/vst/ivstmessage.h"
#include "pluginterfaces/vst/ivstmidicontrollers.h"
#include "pluginterfaces/vst/ivstparameterchanges.h"
#include "pluginterfaces/vst/ivstpluginterfacesupport.h"
#include "pluginterfaces/vst/ivstprocesscontext.h"

#include <algorithm>
#include <map>

using namespace Steinberg;
using namespace Steinberg::Vst;

namespace aph {
namespace {

bool sameID(const TUID a, const TUID b) { return memcmp(a, b, sizeof(TUID)) == 0; }

/// Owning pointer to a COM-like object; `adopt` takes over a reference that already belongs to us.
template <typename T>
class Ref {
public:
    Ref() = default;
    static Ref adopt(T *object) {
        Ref ref;
        ref.object_ = object;
        return ref;
    }
    Ref(const Ref &other) : object_(other.object_) {
        if (object_) object_->addRef();
    }
    Ref(Ref &&other) noexcept : object_(other.object_) { other.object_ = nullptr; }
    Ref &operator=(Ref other) {
        std::swap(object_, other.object_);
        return *this;
    }
    ~Ref() {
        if (object_) object_->release();
    }
    T *get() const { return object_; }
    T *operator->() const { return object_; }
    explicit operator bool() const { return object_ != nullptr; }

private:
    T *object_ = nullptr;
};

template <typename T>
Ref<T> query(FUnknown *object, const TUID id) {
    void *result = nullptr;
    if (!object || object->queryInterface(id, &result) != kResultOk) return {};
    return Ref<T>::adopt(static_cast<T *>(result));
}

/// Reference counting for the host's own objects.
template <typename Interface>
class Counted : public Interface {
public:
    virtual ~Counted() = default;
    uint32 PLUGIN_API addRef() override { return uint32(++references_); }
    uint32 PLUGIN_API release() override {
        const int left = --references_;
        if (left == 0) delete this;
        return uint32(left);
    }

private:
    std::atomic<int> references_{1};
};

/// `queryInterface` for an object with one interface.
#define APH_SINGLE_INTERFACE(Interface)                                     \
    tresult PLUGIN_API queryInterface(const TUID id, void **object) override { \
        if (sameID(id, FUnknown_iid) || sameID(id, Interface##_iid)) {       \
            this->addRef();                                                  \
            *object = static_cast<Interface *>(this);                        \
            return kResultOk;                                                \
        }                                                                    \
        *object = nullptr;                                                   \
        return kNoInterface;                                                 \
    }

std::string utf8(const TChar *text, size_t capacity = 128) {
    size_t length = 0;
    while (length < capacity && text[length]) length++;
    CFStringRef string = CFStringCreateWithCharacters(nullptr, reinterpret_cast<const UniChar *>(text), CFIndex(length));
    if (!string) return {};
    char buffer[1024] = {};
    CFStringGetCString(string, buffer, sizeof buffer, kCFStringEncodingUTF8);
    CFRelease(string);
    return buffer;
}

/// A fixed-size ASCII field of the factory: not necessarily terminated.
template <size_t Size>
std::string field(const char8 (&text)[Size]) {
    return std::string(text, strnlen(text, Size));
}

void copyUTF16(TChar *target, size_t capacity, const char *text) {
    memset(target, 0, capacity * sizeof(TChar));
    CFStringRef string = CFStringCreateWithCString(nullptr, text, kCFStringEncodingUTF8);
    if (!string) return;
    const CFIndex length = std::min(CFStringGetLength(string), CFIndex(capacity) - 1);
    CFStringGetCharacters(string, CFRangeMake(0, length), reinterpret_cast<UniChar *>(target));
    CFRelease(string);
}

std::string hex(const TUID id) {
    std::string text;
    char buffer[3];
    for (int i = 0; i < 16; i++) {
        snprintf(buffer, sizeof buffer, "%02X", uint8_t(id[i]));
        text += buffer;
    }
    return text;
}

bool parseHex(const char *text, TUID id) {
    if (strlen(text) != 32) return false;
    for (int i = 0; i < 16; i++) {
        unsigned byte = 0;
        if (sscanf(text + i * 2, "%2x", &byte) != 1) return false;
        id[i] = char(byte);
    }
    return true;
}

// MARK: - Objects the plugin gets from the host

class MemoryStream final : public Counted<IBStream> {
public:
    MemoryStream() = default;
    MemoryStream(const uint8_t *data, size_t size) : data(data, data + size) {}
    APH_SINGLE_INTERFACE(IBStream)

    tresult PLUGIN_API read(void *buffer, int32 count, int32 *done) override {
        const int64 left = std::max<int64>(0, int64(data.size()) - position_);
        const int32 taken = int32(std::min<int64>(std::max<int32>(count, 0), left));
        if (taken > 0) memcpy(buffer, data.data() + position_, size_t(taken));
        position_ += taken;
        if (done) *done = taken;
        return kResultOk;
    }
    tresult PLUGIN_API write(void *buffer, int32 count, int32 *done) override {
        if (count < 0) return kInvalidArgument;
        if (position_ + count > int64(data.size())) data.resize(size_t(position_ + count));
        if (count > 0) memcpy(data.data() + position_, buffer, size_t(count));
        position_ += count;
        if (done) *done = count;
        return kResultOk;
    }
    tresult PLUGIN_API seek(int64 offset, int32 mode, int64 *result) override {
        const int64 base = mode == kIBSeekSet ? 0 : mode == kIBSeekCur ? position_ : int64(data.size());
        if (base + offset < 0) return kInvalidArgument;
        position_ = base + offset;
        if (result) *result = position_;
        return kResultOk;
    }
    tresult PLUGIN_API tell(int64 *result) override {
        if (!result) return kInvalidArgument;
        *result = position_;
        return kResultOk;
    }

    std::vector<uint8_t> data;

private:
    int64 position_ = 0;
};

class Attributes final : public Counted<IAttributeList> {
public:
    APH_SINGLE_INTERFACE(IAttributeList)

    tresult PLUGIN_API setInt(AttrID id, int64 value) override { return put(id, {Value::Int, value, 0, {}}); }
    tresult PLUGIN_API getInt(AttrID id, int64 &value) override {
        const Value *found = find(id, Value::Int);
        if (!found) return kResultFalse;
        value = found->integer;
        return kResultOk;
    }
    tresult PLUGIN_API setFloat(AttrID id, double value) override { return put(id, {Value::Float, 0, value, {}}); }
    tresult PLUGIN_API getFloat(AttrID id, double &value) override {
        const Value *found = find(id, Value::Float);
        if (!found) return kResultFalse;
        value = found->number;
        return kResultOk;
    }
    tresult PLUGIN_API setString(AttrID id, const TChar *text) override {
        if (!text) return kInvalidArgument;
        size_t length = 0;
        while (text[length]) length++;
        const auto *bytes = reinterpret_cast<const uint8_t *>(text);
        return put(id, {Value::String, 0, 0, {bytes, bytes + (length + 1) * sizeof(TChar)}});
    }
    tresult PLUGIN_API getString(AttrID id, TChar *text, uint32 size) override {
        const Value *found = find(id, Value::String);
        if (!found || !text || size < sizeof(TChar)) return kResultFalse;
        const size_t bytes = std::min<size_t>(found->bytes.size(), size - size % sizeof(TChar));
        memcpy(text, found->bytes.data(), bytes);
        text[bytes / sizeof(TChar) - 1] = 0;
        return kResultOk;
    }
    tresult PLUGIN_API setBinary(AttrID id, const void *data, uint32 size) override {
        if (!data && size > 0) return kInvalidArgument;
        const auto *bytes = static_cast<const uint8_t *>(data);
        return put(id, {Value::Binary, 0, 0, {bytes, bytes + size}});
    }
    tresult PLUGIN_API getBinary(AttrID id, const void *&data, uint32 &size) override {
        const Value *found = find(id, Value::Binary);
        if (!found) return kResultFalse;
        data = found->bytes.data();
        size = uint32(found->bytes.size());
        return kResultOk;
    }

private:
    struct Value {
        enum Kind { Int, Float, String, Binary } kind;
        int64 integer;
        double number;
        std::vector<uint8_t> bytes;
    };
    tresult put(AttrID id, Value value) {
        if (!id) return kInvalidArgument;
        values_[id] = std::move(value);
        return kResultOk;
    }
    const Value *find(AttrID id, Value::Kind kind) const {
        if (!id) return nullptr;
        const auto found = values_.find(id);
        return found != values_.end() && found->second.kind == kind ? &found->second : nullptr;
    }
    std::map<std::string, Value> values_;
};

class Message final : public Counted<IMessage> {
public:
    APH_SINGLE_INTERFACE(IMessage)
    FIDString PLUGIN_API getMessageID() override { return id_.c_str(); }
    void PLUGIN_API setMessageID(FIDString id) override { id_ = id ? id : ""; }
    IAttributeList *PLUGIN_API getAttributes() override { return attributes_.get(); }

private:
    std::string id_;
    Ref<Attributes> attributes_ = Ref<Attributes>::adopt(new Attributes);
};

/// The host as the plugin sees it. One for the whole process, never destroyed.
class HostApplication final : public IHostApplication, public IPlugInterfaceSupport {
public:
    static HostApplication &shared() {
        static auto *host = new HostApplication;
        return *host;
    }
    FUnknown *unknown() { return static_cast<IHostApplication *>(this); }

    tresult PLUGIN_API queryInterface(const TUID id, void **object) override {
        if (sameID(id, FUnknown_iid) || sameID(id, IHostApplication_iid)) {
            *object = static_cast<IHostApplication *>(this);
            return kResultOk;
        }
        if (sameID(id, IPlugInterfaceSupport_iid)) {
            *object = static_cast<IPlugInterfaceSupport *>(this);
            return kResultOk;
        }
        *object = nullptr;
        return kNoInterface;
    }
    uint32 PLUGIN_API addRef() override { return 1; }
    uint32 PLUGIN_API release() override { return 1; }

    tresult PLUGIN_API getName(String128 name) override {
        copyUTF16(name, 128, "Apollo Mixer");
        return kResultOk;
    }
    tresult PLUGIN_API createInstance(TUID cid, TUID id, void **object) override {
        if (sameID(cid, IMessage_iid) && sameID(id, IMessage_iid)) {
            *object = static_cast<IMessage *>(new Message);
            return kResultOk;
        }
        if (sameID(cid, IAttributeList_iid) && sameID(id, IAttributeList_iid)) {
            *object = static_cast<IAttributeList *>(new Attributes);
            return kResultOk;
        }
        *object = nullptr;
        return kResultFalse;
    }
    tresult PLUGIN_API isPlugInterfaceSupported(const TUID id) override {
        for (const TUID *known : {&IComponent_iid, &IAudioProcessor_iid, &IEditController_iid, &IConnectionPoint_iid, &IMidiMapping_iid}) {
            if (sameID(id, *known)) return kResultTrue;
        }
        return kResultFalse;
    }
};

// MARK: - Objects used inside `process`: preallocated, owned by the plugin object, not counted

#define APH_UNCOUNTED(Interface)                                             \
    tresult PLUGIN_API queryInterface(const TUID id, void **object) override { \
        if (sameID(id, FUnknown_iid) || sameID(id, Interface##_iid)) {       \
            *object = static_cast<Interface *>(this);                        \
            return kResultOk;                                                \
        }                                                                    \
        *object = nullptr;                                                   \
        return kNoInterface;                                                 \
    }                                                                        \
    uint32 PLUGIN_API addRef() override { return 1; }                        \
    uint32 PLUGIN_API release() override { return 1; }

class ValueQueue final : public IParamValueQueue {
public:
    static constexpr int kMaxPoints = 32;
    APH_UNCOUNTED(IParamValueQueue)

    void reset(ParamID id) {
        id_ = id;
        count_ = 0;
    }
    ParamID PLUGIN_API getParameterId() override { return id_; }
    int32 PLUGIN_API getPointCount() override { return count_; }
    tresult PLUGIN_API getPoint(int32 index, int32 &offset, ParamValue &value) override {
        if (index < 0 || index >= count_) return kResultFalse;
        offset = offsets_[index];
        value = values_[index];
        return kResultOk;
    }
    tresult PLUGIN_API addPoint(int32 offset, ParamValue value, int32 &index) override {
        // When full, the last point is replaced: the final value matters most.
        index = count_ < kMaxPoints ? count_++ : kMaxPoints - 1;
        offsets_[index] = offset;
        values_[index] = value;
        return kResultOk;
    }

private:
    ParamID id_ = 0;
    int32 count_ = 0;
    int32 offsets_[kMaxPoints] = {};
    ParamValue values_[kMaxPoints] = {};
};

class ParameterChanges final : public IParameterChanges {
public:
    static constexpr int kMaxQueues = 256;
    APH_UNCOUNTED(IParameterChanges)

    void clear() { count_ = 0; }
    int32 PLUGIN_API getParameterCount() override { return count_; }
    IParamValueQueue *PLUGIN_API getParameterData(int32 index) override {
        return index >= 0 && index < count_ ? &queues_[index] : nullptr;
    }
    IParamValueQueue *PLUGIN_API addParameterData(const ParamID &id, int32 &index) override {
        for (index = 0; index < count_; index++) {
            if (queues_[index].getParameterId() == id) return &queues_[index];
        }
        if (count_ == kMaxQueues) return nullptr;
        index = count_++;
        queues_[index].reset(id);
        return &queues_[index];
    }
    /// `false` — there is no room in this block.
    bool add(ParamID id, ParamValue value, int32 lastFrame) {
        int32 index = 0;
        IParamValueQueue *queue = addParameterData(id, index);
        if (!queue) return false;
        queue->addPoint(std::min(queue->getPointCount(), lastFrame), value, index);
        return true;
    }

private:
    int32 count_ = 0;
    ValueQueue queues_[kMaxQueues];
};

class EventList final : public IEventList {
public:
    static constexpr int kMaxEvents = 2048;
    APH_UNCOUNTED(IEventList)

    void clear() { count_ = 0; }
    int32 PLUGIN_API getEventCount() override { return count_; }
    tresult PLUGIN_API getEvent(int32 index, Event &event) override {
        if (index < 0 || index >= count_) return kResultFalse;
        event = events_[index];
        return kResultOk;
    }
    tresult PLUGIN_API addEvent(Event &event) override {
        if (count_ == kMaxEvents) return kResultFalse;
        events_[count_++] = event;
        return kResultOk;
    }

private:
    int32 count_ = 0;
    Event events_[kMaxEvents];
};

// MARK: - Plugin factory

using BundleEntry = bool (*)(CFBundleRef);

IPluginFactory *factory(const char *path, std::string &error) {
    static std::map<std::string, IPluginFactory *> factories;
    if (auto found = factories.find(path); found != factories.end()) return found->second;
    CFBundleRef bundle = loadBundle(path, error);
    if (!bundle) return nullptr;
    auto *entry = reinterpret_cast<BundleEntry>(CFBundleGetFunctionPointerForName(bundle, CFSTR("bundleEntry")));
    auto *get = reinterpret_cast<GetFactoryProc>(CFBundleGetFunctionPointerForName(bundle, CFSTR("GetPluginFactory")));
    if (!get || (entry && !entry(bundle))) {
        error = "this is not a working VST3 plugin";
        return nullptr;
    }
    IPluginFactory *result = get();
    if (!result) {
        error = "the VST3 plugin has no factory";
        return nullptr;
    }
    if (auto extended = query<IPluginFactory3>(result, IPluginFactory3_iid)) extended->setHostContext(HostApplication::shared().unknown());
    factories[path] = result;
    return result;
}

// MARK: - Plugin

class VST3Plugin;

/// The plugin's editor and controller talk to the host through this. The plugin may keep it longer than it should,
/// so the owner is cleared when the plugin is torn down.
class ComponentHandler final : public IComponentHandler, public IComponentHandler2 {
public:
    explicit ComponentHandler(VST3Plugin *owner) : owner(owner) {}

    tresult PLUGIN_API queryInterface(const TUID id, void **object) override {
        if (sameID(id, FUnknown_iid) || sameID(id, IComponentHandler_iid)) {
            *object = static_cast<IComponentHandler *>(this);
        } else if (sameID(id, IComponentHandler2_iid)) {
            *object = static_cast<IComponentHandler2 *>(this);
        } else {
            *object = nullptr;
            return kNoInterface;
        }
        addRef();
        return kResultOk;
    }
    uint32 PLUGIN_API addRef() override { return uint32(++references_); }
    uint32 PLUGIN_API release() override {
        const int left = --references_;
        if (left == 0) delete this;
        return uint32(left);
    }

    tresult PLUGIN_API beginEdit(ParamID) override { return kResultOk; }
    tresult PLUGIN_API performEdit(ParamID id, ParamValue value) override;
    tresult PLUGIN_API endEdit(ParamID) override { return kResultOk; }
    tresult PLUGIN_API restartComponent(int32 flags) override;

    tresult PLUGIN_API setDirty(TBool) override { return kResultOk; }
    tresult PLUGIN_API requestOpenEditor(FIDString) override { return kResultFalse; }
    tresult PLUGIN_API startGroupEdit() override { return kResultOk; }
    tresult PLUGIN_API finishGroupEdit() override { return kResultOk; }

    /// Main thread.
    VST3Plugin *owner;

private:
    /// Runs `body(owner)` on the main thread: at once if we are on it.
    template <typename Body>
    void onMain(Body body) {
        if (pthread_main_np()) {
            if (owner) body(owner);
            return;
        }
        addRef();
        dispatch_async(dispatch_get_main_queue(), ^{
            if (owner) body(owner);
            release();
        });
    }
    virtual ~ComponentHandler() = default;
    std::atomic<int> references_{1};
};

class PlugFrame final : public Counted<IPlugFrame> {
public:
    explicit PlugFrame(VST3Plugin *owner) : owner(owner) {}
    APH_SINGLE_INTERFACE(IPlugFrame)
    tresult PLUGIN_API resizeView(IPlugView *view, ViewRect *size) override;
    VST3Plugin *owner;
};

class VST3Plugin final : public Plugin {
public:
    ~VST3Plugin() override { close(); }

    bool load(const char *path, const char *classID, std::string &error) {
        IPluginFactory *factory = aph::factory(path, error);
        if (!factory) return false;
        TUID cid;
        if (!parseHex(classID, cid)) {
            error = "wrong VST3 class ID";
            return false;
        }
        FUnknown *context = HostApplication::shared().unknown();

        void *object = nullptr;
        if (factory->createInstance(cid, IComponent_iid, &object) != kResultOk || !object) {
            error = "the plugin was not created (is it installed and licensed?)";
            return false;
        }
        component_ = Ref<IComponent>::adopt(static_cast<IComponent *>(object));
        if (component_->initialize(context) != kResultOk) {
            component_ = {};
            error = "the plugin failed to initialize";
            return false;
        }
        processor_ = query<IAudioProcessor>(component_.get(), IAudioProcessor_iid);
        if (!processor_) {
            error = "the plugin doesn't process audio";
            return false;
        }

        // The controller is either the same object or a separate class.
        controller_ = query<IEditController>(component_.get(), IEditController_iid);
        if (!controller_) {
            TUID controllerID = {};
            object = nullptr;
            if (component_->getControllerClassId(controllerID) == kResultOk
                && factory->createInstance(controllerID, IEditController_iid, &object) == kResultOk && object) {
                controller_ = Ref<IEditController>::adopt(static_cast<IEditController *>(object));
                if (controller_->initialize(context) == kResultOk) {
                    separateController_ = true;
                } else {
                    controller_ = {};
                }
            }
        }
        if (controller_) {
            handler_ = Ref<ComponentHandler>::adopt(new ComponentHandler(this));
            controller_->setComponentHandler(static_cast<IComponentHandler *>(handler_.get()));
            midiMapping_ = query<IMidiMapping>(controller_.get(), IMidiMapping_iid);
            if (separateController_) {
                componentPoint_ = query<IConnectionPoint>(component_.get(), IConnectionPoint_iid);
                controllerPoint_ = query<IConnectionPoint>(controller_.get(), IConnectionPoint_iid);
                if (componentPoint_ && controllerPoint_) {
                    componentPoint_->connect(controllerPoint_.get());
                    controllerPoint_->connect(componentPoint_.get());
                }
            }
            auto stream = Ref<MemoryStream>::adopt(new MemoryStream);
            if (component_->getState(stream.get()) == kResultOk) {
                stream->seek(0, IBStream::kIBSeekSet, nullptr);
                controller_->setComponentState(stream.get());
            }
        }
        acceptsMIDI_ = component_->getBusCount(kEvent, kInput) > 0;
        return true;
    }

    // MARK: Editor and controller callbacks (main thread)

    void edited(ParamID id, ParamValue value) { queueParameter({id, value, nullptr}); }

    void restartRequested(int32 flags) {
        const bool layout = flags & (kReloadComponent | kIoChanged);
        const bool latency = flags & kLatencyChanged;
        const bool midi = flags & kMidiCCAssignmentChanged;
        if (!layout && !latency && !midi) return;
        // Never from inside the plugin's own call: it may hold its locks.
        later([this, layout, latency, midi] {
            if (!active()) return;
            // Restarting interrupts the sound, so an unchanged latency isn't a reason.
            if (layout || (latency && processor_->getLatencySamples() != latency_)) {
                restart();
            } else if (midi) {
                readMIDIMapping();
            }
        });
    }

    tresult resizeRequested(IPlugView *view, ViewRect *size) {
        if (!size || !view || view != view_.get() || !resizeCallback) return kResultFalse;
        const ViewRect wanted = *size;
        resizing_ = true;
        const bool accepted = resizeCallback(resizeContext, wanted.getWidth(), wanted.getHeight());
        resizing_ = false;
        if (!accepted) return kResultFalse;
        ViewRect applied(0, 0, wanted.getWidth(), wanted.getHeight());
        view->onSize(&applied);
        return kResultTrue;
    }

    void idle() override {
        while (const ParameterChange *change = toEditor_.front()) {
            const ParameterChange copy = *change;
            toEditor_.pop();
            if (controller_) controller_->setParamNormalized(copy.id, copy.value);
        }
    }

    // MARK: State

    // Layout: "APV3", component size (UInt32, little-endian), component state, controller state.
    bool getState(std::vector<uint8_t> &state) override {
        if (!component_) return false;
        settle();
        auto component = Ref<MemoryStream>::adopt(new MemoryStream);
        if (component_->getState(component.get()) != kResultOk) return false;
        auto controller = Ref<MemoryStream>::adopt(new MemoryStream);
        if (controller_ && separateController_ && controller_->getState(controller.get()) != kResultOk) controller->data.clear();
        const uint32_t size = CFSwapInt32HostToLittle(uint32_t(component->data.size()));
        const auto *sizeBytes = reinterpret_cast<const uint8_t *>(&size);
        state.assign(kMagic, kMagic + 4);
        state.insert(state.end(), sizeBytes, sizeBytes + 4);
        state.insert(state.end(), component->data.begin(), component->data.end());
        state.insert(state.end(), controller->data.begin(), controller->data.end());
        return true;
    }

    bool setState(const uint8_t *state, size_t size) override {
        if (!component_ || size < 8 || memcmp(state, kMagic, 4) != 0) return false;
        uint32_t componentSize = 0;
        memcpy(&componentSize, state + 4, 4);
        componentSize = CFSwapInt32LittleToHost(componentSize);
        if (componentSize > size - 8) return false;
        // Edits made before the state must not land on top of it.
        settle();
        auto component = Ref<MemoryStream>::adopt(new MemoryStream(state + 8, componentSize));
        const bool ok = component_->setState(component.get()) == kResultOk;
        if (controller_) {
            component->seek(0, IBStream::kIBSeekSet, nullptr);
            controller_->setComponentState(component.get());
            if (separateController_ && size > 8 + componentSize) {
                auto controller = Ref<MemoryStream>::adopt(new MemoryStream(state + 8 + componentSize, size - 8 - componentSize));
                controller_->setState(controller.get());
            }
        }
        return ok;
    }

    // MARK: Parameters

    int32_t parameterCount() override { return controller_ ? controller_->getParameterCount() : 0; }

    bool parameterInfo(int32_t index, APHParameterInfo &info) override {
        ParameterInfo source = {};
        if (!controller_ || controller_->getParameterInfo(index, source) != kResultOk) return false;
        info.id = source.id;
        copyText(info.name, sizeof info.name, utf8(source.title));
        copyText(info.unit, sizeof info.unit, utf8(source.units));
        info.minimum = controller_->normalizedParamToPlain(source.id, 0);
        info.maximum = controller_->normalizedParamToPlain(source.id, 1);
        info.steps = source.stepCount;
        info.readOnly = source.flags & ParameterInfo::kIsReadOnly;
        info.hidden = source.flags & (ParameterInfo::kIsHidden | ParameterInfo::kIsProgramChange);
        return true;
    }

    double parameterValue(uint32_t id) override {
        return controller_ ? controller_->normalizedParamToPlain(id, controller_->getParamNormalized(id)) : 0;
    }

    void setParameter(uint32_t id, double value) override {
        if (!controller_) return;
        const ParamValue normalized = std::clamp(controller_->plainParamToNormalized(id, value), 0.0, 1.0);
        controller_->setParamNormalized(id, normalized);
        queueParameter({id, normalized, nullptr});
    }

    bool parameterText(uint32_t id, double value, std::string &text) override {
        String128 buffer = {};
        if (!controller_ || controller_->getParamStringByValue(id, controller_->plainParamToNormalized(id, value), buffer) != kResultOk) return false;
        text = utf8(buffer);
        return true;
    }

    bool parameterFromText(uint32_t id, const char *text, double &value) override {
        String128 buffer;
        copyUTF16(buffer, 128, text);
        ParamValue normalized = 0;
        if (!controller_ || controller_->getParamValueByString(id, buffer, normalized) != kResultOk) return false;
        value = controller_->normalizedParamToPlain(id, normalized);
        return true;
    }

    // MARK: Editor

    bool openEditor(void *parent, int32_t &width, int32_t &height) override {
        closeEditor();
        if (!controller_) return false;
        auto view = Ref<IPlugView>::adopt(controller_->createView(ViewType::kEditor));
        if (!view || view->isPlatformTypeSupported(kPlatformTypeNSView) != kResultTrue) return false;
        view_ = view;
        frame_ = Ref<PlugFrame>::adopt(new PlugFrame(this));
        view_->setFrame(frame_.get());
        if (view_->attached(parent, kPlatformTypeNSView) != kResultOk) {
            detachView(false);
            return false;
        }
        ViewRect size;
        if (view_->getSize(&size) == kResultOk) {
            width = size.getWidth();
            height = size.getHeight();
        }
        return true;
    }

    void closeEditor() override {
        if (view_) detachView(true);
    }

    bool editorResizable() override { return view_ && view_->canResize() == kResultTrue; }

    void constrainEditor(int32_t &width, int32_t &height) override {
        if (!view_) return;
        ViewRect rect(0, 0, width, height);
        if (view_->checkSizeConstraint(&rect) != kResultTrue) return;
        width = rect.getWidth();
        height = rect.getHeight();
    }

    void setEditorSize(int32_t width, int32_t height) override {
        // While the plugin itself resizes the window, `resizeRequested` reports the size to it.
        if (!view_ || resizing_) return;
        ViewRect rect(0, 0, width, height);
        view_->onSize(&rect);
    }

protected:
    // MARK: Start and stop (the gate is closed)

    bool start(double sampleRate, int32_t maxFrames, std::string &error) override {
        if (!component_) return false;
        const int inputs = component_->getBusCount(kAudio, kInput);
        const int outputs = component_->getBusCount(kAudio, kOutput);
        if (outputs == 0) {
            error = "the plugin has no audio output";
            return false;
        }
        chooseArrangement(inputs, outputs);

        ProcessSetup setup = {kRealtime, kSample32, maxFrames, sampleRate};
        if (processor_->setupProcessing(setup) != kResultOk) {
            error = "the plugin refused the sample rate or the buffer size";
            return false;
        }
        // Only the main buses are used: side chains and extra outputs stay off.
        for (int i = 0; i < inputs; i++) component_->activateBus(kAudio, kInput, i, i == 0);
        for (int i = 0; i < outputs; i++) component_->activateBus(kAudio, kOutput, i, i == 0);
        if (acceptsMIDI_) component_->activateBus(kEvent, kInput, 0, true);

        silence_.assign(size_t(maxFrames), 0);
        trash_.assign(size_t(maxFrames), 0);
        prepareBuses(inputs, kInput, silence_.data(), inputBuses_, inputPointers_);
        prepareBuses(outputs, kOutput, trash_.data(), outputBuses_, outputPointers_);
        inputChannels_ = inputs > 0 ? std::min(2, int(inputBuses_[0].numChannels)) : 0;
        outputChannels_ = std::min(2, int(outputBuses_[0].numChannels));
        if (outputChannels_ == 0) {
            error = "the plugin has no audio output";
            return false;
        }

        context_ = {};
        context_.state = ProcessContext::kTempoValid | ProcessContext::kTimeSigValid | ProcessContext::kContTimeValid
            | ProcessContext::kProjectTimeMusicValid | ProcessContext::kSystemTimeValid;
        context_.sampleRate = sampleRate;
        context_.tempo = 120;
        context_.timeSigNumerator = 4;
        context_.timeSigDenominator = 4;

        memset(heldNotes_, 0, sizeof heldNotes_);
        readMIDIMapping();
        if (component_->setActive(true) != kResultOk) {
            error = "the plugin did not start";
            return false;
        }
        // Many plugins answer "not implemented" here, which is fine.
        processor_->setProcessing(true);
        latency_ = processor_->getLatencySamples();
        return true;
    }

    void stop() override {
        processor_->setProcessing(false);
        component_->setActive(false);
    }

    void unload() override {
        if (handler_) handler_->owner = nullptr;
        if (componentPoint_ && controllerPoint_) {
            componentPoint_->disconnect(controllerPoint_.get());
            controllerPoint_->disconnect(componentPoint_.get());
        }
        componentPoint_ = {};
        controllerPoint_ = {};
        midiMapping_ = {};
        if (controller_) {
            controller_->setComponentHandler(nullptr);
            if (separateController_) controller_->terminate();
        }
        controller_ = {};
        handler_ = {};
        processor_ = {};
        if (component_) component_->terminate();
        component_ = {};
    }

    void flush() override {
        // A short silent block: some plugins ignore changes in a block without samples.
        const int frames = std::min(32, int(maxFrames_));
        float left[32] = {}, right[32] = {}, outLeft[32], outRight[32];
        inputEvents_.clear();
        run(left, right, outLeft, outRight, frames);
    }

    // MARK: Audio thread

    int process(float *inLeft, float *inRight, float *outLeft, float *outRight, int frames) override {
        inputChanges_.clear();
        inputEvents_.clear();
        for (int i = 0; i < midiCount_; i++) translate(midi_[i], frames);
        return run(inLeft, inRight, outLeft, outRight, frames, false);
    }

private:
    static constexpr uint8_t kMagic[4] = {'A', 'P', 'V', '3'};
    static constexpr int kControllers = kCountCtrlNumber;

    int run(float *inLeft, float *inRight, float *outLeft, float *outRight, int frames, bool clear = true) {
        if (clear) inputChanges_.clear();
        while (const ParameterChange *change = toProcessor_.front()) {
            // What doesn't fit stays in the queue for the next block.
            if (!inputChanges_.add(change->id, change->value, frames - 1)) break;
            toProcessor_.pop();
        }
        outputChanges_.clear();
        outputEvents_.clear();

        const size_t bytes = size_t(frames) * sizeof(float);
        memset(silence_.data(), 0, bytes);
        memset(outLeft, 0, bytes);
        memset(outRight, 0, bytes);
        if (inputChannels_ > 0) inputBuses_[0].channelBuffers32[0] = inLeft;
        if (inputChannels_ > 1) inputBuses_[0].channelBuffers32[1] = inRight;
        outputBuses_[0].channelBuffers32[0] = outLeft;
        if (outputChannels_ > 1) outputBuses_[0].channelBuffers32[1] = outRight;
        for (auto &bus : outputBuses_) bus.silenceFlags = 0;

        context_.systemTime = int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
        ProcessData data;
        data.processMode = kRealtime;
        data.symbolicSampleSize = kSample32;
        data.numSamples = frames;
        data.numInputs = int32(inputBuses_.size());
        data.numOutputs = int32(outputBuses_.size());
        data.inputs = inputBuses_.empty() ? nullptr : inputBuses_.data();
        data.outputs = outputBuses_.data();
        data.inputParameterChanges = &inputChanges_;
        data.outputParameterChanges = &outputChanges_;
        data.inputEvents = &inputEvents_;
        data.outputEvents = &outputEvents_;
        data.processContext = &context_;
        const tresult status = processor_->process(data);
        context_.continousTimeSamples += frames;

        for (int32 i = 0; i < outputChanges_.getParameterCount(); i++) {
            IParamValueQueue *queue = outputChanges_.getParameterData(i);
            const int32 count = queue->getPointCount();
            int32 offset = 0;
            ParamValue value = 0;
            if (count > 0 && queue->getPoint(count - 1, offset, value) == kResultOk) toEditor_.push({queue->getParameterId(), value, nullptr});
        }
        return status == kResultOk ? 0 : -1;
    }

    /// MIDI 1.0 → VST3 events. Controllers become parameter changes, as the plugin's mapping says.
    void translate(MIDIMessage message, int frames) {
        const int channel = message.status & 0x0F;
        const int kind = message.status & 0xF0;
        switch (kind) {
        case 0x90:
            if (message.data2 > 0) {
                note(true, channel, message.data1, message.data2);
                break;
            }
            [[fallthrough]];
        case 0x80:
            note(false, channel, message.data1, kind == 0x80 ? message.data2 : 0);
            break;
        case 0xA0: {
            Event event = {};
            event.type = Event::kPolyPressureEvent;
            event.flags = Event::kIsLive;
            event.polyPressure = {int16(channel), int16(message.data1), float(message.data2) / 127.f, -1};
            inputEvents_.addEvent(event);
            break;
        }
        case 0xB0:
            if (message.data1 == kCtrlAllNotesOff || message.data1 == kCtrlAllSoundsOff) {
                // VST3 has no such event: the held notes are released one by one.
                for (int pitch = 0; pitch < 128; pitch++) {
                    if (heldNotes_[channel][pitch]) note(false, channel, pitch, 0);
                }
            }
            controller(channel, message.data1, message.data2 / 127.0, frames);
            break;
        case 0xD0:
            controller(channel, kAfterTouch, message.data1 / 127.0, frames);
            break;
        case 0xE0:
            controller(channel, kPitchBend, double(message.data1 | message.data2 << 7) / 16383.0, frames);
            break;
        default:
            break;
        }
    }

    void note(bool on, int channel, int pitch, int velocity) {
        Event event = {};
        event.flags = Event::kIsLive;
        if (on) {
            event.type = Event::kNoteOnEvent;
            event.noteOn = {int16(channel), int16(pitch), 0, float(velocity) / 127.f, 0, -1};
        } else {
            event.type = Event::kNoteOffEvent;
            event.noteOff = {int16(channel), int16(pitch), float(velocity) / 127.f, -1, 0};
        }
        heldNotes_[channel][pitch] = on;
        inputEvents_.addEvent(event);
    }

    void controller(int channel, int number, double value, int frames) {
        const ParamID id = controllers_[channel][number].load(std::memory_order_relaxed);
        if (id != kNoParamId) inputChanges_.add(id, value, frames - 1);
    }

    // MARK: Main thread

    void readMIDIMapping() {
        for (int channel = 0; channel < 16; channel++) {
            for (int number = 0; number < kControllers; number++) {
                ParamID id = kNoParamId;
                if (!midiMapping_ || midiMapping_->getMidiControllerAssignment(0, int16(channel), CtrlNumber(number), id) != kResultTrue) id = kNoParamId;
                controllers_[channel][number].store(id, std::memory_order_relaxed);
            }
        }
    }

    /// Asks for stereo, then mono → stereo, then mono. Whatever the plugin settles on is read back in `prepareBuses`.
    void chooseArrangement(int inputs, int outputs) {
        std::vector<SpeakerArrangement> in(static_cast<size_t>(inputs)), out(static_cast<size_t>(outputs));
        for (int i = 0; i < inputs; i++) processor_->getBusArrangement(kInput, i, in[size_t(i)]);
        for (int i = 0; i < outputs; i++) processor_->getBusArrangement(kOutput, i, out[size_t(i)]);
        const std::pair<SpeakerArrangement, SpeakerArrangement> variants[] = {
            {SpeakerArr::kStereo, SpeakerArr::kStereo}, {SpeakerArr::kMono, SpeakerArr::kStereo}, {SpeakerArr::kMono, SpeakerArr::kMono}};
        for (const auto &[input, output] : variants) {
            if (inputs > 0) in[0] = input;
            out[0] = output;
            // A copy: the plugin may write its own suggestion into the arrays.
            auto tryIn = in;
            auto tryOut = out;
            if (processor_->setBusArrangements(tryIn.data(), inputs, tryOut.data(), outputs) == kResultTrue) return;
        }
    }

    void prepareBuses(int count, BusDirection direction, float *fallback, std::vector<AudioBusBuffers> &buses, std::vector<std::vector<float *>> &pointers) {
        buses.assign(size_t(count), AudioBusBuffers());
        pointers.assign(size_t(count), {});
        for (int i = 0; i < count; i++) {
            SpeakerArrangement arrangement = 0;
            BusInfo info = {};
            int channels = 0;
            if (processor_->getBusArrangement(direction, i, arrangement) == kResultOk) {
                channels = __builtin_popcountll(arrangement);
            } else if (component_->getBusInfo(kAudio, direction, i, info) == kResultOk) {
                channels = info.channelCount;
            }
            pointers[size_t(i)].assign(size_t(std::max(1, channels)), fallback);
            buses[size_t(i)].numChannels = channels;
            buses[size_t(i)].channelBuffers32 = pointers[size_t(i)].data();
            if (direction == kInput && i > 0) buses[size_t(i)].silenceFlags = channels >= 64 ? ~0ull : (1ull << channels) - 1;
        }
    }

    void detachView(bool attached) {
        if (attached) view_->removed();
        view_->setFrame(nullptr);
        view_ = {};
        if (frame_) frame_->owner = nullptr;
        frame_ = {};
    }

    Ref<IComponent> component_;
    Ref<IAudioProcessor> processor_;
    Ref<IEditController> controller_;
    bool separateController_ = false;
    Ref<ComponentHandler> handler_;
    Ref<IMidiMapping> midiMapping_;
    Ref<IConnectionPoint> componentPoint_;
    Ref<IConnectionPoint> controllerPoint_;
    Ref<IPlugView> view_;
    Ref<PlugFrame> frame_;
    bool resizing_ = false;

    std::vector<AudioBusBuffers> inputBuses_, outputBuses_;
    std::vector<std::vector<float *>> inputPointers_, outputPointers_;
    /// Shared by all unused channels: silence to read, a place to write.
    std::vector<float> silence_, trash_;
    ProcessContext context_ = {};
    ParameterChanges inputChanges_, outputChanges_;
    EventList inputEvents_, outputEvents_;
    bool heldNotes_[16][128] = {};
    std::atomic<ParamID> controllers_[16][kControllers] = {};
    /// Meters and other values the processor reports, for the editor.
    Queue<ParameterChange, 4096> toEditor_;
};

tresult PLUGIN_API ComponentHandler::performEdit(ParamID id, ParamValue value) {
    onMain([id, value](VST3Plugin *plugin) { plugin->edited(id, value); });
    return kResultOk;
}

tresult PLUGIN_API ComponentHandler::restartComponent(int32 flags) {
    onMain([flags](VST3Plugin *plugin) { plugin->restartRequested(flags); });
    return kResultOk;
}

tresult PLUGIN_API PlugFrame::resizeView(IPlugView *view, ViewRect *size) {
    return owner ? owner->resizeRequested(view, size) : kResultFalse;
}

} // namespace

bool listVST3(const char *path, std::vector<APHClassInfo> &classes, std::string &error) {
    IPluginFactory *factory = aph::factory(path, error);
    if (!factory) return false;
    PFactoryInfo factoryInfo;
    factory->getFactoryInfo(&factoryInfo);
    auto extended = query<IPluginFactory2>(factory, IPluginFactory2_iid);
    for (int32 i = 0; i < factory->countClasses(); i++) {
        PClassInfo info;
        if (factory->getClassInfo(i, &info) != kResultOk || field(info.category) != kVstAudioEffectClass) continue;
        APHClassInfo item = {};
        std::string vendor = field(factoryInfo.vendor);
        PClassInfo2 details;
        if (extended && extended->getClassInfo2(i, &details) == kResultOk) {
            if (details.vendor[0]) vendor = field(details.vendor);
            item.instrument = field(details.subCategories).find("Instrument") == 0;
        }
        copyText(item.id, sizeof item.id, hex(info.cid));
        copyText(item.name, sizeof item.name, field(info.name));
        copyText(item.vendor, sizeof item.vendor, vendor);
        classes.push_back(item);
    }
    if (classes.empty()) error = "the file has no VST3 audio plugins";
    return !classes.empty();
}

std::unique_ptr<Plugin> createVST3(const char *path, const char *classID, std::string &error) {
    auto plugin = std::make_unique<VST3Plugin>();
    if (!plugin->load(path, classID, error)) return nullptr;
    return plugin;
}

} // namespace aph
