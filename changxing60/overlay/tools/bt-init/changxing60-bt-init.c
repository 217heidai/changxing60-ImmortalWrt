/*
 * changxing60-bt-init: Unisoc Marlin3 (SC2355) Bluetooth vendor initialisation for BlueZ.
 *
 * Android's libbt-sprd_suite uploads two parameter blocks from /vendor/etc before the
 * stack sends its first standard HCI command, then enables the controller:
 *   0xFCA0  PSKey   (bt_configure_pskey.ini, 176 bytes, includes the BD address)
 *   0xFCA2  RF      (bt_configure_rf.ini, 252 bytes)
 *   0xFCA1  enable  (mode 0 = dual, 1 = enable)
 * Without this the firmware answers only a subset of HCI commands and BlueZ fails to
 * power the adapter. Run this on the H4 tty before `btattach -P h4`.
 *
 * usage: changxing60-bt-init [-d /dev/ttyBT0] [-p pskey.ini] [-r rf.ini] [-a AA:BB:CC:DD:EE:FF] [-v]
 *                      [-x OPCODE:HEXPARAMS]...   (extra raw commands after init, for debugging)
 * SPDX-License-Identifier: MIT
 */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <time.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <termios.h>
#include <unistd.h>

struct field { const char *name; int size; int count; };

/* order and sizes follow pskey_config_t / rf_config_t of the Marlin3 vendor library */
static const struct field pskey_fields[] = {
	{"device_class", 4, 1}, {"feature_set", 1, 16}, {"device_addr", 1, 6}, {"comp_id", 2, 1},
	{"g_sys_uart0_communication_supported", 1, 1}, {"cp2_log_mode", 1, 1}, {"LogLevel", 1, 1},
	{"g_central_or_perpheral", 1, 1}, {"Log_BitMask", 2, 1}, {"super_ssp_enable", 1, 1},
	{"common_rfu_b3", 1, 1}, {"common_rfu_w", 4, 2}, {"le_rfu_w", 4, 2}, {"lmp_rfu_w", 4, 2},
	{"lc_rfu_w", 4, 2}, {"g_wbs_nv_117", 2, 1}, {"g_wbs_nv_118", 2, 1}, {"g_nbv_nv_117", 2, 1},
	{"g_nbv_nv_118", 2, 1}, {"g_sys_sco_transmit_mode", 1, 1}, {"audio_rfu_b1", 1, 1},
	{"audio_rfu_b2", 1, 1}, {"audio_rfu_b3", 1, 1}, {"audio_rfu_w", 4, 2},
	{"g_sys_sleep_in_standby_supported", 1, 1}, {"g_sys_sleep_master_supported", 1, 1},
	{"g_sys_sleep_slave_supported", 1, 1}, {"power_rfu_b1", 1, 1}, {"power_rfu_w", 4, 2},
	{"win_ext", 4, 1}, {"edr_tx_edr_delay", 1, 1}, {"edr_rx_edr_delay", 1, 1}, {"tx_delay", 1, 1},
	{"rx_delay", 1, 1}, {"bb_rfu_w", 4, 2}, {"agc_mode", 1, 1}, {"diff_or_eq", 1, 1},
	{"ramp_mode", 1, 1}, {"modem_rfu_b1", 1, 1}, {"modem_rfu_w", 4, 2}, {"BQB_BitMask_1", 4, 1},
	{"BQB_BitMask_2", 4, 1}, {"bt_coex_threshold", 2, 8}, {"other_rfu_w", 4, 6}, {NULL, 0, 0}
};
static const struct field rf_fields[] = {
	{"g_GainValue_A", 2, 6}, {"g_ClassicPowerValue_A", 2, 10}, {"g_LEPowerValue_A", 2, 16},
	{"g_BRChannelpwrvalue_A", 2, 8}, {"g_EDRChannelpwrvalue_A", 2, 8}, {"g_LEChannelpwrvalue_A", 2, 8},
	{"g_GainValue_B", 2, 6}, {"g_ClassicPowerValue_B", 2, 10}, {"g_LEPowerValue_B", 2, 16},
	{"g_BRChannelpwrvalue_B", 2, 8}, {"g_EDRChannelpwrvalue_B", 2, 8}, {"g_LEChannelpwrvalue_B", 2, 8},
	{"LE_fix_powerword", 2, 1}, {"Classic_pc_by_channel", 1, 1}, {"LE_pc_by_channel", 1, 1},
	{"RF_switch_mode", 1, 1}, {"Data_Capture_Mode", 1, 1}, {"Analog_IQ_Debug_Mode", 1, 1},
	{"RF_common_rfu_b3", 1, 1}, {"RF_common_rfu_w", 4, 5}, {NULL, 0, 0}
};

/* The value arrays in main() and seen_field[] in load_ini() are sized
 * for these field counts; a table edit past them would overflow both
 * silently, so fail the build instead. (Serialized size is checked
 * at runtime in serialize(): it is a sum over the table, which is
 * not a constant expression in C.) */
#define PSKEY_FIELDS_MAX 64
#define RF_FIELDS_MAX 32
_Static_assert(sizeof(pskey_fields) / sizeof(pskey_fields[0]) - 1 <= PSKEY_FIELDS_MAX,
               "pskey_fields exceeds pv/seen_field capacity");
_Static_assert(sizeof(rf_fields) / sizeof(rf_fields[0]) - 1 <= RF_FIELDS_MAX,
               "rf_fields exceeds rv capacity");
_Static_assert(RF_FIELDS_MAX <= PSKEY_FIELDS_MAX,
               "seen_field[] is sized for the larger table");

static int verbose;
static long bt_deadline_ms;   /* whole-run: caller timeout is 15 s */

/* Runtime table sanity: count must fit vals[][16], size a power-of-two
 * width serialize() can emit, and device_addr must exist for -a. */
static int check_tables(void)
{
	const struct field *tabs[2] = { pskey_fields, rf_fields };
	for (int t = 0; t < 2; t++)
		for (int i = 0; tabs[t][i].name; i++)
			if (tabs[t][i].count < 1 || tabs[t][i].count > 16 ||
			    (tabs[t][i].size != 1 && tabs[t][i].size != 2 && tabs[t][i].size != 4)) {
				fprintf(stderr, "bad field table entry %s\n", tabs[t][i].name);
				return -1;
			}
	for (int i = 0; pskey_fields[i].name; i++)
		if (!strcmp(pskey_fields[i].name, "device_addr") &&
		    pskey_fields[i].size == 1 && pskey_fields[i].count == 6)
			return 0;
	fprintf(stderr, "pskey table lacks device_addr[6]\n");
	return -1;
}

/* values[field][i]; unset entries stay 0 like the vendor library's memset */
static int load_ini(const char *path, const struct field *f, uint32_t vals[][16])
{
	char line[1024];
	int seen = 0;
	int seen_field[PSKEY_FIELDS_MAX] = { 0 };
	FILE *fp = fopen(path, "r");
	if (!fp) { fprintf(stderr, "%s: %s\n", path, strerror(errno)); return -1; }
	while (fgets(line, sizeof(line), fp)) {
		char *eq, *name, *end, *tok, *save;
		/* A line that fills the buffer with no newline is truncated:
		 * parsing its first half would upload a cut-off value list. */
		size_t len = strlen(line);
		if (len == sizeof(line) - 1 && line[len - 1] != '\n' && !feof(fp)) {
			fprintf(stderr, "%s: line too long (truncated ini?)\n", path);
			fclose(fp); return -1;
		}
		{
			char *p = line;
			while (*p == ' ' || *p == '\t') p++;
			if (*p == '#' || *p == '\n' || *p == '\r' || *p == 0) continue;
			if (!(eq = strchr(line, '='))) {
				fprintf(stderr, "%s: unrecognised line: %s", path, line);
				fclose(fp); return -1;
			}
		}
		*eq = 0;
		for (name = line; *name == ' ' || *name == '\t'; name++);
		for (end = eq; end > name && (end[-1] == ' ' || end[-1] == '\t'); *--end = 0);
		int matched = 0;
		for (int i = 0; f[i].name; i++) {
			if (strcmp(f[i].name, name)) continue;
			matched = 1;
			if (seen_field[i]) {
				fprintf(stderr, "%s: duplicate field %s\n", path, name);
				fclose(fp); return -1;
			}
			seen_field[i] = 1;
			int n = 0;
			for (tok = strtok_r(eq + 1, ", \t\r\n#", &save); tok;
			     tok = strtok_r(NULL, ", \t\r\n#", &save)) {
				/* Every token must be a whole number that fits its
				 * field: strtoul alone turned garbage into 0,
				 * "12junk" into 12, -1 into a wrapped value, and
				 * serialize() silently truncated over-wide ones.
				 * Fewer values than count stays legal (the vendor
				 * rf ini ships 15 of 16 LE power values; the rest
				 * is the vendor memset's zero), more does not. */
				char *endp;
				if (n >= f[i].count) {
					fprintf(stderr, "%s: %s has more than %d values\n", path, name, f[i].count);
					fclose(fp); return -1;
				}
				errno = 0;
				/* Decimal or 0x hex only: base 0 read "010" as octal 8. */
				int base = (tok[0] == '0' && (tok[1] == 'x' || tok[1] == 'X')) ? 16 : 10;
				unsigned long v = strtoul(tok, &endp, base);
				unsigned long max = f[i].size >= 4 ? 0xffffffffUL : (1UL << (8 * f[i].size)) - 1;
				if (errno || endp == tok || *endp || tok[0] == '-' || tok[0] == '+' || v > max) {
					fprintf(stderr, "%s: %s: bad value '%s'\n", path, name, tok);
					fclose(fp); return -1;
				}
				vals[i][n++] = v;
				seen++;
			}
			/* "field=" with no values silently zero-filled the
			 * field; fewer values than count is legal, none is a
			 * truncated ini. */
			if (!n) {
				fprintf(stderr, "%s: %s has no values\n", path, name);
				fclose(fp); return -1;
			}
		}
		if (!matched) {
			/* An unknown field is a different ini than the table knows:
			 * uploading the rest with zeros there is a silent misconfig. */
			fprintf(stderr, "%s: unknown field %s\n", path, name);
			fclose(fp); return -1;
		}
	}
	if (ferror(fp)) { fprintf(stderr, "%s: read error\n", path); fclose(fp); return -1; }
	fclose(fp);
	/* An empty (or field-less) ini used to upload an all-zero block and
	 * report success; bluetooth-start already refuses empty files. */
	if (!seen) { fprintf(stderr, "%s: no recognised fields (empty ini?)\n", path); return -1; }
	/* Every field, not just any: a truncated ini missing half the
	 * table uploaded zeros there and reported success. (Fewer
	 * values than count in a present field stays legal.) */
	for (int i = 0; f[i].name; i++)
		if (!seen_field[i]) {
			fprintf(stderr, "%s: missing field %s (truncated ini?)\n", path, f[i].name);
			return -1;
		}
	return 0;
}

static int nonempty_file(const char *path)
{
	struct stat st;
	return stat(path, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0;
}

/* Both files, non-empty, in ONE directory -- the same rule bluetooth-start
 * applies. Per-file fallback mixed a pskey from one directory with an rf
 * from the other, and an empty file in the first directory pinned it. */
static int fw_dir_ok(const char *dir)
{
	char path[512];
	snprintf(path, sizeof path, "%s/bt_configure_pskey.ini", dir);
	if (!nonempty_file(path)) return 0;
	snprintf(path, sizeof path, "%s/bt_configure_rf.ini", dir);
	return nonempty_file(path);
}

static int field_index(const struct field *f, const char *name)
{
	for (int i = 0; f[i].name; i++) if (!strcmp(f[i].name, name)) return i;
	return -1;
}

/* Returns the byte count, or -1 when the table serializes past cap
 * (rf is already 252 of buf's 256: one added field overflowed it). */
static int serialize(const struct field *f, uint32_t vals[][16], uint8_t *out, int cap)
{
	int total = 0;
	uint8_t *p = out;
	for (int i = 0; f[i].name; i++) total += f[i].size * f[i].count;
	if (total > cap) return -1;
	for (int i = 0; f[i].name; i++)
		for (int n = 0; n < f[i].count; n++)
			for (int b = 0; b < f[i].size; b++) *p++ = vals[i][n] >> (8 * b);
	return p - out;
}

static void hexdump(const char *pfx, const uint8_t *b, int n)
{
	if (!verbose) return;
	fprintf(stderr, "%s", pfx);
	for (int i = 0; i < n; i++) fprintf(stderr, " %02x", b[i]);
	fprintf(stderr, "\n");
}

static long bt_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* Total deadline, not per-byte: a controller trickling one byte just
 * inside each poll timeout used to hold this (and bluetooth-start) for
 * minutes. deadline_ms is absolute (bt_ms clock). */
static int read_full(int fd, uint8_t *b, int n, long deadline_ms)
{
	int got = 0;
	while (got < n) {
		long left = deadline_ms - bt_ms();
		if (left <= 0) return -1;
		struct pollfd pfd = { fd, POLLIN, 0 };
		int r = poll(&pfd, 1, (int)left);
		if (r < 0 && errno == EINTR) continue;
		if (r <= 0) return -1;
		r = read(fd, b + got, n - got);
		if (r < 0 && errno == EINTR) continue;
		if (r <= 0) return -1;
		got += r;
	}
	return got;
}

/* send one command and wait for its Command Complete; returns the status byte or -1.
 * ret_off: where the status sits in the return parameters (0 normally; the
 * Marlin3 enable reply puts a 2-byte mode before it, so its status is at 2 --
 * reading ev[3] there returns the mode's low byte, always 0, never a failure) */
static int hci_cmd_off(int fd, uint16_t op, const uint8_t *param, int len, int ret_off)
{
	/* len goes in one HCI parameter-length byte: past 255 it
	 * truncated there while memcpy still copied all of it. */
	if (len < 0 || len > 255) { fprintf(stderr, "HCI param len %d out of range\n", len); return -1; }
	uint8_t pkt[260] = { 0x01, op & 0xff, op >> 8, len };
	memcpy(pkt + 4, param, len);
	hexdump("<", pkt, len + 4);
	long deadline = bt_ms() + 5000;   /* whole command, trickle included */
	if (bt_deadline_ms && deadline > bt_deadline_ms) deadline = bt_deadline_ms;
	for (int off = 0; off < len + 4; ) {
		long left = deadline - bt_ms();
		if (left <= 0) { fprintf(stderr, "write deadline for 0x%04x\n", op); return -1; }
		struct pollfd pfd = { fd, POLLOUT, 0 };
		int r = poll(&pfd, 1, (int)left);
		if (r < 0 && errno == EINTR) continue;
		if (r <= 0) { fprintf(stderr, "write timeout for 0x%04x\n", op); return -1; }
		int w = write(fd, pkt + off, len + 4 - off);
		if (w < 0 && (errno == EINTR || errno == EAGAIN)) continue;
		if (w <= 0) { perror("write"); return -1; }
		off += w;
	}
	/* Events until the deadline, not 8 tries: unsolicited events
	 * before the Command Complete used to exhaust the count. */
	for (;;) {
		uint8_t h[3], ev[256];
		if (read_full(fd, h, 1, deadline) < 0) break;
		if (h[0] != 0x04) { hexdump("? skip", h, 1); continue; }
		if (read_full(fd, h + 1, 2, deadline) < 0 || read_full(fd, ev, h[2], deadline) < 0) break;
		hexdump(">", ev, h[2]);
		if (h[1] == 0x0e && h[2] >= 4 + ret_off && (ev[1] | ev[2] << 8) == op) return ev[3 + ret_off];
		if (h[1] == 0x0f && h[2] >= 4 && (ev[2] | ev[3] << 8) == op && ev[0]) return ev[0];
	}
	fprintf(stderr, "no Command Complete for 0x%04x\n", op);
	return -1;
}

static int hci_cmd(int fd, uint16_t op, const uint8_t *param, int len)
{
	return hci_cmd_off(fd, op, param, len, 0);
}

int main(int argc, char **argv)
{
	if (check_tables()) return 1;
	/* build-rootfs.sh installs the vendor firmware in /lib/firmware;
	 * /usr/lib/firmware is only the fallback (same order as bluetooth-start). */
	const char *dev = "/dev/ttyBT0", *pskey = "/lib/firmware/bt_configure_pskey.ini";
	const char *rf = "/lib/firmware/bt_configure_rf.ini", *addr = NULL;
	int pskey_given = 0, rf_given = 0;
	char *extra[16];
	int nextra = 0;
	static uint32_t pv[PSKEY_FIELDS_MAX][16], rv[RF_FIELDS_MAX][16];
	int c, st;

	while ((c = getopt(argc, argv, "d:p:r:a:vx:")) != -1) {
		switch (c) {
		case 'd': dev = optarg; break;
		case 'p': pskey = optarg; pskey_given = 1; break;
		case 'r': rf = optarg; rf_given = 1; break;
		case 'a': addr = optarg; break;
		case 'v': verbose = 1; break;
		case 'x':
			if (nextra >= 16) { fprintf(stderr, "too many -x commands\n"); return 2; }
			extra[nextra++] = optarg;
			break;
		default:
			fprintf(stderr, "usage: %s [-d tty] [-p pskey.ini] [-r rf.ini] [-a bdaddr] [-v]\n", argv[0]);
			return 2;
		}
	}
	if (optind < argc) { fprintf(stderr, "unexpected argument %s\n", argv[optind]); return 2; }
	static char pskey_buf[512], rf_buf[512];
	if (!pskey_given && !rf_given) {
		const char *dir = fw_dir_ok("/lib/firmware") ? "/lib/firmware" :
		                  fw_dir_ok("/usr/lib/firmware") ? "/usr/lib/firmware" : NULL;
		if (!dir) {
			fprintf(stderr, "no directory with non-empty bt_configure_pskey.ini + bt_configure_rf.ini "
			                "(/lib/firmware, /usr/lib/firmware)\n");
			return 1;
		}
		snprintf(pskey_buf, sizeof pskey_buf, "%s/bt_configure_pskey.ini", dir);
		snprintf(rf_buf, sizeof rf_buf, "%s/bt_configure_rf.ini", dir);
		pskey = pskey_buf; rf = rf_buf;
	} else if (pskey_given != rf_given) {
		/* one explicit file: the other comes from the same directory */
		const char *given = pskey_given ? pskey : rf;
		const char *slash = strrchr(given, '/');
		int dlen = slash ? (int)(slash - given) : 1;
		if (!slash) given = ".";
		if (!pskey_given) {
			snprintf(pskey_buf, sizeof pskey_buf, "%.*s/bt_configure_pskey.ini", dlen, given);
			pskey = pskey_buf;
		} else {
			snprintf(rf_buf, sizeof rf_buf, "%.*s/bt_configure_rf.ini", dlen, given);
			rf = rf_buf;
		}
	}
	if (!nonempty_file(pskey)) { fprintf(stderr, "%s: missing or empty\n", pskey); return 1; }
	if (!nonempty_file(rf)) { fprintf(stderr, "%s: missing or empty\n", rf); return 1; }
	if (load_ini(pskey, pskey_fields, pv) || load_ini(rf, rf_fields, rv)) return 1;
	/* an all-zero block is a broken ini, not a configuration */
	{
		int nz = 0;
		for (int i = 0; pskey_fields[i].name; i++)
			for (int j = 0; j < pskey_fields[i].count; j++) nz |= pv[i][j] != 0;
		if (!nz) { fprintf(stderr, "%s: all values zero\n", pskey); return 1; }
		nz = 0;
		for (int i = 0; rf_fields[i].name; i++)
			for (int j = 0; j < rf_fields[i].count; j++) nz |= rv[i][j] != 0;
		if (!nz) { fprintf(stderr, "%s: all values zero\n", rf); return 1; }
	}
	if (addr) {
		unsigned int m[6];
		int ai = field_index(pskey_fields, "device_addr");
		int consumed = 0;
		/* %x alone accepts 1ff (truncated into the pskey byte below),
		   -1, and trailing junk after the sixth segment: each segment
		   is one byte, and the whole string must be the address. */
		if (sscanf(addr, "%x:%x:%x:%x:%x:%x%n", &m[0], &m[1], &m[2], &m[3], &m[4], &m[5],
		           &consumed) != 6 || addr[consumed] != '\0' ||
		    m[0] > 0xff || m[1] > 0xff || m[2] > 0xff ||
		    m[3] > 0xff || m[4] > 0xff || m[5] > 0xff) {
			fprintf(stderr, "bad address %s\n", addr);
			return 2;
		}
		for (int i = 0; i < 6; i++) pv[ai][5 - i] = m[i];   /* little endian on the wire */
	}
	{
		int ai = field_index(pskey_fields, "device_addr"), nz = 0;
		for (int i = 0; i < 6; i++) nz |= pv[ai][i] != 0;
		/* First octet is pv[ai][5] (little endian): multicast or
		 * zero there is not a usable unicast identity, from -a or
		 * the ini alike (bluetooth-start already rejects both). */
		if (nz && (pv[ai][5] == 0 || (pv[ai][5] & 1))) {
			fprintf(stderr, "BD address first octet 0x%02x is multicast/zero\n", pv[ai][5]);
			return 1;
		}
		if (!nz) {
			fprintf(stderr, "BD address is all zero (%s); pass -a AA:BB:CC:DD:EE:FF\n",
			        addr ? addr : "no -a and ini device_addr unset");
			return 1;
		}
	}

	/* Validate everything before touching the tty: a bad -x or a
	 * wrong-sized block used to surface only after the PSKey (and
	 * RF/enable) had already been uploaded to the controller. */
	static uint8_t extra_pb[16][255];
	static uint16_t extra_op[16];
	int extra_pl[16];
	for (int i = 0; i < nextra; i++) {
		char *endp = NULL;
		errno = 0;
		unsigned long op = strtoul(extra[i], &endp, 16);
		char *h = strchr(extra[i], ':');
		if (errno || !h || endp != h || op > 0xffff ||
		    extra[i][0] == ' ' || extra[i][0] == '+' || extra[i][0] == '-') {
			fprintf(stderr, "bad -x %s (want OPCODE:HEXPARAMS)\n", extra[i]);
			return 2;
		}
		h++;
		if (strlen(h) % 2 != 0 || strlen(h) / 2 > sizeof extra_pb[i]) {
			fprintf(stderr, "bad -x %s: params must be whole hex bytes, <=255\n", extra[i]);
			return 2;
		}
		int pl = 0;
		for (; h[0] && h[1]; h += 2) {
			char byte[3] = { h[0], h[1], 0 };
			char *be = NULL;
			unsigned long v = strtoul(byte, &be, 16);
			if (!be || *be) { fprintf(stderr, "bad -x %s: non-hex params\n", extra[i]); return 2; }
			extra_pb[i][pl++] = (uint8_t)v;
		}
		extra_op[i] = (uint16_t)op;
		extra_pl[i] = pl;
	}
	uint8_t pskey_buf2[256], rf_buf2[256];
	int pskey_n = serialize(pskey_fields, pv, pskey_buf2, sizeof pskey_buf2);
	if (pskey_n != 176) { fprintf(stderr, "PSKey block is %d bytes, expected 176\n", pskey_n); return 1; }
	int rf_n = serialize(rf_fields, rv, rf_buf2, sizeof rf_buf2);
	if (rf_n != 252) { fprintf(stderr, "RF block is %d bytes, expected 252\n", rf_n); return 1; }

	bt_deadline_ms = bt_ms() + 12000;
	int fd = open(dev, O_RDWR | O_NOCTTY | O_NONBLOCK);
	if (fd < 0) { perror(dev); return 1; }
	struct termios t;
	if (tcgetattr(fd, &t) != 0) { perror("tcgetattr"); close(fd); return 1; }
	cfmakeraw(&t);
	t.c_cflag |= CLOCAL | CREAD;
	if (tcsetattr(fd, TCSANOW, &t) != 0) { perror("tcsetattr"); close(fd); return 1; }
	tcflush(fd, TCIOFLUSH);

	if ((st = hci_cmd(fd, 0xfca0, pskey_buf2, pskey_n)) != 0) { fprintf(stderr, "PSKey upload failed (%d)\n", st); return 1; }
	if ((st = hci_cmd(fd, 0xfca2, rf_buf2, rf_n)) != 0) { fprintf(stderr, "RF parameters failed (%d)\n", st); return 1; }
	/* status is the first return byte, like the uploads above
	 * (hardware-verified 2026-12-25; offset 2 read the mode echo) */
	if ((st = hci_cmd(fd, 0xfca1, (const uint8_t[]){ 0x00, 0x00, 0x01 }, 3)) != 0) { fprintf(stderr, "enable failed (%d)\n", st); return 1; }
	for (int i = 0; i < nextra; i++) {
		st = hci_cmd(fd, extra_op[i], extra_pb[i], extra_pl[i]);
		printf("0x%04x -> status %d\n", extra_op[i], st);
		if (st != 0) return 1;
	}
	printf("Marlin3 Bluetooth initialised on %s (pskey %d bytes, rf %d bytes)\n", dev,
	       pskey_n, rf_n);
	close(fd);
	return 0;
}
