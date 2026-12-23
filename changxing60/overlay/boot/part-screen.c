/* part-screen -- "Updating" page for the offline (menu 6) update, UX v26.
 *
 * The initramfs has no display stack loaded, so the panel keeps showing the
 * bootloader logo for the whole offline root replacement and looks hung.
 * part-screen.sh insmods the display modules (only on the update path) and
 * execs this: raw DRM dumb buffer like changxing60-screen, redrawn twice a
 * second. It only reads /run/part-status (written by part-update.sh as
 * "N/5 ..." stage lines, "FAILED: ..." on failure; part-progress.sh's
 * heartbeat may append "| elapsed Ns"); any failure exits quietly and the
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
static int drm_fd = -1, scan_buf, flip_mode = 1, present_logged;
static u32 *fb_buf[2], fb_id_buf[2];
static u32 crtc_saved, con_saved;
static struct drm_mode_modeinfo mode_saved;
static int dump_mode;
static int disp10;		/* displayed percent x10, only ever rises */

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
		const struct seg sub[] = { SEG_CN("原系统未被破坏"), SEG_ASCII(", "),
					   SEG_CN("可重新升级") };
		draw_line(X(28), Y(188), small, DIM, sub, 3);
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
		const struct seg foot[] = { SEG_CN("更新失败"), SEG_DOT,
					    SEG_CN("原系统可正常启动") };
		draw_line_centered(Y(800), small, DIM, foot, 3);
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

/* Find the sprd card (card0 may be the GPU), set its preferred mode. */
static int drm_setup(void)
{
	for (int n = 0; n < 4; n++) {
		char path[32], link[256], syspath[64];
		snprintf(path, sizeof path, "/dev/dri/card%d", n);
		snprintf(syspath, sizeof syspath, "/sys/class/drm/card%d/device/driver", n);
		ssize_t k = readlink(syspath, link, sizeof link - 1);
		if (k < 0) continue;
		link[k] = 0;
		if (!strstr(link, "sprd")) continue;
		int fd = open(path, O_RDWR);
		if (fd < 0) continue;

		struct drm_mode_card_res res;
		u32 connectors[16], crtcs[16], encoders[16];
		memset(&res, 0, sizeof res);
		if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0) { close(fd); continue; }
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
		if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0 || !ncrtc || !ncon) {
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
			if (!crtc_id) crtc_id = crtcs[0];
			con_id = c.connector_id;
			mode = modes[0];
		}
		if (!con_id) { close(fd); continue; }

		fb_w = mode.hdisplay;
		fb_h = mode.vdisplay;
		size_t fb_size = 0;
		int ok = 1;
		for (int i = 0; i < 2 && ok; i++) {
			struct drm_mode_create_dumb cd;
			memset(&cd, 0, sizeof cd);
			cd.width = fb_w; cd.height = fb_h; cd.bpp = 32;
			if (ioctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &cd) < 0) { ok = 0; break; }
			fb_pitch = cd.pitch;
			fb_size = cd.size;
			struct drm_mode_fb_cmd fc;
			memset(&fc, 0, sizeof fc);
			fc.width = fb_w; fc.height = fb_h; fc.pitch = fb_pitch;
			fc.bpp = 32; fc.depth = 24; fc.handle = cd.handle;
			if (ioctl(fd, DRM_IOCTL_MODE_ADDFB, &fc) < 0) { ok = 0; break; }
			fb_id_buf[i] = fc.fb_id;
			struct drm_mode_map_dumb md;
			memset(&md, 0, sizeof md);
			md.handle = cd.handle;
			if (ioctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &md) < 0) { ok = 0; break; }
			void *m = mmap(NULL, cd.size, PROT_READ | PROT_WRITE,
				       MAP_SHARED, fd, md.offset);
			if (m == MAP_FAILED) { ok = 0; break; }
			fb_buf[i] = m;
			for (size_t k = 0; k < cd.size / 4; k++) fb_buf[i][k] = BG;
		}
		if (!ok) {
			/* Retry loop: closing fd frees the dumb buffers but
			 * not these mappings, and leaked framebuffers are
			 * real RAM in the update ramdisk. */
			for (int i = 0; i < 2; i++)
				if (fb_buf[i]) { munmap(fb_buf[i], fb_size); fb_buf[i] = NULL; }
			close(fd);
			continue;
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
			for (int i = 0; i < 2; i++)
				{ munmap(fb_buf[i], fb_size); fb_buf[i] = NULL; }
			close(fd);
			continue;
		}
		drm_fd = fd;
		crtc_saved = crtc_id;
		con_saved = con_id;
		mode_saved = mode;
		scan_buf = 0;
		fb = fb_buf[1];	/* draw off-screen, present() flips it in */
		fprintf(stderr, "part-screen: %dx%d on card%d\n", fb_w, fb_h, n);
		return 0;	/* fd stays open: closing it frees the fb */
	}
	return -1;
}

/* Present the finished frame (in fb_buf[scan_buf ^ 1]). Page flip is
 * the path changxing60-screen uses on this panel; if the flip ioctl
 * fails or never completes, re-issue SETCRTC on the drawn buffer --
 * a modeset is the one transfer already proven to reach the panel
 * (the BG fill showed on #118-#122). Log the path once so the next
 * update's part-screen.log says which one carried the page. */
static void present(void)
{
	if (drm_fd < 0) return;
	if (flip_mode) {
		struct drm_mode_crtc_page_flip pf;
		memset(&pf, 0, sizeof pf);
		pf.crtc_id = crtc_saved;
		pf.fb_id = fb_id_buf[scan_buf ^ 1];
		pf.flags = DRM_MODE_PAGE_FLIP_EVENT;
		if (ioctl(drm_fd, DRM_IOCTL_MODE_PAGE_FLIP, &pf) == 0) {
			/* Wait for completion before drawing into the
			 * other buffer again (500 ms >> one vblank). */
			fd_set rfds;
			struct timeval tv = { 0, 500000 };
			FD_ZERO(&rfds);
			FD_SET(drm_fd, &rfds);
			if (select(drm_fd + 1, &rfds, NULL, NULL, &tv) > 0) {
				char buf[256];
				ssize_t n = read(drm_fd, buf, sizeof buf);
				for (ssize_t off = 0;
				     n > 0 && off + (ssize_t)sizeof(struct drm_event) <= n; ) {
					struct drm_event *e = (struct drm_event *)(buf + off);
					if (e->type == DRM_EVENT_FLIP_COMPLETE) {
						scan_buf ^= 1;
						fb = fb_buf[scan_buf ^ 1];
						if (!present_logged) {
							present_logged = 1;
							fprintf(stderr, "part-screen: presenting via page flip\n");
						}
						return;
					}
					if (e->length < sizeof(struct drm_event)) break;
					off += e->length;
				}
			}
			fprintf(stderr, "part-screen: page flip never completed, switching to SETCRTC present\n");
		} else {
			fprintf(stderr, "part-screen: page flip unavailable (%s), switching to SETCRTC present\n",
				strerror(errno));
		}
		flip_mode = 0;
	}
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
		if (!present_logged) {
			present_logged = 1;
			fprintf(stderr, "part-screen: presenting via SETCRTC\n");
		}
	} else if (!present_logged) {
		present_logged = 1;
		fprintf(stderr, "part-screen: present SETCRTC failed (%s), page may stay blind\n",
			strerror(errno));
	}
}

static int backlight_max(void)
{
	int done = 0;
	DIR *d = opendir("/sys/class/backlight");
	if (!d) return 0;
	struct dirent *e;
	while ((e = readdir(d))) {
		if (e->d_name[0] == '.') continue;
		char p[256], buf[32];
		snprintf(p, sizeof p, "/sys/class/backlight/%.60s/max_brightness", e->d_name);
		FILE *f = fopen(p, "r");
		if (!f) continue;
		if (!fgets(buf, sizeof buf, f)) { fclose(f); continue; }
		fclose(f);
		snprintf(p, sizeof p, "/sys/class/backlight/%.60s/brightness", e->d_name);
		f = fopen(p, "w");
		if (f) { fputs(buf, f); fclose(f); done = 1; }
	}
	closedir(d);
	return done;
}

/* Stage -> percent target. Displayed value eases toward it per frame and
 * never goes backwards, so a long stage still visibly advances at first
 * and the bar never jumps. */
static const int stage_target[6] = { 0, 10, 35, 55, 80, 100 };

static void parse_status(const char *status, int *stage, int *failed, long *elapsed)
{
	*failed = strncmp(status, "FAILED", 6) == 0;
	*stage = 0;
	if (status[0] >= '1' && status[0] <= '5' && status[1] == '/')
		*stage = status[0] - '0';
	*elapsed = -1;
	const char *e = strstr(status, "| elapsed ");
	if (e) {
		long v = strtol(e + 10, NULL, 10);
		if (v >= 0) *elapsed = v;
	}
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
	int stage, failed;
	long elapsed;
	parse_status(argv[3], &stage, &failed, &elapsed);
	if (elapsed < 0) elapsed = 84;
	unsigned tick = argc > 4 ? (unsigned)atoi(argv[4]) : 0;
	disp10 = argc > 5 ? atoi(argv[5]) * 10 : stage_target[stage] * 10;
	render(stage, failed, failed ? (stage ? stage : 3) : 0, elapsed, tick, argv[3]);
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
	 * no respawn, so retry here for 30 s like the shell card wait. */
	for (int i = 0;; i++) {
		if (drm_setup() == 0) {
			if (i)
				fprintf(stderr, "part-screen: DRM ready after %ds\n", i);
			break;
		}
		if (i >= 30) {
			fprintf(stderr, "part-screen: no sprd DRM card after 30s, update continues blind\n");
			return 1;
		}
		if (!i)
			fprintf(stderr, "part-screen: DRM not ready, retrying up to 30s\n");
		sleep(1);
	}
	/* The backlight node can probe after the DRM card: retry in
	 * the tick loop until it lands, or the panel stays dark with
	 * the Updating page drawn on it. */
	int bl_done = backlight_max();

	time_t start = time(NULL);
	time_t failed_since = 0;
	int last_stage = 0;
	long elapsed_shown = 0;

	for (unsigned tick = 0;; tick++) {
		if (!bl_done) bl_done = backlight_max();
		char status[160] = "";
		FILE *f = fopen("/run/part-status", "r");
		if (f) {
			if (!fgets(status, sizeof status, f)) status[0] = 0;
			fclose(f);
			status[strcspn(status, "\n")] = 0;
		}
		int stage, failed;
		long elapsed_file;
		parse_status(status, &stage, &failed, &elapsed_file);
		if (stage) last_stage = stage;
		/* Total cap, the painter's own fallback: part-update writes
		 * FAILED on its known failure paths (and the wrapper now
		 * covers the bare returns), but a wedged writer/dd/fsck
		 * writes nothing at all and this loop would hold DRM and
		 * full backlight for ever. A menu-6 update takes minutes;
		 * 30 min with no verdict is a failure, shown as one. The
		 * status file's mtime cannot be the test -- it only
		 * changes per stage, and the write stage alone runs for
		 * minutes with no rewrite. */
		if (!failed && time(NULL) - start >= 1800) {
			failed = 1;
			fprintf(stderr, "part-screen: no verdict after 1800s, treating as FAILED\n");
		}
		if (failed && !failed_since) {
			failed_since = time(NULL);
			fprintf(stderr, "part-screen: FAILED status seen at stage %d: %.100s\n",
				last_stage, status);
		}

		/* elapsed: trust the file when it carries one, else self-time;
		 * either way the shown value never goes backwards */
		long elapsed = (long)(time(NULL) - start);
		if (elapsed_file > elapsed) elapsed = elapsed_file;
		if (elapsed > elapsed_shown) elapsed_shown = elapsed;

		if (!failed) {
			int target10 = stage_target[stage] * 10;
			if (disp10 < target10) {
				int step = (target10 - disp10) / 8;
				if (step < 5) step = 5;
				disp10 += step;
				if (disp10 > target10) disp10 = target10;
			}
		}

		render(stage, failed, last_stage ? last_stage : 1,
		       elapsed_shown, tick, status);
		present();

		/* FAILED held long enough to read, then yield the panel:
		 * exiting closes the DRM fd and drops master. */
		if (failed && time(NULL) - failed_since >= 30) {
			fprintf(stderr, "part-screen: FAILED shown 30s, releasing panel\n");
			return 0;
		}
		usleep(500000);
	}
}
