/* Part of the loader (included by loader.c, not compiled alone): the menu shown when HakiOS starts. Volume moves, power chooses. */
/* ------------------------------------------------------------------------ */

#define BOOT_MENU_WINDOW_MS     3000
#define BOOT_MENU_PM_VOL_UP     0x0c5u
#define BOOT_MENU_SCAN_DOWN     0x02
#define BOOT_MENU_SCAN_POWER    0x0102
#define BOOT_MENU_RED           0x00e8170f
#define BOOT_MENU_PM_PON        0x008u
#define BOOT_MENU_PON_TYPE_REG  0x04
#define BOOT_MENU_PON_RT_STS    0x10
#define BOOT_MENU_PON_TYPE      0x01
#define BOOT_MENU_PON_GEN2      0x04
#define BOOT_MENU_PON_GEN2_PWR  0x01
#define BOOT_MENU_PON_HLOS      0x09
#define BOOT_MENU_PON_HLOS_PWR  0x80
#define BOOT_PON_RESTART_REASON 0x8f
#define BOOT_PON_REASON_MASK    0xfeu
#define BOOT_PON_REASON_FASTBOOT (2u << 1)

enum {
	BOOT_MENU_ACT_NONE, BOOT_MENU_ACT_UP, BOOT_MENU_ACT_DOWN, BOOT_MENU_ACT_SELECT
};

struct boot_menu_pwr {
	struct smb5_chan pon;
	uint8_t mask;
	int ready, live, last, down;
};

enum boot_menu_choice {
	BOOT_MENU_HAKIOS, BOOT_MENU_RESET, BOOT_MENU_CHARGE, BOOT_MENU_FASTBOOT, BOOT_MENU_OFF,
	BOOT_MENU_ANDROID, BOOT_MENU_COUNT
};

static const char *const boot_menu_items[BOOT_MENU_COUNT] = {
	"HAKIOS", "RESET DATA", "CHARGING", "FASTBOOT", "POWER OFF", "ANDROID"
};

#define BOOT_ANDROID_REBOOT 2
#define BOOT_LP_GEOMETRY_MAGIC 0x616c4467u
#define BOOT_ANDROID_MIN_RAMDISK (64u * 1024u)

static int boot_ab_restored;
static int boot_android = -1;
static int boot_menu_count = BOOT_MENU_COUNT - 1;
static uint8_t boot_android_buf[4096] __attribute__((aligned(4096)));

static uint32_t
boot_le32(const uint8_t *p)
{
	return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static int
boot_android_read(efi_block_io *bio, uint64_t offset)
{
	uint32_t bs = bio->media->block_size;

	if (bs == 0 || bs > sizeof(boot_android_buf) || offset % bs) return 0;
	return !EFI_ERROR(bio->read_blocks(bio, bio->media->media_id, offset / bs, bs, boot_android_buf));
}

static void
boot_slot_keep(void)
{
	struct ab_slot_result res;
	int active = ab_slot_active(BS);
	efi_block_io *boot = active < 0 ? NULL : partition_named(active ? "boot_b" : "boot_a");

	if (boot == NULL || !boot_android_read(boot, 0) || memcmp(boot_android_buf, "ANDROID!", 8)) return;
	uint32_t version = boot_le32(boot_android_buf + 40);
	if (boot_le32(boot_android_buf + (version >= 3 ? 12 : 16)) >= BOOT_ANDROID_MIN_RAMDISK) return;
	enum ab_slot_status st = ab_slot_keep(BS, active, &res);
	if (st != AB_SLOT_NOOP) print("bootmenu: HakiOS stays in slot %s: %d\n", active ? "_b" : "_a", (uint64_t)(int64_t)st);
}

static int
boot_android_find(void)
{
	if (boot_ab_restored) return BOOT_ANDROID_REBOOT;
	int active = ab_slot_active(BS);
	if (active < 0) return -1;
	int other = 1 - active;
	efi_block_io *boot = partition_named(other ? "boot_b" : "boot_a"), *super = partition_named("super");
	if (boot == NULL || super == NULL || !boot_android_read(boot, 0) || memcmp(boot_android_buf, "ANDROID!", 8)) return -1;
	uint32_t version = boot_le32(boot_android_buf + 40);
	uint32_t ramdisk = boot_le32(boot_android_buf + (version >= 3 ? 12 : 16));
	if (ramdisk < BOOT_ANDROID_MIN_RAMDISK) return -1;
	if (!boot_android_read(super, 4096) || boot_le32(boot_android_buf) != BOOT_LP_GEOMETRY_MAGIC) return -1;
	return other;
}

static void
boot_android_start(void)
{
	struct ab_slot_result res;

	if (boot_android != BOOT_ANDROID_REBOOT) {
		enum ab_slot_status st = ab_slot_switch(BS, boot_android, &res);
		print("bootmenu: Android in slot %s: %d (boot LUN %d)\n", boot_android ? "_b" : "_a", (uint64_t)(int64_t)st,
		    (uint64_t)res.boot_lun);
		if (st != AB_SLOT_RESTORED) return;
	}
	flush_log();
	ST->rt->reset_system(0, 0, 0, NULL);
}

static uint32_t
boot_menu_text_width(const char *t, uint32_t scale)
{
	uint32_t n = 0;

	while (t[n] != 0) n++;
	return n * 6 * scale;
}

static void
boot_menu_center(const char *t, uint32_t y, uint32_t scale, uint32_t color)
{
	offmode_text(t, SCREEN.width / 2 - boot_menu_text_width(t, scale) / 2, y, scale, color);
}

static void
boot_menu_disc(int32_t cx, int32_t cy, int32_t r, uint32_t color)
{
	for (int32_t dy = -r; dy <= r; dy++) {
		int32_t dx = 0;
		while ((dx + 1) * (dx + 1) + dy * dy <= r * r) dx++;
		if (cy + dy >= 0 && cx - dx >= 0) offmode_rect((uint32_t)(cx - dx), (uint32_t)(cy + dy), (uint32_t)(2 * dx + 1), 1, color);
	}
}

static void
boot_menu_mark(uint32_t cx, uint32_t top, uint32_t size)
{
	static const int16_t arch[2][4][2] = {
		{ { 44, 66 }, { 44, 54 }, { 53, 47 }, { 63, 47 } },
		{ { 63, 47 }, { 73, 47 }, { 82, 54 }, { 82, 66 } },
	};
	const uint32_t white = 0x00ffffff;
	int32_t ox = (int32_t)cx - (int32_t)size / 2, oy = (int32_t)top, s = (int32_t)size;
	int32_t pen = s * 7 / 128;
#define PX(h) (ox + (h) * s / 128)
#define PY(h) (oy + (h) * s / 128)
	for (int32_t h = 28; h <= 100; h++) boot_menu_disc(PX(44), PY(h), pen, white);
	for (int c = 0; c < 2; c++) {
		for (int32_t i = 0; i <= 48; i++) {
			int32_t t = i, u = 48 - i;
			int32_t x = (u * u * u * arch[c][0][0] + 3 * u * u * t * arch[c][1][0] + 3 * u * t * t * arch[c][2][0] +
			    t * t * t * arch[c][3][0]) / (48 * 48 * 48);
			int32_t y = (u * u * u * arch[c][0][1] + 3 * u * u * t * arch[c][1][1] + 3 * u * t * t * arch[c][2][1] +
			    t * t * t * arch[c][3][1]) / (48 * 48 * 48);
			boot_menu_disc(PX(x), PY(y), pen, white);
		}
	}
	for (int32_t h = 66; h <= 100; h++) boot_menu_disc(PX(82), PY(h), pen, white);
	boot_menu_disc(PX(91), PY(33), s * 9 / 128, BOOT_MENU_RED);
#undef PX
#undef PY
}

static uint32_t
boot_menu_scale(void)
{
	return SCREEN.width / 480 ? SCREEN.width / 480 : 1;
}

static uint32_t
boot_menu_header(void)
{
	uint32_t scale = boot_menu_scale(), logo = SCREEN.width / 5;
	uint32_t y = SCREEN.height / 2 - logo - 12 * scale * 4;

	memset((void *)(uintptr_t)SCREEN.base, 0, (size_t)SCREEN.stride * SCREEN.height);
	boot_menu_mark(SCREEN.width / 2, y, logo);
	y += logo + 4 * scale;
	boot_menu_center("HAKIOS", y, scale * 2, 0x00ffffff);
	return y + 12 * scale * 2;
}

static void
boot_menu_draw(int selected)
{
	const uint32_t white = 0x00ffffff, grey = 0x00808080, green = 0x0034c759;
	uint32_t scale = boot_menu_scale(), line = 12 * scale, cx = SCREEN.width / 2;
	uint32_t y = boot_menu_header();

	for (int i = 0; i < boot_menu_count; i++, y += line) {
		uint32_t w = boot_menu_text_width(boot_menu_items[i], scale);
		uint32_t color = i == selected ? (i == BOOT_MENU_RESET ? BOOT_MENU_RED : green) : white;
		if (i == selected) offmode_text(">", cx - w / 2 - 12 * scale, y, scale, color);
		offmode_text(boot_menu_items[i], cx - w / 2, y, scale, color);
	}
	y += line;
	boot_menu_center("VOL+/VOL- MOVE   POWER SELECT", y, scale, grey);
}

static struct smb5_chan
boot_menu_channel(uint32_t id)
{
	struct smb5_chan channel = { 0 };

	if (PLAT->spmi.core == 0 || PLAT->spmi.cnfg == 0 || PLAT->spmi.observer == 0) return channel;
	uint32_t n_ch = smb5_rd(PLAT->spmi.core + SMB5_ARB_FEATURES) & 0x7ffu;
	if (n_ch == 0 || n_ch > SMB5_ARB_MAX) n_ch = SMB5_ARB_MAX;
	for (uint32_t n = 0; n < n_ch; n++) {
		uint32_t ppid = (smb5_rd(PLAT->spmi.core + SMB5_ARB_CHANNEL(n)) >> 8) & 0xfffu;
		if (ppid != id) continue;
		uint32_t owner = smb5_rd(PLAT->spmi.cnfg + SMB5_ARB_OWNER(n)) & 7u;
		if (!channel.found || owner == PLAT->spmi.ee) {
			channel.found = 1;
			channel.owner = owner;
			channel.observer = PLAT->spmi.observer + SMB5_OBS_SYSTEM * PLAT->spmi.ee + SMB5_OBS_CHANNEL * n;
			channel.write = owner == PLAT->spmi.ee ? PLAT->spmi.channels + SMB5_WR_CHANNEL * n : 0;
		}
	}
	return channel;
}

static int
boot_fastboot_next(void)
{
	struct smb5_chan pon = boot_menu_channel(BOOT_MENU_PM_PON);
	uint8_t reason, now;

	if (pon.write == 0 || !smb5_read(&pon, BOOT_PON_RESTART_REASON, &reason, 1)) return 0;
	smb5_wr(pon.write + 0x10, (reason & ~BOOT_PON_REASON_MASK) | BOOT_PON_REASON_FASTBOOT);
	smb5_wr(pon.write, (uint32_t)BOOT_PON_RESTART_REASON << 4);
	if (!smb5_wait(pon.write) || !smb5_read(&pon, BOOT_PON_RESTART_REASON, &now, 1)) return 0;
	return (now & BOOT_PON_REASON_MASK) == BOOT_PON_REASON_FASTBOOT;
}

static struct smb5_chan boot_menu_vol_up;

static int
boot_menu_vol_up_held(void)
{
	uint8_t status;

	return smb5_read(&boot_menu_vol_up, 0x10, &status, 1) && !(status & 1u);
}

/* Draw/erase the on-screen hint while the menu key window is open: the window is
   only a few seconds and otherwise invisible, so nobody can time a press into it. */
static void
boot_menu_hint(int on)
{
	static const char hint[] = "VOL+ FOR MENU";
	uint32_t scale = boot_menu_scale(), w = (uint32_t)(sizeof(hint) - 1) * 6 * scale;
	uint32_t y = SCREEN.height - 30 * scale;

	if (SCREEN.base == 0) return;
	offmode_rect(0, y - 6 * scale, SCREEN.width, 20 * scale, 0x00000000);
	if (on)
		offmode_text(hint, SCREEN.width / 2 - w / 2, y, scale, 0x0034c759);
}

static int
boot_menu_requested(void)
{
	efi_simple_input *keys = ST->con_in;
	uint8_t id[2], config[7];
	int held = 0;
	uint64_t freq = READ_SYSREG(CNTFRQ_EL0), start = READ_SYSREG(CNTVCT_EL0);

	if (keys == NULL) return 0;
	boot_menu_vol_up = boot_menu_channel(BOOT_MENU_PM_VOL_UP);
	if (!smb5_read(&boot_menu_vol_up, 0x04, id, 2) || id[0] != 0x10 ||
	    (id[1] < 0x10 || id[1] > 0x13) || !smb5_read(&boot_menu_vol_up, 0x40, config, 7) ||
	    (config[0] & 3u) != 0 || (config[2] & 7u) >= 4 || !(config[6] & 0x80u)) {
		boot_menu_vol_up.found = 0;
		print("bootmenu: vol-up PMIC channel unusable, key events only\n");
	}
	boot_menu_hint(1);
	do {
		efi_input_key key;
		if (!EFI_ERROR(keys->read_key_stroke(keys, &key)) && key.scan_code == OFFMODE_SCAN_UP) {
			print("bootmenu: volume up key seen, showing the menu\n");
			return 1;
		}
		if (boot_menu_vol_up_held()) {
			if (++held == 2) {
				print("bootmenu: volume up held, showing the menu\n");
				return 1;
			}
		} else {
			held = 0;
		}
		BS->stall(10000);
	} while (READ_SYSREG(CNTVCT_EL0) - start < freq * BOOT_MENU_WINDOW_MS / 1000);
	boot_menu_hint(0);
	return 0;
}

static void
boot_menu_pwr_init(struct boot_menu_pwr *p)
{
	uint8_t id[2];

	memset(p, 0, sizeof(*p));
	p->last = -1;
	p->pon = boot_menu_channel(BOOT_MENU_PM_PON);
	if (!p->pon.found || !smb5_read(&p->pon, BOOT_MENU_PON_TYPE_REG, id, 2) || id[0] != BOOT_MENU_PON_TYPE) return;
	if (id[1] == BOOT_MENU_PON_GEN2) p->mask = BOOT_MENU_PON_GEN2_PWR;
	else if (id[1] == BOOT_MENU_PON_HLOS) p->mask = BOOT_MENU_PON_HLOS_PWR;
	else return;
	p->ready = 1;
}

static int
boot_menu_pwr_poll(struct boot_menu_pwr *p)
{
	uint8_t status;

	if (!p->ready || !smb5_read(&p->pon, BOOT_MENU_PON_RT_STS, &status, 1)) return 0;
	int pressed = (status & p->mask) != 0;
	int steady = pressed == p->last;
	p->last = pressed;
	if (!steady) return 0;
	if (!p->live) {
		if (!pressed) p->live = 1;
		return 0;
	}
	if (pressed == p->down) return 0;
	p->down = pressed;
	return pressed;
}

static int
boot_menu_poll(efi_simple_input *keys, struct boot_menu_pwr *pwr)
{
	efi_input_key key;

	if (boot_menu_pwr_poll(pwr)) return BOOT_MENU_ACT_SELECT;
	if (!EFI_ERROR(keys->read_key_stroke(keys, &key))) {
		if (key.scan_code == OFFMODE_SCAN_UP) return BOOT_MENU_ACT_UP;
		if (key.scan_code == BOOT_MENU_SCAN_DOWN) return BOOT_MENU_ACT_DOWN;
		if (key.scan_code == BOOT_MENU_SCAN_POWER) return BOOT_MENU_ACT_SELECT;
	}
	return BOOT_MENU_ACT_NONE;
}

static int
boot_menu_key(efi_simple_input *keys, struct boot_menu_pwr *pwr, int with_usb)
{
	for (;;) {
		int act = boot_menu_poll(keys, pwr);
		if (act != BOOT_MENU_ACT_NONE) return act;
		if (with_usb) usb_poll_command();
		if (wdt_armed) wdt_pet();
		BS->stall(20000);
	}
}

static int
boot_menu_confirm_reset(efi_simple_input *keys, struct boot_menu_pwr *pwr, int with_usb)
{
	uint32_t scale = boot_menu_scale(), line = 12 * scale;
	uint32_t y = boot_menu_header();

	boot_menu_center("ERASE ALL DATA?", y, scale, BOOT_MENU_RED);
	boot_menu_center("APPS, SETTINGS AND FILES WILL BE GONE", y + line, scale, 0x00ffffff);
	boot_menu_center("POWER ERASE   VOL BACK", y + 3 * line, scale, 0x00808080);
	return boot_menu_key(keys, pwr, with_usb) == BOOT_MENU_ACT_SELECT;
}

static enum boot_menu_choice
boot_menu(int with_usb)
{
	efi_simple_input *keys = ST->con_in;
	struct boot_menu_pwr pwr;
	int selected = BOOT_MENU_HAKIOS, shown = -1, opening = 1;

	if (SCREEN.base == 0 || keys == NULL) return BOOT_MENU_HAKIOS;
	boot_android = boot_android_find();
	boot_menu_count = boot_android >= 0 ? BOOT_MENU_COUNT : BOOT_MENU_COUNT - 1;
	print("bootmenu: Android %s\n", boot_android == BOOT_ANDROID_REBOOT ? "after a reboot (dual boot)" :
	    boot_android == 0 ? "in slot _a" : boot_android == 1 ? "in slot _b" : "not found");
	boot_menu_pwr_init(&pwr);
	screen_quiet = 1;
	for (;;) {
		int act = boot_menu_poll(keys, &pwr);

		if (opening) {
			if (act == BOOT_MENU_ACT_UP) act = BOOT_MENU_ACT_NONE;
			else if (!boot_menu_vol_up_held()) opening = 0;
		}
		if (act != BOOT_MENU_ACT_NONE) {
			if (act == BOOT_MENU_ACT_SELECT) {
				if (selected != BOOT_MENU_RESET || boot_menu_confirm_reset(keys, &pwr, with_usb)) break;
			} else if (act == BOOT_MENU_ACT_UP) {
				selected = (selected + boot_menu_count - 1) % boot_menu_count;
			} else if (act == BOOT_MENU_ACT_DOWN) {
				selected = (selected + 1) % boot_menu_count;
			}
			shown = -1;
		}
		if (shown != selected) {
			boot_menu_draw(selected);
			shown = selected;
		}
		if (with_usb) usb_poll_command();
		if (wdt_armed) wdt_pet();
		BS->stall(20000);
	}
	memset((void *)(uintptr_t)SCREEN.base, 0, (size_t)SCREEN.stride * SCREEN.height);
	screen_quiet = 0;
	print("bootmenu: %s\n", boot_menu_items[selected]);
	if (selected == BOOT_MENU_RESET) dsu_hfs_wipe = 1;
	if (selected == BOOT_MENU_ANDROID) boot_android_start();
	return selected == BOOT_MENU_RESET || selected == BOOT_MENU_ANDROID ? BOOT_MENU_HAKIOS :
	    (enum boot_menu_choice)selected;
}
