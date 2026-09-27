/* Native pinned bundles. All mutations use directory descriptors and a package lock. */
#include <linux/fs.h>
#include <openssl/sha.h>
#include <sys/syscall.h>
static bool package_resources_validate(json_t *bundle);

static char *bounded_read_fd(int fd, size_t cap) {
	struct stat st;
	Buf b = {0};
	buf_append(&b, "", 0);
	bool ok = fd >= 0 && !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_size >= 0 &&
		  (uint64_t)st.st_size <= cap;
	char bytes[8192];
	ssize_t n;
	while (ok && (n = read(fd, bytes, sizeof bytes))) {
		if (n < 0 && errno == EINTR) continue;
		if (n < 0 || b.len + (size_t)n > cap || memchr(bytes, 0, (size_t)n)) {
			ok = false;
			break;
		}
		buf_append(&b, bytes, (size_t)n);
	}
	json_t *s = ok ? json_string(b.p) : NULL;
	ok = ok && s;
	json_decref(s);
	if (!ok) {
		buf_release(&b);
		return NULL;
	}
	return b.p;
}
static void sha_hex(const char *s, size_t n, char out[65]) {
	unsigned char hash[SHA256_DIGEST_LENGTH];
	SHA256((const unsigned char *)s, n, hash);
	for (size_t i = 0; i < sizeof hash; i++) snprintf(out + i * 2, 3, "%02x", hash[i]);
}
static int safe_dir_at(int parent, const char *name, bool create) {
	if (create && mkdirat(parent, name, 0700) && errno != EEXIST) return -1;
	return openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
}
static int packages_dir(const char *cwd, bool create) {
	int root = open(cwd, O_RDONLY | O_DIRECTORY | O_CLOEXEC), pi = -1, out = -1;
	if (root >= 0) pi = safe_dir_at(root, ".pi", create);
	if (pi >= 0) out = safe_dir_at(pi, "packages", create);
	if (pi >= 0) close(pi);
	if (root >= 0) close(root);
	return out;
}
static bool package_version(const char *s) {
	if (!s || !*s || strlen(s) > 64) return false;
	for (; *s; s++)
		if (!((*s >= 'a' && *s <= 'z') || (*s >= 'A' && *s <= 'Z') ||
		      (*s >= '0' && *s <= '9') || *s == '.' || *s == '-'))
			return false;
	return true;
}
static bool package_path(const char *path, bool executable) {
	if (!path || !*path || strchr(path, '\\')) return false;
	char *copy = strdup(path), *parts[4] = {0}, *p = copy;
	size_t n = 0;
	while (p && n < 4) {
		parts[n++] = p;
		char *slash = strchr(p, '/');
		if (slash) {
			*slash = 0;
			p = slash + 1;
		} else p = NULL;
	}
	bool ok = !p && (n == 2 || n == 3);
	for (size_t i = 0; i < n; i++)
		if (!*parts[i] || !strcmp(parts[i], ".") || !strcmp(parts[i], "..")) ok = false;
	if (ok && n == 3)
		ok = (!strcmp(parts[0], "skills") && resource_name(parts[1]) &&
		      !strcmp(parts[2], "SKILL.md") && !executable) ||
		     (!strcmp(parts[0], "extensions") && !strcmp(parts[1], "bin") &&
		      resource_name(parts[2]));
	else if (ok) {
		char *dot = strrchr(parts[1], '.');
		ok = dot && !executable;
		if (ok) {
			*dot = 0;
			ok = resource_name(parts[1]) &&
			     ((!strcmp(parts[0], "prompts") && !strcmp(dot + 1, "md")) ||
			      ((!strcmp(parts[0], "themes") || !strcmp(parts[0], "extensions")) &&
			       !strcmp(dot + 1, "json")));
		}
	}
	free(copy);
	return ok;
}
static json_t *bundle_parse(const char *text) {
	json_error_t error;
	json_t *b = json_loads(text, JSON_REJECT_DUPLICATES, &error);
	json_t *files = json_object_get(b, "files"), *names = json_object();
	bool ok = json_is_object(b) && json_is_integer(json_object_get(b, "schema_version")) &&
		  json_integer_value(json_object_get(b, "schema_version")) == 1 &&
		  resource_name(json_get_str(b, "name") ?: "") &&
		  package_version(json_get_str(b, "version")) && json_is_array(files) &&
		  json_array_size(files) <= 64;
	size_t i;
	json_t *f;
	json_array_foreach(files, i, f) {
		const char *path = json_get_str(f, "path"), *content = json_get_str(f, "content");
		json_t *x = json_object_get(f, "executable");
		bool exec = json_is_true(x);
		if (!json_is_object(f) || !package_path(path, exec) || !content ||
		    json_string_length(json_object_get(f, "content")) != strlen(content) ||
		    strlen(content) > 1024 * 1024 || (x && !json_is_boolean(x)) ||
		    (path && json_object_get(names, path)))
			ok = false;
		if (path) json_object_set_new(names, path, json_true());
	}
	json_decref(names);
	if (!ok) {
		json_decref(b);
		session_error(
		    "invalid package bundle, resource path, duplicate file, or file limit");
		return NULL;
	}
	return b;
}
static int package_file_parent(int root, const char *path, bool create, char **leaf) {
	char *copy = strdup(path), *part = copy, *slash;
	int dir = dup(root);
	while ((slash = strchr(part, '/'))) {
		*slash = 0;
		int next = safe_dir_at(dir, part, create);
		close(dir);
		dir = next;
		if (dir < 0) break;
		part = slash + 1;
	}
	*leaf = strdup(part);
	free(copy);
	return dir;
}
static bool package_write(int root, const char *path, const char *content, bool executable) {
	char *leaf;
	int parent = package_file_parent(root, path, true, &leaf);
	int fd = parent < 0
		     ? -1
		     : openat(parent, leaf, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
			      executable ? 0700 : 0600);
	bool ok = fd >= 0;
	size_t off = 0, len = strlen(content);
	while (ok && off < len) {
		ssize_t n = write(fd, content + off, len - off);
		if (n < 0 && errno == EINTR) continue;
		if (n <= 0) {
			ok = false;
			break;
		}
		off += (size_t)n;
	}
	if (fd >= 0) {
		if (fsync(fd)) ok = false;
		close(fd);
	}
	if (parent >= 0) close(parent);
	free(leaf);
	return ok;
}
static bool package_tree_known(int root, const char *prefix, json_t *expected) {
	DIR *dir = fdopendir(openat(root, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC));
	if (!dir) return false;
	bool ok = true;
	struct dirent *ent;
	while (ok && (ent = readdir(dir))) {
		if (!strcmp(ent->d_name, ".") || !strcmp(ent->d_name, "..")) continue;
		char *path = *prefix ? str_fmt("%s/%s", prefix, ent->d_name) : strdup(ent->d_name);
		struct stat st;
		if (fstatat(root, ent->d_name, &st, AT_SYMLINK_NOFOLLOW)) ok = false;
		else if (S_ISDIR(st.st_mode)) {
			bool used = false;
			const char *key;
			json_t *v;
			json_object_foreach(expected, key, v) {
				(void)v;
				if (path_beneath(key, path)) used = true;
			}
			int child = safe_dir_at(root, ent->d_name, false);
			ok = used && child >= 0 && package_tree_known(child, path, expected);
			if (child >= 0) close(child);
		} else ok = S_ISREG(st.st_mode) && json_object_get(expected, path);
		free(path);
	}
	closedir(dir);
	return ok;
}
static bool package_unlink_tree(int root) {
	DIR *dir = fdopendir(openat(root, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC));
	if (!dir) return false;
	bool ok = true;
	struct dirent *e;
	while ((e = readdir(dir))) {
		if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
		struct stat st;
		if (fstatat(root, e->d_name, &st, AT_SYMLINK_NOFOLLOW)) {
			ok = false;
			continue;
		}
		if (S_ISDIR(st.st_mode)) {
			int sub = safe_dir_at(root, e->d_name, false);
			if (sub < 0) {
				ok = false;
				continue;
			}
			bool removed = package_unlink_tree(sub);
			close(sub);
			if (!removed || unlinkat(root, e->d_name, AT_REMOVEDIR)) ok = false;
		} else if (S_ISREG(st.st_mode)) {
			if (unlinkat(root, e->d_name, 0)) ok = false;
		} else ok = false;
	}
	closedir(dir);
	return ok;
}
static json_t *package_stored(int root, const char *name, bool verify_files, char hash[65]) {
	int fd = openat(root, ".bundle.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
	char *raw = bounded_read_fd(fd, 8 * 1024 * 1024);
	if (fd >= 0) close(fd);
	json_t *bundle = raw ? bundle_parse(raw) : NULL;
	if (raw) sha_hex(raw, strlen(raw), hash);
	free(raw);
	fd = openat(root, ".pin", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
	char *pin = bounded_read_fd(fd, 64);
	if (fd >= 0) close(fd);
	bool ok =
	    bundle && pin && !strcmp(hash, pin) && !strcmp(json_get_str(bundle, "name"), name);
	free(pin);
	json_t *expected = json_object();
	json_object_set_new(expected, ".bundle.json", json_true());
	json_object_set_new(expected, ".pin", json_true());
	size_t i;
	json_t *f;
	json_array_foreach(json_object_get(bundle, "files"), i, f) {
		const char *path = json_get_str(f, "path");
		json_object_set_new(expected, path, json_true());
		if (verify_files) {
			char *leaf;
			int parent = package_file_parent(root, path, false, &leaf);
			int file = parent < 0
				       ? -1
				       : openat(parent, leaf,
						O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
			struct stat st;
			char *text = bounded_read_fd(file, 1024 * 1024);
			bool executable = json_is_true(json_object_get(f, "executable"));
			if (!text || strcmp(text, json_get_str(f, "content")) || fstat(file, &st) ||
			    ((st.st_mode & 0111) != 0) != executable)
				ok = false;
			free(text);
			free(leaf);
			if (file >= 0) close(file);
			if (parent >= 0) close(parent);
		}
	}
	if (verify_files && !package_tree_known(root, "", expected)) ok = false;
	json_decref(expected);
	if (!ok) {
		json_decref(bundle);
		session_error("package metadata/content modified, unexpected files, or symlink; "
			      "refusing operation");
		return NULL;
	}
	return bundle;
}
static int package_command(const char *cwd, const char *operation, const char *argument,
			   const char *pin) {
	int root = packages_dir(cwd, true);
	if (root < 0) {
		session_error("cannot open package directory without following symlinks");
		return 1;
	}
	int lock = openat(root, ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
	struct stat st;
	if (lock < 0 || fstat(lock, &st) || !S_ISREG(st.st_mode) || flock(lock, LOCK_EX)) {
		if (lock >= 0) close(lock);
		close(root);
		return 1;
	}
	bool ok = false;
	if (!strcmp(operation, "list")) {
		struct dirent **entries = NULL;
		char *path = str_fmt("/proc/self/fd/%d", root);
		int n = scandir(path, &entries, NULL, alphasort);
		free(path);
		ok = n >= 0;
		for (int i = 0; i < n; i++) {
			const char *name = entries[i]->d_name;
			if (resource_name(name)) {
				int dir = safe_dir_at(root, name, false);
				char sha[65];
				json_t *b = dir >= 0 ? package_stored(dir, name, false, sha) : NULL;
				if (b) {
					printf("%s\t%s\t%s\n", name, json_get_str(b, "version"),
					       sha);
					json_decref(b);
				} else ok = false;
				if (dir >= 0) close(dir);
			}
			free(entries[i]);
		}
		free(entries);
	} else if (!strcmp(operation, "remove")) {
		if (!resource_name(argument)) session_error("invalid package name");
		else {
			int dir = safe_dir_at(root, argument, false);
			char sha[65];
			json_t *b = dir >= 0 ? package_stored(dir, argument, true, sha) : NULL;
			if (b) {
				ok = package_unlink_tree(dir) &&
				     !unlinkat(root, argument, AT_REMOVEDIR);
				json_decref(b);
			} else session_error("cannot remove missing or invalid package");
			if (dir >= 0) close(dir);
		}
	} else {
		int fd = open(argument, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
		char *raw = bounded_read_fd(fd, 8 * 1024 * 1024);
		if (fd >= 0) close(fd);
		char sha[65];
		if (raw) sha_hex(raw, strlen(raw), sha);
		if (!raw || !pin || strlen(pin) != 64 || strcasecmp(pin, sha))
			session_error(
			    "package SHA-256 mismatch or unreadable bundle (8 MiB maximum)");
		else {
			json_t *bundle = bundle_parse(raw);
			if (bundle && !package_resources_validate(bundle)) {
				json_decref(bundle);
				bundle = NULL;
			}
			if (bundle) {
				const char *name = json_get_str(bundle, "name");
				char stage[96];
				snprintf(stage, sizeof stage, ".stage-%ld-%llu", (long)getpid(),
					 (unsigned long long)time(NULL));
				if (!mkdirat(root, stage, 0700)) {
					int dir = safe_dir_at(root, stage, false);
					ok = dir >= 0;
					size_t i;
					json_t *f;
					json_array_foreach(json_object_get(bundle, "files"), i,
							   f) if (ok) ok =
					    package_write(
						dir, json_get_str(f, "path"),
						json_get_str(f, "content"),
						json_is_true(json_object_get(f, "executable")));
					if (ok)
						ok = package_write(dir, ".bundle.json", raw,
								   false) &&
						     package_write(dir, ".pin", sha, false) &&
						     !fsync(dir);
					if (ok)
						ok = !syscall(SYS_renameat2, root, stage, root,
							      name, RENAME_NOREPLACE);
					if (!ok && dir >= 0) package_unlink_tree(dir);
					if (dir >= 0) close(dir);
					if (!ok) unlinkat(root, stage, AT_REMOVEDIR);
				}
				if (!ok)
					session_error("package install failed; existing names "
						      "require explicit removal");
				json_decref(bundle);
			}
		}
		free(raw);
	}
	if (ok) fsync(root);
	flock(lock, LOCK_UN);
	close(lock);
	close(root);
	return ok ? 0 : 1;
}
/* Deterministic project-first roots; package metadata must be authentic to its pin. */
static Words resource_roots(const char *cwd, const char *kind) {
	Words out = {0};
	char *local = str_fmt("%s/.pi/%s", cwd, kind);
	struct stat st;
	if (!lstat(local, &st)) {
		char *resolved = realpath(local, NULL);
		if (resolved && path_beneath(resolved, cwd) && !stat(resolved, &st) &&
		    S_ISDIR(st.st_mode)) {
			out.v = realloc(out.v, (out.n + 1) * sizeof *out.v);
			out.v[out.n++] = resolved;
		} else free(resolved);
	}
	free(local);
	int root = packages_dir(cwd, false);
	if (root < 0) return out;
	char *path = str_fmt("/proc/self/fd/%d", root);
	struct dirent **entries = NULL;
	int n = scandir(path, &entries, NULL, alphasort);
	free(path);
	for (int i = 0; i < n; i++) {
		const char *name = entries[i]->d_name;
		if (resource_name(name)) {
			int dir = safe_dir_at(root, name, false);
			char sha[65];
			json_t *b = dir >= 0 ? package_stored(dir, name, false, sha) : NULL;
			if (b) {
				char *candidate = str_fmt("%s/.pi/packages/%s/%s", cwd, name, kind);
				if (!lstat(candidate, &st) && S_ISDIR(st.st_mode)) {
					out.v = realloc(out.v, (out.n + 1) * sizeof *out.v);
					out.v[out.n++] = candidate;
				} else free(candidate);
				json_decref(b);
			}
			if (dir >= 0) close(dir);
		}
		free(entries[i]);
	}
	free(entries);
	close(root);
	return out;
}
