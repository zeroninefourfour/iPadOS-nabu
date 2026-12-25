/*
 * /dev/hakios-touch: a queue of touch samples (see sys/board/input.h).
 */
#include <kern/clock.h>
#include <kern/locks.h>
#include <kern/thread_call.h>
#include <libkern/libkern.h>
#include <miscfs/devfs/devfs.h>
#include <sys/conf.h>
#include <sys/errno.h>
#include <sys/proc.h>
#include <sys/sysctl.h>
#include <sys/board/input.h>
#include <sys/board/display_fit.h>
#include <sys/systm.h>
#include <sys/uio.h>
#include <pexpert/pexpert.h>

#include "display_power.h"
#include "kernel.h"

SYSCTL_DECL(_kern_hakios);
static int orientation = -1;

/* An orientation sensor (SLPI accelerometer, slpi=1) sets it outright. */
void
hakios_orientation_set(int value)
{
	if (value >= 0 && value < 4)
		__atomic_store_n(&orientation, value, __ATOMIC_RELAXED);
}

int
hakios_orientation_get(void)
{
	return __atomic_load_n(&orientation, __ATOMIC_RELAXED);
}

int
hakios_orientation_advance(void)
{
	int previous = __atomic_load_n(&orientation, __ATOMIC_RELAXED);
	int next;

	do {
		next = previous < 0 ? 1 : (previous + 1) % 4;
	} while (!__atomic_compare_exchange_n(&orientation, &previous, next, false,
	    __ATOMIC_RELAXED, __ATOMIC_RELAXED));
	return next;
}

static int
sysctl_orientation SYSCTL_HANDLER_ARGS
{
#pragma unused(oidp, arg1, arg2)
	uint32_t enabled = 0;
	int value, changed = 0;

	if (!PE_parse_boot_argn("rotate", &enabled, sizeof(enabled)) || enabled != 1) {
		return ENOENT;
	}
	value = __atomic_load_n(&orientation, __ATOMIC_RELAXED);
	int error = sysctl_io_number(req, value, sizeof(value), &value, &changed);
	if (error || !changed) {
		return error;
	}
	if (value < 0 || value > 3) {
		return EINVAL;
	}
	__atomic_store_n(&orientation, value, __ATOMIC_RELAXED);
	return 0;
}

SYSCTL_PROC(_kern_hakios, OID_AUTO, orientation, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED,
    NULL, 0, sysctl_orientation, "I", "Device orientation: -1 unknown, 0 portrait, 1 landscape left, 2 upside-down, 3 landscape right");

/*
 * Shared hardware keyboard LED bitmask (bit 0 = Num Lock, bit 1 = Caps Lock, bit 2 = Scroll Lock).
 * Bit 31 (HAKIOS_KBD_LEDS_HOST) is set once backboardd pushes authoritative CapsLock/LED state so
 * local key-down toggling yields to iPadOS (preserving Caps Lock language-switch behavior).
 */
#define HAKIOS_KBD_LEDS_MASK    0x07u
#define HAKIOS_KBD_LEDS_CAPS    0x02u
#define HAKIOS_KBD_LEDS_HOST    0x80000000u
static uint32_t kbd_leds_state;

uint32_t
hakios_kbd_leds_get(void)
{
	return __atomic_load_n(&kbd_leds_state, __ATOMIC_ACQUIRE) & HAKIOS_KBD_LEDS_MASK;
}

uint32_t
hakios_kbd_leds_toggle_caps(void)
{
	uint32_t cur = __atomic_load_n(&kbd_leds_state, __ATOMIC_ACQUIRE);
	for (;;) {
		if ((cur & HAKIOS_KBD_LEDS_HOST) != 0) {
			return cur & HAKIOS_KBD_LEDS_MASK;
		}
		uint32_t next = cur ^ HAKIOS_KBD_LEDS_CAPS;
		if (__atomic_compare_exchange_n(&kbd_leds_state, &cur, next, false,
		    __ATOMIC_RELEASE, __ATOMIC_ACQUIRE)) {
			return next & HAKIOS_KBD_LEDS_MASK;
		}
	}
}

static int
sysctl_kbd_leds SYSCTL_HANDLER_ARGS
{
#pragma unused(oidp, arg1, arg2)
	uint32_t value = __atomic_load_n(&kbd_leds_state, __ATOMIC_ACQUIRE) & HAKIOS_KBD_LEDS_MASK;
	int changed = 0;
	int error = sysctl_io_number(req, value, sizeof(value), &value, &changed);
	if (error || !changed) {
		return error;
	}
	uint32_t stored = (value & HAKIOS_KBD_LEDS_MASK) | (value & HAKIOS_KBD_LEDS_HOST);
	__atomic_store_n(&kbd_leds_state, stored, __ATOMIC_RELEASE);
	return 0;
}

SYSCTL_PROC(_kern_hakios, OID_AUTO, kbd_leds, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED,
    NULL, 0, sysctl_kbd_leds, "IU", "Hardware keyboard LED mask (bit 0=Num, 1=Caps, 2=Scroll; bit 31=host sync)");

#define TOUCH_QUEUE     512

/*
 * Boot-arg touch_lat=1: for measuring how long a touch takes to reach the panel, a line for every
 * sample posted ("tl: p TYPE FINGER X Y at US", the time in microseconds of mach_absolute_time),
 * to be matched with the window server's lines about reading it (userland/src/inject.c), drawing
 * (eagl.c) and the display driver's about the frame (MiniIOMobileFramebuffer.cpp): see
 * tools/latency.py.
 */
static uint32_t touch_lat = 2;

extern void loader_log_line(const char *line);

/*
 * A "tl:" line, for the kernel's drivers: into the loader's log as it is written -- the kernel's own
 * log keeps only the last of a run, and a live look at the loader's (BENCH_FOLLOW) then misses nothing.
 */
void hakios_tl(const char *format, ...) __printflike(1, 2);

void
hakios_tl(const char *format, ...)
{
	char line[640];
	va_list list;
	int n;

	va_start(list, format);
	n = vsnprintf(line, sizeof(line), format, list);
	va_end(list);
	if (n >= (int)sizeof(line)) {
		line[sizeof(line) - 2] = '\n';
	}
	loader_log_line(line);
}

static bool
latency_lines(void)
{
	if (touch_lat == 2) {
		uint32_t on = 0;

		touch_lat = PE_parse_boot_argn("touch_lat", &on, sizeof(on)) && on != 0;
	}
	return touch_lat != 0;
}

static LCK_GRP_DECLARE(touch_lck_grp, "hakios-touch");
static LCK_MTX_DECLARE(touch_lock, &touch_lck_grp);

/* the application processor's RPMh command slots (DRV2, TCS0): the touch driver's, the Wi-Fi's and the memory vote's, one at a time */
static LCK_MTX_DECLARE(rpmh_slot_lock, &touch_lck_grp);
void hakios_rpmh_lock(void) { lck_mtx_lock(&rpmh_slot_lock); }
void hakios_rpmh_unlock(void) { lck_mtx_unlock(&rpmh_slot_lock); }
static struct hakios_touch touch_queue[TOUCH_QUEUE];
static uint32_t sleep_contacts;
static uint32_t touch_head, touch_tail;

/* Published once the presenter has resolved identity dimensions and fb* boot arguments. */
static struct hakios_display_fit touch_fit;
void hakios_touch_set_display(uint32_t w, uint32_t h, uint32_t pw, uint32_t ph);
void
hakios_touch_set_display(uint32_t w, uint32_t h, uint32_t pw, uint32_t ph)
{
	lck_mtx_lock(&touch_lock);
	touch_fit = hakios_display_fit_make(w, h, pw, ph);
	lck_mtx_unlock(&touch_lock);
}

/*
 * Boot-arg touch_exit=1: the way out when nothing else is at hand -- five fingers held on the
 * screen for a second and a half end the run, control goes back to the loader as when
 * loader_return_after expires (the USB oem stop and reboot commands do the same and always stay
 * available). Off by default: five contacts arrive during ordinary two-handed use and ended
 * sessions that were not meant to end. Only a driver's fingers count, not samples a program
 * writes to the device.
 */
#define EXIT_FINGERS    5
#define EXIT_HOLD_MS    1500

extern void hakios_end_run(const char *reason);
static thread_call_t exit_call;
static uint32_t fingers_down;

static void
exit_hold_elapsed(__unused thread_call_param_t p0, __unused thread_call_param_t p1)
{
	printf("\n--- %d fingers held on the screen for %d ms: back to the loader ---\n", EXIT_FINGERS, EXIT_HOLD_MS);
	hakios_end_run("touch stop");
}

/* With touch_lock held. */
static void
count_fingers(uint32_t type, uint32_t finger)
{
	int before = __builtin_popcount(fingers_down), now;
	uint64_t deadline;

	if (finger >= 32 || exit_call == NULL || (type != HAKIOS_TOUCH_DOWN && type != HAKIOS_TOUCH_UP)) {
		return;
	}
	if (type == HAKIOS_TOUCH_DOWN) {
		fingers_down |= 1u << finger;
	} else {
		fingers_down &= ~(1u << finger);
	}
	now = __builtin_popcount(fingers_down);
	if (now >= EXIT_FINGERS && before < EXIT_FINGERS) {
		clock_interval_to_deadline(EXIT_HOLD_MS, NSEC_PER_MSEC, &deadline);
		thread_call_enter_delayed(exit_call, deadline);
	} else if (now < EXIT_FINGERS && before >= EXIT_FINGERS) {
		thread_call_cancel(exit_call);
	}
}

static void
touch_post(uint32_t type, uint32_t finger, uint32_t x, uint32_t y, bool from_driver)
{
	struct hakios_touch *t;

	lck_mtx_lock(&touch_lock);

	if (type >= HAKIOS_TOUCH_DOWN && type <= HAKIOS_TOUCH_UP) {
		uint32_t bit = 1u << (finger & 31);
		if (type == HAKIOS_TOUCH_UP) {
			sleep_contacts &= ~bit;
		} else if (hakios_display_dark() || (sleep_contacts & bit)) {
			sleep_contacts |= bit;
			lck_mtx_unlock(&touch_lock);
			return;
		}
	}
	if (from_driver && type >= HAKIOS_TOUCH_DOWN && type <= HAKIOS_TOUCH_UP) {
		x = hakios_display_fit_touch(&touch_fit, x, 0);
		y = hakios_display_fit_touch(&touch_fit, y, 1);
	}
	if (touch_tail - touch_head == TOUCH_QUEUE) {
		touch_head++;
	}
	t = &touch_queue[touch_tail++ % TOUCH_QUEUE];
	t->time = mach_absolute_time();
	if (latency_lines()) {
		uint64_t ns;

		absolutetime_to_nanoseconds(t->time, &ns);
		hakios_tl("tl: p %u %u %u %u at %llu\n", type, finger, x, y, ns / 1000);
	}
	t->type = type;
	t->finger = finger;
	t->x = x > 65535 ? 65535 : x;
	t->y = y > 65535 ? 65535 : y;
	if (from_driver) {
		count_fingers(type, finger);
	}
	lck_mtx_unlock(&touch_lock);
	wakeup(&touch_queue);
}

/* when a finger last touched the screen, in absolute time */
uint64_t hakios_touch_last;

void
hakios_touch_post(uint32_t type, uint32_t finger, uint32_t x, uint32_t y)
{
	if (hakios_display_dark()) {
		if (type == HAKIOS_BUTTON_DOWN && finger == HAKIOS_BUTTON_LOCK) {
			hakios_sleep_note_wake(HAKIOS_WAKE_POWER_KEY);
		} else if (type == HAKIOS_COVER_STATE && finger == 0) {
			hakios_sleep_note_wake(HAKIOS_WAKE_COVER);
		} else if (type == HAKIOS_KEY_DOWN) {
			hakios_sleep_note_wake(HAKIOS_WAKE_KEYBOARD);
		}
	}
	hakios_touch_last = mach_absolute_time();
	touch_post(type, finger, x, y, true);
}

static int
touch_open(__unused dev_t dev, __unused int flags, __unused int devtype, __unused struct proc *p)
{
	return 0;
}

static int
touch_close(__unused dev_t dev, __unused int flags, __unused int devtype, __unused struct proc *p)
{
	return 0;
}

static int
touch_read(__unused dev_t dev, struct uio *uio, __unused int ioflag)
{
	struct hakios_touch t;
	int error = 0, moved = 0;

	lck_mtx_lock(&touch_lock);
again:
	while (touch_head == touch_tail) {
		error = msleep(&touch_queue, &touch_lock, PZERO | PCATCH, "hakios-touch", NULL);
		if (error) {
			lck_mtx_unlock(&touch_lock);
			return error;
		}
	}
	while (touch_head != touch_tail && uio_resid(uio) >= (user_ssize_t)sizeof(t)) {
		t = touch_queue[touch_head++ % TOUCH_QUEUE];
		if (t.type == HAKIOS_TOUCH_UP) sleep_contacts &= ~(1u << (t.finger & 31));
		if (hakios_display_dark() && (t.type == HAKIOS_TOUCH_DOWN || t.type == HAKIOS_TOUCH_MOVE)) {
			sleep_contacts |= 1u << (t.finger & 31);
			continue;
		}
		lck_mtx_unlock(&touch_lock);
		error = uiomove((caddr_t)&t, sizeof(t), uio);
		lck_mtx_lock(&touch_lock);
		if (error) {
			break;
		}
		moved++;
	}
	if (!moved && !error && uio_resid(uio) >= (user_ssize_t)sizeof(t)) goto again;
	lck_mtx_unlock(&touch_lock);
	return moved ? 0 : error;
}

static int
touch_write(__unused dev_t dev, struct uio *uio, __unused int ioflag)
{
	struct hakios_touch t;
	int error = 0;

	while (uio_resid(uio) >= (user_ssize_t)sizeof(t)) {
		error = uiomove((caddr_t)&t, sizeof(t), uio);
		if (error) {
			break;
		}
		if (t.type < HAKIOS_TOUCH_DOWN || t.type > HAKIOS_BUTTON_UP) {
			return EINVAL;
		}
		touch_post(t.type, t.finger, t.x, t.y, false);
	}
	return error;
}

static const struct cdevsw touch_cdevsw = {
	.d_open = touch_open, .d_close = touch_close, .d_read = touch_read, .d_write = touch_write,
	.d_ioctl = eno_ioctl, .d_stop = eno_stop, .d_reset = eno_reset, .d_select = eno_select,
	.d_mmap = eno_mmap, .d_strategy = eno_strat, .d_type = 0
};

void
hakios_input_init(void)
{
	int major = cdevsw_add(-1, &touch_cdevsw);

	if (major < 0 || devfs_make_node(makedev(major, 0), DEVFS_CHAR, UID_ROOT, GID_WHEEL, 0666, "hakios-touch") == NULL) {
		printf("hakios-touch: cannot create the device\n");
	}
	{
		uint32_t touch_exit = 0;

		if (PE_parse_boot_argn("touch_exit", &touch_exit, sizeof(touch_exit)) && touch_exit == 1)
			exit_call = thread_call_allocate(exit_hold_elapsed, NULL);
	}
}
