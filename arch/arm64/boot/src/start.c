/* Startup policy, shared by the real entry point and the host test. */

/* At or below this charge, with a charger connected, the loader charges first instead of
   booting the system: the system's GPU never sleeps here and would drain the last percent.
   The charge is the same fused gauge/voltage estimate the charging screen shows. */
#define START_CHARGE_SOC_MAX    15

static void
start_payload(const struct payload_info *pi, int menu_requested)
{
	int usb_ready, stay = 0;

	logs_ram_only = pi->autoboot;
	lastlog_load();
	usb_ready = pi->usb_mode && usb_start();
	offmode_prepare_charging();
	if (!boot_ab_restored) boot_slot_keep();
	{
		int droid = boot_android_find();

		print("start: Android %s\n", droid == BOOT_ANDROID_REBOOT ? "restored, a reboot starts it" :
		    droid >= 0 ? (droid ? "in slot _b, offered in the boot menu" : "in slot _a, offered in the boot menu") :
		    "not found (the other slot or super is not Android)");
	}
	{
		int soc = offmode_percent();

		if (pi->autoboot && !menu_requested && (charger_shared.flags & LOADER_BATTERY_CHARGER_PRESENT) &&
		    soc >= 0 && soc <= START_CHARGE_SOC_MAX) {
			print("start: battery %d%% with a charger connected: charging first, volume up starts the system\n",
			    (uint64_t)(int64_t)soc);
			flush_log();
			offmode_charge(usb_ready);
		}
	}
	if (pi->autoboot && menu_requested) {
		switch (boot_menu(usb_ready)) {
		case BOOT_MENU_CHARGE:
			offmode_charge(usb_ready);
			break;
		case BOOT_MENU_FASTBOOT:
			stay = usb_ready;
			break;
		case BOOT_MENU_OFF:
			offmode_power_off();
			break;
		default:
			break;
		}
	}
	if (pi->autoboot) {
		smb5_apsd_kick(usb_ready);
	}

	if (!stay && (!usb_ready || pi->autoboot)) {
		if (usb_ready) {
			screen_quiet = 1;
			set_result("running", 0, 0);
		}
		if (!run_kernel(0, 0) && usb_ready) {
			set_result("not-started", 0, 0);
			compose_logs(NULL, 0);
		}
	}
	if (usb_ready) {
		flush_log();
		usb_command_loop();
	}
}
