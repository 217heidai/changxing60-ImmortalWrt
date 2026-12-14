/* Host-side check for the AP credentials read_wifi_config() paints into the join QR.
 *
 * The credentials come from `ubus call uci get` for the wireless ap0 section, decoded by
 * json_get_str(). That replaced hand-parsing /etc/config/wireless, whose single-quoted
 * values truncated any SSID/key containing a quote -- a QR that scans fine and joins
 * nothing, invisible until somebody tries it. So the escapes are pinned here: quotes,
 * backslashes, \uXXXX (CJK and a surrogate pair), a missing key (open AP), and the
 * failure rule -- malformed or absent data keeps the previous pair, never half of a new
 * one.
 *
 *   usage: test-wifi        (exit 0 = all checks passed)
 *
 * As in test-lan, the whole program is compiled in with main() renamed, and a fake ubus
 * on PATH serves whatever JSON the scenario wrote into $FAKE_UBUS.
 */
#define main changxing60_screen_main
#include "changxing60-screen.c"
#undef main

#include <sys/stat.h>

static int fails;

static void expect_get(const char *json, const char *key, int want_r, const char *want,
                       const char *what)
{
	char out[64];
	snprintf(out, sizeof out, "OLD");
	int r = json_get_str(json, key, out, sizeof out);
	const char *want_out = want_r == 1 ? want : "OLD";
	if (r != want_r || strcmp(out, want_out) != 0) {
		fprintf(stderr, "FAIL %-40s r=%d out=%s want r=%d %s\n", what, r, out, want_r, want_out);
		fails++;
	} else {
		fprintf(stderr, "ok   %-40s %s\n", what, out);
	}
}

static const char *dir;

static void put_json(const char *contents)
{
	char p[512];
	snprintf(p, sizeof p, "%s/json", dir);
	if (!contents) { unlink(p); return; }
	FILE *f = fopen(p, "w");
	if (!f) { perror(p); exit(1); }
	fputs(contents, f);
	fclose(f);
}

static void expect_pair(const char *want_ssid, const char *want_psk, const char *what)
{
	read_wifi_config();
	if (strcmp(ssid, want_ssid) != 0 || strcmp(psk, want_psk) != 0) {
		fprintf(stderr, "FAIL %-40s ssid=%s psk=%s want %s/%s\n",
		        what, ssid, psk, want_ssid, want_psk);
		fails++;
	} else {
		fprintf(stderr, "ok   %-40s %s/%s\n", what, ssid, psk);
	}
}

int main(void)
{
	/* --- json_get_str on its own --- */
	expect_get("{\n\t\"values\": {\n\t\t\"ssid\": \"home\",\n\t\t\"key\": \"secret123\"\n\t}\n}",
	           "ssid", 1, "home", "pretty-printed section, ssid");
	expect_get("{\"values\":{\"ssid\":\"home\",\"key\":\"secret123\"}}",
	           "key", 1, "secret123", "compact section, key");
	expect_get("{\"ssid\":\"a\\\"b\\\\c\\nd\",\"key\":\"p\\/q\\t\"}",
	           "ssid", 1, "a\"b\\c\nd", "quote/backslash/newline escapes");
	expect_get("{\"ssid\":\"a\\\"b\\\\c\\nd\",\"key\":\"p\\/q\\t\"}",
	           "key", 1, "p/q\t", "slash/tab escapes");
	expect_get("{\"ssid\":\"\\u4e2d\\u6587\\u00e9\"}",
	           "ssid", 1, "\xe4\xb8\xad\xe6\x96\x87\xc3\xa9", "\\uXXXX CJK + latin-1");
	expect_get("{\"ssid\":\"\\ud83d\\ude00\"}",
	           "ssid", 1, "\xf0\x9f\x98\x80", "surrogate pair");
	expect_get("{\"ssid\":\"home\"}", "key", 0, NULL, "key absent -> 0, out untouched");
	expect_get("{\"key\":\"x\"}", "ssid", 0, NULL, "ssid absent -> 0, out untouched");
	expect_get("{\"ssid\":\"\\u00zz\"}", "ssid", -1, NULL, "bad \\u hex -> -1");
	expect_get("{\"ssid\":\"\\ud800x\"}", "ssid", -1, NULL, "lone surrogate -> -1");
	expect_get("{\"ssid\":\"\\x\"}", "ssid", -1, NULL, "unknown escape -> -1");
	expect_get("{\"ssid\":\"a\\u0000b\"}", "ssid", -1, NULL, "\\u0000 -> -1");
	expect_get("{\"ssid\":\"unterminated}", "ssid", -1, NULL, "unterminated -> -1");
	expect_get("{\"key\":true}", "key", -1, NULL, "non-string value -> -1");
	expect_get("{\"ssid\":\"\\\"key\\\": \\\"fake\\\"\",\"key\":\"real\"}",
	           "key", 1, "real", "key-shaped text inside ssid value");
	expect_get("{\"ssid\":\"key\",\"key\":\"real2\"}",
	           "key", 1, "real2", "ssid value reads as the key name");
	{
		char out[8];
		snprintf(out, sizeof out, "OLD");
		int r = json_get_str("{\"ssid\":\"0123456789abcdef\"}", "ssid", out, sizeof out);
		if (r != -1 || strcmp(out, "OLD") != 0) {
			fprintf(stderr, "FAIL %-40s r=%d out=%s\n", "overflow -> -1, out untouched", r, out);
			fails++;
		} else {
			fprintf(stderr, "ok   %-40s %s\n", "overflow -> -1, out untouched", out);
		}
	}

	/* --- read_wifi_config against a fake ubus --- */
	char tmpl[] = "/tmp/changxing60-wifi-test.XXXXXX";
	dir = mkdtemp(tmpl);
	if (!dir) { perror("mkdtemp"); return 1; }
	{
		char bin[512];
		snprintf(bin, sizeof bin, "%s/ubus", dir);
		FILE *f = fopen(bin, "w");
		if (!f) { perror(bin); return 1; }
		fputs("#!/bin/sh\n"
		      "case \"$*\" in *ap0*) ;; *) exit 1 ;; esac\n"
		      "[ -f \"$FAKE_UBUS\" ] || exit 1\n"
		      "cat \"$FAKE_UBUS\"\n", f);
		fclose(f);
		if (chmod(bin, 0755) != 0) { perror("chmod"); return 1; }
		snprintf(bin, sizeof bin, "%s:%s", dir,
		         getenv("PATH") ? getenv("PATH") : "/bin:/usr/bin");
		setenv("PATH", bin, 1);
		snprintf(bin, sizeof bin, "%s/json", dir);
		setenv("FAKE_UBUS", bin, 1);
	}

	snprintf(ssid, sizeof ssid, "old-ssid");
	snprintf(psk, sizeof psk, "old-psk");
	put_json("{\"values\":{\".type\":\"wifi-iface\",\"ssid\":\"new-ssid\",\"key\":\"new-psk\"}}");
	expect_pair("new-ssid", "new-psk", "ubus pair replaces the old one");

	put_json("{\"values\":{\"ssid\":\"open-ssid\",\"encryption\":\"none\"}}");
	expect_pair("open-ssid", "-", "no key -> open AP, psk -");

	put_json("{\"values\":{\"ssid\":\"half\",\"key\":\"bad\\u00zz\"}}");
	expect_pair("open-ssid", "-", "malformed key keeps the whole old pair");

	put_json("not json at all");
	expect_pair("open-ssid", "-", "garbage answer keeps the old pair");

	put_json(NULL);
	expect_pair("open-ssid", "-", "ubus failure keeps the old pair");

	fprintf(stderr, fails ? "FAILURES\n" : "all passed\n");
	return fails != 0;
}
