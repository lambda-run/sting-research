#ifndef MINAGENT_AGENT_H
#define MINAGENT_AGENT_H
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Native SDK v1: one live session per process. Creation, prompt submission and disposal
 * belong to the same host worker thread. Cancel/steer may be called from another thread
 * while that worker is inside minagent_prompt. No API may race disposal.
 * Callbacks are serialized and receive a borrowed JSON object string; copy it
 * to retain it. Do not reenter submit/dispose from a callback. */
typedef struct minagent_session minagent_session;
typedef void (*minagent_event_fn)(const char *event_json, void *user);
typedef struct {
	const char *cwd;
	const char *model;
	const char *endpoint;
	const char *api_key;
	int no_context_files;
	int extensions; /* Explicit opt-in to trusted executable resource extensions. */
} minagent_config;
minagent_session *minagent_create(const minagent_config *config, minagent_event_fn callback,
				  void *user, char *error, size_t error_capacity);
/* Returns 0 completed, 2 canceled, 1 error. request_id must be nonempty. */
int minagent_prompt(minagent_session *session, const char *request_id, const char *prompt);
int minagent_cancel(minagent_session *session);
int minagent_steer(minagent_session *session, const char *text);
void minagent_destroy(minagent_session *session);
#ifdef __cplusplus
}
#endif
#endif
