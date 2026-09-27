/* Four native color slots; no ANSI enters structured event payloads. */
static char g_theme_colors[4][32];
static pthread_mutex_t g_theme_mutex = PTHREAD_MUTEX_INITIALIZER;
static void theme_write(FILE *out, int slot, const char *data, size_t n) {
	pthread_mutex_lock(&g_theme_mutex);
	if (*g_theme_colors[slot]) fputs(g_theme_colors[slot], out);
	fwrite(data, 1, n, out);
	if (*g_theme_colors[slot]) fputs("\033[0m", out);
	fflush(out);
	pthread_mutex_unlock(&g_theme_mutex);
}
