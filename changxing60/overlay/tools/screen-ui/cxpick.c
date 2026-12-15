/* cxpick -- pick the fastest node of a mihomo selector group and select it.
 *
 * The panel has no curl and busybox wget cannot PUT, so this speaks HTTP/1.1 over a plain socket
 * to the local controller (default 9999).  Flow:
 *   GET  /proxies                       -> find the first Selector group name
 *   GET  /group/<group>/delay?url=..    -> {node: delay_ms, ...} for every member
 *   PUT  /proxies/<group> {"name":x}    -> select the fastest
 * Result for the panel: /tmp/sc-pick holds the delay (ms), /tmp/sc-picked the node name.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <strings.h>
#include <sys/time.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>

static int port = 9999;
/* Whole-run deadline (30 s, matching the panel scripts' timeout):
 * per-read socket timeouts alone let a trickling controller hold
 * cxpick (and the panel testing flag) without bound. */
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
static int http(const char *method, const char *path, const char *body, char *out, int outsz)
{
	if (left_ms() <= 0) return -1;
	int fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd < 0) return -1;
	struct sockaddr_in sa;
	memset(&sa, 0, sizeof sa);
	sa.sin_family = AF_INET;
	sa.sin_port = htons(port);
	sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	/* Non-blocking connect bounded by the deadline: SO_SNDTIMEO does
	 * not bound a blocking connect(). */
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

	char req[1024];
	int n = snprintf(req, sizeof req,
		"%s %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n", method, path);
	if (body) {
		n += snprintf(req + n, sizeof req - n,
			"Content-Type: application/json\r\nContent-Length: %d\r\n", (int)strlen(body));
	}
	n += snprintf(req + n, sizeof req - n, "\r\n");
	if (n <= 0 || n >= (int)sizeof req) { close(fd); return -1; }
	{
		long left = left_ms();
		if (left <= 0) { close(fd); return -1; }
		long cap = left < 3000 ? left : 3000;
		struct timeval tv = { cap / 1000, (cap % 1000) * 1000 };
		setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
		setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
	}
	for (int off = 0; off < n; ) {
		int w = write(fd, req + off, n - off);
		if (w < 0 && errno == EINTR) continue;
		if (w <= 0) { close(fd); return -1; }
		off += w;
	}
	if (body) {
		int bl = (int)strlen(body);
		for (int off = 0; off < bl; ) {
			int w = write(fd, body + off, bl - off);
			if (w < 0 && errno == EINTR) continue;
			if (w <= 0) { close(fd); return -1; }
			off += w;
		}
	}
	int total = 0, truncated = 0;
	for (;;) {
		long left = left_ms();
		if (left <= 0) { close(fd); return -1; }
		/* Read cap is the whole-run deadline, not 3 s: /group/delay
		 * answers only after every node probe (2 s each, some
		 * sequential), so a 3 s first-byte cap killed healthy runs. */
		struct timeval tv = { left / 1000, (left % 1000) * 1000 };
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

static int urlenc(const char *s, char *out, int n)
{
	static const char *hex = "0123456789ABCDEF";
	int o = 0;
	for (; *s && o < n - 4; s++) {
		unsigned char c = (unsigned char)*s;
		if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
		    c == '-' || c == '_' || c == '.' || c == '~') {
			out[o++] = c;
		} else {
			out[o++] = '%';
			out[o++] = hex[c >> 4];
			out[o++] = hex[c & 15];
		}
	}
	out[o] = 0;
	return *s == 0;   /* truncated encoding must not be sent */
}

static int jsonesc(const char *s, char *out, int n)
{
	int o = 0;
	for (; *s && o < n - 7; s++) {
		unsigned char c = (unsigned char)*s;
		if (c == '"' || c == '\\') { out[o++] = '\\'; out[o++] = *s; }
		else if (c < 0x20) o += snprintf(out + o, n - o, "\\u%04x", c);
		else out[o++] = *s;
	}
	out[o] = 0;
	return *s == 0;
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

/* Same ranking as cxnow: mihomo lists its built-in GLOBAL selector too, and picking that one
 * changes a group nothing routes through. Prefer the config's main selector ("节点选择"). */
static int group_rank(const char *n)
{
	if (!strcmp(n, "GLOBAL") || !strcmp(n, "COMPATIBLE") || !strcmp(n, "PASS")) return 0;
	if (strstr(n, "节点选择") || !strcasecmp(n, "proxy") || !strcasecmp(n, "select")) return 3;
	if (strstr(n, "手动切换")) return 1;
	return 2;
}

static char *find_obj(char *buf, const char *name)
{
	/* name is decoded; the document carries it JSON-escaped */
	char esc[1600], pat[1664];
	if (!jsonesc(name, esc, sizeof esc)) return NULL;
	snprintf(pat, sizeof pat, "\"%s\":{", esc);
	return strstr(buf, pat);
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
		/* atoi() turned "9999junk"/""/0 into a port and >65535
		 * wrapped in htons() onto some other service. */
		char *end = NULL;
		errno = 0;
		long v = strtol(env, &end, 10);
		if (errno || end == env || *end || v < 1 || v > 65535) {
			fprintf(stderr, "cxpick: bad CLASH_PORT '%s'\n", env);
			return 2;
		}
		port = (int)v;
	}
	deadline_ms = now_ms() + 30000;

	char *buf = malloc(1 << 20);
	if (!buf) return 1;

	if (http("GET", "/proxies", NULL, buf, 1 << 20) < 0) return 2;

	/* Main Selector: prefer the config's 节点选择 over mihomo's built-in GLOBAL. */
	char group[256] = "";
	int best_rank = -1;
	char *p = buf;
	while ((p = strstr(p, "\"type\":\"Selector\""))) {
		char *q = p;
		int back = 0;
		while (q > buf && back < 2000) { q--; back++; }
		char *last = NULL, *scan = q;
		while ((scan = strstr(scan, "\"name\":\"")) && scan < p) {
			last = scan;
			scan += 8;
		}
		if (last) {
			char g[256] = "";
			strval(last, "name", g, sizeof g);
			int rank = group_rank(g);
			if (g[0] && rank > best_rank) { best_rank = rank; snprintf(group, sizeof group, "%s", g); }
			if (best_rank == 3) break;
		}
		p += 16;
	}
	if (!group[0]) { free(buf); return 3; }

	/* Walk the current selection down to the last group that owns a leaf node. Selecting the
	 * top group would only re-pick a sub-group; the useful target is the URLTest/Selector the
	 * panel actually resolves ("节点选择" -> "♻️ 自动选择" -> 🇯🇵 …), so test that group's
	 * members and pin the fastest one. */
	/* Only a Selector accepts the PUT. Walking into a URLTest/
	 * Fallback and PUTting there was refused by mihomo, so the
	 * target is the last Selector on the chain: test its members
	 * (sub-groups included, their delay is their current node's)
	 * and PUT the winner back to that same Selector. */
	char target[256] = "";
	snprintf(target, sizeof target, "%s", group);
	for (int depth = 0; depth < 8; depth++) {
		char *obj = find_obj(buf, group);
		if (!obj) break;
		char *oend = obj_end(obj);
		char t[32] = "", now[256] = "";
		strval_in(obj, oend, "type", t, sizeof t);
		if (!strcmp(t, "Selector"))
			snprintf(target, sizeof target, "%s", group);
		if (!is_group(t)) break;
		if (!strval_in(obj, oend, "now", now, sizeof now) || !now[0]) break;
		char *nobj = find_obj(buf, now);
		if (!nobj) break;
		char nt[32] = "";
		strval_in(nobj, obj_end(nobj), "type", nt, sizeof nt);
		if (!is_group(nt)) break;      /* now is a leaf */
		snprintf(group, sizeof group, "%s", now);
	}
	snprintf(group, sizeof group, "%s", target);

	char enc[768];
	if (!urlenc(group, enc, sizeof enc)) { free(buf); return 3; }
	char path[1024];
	snprintf(path, sizeof path,
		"/group/%s/delay?url=%s&timeout=2000",
		enc, "http%3A%2F%2Fwww.gstatic.com%2Fgenerate_204");

	if (http("GET", path, NULL, buf, 1 << 20) < 0) { free(buf); return 4; }

	/* parse {"name":123,"name2":0,...}; names are JSON-decoded, built-in
	 * leaves (DIRECT/REJECT/...) are never "picked", and a name that does
	 * not fit is an error rather than a truncated PUT */
	int best = -1;
	char bestname[256] = "";
	char *s = buf;
	while ((s = strchr(s, '"'))) {
		char name[256];
		char *after = json_decode(s + 1, name, sizeof name);
		if (!after) { free(buf); return 5; }
		s = after;
		if (*s == ':') {
			s++;
			int d = atoi(s);
			int builtin = !strcmp(name, "DIRECT") || !strcmp(name, "REJECT") ||
			              !strcmp(name, "REJECT-DROP") || !strcmp(name, "COMPATIBLE") ||
			              !strcmp(name, "PASS") || !strcmp(name, "GLOBAL");
			if (!builtin && d > 0 && (best < 0 || d < best)) {
				best = d;
				snprintf(bestname, sizeof bestname, "%s", name);
			}
		}
	}
	if (best < 0) { free(buf); return 5; }

	char body[1600];
	if (!jsonesc(bestname, body, sizeof body)) { free(buf); return 5; }
	char payload[1664];
	snprintf(payload, sizeof payload, "{\"name\":\"%s\"}", body);
	snprintf(path, sizeof path, "/proxies/%s", enc);
	if (http("PUT", path, payload, buf, 1 << 20) < 0) { free(buf); return 6; }

	char line[300];
	sanitize_line(bestname);
	snprintf(line, sizeof line, "%s\n", bestname);
	if (write_result("/tmp/sc-picked", line) != 0) { free(buf); return 7; }
	snprintf(line, sizeof line, "%d\n", best);
	if (write_result("/tmp/sc-pick", line) != 0) { free(buf); return 7; }

	printf("picked %s (%d ms)\n", bestname, best);
	free(buf);
	return 0;
}
