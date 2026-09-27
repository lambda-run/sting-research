/* The sole event/response writer; stderr is reserved for human diagnostics. */
#include "agent.h"
static bool g_json_mode, g_rpc_mode, g_events;
static const char *g_event_request_id = "cli", *g_rpc_model = "";
static unsigned long long g_event_seq;
static minagent_event_fn g_event_callback;
static void *g_event_user;
static pthread_mutex_t g_output_mutex = PTHREAD_MUTEX_INITIALIZER;
static void automation_output_locked(json_t *object) {
	char *line = json_dumps(object, JSON_COMPACT);
	if (g_event_callback) g_event_callback(line, g_event_user);
	else {
		fputs(line, stdout);
		fputc('\n', stdout);
		fflush(stdout);
	}
	free(line);
}
static void automation_response(json_t *id, bool ok, const char *error, json_t *state) {
	json_t *object =
	    json_pack("{s:s,s:O,s:b}", "type", "response", "id", id ?: json_null(), "ok", ok);
	if (error) json_object_set_new(object, "error", json_string(error));
	if (state) json_object_set(object, "state", state);
	pthread_mutex_lock(&g_output_mutex);
	automation_output_locked(object);
	pthread_mutex_unlock(&g_output_mutex);
	json_decref(object);
}
static void event_emit(const char *type, json_t *fields) {
	if (!fields) fields = json_object();
	pthread_mutex_lock(&g_output_mutex);
	json_object_set_new(fields, "type", json_string(type));
	json_object_set_new(fields, "seq", json_integer((json_int_t)++g_event_seq));
	json_object_set_new(fields, "request_id", json_string(g_event_request_id ?: "cli"));
	pthread_mutex_unlock(&g_output_mutex);
	extensions_event(fields);
	if (!strcmp(type, "turn_end") && extensions_final_failed() &&
	    !strcmp(json_get_str(fields, "status") ?: "", "completed")) {
		json_object_set_new(fields, "status", json_string("error"));
		json_object_set_new(fields, "error",
				    json_string("extension lifecycle or cleanup failed"));
	}
	pthread_mutex_lock(&g_output_mutex);
	if (g_events) automation_output_locked(fields);
	pthread_mutex_unlock(&g_output_mutex);
	json_decref(fields);
}
static void event_end(int code, const char *text, const char *error) {
	json_t *fields = json_pack("{s:s,s:s}", "status",
				   code == 0   ? "completed"
				   : code == 2 ? "cancelled"
					       : "error",
				   "text", text ?: "");
	if (code == 1 && error) json_object_set_new(fields, "error", json_string(error));
	event_emit("turn_end", fields);
}
