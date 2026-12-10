#include <flow_module.h>

static const FlowHost *flow_host;

// The capabilities of the components activate registers, e.g. FLOW_STR(FLOW_CAP_VIDEO_DECODER).
static const FlowStr uses[] = {FLOW_STR(FLOW_CAP_MEDIA_SOURCE)};

static int32_t activate(void *ctx, const FlowComponentRegistry *registry, FlowError *error) {
    (void)ctx;
    (void)registry;
    (void)error;
    // Register components here, e.g. registry->register_media_source(registry->ctx, &info, &factory, error), with ids
    // that start with FlowHost.module_id and a dot.
    flow_host->log(flow_host->ctx, FLOW_LOG_INFO, FLOW_STR("activated"));
    return FLOW_OK;
}

/// The entry point: Flow calls it once, on the main thread.
int32_t flow_module_v0(const FlowHost *host, FlowModule *module, FlowError *error) {
    (void)error;
    flow_host = host;
    module->uses = uses;
    module->use_count = sizeof uses / sizeof uses[0];
    module->activate = activate;
    return FLOW_OK;
}
