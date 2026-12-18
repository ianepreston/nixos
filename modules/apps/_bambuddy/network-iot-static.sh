# shellcheck shell=bash
@iproute2@/bin/ip link set iot up
if ! @podman@/bin/podman network exists iot-static; then
  @podman@/bin/podman network create \
    --driver macvlan \
    --opt parent=iot \
    --subnet @iotSubnet@ \
    --route @mgmtSubnet@,@iotGateway@ \
    iot-static
fi
