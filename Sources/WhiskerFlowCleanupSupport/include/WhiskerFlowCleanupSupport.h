#ifndef WHISKERFLOW_CLEANUP_SUPPORT_H
#define WHISKERFLOW_CLEANUP_SUPPORT_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct wf_cleanup_model wf_cleanup_model;
typedef struct wf_cleanup_control wf_cleanup_control;
typedef struct { uint64_t available_bytes; int pressure; } wf_cleanup_memory;
wf_cleanup_memory wf_cleanup_memory_state(void);
int wf_cleanup_can_load(uint64_t required_bytes, uint64_t available_bytes, int pressure, int foreground);
int wf_cleanup_has_headroom(uint64_t required_bytes, int foreground);
wf_cleanup_control *wf_cleanup_control_create(void);
void wf_cleanup_control_cancel(wf_cleanup_control *control);
void wf_cleanup_control_free(wf_cleanup_control *control);
wf_cleanup_model *wf_cleanup_load(const char *path, int threads, wf_cleanup_control *control);
void wf_cleanup_free(wf_cleanup_model *model);
// Returns 0 only after an end-of-generation token, 1 on timeout/cancel,
// and 2 on a decode, context or output limit. Partial output is never accepted.
int wf_cleanup_generate(wf_cleanup_model *model, const char *prompt, char *output,
                        int capacity, int max_tokens, double seconds, wf_cleanup_control *control);
// Decodes the fixed instructions a rewrite starts from and keeps the result, so
// later rewrites with the same prefix skip them. Returns 0 when ready.
int wf_cleanup_prepare_prefix(wf_cleanup_model *model, const char *prefix, wf_cleanup_control *control);
// Rewrites `text`, using the text itself as a draft of the answer: the output is
// exactly what one-token-at-a-time greedy decoding gives, in far fewer decodes.
// Same return values as wf_cleanup_generate.
int wf_cleanup_rewrite(wf_cleanup_model *model, const char *prefix, const char *text, const char *suffix,
                       char *output, int capacity, double seconds, wf_cleanup_control *control);
#ifdef __cplusplus
}
#endif
#endif
