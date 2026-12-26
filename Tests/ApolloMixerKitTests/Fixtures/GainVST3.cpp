// A gain plugin for the tests: component and controller in one object, one parameter ("Gain", 0…200 %),
// 32 samples of reported latency. A held note mutes it, which shows that MIDI arrives.
#include "pluginterfaces/base/ibstream.h"
#include "pluginterfaces/base/ipluginbase.h"
#include "pluginterfaces/gui/iplugview.h"
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivstcomponent.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"
#include "pluginterfaces/vst/ivstevents.h"
#include "pluginterfaces/vst/ivstparameterchanges.h"
#include <cmath>
#include <cstring>

using namespace Steinberg;
using namespace Steinberg::Vst;

static const TUID kGainID = INLINE_UID(0x01020304, 0x05060708, 0x090A0B0C, 0x0D0E0F10);
static bool same(const TUID a, const TUID b) { return memcmp(a, b, 16) == 0; }

class Gain final : public IComponent, public IAudioProcessor, public IEditController {
public:
    tresult PLUGIN_API queryInterface(const TUID id, void **object) override {
        *object = nullptr;
        if (same(id, FUnknown_iid) || same(id, IPluginBase_iid) || same(id, IComponent_iid)) *object = static_cast<IComponent *>(this);
        if (same(id, IAudioProcessor_iid)) *object = static_cast<IAudioProcessor *>(this);
        if (same(id, IEditController_iid)) *object = static_cast<IEditController *>(this);
        if (!*object) return kNoInterface;
        references++;
        return kResultOk;
    }
    uint32 PLUGIN_API addRef() override { return ++references; }
    uint32 PLUGIN_API release() override {
        const uint32 left = --references;
        if (!left) delete this;
        return left;
    }
    tresult PLUGIN_API initialize(FUnknown *) override { return kResultOk; }
    tresult PLUGIN_API terminate() override { return kResultOk; }

    tresult PLUGIN_API getControllerClassId(TUID) override { return kNotImplemented; }
    tresult PLUGIN_API setIoMode(IoMode) override { return kNotImplemented; }
    int32 PLUGIN_API getBusCount(MediaType type, BusDirection direction) override { return type == kAudio || direction == kInput ? 1 : 0; }
    tresult PLUGIN_API getBusInfo(MediaType, BusDirection, int32, BusInfo &) override { return kNotImplemented; }
    tresult PLUGIN_API getRoutingInfo(RoutingInfo &, RoutingInfo &) override { return kNotImplemented; }
    tresult PLUGIN_API activateBus(MediaType, BusDirection, int32, TBool) override { return kResultOk; }
    tresult PLUGIN_API setActive(TBool) override { return kResultOk; }
    tresult PLUGIN_API setState(IBStream *stream) override { return stream->read(&processed, 8, nullptr); }
    tresult PLUGIN_API getState(IBStream *stream) override { return stream->write(&processed, 8, nullptr); }

    tresult PLUGIN_API setBusArrangements(SpeakerArrangement *in, int32, SpeakerArrangement *out, int32) override {
        return in[0] == SpeakerArr::kStereo && out[0] == SpeakerArr::kStereo ? kResultTrue : kResultFalse;
    }
    tresult PLUGIN_API getBusArrangement(BusDirection, int32, SpeakerArrangement &arrangement) override {
        arrangement = SpeakerArr::kStereo;
        return kResultOk;
    }
    tresult PLUGIN_API canProcessSampleSize(int32) override { return kResultTrue; }
    uint32 PLUGIN_API getLatencySamples() override { return 32; }
    tresult PLUGIN_API setupProcessing(ProcessSetup &) override { return kResultOk; }
    tresult PLUGIN_API setProcessing(TBool) override { return kNotImplemented; }
    uint32 PLUGIN_API getTailSamples() override { return 0; }
    tresult PLUGIN_API process(ProcessData &data) override {
        for (int32 i = 0; i < data.inputParameterChanges->getParameterCount(); i++) {
            IParamValueQueue *queue = data.inputParameterChanges->getParameterData(i);
            int32 offset;
            if (queue->getParameterId() == 7) queue->getPoint(queue->getPointCount() - 1, offset, processed);
        }
        for (int32 i = 0; i < data.inputEvents->getEventCount(); i++) {
            Event event;
            data.inputEvents->getEvent(i, event);
            if (event.type == Event::kNoteOnEvent) held++;
            if (event.type == Event::kNoteOffEvent) held--;
        }
        const float gain = held > 0 ? 0 : float(processed * 2);
        for (int channel = 0; channel < 2; channel++) {
            for (int32 i = 0; i < data.numSamples; i++) {
                data.outputs[0].channelBuffers32[channel][i] = data.inputs[0].channelBuffers32[channel][i] * gain;
            }
        }
        return kResultOk;
    }

    tresult PLUGIN_API setComponentState(IBStream *stream) override { return stream->read(&shown, 8, nullptr); }
    int32 PLUGIN_API getParameterCount() override { return 1; }
    tresult PLUGIN_API getParameterInfo(int32, ParameterInfo &info) override {
        info = {};
        info.id = 7;
        const char16_t title[] = u"Gain", unit[] = u"%";
        memcpy(info.title, title, sizeof title);
        memcpy(info.units, unit, sizeof unit);
        info.defaultNormalizedValue = 0.5;
        return kResultOk;
    }
    tresult PLUGIN_API getParamStringByValue(ParamID, ParamValue value, String128 text) override {
        const char16_t unity[] = u"unity", other[] = u"other";
        memcpy(text, value == 0.5 ? unity : other, sizeof unity);
        return kResultOk;
    }
    tresult PLUGIN_API getParamValueByString(ParamID, TChar *text, ParamValue &value) override {
        value = 0.5;
        return text[0] == 'u' ? kResultOk : kResultFalse;
    }
    ParamValue PLUGIN_API normalizedParamToPlain(ParamID, ParamValue value) override { return value * 200; }
    ParamValue PLUGIN_API plainParamToNormalized(ParamID, ParamValue value) override { return value / 200; }
    ParamValue PLUGIN_API getParamNormalized(ParamID) override { return shown; }
    tresult PLUGIN_API setParamNormalized(ParamID, ParamValue value) override {
        shown = value;
        return kResultOk;
    }
    tresult PLUGIN_API setComponentHandler(IComponentHandler *) override { return kResultOk; }
    IPlugView *PLUGIN_API createView(FIDString) override { return nullptr; }

private:
    virtual ~Gain() = default;
    uint32 references = 1;
    /// What the processor uses and what the controller shows: they differ until a block delivers the change.
    double processed = 0.5;
    double shown = 0.5;
    int held = 0;
};

class Factory final : public IPluginFactory {
public:
    tresult PLUGIN_API queryInterface(const TUID id, void **object) override {
        *object = same(id, FUnknown_iid) || same(id, IPluginFactory_iid) ? this : nullptr;
        return *object ? kResultOk : kNoInterface;
    }
    uint32 PLUGIN_API addRef() override { return 1; }
    uint32 PLUGIN_API release() override { return 1; }
    tresult PLUGIN_API getFactoryInfo(PFactoryInfo *info) override {
        *info = PFactoryInfo("Test", "", "", PFactoryInfo::kUnicode);
        return kResultOk;
    }
    int32 PLUGIN_API countClasses() override { return 1; }
    tresult PLUGIN_API getClassInfo(int32, PClassInfo *info) override {
        *info = PClassInfo(kGainID, PClassInfo::kManyInstances, kVstAudioEffectClass, "Test Gain");
        return kResultOk;
    }
    tresult PLUGIN_API createInstance(FIDString cid, FIDString id, void **object) override {
        if (!same(cid, kGainID)) return kResultFalse;
        auto *gain = new Gain;
        const tresult result = gain->queryInterface(id, object);
        gain->release();
        return result;
    }
};

extern "C" {
SMTG_EXPORT_SYMBOL IPluginFactory *PLUGIN_API GetPluginFactory() {
    static Factory factory;
    return &factory;
}
SMTG_EXPORT_SYMBOL bool bundleEntry(void *) { return true; }
SMTG_EXPORT_SYMBOL bool bundleExit() { return true; }
}
