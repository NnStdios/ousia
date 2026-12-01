// A miniaudio node with room for its owner: ma_node_base must be embedded by
// value, and its size is only known here. zaudio has no binding for this.
#include "miniaudio.h"

typedef struct {
    ma_node_base base;
    void* owner;
} ousia_owned_node;

ma_result ousiaOwnedNodeCreate(ma_node_graph* graph, const ma_node_config* config, void* owner, ma_node** out) {
    ousia_owned_node* node = (ousia_owned_node*)ma_malloc(sizeof(ousia_owned_node), NULL);
    if (node == NULL) return MA_OUT_OF_MEMORY;
    node->owner = owner;
    ma_result result = ma_node_init(graph, config, NULL, node);
    if (result != MA_SUCCESS) {
        ma_free(node, NULL);
        return result;
    }
    *out = node;
    return MA_SUCCESS;
}

void ousiaOwnedNodeDestroy(ma_node* node) {
    ma_node_uninit(node, NULL);
    ma_free(node, NULL);
}

void* ousiaOwnedNodeOwner(ma_node* node) {
    return ((ousia_owned_node*)node)->owner;
}
