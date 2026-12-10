// Between SyntheticModule.c and SyntheticNode.m, which tests link in with TEST_NODE.
#ifndef SYNTHETIC_NODE_H
#define SYNTHETIC_NODE_H

#include "flow_module.h"

/// Registers the nodes through `registry`, each result in the counter "register_<node>".
void synthetic_register_nodes(const FlowHost *host, const FlowComponentRegistry *registry);

/// A counter of the nodes, or -1 for another name.
int64_t synthetic_node_counter(const char *name);

/// A text of the nodes, or NULL for another name.
const char *synthetic_node_text(const char *name);

/// Counts in "used_after_destroy" a call after FlowModule.destroy.
void synthetic_check_alive(void);

/// Keeps `message` as the text "register_failure".
void synthetic_registration_failed(FlowStr message);

#endif
