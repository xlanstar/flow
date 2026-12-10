#include <flow_module.h>
#include <string>
#include <vector>

namespace {

std::vector<std::string> logs;

void log(void *, int32_t, FlowStr message) {
    logs.emplace_back(message.data, message.length);
}

} // namespace

// Activates the module with a fake Flow and checks what it logs; run with ctest.
int main() {
    FlowHost host{.size = sizeof(FlowHost), .log = log};
    FlowModule module{.size = sizeof(FlowModule)};
    FlowError error{.size = sizeof(FlowError)};
    if (flow_module_v0(&host, &module, &error) != FLOW_OK || module.activate(module.ctx, nullptr, &error) != FLOW_OK) {
        return 1;
    }
    return logs == std::vector<std::string>{"activated"} ? 0 : 1;
}
