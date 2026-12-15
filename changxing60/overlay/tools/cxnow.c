/* cxnow -- report the node the panel is actually using, plus its last measured delay.
 *
 * mihomo's /proxies lists every group and node. The visible chain starts at the main Selector
 * group and may go through nested groups ("now" of one group points at another group), so walk
 * it down to a real node. The delay comes from that node's "history" (the last probe mihomo ran).
 *
 * Writes /tmp/sc-now (name) and /tmp/sc-now-delay (ms, -1 when unknown) for the panel.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <strings.h>
#include <sys/time.h>
#include <time.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>

static int port = 9999;
/* Whole-run deadline, as cxpick: per-read timeouts alone let a
 * trickling controller hold cxnow (and the panel refresh) unbounded. */
static long deadline_ms;
static long now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
static long left_ms(void) { return deadline_ms - now_ms(); }

/* One HTTP exchange with 3 s socket timeouts, a checked 2xx status and
 * truncation detection: a wedged controller used to hang the panel helper
 * for ever, and a 404/500 body was parsed as if it were data. */
static int http(const char *path, char *out, int outsz)
{
	if (left_ms() <= 0) return -1;
	int fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd < 0) return -1;
	struct sockaddr_in sa;
	memset(&sa, 0, sizeof sa);
	sa.sin_family = AF_INET;
	sa.sin_port = htons(port);
	sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	/* Non-blocking connect bounded by the deadline, as cxpick:
	 * SO_SNDTIMEO does not bound a blocking connect(). */
	int flags = fcntl(fd, F_GETFL, 0);
	if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) { close(fd); return -1; }
	if (connect(fd, (struct sockaddr *)&sa, sizeof sa) < 0) {
		if (errno != EINPROGRESS) { close(fd); return -1; }
		long left = left_ms();
		struct pollfd pfd = { fd, POLLOUT, 0 };
		int err = 0; socklen_t elen = sizeof err;
		if (left <= 0 || poll(&pfd, 1, (int)(left < 3000 ? left : 3000)) <= 0 ||
		    getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) < 0 || err) {
			close(fd); return -1;
		}
	}
	if (fcntl(fd, F_SETFL, flags) < 0) { close(fd); return -1; }
	{
		long left = left_ms();
		if (left <= 0) { close(fd); return -1; }
		long cap = left < 3000 ? left : 3000;
		struct timeval tv = { cap / 1000, (cap % 1000) * 1000 };
		setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
		setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
	}

	char req[1024];
	int n = snprintf(req, sizeof req,
		"GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", path);
	if (n <= 0 || n >= (int)sizeof req) { close(fd); return -1; }
	for (int off = 0; off < n; ) {
		int w = write(fd, req + off, n - off);
		if (w < 0 && errno == EINTR) continue;
		if (w <= 0) { close(fd); return -1; }
		off += w;
	}
	int total = 0, truncated = 0;
	for (;;) {
		long left = left_ms();
		if (left <= 0) { close(fd); return -1; }
		long cap = left < 3000 ? left : 3000;
		struct timeval tv = { cap / 1000, (cap % 1000) * 1000 };
		setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
		if (total >= outsz - 1) {
			char extra;
			if (read(fd, &extra, 1) > 0) truncated = 1;
			break;
		}
		int r = read(fd, out + total, outsz - 1 - total);
		if (r < 0 && errno == EINTR) continue;
		if (r < 0) { close(fd); return -1; }   /* timeout/error is not EOF */
		if (r == 0) break;
		total += r;
	}
	out[total] = 0;
	close(fd);
	if (truncated) return -1;

	int status = 0;
	if (sscanf(out, "HTTP/%*d.%*d %d", &status) != 1 || status < 200 || status >= 300)
		return -1;
	char *b = strstr(out, "\r\n\r\n");
	if (!b) return -1;
	/* Content-Length, when sent, must match what arrived. */
	char *cl = strcasestr(out, "\r\nContent-Length:");
	long want = -1;
	if (cl && cl < b) want = strtol(cl + 17, NULL, 10);
	b += 4;
	int blen = total - (int)(b - out);
	if (want >= 0 && blen < want) return -1;
	memmove(out, b, blen);
	out[blen] = 0;
	return blen;
}

/* Decode one JSON string body (p just past the opening quote) into out.
 * Handles \" \\ \/ \b \f \n \r \t and \uXXXX (UTF-8 encoded, surrogate
 * pairs included). Returns pointer past the closing quote, or NULL on
 * malformed input or when the decoded value does not fit -- a truncated
 * name must never be PUT back as if it were the node. */
static char *json_decode(char *p, char *out, int n)
{
	int o = 0;
	while (*p && *p != '"') {
		unsigned cp;
		if ((unsigned char)*p < 0x20) return NULL;
		if (*p != '\\') {
			if (o + 1 >= n) return NULL;
			out[o++] = *p++;
			continue;
		}
		p++;
		switch (*p++) {
		case '"': cp = '"'; break;
		case '\\': cp = '\\'; break;
		case '/': cp = '/'; break;
		case 'b': cp = '\b'; break;
		case 'f': cp = '\f'; break;
		case 'n': cp = '\n'; break;
		case 'r': cp = '\r'; break;
		case 't': cp = '\t'; break;
		case 'u': {
			cp = 0;
			for (int i = 0; i < 4; i++) {
				char h = *p++;
				cp <<= 4;
				if (h >= '0' && h <= '9') cp |= (unsigned)(h - '0');
				else if (h >= 'a' && h <= 'f') cp |= (unsigned)(h - 'a' + 10);
				else if (h >= 'A' && h <= 'F') cp |= (unsigned)(h - 'A' + 10);
				else return NULL;
			}
			if (cp >= 0xd800 && cp <= 0xdbff) {
				unsigned lo = 0;
				if (p[0] != '\\' || p[1] != 'u') return NULL;
				p += 2;
				for (int i = 0; i < 4; i++) {
					char h = *p++;
					lo <<= 4;
					if (h >= '0' && h <= '9') lo |= (unsigned)(h - '0');
					else if (h >= 'a' && h <= 'f') lo |= (unsigned)(h - 'a' + 10);
					else if (h >= 'A' && h <= 'F') lo |= (unsigned)(h - 'A' + 10);
					else return NULL;
				}
				if (lo < 0xdc00 || lo > 0xdfff) return NULL;
				cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
			} else if (cp >= 0xdc00 && cp <= 0xdfff) return NULL;
			break;
		}
		default: return NULL;
		}
		if (cp == 0) return NULL;
		char enc[4];
		int elen;
		if (cp < 0x80) { enc[0] = (char)cp; elen = 1; }
		else if (cp < 0x800) {
			enc[0] = (char)(0xc0 | (cp >> 6)); enc[1] = (char)(0x80 | (cp & 0x3f)); elen = 2;
		} else if (cp < 0x10000) {
			enc[0] = (char)(0xe0 | (cp >> 12)); enc[1] = (char)(0x80 | ((cp >> 6) & 0x3f));
			enc[2] = (char)(0x80 | (cp & 0x3f)); elen = 3;
		} else {
			enc[0] = (char)(0xf0 | (cp >> 18)); enc[1] = (char)(0x80 | ((cp >> 12) & 0x3f));
			enc[2] = (char)(0x80 | ((cp >> 6) & 0x3f)); enc[3] = (char)(0x80 | (cp & 0x3f)); elen = 4;
		}
		if (o + elen >= n) return NULL;
		memcpy(out + o, enc, elen);
		o += elen;
	}
	if (*p != '"') return NULL;
	out[o] = 0;
	return p + 1;
}

/* read the JSON string value of "key":"..." starting at p; NULL if absent/malformed/too long */
static char *strval(char *p, const char *key, char *out, int n)
{
	char pat[64];
	snprintf(pat, sizeof pat, "\"%s\":\"", key);
	p = strstr(p, pat);
	if (!p) return NULL;
	return json_decode(p + strlen(pat), out, n);
}

/* End of the JSON object starting at p (its '{' may be preceded by
 * "\"name\":"): brace matching that skips strings. Searches for
 * type/now/history must stay inside the node's own object -- an
 * unbounded strstr borrowed the next node's history/type. */
static char *obj_end(char *p)
{
	char *o = strchr(p, '{');
	if (!o) return p + strlen(p);
	int depth = 0, in_str = 0, esc = 0;
	for (char *q = o; *q; q++) {
		if (in_str) {
			if (esc) esc = 0;
			else if (*q == '\\') esc = 1;
			else if (*q == '"') in_str = 0;
			continue;
		}
		if (*q == '"') in_str = 1;
		else if (*q == '{') depth++;
		else if (*q == '}' && --depth == 0) return q + 1;
	}
	return o + strlen(o);
}
static char *strval_in(char *p, char *end, const char *key, char *out, int n)
{
	char pat[64];
	snprintf(pat, sizeof pat, "\"%s\":\"", key);
	char *q = strstr(p, pat);
	if (!q || q >= end) return NULL;
	char *r = json_decode(q + strlen(pat), out, n);
	return r && r <= end ? r : NULL;
}

/* Ranking for the selector to start from: 3 = the config's main selector, 0 = mihomo's built-in
 * GLOBAL (only used when nothing else exists), 1 = a manual-switch selector, 2 = anything else. */
static int group_rank(const char *n)
{
	if (!strcmp(n, "GLOBAL") || !strcmp(n, "COMPATIBLE") || !strcmp(n, "PASS")) return 0;
	if (strstr(n, "节点选择") || !strcasecmp(n, "proxy") || !strcasecmp(n, "select")) return 3;
	if (strstr(n, "手动切换")) return 1;
	return 2;
}

static int is_group(const char *t)
{
	/* Groups only: Direct/Reject/Compatible/Pass are built-in outbound
	 * leaves, and walking into one made it the "group" to test/PUT. */
	static const char *g[] = { "Selector", "URLTest", "Fallback", "LoadBalance", "Relay" };
	for (unsigned i = 0; i < sizeof g / sizeof g[0]; i++)
		if (strcmp(t, g[i]) == 0) return 1;
	return 0;
}

/* "<name>":{ ... } -- names are used verbatim; a quote inside a name would defeat this, but the
 * panel only needs a best-effort label and every stock config keeps names plain. */
static char *find_obj(char *buf, const char *name)
{
	/* name is decoded; the document carries it JSON-escaped */
	char pat[1664];
	int o = snprintf(pat, sizeof pat, "\"");
	for (const char *s = name; *s; s++) {
		if (o >= (int)sizeof pat - 8) return NULL;   /* truncated pattern matches the wrong object */
		unsigned char c = (unsigned char)*s;
		if (c == '"' || c == '\\') { pat[o++] = '\\'; pat[o++] = *s; }
		else if (c < 0x20) o += snprintf(pat + o, sizeof pat - o, "\\u%04x", c);
		else pat[o++] = *s;
	}
	snprintf(pat + o, sizeof pat - o, "\":{");
	return strstr(buf, pat);
}

/* Subscription configs put the country in front of the node name as a pair of regional-indicator
 * emoji (U+1F1E6..U+1F1FF), e.g. the Hong Kong flag followed by " 香港-HKBN-2x". The panel has no
 * emoji glyphs (it drops them), which left the label without the country at all. Rewrite a flag
 * pair as its two ASCII letters, giving "HK 香港-HKBN-2x"; the 8x16 font has those, and the rest
 * of the name is copied verbatim. */
static int utf8_decode(const unsigned char *s, unsigned *cp)
{
	unsigned char c = s[0];
	if (c < 0x80) { *cp = c; return 1; }
	if ((c & 0xE0) == 0xC0 && (s[1] & 0xC0) == 0x80) {
		*cp = ((unsigned)(c & 0x1F) << 6) | (s[1] & 0x3F);
		return 2;
	}
	if ((c & 0xF0) == 0xE0 && (s[1] & 0xC0) == 0x80 && (s[2] & 0xC0) == 0x80) {
		*cp = ((unsigned)(c & 0x0F) << 12) | ((unsigned)(s[1] & 0x3F) << 6) | (s[2] & 0x3F);
		return 3;
	}
	if ((c & 0xF8) == 0xF0 && (s[1] & 0xC0) == 0x80 && (s[2] & 0xC0) == 0x80 && (s[3] & 0xC0) == 0x80) {
		*cp = ((unsigned)(c & 0x07) << 18) | ((unsigned)(s[1] & 0x3F) << 12) |
		      ((unsigned)(s[2] & 0x3F) << 6) | (s[3] & 0x3F);
		return 4;
	}
	*cp = c;
	return 1;
}

/* A-Z for the 26 regional indicator symbols, 0 for anything else. */
static int region_letter(unsigned cp)
{
	return cp >= 0x1F1E6 && cp <= 0x1F1FF ? 'A' + (int)(cp - 0x1F1E6) : 0;
}

static void display_name(const char *in, char *out, int n)
{
	const unsigned char *p = (const unsigned char *)in;
	int o = 0;
	while (*p && o < n - 1) {
		unsigned cp = 0, ncp = 0;
		int len = utf8_decode(p, &cp);
		int nlen = p[len] ? utf8_decode(p + len, &ncp) : 0;
		int a = region_letter(cp), b = region_letter(ncp);
		if (a && b) {
			if (o + 2 > n - 1) break;
			out[o++] = (char)a;
			out[o++] = (char)b;
			p += len + nlen;
			continue;
		}
		if (o + len > n - 1) break;
		memcpy(out + o, p, len);
		o += len;
		p += len;
	}
	out[o] = 0;
}

/* Atomic result file: panel readers never see a half-written name,
 * and a failed write is reported instead of leaving stale success. */
static int write_result(const char *path, const char *text)
{
	char tmp[300];
	snprintf(tmp, sizeof tmp, "%s.tmp.%ld", path, (long)getpid());
	FILE *f = fopen(tmp, "w");
	if (!f) return -1;
	int ok = fputs(text, f) >= 0 && fclose(f) == 0;
	if (!ok || rename(tmp, path) != 0) { unlink(tmp); return -1; }
	return 0;
}
/* One line, no control characters: a node name with a newline broke
 * the panel's line-based result files. */
static void sanitize_line(char *s)
{
	for (; *s; s++) if ((unsigned char)*s < 0x20 || *s == 0x7f) *s = ' ';
}

int main(void)
{
	const char *env = getenv("CLASH_PORT");
	if (env) {
		/* Same validation as cxpick: atoi turned junk/>65535 into
		 * some other service's port. */
		char *end = NULL;
		errno = 0;
		long v = strtol(env, &end, 10);
		if (errno || end == env || *end || v < 1 || v > 65535) {
			fprintf(stderr, "cxnow: bad CLASH_PORT '%s'\n", env);
			return 2;
		}
		port = (int)v;
	}
	deadline_ms = now_ms() + 10000;

	char *buf = malloc(1 << 20);
	if (!buf) return 1;
	if (http("/proxies", buf, 1 << 20) < 0) { free(buf); return 2; }

	/* Pick the selector the rules actually point at. mihomo also lists its built-in GLOBAL group
	 * first, and GLOBAL is a selector too -- walking from it lands on whatever GLOBAL happens to
	 * hold ("🛑 广告拦截" -> DIRECT), not on the node carrying traffic. Prefer the config's main
	 * group by name; fall back to the first selector that is not one of the built-ins. */
	char group[256] = "";
	int best = -1;
	char *p = buf;
	while ((p = strstr(p, "\"type\":\"Selector\""))) {
		char *start = p - 2000;
		if (start < buf) start = buf;
		char *last = NULL, *scan = start;
		while ((scan = strstr(scan, "\"name\":\"")) && scan < p) { last = scan; scan += 8; }
		if (last) {
			char g[256] = "";
			strval(last, "name", g, sizeof g);
			int rank = group_rank(g);
			if (g[0] && rank > best) { best = rank; snprintf(group, sizeof group, "%s", g); }
			if (best == 3) break;
		}
		p += 16;
	}
	if (!group[0]) { free(buf); return 3; }

	char cur[256];
	snprintf(cur, sizeof cur, "%s", group);
	char *obj = NULL;
	char *objend = NULL;
	for (int depth = 0; depth < 8; depth++) {
		obj = find_obj(buf, cur);
		if (!obj) break;
		objend = obj_end(obj);
		char t[32] = "", nxt[256] = "";
		strval_in(obj, objend, "type", t, sizeof t);
		if (!is_group(t)) break;
		if (!strval_in(obj, objend, "now", nxt, sizeof nxt) || !nxt[0]) break;
		snprintf(cur, sizeof cur, "%s", nxt);
	}

	int delay = -1;
	if (obj && objend) {
		/* This node's history only, inside its own object. */
		char *h = strstr(obj, "\"history\":[");
		if (h && h < objend) {
			char *end = strchr(h, ']');
			if (!end || end > objend) end = objend;
			char *q = h;
			while ((q = strstr(q, "\"delay\":")) && q < end) {
				delay = atoi(q + 8);
				q += 8;
			}
		}
	}

	char label[320];
	display_name(cur, label, sizeof label);
	sanitize_line(label);
	char line[340];
	snprintf(line, sizeof line, "%s\n", label);
	if (write_result("/tmp/sc-now", line) != 0) { free(buf); return 7; }
	snprintf(line, sizeof line, "%d\n", delay);
	if (write_result("/tmp/sc-now-delay", line) != 0) { free(buf); return 7; }
	printf("now %s (%d ms)\n", label, delay);
	free(buf);
	return 0;
}
