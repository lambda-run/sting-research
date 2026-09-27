/* Explicitly opted-in native executable extensions. One bounded process per hook/tool. */
static bool g_extensions_enabled;
typedef struct {
	json_t *manifest;
	char *directory, *executable;
	bool initialized;
} Extension;
static _Thread_local Extension g_extensions[32];
static _Thread_local size_t g_extension_count;
static _Thread_local bool g_extension_failed;
static _Thread_local const char *g_extension_cwd;

static json_t *resource_json_file(const char *root, const char *path) {
	char *resolved = realpath(path, NULL);
	if (!resolved || !path_beneath(resolved, root)) {
		free(resolved);
		session_error("resource missing or escapes root");
		return NULL;
	}
	int fd = open(resolved, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
	free(resolved);
	char *proc = fd >= 0 ? str_fmt("/proc/self/fd/%d", fd) : NULL,
	     *actual = proc ? realpath(proc, NULL) : NULL;
	char *text = actual && path_beneath(actual, root) ? bounded_read_fd(fd, 1024 * 1024) : NULL;
	free(proc);
	free(actual);
	if (fd >= 0) close(fd);
	json_error_t error;
	json_t *value = text ? json_loads(text, JSON_REJECT_DUPLICATES, &error) : NULL;
	free(text);
	if (!json_is_object(value)) {
		json_decref(value);
		session_error("expected a valid JSON resource object (1 MiB maximum)");
		return NULL;
	}
	return value;
}
static bool theme_validate(json_t *theme, const char *name, char colors[4][32]) {
	const char *slots[] = {"accent", "text", "toolTitle", "error"};
	json_t *obj = json_object_get(theme, "colors");
	if (!resource_name(name) || strcmp(json_get_str(theme, "name") ?: "", name) ||
	    !json_is_object(obj))
		return session_error("theme name/colors missing or invalid");
	for (size_t i = 0; i < 4; i++) {
		const char *s = json_get_str(obj, slots[i]);
		if (!s || strlen(s) != 7 || *s != '#')
			return session_error("theme requires all four six-digit hex colors");
		for (size_t k = 1; k < 7; k++)
			if (!isxdigit((unsigned char)s[k]))
				return session_error("invalid theme hex color");
		unsigned r, g, b;
		if (sscanf(s + 1, "%2x%2x%2x", &r, &g, &b) != 3) return false;
		snprintf(colors[i], 32, "\033[38;2;%u;%u;%um", r, g, b);
	}
	return true;
}
static bool theme_select(const char *cwd, const char *name) {
	char colors[4][32] = {{0}};
	bool ok = !strcmp(name, "off");
	if (!ok) {
		if (!resource_name(name)) return session_error("invalid theme name");
		Words roots = resource_roots(cwd, "themes");
		for (size_t i = 0; i < roots.n; i++) {
			char *path = str_fmt("%s/%s.json", roots.v[i], name);
			struct stat st;
			if (!lstat(path, &st)) {
				json_t *theme = resource_json_file(roots.v[i], path);
				ok = theme && theme_validate(theme, name, colors);
				json_decref(theme);
				free(path);
				break;
			}
			free(path);
		}
		words_free(&roots);
	}
	if (!ok) {
		const char *error =
		    "theme: invalid or missing selection; previous theme retained\n";
		theme_write(stderr, 3, error, strlen(error));
		return false;
	}
	pthread_mutex_lock(&g_theme_mutex);
	memcpy(g_theme_colors, colors, sizeof colors);
	pthread_mutex_unlock(&g_theme_mutex);
	char *status = str_fmt("theme: %s\n", name);
	theme_write(stderr, 0, status, strlen(status));
	free(status);
	return true;
}
static bool extension_tool_name(const char *s) {
	if (!s || !*s || strlen(s) > 64) return false;
	for (; *s; s++)
		if (!isalnum((unsigned char)*s) && *s != '_' && *s != '-') return false;
	return true;
}
static bool schema_type_name(json_t *value) {
	const char *name = json_string_value(value);
	return name &&
	       (!strcmp(name, "object") || !strcmp(name, "array") || !strcmp(name, "string") ||
		!strcmp(name, "integer") || !strcmp(name, "number") || !strcmp(name, "boolean") ||
		!strcmp(name, "null"));
}
static bool extension_schema(json_t *schema, int depth) {
	if (depth > 24 || !json_is_object(schema)) return false;
	json_t *type = json_object_get(schema, "type");
	if (type) {
		if (json_is_array(type)) {
			if (!json_array_size(type)) return false;
			size_t i;
			json_t *t;
			json_array_foreach(type, i, t) {
				if (!schema_type_name(t)) return false;
				for (size_t j = 0; j < i; j++)
					if (json_equal(t, json_array_get(type, j))) return false;
			}
		} else if (!schema_type_name(type)) return false;
	}
	const char *maps[] = {"properties", "patternProperties", "$defs", "definitions"};
	for (size_t i = 0; i < sizeof maps / sizeof maps[0]; i++) {
		json_t *map = json_object_get(schema, maps[i]);
		if (!map) continue;
		if (!json_is_object(map)) return false;
		const char *key;
		json_t *child;
		json_object_foreach(map, key, child) {
			(void)key;
			if (!extension_schema(child, depth + 1)) return false;
		}
	}
	json_t *required = json_object_get(schema, "required");
	if (required) {
		if (!json_is_array(required)) return false;
		size_t i;
		json_t *v;
		json_array_foreach(required, i, v) {
			const char *name = json_string_value(v);
			if (!name || !*name) return false;
			for (size_t j = 0; j < i; j++)
				if (json_equal(v, json_array_get(required, j))) return false;
		}
	}
	const char *children[] = {"items",    "additionalProperties", "not", "if", "then", "else",
				  "contains", "propertyNames"};
	for (size_t i = 0; i < sizeof children / sizeof children[0]; i++) {
		json_t *child = json_object_get(schema, children[i]);
		if (child && !json_is_boolean(child) && !extension_schema(child, depth + 1))
			return false;
	}
	const char *compositions[] = {"anyOf", "oneOf", "allOf", "prefixItems"};
	for (size_t i = 0; i < sizeof compositions / sizeof compositions[0]; i++) {
		json_t *array = json_object_get(schema, compositions[i]);
		if (!array) continue;
		if (!json_is_array(array) || !json_array_size(array)) return false;
		size_t j;
		json_t *child;
		json_array_foreach(array, j,
				   child) if (!extension_schema(child, depth + 1)) return false;
	}
	const char *strings[] = {"description", "title", "format", "pattern",
				 "$ref",        "$id",   "$schema"};
	for (size_t i = 0; i < sizeof strings / sizeof strings[0]; i++) {
		json_t *v = json_object_get(schema, strings[i]);
		if (v && !json_is_string(v)) return false;
	}
	const char *counts[] = {"minLength",     "maxLength",     "minItems",    "maxItems",
				"minProperties", "maxProperties", "minContains", "maxContains"};
	for (size_t i = 0; i < sizeof counts / sizeof counts[0]; i++) {
		json_t *v = json_object_get(schema, counts[i]);
		if (v && (!json_is_integer(v) || json_integer_value(v) < 0)) return false;
	}
	const char *numbers[] = {"minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum",
				 "multipleOf"};
	for (size_t i = 0; i < sizeof numbers / sizeof numbers[0]; i++) {
		json_t *v = json_object_get(schema, numbers[i]);
		if (v && (!json_is_number(v) ||
			  (!strcmp(numbers[i], "multipleOf") && json_number_value(v) <= 0)))
			return false;
	}
	const char *booleans[] = {"uniqueItems", "readOnly", "writeOnly", "deprecated"};
	for (size_t i = 0; i < sizeof booleans / sizeof booleans[0]; i++) {
		json_t *v = json_object_get(schema, booleans[i]);
		if (v && !json_is_boolean(v)) return false;
	}
	json_t *enumeration = json_object_get(schema, "enum");
	if (enumeration && (!json_is_array(enumeration) || !json_array_size(enumeration)))
		return false;
	json_t *examples = json_object_get(schema, "examples");
	if (examples && !json_is_array(examples)) return false;
	return true;
}
static bool extension_manifest_validate(json_t *m, const char *name) {
	json_t *command = json_object_get(m, "command"), *tools = json_object_get(m, "tools"),
	       *events = json_object_get(m, "events");
	bool ok = json_is_integer(json_object_get(m, "version")) &&
		  json_integer_value(json_object_get(m, "version")) == 1 && resource_name(name) &&
		  !strcmp(json_get_str(m, "name") ?: "", name) && json_is_array(command) &&
		  json_array_size(command) > 0 && json_array_size(command) <= 64 &&
		  json_is_array(tools) && json_array_size(tools) <= 32 && json_is_array(events);
	size_t i;
	json_t *v;
	json_array_foreach(command, i, v) if (!json_is_string(v) ||
					      json_string_length(v) != strlen(json_string_value(v)))
	    ok = false;
	const char *cmd = json_string_value(json_array_get(command, 0));
	if (!cmd || !*cmd || *cmd == '/') ok = false;
	json_t *names = json_object();
	json_array_foreach(tools, i, v) {
		const char *n = json_get_str(v, "name"), *d = json_get_str(v, "description");
		json_t *schema = json_object_get(v, "parameters");
		if (!extension_tool_name(n) || !d || !*d ||
		    strcmp(json_get_str(schema, "type") ?: "", "object") ||
		    !extension_schema(schema, 0) || (n && json_object_get(names, n)))
			ok = false;
		for (size_t k = 0; k < sizeof TOOL_DEFS / sizeof TOOL_DEFS[0]; k++)
			if (n && !strcmp(n, TOOL_DEFS[k][0])) ok = false;
		if (n) json_object_set_new(names, n, json_true());
	}
	json_decref(names);
	json_array_foreach(events, i, v) {
		const char *e = json_string_value(v);
		if (!e || (strcmp(e, "turn_start") && strcmp(e, "tool_start") &&
			   strcmp(e, "tool_end") && strcmp(e, "turn_end")))
			ok = false;
	}
	if (!ok) session_error("invalid extension manifest, tool/schema, name collision or event");
	return ok;
}
static bool package_resources_validate(json_t *bundle) {
	json_t *tool_names = json_object();
	size_t tool_count = 0, extension_count = 0;
	size_t i;
	json_t *f;
	json_array_foreach(json_object_get(bundle, "files"), i, f) {
		const char *path = json_get_str(f, "path"), *text = json_get_str(f, "content");
		bool ok = true;
		if (!strncmp(path, "themes/", 7) ||
		    (!strncmp(path, "extensions/", 11) && strncmp(path, "extensions/bin/", 15))) {
			const char *begin = strchr(path, '/') + 1;
			char *name = strndup(begin, strlen(begin) - 5);
			json_error_t error;
			json_t *obj = json_loads(text, JSON_REJECT_DUPLICATES, &error);
			char colors[4][32];
			ok = json_is_object(obj) && (!strncmp(path, "themes/", 7)
							 ? theme_validate(obj, name, colors)
							 : extension_manifest_validate(obj, name));
			if (ok && !strncmp(path, "extensions/", 11)) {
				if (++extension_count > 32) ok = false;
				size_t t;
				json_t *tool;
				json_array_foreach(json_object_get(obj, "tools"), t, tool) {
					const char *name_ = json_get_str(tool, "name");
					if (json_object_get(tool_names, name_) || ++tool_count > 32)
						ok = false;
					json_object_set_new(tool_names, name_, json_true());
				}
				const char *cmd = json_string_value(
				    json_array_get(json_object_get(obj, "command"), 0));
				while (!strncmp(cmd, "./", 2)) cmd += 2;
				char *target = str_fmt("extensions/%s", cmd);
				bool exists = false;
				size_t j;
				json_t *file;
				json_array_foreach(
				    json_object_get(bundle, "files"), j,
				    file) if (!strcmp(json_get_str(file, "path"), target) &&
					      json_is_true(json_object_get(file, "executable")))
				    exists = true;
				free(target);
				ok = ok && exists;
			}
			json_decref(obj);
			free(name);
		} else if (!strncmp(path, "prompts/", 8) || !strncmp(path, "skills/", 7)) {
			Frontmatter meta = {0};
			ok = frontmatter_body(text, &meta) != NULL;
			if (ok && !strncmp(path, "skills/", 7) && meta.name) {
				const char *start = path + 7, *end = strchr(start, '/');
				ok = end && strlen(meta.name) == (size_t)(end - start) &&
				     !strncmp(meta.name, start, (size_t)(end - start));
			}
			frontmatter_free(&meta);
		}
		if (!ok) {
			json_decref(tool_names);
			return session_error(
			    "package contains malformed resource, duplicate tools, or missing "
			    "executable extension command");
		}
	}
	json_decref(tool_names);
	return true;
}
static void extensions_release(void) {
	for (size_t i = 0; i < g_extension_count; i++) {
		json_decref(g_extensions[i].manifest);
		free(g_extensions[i].directory);
		free(g_extensions[i].executable);
	}
	memset(g_extensions, 0, sizeof g_extensions);
	g_extension_count = 0;
}
static bool extensions_load(const char *cwd) {
	extensions_release();
	g_extension_failed = false;
	g_extension_cwd = cwd;
	if (!g_extensions_enabled) return true;
	Words roots = resource_roots(cwd, "extensions");
	json_t *names = json_object(), *tools = json_object();
	bool ok = true;
	size_t tool_count = 0;
	for (size_t r = 0; r < roots.n && ok; r++) {
		struct dirent **entries = NULL;
		int n = scandir(roots.v[r], &entries, NULL, alphasort);
		if (n < 0) {
			ok = false;
			continue;
		}
		for (int i = 0; i < n; i++) {
			const char *file = entries[i]->d_name;
			size_t len = strlen(file);
			if (ok && len > 5 && !strcmp(file + len - 5, ".json")) {
				char *name = strndup(file, len - 5),
				     *path = str_fmt("%s/%s", roots.v[r], file);
				json_t *m = resource_json_file(roots.v[r], path);
				free(path);
				ok = m && extension_manifest_validate(m, name) &&
				     !json_object_get(names, name) && g_extension_count < 32;
				if (ok) {
					json_object_set_new(names, name, json_true());
					size_t j;
					json_t *t;
					json_array_foreach(json_object_get(m, "tools"), j, t) {
						const char *tn = json_get_str(t, "name");
						if (json_object_get(tools, tn) || ++tool_count > 32)
							ok = false;
						json_object_set_new(tools, tn, json_true());
					}
				}
				if (ok) {
					const char *cmd = json_string_value(
					    json_array_get(json_object_get(m, "command"), 0));
					char *candidate = str_fmt("%s/%s", roots.v[r], cmd),
					     *resolved = realpath(candidate, NULL);
					struct stat st;
					free(candidate);
					ok = resolved && path_beneath(resolved, roots.v[r]) &&
					     !stat(resolved, &st) && S_ISREG(st.st_mode) &&
					     st.st_size <= 1024 * 1024 && (st.st_mode & 0111);
					if (ok) {
						Extension *e = &g_extensions[g_extension_count++];
						e->manifest = m;
						m = NULL;
						e->directory = strdup(roots.v[r]);
						e->executable = resolved;
					} else free(resolved);
				}
				json_decref(m);
				free(name);
			}
			free(entries[i]);
		}
		free(entries);
	}
	json_decref(names);
	json_decref(tools);
	words_free(&roots);
	if (!ok) {
		extensions_release();
		session_error(
		    "extensions: duplicate names/tools, unsafe executable, or malformed resources");
	}
	return ok;
}
static double extension_clock(void) {
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}
static char *extension_invoke(Extension *e, const char *mode, const char *name, const char *input,
			      bool fresh, bool *success) {
	*success = false;
	int in[2], out[2], err[2];
	if (pipe2(in, O_CLOEXEC)) return strdup("error: extension input pipe");
	if (pipe2(out, O_CLOEXEC)) {
		close(in[0]);
		close(in[1]);
		return strdup("error: extension output pipe");
	}
	if (pipe2(err, O_CLOEXEC)) {
		close(in[0]);
		close(in[1]);
		close(out[0]);
		close(out[1]);
		return strdup("error: extension error pipe");
	}
	int executable = open(e->executable, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
	struct stat est;
	char *proc = executable >= 0 ? str_fmt("/proc/self/fd/%d", executable) : NULL,
	     *actual = proc ? realpath(proc, NULL) : NULL;
	bool safe = executable >= 0 && actual && path_beneath(actual, e->directory) &&
		    !fstat(executable, &est) && S_ISREG(est.st_mode) &&
		    est.st_size <= 1024 * 1024 && (est.st_mode & 0111);
	free(proc);
	free(actual);
	if (!safe) {
		if (executable >= 0) close(executable);
		close(in[0]);
		close(in[1]);
		close(out[0]);
		close(out[1]);
		close(err[0]);
		close(err[1]);
		fprintf(stderr, "extension executable changed or escaped resource root\n");
		return strdup("error: unsafe extension executable");
	}
	json_t *command = json_object_get(e->manifest, "command");
	size_t count = json_array_size(command);
	char **argv = calloc(count + 3, sizeof *argv);
	for (size_t i = 0; i < count; i++)
		argv[i] = (char *)json_string_value(json_array_get(command, i));
	argv[count] = (char *)mode;
	if (name) argv[count + 1] = (char *)name;
	pid_t pid = fork();
	if (!pid) {
		setpgid(0, 0);
		if (chdir(g_extension_cwd)) _exit(127);
		setenv("AGENT_EXTENSION_DIR", e->directory, 1);
		dup2(in[0], 0);
		dup2(out[1], 1);
		dup2(err[1], 2);
		close(in[0]);
		close(in[1]);
		close(out[0]);
		close(out[1]);
		close(err[0]);
		close(err[1]);
		fcntl(executable, F_SETFD, 0);
		fexecve(executable, argv, environ);
		_exit(127);
	}
	free(argv);
	close(executable);
	close(in[0]);
	close(out[1]);
	close(err[1]);
	if (pid < 0) {
		close(in[1]);
		close(out[0]);
		close(err[0]);
		return strdup("error: extension fork");
	}
	setpgid(pid, pid);
	if (!fresh) interactive_child(pid);
	fcntl(in[1], F_SETFL, O_NONBLOCK);
	fcntl(out[0], F_SETFL, O_NONBLOCK);
	fcntl(err[0], F_SETFL, O_NONBLOCK);
	Buf result = {0};
	buf_append(&result, "", 0);
	size_t sent = 0, len = strlen(input ?: ""), total = 0;
	int status = 0;
	bool exited = false, failed = false;
	const char *reason = "exit failure";
	double deadline = extension_clock() + 30;
	while (!exited || out[0] >= 0 || err[0] >= 0) {
		if (extension_clock() >= deadline || (!fresh && interactive_canceled())) {
			failed = true;
			reason = extension_clock() >= deadline ? "timeout" : "canceled";
			break;
		}
		if (in[1] >= 0 && sent == len) {
			close(in[1]);
			in[1] = -1;
		}
		struct pollfd fds[] = {
		    {in[1], POLLOUT, 0}, {out[0], POLLIN, 0}, {err[0], POLLIN, 0}};
		poll(fds, 3, 50);
		if (in[1] >= 0 && (fds[0].revents & (POLLOUT | POLLERR | POLLHUP))) {
			ssize_t n = write(in[1], input + sent, len - sent);
			if (n > 0) sent += (size_t)n;
			else if (n < 0 && errno != EINTR && errno != EAGAIN) {
				close(in[1]);
				in[1] = -1;
			}
		}
		for (int k = 1; k <= 2; k++) {
			int *fd = k == 1 ? &out[0] : &err[0];
			if (*fd < 0) continue;
			char bytes[8192];
			ssize_t n = read(*fd, bytes, sizeof bytes);
			if (n > 0) {
				total += (size_t)n;
				if (total > 1024 * 1024) {
					failed = true;
					reason = "output exceeds 1 MiB";
					break;
				}
				if (k == 1) buf_append(&result, bytes, (size_t)n);
				else {
					fwrite(bytes, 1, (size_t)n, stderr);
					fflush(stderr);
				}
			} else if (!n || (n < 0 && errno != EAGAIN && errno != EINTR)) {
				close(*fd);
				*fd = -1;
			}
		}
		if (failed) break;
		if (!exited) {
			pid_t done = waitpid(pid, &status, WNOHANG);
			if (done == pid) {
				exited = true;
				if (!kill(-pid, 0)) {
					kill(-pid, SIGKILL);
					failed = true;
					reason = "leader exited with live descendants";
					break;
				}
			}
		}
	}
	/* Descendants may retain pipes or outlive a hook; every invocation owns its group. */
	kill(-pid, SIGKILL);
	if (!exited)
		while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {};
	while (waitpid(-pid, NULL, 0) > 0 || errno == EINTR) {};
	if (!fresh) interactive_child(0);
	if (in[1] >= 0) close(in[1]);
	if (out[0] >= 0) close(out[0]);
	if (err[0] >= 0) close(err[0]);
	*success = !failed && WIFEXITED(status) && WEXITSTATUS(status) == 0;
	if (!*success) {
		char *error =
		    str_fmt("extension %s %s failed (%s, status %d)\n%s",
			    json_get_str(e->manifest, "name"), mode, reason, status, result.p);
		free(result.p);
		result.p = error;
		fprintf(stderr, "%s\n", error);
	}
	return result.p;
}
static bool extensions_init(void) {
	for (size_t i = 0; i < g_extension_count; i++) {
		bool ok;
		char *out = extension_invoke(&g_extensions[i], "init", NULL, "", false, &ok);
		if (*out) fprintf(stderr, "%s\n", out);
		free(out);
		if (!ok) {
			g_extension_failed = true;
			return false;
		}
		g_extensions[i].initialized = true;
	}
	return true;
}
static void extensions_shutdown(void) {
	for (size_t i = 0; i < g_extension_count; i++)
		if (g_extensions[i].initialized) {
			bool ok;
			char *out =
			    extension_invoke(&g_extensions[i], "shutdown", NULL, "", true, &ok);
			if (*out) fprintf(stderr, "%s\n", out);
			free(out);
			if (!ok) g_extension_failed = true;
			g_extensions[i].initialized = false;
		}
}
static void extensions_event(json_t *event) {
	const char *type = json_get_str(event, "type");
	if (!type) return;
	for (size_t i = 0; i < g_extension_count; i++) {
		Extension *e = &g_extensions[i];
		if (!e->initialized) continue;
		size_t j;
		json_t *v;
		json_array_foreach(json_object_get(e->manifest, "events"), j, v) {
			if (strcmp(json_string_value(v), type)) continue;
			char *input = json_dumps(event, JSON_COMPACT);
			bool ok;
			char *out = extension_invoke(e, "event", type, input,
						     !strcmp(type, "turn_end"), &ok);
			if (*out) fprintf(stderr, "%s\n", out);
			free(out);
			free(input);
			if (!ok) g_extension_failed = true;
			break;
		}
	}
}
static bool extensions_final_failed(void) {
	extensions_shutdown();
	return g_extension_failed;
}
static char *extensions_tool(const char *name, const char *args) {
	for (size_t i = 0; i < g_extension_count; i++) {
		Extension *e = &g_extensions[i];
		size_t j;
		json_t *t;
		json_array_foreach(json_object_get(e->manifest, "tools"), j,
				   t) if (!strcmp(name, json_get_str(t, "name"))) {
			bool ok;
			char *out = extension_invoke(e, "tool", name, args, false, &ok);
			if (!ok) g_extension_failed = true;
			return out;
		}
	}
	return NULL;
}
static char *extensions_tools_json(void) {
	json_t *tools = tools_build();
	for (size_t i = 0; i < g_extension_count; i++) {
		size_t j;
		json_t *tool;
		json_array_foreach(json_object_get(g_extensions[i].manifest, "tools"), j, tool)
		    json_array_append_new(
			tools, json_pack("{s:s,s:O}", "type", "function", "function", tool));
	}
	char *out = json_dumps(tools, JSON_COMPACT);
	json_decref(tools);
	return out;
}
