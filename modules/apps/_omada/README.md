# Omada controller — operations notes

Operational detail behind [`../omada.nix`](../omada.nix). The module header
covers the container, host networking, auth and the audit-log gap.

## Web and upgrade ports

Controller 6.4 serves firmware images on the upgrade HTTPS listener on 8044;
the management listener on 8043 returns 404 for `/upgrade/files/...`.
`omada.nix` declares both ports and opens them in the host firewall only to
the switch and AP networks (`192.168.15.0/24` and `192.168.10.0/24`).

`WEB_CONFIG_OVERRIDE=true` makes the declared ports win for the listeners,
but it does not rewrite the controller's stored
`systemsetting.web_port_setting`. The download link the controller hands a
device is built from `web_port_setting.upgrade_https`; until that is 8044,
devices are sent to 8043 and the upgrade fails with
`DEVICE_FILE_DOWNLOAD_FAIL` after the 10-minute download timeout.

### Manual step: point `upgrade_https` at 8044

Updating `web_port_setting.upgrade_https` is a live edit of the controller's
embedded MongoDB, not a Nix-managed setting. Do it by hand with the operator
present on a host and action the operator has approved (see `AGENTS.md`
**Authorization**). Back up the controller state first — the controller's
state directories are declared in `myContainerApp.omada.stateDirs` and
restorable through `myRecovery.apps.omada`; see
[app state and recovery](../../../docs/agents/app-state.md) and
[backups and restore](../../../docs/runbooks/backup-restore.md).

1. Take or verify a backup of `/var/lib/containers/omada/data` (for example
   the daily restic snapshot).
2. In the controller's embedded MongoDB (`127.0.0.1:27217`, no
   credentials), change `systemsetting.web_port_setting.upgrade_https` from
   `8043` to `8044`; leave `manage_https` at `8043`.
3. Restart `podman-omada.service` if the controller keeps advertising 8043
   (the controller may read the setting only at startup).

Whether the advertised link follows the stored value is not yet confirmed
end-to-end: check that the next `sendV2UpgradeRequest` log line says
`{controller_ip}:8044`, that the device's SYN reaches 8044 and the 8044
firewall counter increments, and that the device completes the upgrade. If
the link still says 8043 after the edit, the fallback is a source-scoped
8043-to-8044 redirect for the same two networks.
