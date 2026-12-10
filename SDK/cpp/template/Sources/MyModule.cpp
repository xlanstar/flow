#include <flow_module.h>

namespace {

const FlowHost *flowHost;

// The capabilities of the components activate registers, e.g. FLOW_STR(FLOW_CAP_VIDEO_DECODER).
const FlowStr uses[] = {FLOW_STR(FLOW_CAP_MEDIA_SOURCE)};

// C++ exceptions must not cross the boundary: catch them in every function Flow calls.
int32_t activate(void *, const FlowComponentRegistry *, FlowError *) {
    // Register components here, e.g. registry->register_media_source(registry->ctx, &info, &factory, error), with ids
    // that start with FlowHost.module_id and a dot.
    flowHost->log(flowHost->ctx, FLOW_LOG_INFO, FLOW_STR("activated"));
    return FLOW_OK;
}

} // namespace

/// The entry point: Flow calls it once, on the main thread.
int32_t flow_module_v0(const FlowHost *host, FlowModule *module, FlowError *) {
    flowHost = host;
    module->uses = uses;
    module->use_count = sizeof uses / sizeof uses[0];
    module->activate = activate;
    return FLOW_OK;
}
