#include <flow_module.h>

namespace {

const FlowHost *flowHost;

// C++ exceptions must not cross the boundary: catch them in every function Flow calls.
int32_t activate(void *, const FlowComponentRegistry *, FlowError *) {
    // Register components here, e.g. registry->register_video_decoder(registry->ctx, &info, &factory, error), with
    // ids that start with FlowHost.module_id and a dot, and list their capabilities in FlowModule.uses.
    flowHost->log(flowHost->ctx, FLOW_LOG_INFO, FLOW_STR("activated"));
    return FLOW_OK;
}

} // namespace

/// The entry point: Flow calls it once, on the main thread.
int32_t flow_module_v0(const FlowHost *host, FlowModule *module, FlowError *) {
    flowHost = host;
    module->activate = activate;
    return FLOW_OK;
}
