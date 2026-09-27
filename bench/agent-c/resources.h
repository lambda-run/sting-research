/* CWD-scoped prompt templates and skills. No subprocess or shared runtime. */
#include <ctype.h>
#include <dirent.h>

typedef struct {
	char **v;
	size_t n;
} Words;
static void words_free(Words *w) {
	for (size_t i = 0; i < w->n; i++) free(w->v[i]);
	free(w->v);
	w->v = NULL;
	w->n = 0;
}

/* Shell-like word boundaries only: quotes and escaping, never expansion or execution. */
static bool words_parse(const char *text, Words *w) {
	while (*text) {
		while (isspace((unsigned char)*text)) text++;
		if (!*text) break;
		Buf word = {0};
		char quote = 0;
		buf_append(&word, "", 0);
		while (*text && (quote || !isspace((unsigned char)*text))) {
			char c = *text++;
			if (c == '\\' && quote != '\'') {
				if (!*text) {
					buf_release(&word);
					words_free(w);
					return session_error("unfinished argument escape");
				}
				c = *text++;
			} else if (c == '\'' || c == '"') {
				if (!quote) {
					quote = c;
					continue;
				}
				if (quote == c) {
					quote = 0;
					continue;
				}
			}
			buf_append(&word, &c, 1);
		}
		if (quote) {
			buf_release(&word);
			words_free(w);
			return session_error("unclosed argument quote");
		}
		w->v = realloc(w->v, (w->n + 1) * sizeof *w->v);
		w->v[w->n++] = word.p;
	}
	return true;
}

static bool resource_name(const char *s) {
	size_t n = strlen(s);
	if (!n || n > 64) return false;
	for (size_t i = 0; i < n; i++)
		if (!(s[i] >= 'a' && s[i] <= 'z') && !(s[i] >= '0' && s[i] <= '9') && s[i] != '-')
			return false;
	return true;
}
static bool path_beneath(const char *path, const char *root) {
	size_t n = strlen(root);
	return !strncmp(path, root, n) && (n == 1 && root[0] == '/' ? true : path[n] == '/');
}

#include "packages.h"

static char *resource_read(const char *cwd, const char *kind, const char *name, bool skill,
			   char **location) {
	if (!resource_name(name)) {
		session_error("resource names need 1-64 lowercase letters, digits or hyphens");
		return NULL;
	}
	Words roots = resource_roots(cwd, kind);
	char *root = NULL, *path = NULL;
	for (size_t i = 0; i < roots.n; i++) {
		char *candidate = skill ? str_fmt("%s/%s/SKILL.md", roots.v[i], name)
					: str_fmt("%s/%s.md", roots.v[i], name);
		struct stat found;
		if (!lstat(candidate, &found)) {
			root = strdup(roots.v[i]);
			path = candidate;
			break;
		}
		free(candidate);
	}
	words_free(&roots);
	if (!root) {
		session_error("resource not found in project or installed packages");
		return NULL;
	}
	char *resolved = realpath(path, NULL);
	if (!resolved || !path_beneath(resolved, root)) {
		fprintf(stderr, "resources: missing resource or symlink escape: %s\n", path);
		free(path);
		free(resolved);
		free(root);
		return NULL;
	}
	int fd = open(resolved, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
	struct stat st;
	bool ok = fd >= 0 && !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_size <= 1024 * 1024;
	/* Verify the opened inode's path, including intermediate symlink races. */
	char *fdpath = fd >= 0 ? str_fmt("/proc/self/fd/%d", fd) : NULL;
	char *opened = fdpath ? realpath(fdpath, NULL) : NULL;
	ok = ok && opened && path_beneath(opened, root) && path_beneath(opened, cwd);
	free(fdpath);
	free(opened);
	Buf b = {0};
	buf_append(&b, "", 0);
	char chunk[4096];
	ssize_t n = 0;
	while (ok && (n = read(fd, chunk, sizeof chunk)) != 0) {
		if (n < 0 && errno == EINTR) continue;
		if (n < 0 || b.len + (size_t)n > 1024 * 1024 || memchr(chunk, 0, (size_t)n)) {
			ok = false;
			break;
		}
		buf_append(&b, chunk, (size_t)n);
	}
	if (fd >= 0) close(fd);
	json_t *utf8 = ok ? json_string(b.p) : NULL;
	if (!utf8) ok = false;
	json_decref(utf8);
	if (!ok) {
		fprintf(
		    stderr,
		    "resources: expected a readable UTF-8 regular file no larger than 1 MiB: %s\n",
		    path);
		buf_release(&b);
	} else if (location) {
		if (skill) {
			char *slash = strrchr(resolved, '/');
			*slash = 0;
		}
		*location = strdup(resolved);
	}
	free(path);
	free(resolved);
	free(root);
	return ok ? b.p : NULL;
}

typedef struct {
	char *name, *description;
	bool manual;
} Frontmatter;
static void frontmatter_free(Frontmatter *f) {
	free(f->name);
	free(f->description);
}
static char *trim(char *s) {
	while (isspace((unsigned char)*s)) s++;
	size_t n = strlen(s);
	while (n && isspace((unsigned char)s[n - 1])) s[--n] = 0;
	return s;
}
static char *yaml_scalar(char *s) {
	s = trim(s);
	size_t n = strlen(s);
	if (n >= 2 && ((s[0] == '\'' && s[n - 1] == '\'') || (s[0] == '"' && s[n - 1] == '"'))) {
		if (s[0] == '"') {
			json_error_t e;
			json_t *v = json_loads(s, JSON_DECODE_ANY, &e);
			if (json_is_string(v)) {
				char *result = strdup(json_string_value(v));
				json_decref(v);
				return result;
			}
			json_decref(v);
		}
		s[n - 1] = 0;
		s++;
	}
	return strdup(s);
}

/* The supported metadata surface is scalar name/description/disable-model-invocation,
 * plus indented literal/folded descriptions. Other frontmatter is stripped. */
static const char *frontmatter_body(const char *text, Frontmatter *meta) {
	if (strncmp(text, "---\n", 4) && strncmp(text, "---\r\n", 5)) return text;
	const char *start = strchr(text, '\n') + 1, *p = start, *end = NULL, *body = NULL;
	while (*p) {
		const char *next = strchr(p, '\n');
		size_t n = next ? (size_t)(next - p) : strlen(p);
		if (n && p[n - 1] == '\r') n--;
		if (n == 3 && !strncmp(p, "---", 3)) {
			end = p;
			body = next ? next + 1 : p + strlen(p);
			break;
		}
		if (!next) break;
		p = next + 1;
	}
	if (!end) {
		session_error("unterminated YAML frontmatter");
		return NULL;
	}
	if (!meta) return body;
	char *header = strndup(start, (size_t)(end - start)), *save = NULL;
	bool description_lines = false, folded = false;
	for (char *line = strtok_r(header, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
		if (description_lines && (*line == ' ' || *line == '\t')) {
			char *extra = trim(line),
			     *joined = str_fmt("%s%s%s", meta->description ?: "",
					       meta->description && *meta->description
						   ? (folded ? " " : "\n")
						   : "",
					       extra);
			free(meta->description);
			meta->description = joined;
			continue;
		}
		description_lines = false;
		char *colon = strchr(line, ':');
		if (!colon) continue;
		*colon = 0;
		char *key = trim(line), *value = yaml_scalar(colon + 1);
		if (!strcmp(key, "name")) {
			free(meta->name);
			meta->name = strdup(value);
		}
		if (!strcmp(key, "description")) {
			free(meta->description);
			description_lines = value[0] == '|' || value[0] == '>';
			folded = value[0] == '>';
			meta->description = strdup(description_lines ? "" : value);
		}
		if (!strcmp(key, "disable-model-invocation")) meta->manual = !strcmp(value, "true");
		free(value);
	}
	free(header);
	return body;
}

static char *words_join(const Words *words, size_t from) {
	Buf b = {0};
	buf_append(&b, "", 0);
	for (size_t i = from; i < words->n; i++) {
		if (i > from) buf_append(&b, " ", 1);
		buf_append(&b, words->v[i], strlen(words->v[i]));
	}
	return b.p;
}

static char *template_expand(const char *cwd, const char *args) {
	Words w = {0};
	if (!words_parse(args, &w)) return NULL;
	if (!w.n) {
		words_free(&w);
		session_error("usage: /template NAME [ARGS]");
		return NULL;
	}
	char *text = resource_read(cwd, "prompts", w.v[0], false, NULL);
	if (!text) {
		words_free(&w);
		return NULL;
	}
	const char *body = frontmatter_body(text, NULL);
	if (!body) {
		free(text);
		words_free(&w);
		return NULL;
	}
	char *all = words_join(&w, 1);
	Buf b = {0};
	buf_append(&b, "", 0);
	for (const char *p = body; *p;) {
		const char *value = NULL;
		size_t advance = 1;
		if (*p == '$' && p[1] >= '1' && p[1] <= '9') {
			size_t idx = (size_t)(p[1] - '0');
			value = idx < w.n ? w.v[idx] : "";
			advance = 2;
		} else if (!strncmp(p, "$ARGUMENTS", 10)) {
			value = all;
			advance = 10;
		} else if (!strncmp(p, "$@", 2)) {
			value = all;
			advance = 2;
		}
		if (value) buf_append(&b, value, strlen(value));
		else buf_append(&b, p, 1);
		p += advance;
	}
	free(all);
	free(text);
	words_free(&w);
	return b.p;
}

static char *skill_expand(const char *cwd, const char *args) {
	Words w = {0};
	if (!words_parse(args, &w)) return NULL;
	if (!w.n) {
		words_free(&w);
		session_error("usage: /skill:NAME [request]");
		return NULL;
	}
	char *location = NULL, *text = resource_read(cwd, "skills", w.v[0], true, &location);
	if (!text) {
		words_free(&w);
		return NULL;
	}
	const char *body = frontmatter_body(text, NULL);
	char *request = words_join(&w, 1);
	char *result = body ? str_fmt("Skill: %s\nSkill directory: %s\n\n%s\n\nUser request: %s",
				      w.v[0], location, body, request)
			    : NULL;
	free(text);
	free(location);
	free(request);
	words_free(&w);
	return result;
}

static char *skills_catalog(const char *cwd, bool include_manual) {
	Buf b = {0};
	buf_append(&b, "", 0);
	Words roots = resource_roots(cwd, "skills");
	json_t *seen = json_object();
	for (size_t r = 0; r < roots.n; r++) {
		char *root = roots.v[r];
		struct dirent **entries = NULL;
		int count = scandir(root, &entries, NULL, alphasort);
		if (count < 0) {
			fprintf(stderr, "resources: cannot enumerate skills: %s\n",
				strerror(errno));
			continue;
		}
		for (int i = 0; i < count; i++) {
			const char *name = entries[i]->d_name;
			if (resource_name(name) && !json_object_get(seen, name)) {
				json_object_set_new(seen, name, json_true());
				char *text = resource_read(cwd, "skills", name, true, NULL);
				if (text) {
					Frontmatter meta = {0};
					const char *body = frontmatter_body(text, &meta);
					if (body && (!meta.name || !strcmp(meta.name, name)) &&
					    (include_manual || !meta.manual)) {
						char *entry = str_fmt(
						    "- %s%s: %s\n", name,
						    meta.manual ? " (manual only)" : "",
						    meta.description ?: "No description provided.");
						buf_append(&b, entry, strlen(entry));
						free(entry);
					} else if (body && meta.name && strcmp(meta.name, name))
						fprintf(stderr,
							"resources: skill name must match "
							"directory: %s\n",
							name);
					frontmatter_free(&meta);
					free(text);
				}
			}
			free(entries[i]);
		}
		free(entries);
	}
	words_free(&roots);
	json_decref(seen);
	return b.p;
}

static char *project_prompt(const char *cwd) {
	char *context = context_prompt(cwd);
	if (!context) return NULL;
	char *catalog = skills_catalog(cwd, false);
	if (!*catalog) {
		free(catalog);
		return context;
	}
	char *prompt = str_fmt("%s\n\nAvailable project skills (metadata only; invoke /skill:NAME "
			       "to load instructions):\n%s",
			       context, catalog);
	free(context);
	free(catalog);
	return prompt;
}

/* NULL denotes invalid resource syntax; ordinary user prompts are copied. */
static char *resource_prompt(const char *cwd, const char *prompt) {
	if (!strncmp(prompt, "/template", 9) && (!prompt[9] || isspace((unsigned char)prompt[9])))
		return template_expand(cwd, prompt + 9);
	if (!strncmp(prompt, "/skill:", 7)) return skill_expand(cwd, prompt + 7);
	return strdup(prompt);
}

static bool history_branch(const History *history, const char *args, const char *cwd,
			   const char *model) {
	Words w = {0};
	if (!words_parse(args, &w)) return false;
	if (w.n != 2) {
		words_free(&w);
		return session_error("usage: /branch N FILE");
	}
	char *end;
	errno = 0;
	unsigned long long value = strtoull(w.v[0], &end, 10);
	bool valid = *w.v[0] && w.v[0][0] != '-' && !*end && !errno && value < history->len;
	size_t n = valid ? (size_t)value : 0;
	valid = valid && history->msgs[n].role == ROLE_ASSISTANT && history->msgs[n].ncalls == 0;
	bool ok = false;
	if (!valid)
		session_error(
		    "branch index must identify a settled assistant response from /history");
	else {
		History prefix = *history;
		prefix.len = n + 1;
		prefix.summary = NULL;
		prefix.summary_through = 0;
		json_t *messages = history_to_json(&prefix);
		valid = history_validate(messages);
		json_decref(messages);
		if (!valid) session_error("branch prefix is not a complete valid transcript");
		else ok = session_export(w.v[1], &prefix, cwd, model);
		if (ok) fprintf(stderr, "branched through %zu to %s\n", n, w.v[1]);
	}
	words_free(&w);
	return ok;
}
static void history_list(const History *history) {
	const char *roles[] = {"system", "user", "assistant", "tool"};
	for (size_t i = 0; i < history->len; i++)
		fprintf(stderr, "%zu %s%s\n", i, roles[history->msgs[i].role],
			history->msgs[i].role == ROLE_ASSISTANT && history->msgs[i].ncalls == 0
			    ? " (settled)"
			    : "");
}
