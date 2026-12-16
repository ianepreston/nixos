# UPS monitoring (NUT)

Every server runs `upsmon` as a pure netclient against two UPS masters; the
Nix side is `modules/system/nut-client.nix`. This runbook covers the
pfSense-side configuration that Nix does not render, and how to repair the
pfSense NUT package when it breaks.

## Topology

- UPS-A → Synology NAS (laconia). DSM is the NUT master.
- UPS-B → pfSense router (behemoth, 192.168.10.1). The pfSense NUT package
  is the master; its UPS is `UPSA`.
- Every server monitors both masters as a secondary.

The router UPS feeds the servers' PSUs; the NAS UPS doesn't, but its low
battery still drives a server shutdown. The `powerValue` split that encodes
this, and the NOCOMM tuning, are explained beside the declarations in
`modules/system/nut-client.nix`. Rationale for the topology: #82.

## pfSense one-time setup

Out-of-band; nothing here is in Nix.

1. Services → UPS → UPS Settings → Advanced → upsd.conf, add:

   ```text
   LISTEN 192.168.10.1 3493
   ```

   The default is loopback-only; the GUI has no "listen interface" field,
   only the advanced free-form text block.
2. Add an `upsmon` user with the generated password in the upsd.users
   advanced section. The password is the sops secret `nut/router_password`
   (`task secrets:secret APP=nut KEY=router_password`).
3. Firewall → Rules → LAN → allow TCP/3493 from 192.168.10.10 (or the server
   VLAN) to the LAN address. The default LAN→any rule may already cover this;
   verify from a server with `nc -z 192.168.10.1 3493`.

The NAS side needs no per-user setup: DSM hardcodes its Network UPS Server
user to `monuser` / `secret` and does not expose rotating it in the UI.

## Why the pfSense NUT package breaks

The package's generated `/usr/local/etc/rc.d/nut.sh` is neither idempotent
nor checked (#643):

```sh
rc_start() {
        /usr/bin/killall -q -9 upsmon upsd upsdrvctl usbhid-ups
        /usr/local/sbin/upsdrvctl start &   # backgrounded, unchecked
        /usr/local/sbin/upsd -u root        # races the driver
        sleep 1
        /usr/local/sbin/upsmon
}
```

pfSense re-runs it on every "Restarting packages" (each WAN link flap via
`rc.newwanip`) and twice during boot. A second invocation `killall -9`s a
*healthy* set, and whatever loses the ensuing race stays dead. upsd's and the
driver's early startup errors go to stderr, which `/rc.start_packages`
discards, so the failure is silent. It shows up in three shapes:

- driver dead, upsd alive → `LIST VAR UPSA` = ERR DRIVER-NOT-CONNECTED
- upsd dead, upsmon alive → connection refused
- both dead

### Alerts

All three shapes take the same repair, so the vmalert rules in
`modules/system/victoriametrics.nix` (`UpsMasterNutBroken`,
`UpsNoCommunication`) deliberately do not tell them apart. They split on the
axis that changes the response, whether behemoth itself is reachable, using
the `snmp_pfsense` scrape. That scrape runs only where it is configured
(#728); on a host without SNMP series every shape lands in
`UpsNoCommunication`. Communications loss is alerted on this way rather than
through upsmon SHUTDOWN actions.

## Manual repair

Escalate; don't lead with the hammer. Probe with `upsc UPSA` (exits 1 on
every shape above) between steps:

```sh
ssh behemoth /usr/local/sbin/upsdrvctl start     # driver-only: repairs in place
ssh behemoth /usr/local/etc/rc.d/nut.sh restart  # upsd dead too
ssh behemoth /usr/local/sbin/upsdrvctl start     # again; see below
```

The driver-only shape, by far the most common, never needs `nut.sh restart`:
upsd reconnects to a freshly started driver on its own, so `upsdrvctl start`
alone fixes it without bouncing upsd or upsmon (upsd's and upsmon's PIDs stay
unchanged). The second `upsdrvctl start` is needed because the driver can
fail a start with `Can't initialize data from HID UPS` (or
`nut_libusb_get_report: No device`) and come up clean on the next attempt;
see [Driver setting](#driver-setting-debug_min).

- Don't run `upsdrvctl start` speculatively. Against a *live* driver it
  prints "Duplicate driver instance detected! Terminating other driver!" and
  replaces it, so it is not a free no-op. Probe first.
- `service nut restart` does *not* work: the base rc script refuses without
  `nut_enable=YES` in /etc/rc.conf and points at `onerestart`. `nut.sh` is
  the pfSense package wrapper and the right entry point.

## pfSense self-heal watchdog

One-time, out-of-band (#643).

1. System → Package Manager → install the **Cron** package.
2. Services → Cron → Add, running as `root` every 5 minutes (minute `*/5`,
   everything else `*`), with this as the command. It is one line; don't wrap
   it:

```sh
U=/usr/local/bin/upsc; D=/usr/local/sbin/upsdrvctl; L=/usr/bin/logger; $U UPSA >/dev/null 2>&1 || { sleep 10; $U UPSA >/dev/null 2>&1; } || { $L -t nut-watchdog 'UPSA unreadable, repairing'; $D start >/dev/null 2>&1; sleep 5; $U UPSA >/dev/null 2>&1 || { /usr/local/etc/rc.d/nut.sh restart >/dev/null 2>&1; sleep 5; $D start >/dev/null 2>&1; sleep 5; }; $U UPSA >/dev/null 2>&1 && $L -t nut-watchdog 'UPSA repaired' || $L -t nut-watchdog 'UPSA repair FAILED'; }
```

Read it as: probe, re-probe, repair cheaply, escalate, report.

- `upsc` exits 1 on both DRIVER-NOT-CONNECTED and connection-refused, so one
  probe covers every shape.
- The 10s re-probe is load-bearing, not politeness. `upsdrvctl start`
  against a *live* driver replaces it, so a false positive costs a real
  bounce.
- `upsdrvctl start` is tried alone first: when upsd is up and only the driver
  died (the common shape) it repairs in place, and upsd reconnects without
  bouncing upsd or upsmon the way `nut.sh restart` does.
- The second `$D start` after `nut.sh restart` is there because one
  `nut.sh restart` is not always enough; see [Manual repair](#manual-repair).
- Without the [`debug_min` setting](#driver-setting-debug_min), `Data stale`
  flaps (seconds long) still serve variables, so `upsc` succeeds and the
  watchdog ignores them.
- The `logger` lines land in the pfSense syslog stream shipped to
  VictoriaLogs, so a watchdog that is papering over a failing UPS every
  5 minutes is visible rather than silent. `UPSA repair FAILED` is the one to
  look for.

Cron jobs live in `config.xml`, so this survives reboots and backup/restore,
unlike a hand-edited `/etc/crontab`, which pfSense regenerates. Patching
`nut.sh` itself is not an option: the package service handler rewrites it on
every config change.

### Confirming the watchdog runs

You have to break something: the healthy path is silent by design and leaves
no trace. pfSense has no /var/log/cron, routes no `cron` facility in
/etc/syslog.conf, and mounts ZFS `noatime`, so neither a log nor the binary's
atime shows whether cron fired. Kill the driver (`killall -9 usbhid-ups`,
safe: upsd and upsmon stay up, the UPS stays on mains) and watch for the
`nut-watchdog` pair within one 5-minute tick.

## Driver setting (`debug_min`)

One-time, out-of-band (#939). Services → UPS → UPS Settings → Extra Arguments
to driver: `debug_min=1`. A behemoth reinstall without it brings the flaps
back.

Why: since pfSense 2.9.0 (FreeBSD 16, NUT 2.8.5) an occasional GET_REPORT
control transfer fails with LIBUSB_ERROR_NO_DEVICE although the UPS never
detaches (no ugen/uhub kernel messages; the interrupt pipe keeps delivering).
`HIDGetDataValue()` returns `-errno`; at debug 0 that is -4, which usbhid-ups
reads as a disconnect and does a full USB reconnect. That reconnect is each
upsd `Data stale` episode, and a reconnect that fails at the
report-descriptor read is `Can't initialize data from HID UPS`, the dead
driver the watchdog repairs. At debug >= 1 the logging call in `vupslog()`
zeroes errno first, so the failure is skipped as an item instead. A real
unplug is still caught through the interrupt-pipe path. Same mechanism as
networkupstools/nut#3116. Nothing is filed upstream; the defect is in NUT
(error classification depends on the debug level), so an eventual fix there
may make this setting unnecessary or change what it does.

- Do NOT set `pollonly`, whatever the driver's "You may want to set
  'pollonly' flag on CPS devices" hint says. Every read becomes a GET_REPORT,
  and the data goes permanently stale seconds after start until the driver
  is restarted. `pollfreq=30` (undoing 2.8.3's CPS default of 12) doesn't
  help either.
- Saving the Services → UPS page restarts NUT through `nut.sh`, and each
  start can fail as above. Expect up to ~5 minutes unmonitored until the
  watchdog wins.

### Capturing driver debug output

`debug_min` output is invisible on pfSense: the driver logs at LOG_DEBUG,
pfSense's syslog routes only daemon.notice and above, and the daemon's stderr
is /dev/null. To see the USB calls, run a foreground capture under `timeout`:
`usbhid-ups -a UPSA -DDD -F`, then `upsdrvctl start` to hand back to the
daemon.
