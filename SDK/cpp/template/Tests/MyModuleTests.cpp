#include <flow_module.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iterator>
#include <string>
#include <utility>
#include <vector>

// A fake Flow that activates the module and records what it logs and registers; `flow-module test` checks the module
// through Flow's loader. Run with ctest.
namespace {

const std::string moduleID = "com.example.mymodule";
std::vector<std::string> logs;
std::vector<std::string> registered;
// The `destroy` of each registered factory and node, which Flow calls once it no longer uses them.
std::vector<std::pair<void *, void (*)(void *)>> destroys;

void log(void *, int32_t, FlowStr message) {
    logs.emplace_back(message.data, message.length);
}

void errorClear(void *, FlowError *error) {
    std::free(const_cast<char *>(error->message.data));
    error->message = FlowStr{};
}

void errorSet(void *ctx, FlowError *error, FlowStr message) {
    errorClear(ctx, error);
    auto *copy = static_cast<char *>(std::malloc(message.length));
    std::memcpy(copy, message.data, message.length);
    error->message = FlowStr{copy, message.length};
}

struct Reference {
    void *object;
    void (*release)(void *);
    int count;
};

FlowRef *refMake(void *, void *object, void (*release)(void *)) {
    return reinterpret_cast<FlowRef *>(new Reference{object, release, 1});
}

void refRetain(void *, FlowRef *ref) {
    reinterpret_cast<Reference *>(ref)->count++;
}

void refRelease(void *, FlowRef *ref) {
    auto *reference = reinterpret_cast<Reference *>(ref);
    if (--reference->count > 0) return;
    reference->release(reference->object);
    delete reference;
}

int32_t noDirectory(void *ctx, FlowStr *, FlowError *error) {
    errorSet(ctx, error, FLOW_STR("no directory in this test"));
    return FLOW_ERROR_FAILED;
}

// Every kind of factory, and nodes: as Flow, refuses an id outside the module's.
template <typename Component>
int32_t record(void *ctx, const FlowComponentInfo *info, const Component *component, FlowError *error) {
    std::string id(info->id.data, info->id.length);
    if (id.rfind(moduleID + ".", 0) != 0) {
        errorSet(ctx, error, FLOW_STR("the id does not start with the module's id and a dot"));
        return FLOW_ERROR_FAILED;
    }
    registered.push_back(id);
    destroys.emplace_back(component->ctx, component->destroy);
    return FLOW_OK;
}

} // namespace

int main() {
    const FlowStr capabilities[] = {
        FLOW_STR(FLOW_CAP_MEDIA_SOURCE),    FLOW_STR(FLOW_CAP_MEDIA_DEMUXER), FLOW_STR(FLOW_CAP_VIDEO_DECODER),
        FLOW_STR(FLOW_CAP_AUDIO_DECODER),   FLOW_STR(FLOW_CAP_SUBTITLE_DECODER), FLOW_STR(FLOW_CAP_DISPLAY_NODE),
        FLOW_STR(FLOW_CAP_DISPLAY_NODE_METAL4),
    };
    FlowHost host{.size = sizeof(FlowHost), .capabilities = capabilities,
                  .capability_count = static_cast<uint32_t>(std::size(capabilities)), .log = log,
                  .error_set = errorSet, .ref_make = refMake, .ref_retain = refRetain, .ref_release = refRelease,
                  .error_clear = errorClear, .storage_directory = noDirectory, .resources_directory = noDirectory,
                  .module_id = FlowStr{moduleID.data(), moduleID.size()}};
    FlowComponentRegistry registry{.size = sizeof(FlowComponentRegistry), .register_media_source = record,
                                   .register_demuxer = record, .register_video_decoder = record,
                                   .register_audio_decoder = record, .register_subtitle_decoder = record,
                                   .register_display_node = record};
    FlowModule module{.size = sizeof(FlowModule)};
    FlowError error{.size = sizeof(FlowError)};
    if (flow_module_v0(&host, &module, &error) != FLOW_OK || module.activate(module.ctx, &registry, &error) != FLOW_OK) {
        std::fprintf(stderr, "failed: %.*s\n", static_cast<int>(error.message.length), error.message.data);
        return 1;
    }
    // Check what activate registered here, e.g. registered == std::vector<std::string>{moduleID + ".source"}.
    bool passed = logs == std::vector<std::string>{"activated"} && registered.empty();
    if (module.deactivate) module.deactivate(module.ctx);
    for (auto [ctx, destroy] : destroys) {
        if (destroy) destroy(ctx);
    }
    // As Flow does once it let go of everything the module made.
    if (module.destroy) module.destroy(module.ctx);
    return passed ? 0 : 1;
}
