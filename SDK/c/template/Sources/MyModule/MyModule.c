#include <flow_module.h>

static const FlowHost *flow_host;

static int32_t activate(void *ctx, const FlowComponentRegistry *registry, FlowError *error) {
    (void)ctx;
    (void)registry;
    (void)error;
    // Register components here, e.g. registry->register_video_decoder(registry->ctx, &info, &factory, error), with
    // ids that start with FlowHost.module_id and a dot, and list their capabilities in FlowModule.uses.
    flow_host->log(flow_host->ctx, FLOW_LOG_INFO, (FlowStr)FLOW_STR("activated"));
    return FLOW_OK;
}

/// The entry point: Flow calls it once, on the main thread.
int32_t flow_module_v0(const FlowHost *host, FlowModule *module, FlowError *error) {
    (void)error;
    flow_host = host;
    module->activate = activate;
    return FLOW_OK;
}
