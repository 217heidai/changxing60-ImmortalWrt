/* part-screen -- animated "Updating" page for the offline (menu 6) update.
 *
 * The initramfs has no display stack loaded, so the panel keeps showing the
 * bootloader logo for the whole offline root replacement and looks hung.
 * part-screen.sh insmods the display modules (only on the update path) and
 * execs this: raw DRM dumb buffer like changxing60-screen, 8x16 font scaled
 * up, redrawn twice a second so the dots/spinner/bar visibly move. It only
 * reads /run/part-status; any failure exits quietly and the update proceeds
 * blind exactly as before. On success the update reboots under it. On
 * failure the FAILED frame is held ~30 s so it is seen, then the painter
 * exits and releases DRM master instead of covering the panel (and any
 * fbcon/rescue text) forever; the rescue console itself is on USB.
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
#include "../tools/screen/drm_min.h"
#include "../tools/screen/font8x16.h"

#define BG     0x00101418u
#define TEXT   0x00e6e6e6u
#define DIM    0x00949aa4u
#define ACCENT 0x0040a0ffu
#define BAD    0x00e05050u
#define BAR_BG 0x001c2430u

static u32 *fb;
static int fb_w, fb_h, fb_pitch;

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

static int text_w(int scale, const char *s) { return (int)strlen(s) * 8 * scale; }

static void draw_centered(int y, int scale, u32 color, const char *s)
{
	draw_text((fb_w - text_w(scale, s)) / 2, y, scale, color, s);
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
		struct drm_mode_create_dumb cd;
		memset(&cd, 0, sizeof cd);
		cd.width = fb_w; cd.height = fb_h; cd.bpp = 32;
		if (ioctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &cd) < 0) { close(fd); continue; }
		fb_pitch = cd.pitch;
		struct drm_mode_fb_cmd fc;
		memset(&fc, 0, sizeof fc);
		fc.width = fb_w; fc.height = fb_h; fc.pitch = fb_pitch;
		fc.bpp = 32; fc.depth = 24; fc.handle = cd.handle;
		if (ioctl(fd, DRM_IOCTL_MODE_ADDFB, &fc) < 0) { close(fd); continue; }
		struct drm_mode_map_dumb md;
		memset(&md, 0, sizeof md);
		md.handle = cd.handle;
		if (ioctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &md) < 0) { close(fd); continue; }
		void *m = mmap(NULL, cd.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, md.offset);
		if (m == MAP_FAILED) { close(fd); continue; }
		fb = m;
		for (size_t i = 0; i < cd.size / 4; i++) fb[i] = BG;

		struct drm_mode_crtc cr;
		memset(&cr, 0, sizeof cr);
		cr.crtc_id = crtc_id;
		cr.fb_id = fc.fb_id;
		cr.set_connectors_ptr = (u64)(uintptr_t)&con_id;
		cr.count_connectors = 1;
		cr.mode = mode;
		cr.mode_valid = 1;
		if (ioctl(fd, DRM_IOCTL_MODE_SETCRTC, &cr) < 0) {
			/* Retry loop: closing fd frees the dumb buffer but not
			 * this mapping, and 31 leaked framebuffers is real RAM
			 * in the update ramdisk. */
			munmap(m, cd.size);
			fb = NULL;
			close(fd);
			continue;
		}
		fprintf(stderr, "part-screen: %dx%d on card%d\n", fb_w, fb_h, n);
		return 0;	/* fd stays open: closing it frees the fb */
	}
	return -1;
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

int main(void)
{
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

	int short_side = fb_w < fb_h ? fb_w : fb_h;
	int big = short_side / 110;		/* "Updating" ~8 chars * 8px * big */
	if (big < 3) big = 3;
	if (big > 8) big = 8;
	int small = big > 4 ? 3 : 2;
	time_t start = time(NULL);
	time_t failed_since = 0;

	for (unsigned tick = 0;; tick++) {
		if (!bl_done) bl_done = backlight_max();
		char status[160] = "";
		FILE *f = fopen("/run/part-status", "r");
		if (f) {
			if (!fgets(status, sizeof status, f)) status[0] = 0;
			fclose(f);
			status[strcspn(status, "\n")] = 0;
		}
		int failed = strncmp(status, "FAILED", 6) == 0;
		if (failed && !failed_since)
			failed_since = time(NULL);
		int stage = 0;
		if (status[0] >= '1' && status[0] <= '5' && status[1] == '/')
			stage = status[0] - '0';

		for (int j = 0; j < fb_h; j++) {
			u32 *row = fb + (size_t)j * (fb_pitch / 4);
			for (int i = 0; i < fb_w; i++) row[i] = BG;
		}

		/* start high enough that the elapsed line fits: at 854x480
		 * (big=4, small=2) the stack ends at y=422 of 480 */
		int y = fb_h / 5;
		char title[32];
		if (failed)
			snprintf(title, sizeof title, "Update failed");
		else
			snprintf(title, sizeof title, "Updating%.*s", (int)(tick % 4), "...");
		draw_centered(y, big, failed ? BAD : TEXT, title);
		y += 16 * big + 16;
		draw_centered(y, small, DIM,
			      failed ? "rescue console on USB" : "do not power off");
		y += 16 * small + 24;

		/* spinner: 8 blocks in a ring, the lit one walks around */
		if (!failed) {
			static const int ring[8][2] = {
				{0,-2},{1,-1},{2,0},{1,1},{0,2},{-1,1},{-2,0},{-1,-1}
			};
			int cx = fb_w / 2, cy = y + 28, cell = 14;
			for (int i = 0; i < 8; i++) {
				int age = (tick - i) & 7;
				u32 col = age == 0 ? ACCENT : age < 3 ? DIM : BAR_BG;
				fill_rect(cx + ring[i][0] * cell - 5, cy + ring[i][1] * cell - 5,
					  10, 10, col);
			}
			y = cy + 48;
		}

		/* progress bar: stage n/5, plus a moving sheen so a long stage
		 * (the root write) still visibly moves */
		int bar_w = fb_w * 3 / 4, bar_x = (fb_w - bar_w) / 2, bar_h = 18;
		fill_rect(bar_x, y, bar_w, bar_h, BAR_BG);
		int fill = failed ? bar_w : bar_w * stage / 5;
		fill_rect(bar_x, y, fill, bar_h, failed ? BAD : ACCENT);
		if (!failed && stage < 5) {
			int sheen = bar_x + fill + (int)((tick * 24) % (unsigned)(bar_w - fill > 48 ? bar_w - fill - 48 : 1));
			fill_rect(sheen, y, 48, bar_h, DIM);
		}
		y += bar_h + 20;

		char line[192];
		snprintf(line, sizeof line, "%s", status[0] ? status : "preparing");
		if ((int)strlen(line) * 8 * small > fb_w - 16)
			line[(fb_w - 16) / (8 * small)] = 0;
		draw_centered(y, small, DIM, line);
		y += 16 * small + 12;
		snprintf(line, sizeof line, "elapsed %lds", (long)(time(NULL) - start));
		draw_centered(y, small, DIM, line);

		/* FAILED held long enough to read, then yield the panel:
		 * exiting closes the DRM fd and drops master. */
		if (failed && time(NULL) - failed_since >= 30) {
			fprintf(stderr, "part-screen: FAILED shown 30s, releasing panel\n");
			return 0;
		}
		usleep(500000);
	}
}
