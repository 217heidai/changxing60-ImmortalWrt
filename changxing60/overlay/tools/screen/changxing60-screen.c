/* changxing60-screen -- OpenWrt status page on the 7552N's internal 854x480 MIPI panel, plus the
 * power-key screen on/off, volume-key brightness (four steps, remembered across reboots).
 *
 * Why it looks like this:
 *  - The kernel has no fbdev (/dev/fb0 does not exist: CONFIG_FB and DRM_FBDEV_EMULATION are both
 *    off), so the only way to paint anything is DRM/KMS on /dev/dri/card0 with a dumb buffer.
 *  - The rootfs has no libdrm and no browser, so this is one static binary: raw DRM ioctls
 *    (drm_min.h), the kernel's own 8x16 console font (font8x16.h), and plain text output.
 *  - The power key is on gpio-keys /dev/input/event0 (KEY_POWER=116). There is no acpid here, so
 *    without this program the key does nothing at all; we bind it to the backlight and nothing else.
 *    One short press toggles the panel on/off (keeping the brightness step); the volume keys walk
 *    the four brightness steps, kept in /etc/changxing60/backlight. Holding power for 0.8 s opens
 *    a menu (power off / reboot OpenWrt / reboot Android / cancel): volume keys move, a short
 *    power press confirms, 15 s without a key cancels. Holding far longer is still the PMIC's hardware
 *    power-off, untouched as the last resort.
 *
 * Data sources are read-only and never touch the modem's AT port -- an AT query on a live data call
 * is exactly the failure mode fixed on 2026-10-13 (see rootfs/overlay/opt/changxing60/bin/mobile-data).
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <dirent.h>
#include <signal.h>
#include <time.h>
#include <sys/mman.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/time.h>
#include <sys/inotify.h>
#include <linux/input.h>
#include "drm_min.h"
#include "font8x16.h"
#include "qr.h"
#include "ux_cn.h"

#define FB_BG      0x00101418u
#define FB_PANEL   0x001c2430u
#define FB_TEXT    0x00e6e6e6u
#define FB_DIM     0x00949aa4u
#define FB_OK      0x0038c172u
#define FB_WARN    0x00e0a020u
#define FB_BAD     0x00e05050u
#define FB_ACCENT  0x0040a0ffu
/* Portrait UX v26 palette (landscape keeps the colours above). */
#define UX_BG      0x000b0e13u
#define UX_CARD    0x00151a21u
#define UX_TEXT    0x00ffffffu
#define UX_DIM     0x009aa3adu
#define UX_GREEN   0x002fd35fu
#define UX_RED     0x00e5484du
#define UX_AMBER   0x00e8a33du
#define UX_PILL_BG 0x00123524u
#define UX_PILL_GR 0x00232830u
#define UX_DIV     0x00232a33u
#define UX_BAR_OFF 0x002a313au

static volatile sig_atomic_t stop_flag = 0;
static void on_signal(int sig) { (void)sig; stop_flag = 1; }

/* ---------- framebuffer ---------- */
static int drm_fd = -1;
static u32 *fb = NULL;             /* the buffer render() paints into -- never the one on screen */
static u32 *fb_buf[2] = { NULL, NULL };
static u32 fb_id_buf[2] = { 0, 0 };
static u32 crtc_saved = 0;
static u32 con_saved = 0;          /* connector/mode, for re-latching after a dead flip */
static struct drm_mode_modeinfo mode_saved;
static int scan_buf = 0;           /* which fb_buf[] the CRTC is scanning out */
static int flip_mode = 1;          /* page flip; cleared for good if the driver refuses one */
static int present_enabled = 1;    /* off for --once/--shot: they read the buffer back, not the panel */
static int fb_w = 0, fb_h = 0, fb_pitch = 0;
static size_t fb_size = 0;         /* one frame, in bytes */
static double px_scale = 1.0;      /* text scale: 854x480 uses 2, larger panels 3 */
/* The label gutter, in characters. 11 fits "Resources" plus a gap on a landscape line; the
 * portrait panel only has 30 columns, so drm_init narrows it to 9 and the values move to their
 * own rows. */
static int LABEL_COLS = 11;

static void fill_rect(int x, int y, int w, int h, u32 color)
{
	if (x < 0) { w += x; x = 0; }
	if (y < 0) { h += y; y = 0; }
	if (x + w > fb_w) w = fb_w - x;
	if (y + h > fb_h) h = fb_h - y;
	for (int j = 0; j < h; j++) {
		u32 *row = fb + (size_t)(y + j) * (fb_pitch / 4) + x;
		for (int i = 0; i < w; i++) row[i] = color;
	}
}

/* 8x16 console font, integer-scaled; returns the x advance */
static int draw_text(int x, int y, int scale, u32 color, const char *s)
{
	for (; *s; s++) {
		unsigned char ch = (unsigned char)*s;
		const unsigned char *g = font8x16 + (ch < 0x20 ? 0 : ch) * 16;
		for (int r = 0; r < 16; r++) {
			unsigned char bits = g[r];
			for (int c = 0; c < 8; c++) {
				if (!(bits & (0x80 >> c))) continue;
				fill_rect(x + c * scale, y + r * scale, scale, scale, color);
			}
		}
		x += 8 * scale;
	}
	return x;
}

static int text_w(int scale, const char *s) { return (int)strlen(s) * 8 * scale; }

/* ---------- small readers ---------- */
static int read_file_str(const char *path, char *buf, size_t n)
{
	int fd = open(path, O_RDONLY);
	if (fd < 0) return -1;
	ssize_t r = read(fd, buf, n - 1);
	close(fd);
	if (r <= 0) return -1;
	buf[r] = 0;
	char *nl = strchr(buf, '\n');
	if (nl) *nl = 0;
	return 0;
}

static long long read_file_ll(const char *path)
{
	char b[64];
	if (read_file_str(path, b, sizeof b) < 0) return -1;
	return atoll(b);
}

/* OpenWrt keeps the zone in /etc/TZ (a runtime symlink); this static glibc
 * binary's localtime() never sees it and showed UTC (08:20 at 16:20 CST,
 * 2026-12-23). Same fix as screen-ui: load /etc/TZ into TZ once it exists
 * (it may land after this service starts, so retry until it reads). */
static void ensure_tz(void)
{
	static int done;
	if (done) return;
	char z[64];
	if (read_file_str("/etc/TZ", z, sizeof z) == 0 && z[0]) {
		setenv("TZ", z, 1);
		tzset();
		done = 1;
	}
}

/* Monotonic milliseconds: debounce/throttle must not follow wall-clock steps. */
static long mono_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* Run a command capturing output, with a hard total deadline: popen()+fgets
 * had none, so one wedged ubus/ip froze the panel for good. On timeout the
 * child's whole process group is killed and the caller keeps its old data
 * (return 0). Success also requires exit status 0 -- output from a failed
 * command is not data. first_line: stop after the first newline.
 * timeout_ms is per command and deliberately short for the local queries
 * (ip/ubus/iw answer in tens of ms when healthy): the event loop runs
 * these inline, so the deadline is also how long a key press can be
 * stuck behind one wedged command. */
static int run_cmd_t(const char *cmd, char *out, size_t n, int first_line, int timeout_ms)
{
	out[0] = 0;
	if (n < 2) return 0;
	int fds[2];
	if (pipe(fds) != 0) return 0;
	pid_t pid = fork();
	if (pid < 0) { close(fds[0]); close(fds[1]); return 0; }
	if (pid == 0) {
		setsid();
		dup2(fds[1], 1);
		int dn = open("/dev/null", O_RDWR);
		if (dn >= 0) { dup2(dn, 0); dup2(dn, 2); }
		close(fds[0]); close(fds[1]);
		execl("/bin/sh", "sh", "-c", cmd, (char *)NULL);
		_exit(127);
	}
	close(fds[1]);
	fcntl(fds[0], F_SETFL, O_NONBLOCK);
	size_t len = 0;
	long deadline = mono_ms() + timeout_ms;
	int eof = 0, timed_out = 0;
	while (!eof && !stop_flag) {
		if (first_line && memchr(out, '\n', len)) break;
		if (len + 1 >= n) break;
		long left = deadline - mono_ms();
		if (left <= 0) { timed_out = 1; break; }
		fd_set rf;
		FD_ZERO(&rf); FD_SET(fds[0], &rf);
		struct timeval tv = { left / 1000, (left % 1000) * 1000 };
		int r = select(fds[0] + 1, &rf, NULL, NULL, &tv);
		if (r < 0 && errno == EINTR) continue;
		if (r <= 0) { timed_out = 1; break; }
		ssize_t got = read(fds[0], out + len, n - 1 - len);
		if (got > 0) len += (size_t)got;
		else if (got == 0) eof = 1;
		else if (errno != EINTR && errno != EAGAIN) eof = 1;
	}
	out[len] = 0;
	close(fds[0]);
	/* Reap, bounded by the same deadline; kill the group past it (or when we
	 * stopped reading early and the child may block on a full pipe). */
	int status = 0, reaped = 0;
	/* Already have what we came for (first line / full buffer): only a
	 * short grace for a clean exit, then kill -- waiting out the whole
	 * deadline would stall the panel on a command that already answered. */
	/* Satisfied early (first line complete, or buffer full): the bytes we
	 * have are usable even if the child then has to be killed for
	 * blocking on the pipe -- requiring exit 0 there threw away good
	 * data (truncated hostapd/ubus output read as total failure). */
	int satisfied = (first_line && memchr(out, '\n', len)) || len + 1 >= n;
	if (satisfied) {
		long grace = mono_ms() + 100;
		if (grace < deadline) deadline = grace;
	}
	while (mono_ms() < deadline) {
		pid_t w = waitpid(pid, &status, WNOHANG);
		if (w == pid) { reaped = 1; break; }
		if (w < 0 && errno != EINTR) break;
		usleep(5000);
	}
	if (!reaped) {
		kill(-pid, SIGKILL);
		kill(pid, SIGKILL);
		while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
		if (!eof && !satisfied) timed_out = 1;
	}
	if (stop_flag && !satisfied) { out[0] = 0; return 0; }
	if (timed_out) { out[0] = 0; return 0; }
	if (first_line) {
		char *nl = strchr(out, '\n');
		if (nl) *nl = 0;
	}
	if (satisfied && len > 0) {
		if (first_line) { char *nl = strchr(out, '\n'); if (nl) *nl = 0; }
		return out[0] != 0;
	}
	return out[0] != 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

/* run a command, capture first line; returns 1 on success. Only `ip addr`
 * uses this: a netlink query, 500 ms is already generous. */
static int run_cmd(const char *cmd, char *out, size_t n)
{
	return run_cmd_t(cmd, out, n, 1, 500);
}

/* Same, but the whole output rather than just its first line. ubus pretty-prints its JSON one
 * field per line, so a single fgets would hand back nothing but "{" from any of its calls.
 * ubus/iw get 800 ms: still far above a healthy answer, short enough that
 * a wedged one cannot swallow a menu gesture for seconds. */
static int run_cmd_all(const char *cmd, char *out, size_t n)
{
	return run_cmd_t(cmd, out, n, 0, 800);
}

/* ---------- DRM ---------- */
static int drm_card_is_sprd(int i)
{
	char path[128], link[256];
	snprintf(path, sizeof path, "/sys/class/drm/card%d/device/driver", i);
	ssize_t n = readlink(path, link, sizeof link - 1);
	if (n < 0) return 0;
	link[n] = 0;
	return strstr(link, "sprd") != NULL;
}

static int drm_init_card(int fd);

static int drm_init(void)
{
	/* Every card, sprd-bound first: the first openable card may be the
	 * GPU with no connector, and giving up there left the panel dark
	 * while the sprd card sat at card1. */
	for (int pass = 0; pass < 2; pass++) {
		for (int i = 0; i < 8; i++) {
			if ((pass == 0) != (drm_card_is_sprd(i) != 0)) continue;
			char path[32];
			snprintf(path, sizeof path, "/dev/dri/card%d", i);
			int fd = open(path, O_RDWR | O_CLOEXEC);
			if (fd < 0) continue;
			drm_fd = fd;
			if (drm_init_card(fd) == 0) {
				fprintf(stderr, "changxing60-screen: using %s\n", path);
				return 0;
			}
			fprintf(stderr, "changxing60-screen: %s unusable, trying next card\n", path);
			for (int b = 0; b < 2; b++)
				if (fb_buf[b]) { munmap(fb_buf[b], fb_size); fb_buf[b] = NULL; }
			fb = NULL;
			close(fd);
			drm_fd = -1;
		}
	}
	fprintf(stderr, "changxing60-screen: no usable /dev/dri/card*\n");
	return -1;
}

static int drm_init_card(int fd)
{
	(void)fd;

	struct drm_mode_card_res res;
	memset(&res, 0, sizeof res);
	if (ioctl(drm_fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0) {
		fprintf(stderr, "changxing60-screen: GETRESOURCES: %s\n", strerror(errno));
		return -1;
	}
	u32 connectors[16], crtcs[16], encoders[16];
	int ncon = res.count_connectors < 16 ? res.count_connectors : 16;
	int ncrt = res.count_crtcs < 16 ? res.count_crtcs : 16;
	int nenc = res.count_encoders < 16 ? res.count_encoders : 16;
	memset(&res, 0, sizeof res);
	res.connector_id_ptr = (u64)(uintptr_t)connectors;
	res.crtc_id_ptr = (u64)(uintptr_t)crtcs;
	res.encoder_id_ptr = (u64)(uintptr_t)encoders;
	res.count_connectors = ncon;
	res.count_crtcs = ncrt;
	res.count_encoders = nenc;
	if (ioctl(drm_fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0) {
		fprintf(stderr, "changxing60-screen: GETRESOURCES(2): %s\n", strerror(errno));
		return -1;
	}
	/* The second ioctl rewrites the counts to the kernel's totals, which
	 * can exceed the 16-entry arrays actually filled: clamp back, or the
	 * connector loop reads past connectors[] on a many-connector card. */
	if (res.count_connectors > (u32)ncon) res.count_connectors = ncon;
	if (res.count_crtcs > (u32)ncrt) res.count_crtcs = ncrt;
	if (res.count_encoders > (u32)nenc) res.count_encoders = nenc;
	if (res.count_crtcs == 0 || res.count_connectors == 0) {
		fprintf(stderr, "changxing60-screen: no crtc/connector yet\n");
		return -1;
	}

	u32 con_id = 0, crtc_id = 0;
	struct drm_mode_modeinfo mode;
	memset(&mode, 0, sizeof mode);
	for (u32 i = 0; i < res.count_connectors; i++) {
		struct drm_mode_get_connector c;
		struct drm_mode_modeinfo modes[32];
		/* Probe pass first, with count_modes = 0. drm_mode_getconnector() only calls
		 * connector->fill_modes() -- which is what runs sprd_dsi_connector_detect() and
		 * sets status to CONNECTED -- when the caller asks for zero modes; ask for a
		 * buffer up front and the connector stays at status "unknown" forever and no
		 * mode is ever advertised. This is the same two-pass sequence libdrm uses. */
		memset(&c, 0, sizeof c);
		c.connector_id = connectors[i];
		if (ioctl(drm_fd, DRM_IOCTL_MODE_GETCONNECTOR, &c) < 0) continue;
		if (c.connection != DRM_MODE_CONNECTED) continue;
		memset(&c, 0, sizeof c);
		c.connector_id = connectors[i];
		c.modes_ptr = (u64)(uintptr_t)modes;
		c.count_modes = 32;
		if (ioctl(drm_fd, DRM_IOCTL_MODE_GETCONNECTOR, &c) < 0) continue;
		if (c.count_modes > 32) c.count_modes = 32;   /* modes[] capacity, same clamp */
		if (c.connection != DRM_MODE_CONNECTED || c.count_modes == 0) continue;
		if (c.encoder_id) {
			struct drm_mode_get_encoder e;
			memset(&e, 0, sizeof e);
			e.encoder_id = c.encoder_id;
			if (ioctl(drm_fd, DRM_IOCTL_MODE_GETENCODER, &e) == 0 && e.crtc_id) crtc_id = e.crtc_id;
		}
		if (!crtc_id) crtc_id = crtcs[0];
		con_id = c.connector_id;
		mode = modes[0];                       /* the panel driver's preferred mode */
		fprintf(stderr, "changxing60-screen: connector %u connected, mode %s %ux%u@%u\n",
			con_id, mode.name, mode.hdisplay, mode.vdisplay, mode.vrefresh);
		break;
	}
	if (!con_id) { fprintf(stderr, "changxing60-screen: no connected connector\n"); return -1; }

	fb_w = mode.hdisplay;
	fb_h = mode.vdisplay;
	fb_pitch = fb_w * 4;
	fb_size = (size_t)fb_pitch * fb_h;
	/* Key the font scale off the *short* side. The internal panel is 480x854 portrait, so
	 * looking at fb_w alone picked scale 1 here -- 60x53 characters of 8x16 on a 5" screen,
	 * which is unreadable and leaves two thirds of the panel blank. At scale 2 the font is
	 * 16x32, giving 30 columns by 26 rows, which is what the rows below are laid out for. */
	int short_side = fb_w < fb_h ? fb_w : fb_h;
	px_scale = short_side >= 1200 ? 3 : (short_side >= 400 ? 2 : 1);
	if (fb_h > fb_w + fb_w / 5)
		LABEL_COLS = 10;                /* portrait: 30 columns, so a narrower gutter */

	/* Two dumb buffers. One bound to the CRTC is what the panel scans out, so painting a frame
	 * directly into it is what made the screen flash: render() starts with a full-screen fill and
	 * the rows only come back over the following milliseconds. With two buffers the frame is drawn
	 * off-screen and handed over in one step (page flip, or a copy if the driver refuses one). */
	for (int i = 0; i < 2; i++) {
		struct drm_mode_create_dumb cd;
		memset(&cd, 0, sizeof cd);
		cd.width = fb_w;
		cd.height = fb_h;
		cd.bpp = 32;
		if (ioctl(drm_fd, DRM_IOCTL_MODE_CREATE_DUMB, &cd) < 0) {
			fprintf(stderr, "changxing60-screen: CREATE_DUMB: %s\n", strerror(errno));
			return -1;
		}
		fb_pitch = cd.pitch;
		fb_size = (size_t)fb_pitch * fb_h;

		struct drm_mode_fb_cmd fc;
		memset(&fc, 0, sizeof fc);
		fc.width = fb_w;
		fc.height = fb_h;
		fc.pitch = fb_pitch;
		fc.bpp = 32;
		fc.depth = 24;
		fc.handle = cd.handle;
		if (ioctl(drm_fd, DRM_IOCTL_MODE_ADDFB, &fc) < 0) {
			fprintf(stderr, "changxing60-screen: ADDFB: %s\n", strerror(errno));
			return -1;
		}
		fb_id_buf[i] = fc.fb_id;

		struct drm_mode_map_dumb md;
		memset(&md, 0, sizeof md);
		md.handle = cd.handle;
		if (ioctl(drm_fd, DRM_IOCTL_MODE_MAP_DUMB, &md) < 0) {
			fprintf(stderr, "changxing60-screen: MAP_DUMB: %s\n", strerror(errno));
			return -1;
		}
		void *m = mmap(NULL, cd.size, PROT_READ | PROT_WRITE, MAP_SHARED, drm_fd, md.offset);
		if (m == MAP_FAILED) { fprintf(stderr, "changxing60-screen: mmap: %s\n", strerror(errno)); return -1; }
		fb_buf[i] = m;
		/* dumb buffer contents are undefined until written; a frame is about to be drawn into
		 * buffer 1, so buffer 0 needs a defined colour for the moment before the first flip */
		for (size_t k = 0; k < fb_size / 4; k++) fb_buf[i][k] = FB_BG;
	}

	struct drm_mode_crtc cr;
	memset(&cr, 0, sizeof cr);
	cr.crtc_id = crtc_id;
	cr.fb_id = fb_id_buf[0];                     /* scan out 0, draw into 1 */
	cr.set_connectors_ptr = (u64)(uintptr_t)&con_id;
	cr.count_connectors = 1;
	cr.mode = mode;
	cr.mode_valid = 1;
	if (ioctl(drm_fd, DRM_IOCTL_MODE_SETCRTC, &cr) < 0) {
		fprintf(stderr, "changxing60-screen: SETCRTC: %s\n", strerror(errno));
		return -1;
	}
	crtc_saved = crtc_id;
	con_saved = con_id;
	mode_saved = mode;
	scan_buf = 0;
	fb = fb_buf[1];
	fprintf(stderr, "changxing60-screen: mode set, %dx%d, pitch %d, scale %g, double buffered\n",
		fb_w, fb_h, fb_pitch, px_scale);
	return 0;
}

/* ---------- presenting a finished frame ----------
 * The invariant everywhere below: fb == fb_buf[scan_buf ^ 1], i.e. the draw target is always the
 * buffer the CRTC is *not* showing.
 *
 * Page flip is the good path: the kernel swaps the scanout to the finished buffer at the next
 * vblank and queues a DRM_EVENT_FLIP_COMPLETE, which is read back on the same fd. A driver that
 * will not take a page flip (or never completes one) drops to a plain copy of the finished frame
 * into the scanned buffer -- one 1.6 MiB memcpy instead of the old draw-into-view, which shrinks
 * the visible partial frame from "the whole repaint" to a single fast blit. */
static int flip_pending = 0;
static long flip_since_ms = 0;       /* a flip ioctl succeeded but its event has not landed yet */
static int flip_fails = 0;           /* consecutive flip failures; copy mode only after several */
static long flip_retry_ms = 0;       /* in copy mode, when to try flipping again */
static unsigned flip_gen = 0, flip_pending_gen = 0;  /* user_data generation, as in part-screen */
static void backlight_apply(void);   /* re-asserted after a SETCRTC latch (defined below) */
static int panel_dark(void);

/* Wait for the pending flip's completion event. Only the event carrying
 * this flip's user_data generation on our CRTC counts: a stale event
 * from a flip already given up on (below) must not be credited to a
 * later flip, or scan_buf toggles for a swap that has not happened and
 * every following frame draws into the scanned buffer. */
static int flip_wait(int ms)
{
	long deadline = mono_ms() + ms;
	for (;;) {
		long left = deadline - mono_ms();
		if (left <= 0) return -1;
		fd_set rfds;
		struct timeval tv = { left / 1000, (left % 1000) * 1000 };
		FD_ZERO(&rfds);
		FD_SET(drm_fd, &rfds);
		int r = select(drm_fd + 1, &rfds, NULL, NULL, &tv);
		if (r < 0 && errno == EINTR) continue;
		if (r <= 0) return -1;
		char buf[256];
		ssize_t n = read(drm_fd, buf, sizeof buf);
		if (n <= 0) return -1;
		for (ssize_t off = 0; off + (ssize_t)sizeof(struct drm_event) <= n; ) {
			struct drm_event *e = (struct drm_event *)(buf + off);
			if (e->length < sizeof(struct drm_event)) break;
			if (e->type == DRM_EVENT_FLIP_COMPLETE &&
			    e->length >= sizeof(struct drm_event_vblank) &&
			    off + (ssize_t)sizeof(struct drm_event_vblank) <= n) {
				struct drm_event_vblank *v =
					(struct drm_event_vblank *)(buf + off);
				if (v->crtc_id == crtc_saved &&
				    v->user_data == flip_pending_gen)
					return 0;
				/* stale/foreign flip: keep waiting */
			}
			off += e->length;
		}
		/* another event (vblank) first: keep waiting to the deadline */
	}
}

/* Drain a pending flip. Returns 1 when no flip is outstanding (scan_buf/fb
 * are then consistent again), 0 when it is still in flight -- the caller
 * must not draw into fb (the flip's target) or memcpy over scan_buf then:
 * the late completion would swap scanout to a half-drawn buffer. */
static int flip_drain(int ms)
{
	if (!flip_pending) return 1;
	if (flip_wait(ms) != 0) {
		/* A flip that never completes froze the panel for good:
		 * render() kept refusing to draw into the pending target.
		 * After 2 s give up on this flip. */
		if (mono_ms() - flip_since_ms < 2000) return 0;
		/* Giving up must not just resume drawing into the pending
		 * target: a late completion would then swap scanout to a
		 * half-drawn buffer and desync scan_buf from what the
		 * CRTC shows (copies would land in the unscanned buffer).
		 * Latch the finished target with SETCRTC instead, as
		 * part-screen does -- that overrides the pending flip,
		 * and its late event carries the old user_data, which
		 * flip_wait now ignores. Demote to copy mode at once
		 * (present() retries flips after 30 s): a driver whose
		 * flips never complete would otherwise modeset every
		 * ~2 s. Only if SETCRTC itself fails fall back to the
		 * old copy, accepting the desync risk over a frozen
		 * panel. */
		fprintf(stderr, "changxing60-screen: page flip never completed (%d)\n", ++flip_fails);
		flip_pending = 0;
		flip_mode = 0;
		flip_retry_ms = mono_ms() + 30000;
		struct drm_mode_crtc cr;
		memset(&cr, 0, sizeof cr);
		cr.crtc_id = crtc_saved;
		cr.fb_id = fb_id_buf[scan_buf ^ 1];
		cr.set_connectors_ptr = (u64)(uintptr_t)&con_saved;
		cr.count_connectors = 1;
		cr.mode = mode_saved;
		cr.mode_valid = 1;
		if (ioctl(drm_fd, DRM_IOCTL_MODE_SETCRTC, &cr) == 0) {
			scan_buf ^= 1;
			fb = fb_buf[scan_buf ^ 1];
			/* A modeset can drop the backlight; re-assert it,
			 * but never relight a panel that is meant to be
			 * dark (backlight_apply ignores the idle blank). */
			if (!panel_dark()) backlight_apply();
		} else {
			fprintf(stderr, "changxing60-screen: latch SETCRTC: %s\n",
				strerror(errno));
			memcpy(fb_buf[scan_buf], fb_buf[scan_buf ^ 1], fb_size);
		}
		return 1;
	}
	flip_pending = 0;
	flip_fails = 0;
	scan_buf ^= 1;
	fb = fb_buf[scan_buf ^ 1];
	return 1;
}

static void present(void)
{
	if (drm_fd < 0 || !present_enabled) return;
	if (flip_pending) {
		/* The frame just drawn went into the pending flip's target; when
		 * the flip lands it is what shows. Never memcpy over it. */
		flip_drain(500);
		return;
	}
	if (!flip_mode && mono_ms() >= flip_retry_ms) {
		flip_mode = 1; flip_fails = 0;   /* copy mode is a fallback, not a life sentence */
	}
	if (flip_mode) {
		/* No stale-event discard needed: flip_wait() only credits
		 * the event carrying this flip's user_data generation. */
		struct drm_mode_crtc_page_flip pf;
		memset(&pf, 0, sizeof pf);
		pf.crtc_id = crtc_saved;
		pf.fb_id = fb_id_buf[scan_buf ^ 1];
		pf.flags = DRM_MODE_PAGE_FLIP_EVENT;
		pf.user_data = ++flip_gen;
		if (ioctl(drm_fd, DRM_IOCTL_MODE_PAGE_FLIP, &pf) == 0) {
			flip_pending = 1;
			flip_pending_gen = flip_gen;
			flip_since_ms = mono_ms();
			flip_drain(500);   /* usually completes at the next vblank */
			return;
		}
		/* Transient refusals (EBUSY while a flip is queued elsewhere)
		 * must not demote for good: copy this frame, retry next
		 * frame, demote only after repeated failures. */
		fprintf(stderr, "changxing60-screen: page flip refused: %s (%d)\n",
			strerror(errno), ++flip_fails);
		if (flip_fails >= 5) { flip_mode = 0; flip_retry_ms = mono_ms() + 30000; }
	}
	memcpy(fb_buf[scan_buf], fb_buf[scan_buf ^ 1], fb_size);
}

/* ---------- backlight ---------- */
static char bl_brightness[128], bl_max[128];
static int bl_max_val = 255;
static int bl_discovery_armed = 0;  /* main() tried once: writes may re-discover (tests must not) */

static int backlight_find(void)
{
	DIR *d = opendir("/sys/class/backlight");
	if (!d) return -1;
	struct dirent *e;
	while ((e = readdir(d))) {
		if (e->d_name[0] == '.') continue;
		char p[160];
		snprintf(p, sizeof p, "/sys/class/backlight/%.60s/brightness", e->d_name);
		if (access(p, W_OK) != 0) continue;
		snprintf(bl_brightness, sizeof bl_brightness, "%.100s", p);
		snprintf(bl_max, sizeof bl_max, "/sys/class/backlight/%.60s/max_brightness", e->d_name);
		long v = read_file_ll(bl_max);
		if (v > 0) bl_max_val = (int)v;
		closedir(d);
		fprintf(stderr, "changxing60-screen: backlight %s (max %d)\n", bl_brightness, bl_max_val);
		return 0;
	}
	closedir(d);
	return -1;
}

/* Four steps, brightest first, walked by the volume keys. The power key only toggles the panel
 * on/off at the kept step, so dimming and blanking are separate gestures.
 *
 * The board does have all three keys. /proc/device-tree/gpio-keys carries key-power, key-volumeup
 * and key-volumedown, and gpio-keys reports KEY=1c000000000000 0 -- the high word, i.e. key codes
 * 114/115/116, which are exactly KEY_VOLUMEDOWN / KEY_VOLUMEUP / KEY_POWER. (An earlier comment
 * here claimed the tree described no volume keys; that was read off a bitmap with the two 64-bit
 * halves the wrong way round.) The volume branches below therefore run on real presses. */
static int bl_levels[] = { 100, 75, 50, 25 };   /* percent; volume-down stops at the darkest step, only the power key blanks */
#define BL_N ((int)(sizeof bl_levels / sizeof bl_levels[0]))
static int bl_index = 0;
static int screen_on = 1;

/* Power menu: hold power 0.8 s to open (release does not confirm), volume keys move the
 * selection, a short power press confirms, 15 s without a key cancels. */
#define MENU_HOLD_MS 800
#define MENU_TIMEOUT_MS 15000
static int menu_on = 0, menu_sel = 0, menu_busy = 0, pwr_long_fired = 0;
static int menu_was_dark = 0, menu_was_screen_on = 1;  /* menu opened from dark: timeout/Cancel go back dark */
static long menu_until_ms = 0, pwr_down_ms = 0;
static long action_until_ms = 0;   /* a menu action is in flight until then, menu open or not */
static long action_started_ms = 0;
static int action_is_toggle = 0;   /* toggle busy follows its progress file, not a fixed guess */
static int closed_seen = 0;        /* net-closed marker state last acted on (edge tracker) */

/* The step is remembered across reboots: asking for a dim page is asking for it to stay dim, and
 * this panel is the device's only display. /etc sits on the persistent ext4 rootfs, not a tmpfs.
 * There is no "off" step: volume-down stops at the darkest step, and only the power key blanks. */
static char bl_state[64] = "/etc/changxing60/backlight";

static void backlight_save(void)
{
	mkdir("/etc/changxing60", 0755);      /* the rootfs builder makes it; do not depend on that */
	FILE *f = fopen(bl_state, "w");
	if (!f) return;                 /* a read-only /etc must not take the page down */
	fprintf(f, "%d\n", bl_levels[bl_index]);
	fclose(f);
}

static void backlight_load(void)
{
	FILE *f = fopen(bl_state, "r");
	int v = -1;
	if (!f) return;
	if (fscanf(f, "%d", &v) != 1) v = -1;
	fclose(f);
	if (v < 0) return;
	if (v == 0) { bl_index = BL_N - 1; return; }   /* saved "off" step from an older build: darkest, not blank */
	for (int i = 0; i < BL_N; i++)
		if (bl_levels[i] == v) { bl_index = i; return; }
	/* a hand-edited file, or a step this build no longer offers: keep the default rather than
	 * adopt a value the cycle could never leave */
	fprintf(stderr, "changxing60-screen: saved brightness %d is not a step, using %d%%\n",
		v, bl_levels[bl_index]);
}

/* Raw write, independent of the remembered step -- the idle blank needs to darken the panel without
 * changing what the next key press or the next boot will restore. */
static void backlight_write_pct(int pct)
{
	/* Discovery was one-shot at startup: a backlight that registers
	 * late (or a node that moves) left the panel uncontrollable for
	 * the whole run. Re-discover on a missing/failed write, throttled,
	 * and re-read max_brightness each write (it can change with the
	 * driver). */
	static long last_find_ms = 0;
	for (int attempt = 0; attempt < 2; attempt++) {
		if (bl_brightness[0] == 0) {
			long now = mono_ms();
			if (!bl_discovery_armed || now - last_find_ms < 1000) return;
			last_find_ms = now;
			if (backlight_find() != 0) return;
		}
		long mx = read_file_ll(bl_max);
		if (mx > 0) bl_max_val = (int)mx;
		FILE *f = fopen(bl_brightness, "w");
		if (f) {
			fprintf(f, "%d\n", bl_max_val * pct / 100);
			fclose(f);
			return;
		}
		bl_brightness[0] = 0;   /* stale node: re-discover and retry once */
	}
}

static void backlight_apply(void)
{
	/* screen_on is the input, not derived from the step: closing the
	 * network blanks through here (screen_on = 0 first) while keeping
	 * the remembered brightness step for the next wake. Callers that
	 * mean "light the panel" set screen_on = 1 before calling. */
	int pct = screen_on ? bl_levels[bl_index] : 0;
	backlight_write_pct(pct);
	fprintf(stderr, "changxing60-screen: backlight %d%%\n", pct);
}

/* ---------- idle blank (power policy) ----------
 * The page's job is to be read once -- someone joins the hotspot and scans the join code -- and from
 * then on it is a lighting bill: this panel is the only always-on output the board has, and nothing
 * ever presses a key. After CHANGXING60_PANEL_IDLE seconds without one, the backlight goes dark and the
 * repaints stop; any key brings the page back at exactly the step it was left on. The step itself is
 * never changed by the blank, so /etc/changxing60/backlight (and therefore the next boot) is unaffected.
 *
 * Default 60 s since 2026-12-23 (seeded /etc/changxing60/panel-idle, user-approved; the
 * saving is direction-only, current A/B noise swamps it). Retune with
 * `echo 300 > /etc/changxing60/panel-idle` (seconds), or per-run with
 * CHANGXING60_PANEL_IDLE. Off is 0 (`echo 0 > /etc/changxing60/panel-idle`): do not
 * delete the file to disable it -- a missing file reads as unset here, and the next
 * menu-6 update restores the 60 s seed, so deletion silently re-enables the blank. */
static int bl_idle_s = 0;         /* seconds without a key before darkening; 0 = never */
static int bl_idle_dark = 0;      /* backlight currently darkened by the idle timer */
static long bl_idle_seen = 0;   /* monotonic seconds, not wall clock */   /* when a key was last pressed */

static void idle_config(void)
{
	const char *e = getenv("CHANGXING60_PANEL_IDLE");
	int v = -1;
	if (e && *e) {
		/* Strict: atoi("abc") == 0 read as an authoritative "off" and
		 * silently disabled a file-configured blank. Junk = unset. */
		char *end = NULL;
		long lv = strtol(e, &end, 10);
		if (end && *end == 0 && lv >= 0 && lv <= 86400) v = (int)lv;
		else fprintf(stderr, "changxing60-screen: ignoring non-numeric CHANGXING60_PANEL_IDLE=%s\n", e);
	}
	if (v < 0) {
		FILE *f = fopen("/etc/changxing60/panel-idle", "r");
		if (f) {
			if (fscanf(f, "%d", &v) != 1) v = -1;
			fclose(f);
		}
	}
	/* 0 means off and is authoritative: an explicit CHANGXING60_PANEL_IDLE=0 must be able to turn the timer
	 * off even with /etc/changxing60/panel-idle asking for it, otherwise there is no way to disable it
	 * without editing the file first. Unset or unparsable falls through to the file. */
	bl_idle_s = v > 0 ? v : 0;
	if (bl_idle_s > 0)
		fprintf(stderr, "changxing60-screen: panel idle blank after %d s\n", bl_idle_s);
	bl_idle_seen = mono_ms() / 1000;
}

static int panel_dark(void)
{
	return !screen_on || bl_idle_dark;
}

/* A menu opened from a dark panel (long hold) lights it only to be read:
 * timing out or cancelling restores the dark state it came from instead
 * of leaving the panel lit until the idle timer fires again. */
static void menu_restore_dark(void)
{
	if (!menu_was_dark) return;
	menu_was_dark = 0;
	screen_on = menu_was_screen_on;
	bl_idle_dark = 1;
	backlight_write_pct(0);   /* not backlight_apply(): it ignores bl_idle_dark */
}

/* Called on the refresh tick; darkens the panel once the idle timeout has passed. */
static void idle_tick(void)
{
	if (menu_on) return;                        /* the menu is being read; do not darken it */
	if (bl_idle_s <= 0 || bl_idle_dark) return;
	if (bl_levels[bl_index] == 0) return;       /* already off, and that was the user's choice */
	if (mono_ms() / 1000 - bl_idle_seen < bl_idle_s) return;
	bl_idle_dark = 1;
	backlight_write_pct(0);
	fprintf(stderr, "changxing60-screen: idle %d s, backlight off (step %d%% kept)\n",
		bl_idle_s, bl_levels[bl_index]);
}

/* ---------- status data ---------- */
struct wifi_sta { char mac[18]; int signal; };
struct wifi_sta sta[16];
static int sta_n = 0;
static char ssid[64] = "?", psk[80] = "-"   /* 64-hex raw PSK + NUL does not fit 64 */, wifi_addr[18] = "-", wifi_ch[16] = "-";
static int wifi_clients = 0;
static char wan_if[24] = "sipa_eth0", wan_ip[40] = "-", wan_mask[8] = "-", wan_state[12] = "-";
static unsigned long long wan_rx = 0, wan_tx = 0, wlan_rx = 0, wlan_tx = 0;
static char lan_ip[40] = "192.168.77.1";   /* the backend address the owner opens -- see read_wan */
static long long sys_uptime = 0;
static int mem_total_kb = 0, mem_avail_kb = 0, zram_kb = 0;
static int temp_max = 0, batt_cap = -1, batt_volt = 0;
static char batt_status[24] = "-";
static int tz = 1;   /* refresh cadence counter */
/* Portrait UX v26 data. */
static char wifi_band[8] = "", wifi_width[12] = "";  /* "5GHz" / "40MHz", "" when iw did not say */
static int rate_down_mbps = 0, rate_up_mbps = 0;
static int rate_have_prev = 0;      /* counters baseline armed (update_rates) */

/* Dark/menu time must not leak into the rate: without a reset the first
 * lit sample averages all traffic since the panel went dark. */
static void rates_reset(void)
{
	rate_have_prev = 0;
	rate_down_mbps = 0;
	rate_up_mbps = 0;
}
static double traffic_today_gb = 0, traffic_month_gb = 0;
static char sig_rat[4] = "";        /* "4G" / "5G" / "" unknown */
static double sig_rsrp = 0;
static int sig_valid = 0;           /* sig_rsrp holds a real reading */
static int ux_force_closed = 0;     /* --dump closed preview only */
static int mock_hh = -1, mock_mm = 0;  /* --dump clock, -1 = real localtime */

/* The network-closed marker net-toggle maintains; its presence is the state. */
static int net_closed(void)
{
	return ux_force_closed || access("/run/changxing60-net-closed", F_OK) == 0;
}

/* External close (ssh/UFI/script running net-toggle, not the menu): the
 * marker appearing is the edge, and the panel blanks on it like a menu
 * close does. Edge, not level: a power press while closed wakes to look
 * and is not re-blanked. Sampled before input is drained as well as
 * after: while dark the loop has no timeout, so the first wake key
 * after an external close was processed before the edge was seen and
 * the post-input check then re-blanked the wake it had just lit. */
static void closed_edge_tick(void)
{
	int closed_now = net_closed();
	if (closed_now && !closed_seen) {
		menu_on = 0;
		menu_busy = 0;
		screen_on = 0;
		bl_idle_dark = 1;
		backlight_apply();
		fprintf(stderr, "changxing60-screen: network closed externally, backlight off\n");
	}
	closed_seen = closed_now;
}

/* The whole file, not the first line: read_file_str() stops at a newline and the state is eight
 * key=value lines. Returns the length, or -1. */
static int read_file_all(const char *path, char *buf, size_t n)
{
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0) return -1;
	ssize_t r = read(fd, buf, n - 1);
	close(fd);
	if (r < 0) return -1;
	buf[r] = 0;
	return (int)r;
}

static void draw_centred(int y, int scale, u32 color, const char *s)
{
	int w = text_w(scale, s);
	draw_text((fb_w - w) / 2, y, scale, color, s);
}

static int fit_scale(const char *s, int want)
{
	while (want > 1 && text_w(want, s) > fb_w - 16) want--;
	return want;
}

/* ---------- power menu page ---------- */
/* Five items; the first toggles the network (close = extreme power save,
 * open = restore), so its label follows the closed marker. */
#define MENU_N 5
static const char *menu_item_label(int i)
{
	static const char *items[MENU_N] = { NULL, "Power off", "Reboot OpenWrt", "Reboot Android", "Cancel" };
	if (i == 0) return net_closed() ? "Open network" : "Close network";
	return items[i];
}
static void menu_page_portrait(void);   /* v26 menu, defined with the portrait renderer */

static void menu_page(int sc, int portrait)
{
	fill_rect(0, 0, fb_w, 20 * sc, FB_PANEL);
	draw_text(8, 4 * sc, sc, FB_ACCENT, "changxing60");
	draw_text(fb_w - 8 - text_w(sc, "power"), 4 * sc, sc, FB_DIM, "power");
	int tsc = fit_scale("POWER MENU", sc + 1);
	int y = fb_h / 2 - (portrait ? 90 : 115) * sc;
	if (y < 30 * sc) y = 30 * sc;
	draw_centred(y, tsc, FB_TEXT, "POWER MENU");
	y += 16 * tsc + (portrait ? 24 : 8) * sc;
	for (int i = 0; i < MENU_N; i++) {
		int isc = fit_scale(menu_item_label(i), sc + 1);
		char line[40];
		snprintf(line, sizeof line, "%s %s", i == menu_sel ? ">" : " ", menu_item_label(i));
		if (i == menu_sel)
			fill_rect(fb_w / 8, y - 4 * sc, fb_w * 3 / 4, 16 * isc + 8 * sc, FB_PANEL);
		draw_centred(y, isc, i == menu_sel ? FB_ACCENT : FB_DIM, line);
		y += 16 * isc + (portrait ? 18 : 8) * sc;
	}
	y += 10 * sc;
	if (menu_busy) {
		draw_centred(y, sc, FB_WARN, "working...");
		draw_centred(y + 18 * sc, sc, FB_DIM, "power off: unplug the cable");
	} else {
		draw_centred(y, sc, FB_DIM, "VOL+ / VOL-  select");
		draw_centred(y + 18 * sc, sc, FB_DIM, "POWER  confirm");
	}
}

/* Busy truth: shutdown/reboot have no completion signal, so they keep
 * their deadline. The network toggle writes a progress file for exactly
 * its lifetime (removed on exit) -- a fixed 30 s deadline kept showing
 * "working..." long after a ~9 s toggle had finished (2026-12-24).
 * Grace covers spawn->progress-file; the cap covers a wedged toggle. */
static int action_busy(long now)
{
	if (now >= action_until_ms) return 0;
	if (!action_is_toggle) return 1;
	if (access("/run/changxing60-net-toggle.inprogress", F_OK) == 0) return 1;
	return now - action_started_ms < 2000;
}

/* Run a command detached (double-fork): the screen program must not
 * block on a shutdown sequence that waits for the cable to be
 * unplugged. The intermediate child is reaped here -- it exits as soon
 * as it has forked, so this never waits on the action itself -- which
 * both avoids a zombie per menu action and lets a fork failure be
 * reported to the caller for rollback instead of leaving the menu
 * "working..." on an action that never started. Returns 0 on spawn. */
static int spawn_detached(const char *cmd)
{
	pid_t pid = fork();
	if (pid < 0) return -1;
	if (pid == 0) {
		pid_t pid2 = fork();
		if (pid2 > 0) _exit(0);      /* grandchild carries on; parent reaps us */
		if (pid2 < 0) _exit(127);    /* second fork failed: tell the parent */
		setsid();
		int fd = open("/dev/null", O_RDWR);
		if (fd >= 0) { dup2(fd, 0); dup2(fd, 1); dup2(fd, 2); if (fd > 2) close(fd); }
		execl("/bin/sh", "sh", "-c", cmd, (char *)NULL);
		_exit(127);
	}
	int status = 0;
	while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
	/* The intermediate exits 0 only if the second fork succeeded; a
	 * grandchild that then fails to exec is indistinguishable here,
	 * which is what the busy deadline below is for. */
	return WIFEXITED(status) && WEXITSTATUS(status) == 0 ? 0 : -1;
}

static void menu_exec(void)
{
	static const char *cmds[MENU_N] = {  /* index 0 is dynamic, Cancel (4) runs no command */
		NULL,
		/* Thorough off only, same as UFI 高级关机: changxing60-off (VBUS interlock +
		 * CP/WCN off) or the identical cx60-off-all the installer puts in /root.
		 * Never a bare poweroff: that can land in LK charger mode and drain. */
		"sleep 1; if [ -x /opt/changxing60/bin/changxing60-off ]; then"
		" /opt/changxing60/bin/changxing60-off;"
		" elif [ -x /root/cx60-off-all ]; then /root/cx60-off-all; fi",
		"sleep 1; if /opt/changxing60/bin/changxing60-next-boot linux;"
		" then touch /tmp/cx60-rebooting; sync; reboot; fi",
		"sleep 1; if /opt/changxing60/bin/changxing60-next-boot android;"
		" then touch /tmp/cx60-rebooting; sync; reboot; fi",
		NULL,
	};
	fprintf(stderr, "changxing60-screen: power menu: %s\n", menu_item_label(menu_sel));
	if (menu_sel == MENU_N - 1) { menu_on = 0; menu_busy = 0; menu_restore_dark(); return; }  /* Cancel */
	/* One action at a time, across menu open/close: the busy menu
	 * timing out must not let a second power-off/reboot/toggle start
	 * while the first is still running (changxing60-off waits up to
	 * 180 s for the cable). */
	long now = mono_ms();
	if (action_busy(now)) {
		menu_busy = 1;
		menu_until_ms = now + MENU_TIMEOUT_MS;
		fprintf(stderr, "changxing60-screen: action already in flight, ignoring\n");
		return;
	}
	if (menu_sel == 0) {
		/* Network toggle: net-toggle owns the radio/WiFi/CPU work and the
		 * /run/changxing60-net-closed marker. Closing blanks the panel at
		 * once (that is the point of the mode); opening stays lit and
		 * falls back to the main page, which picks the marker up on its
		 * next repaint. Detached like the other actions: the toggle can
		 * take seconds and must not freeze the key path. Spawn first:
		 * on fork failure the panel state must not change for a toggle
		 * that never ran. */
		int closing = !net_closed();
		const char *cmd = closing ? "/opt/changxing60/bin/changxing60-net-toggle close"
					  : "/opt/changxing60/bin/changxing60-net-toggle open";
		/* Closing: claim the edge now, so the marker appearing (and
		 * the wake key after it) is not treated as an external
		 * close that re-blanks. Opening keeps closed_seen=1 until
		 * the marker actually goes, for the same reason. */
		if (closing) closed_seen = 1;
		if (spawn_detached(cmd) != 0) {
			fprintf(stderr, "changxing60-screen: spawn failed: %s\n", strerror(errno));
			closed_seen = net_closed();
			menu_until_ms = now + MENU_TIMEOUT_MS;   /* stay open, retry or cancel */
			return;
		}
		action_is_toggle = 1;
		action_started_ms = now;
		action_until_ms = now + 180000;   /* cap only; progress file is the truth */
		menu_on = 0;
		menu_busy = 0;
		menu_was_dark = 0;      /* the toggle sets the panel state itself */
		if (closing) {
			screen_on = 0;
			bl_idle_dark = 1;
			backlight_apply();
		} else {
			screen_on = 1;
			bl_idle_dark = 0;
			backlight_apply();
		}
		return;
	}
	if (spawn_detached(cmds[menu_sel]) != 0) {
		fprintf(stderr, "changxing60-screen: spawn failed: %s\n", strerror(errno));
		menu_until_ms = now + MENU_TIMEOUT_MS;
		return;
	}
	menu_busy = 1;
	/* Power-off waits up to 180 s for cable removal (plus settle and
	 * the shutdown itself): a 10 s busy deadline closed the menu and
	 * invited a second action mid-shutdown. Reboot either happens
	 * quickly or its guard failed; 30 s covers sync+reboot. */
	action_is_toggle = 0;
	action_started_ms = now;
	action_until_ms = now + (menu_sel == 1 ? 200000 : 30000);
	menu_until_ms = action_until_ms;
}

/* Called every loop tick: opens the menu once power has been held long enough, and closes
 * it on timeout. The release after a long hold must not confirm -- pwr_long_fired marks it. */
static void menu_tick(void)
{
	long now = mono_ms();
	/* Lost release (device dropped, event swallowed): without a cap
	 * pwr_down_ms pinned the loop at its 100 ms tick for ever while
	 * dark. The menu has long since fired by 5 s; forget the press
	 * but keep pwr_long_fired, so a late release still confirms
	 * nothing. input_drop() clears it sooner when the device goes. */
	if (pwr_down_ms && now - pwr_down_ms > 5000) pwr_down_ms = 0;
	if (pwr_down_ms && !pwr_long_fired && now - pwr_down_ms >= MENU_HOLD_MS) {
		pwr_long_fired = 1;
		if (!menu_on) {
			menu_on = 1; menu_sel = 0;
			menu_busy = action_busy(now);
			menu_was_dark = panel_dark();
			menu_was_screen_on = screen_on;
		}
		/* Never shorten a busy deadline: holding power again while
		 * an action runs must not reset its 200 s to the 15 s
		 * idle-menu timeout. */
		if (!menu_busy) menu_until_ms = now + MENU_TIMEOUT_MS;
		bl_idle_dark = 0;
		screen_on = 1;
		backlight_apply();
		fprintf(stderr, "changxing60-screen: power menu open\n");
	}
	if (menu_on) menu_busy = action_busy(now);   /* working... clears the tick the toggle ends */
	if (menu_on && now > menu_until_ms) {
		menu_on = 0;
		menu_busy = 0;
		menu_restore_dark();
		fprintf(stderr, "changxing60-screen: power menu closed (timeout)\n");
	}
}

static void human_bytes(unsigned long long b, char *out, size_t n)
{
	double v = (double)b;
	if (v >= 1024.0 * 1024 * 1024) snprintf(out, n, "%.2f GiB", v / (1024.0 * 1024 * 1024));
	else if (v >= 1024.0 * 1024) snprintf(out, n, "%.1f MiB", v / (1024.0 * 1024));
	else if (v >= 1024.0) snprintf(out, n, "%.0f KiB", v / 1024.0);
	else snprintf(out, n, "%.0f B", v);
}

static void read_cmdline_wan(void)
{
	/* The modem netdev is sipa_eth<cid-1>, and opt/changxing60/bin/mobile-data pins CID=1, so the data
	 * channel is sipa_eth0. The trap: /sys/class/net carries all sixteen sipa_eth* netdevs and
	 * readdir() hands them back in filesystem order, not numeric order -- taking the first match
	 * reported "sipa_eth8 down" while sipa_eth0 was up and passing traffic.
	 *
	 * So pick by liveness instead: mobile-data takes the link down when the call drops, so the one
	 * interface that is up is the one carrying it. Fall back to sipa_eth0 when nothing is up, which
	 * keeps the page naming the right device (state "down", not "absent") while the call is away. */
	char live[24] = "";
	DIR *d = opendir("/sys/class/net");
	if (d) {
		struct dirent *e;
		while ((e = readdir(d))) {
			char p[64], b[32];
			if (strncmp(e->d_name, "sipa_eth", 8) != 0) continue;
			snprintf(p, sizeof p, "/sys/class/net/%.15s/operstate", e->d_name);
			if (read_file_str(p, b, sizeof b) != 0 || strncmp(b, "up", 2) != 0) continue;
			snprintf(live, sizeof live, "%.15s", e->d_name);   /* sipa_eth0 = cid 1 wins */
			if (strcmp(e->d_name, "sipa_eth0") == 0) break;
		}
		closedir(d);
	}
	snprintf(wan_if, sizeof wan_if, "%s", live[0] ? live : "sipa_eth0");
}

/* Decode one JSON string (*pp at the opening quote, advanced past the closing one) into
 * out. Returns 1 on success, 0 when the decoded value does not fit (the string is still
 * scanned to its end, so a caller walking the document can carry on), -1 when malformed.
 * out is untouched unless 1 is returned. \uXXXX is encoded as UTF-8, surrogate pairs
 * included; a lone surrogate is malformed. */
static int json_decode_str(const char **pp, char *out, size_t n)
{
	char tmp[256];
	size_t len = 0;
	int overflow = 0;
	const char *p = *pp + 1;

	for (;;) {
		unsigned char c = (unsigned char)*p++;
		unsigned cp;
		if (c == '"') break;
		if (c < 0x20) return -1;   /* includes the terminating NUL: unterminated */
		if (c != '\\') {
			/* plain byte, raw UTF-8 included: copy through as written */
			if (len + 1 < sizeof tmp) tmp[len++] = (char)c; else overflow = 1;
			continue;
		}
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
				else return -1;
			}
			if (cp >= 0xd800 && cp <= 0xdbff) {
				unsigned lo = 0;
				if (p[0] != '\\' || p[1] != 'u') return -1;
				p += 2;
				for (int i = 0; i < 4; i++) {
					char h = *p++;
					lo <<= 4;
					if (h >= '0' && h <= '9') lo |= (unsigned)(h - '0');
					else if (h >= 'a' && h <= 'f') lo |= (unsigned)(h - 'a' + 10);
					else if (h >= 'A' && h <= 'F') lo |= (unsigned)(h - 'A' + 10);
					else return -1;
				}
				if (lo < 0xdc00 || lo > 0xdfff) return -1;
				cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
			} else if (cp >= 0xdc00 && cp <= 0xdfff) {
				return -1;
			}
			break;
		}
		default: return -1;
		}
		if (cp == 0) return -1;   /* \u0000 would silently truncate the C string */
		/* append cp as UTF-8 */
		{
			char enc[4];
			int elen;
			if (cp < 0x80) { enc[0] = (char)cp; elen = 1; }
			else if (cp < 0x800) {
				enc[0] = (char)(0xc0 | (cp >> 6));
				enc[1] = (char)(0x80 | (cp & 0x3f));
				elen = 2;
			} else if (cp < 0x10000) {
				enc[0] = (char)(0xe0 | (cp >> 12));
				enc[1] = (char)(0x80 | ((cp >> 6) & 0x3f));
				enc[2] = (char)(0x80 | (cp & 0x3f));
				elen = 3;
			} else {
				enc[0] = (char)(0xf0 | (cp >> 18));
				enc[1] = (char)(0x80 | ((cp >> 12) & 0x3f));
				enc[2] = (char)(0x80 | ((cp >> 6) & 0x3f));
				enc[3] = (char)(0x80 | (cp & 0x3f));
				elen = 4;
			}
			for (int i = 0; i < elen; i++)
				if (len + 1 < sizeof tmp) tmp[len++] = enc[i]; else overflow = 1;
		}
	}
	*pp = p;
	if (overflow || len >= n) return 0;
	memcpy(out, tmp, len);
	out[len] = 0;
	return 1;
}

/* Find "key": "value" in a JSON document and decode the value into out. String tokens are
 * walked properly, so key-shaped text inside another value cannot match. Returns 1 found,
 * 0 absent, -1 malformed or too long for out (out untouched then). */
static int json_get_str(const char *json, const char *key, char *out, size_t n)
{
	const char *p = json;
	while (*p) {
		if (*p != '"') { p++; continue; }
		char tok[32];
		const char *q = p;
		int r = json_decode_str(&q, tok, sizeof tok);
		if (r < 0) return -1;
		if (r == 0 || strcmp(tok, key) != 0) { p = q; continue; }
		while (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r') q++;
		if (*q != ':') { p = q; continue; }   /* a value that happens to read as the key */
		q++;
		while (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r') q++;
		if (*q != '"') return -1;
		return json_decode_str(&q, out, n) == 1 ? 1 : -1;
	}
	return 0;
}

static void read_wifi_config(void)
{
	/* Ask rpcd for the ap0 section instead of parsing /etc/config/wireless by hand: the
	 * file form single-quotes its values, so an SSID or key containing a quote read back
	 * truncated -- and the QR built from it joined nothing. ubus returns the values as
	 * JSON strings, escapes and all, which json_get_str above undoes. The channel is not
	 * read here: read_wifi() takes the live one from iw, which is the one that matters. */
	static char b[16384]; char new_ssid[sizeof ssid], new_psk[sizeof psk];
	if (run_cmd_all("ubus call uci get '{\"config\":\"wireless\",\"section\":\"ap0\"}' 2>/dev/null",
	                b, sizeof b)) {
		/* Truncated JSON must not read as "no key = open AP":
		 * only a document that actually ends is trusted. */
		size_t bl = strlen(b);
		while (bl && (b[bl - 1] == '\n' || b[bl - 1] == ' ' || b[bl - 1] == '\t')) bl--;
		if (!bl || b[bl - 1] != '}') goto wifi_addr;
		int rs = json_get_str(b, "ssid", new_ssid, sizeof new_ssid);
		int rk = json_get_str(b, "key", new_psk, sizeof new_psk);
		/* Both or neither: a half-read pair would paint a QR for an AP that does not
		 * exist. No key at all is an open AP (psk "-"); anything malformed, or rpcd
		 * not up yet on the first read, keeps the previous pair. */
		if (rs == 1 && rk >= 0) {
			snprintf(ssid, sizeof ssid, "%s", new_ssid);
			snprintf(psk, sizeof psk, "%s", rk == 1 ? new_psk : "-");
		}
	}
wifi_addr:;
	char a[32];
	if (read_file_str("/sys/class/net/wlan0/address", a, sizeof a) == 0)
		snprintf(wifi_addr, sizeof wifi_addr, "%.17s", a);
}

static void read_counters(void)
{
	FILE *f = fopen("/proc/net/dev", "r");
	if (!f) return;
	char line[256];
	while (fgets(line, sizeof line, f)) {
		char *colon = strchr(line, ':');
		if (!colon) continue;
		char name[32];
		int nl = (int)(colon - line);
		if (nl >= (int)sizeof name) continue;
		memcpy(name, line, nl);
		name[nl] = 0;
		char *nm = name;
		while (*nm == ' ') nm++;
		unsigned long long rx, tx;
		if (sscanf(colon + 1, " %llu %*u %*u %*u %*u %*u %*u %*u %llu", &rx, &tx) != 2) continue;
		if (strcmp(nm, wan_if) == 0) { wan_rx = rx; wan_tx = tx; }
		else if (strcmp(nm, "wlan0") == 0) { wlan_rx = rx; wlan_tx = tx; }
	}
	fclose(f);
}

static void read_system(void)
{
	char b[512];
	sys_uptime = read_file_ll("/proc/uptime");
	FILE *f = fopen("/proc/meminfo", "r");
	mem_total_kb = mem_avail_kb = 0;
	if (f) {
		while (fgets(b, sizeof b, f)) {
			if (!strncmp(b, "MemTotal:", 9)) mem_total_kb = atoi(b + 9);
			else if (!strncmp(b, "MemAvailable:", 13)) mem_avail_kb = atoi(b + 13);
			else if (!strncmp(b, "SwapTotal:", 10)) zram_kb = atoi(b + 10);
		}
		fclose(f);
	}
	DIR *d = opendir("/sys/class/thermal");
	temp_max = 0;
	if (d) {
		struct dirent *e;
		while ((e = readdir(d))) {
			if (strncmp(e->d_name, "thermal_zone", 12) != 0) continue;
			char p[160], ty[64] = "";
			snprintf(p, sizeof p, "/sys/class/thermal/%.60s/type", e->d_name);
			read_file_str(p, ty, sizeof ty);
			/* Not every zone is the SoC: battery/charger/virtual/
			 * GPU readings fed the "System" temperature. */
			if (strstr(ty, "batt") || strstr(ty, "charg") || strstr(ty, "virtual") ||
			    strstr(ty, "gpu") || strstr(ty, "GPU") || strstr(ty, "mali") ||
			    strstr(ty, "modem") || strstr(ty, "pmic") || strstr(ty, "sc27xx"))
				continue;
			snprintf(p, sizeof p, "/sys/class/thermal/%.60s/temp", e->d_name);
			long long t = read_file_ll(p);
			if (t > -20000 && t < 125000 && (int)t > temp_max) temp_max = (int)t;
		}
		closedir(d);
	}
	/* Three nodes carry battery data and only two of them matter:
	 *   battery/capacity        92    charger-manager, already percent
	 *   sc27xx-fgu/capacity     885   the real fuel gauge, in per-mille (88.5%)
	 *   bq2560x_charger/status  Full  input side only, no capacity
	 * The old `c >= 0 && c <= 100` test threw the gauge away, so the page depended entirely on the
	 * charger-manager node; whenever that one was not ready the row fell through to "no fuel gauge"
	 * on a device whose fuel gauge was answering fine. Accept both scales. No early break: one node
	 * may know the capacity and another the status. */
	const char *ps[] = { "battery", "sc27xx-fgu", "bq2560x_charger" };
	batt_cap = -1; batt_status[0] = '-'; batt_status[1] = 0; batt_volt = 0;
	for (unsigned i = 0; i < sizeof ps / sizeof ps[0]; i++) {
		char p[160];
		snprintf(p, sizeof p, "/sys/class/power_supply/%.30s/capacity", ps[i]);
		long long c = read_file_ll(p);
		if (c > 100 && c <= 1000) c = (c + 5) / 10;          /* per-mille gauge -> percent */
		if (c >= 0 && c <= 100 && batt_cap < 0) batt_cap = (int)c;
		snprintf(p, sizeof p, "/sys/class/power_supply/%.30s/status", ps[i]);
		if (read_file_str(p, b, sizeof b) == 0 &&
		    (strcmp(b, "Charging") == 0 || strcmp(b, "Discharging") == 0 ||
		     strcmp(b, "Full") == 0 || strcmp(b, "Not charging") == 0) &&
		    (batt_status[0] == '-' || strcmp(batt_status, "Unknown") == 0))
			snprintf(batt_status, sizeof batt_status, "%.15s", b);
		snprintf(p, sizeof p, "/sys/class/power_supply/%.30s/voltage_now", ps[i]);
		long long v = read_file_ll(p);
		/* Cell voltage only: a charger node's VBUS (5/9 V) is not
		 * the battery. uV normally, mV on some drivers. */
		if (batt_volt == 0 && v >= 2500000 && v <= 5000000) batt_volt = (int)(v / 1000);
		else if (batt_volt == 0 && v >= 2500 && v <= 5000) batt_volt = (int)v;
	}
	if (batt_status[0] == '-') snprintf(batt_status, sizeof batt_status, "Unknown");
}

/* Take the first non-loopback, non-WAN IPv4 address out of `ip -4 -o addr show` output into lan_ip.
 * Returns 1 when it found one, so the caller can move on to the next candidate interface. */
static int lan_take(const char *out)
{
	const char *q = out;
	while ((q = strstr(q, "inet "))) {
		char cidr[40];
		q += 5;
		if (sscanf(q, "%39s", cidr) != 1)
			return 0;
		char *slash = strchr(cidr, '/');
		if (slash) *slash = 0;
		if (strcmp(cidr, wan_ip) != 0 && strncmp(cidr, "127.", 4) != 0) {
			snprintf(lan_ip, sizeof lan_ip, "%.39s", cidr);
			return 1;
		}
	}
	return 0;
}

static void read_wan(void)
{
	char b[512], p[200]; static char all[8192];
	snprintf(p, sizeof p, "/sys/class/net/%.15s/operstate", wan_if);
	if (read_file_str(p, b, sizeof b) == 0) snprintf(wan_state, sizeof wan_state, "%.11s", b);
	else snprintf(wan_state, sizeof wan_state, "absent");
	/* operstate is not enough to call the WAN healthy: a wedged data call keeps it "up" forever
	 * (2026-10-13: green "sipa_eth0 up" for the whole boot while the interface carried no packets
	 * and every client behind it had no internet). The watchdog's measured verdict wins when it is
	 * fresh -- stale verdicts from an earlier boot must not stick to a call that now works. */
	if (read_file_str("/tmp/changxing60-wan-health", b, sizeof b) == 0) {
		char verdict[8] = "";
		long long at = 0;
		if (sscanf(b, "%7s %lld", verdict, &at) == 2 && strcmp(verdict, "dead") == 0) {
			long long up = read_file_ll("/proc/uptime");
			if (up > 0 && at > 0 && at <= up && up - at < 900)
				snprintf(wan_state, sizeof wan_state, "no net");
		}
	}
	snprintf(p, sizeof p, "ip -4 -o addr show dev %s 2>/dev/null", wan_if);
	if (!run_cmd(p, b, sizeof b)) {
		/* timed out / failed: keep the previous address, do not blank it */
	} else {
		char *inet = strstr(b, "inet ");
		if (inet) {
			char cidr[40];
			if (sscanf(inet + 5, "%39s", cidr) == 1) {
				char *slash = strchr(cidr, '/');
				if (slash) { snprintf(wan_mask, sizeof wan_mask, "%.4s", slash + 1); *slash = 0; }
				snprintf(wan_ip, sizeof wan_ip, "%.39s", cidr);
			} else { wan_ip[0] = '-'; wan_ip[1] = 0; }
		} else { wan_ip[0] = '-'; wan_ip[1] = 0; }
	}
	/* Address for the URL on the panel: the management address the owner actually opens, which is
	 * br-lan's 192.168.77.1. Ask br-lan first. This REVERSES the 2026-10-14 change, which put
	 * br-wifi's 192.168.8.1 first on the theory that the reader is a phone that has just joined the
	 * hotspot and could not reach br-lan. The owner's ruling (2026-10-16) is that the panel must
	 * print the real backend address, 192.168.77.1, and not a hotspot-side substitute. So br-wifi is
	 * now the fallback, for when br-lan has no address at all. Last resort is the old "first IPv4
	 * that is not the WAN one" scan.
	 *
	 * Each step is "the command ran AND it had an address to give": an interface that exists but
	 * carries nothing (a torn-down bridge, a hotspot that is off) must not stop the fallback, or
	 * the panel would keep printing an address nothing answers on. */
	int got = 0;
	if (run_cmd("ip -4 -o addr show dev br-lan 2>/dev/null", b, sizeof b))
		got = lan_take(b);
	if (!got && run_cmd("ip -4 -o addr show dev br-wifi 2>/dev/null", b, sizeof b))
		got = lan_take(b);
	/* run_cmd_all, not run_cmd: the full listing is one line per address and read_wan's other
	 * calls only ever want the first one, but here the whole list has to be looked at -- the
	 * address worth printing may well not be the one `ip` printed first. */
	if (!got && run_cmd_all("ip -4 -o addr show 2>/dev/null", all, sizeof all))
		got = lan_take(all);
}

static void read_wifi(void)
{
	static char b[32768];   /* one client record runs ~500 bytes; many clients overflowed 4 KiB */
	static long clients_ok_ms = 0, iw_ok_ms = 0;
	/* A failed round keeps the cached clients/channel (blanking to
	 * "0 clients" on one ubus hiccup was wrong), but not for ever:
	 * past 60 s without a good round the cache ages out. */
	if (clients_ok_ms && mono_ms() - clients_ok_ms > 60000) { wifi_clients = 0; sta_n = 0; }
	if (iw_ok_ms && mono_ms() - iw_ok_ms > 60000) {
		snprintf(wifi_ch, sizeof wifi_ch, "-"); wifi_band[0] = 0; wifi_width[0] = 0;
	}
	/* Ask hostapd, not iw. On this driver `iw dev wlan0 station dump` is always empty -- it was
	 * measured on 2026-10-13 with a client associated, authorized and passing traffic, which is
	 * why the page used to say "no clients" while a phone was on the AP. hostapd keeps its own
	 * association state and does report it: `ubus call hostapd.wlan0 get_clients` lists the
	 * station with "assoc": true. Count MAC-looking keys once each, and require the assoc flag so
	 * a half-open association is not counted as a client. */
	if (run_cmd_all("ubus call hostapd.wlan0 get_clients 2>/dev/null", b, sizeof b)) {
		clients_ok_ms = mono_ms();
		wifi_clients = 0;
		sta_n = 0;
		char *q = b;
		while ((q = strstr(q, "\": {"))) {
			char *key = q;
			while (key > b && key[-1] != '"') key--;
			/* assoc must be in THIS client's object: an unbounded strstr
			 * borrowed the next client's "assoc": true. */
			char *obj_end = strstr(q + 4, "\": {");
			char *assoc = strstr(q, "\"assoc\": true");
			if (q - key == 17 && key[2] == ':' && assoc && (!obj_end || assoc < obj_end)) {
				wifi_clients++;
				if (sta_n < 16) {
					struct wifi_sta *s = &sta[sta_n++];
					snprintf(s->mac, sizeof s->mac, "%.17s", key);
					s->signal = 0;   /* the driver reports none; see above */
				}
			}
			q += 4;
		}
	}
	/* Live channel/band/width from iw: "channel 36 (5180 MHz), width: 40 MHz,
	 * center1: ...". Anything iw does not say stays empty and the portrait
	 * channel row degrades to just the channel; a failed iw keeps the
	 * previous reading rather than blanking the row. */
	if (run_cmd_all("iw dev wlan0 info 2>/dev/null", b, sizeof b)) {
		iw_ok_ms = mono_ms();
		char *cp = strstr(b, "channel ");
		int ch = 0, freq = 0, width = 0;
		if (cp && sscanf(cp, "channel %d (%d MHz), width: %d MHz", &ch, &freq, &width) >= 1 && ch > 0) {
			snprintf(wifi_ch, sizeof wifi_ch, "%d", ch);
			if (freq >= 4900) snprintf(wifi_band, sizeof wifi_band, "5GHz");
			else if (freq >= 2400 && freq < 2500) snprintf(wifi_band, sizeof wifi_band, "2.4GHz");
			else wifi_band[0] = 0;
			if (width > 0 && width <= 999) snprintf(wifi_width, sizeof wifi_width, "%dMHz", width);
			else wifi_width[0] = 0;
		}
	}
}

/* Down/up rate from the WAN counters read_counters() just sampled: integer
 * Mbps over the interval since the previous sample. First frame is 0, and a
 * counter going backwards (interface re-created, wrap) reads as 0 for that
 * interval instead of a huge spike. */
static void update_rates(void)
{
	static unsigned long long prev_rx = 0, prev_tx = 0;
	static long prev_ms = 0;
	long now = mono_ms();
	if (rate_have_prev && now - prev_ms >= 200) {
		long dt = now - prev_ms;
		rate_down_mbps = wan_rx >= prev_rx
			? (int)(((wan_rx - prev_rx) * 8000ull / (unsigned long long)dt + 500000ull) / 1000000ull) : 0;
		rate_up_mbps = wan_tx >= prev_tx
			? (int)(((wan_tx - prev_tx) * 8000ull / (unsigned long long)dt + 500000ull) / 1000000ull) : 0;
	}
	prev_rx = wan_rx;
	prev_tx = wan_tx;
	prev_ms = now;
	rate_have_prev = 1;
}

/* Today/month cellular traffic from the unisoc-traffic ledger (read-only;
 * the rpcd object owns sampling). days/months are objects keyed by
 * "YYYY-MM-DD" / "YYYY-MM" with {rx,tx} byte counts. Missing file or key
 * shows 0.00 -- the ledger lags at most a minute and starts empty on a
 * fresh boot until its first round. GB is 1e9 bytes. */
static unsigned long long traffic_bucket(const char *json, const char *key)
{
	char pat[24];
	snprintf(pat, sizeof pat, "\"%s\"", key);
	const char *p = strstr(json, pat);
	if (!p) return 0;
	p += strlen(pat);
	const char *end = strchr(p, '}');
	if (!end || end - p > 160) return 0;
	unsigned long long total = 0;
	const char *keys[2] = { "\"rx\"", "\"tx\"" };
	for (int i = 0; i < 2; i++) {
		/* bounded search inside this bucket object only; the ledger is
		 * ucode %J output, whose spacing after ':' is not ours to assume
		 * (a strict "\"rx\":" match read 0.00 on device, 2026-12-23) */
		const char *q = p;
		size_t kl = strlen(keys[i]);
		while (q + kl <= end && memcmp(q, keys[i], kl) != 0) q++;
		if (q + kl > end) continue;
		q += kl;
		while (q < end && (*q == ':' || *q == ' ' || *q == '\t')) q++;
		total += strtoull(q, NULL, 10);
	}
	return total;
}

static void read_traffic(void)
{
	static char buf[131072];
	/* /run only exists once the console daemon has polled the rpcd object
	 * this boot; the /etc copy is the same ledger synced every 10 min.
	 * Neither readable: keep the cached figures, do not reset to 0.00
	 * (a missing key in a readable ledger still reads 0, as it should
	 * at day/month rollover). */
	if (read_file_all("/run/unisoc-traffic.json", buf, sizeof buf) <= 0 &&
	    read_file_all("/etc/unisoc-modem/traffic/state.json", buf, sizeof buf) <= 0)
		return;
	ensure_tz();
	time_t t = time(NULL);
	struct tm tmv;
	localtime_r(&t, &tmv);
	char day[16], month[16];
	strftime(day, sizeof day, "%Y-%m-%d", &tmv);
	strftime(month, sizeof month, "%Y-%m", &tmv);
	traffic_today_gb = (double)traffic_bucket(buf, day) / 1e9;
	traffic_month_gb = (double)traffic_bucket(buf, month) / 1e9;
}

/* Signal bars + 4G/5G from changxing60-net-status --json (the same snapshot
 * the UFI cell page reads; field names checked against its source: there is
 * no top-level rat -- serving.lte/serving.nr carry {"rat":"lte"|"nr",...}
 * or null, and sig is {source,rsrp,rsrq,sinr,rssi} with rsrp a number or
 * null). Called at most every 15 s and only while lit; a failed round
 * (nonzero exit, timeout) keeps the cached reading. */
static void read_net_status(void)
{
	static char buf[65536];
	static long sig_ok_ms = 0;
	/* 3 s here, unlike the local queries: a net-status round is several
	 * AT transactions and legitimately takes over a second when the AT
	 * channel is contended. It runs alone on its tick (see main), so
	 * this is the whole freeze, not one term of a sum. */
	if (!run_cmd_t("/opt/changxing60/bin/changxing60-net-status --json 2>/dev/null",
		       buf, sizeof buf, 1, 3000) ||
	    !strstr(buf, "\"sig\":{")) {
		/* Keep the cache through a hiccup, age it out past 60 s:
		 * stale bars forever are worse than no bars. */
		if (sig_ok_ms && mono_ms() - sig_ok_ms > 60000) {
			sig_valid = 0;
			sig_rat[0] = 0;
		}
		return;
	}
	sig_ok_ms = mono_ms();
	const char *sig = strstr(buf, "\"sig\":{");
	char rat[4] = "";
	if (strstr(buf, "\"nr\":{\"rat\"")) snprintf(rat, sizeof rat, "5G");
	else if (strstr(buf, "\"lte\":{\"rat\"")) snprintf(rat, sizeof rat, "4G");
	else if (strstr(sig, "\"source\":\"nr\"")) snprintf(rat, sizeof rat, "5G");
	else if (strstr(sig, "\"source\":\"lte\"")) snprintf(rat, sizeof rat, "4G");
	snprintf(sig_rat, sizeof sig_rat, "%s", rat);
	const char *rp = strstr(sig, "\"rsrp\":");
	if (rp) {
		rp += 7;
		if (*rp == 'n') { sig_valid = 0; }        /* "rsrp":null */
		else { sig_rsrp = strtod(rp, NULL); sig_valid = 1; }
	}
}

/* Bars matched to this device's Android (MyOS13 + China Unicom carrier
 * config, dumped on-device 2026-12-23), not AOSP defaults: the AOSP
 * -85/-95/-105/-115 cut read 2 bars indoors where Android showed full.
 * LTE: lte_rsrp_thresholds_int_array = [-128,-118,-108,-98] verbatim
 * (RSRP -96.3 before the switch = 4 bars). NR: the carrier
 * 5g_nr_ssrsrp_thresholds [-110,-90,-80,-65] would read 0 bars at the
 * observed NR SA n1 ssRsrp -112/-113, but Android reported
 * operatorLevel=3 there -- the vendor RIL level, not the carrier array,
 * drives its status bar. The NR cut below is the domestic 4-bar mapping
 * consistent with that single observation (-112 -> 3 bars); inference,
 * not a measured threshold table. */
static int sig_bars(void)
{
	if (!sig_valid) return 0;
	if (sig_rat[0] == '5') {
		if (sig_rsrp >= -103) return 4;
		if (sig_rsrp >= -113) return 3;
		if (sig_rsrp >= -123) return 2;
		if (sig_rsrp >= -133) return 1;
		return 0;
	}
	if (sig_rsrp >= -98) return 4;
	if (sig_rsrp >= -108) return 3;
	if (sig_rsrp >= -118) return 2;
	if (sig_rsrp >= -128) return 1;
	return 0;
}

/* ---------- page ---------- */

/* One label/value row. `limit` is the right-hand edge of the text column: everything right of it
 * belongs to the QR, so the value is clipped rather than allowed to run under it. */
static void status_line(int y, const char *label, const char *value, u32 vcolor, int limit)
{
	int sc = (int)px_scale;
	int x0 = 8 + LABEL_COLS * 8 * sc;
	int cols = (limit - x0) / (8 * sc);
	char v[96];
	if (cols > (int)sizeof v - 1) cols = (int)sizeof v - 1;
	if (cols < 0) cols = 0;
	snprintf(v, sizeof v, "%.*s", cols, value);
	draw_text(8, y, sc, FB_DIM, label);
	draw_text(x0, y, sc, vcolor, v);
}

/* ---------- QR: a WiFi join code ----------
 * This used to be the LuCI URL. A URL read off a screen only opens a browser, and the URL is
 * printed in the footer anyway, whereas joining the network is the one thing nobody wants to type
 * on a phone. So the symbol is the de-facto standard that both the Android and iOS camera apps
 * parse without any app installed:
 *
 *     WIFI:T:WPA;S:<ssid>;P:<psk>;;              (T:nopass and no P when the AP is open)
 *
 * That is ~40 bytes for this box's SSID/key pair. qr.c encodes versions 1-5 at level L only, and 40
 * bytes needs version 3 (53-byte capacity) rather than the 25-module version 2 the URL fitted in,
 * so the caller measures the size from the encoder's answer instead of assuming one.
 */
static void qr_escape(const char *in, char *out, size_t n)
{
	size_t o = 0;
	/* The scheme reserves backslash, semicolon, comma and colon, and quotes the value. An
	 * unescaped ';' in an SSID would truncate the payload into a code that scans perfectly and
	 * joins nothing, which is the worst possible failure here. Our own SSID/key need none of this,
	 * but they come from uci, so escape anyway. */
	for (; *in && o + 2 < n; in++) {
		if (strchr("\\;,:\"", *in))
			out[o++] = '\\';
		out[o++] = *in;
	}
	out[o] = '\0';
}

/* Encodes the join code into m (needs 41*41 bytes); returns the module count, or -1 if even the
 * open-network form is past what versions 1-5 hold (a 63-char SSID plus a 63-char key is). */
static int qr_encode_wifi(unsigned char *m)
{
	char essid[160], ekey[160], payload[384];

	qr_escape(ssid, essid, sizeof essid);
	if (psk[0] && strcmp(psk, "-") != 0) {
		qr_escape(psk, ekey, sizeof ekey);
		snprintf(payload, sizeof payload, "WIFI:T:WPA;S:%s;P:%s;;", essid, ekey);
	} else {
		snprintf(payload, sizeof payload, "WIFI:T:nopass;S:%s;;", essid);
	}
	return qr_encode(payload, m);
}

/* Quiet zone of 2 modules, then the symbol, on a white plate so the grid stays readable on a dark
 * page. The plate is drawn from the white background outwards, so the caller must leave the margin. */
static void draw_qr(int x0, int y0, int scale, const unsigned char *m, int n)
{
	int q = 2 * scale;
	fill_rect(x0, y0, n * scale + 2 * q, n * scale + 2 * q, 0x00ffffffu);
	for (int y = 0; y < n; y++)
		for (int x = 0; x < n; x++)
			if (m[y * n + x])
				fill_rect(x0 + q + x * scale, y0 + q + y * scale, scale, scale, 0x00000000u);
}

/* ---------- battery ----------
 * The page is this device's only battery indicator, so the row has to survive a fuel gauge that
 * answers on a different scale: sc27xx-fgu reports per-mille (885 = 88.5%) while the
 * charger-manager node reports percent. read_system() normalises both; these two keep the row from
 * ever rendering as a bare "no fuel gauge" when a real number is available. */
static void battery_line(char *out, size_t n)
{
	const char *st = batt_status;
	if (strcmp(st, "Charging") == 0) st = "CHG";
	else if (strcmp(st, "Discharging") == 0) st = "DIS";
	else if (strcmp(st, "Full") == 0) st = "FULL";
	else if (strcmp(st, "Not charging") == 0) st = "IDLE";
	if (batt_cap < 0)
		snprintf(out, n, batt_volt > 0 ? "%d.%02dV" : "unavailable",
			 batt_volt / 1000, (batt_volt % 1000) / 10);
	else if (batt_volt > 0)
		snprintf(out, n, "%d%%  %s  %d.%02dV", batt_cap, st, batt_volt / 1000, (batt_volt % 1000) / 10);
	else
		snprintf(out, n, "%d%%  %s", batt_cap, st);
}

/* A level bar beside the text, so the row reads as a battery and not as another log line. Skipped
 * when the (possibly truncated) value already reaches where the bar would go. */
static void draw_batt_bar(int y, int sc, int limit, int pct, const char *text)
{
	int x0 = 8 + LABEL_COLS * 8 * sc;
	int cols = (limit - x0) / (8 * sc);
	int vlen = (int)strlen(text);
	if (cols >= 0 && vlen > cols) vlen = cols;
	int w = 14 * sc, h = 9 * sc;
	int x = limit - w - 2 * sc;
	if (cols < 0 || x < x0 + vlen * 8 * sc + 4 * sc) return;
	u32 col = pct < 0 ? FB_DIM : (pct <= 15 ? FB_BAD : (pct <= 30 ? FB_WARN : FB_OK));
	fill_rect(x, y + 6 * sc, w, h, FB_DIM);                     /* shell */
	fill_rect(x + 2, y + 6 * sc + 2, w - 4, h - 4, FB_BG);
	if (pct > 0) fill_rect(x + 2, y + 6 * sc + 2, (w - 4) * pct / 100, h - 4, col);
	fill_rect(x + w, y + 6 * sc + h / 3, 3, h / 3, FB_DIM);     /* terminal nub */
}

/* ---------- portrait UX v26 (480x854) ----------
 * One structure for the three states (normal / no internet / network
 * closed): only the eyebrow, top-bar icons, pill and QR caption change.
 * Chinese comes from ux_cn.h (fixed labels, 1bpp); ASCII is the 8x16
 * console font resampled to the pixel height asked for, so digits can sit
 * on the same line as a 20 px label or stand 40 px tall as the SSID. */
enum ux_state { UX_NORMAL, UX_NONET, UX_CLOSED };

static enum ux_state ux_current_state(void)
{
	if (net_closed()) return UX_CLOSED;
	/* "unknown" operstate is how this netdev reports a live call on some
	 * boots (the landscape page has always counted it as up). */
	if (strcmp(wan_state, "up") == 0 || strcmp(wan_state, "unknown") == 0)
		return UX_NORMAL;
	return UX_NONET;
}

static int isqrt_int(int v)
{
	int r = 0;
	while ((r + 1) * (r + 1) <= v) r++;
	return r;
}

/* Rounded rect, integer-only (no sqrt/-lm in the static binary). */
static void fill_rrect(int x, int y, int w, int h, int r, u32 color)
{
	if (r > w / 2) r = w / 2;
	if (r > h / 2) r = h / 2;
	for (int j = 0; j < h; j++) {
		int inset = 0;
		if (j < r) {
			int d = r - 1 - j;
			inset = r - isqrt_int(r * r - d * d);
		} else if (j >= h - r) {
			int d = j - (h - r);
			inset = r - isqrt_int(r * r - d * d);
		}
		fill_rect(x + inset, y + j, w - 2 * inset, 1, color);
	}
}

static void fill_disc(int cx, int cy, int r, u32 color)
{
	for (int j = -r; j <= r; j++) {
		int half = isqrt_int(r * r - j * j);
		fill_rect(cx - half, cy + j, 2 * half + 1, 1, color);
	}
}

static void draw_line(int x0, int y0, int x1, int y1, int t, u32 color)
{
	int dx = x1 - x0, dy = y1 - y0;
	int steps = (dx < 0 ? -dx : dx) > (dy < 0 ? -dy : dy) ? (dx < 0 ? -dx : dx) : (dy < 0 ? -dy : dy);
	if (steps == 0) steps = 1;
	for (int i = 0; i <= steps; i++)
		fill_rect(x0 + dx * i / steps - t / 2, y0 + dy * i / steps - t / 2, t, t, color);
}

/* 8x16 glyph resampled to h px tall (char width h/2); bold draws a second
 * pass 1 px right. Returns the x advance. */
static int ascii_w_h(int h, const char *s) { return (int)strlen(s) * (h / 2); }

static int draw_ascii_h(int x, int y, int h, u32 color, const char *s, int bold)
{
	int cw = h / 2;
	for (; *s; s++) {
		unsigned char ch = (unsigned char)*s;
		const unsigned char *g = font8x16 + (ch < 0x20 ? 0 : ch) * 16;
		for (int pass = 0; pass <= (bold ? 1 : 0); pass++)
			for (int dy = 0; dy < h; dy++) {
				unsigned char bits = g[dy * 16 / h];
				int run = -1;
				for (int dx = 0; dx <= cw; dx++) {
					int ink = dx < cw && (bits & (0x80 >> (dx * 8 / cw)));
					if (ink && run < 0) run = dx;
					if (!ink && run >= 0) {
						fill_rect(x + pass + run, y + dy, dx - run, 1, color);
						run = -1;
					}
				}
			}
		x += cw;
	}
	return x;
}

static int cn_w(int size, const char *txt)
{
	const struct ux_glyph *g = ux_cn_find(txt, size);
	return g ? g->w : 0;
}

static int draw_cn(int x, int y, int size, u32 color, const char *txt)
{
	const struct ux_glyph *g = ux_cn_find(txt, size);
	if (!g) return x;
	int stride = (g->w + 7) / 8;
	for (int j = 0; j < g->h; j++) {
		int run = -1;
		for (int i = 0; i <= g->w; i++) {
			int ink = i < g->w && (g->bits[j * stride + i / 8] & (0x80 >> (i % 8)));
			if (ink && run < 0) run = i;
			if (!ink && run >= 0) {
				fill_rect(x + run, y + j, i - run, 1, color);
				run = -1;
			}
		}
	}
	return x + g->w;
}

/* " · " separator at label height: a centred dot with air around it. */
static int draw_sep(int x, int y, int size, u32 color)
{
	fill_disc(x + 8, y + size / 2, 2, color);
	return x + 16;
}

static void draw_arrow(int x, int y, int down, u32 color)
{
	/* 14x25 arrow; the shaft and head positions are fixed so the digits
	 * after it never move when the rate gains a digit. */
	if (down) {
		fill_rect(x + 5, y, 4, 17, color);
		draw_line(x + 1, y + 14, x + 7, y + 23, 4, color);
		draw_line(x + 13, y + 14, x + 7, y + 23, 4, color);
	} else {
		fill_rect(x + 5, y + 8, 4, 17, color);
		draw_line(x + 1, y + 10, x + 7, y + 1, 4, color);
		draw_line(x + 13, y + 10, x + 7, y + 1, 4, color);
	}
}

static void draw_wifi_icon(int cx, int bottom, u32 color)
{
	/* Three arcs over a dot, 35 px wide, bottom-aligned with the bars. */
	int cy = bottom - 3;
	for (int dy = -18; dy <= 0; dy++)
		for (int dx = -18; dx <= 18; dx++) {
			if (dx * dx > 3 * dy * dy) continue;   /* ~120 degree fan */
			int d2 = dx * dx + dy * dy;
			for (int r = 7; r <= 17; r += 5)
				if (d2 <= r * r && d2 > (r - 3) * (r - 3))
					fill_rect(cx + dx, cy + dy, 1, 1, color);
		}
	fill_disc(cx, cy, 3, color);
}

static void draw_signal_bars(int x, int bottom, int bars, int slashed)
{
	static const int heights[4] = { 7, 12, 17, 22 };
	for (int i = 0; i < 4; i++)
		fill_rrect(x + i * 9, bottom - heights[i], 6, heights[i], 2,
			   (!slashed && i < bars) ? UX_TEXT : UX_BAR_OFF);
	if (slashed)
		draw_line(x - 2, bottom - 24, x + 35, bottom + 2, 3, UX_RED);
}

/* Battery outline with the percentage inside it and no fill bar. */
static void draw_battery_box(int right, int y)
{
	int w = 56, h = 28, x = right - 4 - w;
	u32 edge = batt_cap >= 0 && batt_cap <= 15 ? UX_RED : UX_DIM;
	fill_rrect(x, y, w, h, 8, edge);
	fill_rrect(x + 2, y + 2, w - 4, h - 4, 6, UX_BG);
	fill_rect(x + w, y + h / 2 - 6, 4, 12, edge);   /* terminal nub */
	char num[16];
	if (batt_cap >= 0) snprintf(num, sizeof num, "%d", batt_cap);
	else snprintf(num, sizeof num, "--");
	int tw = ascii_w_h(18, num);
	draw_ascii_h(x + (w - tw) / 2, y + (h - 18) / 2, 18,
		     batt_cap >= 0 && batt_cap <= 15 ? UX_RED : UX_TEXT, num, 1);
	if (strcmp(batt_status, "Charging") == 0 || strcmp(batt_status, "Full") == 0) {
		/* bolt at the left inside the box, number stays centred */
		static const char *bolt[16] = {
			"     ## ", "    ##  ", "   ##   ", "  ##    ",
			" ##     ", "########", "     ## ", "    ##  ",
			"   ##   ", "  ##    ", " ##     ", "##      ",
			"#       ", "#       ", "        ", "        ",
		};
		for (int r = 0; r < 14; r++)
			for (int c = 0; c < 8; c++)
				if (bolt[r][c] == '#')
					fill_rect(x + 5 + c, y + 7 + r, 1, 1, UX_GREEN);
	}
}

/* Android-style status bar: time left; 4G/5G + bars + WiFi + battery right.
 * Closed keeps only time + battery; no-internet greys the bars, slashes
 * them red, drops the 4G/5G tag and keeps WiFi (the hotspot is still up). */
static void ux_topbar(enum ux_state st)
{
	char clock_s[16];
	if (mock_hh >= 0) {
		snprintf(clock_s, sizeof clock_s, "%02d:%02d", mock_hh, mock_mm);
	} else {
		ensure_tz();
		time_t t = time(NULL);
		struct tm tmv;
		localtime_r(&t, &tmv);
		snprintf(clock_s, sizeof clock_s, "%02d:%02d", tmv.tm_hour, tmv.tm_min);
	}
	draw_ascii_h(28, 26, 28, UX_TEXT, clock_s, 1);
	draw_battery_box(452, 26);
	if (st == UX_CLOSED) return;
	draw_wifi_icon(348, 54, UX_TEXT);
	if (st == UX_NONET) {
		draw_signal_bars(288, 54, 0, 1);
		return;
	}
	if (sig_rat[0])
		draw_ascii_h(288 - 4 - ascii_w_h(16, sig_rat), 28, 16, UX_TEXT, sig_rat, 1);
	draw_signal_bars(288, 54, sig_bars(), 0);
}

static void ux_bottom_bar(int y)
{
	/* 音量 亮度/选择   电源 菜单/确认, centred as one line. */
	int total = cn_w(20, "音量") + 10 + cn_w(20, "亮度") + 10 + cn_w(20, "选择")
		  + 36 + cn_w(20, "电源") + 10 + cn_w(20, "菜单") + 10 + cn_w(20, "确认");
	int x = (fb_w - total) / 2;
	x = draw_cn(x, y, 20, UX_DIM, "音量") + 10;
	x = draw_cn(x, y, 20, UX_DIM, "亮度");
	x = draw_ascii_h(x, y + 2, 20, UX_DIM, "/", 0);
	x = draw_cn(x, y, 20, UX_DIM, "选择") + 36;
	x = draw_cn(x, y, 20, UX_DIM, "电源") + 10;
	x = draw_cn(x, y, 20, UX_DIM, "菜单");
	x = draw_ascii_h(x, y + 2, 20, UX_DIM, "/", 0);
	draw_cn(x, y, 20, UX_DIM, "确认");
}

static void portrait_page(void)
{
	enum ux_state st = ux_current_state();
	char line[128];
	fill_rect(0, 0, fb_w, fb_h, UX_BG);
	ux_topbar(st);

	/* Eyebrow: the one line that names the state. */
	if (st == UX_NORMAL) {
		draw_cn(28, 82, 20, UX_GREEN, "移动热点");
	} else if (st == UX_NONET) {
		int x = draw_cn(28, 82, 20, UX_RED, "无互联网");
		x = draw_sep(x, 82, 20, UX_RED);
		draw_cn(x, 82, 20, UX_RED, "正在自动恢复");
	} else {
		fill_disc(35, 92, 7, UX_AMBER);
		draw_cn(52, 82, 20, UX_AMBER, "网络关闭");
	}

	/* SSID, truncated to the content width on a UTF-8 boundary. */
	{
		char name[64];
		snprintf(name, sizeof name, "%s", ssid);
		while (ascii_w_h(40, name) > 424 && name[0]) {
			size_t l = strlen(name) - 1;
			while (l > 0 && (name[l] & 0xc0) == 0x80) l--;
			name[l] = 0;
		}
		draw_ascii_h(28, 110, 40, UX_TEXT, name, 1);
	}

	/* Channel row + connection pill on the same baseline band. */
	{
		int x = 28, y = 166;
		if (wifi_band[0]) {
			x = draw_ascii_h(x, y + 2, 20, UX_DIM, wifi_band, 0);
			x = draw_sep(x, y, 20, UX_DIM);
		}
		x = draw_cn(x, y, 20, UX_DIM, "信道");
		x = draw_ascii_h(x, y + 2, 20, UX_DIM, wifi_ch, 0);
		if (wifi_width[0]) {
			x = draw_sep(x, y, 20, UX_DIM);
			draw_ascii_h(x, y + 2, 20, UX_DIM, wifi_width, 0);
		}
		int pill_h = 36, pill_y = 158;
		if (st == UX_CLOSED) {
			int tw = cn_w(20, "热点已关闭");
			int pw = tw + 28;
			fill_rrect(452 - pw, pill_y, pw, pill_h, 18, UX_PILL_GR);
			draw_cn(452 - pw + 14, pill_y + 8, 20, UX_DIM, "热点已关闭");
		} else {
			snprintf(line, sizeof line, "%d", wifi_clients);
			int tw = 12 + 6 + ascii_w_h(20, line) + cn_w(20, "台已连接");
			int pw = tw + 28;
			fill_rrect(452 - pw, pill_y, pw, pill_h, 18, UX_PILL_BG);
			int px = 452 - pw + 14;
			fill_disc(px + 6, pill_y + pill_h / 2, 6, UX_GREEN);
			px += 18;
			px = draw_ascii_h(px, pill_y + 10, 20, UX_GREEN, line, 1);
			draw_cn(px, pill_y + 8, 20, UX_GREEN, "台已连接");
		}
	}

	/* QR card: join code centred, caption under it. */
	fill_rrect(28, 212, 424, 300, 16, UX_CARD);
	{
		unsigned char qrm[41 * 41];
		int qr_n = qr_encode_wifi(qrm);
		if (qr_n < 0) {
			snprintf(line, sizeof line, "http://%s/", lan_ip);
			qr_n = qr_encode(line, qrm);
		}
		if (qr_n > 0) {
			int scale = 230 / (qr_n + 4);
			if (scale < 1) scale = 1;
			int plate = (qr_n + 4) * scale;
			draw_qr((fb_w - plate) / 2, 230, scale, qrm, qr_n);
			const char *cap = st == UX_CLOSED ? "WiFi已关闭" : "扫码连接热点";
			draw_cn((fb_w - cn_w(20, cap)) / 2, 230 + plate + 14, 20, UX_DIM, cap);
		}
	}

	/* Four-cell data grid. Arrows sit at fixed x; digits grow rightwards.
	 * Traffic units live in the label row, values are bare 2-decimal GB. */
	fill_rrect(28, 528, 424, 184, 16, UX_CARD);
	fill_rect(239, 544, 1, 152, UX_DIV);
	fill_rect(44, 617, 392, 1, UX_DIV);
	{
		int lx = 48, rx = 260;
		int x = draw_cn(lx, 542, 20, UX_DIM, "下载");
		x = draw_ascii_h(x + 4, 544, 20, UX_DIM, "/", 0) + 4;
		x = draw_cn(x, 542, 20, UX_DIM, "上传");
		x = draw_sep(x, 542, 20, UX_DIM);
		draw_ascii_h(x, 544, 20, UX_DIM, "Mbps", 0);
		draw_cn(rx, 542, 20, UX_DIM, "运行时长");
		x = draw_cn(lx, 630, 20, UX_DIM, "今日流量");
		x = draw_sep(x, 630, 20, UX_DIM);
		draw_ascii_h(x, 632, 20, UX_DIM, "GB", 0);
		x = draw_cn(rx, 630, 20, UX_DIM, "本月流量");
		x = draw_sep(x, 630, 20, UX_DIM);
		draw_ascii_h(x, 632, 20, UX_DIM, "GB", 0);

		int down = st == UX_CLOSED ? 0 : rate_down_mbps;
		int up = st == UX_CLOSED ? 0 : rate_up_mbps;
		if (down > 999) down = 999;
		if (up > 999) up = 999;
		draw_arrow(lx, 577, 1, UX_TEXT);
		snprintf(line, sizeof line, "%d", down);
		draw_ascii_h(lx + 24, 572, 34, UX_TEXT, line, 0);
		draw_arrow(lx + 102, 577, 0, UX_TEXT);
		snprintf(line, sizeof line, "%d", up);
		draw_ascii_h(lx + 126, 572, 34, UX_TEXT, line, 0);

		snprintf(line, sizeof line, "%02lldh%02lldm",
			 sys_uptime / 3600, (sys_uptime / 60) % 60);
		draw_ascii_h(rx, 572, 34, UX_TEXT, line, 0);
		snprintf(line, sizeof line, "%.2f", traffic_today_gb);
		draw_ascii_h(lx, 660, 34, UX_TEXT, line, 0);
		snprintf(line, sizeof line, "%.2f", traffic_month_gb);
		draw_ascii_h(rx, 660, 34, UX_TEXT, line, 0);
	}

	/* Management address (the real lan_ip), then the key hints. */
	{
		int total = cn_w(20, "管理页面") + 12 + ascii_w_h(20, lan_ip);
		int x = (fb_w - total) / 2;
		x = draw_cn(x, 732, 20, UX_DIM, "管理页面") + 12;
		draw_ascii_h(x, 734, 20, UX_DIM, lan_ip, 0);
	}
	ux_bottom_bar(792);
}

static void menu_page_portrait(void)
{
	fill_rect(0, 0, fb_w, fb_h, UX_BG);
	ux_topbar(ux_current_state());
	int x = draw_cn(28, 96, 40, UX_TEXT, "电源");
	draw_cn(x, 96, 40, UX_TEXT, "菜单");
	x = draw_ascii_h(28, 152, 20, UX_DIM, "15", 0);
	draw_cn(x, 150, 20, UX_DIM, "秒后自动取消");

	int y = 200;
	for (int i = 0; i < MENU_N; i++) {
		int h = i == 0 ? 104 : 84;
		int sel = i == menu_sel;
		u32 fg = sel ? UX_BG : UX_TEXT;
		u32 dim = sel ? 0x00454e59u : UX_DIM;
		fill_rrect(28, y, 424, h, 16, sel ? UX_TEXT : UX_CARD);
		if (sel) fill_disc(408, y + h / 2, 8, UX_GREEN);
		if (i == 0) {
			draw_cn(56, y + 20, 28, fg, net_closed() ? "开启网络" : "关闭网络");
			int sx = draw_cn(56, y + 62, 20, dim, "极致省电");
			sx = draw_sep(sx, y + 62, 20, dim);
			draw_cn(sx, y + 62, 20, dim, "关移动信号与WiFi");
		} else if (i == 1) {
			draw_cn(56, y + (h - 28) / 2, 28, fg, "关机");
		} else if (i == 2 || i == 3) {
			int tx = draw_cn(56, y + (h - 28) / 2, 28, fg, "重启") + 10;
			draw_ascii_h(tx, y + (h - 28) / 2 + 2, 28, fg,
				     i == 2 ? "OpenWrt" : "Android", 1);
		} else {
			draw_cn(56, y + (h - 28) / 2, 28, fg, "取消");
		}
		y += h + 16;
	}
	if (menu_busy)
		draw_ascii_h((fb_w - ascii_w_h(20, "working...")) / 2, y + 8, 20, UX_AMBER, "working...", 0);
	ux_bottom_bar(792);
}

static void render(void)
{
	if (!flip_drain(100)) return;   /* flip still in flight: fb is its target, do not draw */
	fill_rect(0, 0, fb_w, fb_h, FB_BG);
	int sc = (int)px_scale;
	int row_h = 16 * sc + 4 * sc;
	char line[256], url[64];

	/* Portrait (the internal 480x854 panel) is the v26 page above; what
	 * follows is the landscape status page, unchanged. */
	int portrait = fb_h > fb_w + fb_w / 5;

	if (portrait) {
		if (menu_on) menu_page_portrait();
		else portrait_page();
		present();
		return;
	}
	if (menu_on) { menu_page(sc, portrait); present(); return; }

	/* --- header --- */
	fill_rect(0, 0, fb_w, 20 * sc, FB_PANEL);
	draw_text(8, 4 * sc, sc, FB_ACCENT, "changxing60");
	{
		static char rel[48] = "";
		if (!rel[0]) {
			snprintf(rel, sizeof rel, "OpenWrt");
			char rb[256];
			if (read_file_all("/etc/openwrt_release", rb, sizeof rb) > 0) {
				char *p = strstr(rb, "DISTRIB_RELEASE='");
				if (p) {
					p += 17;
					char *e2 = strchr(p, '\'');
					if (e2 && e2 > p && e2 - p < 32)
						snprintf(rel, sizeof rel, "OpenWrt %.*s", (int)(e2 - p), p);
				}
			}
		}
		snprintf(line, sizeof line, "%s", rel);
	}
	draw_text(fb_w - 8 - text_w(sc, line), 4 * sc, sc, FB_DIM, line);

	/* --- QR join code (landscape): bottom-right corner, rows stop short of it --- */
	snprintf(url, sizeof url, "http://%s/", lan_ip);
	unsigned char qrm[41 * 41];
	int qr_n = qr_encode_wifi(qrm);
	if (qr_n < 0) {
		/* SSID plus key past what versions 1-5 hold. The URL always fits (version 2), so fall back
		 * to it rather than drawing nothing; the footer spells the URL out either way. */
		qr_n = qr_encode(url, qrm);
	}
	int qr_scale = fb_w >= 1200 ? 6 : 5;
	int qr_px = qr_n * qr_scale + 4 * qr_scale;
	int qr_x = fb_w - 8 - qr_px;
	int qr_y = fb_h - 20 * sc - 8 - qr_px;
	if (qr_n > 0)
		draw_qr(qr_x, qr_y, qr_scale, qrm, qr_n);
	else
		draw_text(qr_x, qr_y, qr_scale, FB_WARN, "qr: ssid+key too long");
	int limit = qr_x - 16;

	/* --- rows --- */
	int y = 26 * sc;
	char rx[32], tx[32];
	human_bytes(wan_rx, rx, sizeof rx);
	human_bytes(wan_tx, tx, sizeof tx);

	u32 wan_ok = (strcmp(wan_state, "up") == 0 || strcmp(wan_state, "unknown") == 0) ? FB_OK : FB_BAD;

	char load[64] = "-";
	FILE *f = fopen("/proc/loadavg", "r");
	if (f) {
		/* only the 1-minute average: the 5- and 15-minute figures are noise at this size */
		char buf[128];
		if (fgets(buf, sizeof buf, f) && sscanf(buf, "%15s", load) != 1)
			snprintf(load, sizeof load, "-");
		fclose(f);
	}

	snprintf(line, sizeof line, "%s %s  %s/%s", wan_if, wan_state, wan_ip, wan_mask);
	status_line(y, "WAN", line, wan_ok, limit);
	y += row_h;
	snprintf(line, sizeof line, "rx %s  tx %s", rx, tx);
	status_line(y, "", line, FB_DIM, limit);
	y += row_h;

	snprintf(line, sizeof line, "%s  ch%s  %d client%s", ssid, wifi_ch, wifi_clients,
		 wifi_clients == 1 ? "" : "s");
	status_line(y, "WiFi AP", line, wifi_clients > 0 ? FB_OK : FB_WARN, limit);
	y += row_h;
	snprintf(line, sizeof line, "%s  wpa2%s", wifi_addr,
		 psk[0] && strcmp(psk, "-") ? " psk" : " open");
	status_line(y, "", line, FB_DIM, limit);
	y += row_h;
	for (int i = 0; i < sta_n && i < 2; i++) {
		if (sta[i].signal < 0)
			snprintf(line, sizeof line, "%.17s  %d dBm", sta[i].mac, sta[i].signal);
		else
			snprintf(line, sizeof line, "%.17s", sta[i].mac);
		status_line(y, i == 0 ? "clients" : "", line, FB_TEXT, limit);
		y += row_h;
	}

	snprintf(line, sizeof line, "load %s  up %lldh%02lldm  %d.%dC", load, sys_uptime / 3600,
		 (sys_uptime / 60) % 60, temp_max / 1000, (temp_max % 1000) / 100);
	status_line(y, "System", line, temp_max > 80000 ? FB_BAD : FB_TEXT, limit);
	y += row_h;

	snprintf(line, sizeof line, "ram %d/%d MB  swap %d MB",
		 (mem_total_kb - mem_avail_kb) / 1024, mem_total_kb / 1024, zram_kb / 1024);
	status_line(y, "Resources", line, FB_TEXT, limit);
	y += row_h;

	battery_line(line, sizeof line);
	u32 bcol = batt_cap < 0 ? FB_DIM : (batt_cap <= 15 ? FB_BAD : (batt_cap <= 30 ? FB_WARN : FB_OK));
	status_line(y, "Battery", line, bcol, limit);
	draw_batt_bar(y, sc, limit, batt_cap, line);

	/* --- footer: LuCI URL --- */
	fill_rect(0, fb_h - 20 * sc, fb_w, 20 * sc, FB_PANEL);
	snprintf(line, sizeof line, "LuCI %s", url);
	draw_text(8, fb_h - 16 * sc, sc, FB_TEXT, line);

	/* The frame is complete in the off-screen buffer; hand it to the panel in one step. No-op
	 * for --dump (no DRM) and for --shot (the caller reads the buffer back right after). */
	present();
}

/* ---------- input ---------- */
/* Every event device, not just event0. The panel keys are on gpio-keys, which is event0 today,
 * but nothing guarantees that ordering across boots or once the touch controller is enabled --
 * and a power key that quietly stops working because the device moved is the worst failure mode
 * this program has. Opening them all costs nothing: non-key events are ignored.
 *
 * Devices are not only opened at startup, because a device that appears a moment after we
 * start would otherwise be missed forever. That is not hypothetical: it is exactly what
 * happens to the synthetic key injector (keyinject), whose uinput device only exists once
 * it has been started. An inotify watch on /dev/input reports it; periodic re-scans are
 * only the fallback for a dead watch, a dropped device, or a node that failed to open. */
#define MAX_IN 32
static int in_fd[MAX_IN];
static int in_ev[MAX_IN];                /* the event<N> each in_fd[] came from, so it can be dropped */
static int in_n = 0;
static unsigned in_mask = 0;             /* bit i set = /dev/input/event<i> is open (i < 32) */
static int in_watch_fd = -1;             /* inotify on /dev/input: a device appearing while the
					  * panel is dark wakes select() at once -- with the
					  * watch armed the dark select() has no timeout, so
					  * this is what keeps a new device's first presses
					  * from being lost on a device nobody reads */
static unsigned in_skip_mask = 0;        /* event<N> opened but has none of our keys: not drained */
static int in_rescan_needed = 0;         /* a device was dropped (EOF/ENODEV): re-scan at once,
					  * its node may still exist with no inotify event */
static int in_open_failed = 0;           /* a listed event node failed to open on the last
					  * scan: cap the select timeout at 1 s and re-scan
					  * then. A permanently unopenable node must not pin
					  * that 1 s wakeup for ever: after 60 failed scans
					  * the retry backs off to the dark fallback tick. */

/* input_drop: forget a device that has gone away. A node removed and made again -- the synthetic
 * key injector (keyinject) does exactly that, and so does any driver that rebinds -- comes back as
 * the same /dev/input/eventN, and in_mask would have kept us from ever opening it again: the slot
 * held a dead fd, the presses went to a device nobody was reading, and the keys went dead for the
 * rest of the run with nothing in the log to say why. */
static void input_drop(int i)
{
	/* A press whose release died with the device must not look held
	 * for ever (10 Hz dark wakeups). Keep pwr_long_fired: a release
	 * that somehow still arrives confirms nothing. */
	pwr_down_ms = 0;
	close(in_fd[i]);
	in_mask &= ~(1u << in_ev[i]);
	for (int j = i + 1; j < in_n; j++) {
		in_fd[j - 1] = in_fd[j];
		in_ev[j - 1] = in_ev[j];
	}
	in_n--;
	in_rescan_needed = 1;
}

/* Opens every event device not open yet; returns how many were added.
 * Scans /dev/input rather than probing event0..7: with touch, uinput and
 * gpio-keys the key device can sit past event7, and probing only 0..7
 * silently lost it. */
static int input_scan(void)
{
	char p[40];
	int added = 0, failed = 0;
	int nums[MAX_IN], nnums = 0;
	DIR *d = opendir("/dev/input");
	if (d) {
		struct dirent *e;
		while ((e = readdir(d))) {
			if (strncmp(e->d_name, "event", 5) != 0) continue;
			char *end = NULL;
			long v = strtol(e->d_name + 5, &end, 10);
			if (!end || *end || v < 0 || v >= 32) continue;
			int i = 0;
			while (i < nnums && nums[i] < v) i++;
			if (nnums < MAX_IN) {
				memmove(nums + i + 1, nums + i, (nnums - i) * sizeof nums[0]);
				nums[i] = (int)v;
				nnums++;
			}
		}
		closedir(d);
	} else {
		for (int i = 0; i < 8; i++) nums[nnums++] = i;
	}
	for (int k = 0; k < nnums && in_n < MAX_IN; k++) {
		int i = nums[k];
		if (in_mask & (1u << i)) continue;
		if (in_skip_mask & (1u << i)) continue;
		snprintf(p, sizeof p, "/dev/input/event%d", i);
		int fd = open(p, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
		if (fd < 0) {
			/* Only a node the directory listing just showed counts:
			 * the no-listing fallback probes event0..7 blind, and
			 * absent nodes there would pin the 1 s retry for ever. */
			if (d) failed = 1;
			continue;
		}
		/* Capability filter: only devices that can send our keys
		 * are drained. Touch/accel/etc. streams otherwise wake
		 * select() continuously for events we throw away.
		 * keyinject's uinput device declares its key bit
		 * (UI_SET_KEYBIT) and gpio-keys declares all three, so
		 * both pass. An ioctl failure fails open: losing the
		 * power key is worse than draining a noisy device. */
		unsigned long keybits[(KEY_MAX + 8 * sizeof(long)) / (8 * sizeof(long))];
		memset(keybits, 0, sizeof keybits);
		if (ioctl(fd, EVIOCGBIT(EV_KEY, sizeof keybits), keybits) >= 0) {
			int ours = 0;
			const int codes[3] = { KEY_POWER, KEY_VOLUMEUP, KEY_VOLUMEDOWN };
			for (int c = 0; c < 3; c++)
				ours |= (keybits[codes[c] / (8 * sizeof(long))] >>
					 (codes[c] % (8 * sizeof(long)))) & 1ul;
			if (!ours) {
				close(fd);
				in_skip_mask |= 1u << i;
				continue;
			}
		}
		/* Event timestamps on the monotonic clock, so a press queued
		 * behind seconds of sync data commands is timed from when
		 * it happened, not from when we got to it. Best effort:
		 * handle_key_at() sanity-clamps whatever arrives. */
		int clk = CLOCK_MONOTONIC;
		ioctl(fd, EVIOCSCLOCKID, &clk);
		in_fd[in_n] = fd;
		in_ev[in_n] = i;
		in_n++;
		in_mask |= 1u << i;
		added++;
	}
	static int fail_streak = 0;
	fail_streak = failed ? fail_streak + 1 : 0;
	in_open_failed = failed && fail_streak < 60;
	return added;
}

/* (Re-)arm the /dev/input watch. The kernel drops the watch when the
 * directory is deleted or its filesystem unmounted (devtmpfs remount,
 * mdev rescan): IN_IGNORED/IN_DELETE_SELF say so, and without re-adding
 * the watch a device appearing later is only found by the periodic
 * re-scan -- up to 10 s late while dark, first presses lost. Returns 0
 * when armed; on failure in_watch_fd is -1 and the scan tick retries. */
static int input_watch_arm(void)
{
	if (in_watch_fd < 0)
		in_watch_fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
	if (in_watch_fd < 0) return -1;
	/* ATTRIB: a node that failed to open (permissions not yet fixed by
	 * ueventd-perms) becomes openable on chmod/chown, with no CREATE.
	 * MOVED_TO: a node renamed into place. Both must wake the scan now
	 * that there is no periodic re-scan while the watch is armed. */
	if (inotify_add_watch(in_watch_fd, "/dev/input",
			      IN_CREATE | IN_DELETE | IN_DELETE_SELF | IN_MOVE_SELF |
			      IN_ATTRIB | IN_MOVED_TO | IN_MOVED_FROM) < 0) {
		close(in_watch_fd);
		in_watch_fd = -1;        /* fall back to the periodic re-scan alone */
		return -1;
	}
	return 0;
}

/* ev_ms is the event's own monotonic timestamp (0 = unknown): a hold
 * queued behind slow sync commands must still read as a hold, not as
 * the short press it looks like when press+release are drained back to
 * back. Idle/menu deadlines run from processing time (now), not ev_ms. */
static void handle_key_at(__u16 code, __s32 value, long ev_ms)
{
	long now = mono_ms();
	if (ev_ms <= 0 || ev_ms > now || now - ev_ms > 3600000) ev_ms = now;
	if (code == KEY_POWER) {
		if (value == 1) {               /* press: act on release, so a hold can open the menu */
			pwr_down_ms = ev_ms;
			pwr_long_fired = 0;
			bl_idle_seen = now / 1000;
			return;
		}
		if (value != 0) return;         /* autorepeat */
		long held = pwr_down_ms ? ev_ms - pwr_down_ms : 0;
		if (held < 0) held = 0;
		pwr_down_ms = 0;
		if (pwr_long_fired) return;     /* the hold opened the menu; this release confirms nothing */
		if (menu_on) {
			/* menu_exec() itself guards in-flight actions;
			 * Cancel must stay reachable while busy (a 200 s
			 * power-off wait must not trap the user in the menu). */
			menu_exec();
			return;
		}
		if (held >= MENU_HOLD_MS) return;   /* menu_tick should have fired; never blank on a hold */
		/* Short press: wake if dark, blank if lit, keeping the brightness step either way. */
		if (bl_idle_dark || !screen_on) {
			bl_idle_dark = 0;
			screen_on = 1;
			if (bl_levels[bl_index] == 0) { bl_index = 0; backlight_save(); }
			backlight_apply();
		} else {
			bl_idle_dark = 1;
			backlight_write_pct(0);
			fprintf(stderr, "changxing60-screen: power key, backlight off (step %d%% kept)\n",
				bl_levels[bl_index]);
		}
		return;
	}
	if (value != 1) return;                 /* volume: press only */
	bl_idle_seen = now / 1000;

	if (menu_on) {
		if (code == KEY_VOLUMEUP) menu_sel = (menu_sel + MENU_N - 1) % MENU_N;
		else if (code == KEY_VOLUMEDOWN) menu_sel = (menu_sel + 1) % MENU_N;
		else return;
		if (!menu_busy) menu_until_ms = now + MENU_TIMEOUT_MS;
		return;
	}


	if (bl_idle_dark || !screen_on) {
		/* Dark: volume keys are ignored so a pocket press cannot light the panel. */
		return;
	}
	if (code == KEY_VOLUMEUP) {
		if (bl_index > 0) bl_index--;
		backlight_apply();
		backlight_save();
	} else if (code == KEY_VOLUMEDOWN) {
		if (bl_index < BL_N - 1) bl_index++;
		backlight_apply();
		backlight_save();
	}
}

static void handle_key(__u16 code, __s32 value) __attribute__((unused));
static void handle_key(__u16 code, __s32 value) { handle_key_at(code, value, 0); }

/* ---------- offline frame dump (--dump FILE, used to check the layout without a panel) ---------- */
static void mock_data(void)
{
	snprintf(ssid, sizeof ssid, "CHANGXING60-F7BA");
	snprintf(psk, sizeof psk, "example-not-a-real-key");   /* nothing here is real: --dump is a preview */
	snprintf(wifi_addr, sizeof wifi_addr, "40:45:da:12:d0:fd");
	snprintf(wifi_ch, sizeof wifi_ch, "36");
	snprintf(wifi_band, sizeof wifi_band, "5GHz");
	snprintf(wifi_width, sizeof wifi_width, "40MHz");
	snprintf(wan_if, sizeof wan_if, "sipa_eth0");
	snprintf(wan_ip, sizeof wan_ip, "10.44.128.77");
	snprintf(wan_mask, sizeof wan_mask, "30");
	snprintf(wan_state, sizeof wan_state, "up");
	snprintf(lan_ip, sizeof lan_ip, "192.168.77.1");
	wan_rx = 128ull * 1024 * 1024;
	wan_tx = 9ull * 1024 * 1024;
	sys_uptime = 6 * 3600 + 5 * 60;
	mem_total_kb = 5 * 1024 * 1024 + 512 * 1024;
	mem_avail_kb = 4 * 1024 * 1024 + 100 * 1024;
	zram_kb = 2 * 1024 * 1024;
	temp_max = 42300;
	batt_cap = 73;
	batt_volt = 4102;
	snprintf(batt_status, sizeof batt_status, "Discharging");
	wifi_clients = 3;
	sta_n = 3;
	rate_down_mbps = 12;
	rate_up_mbps = 8;
	traffic_today_gb = 2.40;
	traffic_month_gb = 36.80;
	snprintf(sig_rat, sizeof sig_rat, "4G");
	sig_rsrp = -75;
	sig_valid = 1;
	mock_hh = 14;
	mock_mm = 40;
	snprintf(sta[0].mac, sizeof sta[0].mac, "a4:5e:60:11:22:33");
	sta[0].signal = -47;
	snprintf(sta[1].mac, sizeof sta[1].mac, "8c:53:c3:aa:bb:cc");
	sta[1].signal = -68;
	snprintf(sta[2].mac, sizeof sta[2].mac, "3c:22:fb:dd:ee:ff");
	sta[2].signal = -71;
}

static int dump_ppm(const char *path)
{
	FILE *f = fopen(path, "wb");
	if (!f) { fprintf(stderr, "changxing60-screen: %s: %s\n", path, strerror(errno)); return -1; }
	fprintf(f, "P6\n%d %d\n255\n", fb_w, fb_h);
	for (int y = 0; y < fb_h; y++)
		for (int x = 0; x < fb_w; x++) {
			u32 p = fb[(size_t)y * (fb_pitch / 4) + x];
			unsigned char rgb[3] = { (unsigned char)(p >> 16), (unsigned char)(p >> 8), (unsigned char)p };
			fwrite(rgb, 1, 3, f);
		}
	fclose(f);
	fprintf(stderr, "changxing60-screen: wrote %s (%dx%d)\n", path, fb_w, fb_h);
	return 0;
}

int main(int argc, char **argv)
{
	int once = (argc > 1 && strcmp(argv[1], "--once") == 0);
	if (argc > 1 && !once && strcmp(argv[1], "--shot") != 0 &&
	    strcmp(argv[1], "--dump") != 0) {
		fprintf(stderr, "usage: changxing60-screen [--once|--shot FILE|--dump FILE [portrait] [menu] [nonet] [closed]]\n");
		return 2;
	}
	if ((once && argc != 2) || (argc > 1 && strcmp(argv[1], "--shot") == 0 && argc != 3) ||
	    (argc > 1 && strcmp(argv[1], "--dump") == 0 && argc < 3)) {
		fprintf(stderr, "usage: changxing60-screen [--once|--shot FILE|--dump FILE [portrait] [menu] [nonet] [closed]]\n");
		return 2;
	}
	/* --shot FILE: one modeset + one render, then write the scanout buffer out as a PPM. Same
	 * path as --once but it hands back what the panel is actually being fed, so the layout can
	 * be checked from the host (over ssh) instead of by looking at the device. */
	const char *shot = (argc > 2 && strcmp(argv[1], "--shot") == 0) ? argv[2] : NULL;
	/* sigaction without SA_RESTART: while dark select() has no timeout
	 * (see the main loop), so SIGTERM must interrupt it, not restart it. */
	struct sigaction sa = { .sa_handler = on_signal };
	sigemptyset(&sa.sa_mask);
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);
	signal(SIGPIPE, SIG_IGN);
	/* No SIGCHLD=SIG_IGN: run_cmd_t() needs waitpid() for the real exit status. */

	if (argc > 2 && strcmp(argv[1], "--dump") == 0) {
		/* No DRM, no panel: build a frame in ordinary memory from a representative sample of
		 * data so the layout can be eyeballed (and checked in CI) on any machine.
		 * `--dump FILE portrait` selects the panel's own orientation: the two branches below lay
		 * out differently, and the wrong one is otherwise only ever seen on the real device. */
		/* Flags after the file name, in any order: `portrait` selects the panel's own
		 * orientation, `menu` previews the power menu, `nonet` the no-internet
		 * state and `closed` the network-closed state. */
		int want_portrait = 0, want_menu = 0, want_nonet = 0, want_closed = 0;
		for (int i = 3; i < argc; i++) {
			if (!strcmp(argv[i], "portrait")) want_portrait = 1;
			else if (!strcmp(argv[i], "menu")) want_menu = 1;
			else if (!strcmp(argv[i], "nonet")) want_nonet = 1;
			else if (!strcmp(argv[i], "closed")) want_closed = 1;
			else {
				fprintf(stderr, "usage: changxing60-screen [--once|--shot FILE|--dump FILE [portrait] [menu] [nonet] [closed]]\n");
				return 2;
			}
		}
		fb_w = want_portrait ? 480 : 854;
		fb_h = want_portrait ? 854 : 480;
		fb_pitch = fb_w * 4;
		fb_size = (size_t)fb_pitch * fb_h;
		px_scale = 2;
		if (fb_h > fb_w + fb_w / 5) LABEL_COLS = 10;   /* same rule as drm_init */
		fb = calloc(1, fb_size);
		if (!fb) return 1;
		mock_data();
		if (want_nonet) snprintf(wan_state, sizeof wan_state, "down");
		if (want_closed) ux_force_closed = 1;
		if (want_menu) { menu_on = 1; menu_sel = 0; }
		render();
		return dump_ppm(argv[2]) == 0 ? 0 : 1;
	}

	if (shot) present_enabled = 0;   /* --shot dumps the drawn buffer; --once must present it */

	/* Started (or respawned) while the network is closed: stay dark.
	 * The marker is the state; lighting the panel here would undo the
	 * close's immediate blank on every screen restart. A power press
	 * still wakes it to look (handle_key), and the edge tracker in the
	 * main loop starts from closed so that wake is not re-blanked. */
	if (!once && !shot && net_closed()) {
		closed_seen = 1;
		screen_on = 0;
		bl_idle_dark = 1;
	}

	if (drm_init() < 0) return 1;
	/* Idle config and the saved step are read unconditionally: gating
	 * them on the first backlight discovery meant a late-registering
	 * backlight also lost the idle blank for the whole run. Writes
	 * re-discover (backlight_write_pct) until one lands. */
	bl_discovery_armed = 1;
	backlight_load();       /* the step the last boot was left at, if it was ever set */
	idle_config();
	if (backlight_find() == 0)
		backlight_apply();

	input_watch_arm();
	if (input_scan() == 0)
		fprintf(stderr, "changxing60-screen: no /dev/input/event*: %s (keys disabled)\n",
			strerror(errno));
	else
		fprintf(stderr, "changxing60-screen: %d input device(s)\n", in_n);

	read_cmdline_wan();
	read_wifi_config();
	read_system();
	read_wan();
	read_wifi();
	read_counters();
	update_rates();   /* first frame: rate 0, prev counters armed */
	read_traffic();
	(void)!write(1, "\n", 1);  /* flush line-buffered logs when attached to a terminal */
	render();
	if (shot) return dump_ppm(shot) == 0 ? 0 : 1;
	if (once) { flip_drain(1000); return 0; }   /* do not abandon a pending flip */

	long vol_last_ms[2] = { 0, 0 };   /* per-key debounce: VOLUP, VOLDOWN */
	int wake_refresh = 0;   /* first lit tick after dark: re-read WiFi at once */
	while (!stop_flag) {
		fd_set rfds;
		/* Dark with the inotify watch armed: no timeout at all. Keys and
		 * /dev/input changes wake select() at once, SIGTERM interrupts it
		 * (no SA_RESTART), and nothing is acquired or repainted while
		 * dark -- so there is no periodic wakeup left to pace. The 10 s
		 * fallback only covers a dead watch (in_watch_fd < 0), where the
		 * periodic re-scan below is the only way a new key device is
		 * found. Lit keeps 2 s (repaint/menu pacing). */
		struct timeval tv;
		struct timeval *tvp = &tv;
		if (pwr_down_ms && !pwr_long_fired) tv = (struct timeval){ 0, 100000 };
		else if (menu_on) tv = (struct timeval){ 0, 250000 };   /* menu timeout/1 s repaint pacing */
		else if (in_open_failed) tv = (struct timeval){ 1, 0 };
		else if (panel_dark() && in_watch_fd >= 0) tvp = NULL;
		else tv = panel_dark() ? (struct timeval){ 10, 0 } : (struct timeval){ 2, 0 };
		FD_ZERO(&rfds);
		int maxfd = -1;
		for (int i = 0; i < in_n; i++) {
			FD_SET(in_fd[i], &rfds);
			if (in_fd[i] > maxfd) maxfd = in_fd[i];
		}
		if (in_watch_fd >= 0) {
			FD_SET(in_watch_fd, &rfds);
			if (in_watch_fd > maxfd) maxfd = in_watch_fd;
		}
		int r = select(maxfd + 1, &rfds, NULL, NULL, tvp);
		if (r < 0 && errno != EINTR) break;
		int was_dark = panel_dark();
		closed_edge_tick();   /* before input: see closed_edge_tick() */
		if (r > 0 && in_watch_fd >= 0 && FD_ISSET(in_watch_fd, &rfds)) {
			char drain[512];
			ssize_t got;
			int watch_lost = 0;
			while ((got = read(in_watch_fd, drain, sizeof drain)) > 0) {
				for (ssize_t off = 0; off + (ssize_t)sizeof(struct inotify_event) <= got; ) {
					struct inotify_event *ev = (struct inotify_event *)(drain + off);
					if (ev->mask & (IN_IGNORED | IN_DELETE_SELF | IN_MOVE_SELF))
						watch_lost = 1;
					off += (ssize_t)sizeof(struct inotify_event) + ev->len;
				}
			}
			/* A node may have been replaced by a different device
			 * (touch out, keyinject in on the same event<N>):
			 * re-check capability-filtered nodes once per
			 * /dev/input change instead of skipping for ever. */
			in_skip_mask = 0;
			if (watch_lost && input_watch_arm() == 0)
				fprintf(stderr, "changxing60-screen: /dev/input watch re-armed\n");
			if (input_scan())
				fprintf(stderr, "changxing60-screen: %d input device(s)\n", in_n);
		}
		for (int i = 0; r > 0 && i < in_n; i++) {
			if (!FD_ISSET(in_fd[i], &rfds)) continue;
			struct input_event ev;
			ssize_t got = 0;
			/* Cap per tick: a touch stream refills the queue as
			 * fast as it drains, and an unbounded drain starved
			 * the repaint (and spun this loop). */
			for (int budget = 64; budget > 0 &&
			     (got = read(in_fd[i], &ev, sizeof ev)) == (ssize_t)sizeof ev; budget--) {
				if (ev.type == EV_KEY && ev.value <= 1 &&
				    (ev.code == KEY_POWER || ev.code == KEY_VOLUMEUP ||
				     ev.code == KEY_VOLUMEDOWN)) {
					/* Volume presses debounced per key (a shared
					 * window let a volume press swallow the power
					 * press right after it); power is exempt and
					 * releases always pass -- power acts on
					 * release, and a swallowed release would
					 * leave it looking held for ever. Timing
					 * from the event timestamp, not drain time. */
					long ev_ms = (long)ev.time.tv_sec * 1000 +
						     ev.time.tv_usec / 1000;
					if (ev.value == 0 || ev.code == KEY_POWER)
						handle_key_at(ev.code, ev.value, ev_ms);
					else {
						int vi = ev.code == KEY_VOLUMEUP ? 0 : 1;
						if (ev_ms - vol_last_ms[vi] >= 150) {
							vol_last_ms[vi] = ev_ms;
							handle_key_at(ev.code, ev.value, ev_ms);
						}
					}
				}
			}
			/* ENODEV is a device that has been removed (a driver unbound, the injector gone).
			 * Forget it here so the scan below can open it again if it comes back. */
			/* EOF (got == 0) too: select() reports it readable
			 * for ever and the loop spun at full CPU. */
			if (got == 0 || (got < 0 && errno != EAGAIN && errno != EINTR)) {
				input_drop(i);
				i--;
			}
		}
		/* Re-scan only when it can find something the inotify watch
		 * cannot: a dropped device (its node may persist silently), a
		 * node that failed to open (1 s retry), or a dead watch (2 s
		 * polling fallback, re-arming it here). With the watch armed a
		 * new device arrives as an inotify event and is scanned there,
		 * so the old unconditional 2 s opendir() was pure wakeup cost. */
		{
			static long last_scan_ms = 0;
			long scan_now = mono_ms();
			if (in_rescan_needed ||
			    ((in_watch_fd < 0 || in_open_failed) &&
			     scan_now - last_scan_ms >= (in_open_failed ? 1000 : 2000))) {
				last_scan_ms = scan_now;
				in_rescan_needed = 0;
				if (in_watch_fd < 0) input_watch_arm();
				if (input_scan())
					fprintf(stderr, "changxing60-screen: %d input device(s)\n", in_n);
			}
		}
		menu_tick();                                    /* long-hold opens the menu; timeout closes it */
		idle_tick();                                    /* darken once the panel has been idle */
		closed_edge_tick();
		/* Wake: paint the cached frame (clock current) at once,
		 * before the slow data commands below -- otherwise the
		 * first thing seen is a stale frame for seconds. The
		 * refresh that follows repaints with fresh data. */
		if (was_dark && !panel_dark() && !menu_on) render();
		if (menu_on) {
			/* Static menu: repaint on change (selection, busy,
			 * network label) and at most 1 Hz for clock/battery,
			 * not 5 fps for a page that is not moving. */
			static long last_menu_ms = 0;
			static int last_sig = -1;
			long mnow = mono_ms();
			int sig = menu_sel | (menu_busy << 3) | (net_closed() << 4) |
				  (batt_cap + 1) << 5;
			rates_reset();          /* menu time is not a rate sample */
			if (sig != last_sig || mnow - last_menu_ms >= 1000) {
				last_sig = sig; last_menu_ms = mnow; render();
			}
			continue;
		}
		if (panel_dark()) {
			/* Nothing is acquired or repainted while dark: no
			 * read_system/read_wan/read_wifi/read_traffic/
			 * read_net_status, no render. Arm the wake refresh
			 * and drop the rate baseline instead. */
			rates_reset();
			wake_refresh = 1;
			continue;
		}
		/* Touch/key events wake select() at once; without a throttle each
		 * one ran read_wan()'s popens + a repaint (popen storm). Data and
		 * repaint at most every 500 ms, read_wan every 4 s. */
		static long last_refresh_ms = 0, last_wan_ms = 0;
		long now_ms = mono_ms();
		if (now_ms - last_refresh_ms < 500) continue;
		last_refresh_ms = now_ms;
		tz++;
		if (bl_brightness[0] == 0) backlight_apply();   /* late backlight: pick it up, apply state */
		read_system();
		if (stop_flag) break;
		read_counters();
		update_rates();
		/* One slow command group per tick. These run inline in the
		 * event loop, and stacked they froze it for ~24 s worst
		 * case (wan 4x + net-status + wifi 2x + wifi-config, each
		 * at the old 3 s deadline) with menu gestures queued
		 * behind them. Now a tick's freeze is one group only:
		 * wifi 3x800 ms, wan 4x500 ms, or net-status 3 s. A group
		 * that loses the tick keeps its due flag/timestamp and
		 * runs on the next tick, so nothing is dropped -- under
		 * a wedge each group still gets its turn and keeps its
		 * cached data. WiFi first: the wake tick's SSID/QR is
		 * what the user just lit the panel for. */
		static long last_net_ms = 0;
		/* WiFi state on the slow tick, and unconditionally on the
		 * first lit tick after dark: tz does not advance while dark,
		 * so SSID/clients/channel could otherwise be hours stale. */
		if (wake_refresh || tz % 8 == 0) {
			wake_refresh = 0;
			char was_ssid[sizeof ssid], was_psk[sizeof psk];
			snprintf(was_ssid, sizeof was_ssid, "%s", ssid);
			snprintf(was_psk, sizeof was_psk, "%s", psk);
			if (!stop_flag) read_wifi();            /* iw is the expensive one */
			/* Re-read the AP credentials on the same slow tick. The QR is a join code, so it
			 * is only useful while it still matches what hostapd is serving -- and the key can
			 * change under us: LuCI's own Wireless page writes /etc/config/wireless and reloads
			 * hostapd without ever restarting this program. One ubus call. */
			if (!stop_flag) read_wifi_config();
			/* Say so when the code on the panel has just become wrong (it is repainted below,
			 * on this same tick). The key itself stays out of the log -- the SSID is enough to
			 * see that the change was noticed, and this log is world-readable in syslog. */
			if (strcmp(was_ssid, ssid) != 0 || strcmp(was_psk, psk) != 0)
				fprintf(stderr, "changxing60-screen: AP credentials changed (ssid \"%s\"); "
					"redrawing join code\n", ssid);
		} else if (now_ms - last_wan_ms >= 4000) {
			last_wan_ms = now_ms; read_wan();
			if (stop_flag) break;
			read_traffic();
		} else if (!net_closed() && now_ms - last_net_ms >= 15000 && !stop_flag) {
			/* Signal snapshot at most every 15 s, only while lit
			 * (this branch is unreachable while dark) and never
			 * while the network is closed -- the radio is off
			 * and the round would just time out. last_net_ms
			 * starts at 0, so the first lit ticks fetch at once,
			 * after the first frame is already on the panel. */
			last_net_ms = now_ms;
			read_net_status();
		}
		render();
	}
	flip_drain(1000);   /* let a pending flip land before the fd goes away */
	fprintf(stderr, "changxing60-screen: exiting\n");
	return 0;
}
