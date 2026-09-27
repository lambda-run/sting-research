#include "agent.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void event(const char *json, void *user) {
	(void)user;
	puts(json);
	fflush(stdout);
}
int main(int argc, char **argv) {
	if (argc != 3) {
		fprintf(stderr, "usage: sdk_host CWD PROMPT\n");
		return 1;
	}
	const char *model = getenv("MODEL"), *endpoint = getenv("OPENROUTER_URL");
	minagent_config config = {
	    .cwd = argv[1],
	    .model = model && *model ? model : "stealth/space-bunny-alpha",
	    .endpoint =
		endpoint && *endpoint ? endpoint : "https://openrouter.ai/api/v1/chat/completions",
	    .api_key = getenv("OPENROUTER_API_KEY"),
	    .extensions = getenv("AGENT_EXTENSIONS") && !strcmp(getenv("AGENT_EXTENSIONS"), "1")};
	char error[512];
	minagent_session *session = minagent_create(&config, event, NULL, error, sizeof error);
	if (!session) {
		fprintf(stderr, "%s\n", error);
		return 1;
	}
	int result = minagent_prompt(session, "sdk", argv[2]);
	minagent_destroy(session);
	return result;
}
