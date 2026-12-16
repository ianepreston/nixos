# shellcheck shell=bash
set -euo pipefail

conf=/run/omada/log4j2.properties

podman run --rm --network=none --entrypoint cat \
  @image@ \
  /opt/tplink/EAPController/properties.defaults/log4j2.properties >"$conf"

cat >>"$conf" <<'EOF'

# Appended by modules/apps/omada.nix - see #588.
logger.fwlocal.name = com.tplink.smb.device.firmware.upgrade.local
logger.fwlocal.type = asyncLogger
logger.fwlocal.level = error
logger.fwlocal.additivity = false
logger.fwlocal.appenderRef.rolling.ref = RollingFile
EOF
