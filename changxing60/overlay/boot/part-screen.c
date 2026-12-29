/* part-screen -- "Updating" page for the offline (menu 6) update, UX v26.
 *
 * The initramfs has no display stack loaded, so the panel keeps showing the
 * bootloader logo for the whole offline root replacement and looks hung.
 * part-screen.sh insmods the display modules (only on the update path) and
 * execs this: raw DRM dumb buffer like changxing60-screen, redrawn twice a
 * second. It only reads /run/part-status (written by part-update.sh as
 * "N/5 ..." stage lines, "FAILED stage=N/5: ..." on failure) and
 * /run/part-start (uptime at update start, for the elapsed clock);
 * any failure exits quietly and the
 * update proceeds blind exactly as before. On success the update reboots
 * under it. On failure the FAILED frame is held ~30 s so it is seen, then
 * the painter exits and releases DRM master instead of covering the panel
 * (and any fbcon/rescue text) forever; the rescue console itself is on USB.
 *
 * Layout follows the v26 design (480x854 portrait, same language as the
 * main screen): time+battery top bar, eyebrow/title/subtitle, progress
 * card (percent + elapsed + bar), five-stage card, bottom note and footer.
 * Chinese labels come from the fixed-label subset in ux_cn.h (sizes
 * 20/28/40, 1bpp MSB-first rows, stride (w+7)/8); ASCII digits/punct use
 * the 8x16 font. Landscape or tiny panels fall back to a plain ASCII page.
 * "--dump out.ppm <status> [tick] [percent]" renders one frame offline
 * (host verification only; part-screen.sh passes no arguments).
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <dirent.h>
#include <time.h>
#include <sys/mman.h>
#include <sys/select.h>
#include "../tools/screen/drm_min.h"
#include "../tools/screen/font8x16.h"
#include "../tools/screen/ux_cn.h"

#define BG     0x000b0e13u
#define CARD   0x00151a21u
#define TEXT   0x00f2f5f8u
#define DIM    0x008a94a3u
#define FAINT  0x005c6672u
#define GREEN  0x0035d07fu
#define GREEN_DIM 0x001e5c3au
#define BAD    0x00f87171u
#define BAR_BG 0x00232a33u

static u32 *fb;
static int fb_w, fb_h, fb_pitch;
/* Double buffer + page flip, same as changxing60-screen. The painter
 * used to draw into the single scanned buffer after SETCRTC and never
 * present: on this DPU only the frame latched by SETCRTC (the BG fill)
 * ever reached the panel -- #118/#120/#122 menu-6 updates showed a
 * changed background / black screen and no Updating page, while the
 * log proved SETCRTC itself succeeded (480x854 on card0). */
static int drm_fd = -1, scan_buf, flip_mode = 1, nbuf = 2;
static u32 *fb_buf[2], fb_id_buf[2], fb_handle_buf[2];
static size_t fb_size_buf[2];
static int fb_pitch_buf[2];
static u32 crtc_saved, con_saved;
static struct drm_mode_modeinfo mode_saved;
static int dump_mode;
static int disp10;		/* displayed percent x10, only ever rises */

/* All painter deadlines run on CLOCK_MONOTONIC: the wall clock can step
 * (NTP/RTC fixup in the ramdisk) and must not fire or defer the 1800 s
 * verdict cap or the FAILED hold. */
static long mono_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* Draw target follows the buffer: pitch is per-buffer, not assumed equal. */
static void set_fb(int i)
{
	fb = fb_buf[i];
	fb_pitch = fb_pitch_buf[i];
}

static void fill_rect(int x, int y, int w, int h, u32 color)
{
	if (x < 0) { w += x; x = 0; }
	if (y < 0) { h += y; y = 0; }
	if (x + w > fb_w) w = fb_w - x;
	if (y + h > fb_h) h = fb_h - y;
	if (w <= 0 || h <= 0) return;
	for (int j = 0; j < h; j++) {
		u32 *row = fb + (size_t)(y + j) * (fb_pitch / 4) + x;
		for (int i = 0; i < w; i++) row[i] = color;
	}
}

static void round_rect(int x, int y, int w, int h, int r, u32 color)
{
	if (r > w / 2) r = w / 2;
	if (r > h / 2) r = h / 2;
	for (int j = 0; j < h; j++) {
		int dy = j < r ? r - 1 - j : j >= h - r ? j - (h - r) : -1;
		int inset = 0;
		if (dy >= 0) {
			while (inset < r &&
			       (r - 1 - inset) * (r - 1 - inset) + dy * dy > (r - 1) * (r - 1))
				inset++;
		}
		fill_rect(x + inset, y + j, w - 2 * inset, 1, color);
	}
}

static void disc(int cx, int cy, int r, u32 color)
{
	for (int j = -r; j <= r; j++)
		for (int i = -r; i <= r; i++)
			if (i * i + j * j <= r * r)
				fill_rect(cx + i, cy + j, 1, 1, color);
}

static void ring(int cx, int cy, int r, int thick, u32 color)
{
	for (int j = -r; j <= r; j++)
		for (int i = -r; i <= r; i++) {
			int d = i * i + j * j;
			if (d <= r * r && d > (r - thick) * (r - thick))
				fill_rect(cx + i, cy + j, 1, 1, color);
		}
}

/* thick segment, square brush */
static void seg_line(int x0, int y0, int x1, int y1, int brush, u32 color)
{
	int steps = abs(x1 - x0) > abs(y1 - y0) ? abs(x1 - x0) : abs(y1 - y0);
	if (!steps) steps = 1;
	for (int i = 0; i <= steps; i++)
		fill_rect(x0 + (x1 - x0) * i / steps - brush / 2,
			  y0 + (y1 - y0) * i / steps - brush / 2, brush, brush, color);
}

static int draw_text(int x, int y, int scale, u32 color, const char *s)
{
	for (; *s; s++) {
		unsigned char ch = (unsigned char)*s;
		const unsigned char *g = font8x16 + (ch < 0x20 || ch > 0x7e ? 0 : ch) * 16;
		for (int r = 0; r < 16; r++)
			for (int c = 0; c < 8; c++)
				if (g[r] & (0x80 >> c))
					fill_rect(x + c * scale, y + r * scale, scale, scale, color);
		x += 8 * scale;
	}
	return x;
}

static int draw_text_bold(int x, int y, int scale, u32 color, const char *s)
{
	draw_text(x + 1, y, scale, color, s);
	return draw_text(x, y, scale, color, s);
}

static int text_w(int scale, const char *s) { return (int)strlen(s) * 8 * scale; }

/* Chinese fixed label; returns advance width. Missing glyph draws nothing
 * but still advances by the nominal width so the layout does not collapse. */
static int cn_w(const char *txt, int size)
{
	const struct ux_glyph *g = ux_cn_find(txt, size);
	if (g && g->w > 0 && g->w <= 480) return g->w;
	return (int)(strlen(txt) / 3) * size;	/* UTF-8 CJK: 3 bytes/char */
}

static int draw_cn(int x, int y, int size, u32 color, const char *txt)
{
	const struct ux_glyph *g = ux_cn_find(txt, size);
	if (!g || !g->bits || g->w <= 0 || g->w > 480 || g->h <= 0 || g->h > 96)
		return x + cn_w(txt, size);
	int stride = (g->w + 7) / 8;
	for (int r = 0; r < g->h; r++)
		for (int c = 0; c < g->w; c++)
			if (g->bits[r * stride + c / 8] & (0x80 >> (c % 8)))
				fill_rect(x + c, y + r, 1, 1, color);
	return x + g->w;
}

/* One line mixing Chinese labels, ASCII and a middle-dot separator. */
struct seg { const char *cn; const char *ascii; };
#define SEG_CN(s) { (s), NULL }
#define SEG_ASCII(s) { NULL, (s) }
#define SEG_DOT { NULL, NULL }

static int ascii_scale(int size) { return size >= 28 ? 2 : 1; }

static int line_w(const struct seg *segs, int n, int size)
{
	int w = 0;
	for (int i = 0; i < n; i++)
		if (segs[i].cn) w += cn_w(segs[i].cn, size);
		else if (segs[i].ascii) w += text_w(ascii_scale(size), segs[i].ascii);
		else w += 24;				/* dot with breathing room */
	return w;
}

static int draw_line(int x, int y, int size, u32 color, const struct seg *segs, int n)
{
	int sc = ascii_scale(size);
	for (int i = 0; i < n; i++) {
		if (segs[i].cn)
			x = draw_cn(x, y, size, color, segs[i].cn);
		else if (segs[i].ascii)
			x = draw_text(x, y + size - 16 * sc, sc, color, segs[i].ascii);
		else {
			fill_rect(x + 10, y + size / 2 - 2, 4, 4, color);
			x += 24;
		}
	}
	return x;
}

static int draw_line_centered(int y, int size, u32 color, const struct seg *segs, int n)
{
	return draw_line((fb_w - line_w(segs, n, size)) / 2, y, size, color, segs, n);
}

/* Battery percent or -1. Same nodes/scales as changxing60-screen: the
 * charger-manager node reports percent, the sc27xx gauge per-mille. */
static int read_battery(void)
{
	if (dump_mode) {
		const char *e = getenv("CX60_DUMP_BATT");
		int v = e ? atoi(e) : -1;
		return v >= 0 && v <= 100 ? v : -1;
	}
	static const char *ps[] = { "battery", "sc27xx-fgu" };
	for (unsigned i = 0; i < sizeof ps / sizeof ps[0]; i++) {
		char p[128], buf[32];
		snprintf(p, sizeof p, "/sys/class/power_supply/%s/capacity", ps[i]);
		FILE *f = fopen(p, "r");
		if (!f) continue;
		char *got = fgets(buf, sizeof buf, f);
		fclose(f);
		if (!got) continue;
		long c = strtol(buf, NULL, 10);
		if (c > 100 && c <= 1000) c = (c + 5) / 10;
		if (c >= 0 && c <= 100) return (int)c;
	}
	return -1;
}

static const char *stage_labels[5] = {
	"校验升级包", "写入系统", "检查文件系统", "恢复设置", "完成并重启"
};

/* Design canvas 480x854; scale/centre onto whatever portrait panel we got. */
static double ds;
static int dx0, dy0;
static int X(int v) { return dx0 + (int)(v * ds); }
static int Y(int v) { return dy0 + (int)(v * ds); }
static int S(int v) { int s = (int)(v * ds); return s < 1 ? 1 : s; }

static void draw_portrait(int stage, int failed, int failed_step,
			  long elapsed, unsigned tick)
{
	u32 accent = failed ? BAD : GREEN;
	int big = ds >= 0.9 ? 40 : 28;		/* title */
	int mid = ds >= 0.9 ? 28 : 20;		/* stage labels */
	int small = 20;				/* everything else */
	int current = stage >= 1 ? stage : 1;

	for (int j = 0; j < fb_h; j++) {
		u32 *row = fb + (size_t)j * (fb_pitch / 4);
		for (int i = 0; i < fb_w; i++) row[i] = BG;
	}

	/* top bar: time left, battery right (number inside the box, no fill) */
	char tbuf[16] = "";
	time_t now = time(NULL);
	struct tm tmv;
	if (localtime_r(&now, &tmv))
		snprintf(tbuf, sizeof tbuf, "%02d:%02d", tmv.tm_hour, tmv.tm_min);
	if (tbuf[0])
		draw_text_bold(X(28), Y(30), 2, TEXT, tbuf);
	int batt = read_battery();
	if (batt >= 0) {
		char bbuf[16];
		snprintf(bbuf, sizeof bbuf, "%d", batt);
		int bw = 54, bh = 28, bx = X(480 - 28) - S(bw), by = Y(30);
		/* rounded box outline */
		for (int j = 0; j < S(bh); j++)
			for (int i = 0; i < S(bw); i++) {
				int edge = i < 2 || j < 2 || i >= S(bw) - 2 || j >= S(bh) - 2;
				int corner = (i < 6 || i >= S(bw) - 6) && (j < 6 || j >= S(bh) - 6) &&
					     (i < 2 || i >= S(bw) - 2) && (j < 2 || j >= S(bh) - 2);
				if (edge && !corner)
					fill_rect(bx + i, by + j, 1, 1, TEXT);
			}
		fill_rect(bx + S(bw) + 2, by + S(bh) / 2 - S(5), S(4), S(10), TEXT);
		draw_text_bold(bx + (S(bw) - text_w(1, bbuf)) / 2,
			       by + (S(bh) - 16) / 2, 1, TEXT, bbuf);
	}

	/* eyebrow / title / subtitle */
	draw_cn(X(28), Y(96), small, accent, "系统更新");
	if (failed) {
		draw_cn(X(28), Y(130), big, TEXT, "更新失败");
		/* Stage 1 only checks the package; from stage 2 the root
		 * is being overwritten, so "original intact" would lie. */
		if (failed_step <= 1) {
			const struct seg sub[] = { SEG_CN("原系统未被破坏"), SEG_ASCII(", "),
						   SEG_CN("可重新升级") };
			draw_line(X(28), Y(188), small, DIM, sub, 3);
		} else {
			const struct seg sub[] = { SEG_CN("系统可能不完整"), SEG_ASCII(", "),
						   SEG_CN("可重新升级") };
			draw_line(X(28), Y(188), small, DIM, sub, 3);
		}
	} else {
		int x = draw_cn(X(28), Y(130), big, TEXT, "正在更新");
		draw_text(x + 4, Y(130) + big - 32, 2, TEXT, "...");
		const struct seg sub[] = { SEG_CN("请勿断电"), SEG_ASCII(", "),
					   SEG_CN("不要强制重启") };
		draw_line(X(28), Y(188), small, DIM, sub, 3);
	}

	/* progress card */
	int card_x = X(28), card_w = S(424);
	round_rect(card_x, Y(232), card_w, S(164), S(16), CARD);
	{
		char ebuf[32];
		snprintf(ebuf, sizeof ebuf, " %02ld:%02ld", elapsed / 60, elapsed % 60);
		int w = cn_w("已用", small) + text_w(1, ebuf);
		int x = card_x + card_w - S(24) - w;
		x = draw_cn(x, Y(252), small, DIM, "已用");
		draw_text(x, Y(252) + small - 16, 1, DIM, ebuf);
	}
	{
		char pbuf[16];
		snprintf(pbuf, sizeof pbuf, "%d", disp10 / 10);
		int x = draw_text_bold(card_x + S(24), Y(288), 4, failed ? BAD : TEXT, pbuf);
		draw_text(x + 6, Y(288) + 64 - 32, 2, failed ? BAD : TEXT, "%");
	}
	{
		int bar_x = card_x + S(24), bar_w = card_w - S(48), bar_y = Y(368);
		round_rect(bar_x, bar_y, bar_w, S(12), S(6), BAR_BG);
		int fill = bar_w * disp10 / 1000;
		if (fill > 0)
			round_rect(bar_x, bar_y, fill < S(12) ? S(12) : fill, S(12), S(6), accent);
	}

	/* stage card */
	round_rect(card_x, Y(420), card_w, S(296), S(16), CARD);
	for (int i = 1; i <= 5; i++) {
		int row_y = Y(420) + S(18) + (i - 1) * S(54);
		int cx = card_x + S(40), cy = row_y + mid / 2;
		int done = failed ? i < failed_step : i < current;
		int is_cur = !failed && i == current;
		int is_bad = failed && i == failed_step;
		if (i < 5)
			fill_rect(cx - 1, cy + S(16), 2, S(54) - S(32), BAR_BG);
		if (done) {
			ring(cx, cy, S(13), 2, GREEN_DIM);
			seg_line(cx - S(6), cy, cx - S(2), cy + S(5), 3, GREEN);
			seg_line(cx - S(2), cy + S(5), cx + S(7), cy - S(6), 3, GREEN);
		} else if (is_cur) {
			int r = (tick % 2) ? S(15) : S(12);	/* pulse on the 500ms tick */
			ring(cx, cy, r, 3, GREEN);
			disc(cx, cy, S(5), GREEN);
		} else if (is_bad) {
			ring(cx, cy, S(13), 2, BAD);
			seg_line(cx - S(5), cy - S(5), cx + S(5), cy + S(5), 3, BAD);
			seg_line(cx - S(5), cy + S(5), cx + S(5), cy - S(5), 3, BAD);
		} else {
			ring(cx, cy, S(13), 2, FAINT);
		}
		u32 col = (is_cur || is_bad) ? TEXT : done ? DIM : FAINT;
		draw_cn(card_x + S(76), row_y + (mid == 28 ? 0 : 4), mid, col,
			stage_labels[i - 1]);
		if (is_bad) {
			int w = cn_w("失败", small);
			draw_cn(card_x + card_w - S(24) - w, row_y + 4, small, BAD, "失败");
		}
	}

	/* bottom note + footer */
	if (failed) {
		const struct seg note[] = { SEG_CN("长按电源键重启后重试") };
		draw_line_centered(Y(748), small, TEXT, note, 1);
		if (failed_step <= 1) {
			const struct seg foot[] = { SEG_CN("更新失败"), SEG_DOT,
						    SEG_CN("原系统可正常启动") };
			draw_line_centered(Y(800), small, DIM, foot, 3);
		} else {
			const struct seg foot[] = { SEG_CN("更新失败"), SEG_DOT,
						    SEG_CN("系统可能无法启动") };
			draw_line_centered(Y(800), small, DIM, foot, 3);
		}
	} else {
		const struct seg note[] = { SEG_CN("完成后自动重启"), SEG_ASCII(", "),
					    SEG_CN("无需操作") };
		draw_line_centered(Y(748), small, TEXT, note, 3);
		const struct seg foot[] = { SEG_CN("更新中"), SEG_DOT,
					    SEG_CN("按键暂时无效") };
		draw_line_centered(Y(800), small, DIM, foot, 3);
	}
}

/* Landscape / tiny panel: plain ASCII page, same information, no crash. */
static void draw_fallback(int stage, int failed, long elapsed, unsigned tick,
			  const char *status)
{
	for (int j = 0; j < fb_h; j++) {
		u32 *row = fb + (size_t)j * (fb_pitch / 4);
		for (int i = 0; i < fb_w; i++) row[i] = BG;
	}
	int big = fb_w / 110;
	if (big < 3) big = 3;
	if (big > 8) big = 8;
	int small = big > 4 ? 3 : 2;
	char title[32];
	if (failed)
		snprintf(title, sizeof title, "Update failed");
	else
		snprintf(title, sizeof title, "Updating%.*s", (int)(tick % 4), "...");
	int y = fb_h / 5;
	draw_text((fb_w - text_w(big, title)) / 2, y, big, failed ? BAD : TEXT, title);
	y += 16 * big + 16;
	const char *sub = failed ? "rescue console on USB" : "do not power off";
	draw_text((fb_w - text_w(small, sub)) / 2, y, small, DIM, sub);
	y += 16 * small + 24;
	int bar_w = fb_w * 3 / 4, bar_x = (fb_w - bar_w) / 2, bar_h = 18;
	fill_rect(bar_x, y, bar_w, bar_h, BAR_BG);
	fill_rect(bar_x, y, bar_w * disp10 / 1000, bar_h, failed ? BAD : GREEN);
	y += bar_h + 20;
	char line[192];
	snprintf(line, sizeof line, "%s", status[0] ? status : "preparing");
	if ((int)strlen(line) * 8 * small > fb_w - 16)
		line[(fb_w - 16) / (8 * small)] = 0;
	draw_text((fb_w - text_w(small, line)) / 2, y, small, DIM, line);
	y += 16 * small + 12;
	snprintf(line, sizeof line, "stage %d/5  %d%%  elapsed %lds",
		 stage, disp10 / 10, elapsed);
	draw_text((fb_w - text_w(small, line)) / 2, y, small, DIM, line);
}

static void render(int stage, int failed, int failed_step, long elapsed,
		   unsigned tick, const char *status)
{
	if (fb_h > fb_w && fb_w >= 320 && fb_h >= 560) {
		ds = fb_w / 480.0;
		if (fb_h / 854.0 < ds) ds = fb_h / 854.0;
		dx0 = (fb_w - (int)(480 * ds)) / 2;
		dy0 = (fb_h - (int)(854 * ds)) / 2;
		draw_portrait(stage, failed, failed_step, elapsed, tick);
	} else {
		draw_fallback(stage, failed, elapsed, tick, status);
	}
}

/* Setup failure evidence: the retry loop below runs for 30 s, so log a
 * step+errno only when it changes -- the log must distinguish "no sprd
 * card", "no connected connector", "buffer alloc" and "SETCRTC" as the
 * blind cause without 30 copies of the same line. */
static const char *setup_fail_step;
static int setup_fail_errno;
static void setup_fail(const char *step, int e)
{
	if (setup_fail_step && !strcmp(setup_fail_step, step) &&
	    setup_fail_errno == e)
		return;
	setup_fail_step = step;
	setup_fail_errno = e;
	fprintf(stderr, "part-screen: setup %s failed (%s)\n",
		step, e ? strerror(e) : "no device");
}

/* Release a partially built buffer (mapping, fb, dumb handle). */
static void drop_buf(int fd, int i)
{
	if (fb_buf[i]) { munmap(fb_buf[i], fb_size_buf[i]); fb_buf[i] = NULL; }
	if (fb_id_buf[i]) {
		u32 id = fb_id_buf[i];
		ioctl(fd, DRM_IOCTL_MODE_RMFB, &id);
		fb_id_buf[i] = 0;
	}
	if (fb_handle_buf[i]) {
		struct drm_mode_create_dumb cd;
		memset(&cd, 0, sizeof cd);
		cd.handle = fb_handle_buf[i];
		ioctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &cd);
		fb_handle_buf[i] = 0;
	}
	fb_size_buf[i] = 0;
}

/* Build dumb buffer i. Returns 0 or -errno; partial state is dropped. */
static int make_buf(int fd, int i)
{
	struct drm_mode_create_dumb cd;
	memset(&cd, 0, sizeof cd);
	cd.width = fb_w; cd.height = fb_h; cd.bpp = 32;
	if (ioctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &cd) < 0) return -errno;
	fb_handle_buf[i] = cd.handle;
	fb_pitch_buf[i] = cd.pitch;
	fb_size_buf[i] = cd.size;
	struct drm_mode_fb_cmd fc;
	memset(&fc, 0, sizeof fc);
	fc.width = fb_w; fc.height = fb_h; fc.pitch = cd.pitch;
	fc.bpp = 32; fc.depth = 24; fc.handle = cd.handle;
	if (ioctl(fd, DRM_IOCTL_MODE_ADDFB, &fc) < 0) {
		int e = errno; drop_buf(fd, i); return -e;
	}
	fb_id_buf[i] = fc.fb_id;
	struct drm_mode_map_dumb md;
	memset(&md, 0, sizeof md);
	md.handle = cd.handle;
	if (ioctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &md) < 0) {
		int e = errno; drop_buf(fd, i); return -e;
	}
	void *m = mmap(NULL, cd.size, PROT_READ | PROT_WRITE,
		       MAP_SHARED, fd, md.offset);
	if (m == MAP_FAILED) {
		int e = errno; drop_buf(fd, i); return -e;
	}
	fb_buf[i] = m;
	for (size_t k = 0; k < cd.size / 4; k++) fb_buf[i][k] = BG;
	return 0;
}

/* Find the sprd card (card0 may be the GPU), set its preferred mode. */
static int drm_setup(void)
{
	int saw_sprd = 0;
	for (int n = 0; n < 4; n++) {
		char path[32], link[256], syspath[64];
		snprintf(path, sizeof path, "/dev/dri/card%d", n);
		snprintf(syspath, sizeof syspath, "/sys/class/drm/card%d/device/driver", n);
		ssize_t k = readlink(syspath, link, sizeof link - 1);
		if (k < 0) continue;
		link[k] = 0;
		if (!strstr(link, "sprd")) continue;
		saw_sprd = 1;
		int fd = open(path, O_RDWR);
		if (fd < 0) { setup_fail("open sprd card", errno); continue; }

		struct drm_mode_card_res res;
		u32 connectors[16], crtcs[16], encoders[16];
		memset(&res, 0, sizeof res);
		if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0) {
			setup_fail("getresources", errno); close(fd); continue;
		}
		int ncon = res.count_connectors < 16 ? (int)res.count_connectors : 16;
		int ncrtc = res.count_crtcs < 16 ? (int)res.count_crtcs : 16;
		int nenc = res.count_encoders < 16 ? (int)res.count_encoders : 16;
		res.connector_id_ptr = (u64)(uintptr_t)connectors;
		res.crtc_id_ptr = (u64)(uintptr_t)crtcs;
		res.encoder_id_ptr = (u64)(uintptr_t)encoders;
		res.count_connectors = ncon;
		res.count_crtcs = ncrtc;
		res.count_encoders = nenc;
		res.count_fbs = 0;
		if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0) {
			setup_fail("getresources", errno); close(fd); continue;
		}
		if (!ncrtc || !ncon) {
			setup_fail("getresources: no crtc/connector", 0);
			close(fd); continue;
		}

		u32 con_id = 0, crtc_id = 0;
		struct drm_mode_modeinfo mode;
		memset(&mode, 0, sizeof mode);
		for (int i = 0; i < ncon && !con_id; i++) {
			struct drm_mode_get_connector c;
			struct drm_mode_modeinfo modes[32];
			/* two-pass probe, same as changxing60-screen: asking for
			 * modes up front leaves the connector "unknown" forever */
			memset(&c, 0, sizeof c);
			c.connector_id = connectors[i];
			if (ioctl(fd, DRM_IOCTL_MODE_GETCONNECTOR, &c) < 0) continue;
			if (c.connection != DRM_MODE_CONNECTED) continue;
			memset(&c, 0, sizeof c);
			c.connector_id = connectors[i];
			c.modes_ptr = (u64)(uintptr_t)modes;
			c.count_modes = 32;
			if (ioctl(fd, DRM_IOCTL_MODE_GETCONNECTOR, &c) < 0) continue;
			if (c.connection != DRM_MODE_CONNECTED || !c.count_modes) continue;
			if (c.encoder_id) {
				struct drm_mode_get_encoder e;
				memset(&e, 0, sizeof e);
				e.encoder_id = c.encoder_id;
				if (ioctl(fd, DRM_IOCTL_MODE_GETENCODER, &e) == 0 && e.crtc_id)
					crtc_id = e.crtc_id;
			}
			/* The encoder's CRTC must be one the card reported;
			 * a stale/foreign id would flip and modeset blind. */
			int crtc_ok = 0;
			for (int j = 0; j < ncrtc; j++)
				if (crtcs[j] == crtc_id) crtc_ok = 1;
			if (!crtc_ok) crtc_id = crtcs[0];
			con_id = c.connector_id;
			mode = modes[0];
		}
		if (!con_id) {
			setup_fail("no connected connector", 0);
			close(fd); continue;
		}

		fb_w = mode.hdisplay;
		fb_h = mode.vdisplay;
		int rc = make_buf(fd, 0);
		if (rc < 0) {
			setup_fail("create buffer 0", -rc);
			close(fd); continue;
		}
		/* Second buffer is an optimisation, not a requirement: if it
		 * fails (RAM pressure mid-update is real) present the single
		 * scanned buffer via SETCRTC instead of going blind. */
		nbuf = 2;
		flip_mode = 1;
		rc = make_buf(fd, 1);
		if (rc < 0) {
			fprintf(stderr, "part-screen: second buffer failed (%s), single-buffer SETCRTC present\n",
				strerror(-rc));
			nbuf = 1;
			flip_mode = 0;
		}

		struct drm_mode_crtc cr;
		memset(&cr, 0, sizeof cr);
		cr.crtc_id = crtc_id;
		cr.fb_id = fb_id_buf[0];
		cr.set_connectors_ptr = (u64)(uintptr_t)&con_id;
		cr.count_connectors = 1;
		cr.mode = mode;
		cr.mode_valid = 1;
		if (ioctl(fd, DRM_IOCTL_MODE_SETCRTC, &cr) < 0) {
			setup_fail("initial SETCRTC", errno);
			drop_buf(fd, 0);
			drop_buf(fd, 1);
			close(fd);
			continue;
		}
		drm_fd = fd;
		crtc_saved = crtc_id;
		con_saved = con_id;
		mode_saved = mode;
		scan_buf = 0;
		set_fb(nbuf == 2 ? 1 : 0); /* draw off-screen, present() flips it in */
		fprintf(stderr, "part-screen: %dx%d on card%d (%d buffer%s)\n",
			fb_w, fb_h, n, nbuf, nbuf == 2 ? "s" : "");
		return 0;	/* fd stays open: closing it frees the fb */
	}
	if (!saw_sprd)
		setup_fail("no sprd DRM card", 0);
	return -1;
}

/* ---------- backlight ----------
 * The panel device must be identified, not just any backlight node:
 * button/keyboard backlights also live in /sys/class/backlight, and
 * writing max to one of those while the panel stays dark used to count
 * as success and stop all retries. Pick the best-scoring candidate
 * (panel-like name, raw/platform type, max > 0), save its original
 * brightness, verify the write by readback, and restore/dim it when
 * the painter exits on FAILED/timeout instead of leaving full blast. */
static char bl_path[256];	/* .../brightness of the chosen device */
static int bl_max_val, bl_orig = -1, bl_done, bl_fail_logged;
static int bl_reapply_failed;

static int read_int_file(const char *path, int *out)
{
	FILE *f = fopen(path, "r");
	if (!f) return -errno;
	char buf[32];
	char *got = fgets(buf, sizeof buf, f);
	int e = errno;
	fclose(f);
	if (!got) return e ? -e : -EIO;
	char *endp;
	long v = strtol(buf, &endp, 10);
	if (endp == buf) return -EINVAL;
	*out = (int)v;
	return 0;
}

static int write_int_file(const char *path, int v)
{
	int fd = open(path, O_WRONLY);
	if (fd < 0) return -errno;
	char buf[32];
	int len = snprintf(buf, sizeof buf, "%d\n", v);
	ssize_t w = write(fd, buf, len);
	int e = errno;
	if (close(fd) < 0 && w == len) { w = -1; e = errno; }
	if (w != len) return e ? -e : -EIO;
	return 0;
}

static int bl_pick(void)
{
	DIR *d = opendir("/sys/class/backlight");
	if (!d) return -errno;
	struct dirent *e;
	int best_score = -1, best_max = 0, best_orig = -1;
	char best_path[256] = "";
	while ((e = readdir(d))) {
		if (e->d_name[0] == '.') continue;
		if (strstr(e->d_name, "button") || strstr(e->d_name, "kbd") ||
		    strstr(e->d_name, "keyboard"))
			continue;	/* not the panel */
		char p[256];
		int maxv, orig;
		snprintf(p, sizeof p, "/sys/class/backlight/%.60s/max_brightness",
			 e->d_name);
		if (read_int_file(p, &maxv) < 0 || maxv <= 0) continue;
		snprintf(p, sizeof p, "/sys/class/backlight/%.60s/brightness",
			 e->d_name);
		if (access(p, W_OK) != 0) continue;
		if (read_int_file(p, &orig) < 0) orig = -1;
		int score = 0;
		if (strstr(e->d_name, "lcd") || strstr(e->d_name, "panel") ||
		    strstr(e->d_name, "sprd") || strstr(e->d_name, "display"))
			score += 2;
		char type[32] = "";
		snprintf(p, sizeof p, "/sys/class/backlight/%.60s/type", e->d_name);
		FILE *f = fopen(p, "r");
		if (f) {
			if (fgets(type, sizeof type, f))
				type[strcspn(type, "\n")] = 0;
			fclose(f);
		}
		if (!strcmp(type, "raw") || !strcmp(type, "platform")) score += 1;
		if (score > best_score) {
			best_score = score;
			best_max = maxv;
			best_orig = orig;
			snprintf(best_path, sizeof best_path,
				 "/sys/class/backlight/%.60s/brightness", e->d_name);
		}
	}
	closedir(d);
	if (best_score < 0) return -ENODEV;
	snprintf(bl_path, sizeof bl_path, "%s", best_path);
	bl_max_val = best_max;
	if (bl_orig < 0) bl_orig = best_orig;
	return 0;
}

/* Drive the panel to full brightness, verified. Returns 1 when done;
 * failure is logged once (the tick loop retries with backoff, the node
 * can probe after the DRM card). */
static int backlight_max(void)
{
	if (bl_done) return 1;
	int rc = bl_path[0] ? 0 : bl_pick();
	if (rc == 0) rc = write_int_file(bl_path, bl_max_val);
	int back = -1;
	if (rc == 0) {
		/* Readback: actual_brightness when the driver has it,
		 * else the brightness node itself. A write the driver
		 * silently dropped must not count as lit. */
		char actual[280];
		snprintf(actual, sizeof actual, "%s", bl_path);
		char *slash = strrchr(actual, '/');
		if (slash)
			snprintf(slash + 1, sizeof actual - (slash + 1 - actual),
				 "actual_brightness");
		if (read_int_file(actual, &back) < 0 &&
		    read_int_file(bl_path, &back) < 0)
			back = -1;
		if (back == 0) rc = -EIO;
	}
	if (rc < 0) {
		if (!bl_fail_logged) {
			bl_fail_logged = 1;
			fprintf(stderr, "part-screen: backlight %s failed (%s), retrying\n",
				bl_path[0] ? bl_path : "(none found)", strerror(-rc));
		}
		if (rc == -ENODEV || rc == -ENOENT) { bl_path[0] = 0; bl_orig = -1; }
		return 0;
	}
	bl_done = 1;
	fprintf(stderr, "part-screen: backlight %s %d -> %d (readback %d)\n",
		bl_path, bl_orig, bl_max_val, back);
	return 1;
}

/* A SETCRTC modeset can re-init the panel and drop the backlight;
 * re-assert max after each one. Log only the failure transition. */
static void backlight_reapply(void)
{
	if (!bl_done) return;
	int rc = write_int_file(bl_path, bl_max_val);
	if (rc < 0 && !bl_reapply_failed) {
		bl_reapply_failed = 1;
		fprintf(stderr, "part-screen: backlight reapply failed (%s)\n",
			strerror(-rc));
	} else if (rc == 0) {
		bl_reapply_failed = 0;
	}
}

/* FAILED/timeout exit: hand the panel back at its original brightness
 * (or a dim level if it started dark, so rescue text stays readable
 * without full blast for ever). */
static void backlight_restore(void)
{
	if (!bl_done) return;
	int target = bl_orig > 0 ? bl_orig : bl_max_val / 4;
	if (target < 1) target = 1;
	int rc = write_int_file(bl_path, target);
	fprintf(stderr, "part-screen: backlight restore to %d %s\n", target,
		rc < 0 ? strerror(-rc) : "ok");
	bl_done = 0;
}

/* ---------- presenting a finished frame ----------
 * Invariant: with two buffers fb is the buffer the CRTC is not showing,
 * except while a flip is pending -- then fb IS the flip's target and
 * must not be drawn into or SETCRTC'd until the flip completes (or the
 * 2 s grace expires and flips are declared dead): a late completion
 * would otherwise swap scanout to a half-drawn frame and desync which
 * buffer scan_buf names. Ported from changxing60-screen flip_wait/
 * flip_drain, plus crtc/user_data validation so a stale event from a
 * grace-expired flip cannot complete a later one.
 * SETCRTC present (flip unavailable/dead, or single buffer) is a full
 * modeset: rate-limited to one per 2 s instead of 2 Hz, backlight
 * re-asserted after it. Transient flip errors (EBUSY/EINTR/EAGAIN)
 * retry for several frames; only EINVAL/EOPNOTSUPP/ENOSYS -- the
 * driver saying flips do not exist -- downgrade at once. */
static int flip_pending, flip_err_streak;
static long flip_since_ms, last_present_ms;
static unsigned flip_gen, flip_pending_gen;
static int present_logged_flip, present_logged_setcrtc;
static long present_fail_log_ms;
static int present_fail_suppressed;

static int flip_wait(int ms)
{
	long deadline = mono_ms() + ms;
	for (;;) {
		long left = deadline - mono_ms();
		if (left < 0) left = 0;
		fd_set rfds;
		struct timeval tv = { left / 1000, (left % 1000) * 1000 };
		FD_ZERO(&rfds);
		FD_SET(drm_fd, &rfds);
		int r = select(drm_fd + 1, &rfds, NULL, NULL, &tv);
		if (r < 0 && errno == EINTR) {
			if (mono_ms() >= deadline) return -1;
			continue;
		}
		if (r <= 0) return -1;
		char buf[256];
		ssize_t n = read(drm_fd, buf, sizeof buf);
		if (n < 0 && (errno == EINTR || errno == EAGAIN)) {
			if (mono_ms() >= deadline) return -1;
			continue;
		}
		if (n <= 0) return -1;
		for (ssize_t off = 0;
		     off + (ssize_t)sizeof(struct drm_event) <= n; ) {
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
		if (mono_ms() >= deadline) return -1;
		/* another event (vblank) first: keep waiting to the deadline */
	}
}

static void present_setcrtc(void);

static int flip_drain(int ms)
{
	if (!flip_pending) return 1;
	if (flip_wait(ms) == 0) {
		flip_pending = 0;
		flip_err_streak = 0;
		scan_buf ^= 1;
		set_fb(scan_buf ^ 1);
		last_present_ms = mono_ms();
		if (!present_logged_flip) {
			present_logged_flip = 1;
			fprintf(stderr, "part-screen: presenting via page flip\n");
		}
		return 1;
	}
	if (mono_ms() - flip_since_ms < 2000) return 0;	/* still in flight */
	/* Grace expired: the flip is dead. Downgrade for good and latch
	 * the (untouched, fully drawn) pending target with SETCRTC. A
	 * flip event arriving after this carries the old user_data and
	 * is ignored by flip_wait. */
	fprintf(stderr, "part-screen: page flip never completed, switching to SETCRTC present\n");
	flip_pending = 0;
	flip_mode = 0;
	present_setcrtc();
	return 1;
}

static void present_setcrtc(void)
{
	struct drm_mode_crtc cr;
	memset(&cr, 0, sizeof cr);
	cr.crtc_id = crtc_saved;
	cr.fb_id = fb_id_buf[nbuf == 2 ? scan_buf ^ 1 : 0];
	cr.set_connectors_ptr = (u64)(uintptr_t)&con_saved;
	cr.count_connectors = 1;
	cr.mode = mode_saved;
	cr.mode_valid = 1;
	int rc = ioctl(drm_fd, DRM_IOCTL_MODE_SETCRTC, &cr);
	int e = errno;
	last_present_ms = mono_ms();	/* pace retries too: no 2 Hz modeset hammer */
	if (rc == 0) {
		if (nbuf == 2) {
			scan_buf ^= 1;
			set_fb(scan_buf ^ 1);
		}
		if (!present_logged_setcrtc) {
			present_logged_setcrtc = 1;
			fprintf(stderr, "part-screen: presenting via SETCRTC\n");
		}
		backlight_reapply();
	} else if (!present_fail_log_ms ||
		   mono_ms() - present_fail_log_ms >= 30000) {
		fprintf(stderr, "part-screen: present SETCRTC failed (%s)%s, page may stay blind\n",
			strerror(e),
			present_fail_suppressed ? " (repeats suppressed)" : "");
		present_fail_log_ms = mono_ms();
		present_fail_suppressed = 0;
	} else {
		present_fail_suppressed++;
	}
}

static void present(int force)
{
	if (drm_fd < 0) return;
	if (flip_pending) {	/* main gates drawing on flip_drain; stay safe */
		flip_drain(500);
		return;
	}
	if (flip_mode && nbuf == 2) {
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
			flip_drain(500); /* usually completes at next vblank */
			return;
		}
		int e = errno;
		if ((e == EBUSY || e == EINTR || e == EAGAIN) &&
		    ++flip_err_streak <= 10) {
			if (flip_err_streak == 1)
				fprintf(stderr, "part-screen: page flip transient error (%s), retrying\n",
					strerror(e));
			return;	/* frame stays drawn; redrawn and retried next tick */
		}
		fprintf(stderr, "part-screen: page flip unavailable (%s after %d transient), switching to SETCRTC present\n",
			strerror(e), flip_err_streak);
		flip_mode = 0;
		force = 1;	/* latch this frame now, then pace at 2 s */
	}
	if (!force && last_present_ms &&
	    mono_ms() - last_present_ms < 2000)
		return;		/* modeset pacing; next tick redraws fresher */
	present_setcrtc();
}

/* Stage -> percent target. Displayed value eases toward it per frame and
 * never goes backwards, so a long stage still visibly advances at first
 * and the bar never jumps. */
static const int stage_target[6] = { 0, 10, 35, 55, 80, 100 };

/* Status lines: "N/5 ...", "FAILED stage=N/5: ...", legacy "FAILED: ...".
 * The FAILED line carries its stage so the painter need not guess from
 * whatever stage it last happened to see (a torn/empty read at the
 * failure moment used to mark the wrong stage). */
static void parse_status(const char *status, int *stage, int *failed,
			 int *failed_stage, long *elapsed)
{
	*failed = strncmp(status, "FAILED", 6) == 0;
	*stage = 0;
	*failed_stage = 0;
	if (status[0] >= '1' && status[0] <= '5' && status[1] == '/')
		*stage = status[0] - '0';
	if (*failed && !strncmp(status + 6, " stage=", 7) &&
	    status[13] >= '1' && status[13] <= '5')
		*failed_stage = status[13] - '0';
	*elapsed = -1;
	const char *e = strstr(status, "| elapsed ");
	if (e) {
		long v = strtol(e + 10, NULL, 10);
		if (v >= 0) *elapsed = v;
	}
}

/* Elapsed since the update started, from /run/part-start (uptime
 * seconds, written by part_progress_start) against /proc/uptime --
 * same clock base, monotonic, and true even though the painter starts
 * after the update. -1 when unavailable. */
static long part_elapsed(void)
{
	double start, up;
	FILE *f = fopen("/run/part-start", "r");
	if (!f) return -1;
	int ok = fscanf(f, "%lf", &start) == 1;
	fclose(f);
	if (!ok) return -1;
	f = fopen("/proc/uptime", "r");
	if (!f) return -1;
	ok = fscanf(f, "%lf", &up) == 1;
	fclose(f);
	if (!ok || up < start) return -1;
	return (long)(up - start);
}

static int dump_main(int argc, char **argv)
{
	/* --dump out.ppm <status> [tick] [percent] [WxH] */
	dump_mode = 1;
	fb_w = 480; fb_h = 854;
	if (argc > 6) sscanf(argv[6], "%dx%d", &fb_w, &fb_h);
	if (fb_w <= 0 || fb_h <= 0 || fb_w > 4096 || fb_h > 4096) return 1;
	fb_pitch = fb_w * 4;
	fb = calloc((size_t)fb_w * fb_h, 4);
	if (!fb) return 1;
	int stage, failed, failed_stage;
	long elapsed;
	parse_status(argv[3], &stage, &failed, &failed_stage, &elapsed);
	if (elapsed < 0) elapsed = 84;
	unsigned tick = argc > 4 ? (unsigned)atoi(argv[4]) : 0;
	disp10 = argc > 5 ? atoi(argv[5]) * 10 : stage_target[stage] * 10;
	render(stage, failed,
	       failed ? (failed_stage ? failed_stage : stage ? stage : 3) : 0,
	       elapsed, tick, argv[3]);
	FILE *f = fopen(argv[2], "wb");
	if (!f) return 1;
	fprintf(f, "P6\n%d %d\n255\n", fb_w, fb_h);
	for (int j = 0; j < fb_h; j++)
		for (int i = 0; i < fb_w; i++) {
			u32 px = fb[(size_t)j * fb_w + i];
			unsigned char rgb[3] = { (px >> 16) & 0xff, (px >> 8) & 0xff, px & 0xff };
			fwrite(rgb, 1, 3, f);
		}
	fclose(f);
	return 0;
}

int main(int argc, char **argv)
{
	if (argc > 3 && strcmp(argv[1], "--dump") == 0)
		return dump_main(argc, argv);

	/* Top-bar clock: the initramfs has no /etc/TZ and this static glibc
	 * binary's localtime() would show UTC. Honour /etc/TZ if present,
	 * else the seeded default zone (Asia/Shanghai = CST-8). */
	{
		char z[64] = "CST-8";
		FILE *f = fopen("/etc/TZ", "r");
		if (f) {
			if (fgets(z, sizeof z, f)) z[strcspn(z, "\n")] = 0;
			fclose(f);
		}
		if (z[0]) { setenv("TZ", z, 1); tzset(); }
	}

	/* The sprd card node can appear before its connector probes as
	 * CONNECTED, so a single drm_setup() can lose that race and exit
	 * with the panel still on the bootloader logo (2026-12-23 menu-6
	 * update: backlight/background changed, no Updating page). The
	 * normal screen survives this via procd respawn; the painter has
	 * no respawn, so retry here for 30 s like the shell card wait --
	 * with backoff, not a 1 Hz hammer, and setup_fail() logs each
	 * distinct step+errno once. */
	long setup_deadline = mono_ms() + 30000;
	long setup_start = mono_ms();
	int backoff_ms = 250;
	for (;;) {
		if (drm_setup() == 0) {
			if (mono_ms() - setup_start >= 1000)
				fprintf(stderr, "part-screen: DRM ready after %lds\n",
					(mono_ms() - setup_start) / 1000);
			break;
		}
		long left = setup_deadline - mono_ms();
		if (left <= 0) {
			fprintf(stderr, "part-screen: no usable DRM after 30s (last: %s: %s), update continues blind\n",
				setup_fail_step ? setup_fail_step : "?",
				setup_fail_errno ? strerror(setup_fail_errno) : "no device");
			return 1;
		}
		if (backoff_ms == 250)
			fprintf(stderr, "part-screen: DRM not ready, retrying up to 30s\n");
		usleep((backoff_ms < left ? backoff_ms : left) * 1000);
		if (backoff_ms < 4000) backoff_ms *= 2;
	}
	/* The backlight node can probe after the DRM card: retry in
	 * the tick loop (2 s cadence) until it lands, or the panel
	 * stays dark with the Updating page drawn on it. */
	int bl_lit = backlight_max();
	long next_bl_try = mono_ms() + 2000;

	long start_ms = mono_ms();
	long failed_since_ms = 0;
	int timeout_fired = 0;
	int last_stage = 0;
	int present_force = 0;
	long elapsed_shown = 0;
	char last_status[160] = "";

	for (unsigned tick = 0;; tick++) {
		if (!bl_lit && mono_ms() >= next_bl_try) {
			bl_lit = backlight_max();
			next_bl_try = mono_ms() + 2000;
		}
		/* Status writers truncate-then-write, so a read can land
		 * in the empty/torn window: keep the last non-empty,
		 * recognisable line instead of flashing "preparing" or
		 * losing the stage at the failure moment. */
		char status[160] = "";
		FILE *f = fopen("/run/part-status", "r");
		if (f) {
			if (!fgets(status, sizeof status, f)) status[0] = 0;
			fclose(f);
			status[strcspn(status, "\n")] = 0;
		}
		int recognisable =
			(status[0] >= '1' && status[0] <= '5' && status[1] == '/') ||
			!strncmp(status, "FAILED", 6) ||
			!strncmp(status, "Preparing", 9);
		if (recognisable)
			snprintf(last_status, sizeof last_status, "%s", status);
		else
			snprintf(status, sizeof status, "%s", last_status);
		int stage, failed, failed_stage;
		long elapsed_file;
		parse_status(status, &stage, &failed, &failed_stage, &elapsed_file);
		if (stage) last_stage = stage;
		if (failed_stage) last_stage = failed_stage;
		/* Total cap, the painter's own fallback: part-update writes
		 * FAILED on its known failure paths (and the wrapper now
		 * covers the bare returns), but a wedged writer/dd/fsck
		 * writes nothing at all and this loop would hold DRM and
		 * full backlight for ever. A menu-6 update takes minutes;
		 * 30 min with no verdict is a failure, shown as one. The
		 * status file's mtime cannot be the test -- it only
		 * changes per stage, and the write stage alone runs for
		 * minutes with no rewrite. Latched and logged once. */
		if (!failed && !timeout_fired && mono_ms() - start_ms >= 1800000) {
			timeout_fired = 1;
			fprintf(stderr, "part-screen: no verdict after 1800s, treating as FAILED\n");
		}
		if (timeout_fired) failed = 1;
		if (failed && !failed_since_ms) {
			failed_since_ms = mono_ms();
			present_force = 1;	/* latch past a pending flip */
			fprintf(stderr, "part-screen: FAILED status seen at stage %d: %.100s\n",
				last_stage, status);
		}

		/* elapsed: /run/part-start is the truth, the status line's
		 * "| elapsed" and self-timing are fallbacks; either way
		 * the shown value never goes backwards */
		long elapsed = (mono_ms() - start_ms) / 1000;
		long pe = part_elapsed();
		if (pe > elapsed) elapsed = pe;
		if (elapsed_file > elapsed) elapsed = elapsed_file;
		if (elapsed > elapsed_shown) elapsed_shown = elapsed;

		if (!failed) {
			int target10 = stage_target[stage] * 10;
			/* Stage 5 reboots ~1s later; easing 80->100 needs
			 * ~7s, so the bar never showed full. Snap. */
			if (stage == 5) disp10 = target10;
			if (disp10 < target10) {
				int step = (target10 - disp10) / 8;
				if (step < 5) step = 5;
				disp10 += step;
				if (disp10 > target10) disp10 = target10;
			}
		}

		/* Never draw into (or SETCRTC) a pending flip's target:
		 * skip this tick's frame until it completes or the grace
		 * in flip_drain declares it dead. Status/backlight/
		 * FAILED timing above still advance. */
		if (flip_drain(0)) {
			render(stage, failed, last_stage ? last_stage : 1,
			       elapsed_shown, tick, status);
			present(present_force);
			present_force = 0;
		}

		/* FAILED held long enough to read, then yield the panel:
		 * exiting closes the DRM fd and drops master. Restore
		 * the backlight first so the rescue console is neither
		 * dark nor full-blast. */
		if (failed && mono_ms() - failed_since_ms >= 30000) {
			fprintf(stderr, "part-screen: FAILED shown 30s, releasing panel\n");
			backlight_restore();
			return 0;
		}
		usleep(500000);
	}
}
