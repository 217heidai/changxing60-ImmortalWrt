/* Host-side check for the brightness / power-key state machine in changxing60-screen.c.
 *
 * The power-key path cannot be exercised on the host any other way: --dump returns before the
 * backlight is touched, and the real path needs /dev/dri/card0 and a writable
 * /sys/class/backlight entry, neither of which exists off the device. The state file is the part
 * worth pinning down -- a level that comes back wrong after a reboot is exactly the bug this
 * feature was added to remove, and it is silent. Not part of the device build.
 *
 *   usage: test-backlight        (exit 0 = all checks passed)
 *
 * The whole program is compiled in, with its main() renamed, so the test drives the real
 * handle_key()/menu_tick()/idle_tick()/backlight_load()/backlight_save() rather than a copy
 * of them. Current semantics being pinned:
 *   - brightness steps are 100/75/50/25, walked by the volume keys, stopping at both ends
 *     (there is no "off" step; only the power key blanks, keeping the step);
 *   - the power key acts on release, so a hold can open the power menu instead: holding
 *     >= MENU_HOLD_MS opens it (that release confirms nothing), volume keys move the
 *     selection, a short power press confirms, MENU_TIMEOUT_MS without a key cancels;
 *   - the idle blank runs on monotonic seconds (bl_idle_seen vs mono_ms()/1000), never
 *     wall clock, and waking restores the kept step without stepping it.
 */
#define main changxing60_screen_main
#include "changxing60-screen.c"
#undef main

static const char *state = "/tmp/changxing60-bl-test/backlight";
static int fails;

static void expect(int got, int want, const char *what)
{
	if (got != want) { fprintf(stderr, "FAIL %-38s got %d want %d\n", what, got, want); fails++; }
	else fprintf(stderr, "ok   %-38s %d\n", what, got);
}

/* Put CONTENTS in the state file (NULL removes it) and point the program at it. */
static void state_file(const char *contents)
{
	mkdir("/tmp/changxing60-bl-test", 0755);
	strcpy(bl_state, state);
	if (!contents) { unlink(state); return; }
	FILE *f = fopen(state, "w");
	if (!f) { perror("state_file"); exit(2); }
	fputs(contents, f);
	fclose(f);
}

/* What the program's value is after reading the state file. */
static void load(void)
{
	bl_index = 0;                  /* what a fresh process starts at */
	backlight_load();
}

/* The number currently stored, or -1 if there is no usable file. */
static int stored(void)
{
	FILE *f = fopen(state, "r");
	int v = -1;
	if (!f) return -1;
	if (fscanf(f, "%d", &v) != 1) v = -1;
	fclose(f);
	return v;
}

/* Back to a freshly-started, lit panel: no menu, no pending hold, no idle blank. */
static void reset(void)
{
	menu_on = 0;
	menu_sel = 0;
	menu_busy = 0;
	menu_was_dark = 0;
	menu_was_screen_on = 1;
	action_until_ms = 0;
	action_started_ms = 0;
	action_is_toggle = 0;
	closed_seen = 0;
	ux_force_closed = 0;
	pwr_down_ms = 0;
	pwr_long_fired = 0;
	bl_idle_dark = 0;
	bl_idle_s = 0;
	screen_on = 1;
	bl_index = 0;
}

/* A short power press: down, then up again well inside MENU_HOLD_MS. The action
 * (blank / wake / menu confirm) must happen on the release, not the press. */
static void short_power(void)
{
	handle_key(KEY_POWER, 1);
	handle_key(KEY_POWER, 0);
}

/* Hold power past MENU_HOLD_MS without sleeping: backdate the press, then let the
 * loop tick that would have fired on the device open the menu. */
static void long_power(void)
{
	handle_key(KEY_POWER, 1);
	pwr_down_ms = mono_ms() - MENU_HOLD_MS - 100;
	menu_tick();
	handle_key(KEY_POWER, 0);      /* the release after a hold confirms nothing */
}

int main(void)
{
	/* No state file (first boot after the update): full brightness, never dark. */
	reset();
	state_file(NULL);
	load();
	expect(bl_levels[bl_index], 100, "no file -> full brightness");

	/* Every step survives the round trip, and screen_on follows the step
	 * (no step is "off" any more, so it is always on). */
	for (int i = 0; i < BL_N; i++) {
		char what[64];
		reset();
		state_file(NULL);
		bl_index = i;
		backlight_apply();
		int on = screen_on;
		backlight_save();
		load();
		snprintf(what, sizeof what, "step %d saved", bl_levels[i]);
		expect(bl_levels[bl_index], bl_levels[i], what);
		snprintf(what, sizeof what, "step %d screen_on", bl_levels[i]);
		expect(on, 1, what);
		/* the file is meant to be human-readable: a bare number, no units */
		snprintf(what, sizeof what, "step %d bare number", bl_levels[i]);
		expect(stored(), bl_levels[i], what);
	}

	/* A level the cycle cannot reach is refused rather than adopted; a saved
	 * legacy "off" (0) lands on the darkest step, not on a blank panel. */
	reset();
	state_file("7\n");
	load();
	expect(bl_levels[bl_index], 100, "unknown saved level -> default");
	state_file("0\n");
	load();
	expect(bl_levels[bl_index], 25, "saved legacy off -> darkest step");
	state_file("25\n");
	load();
	expect(bl_levels[bl_index], 25, "saved level is honoured");
	/* An empty file (a crash between open and write) is not a level. */
	state_file("");
	load();
	expect(bl_levels[bl_index], 100, "empty file -> default");

	/* Volume keys walk 100/75/50/25 and stop at both ends: volume-down never
	 * blanks the panel, volume-up never wraps. Each step is persisted. */
	reset();
	state_file(NULL);
	handle_key(KEY_VOLUMEDOWN, 1);
	expect(bl_levels[bl_index], 75, "volume down 100 -> 75");
	expect(stored(), 75, "volume step is persisted");
	handle_key(KEY_VOLUMEDOWN, 1);
	expect(bl_levels[bl_index], 50, "volume down 75 -> 50");
	handle_key(KEY_VOLUMEDOWN, 1);
	expect(bl_levels[bl_index], 25, "volume down 50 -> 25 (floor)");
	handle_key(KEY_VOLUMEDOWN, 1);
	expect(bl_levels[bl_index], 25, "volume down stops at floor");
	expect(bl_idle_dark, 0, "volume down never blanks");
	handle_key(KEY_VOLUMEUP, 1);
	expect(bl_levels[bl_index], 50, "volume up 25 -> 50");
	handle_key(KEY_VOLUMEUP, 1);
	handle_key(KEY_VOLUMEUP, 1);
	expect(bl_levels[bl_index], 100, "volume up back to full");
	handle_key(KEY_VOLUMEUP, 1);
	expect(bl_levels[bl_index], 100, "volume up stops at full");
	/* Releases and autorepeat must not move it: a held key would otherwise
	 * race through the steps, and gpio-keys does emit autorepeat. */
	handle_key(KEY_VOLUMEDOWN, 0);
	handle_key(KEY_VOLUMEDOWN, 2);
	handle_key(KEY_VOLUMEUP, 0);
	handle_key(KEY_VOLUMEUP, 2);
	expect(bl_levels[bl_index], 100, "volume release/autorepeat ignored");

	/* Short power press toggles blank/wake at the kept step, acting on
	 * release: the press alone must do neither. */
	reset();
	state_file("50\n");
	load();
	handle_key(KEY_POWER, 1);
	expect(bl_idle_dark, 0, "power press alone does not blank");
	handle_key(KEY_POWER, 2);      /* autorepeat while held */
	expect(bl_idle_dark, 0, "power autorepeat ignored");
	handle_key(KEY_POWER, 0);
	expect(bl_idle_dark, 1, "power release blanks");
	expect(bl_levels[bl_index], 50, "blank keeps the step");
	expect(stored(), 50, "blank does not rewrite the state file");
	/* While dark, volume keys are ignored (pocket press must not light it,
	 * nor silently change the step it will wake at). */
	handle_key(KEY_VOLUMEUP, 1);
	handle_key(KEY_VOLUMEDOWN, 1);
	expect(bl_levels[bl_index], 50, "volume ignored while dark");
	expect(bl_idle_dark, 1, "volume does not wake");
	handle_key(KEY_POWER, 1);
	expect(bl_idle_dark, 1, "wake press alone does not wake");
	handle_key(KEY_POWER, 0);
	expect(bl_idle_dark, 0, "wake release lights the panel");
	expect(bl_levels[bl_index], 50, "wake restores the kept step");
	expect(stored(), 50, "wake does not rewrite the state file");

	/* Long hold opens the menu; its release confirms nothing. Volume keys
	 * move the selection (wrapping) without touching brightness, and a short
	 * power press confirms -- Cancel here, so nothing is executed. */
	reset();
	state_file("75\n");
	load();
	long_power();
	expect(menu_on, 1, "long hold opens the menu");
	expect(menu_sel, 0, "menu opens on first item");
	expect(menu_busy, 0, "hold release confirms nothing");
	expect(bl_idle_dark, 0, "menu does not blank the panel");
	handle_key(KEY_VOLUMEDOWN, 1);
	expect(menu_sel, 1, "menu volume down moves selection");
	handle_key(KEY_VOLUMEUP, 1);
	expect(menu_sel, 0, "menu volume up moves selection");
	handle_key(KEY_VOLUMEUP, 1);
	expect(menu_sel, MENU_N - 1, "menu selection wraps to Cancel");
	expect(bl_levels[bl_index], 75, "menu volume keys keep brightness");
	expect(stored(), 75, "menu volume keys keep state file");
	/* The idle timer must not darken a menu that is being read. */
	bl_idle_s = 60;
	bl_idle_seen = mono_ms() / 1000 - 3600;
	idle_tick();
	expect(bl_idle_dark, 0, "idle does not darken the menu");
	bl_idle_s = 0;
	short_power();                 /* confirm Cancel */
	expect(menu_on, 0, "short press confirms Cancel, menu closes");
	expect(menu_busy, 0, "Cancel runs no command");

	/* Menu timeout cancels it; a hold that somehow releases without a tick
	 * must not blank the panel either. */
	reset();
	state_file(NULL);
	long_power();
	expect(menu_on, 1, "menu reopened for timeout check");
	menu_until_ms = mono_ms() - 1;
	menu_tick();
	expect(menu_on, 0, "menu closes on timeout");
	expect(bl_idle_dark, 0, "lit menu timeout stays lit");
	handle_key(KEY_POWER, 1);
	pwr_down_ms = mono_ms() - MENU_HOLD_MS - 100;
	handle_key(KEY_POWER, 0);      /* release with no menu_tick in between */
	expect(menu_on, 0, "unticked hold opens no menu");
	expect(bl_idle_dark, 0, "unticked hold does not blank");

	/* A long hold while dark wakes into the menu; timeout and Cancel
	 * return to dark instead of leaving the panel lit. */
	reset();
	state_file(NULL);
	bl_idle_dark = 1;
	long_power();
	expect(menu_on, 1, "long hold while dark opens menu");
	expect(bl_idle_dark, 0, "long hold while dark wakes panel");
	menu_until_ms = mono_ms() - 1;
	menu_tick();
	expect(menu_on, 0, "dark menu closes on timeout");
	expect(bl_idle_dark, 1, "dark menu timeout re-darkens");
	expect(screen_on, 1, "dark menu timeout keeps screen_on");
	bl_idle_dark = 1;
	long_power();
	menu_sel = MENU_N - 1;
	short_power();                 /* confirm Cancel */
	expect(menu_on, 0, "dark menu Cancel closes");
	expect(bl_idle_dark, 1, "dark menu Cancel re-darkens");
	/* Network-closed dark (screen_on=0) restores that exact state. */
	reset();
	screen_on = 0;
	bl_idle_dark = 1;
	long_power();
	expect(screen_on, 1, "closed menu wakes panel");
	menu_until_ms = mono_ms() - 1;
	menu_tick();
	expect(screen_on, 0, "closed menu timeout restores screen_on=0");
	expect(bl_idle_dark, 1, "closed menu timeout re-darkens");

	/* --- idle blank (monotonic) -------------------------------------------
	 * The page goes dark once nobody has pressed a key for a while, and comes
	 * back at the step it was left on. bl_idle_seen is monotonic seconds:
	 * seeding it from wall clock (time(NULL)) would put it ~1.7e9 ahead of
	 * mono_ms()/1000 and the blank would never fire. */
	reset();
	state_file("100\n");
	load();
	bl_idle_s = 60;
	bl_idle_seen = mono_ms() / 1000 - 10;           /* not yet */
	idle_tick();
	expect(bl_idle_dark, 0, "idle: not dark before the timeout");
	bl_idle_seen = mono_ms() / 1000 - 61;           /* overdue */
	idle_tick();
	expect(bl_idle_dark, 1, "idle: dark after the timeout");
	expect(bl_levels[bl_index], 100, "idle: step unchanged");
	expect(stored(), 100, "idle: state file unchanged");
	expect(screen_on, 1, "idle: screen_on unchanged (step kept)");
	/* The waking press restores the page, does not step the brightness, and
	 * re-arms the timer from the monotonic clock. */
	short_power();
	expect(bl_idle_dark, 0, "wake: back on");
	expect(bl_levels[bl_index], 100, "wake: step not changed by waking press");
	expect(stored(), 100, "wake: state file still unchanged");
	expect(bl_idle_seen >= mono_ms() / 1000 - 2 &&
	       bl_idle_seen <= mono_ms() / 1000, 1,
	       "idle: key stamps monotonic seconds");
	idle_tick();
	expect(bl_idle_dark, 0, "idle: wake re-arms the timer");
	/* A volume key also re-arms it, in monotonic seconds. */
	bl_idle_seen = mono_ms() / 1000 - 3600;
	handle_key(KEY_VOLUMEDOWN, 1);
	expect(bl_idle_seen >= mono_ms() / 1000 - 2, 1,
	       "idle: volume key stamps monotonic seconds");
	idle_tick();
	expect(bl_idle_dark, 0, "idle: volume key re-arms the timer");

	/* Disabled (the shipped default) means the timer never fires. */
	reset();
	bl_idle_s = 0;
	bl_idle_seen = mono_ms() / 1000 - 100000;
	idle_tick();
	expect(bl_idle_dark, 0, "idle: 0 disables the timer");

	/* idle_config() reads the file and the environment, and the environment wins. */
	mkdir("/tmp/changxing60-bl-test", 0755);
	FILE *cf = fopen("/tmp/changxing60-bl-test/panel-idle", "w");
	if (cf) { fputs("120\n", cf); fclose(cf); }
	bl_idle_s = 0;
	idle_config();                                  /* no env: the file is not where the code looks */
	expect(bl_idle_s, 0, "idle: /etc path not shadowed by the test");
	putenv((char *)"CHANGXING60_PANEL_IDLE=45");
	bl_idle_s = 0;
	idle_config();
	expect(bl_idle_s, 45, "idle: env override honoured");
	/* An explicit 0 is authoritative off -- and it has to win even when the file above asked for
	 * 120 s, or there is no way to disable the timer without editing the file first. */
	putenv((char *)"CHANGXING60_PANEL_IDLE=0");
	bl_idle_s = 7;
	idle_config();
	expect(bl_idle_s, 0, "idle: env 0 turns it off even so");
	bl_idle_s = 0;

	/* Rates: dark/menu time must not average into the first lit sample.
	 * rates_reset() drops the baseline, so the next update only re-arms. */
	reset();
	wan_rx = 1000000; wan_tx = 500000;
	rates_reset();
	update_rates();
	expect(rate_down_mbps, 0, "rate: baseline sample is 0");
	wan_rx += 1250000; wan_tx += 625000;
	usleep(210000);
	update_rates();
	expect(rate_down_mbps > 0, 1, "rate: lit interval measured");
	rates_reset();
	expect(rate_down_mbps, 0, "rate: reset clears value");
	wan_rx += 125000000;          /* traffic that passed while dark */
	update_rates();
	expect(rate_down_mbps, 0, "rate: dark traffic not averaged in");

	/* --- review44 regressions ------------------------------------------- */
	/* Queued events keep their own timing: a 1 s hold drained late is
	 * a hold (no blank), a 100 ms press drained late is a press. */
	reset();
	handle_key_at(KEY_POWER, 1, mono_ms() - 2000);
	handle_key_at(KEY_POWER, 0, mono_ms() - 1000);
	expect(bl_idle_dark, 0, "queued long hold does not blank");
	handle_key_at(KEY_POWER, 1, mono_ms() - 2000);
	handle_key_at(KEY_POWER, 0, mono_ms() - 1900);
	expect(bl_idle_dark, 1, "queued short press still toggles");

	/* Lost release: the press is forgotten after the cap, but a late
	 * release still confirms nothing. */
	reset();
	long_power();
	pwr_down_ms = mono_ms() - 6000;
	menu_tick();
	expect(pwr_down_ms == 0, 1, "lost release: press forgotten");
	expect(pwr_long_fired, 1, "lost release: long_fired retained");

	/* In-flight action: confirming again spawns nothing, busy shown,
	 * menu keeps its normal 15 s timeout (not the action deadline);
	 * Cancel still closes. */
	reset();
	long_power();
	action_until_ms = mono_ms() + 200000;
	menu_sel = 1;                   /* Power off */
	short_power();
	expect(menu_busy, 1, "in-flight: confirm blocked, busy shown");
	expect(menu_until_ms > mono_ms() && menu_until_ms <= mono_ms() + MENU_TIMEOUT_MS, 1, "in-flight: menu timeout normal");
	menu_sel = MENU_N - 1;
	short_power();
	expect(menu_on, 0, "in-flight: Cancel still closes menu");

	/* Toggle busy: no progress file and grace past = done, even though
	 * the cap deadline is far away (working... must not linger). */
	reset();
	action_is_toggle = 1;
	action_started_ms = mono_ms() - 10000;
	action_until_ms = mono_ms() + 170000;
	expect(action_busy(mono_ms()), 0, "toggle done: not busy");
	action_started_ms = mono_ms();
	expect(action_busy(mono_ms()), 1, "toggle grace: busy");

	/* External close edge sampled before the wake key: wake is not
	 * re-blanked by the edge that was already there. */
	reset();
	ux_force_closed = 1;
	closed_edge_tick();
	expect(bl_idle_dark, 1, "external close blanks");
	short_power();                  /* wake to look */
	expect(bl_idle_dark, 0, "wake after external close lights");
	closed_edge_tick();
	expect(bl_idle_dark, 0, "wake not re-blanked by old edge");
	ux_force_closed = 0;
	closed_seen = 0;

	/* Truncated command output is data, not failure. */
	{
		char buf[16];
		int ok = run_cmd_all("printf abc; printf 'xxxxxxxxxxxxxxxxxxxx'; sleep 2",
				     buf, sizeof buf);
		expect(ok, 1, "truncated output accepted");
		expect((int)strlen(buf), 15, "truncated output fills buffer");
	}

	/* Traffic cache survives an unreadable ledger. */
	traffic_today_gb = 1.23;
	traffic_month_gb = 4.56;
	read_traffic();
	expect(traffic_today_gb == 1.23 || traffic_today_gb != 0, 1,
	       "traffic not reset on missing ledger");

	if (fails) fprintf(stderr, "%d FAILED\n", fails);
	else fprintf(stderr, "all passed\n");
	return fails ? 1 : 0;
}
