# Vector — ships the systemd journal and pfSense's remote syslog into
# VictoriaLogs via VL's native elasticsearch-bulk ingest.
#
# VL's native ingest treats every field as a first-class indexed column,
# so the journal ships verbatim and any field (`_PID`, `_BOOT_ID`,
# `MESSAGE_ID`, `SYSLOG_IDENTIFIER`, `_TRANSPORT`, …) is queryable without
# pre-deciding which ones become labels.
#
# Why the elasticsearch sink: `/insert/elasticsearch/_bulk` is one of VL's
# native paths (alongside `/insert/jsonline` and
# `/insert/loki/api/v1/push`) and the one VL's docs recommend for Vector;
# vector's `elasticsearch` sink brings bulk batching, gzip and retry
# handling that the generic `http` sink would otherwise reimplement.
#
# Two sources: the local journal, and remote syslog from pfSense
# (behemoth). The router's local logs rotate by size (512 KB × 8), which
# leaves roughly 12 hours of firewall history on the box; that short
# window is the reason for shipping them.
#
# Both servers are registered as remote targets on pfSense, so each
# keeps its own independent copy — deliberate: neither host depends on
# the other being up. The SNMP scrape jobs are prod-only (#728) because
# the cost differs: syslog is pfSense pushing the same datagrams at two
# listeners, which costs the router nothing per extra listener; an SNMP
# walk is two pollers queueing on one agent that serializes them.
#
# Firewall events arrive as pfSense's positional filterlog CSV, which is
# split into `fw_*` fields at ingest so alerts and dashboards can filter
# on action / interface / addresses / ports instead of substring-matching
# a blob. See the pfsense_filterlog transform for the format notes, and
# pfsense_route above it for why filterlog is routed out on its own.
#
# Operational hazard: FreeBSD syslogd treats ECONNREFUSED as fatal for a
# forwarding target. On an ICMP port-unreachable it logs `sendto:
# Connection refused` and stops sending to that target *for good* — no
# retry, no further log. Recovery means restarting syslogd on the router
# (`pfSsh.php playback svc restart syslogd`; a SIGHUP kills it rather
# than reloading it). Because the firewall rule below accepts the
# datagram, one arriving while vector is down reaches a closed port and
# the kernel answers with exactly that ICMP, so any vector bounce (every
# `nixos-rebuild switch` that restarts it, not just reboots) could
# silently detach the router. The firewall block below therefore also
# drops outbound ICMP port-unreachable toward the router, making a vector
# outage cost nothing more than the datagrams sent during it. See the
# comment there.
#
# Absence alerting is still required: a stalled feed is still
# invisible in the log data itself, since an empty feed looks exactly
# like a quiet network. Any alerting built on this data should alert on
# *absence* of pfSense events, not only on their content — a quiet feed
# is the failure mode, not a calm network.
#
# The journal side is loopback-only. The syslog listener is the one
# externally-reachable surface in this module, and it is opened only to
# the router's own address (see the firewall block below). The vector
# unit runs as a systemd DynamicUser with `journaldAccess = true` (adds
# the `systemd-journal` supplementary group) — no static user/group to
# manage; the nixpkgs module already grants
# `AmbientCapabilities=CAP_NET_BIND_SERVICE`, which is what lets a
# DynamicUser bind the privileged 514. Cursor state lives in its
# StateDirectory, preserved across reboots by `myAppState` so restarts
# resume where the last poll left off.
_: {
  flake.modules.nixos.vector =
    {
      config,
      hostSpec,
      lib,
      ...
    }:
    let
      # The local VictoriaLogs every sink writes to. The empty fallback
      # leaves the diagnostic to the assertion below.
      hasVictorialogs = config.myServiceEndpoints ? victorialogs;
      victorialogs = config.myServiceEndpoints.victorialogs or { url = ""; };

      # Vector's own telemetry, published as `myServiceEndpoints.vector-metrics`
      # for VictoriaMetrics' `vector` scrape job.
      metricsPort = 9598;

      # pfSense hardcodes 514 as the default remote-syslog port and the
      # GUI takes the target as `IP[:port]`, so the receiver meets it
      # there rather than the other way round.
      syslogPort = 514;
      # The router's syslog Source Address (its site-inventory `ipv4`), so
      # every message provably arrives from exactly this IP — which is what
      # makes the single-source firewall rule below sufficient.
      pfsenseAddress = hostSpec.siteInventory.router.ipv4;

      # Shared between the `-C` existence check and the `-A` add below, so
      # the guard cannot drift from the rule it is guarding.
      icmpDropRule = "OUTPUT -p icmp --icmp-type port-unreachable -d ${pfsenseAddress} -j DROP";

      syslogAccept = (import ./_firewall/source-rules.nix { inherit lib; }).render [
        {
          protocol = "udp";
          source = pfsenseAddress;
          destinationPorts = [ syslogPort ];
        }
      ];
    in
    {
      # DynamicUser: the journald cursor lives in its private StateDirectory,
      # preserved across reboots but never backed up. It keeps the cursor
      # between reboots and is reconstructible on host loss, so preservation
      # without restic is the right policy.
      myAppState.vector = {
        stateDir = "/var/lib/private/vector";
        dynamicUser = true;
        backup = false;
      };

      services.vector = {
        enable = true;
        journaldAccess = true;

        settings = {
          sources = {
            journald = {
              type = "journald";
              # Default reads all units the systemd-journal group can see.
              # Resume from the persisted checkpoint across boot boundaries
              # (`--boot=all`; Vector accepts current_boot_only = false only
              # with systemd 258+). With no checkpoint, start at now instead
              # of replaying the whole journal; entries written while Vector
              # is down without a checkpoint are skipped.
              current_boot_only = false;
              since_now = true;
            };

            # pfSense remote syslog. Bound on all interfaces because the
            # host's mgmt address differs per host (192.168.10.10 on
            # hpp-1, .11 on amos1) and is not carried in hostSpec; the
            # firewall rule below is the enforcement point, not the bind
            # address. pfSense is set to RFC 5424 (`<format>rfc5424`) —
            # vector's syslog source parses both that and RFC 3164, but
            # only 5424 carries a year and a timezone in the timestamp,
            # so the format setting is load-bearing for correct ordering.
            pfsense = {
              type = "syslog";
              mode = "udp";
              address = "0.0.0.0:${toString syslogPort}";
            };

            # Vector's own event counters. These exist to make *absence*
            # detectable: per the hazard noted above, a stalled pfSense feed
            # is invisible from the log data itself — the feed simply goes
            # quiet, which is indistinguishable from a calm network. Counting
            # events per source turns that into a metric that can be alerted
            # on when its rate hits zero. Also covers the plain case of
            # vector being up but a source being broken.
            internal_metrics = {
              type = "internal_metrics";
            };
          };

          transforms = {
            # cAdvisor floods the journal with one line per podman
            # container per housekeeping cycle (~33/min, ~47k/day on
            # hpp-1) trying to read podman's `containers.json` storage
            # metadata — the cgroup-level metrics it ships still work,
            # only the libpod label-enrichment lookup fails. Drop just
            # the matching message; keep everything else cadvisor logs
            # so genuine collector errors stay visible (#192).
            drop_cadvisor_libpod_noise = {
              type = "filter";
              inputs = [ "journald" ];
              condition = {
                type = "vrl";
                source = ''
                  unit = to_string(._SYSTEMD_UNIT) ?? ""
                  msg = to_string(.message) ?? ""
                  !(unit == "cadvisor.service" && contains(msg, "Failed to create existing container"))
                '';
              };
            };

            # Add query-friendly aliases (`unit`, `level`) without
            # deleting the raw underscored journal fields: dashboards and
            # alerts key off `unit` and `level`, while ad-hoc queries can
            # still reach `_PID`, `_BOOT_ID`, etc. directly.
            journal_enrich = {
              type = "remap";
              inputs = [ "drop_cadvisor_libpod_noise" ];
              source = ''
                if exists(._SYSTEMD_UNIT) {
                  .unit = ._SYSTEMD_UNIT
                }
                if exists(.PRIORITY) {
                  severity = to_int(.PRIORITY) ?? 6
                  .level = to_syslog_level(severity) ?? "info"
                }
              '';
            };

            # Normalize syslog into the same field shape the journal
            # pipeline produces, so both feed one sink and one set of
            # `_stream_fields`. Without this, pfSense events would carry
            # `appname`/`severity` while journal events carry
            # `unit`/`level`, and every query would need to know which
            # source it was reading. Raw syslog fields are left in place —
            # same "keep both" rationale as journal_enrich above.
            pfsense_enrich = {
              type = "remap";
              inputs = [ "pfsense" ];
              source = ''
                if exists(.hostname) {
                  .host = .hostname
                }
                if exists(.appname) {
                  .unit = .appname
                }
                if exists(.severity) {
                  .level = .severity
                }
              '';
            };

            # Split filterlog off from everything else pfSense sends, so
            # that `vector_component_received_events_total` for the
            # transform below counts *only* firewall events. That counter
            # is what PfsenseLogsAbsent alerts on (see
            # modules/system/victoriametrics.nix). Keying it on the whole
            # `pfsense` source is too coarse: pfSense forwards under three
            # separate `syslog.conf` entries (`!dhcpd`, `!filterlog`, and a
            # catch-all), and syslogd's fatal ECONNREFUSED detach is *per
            # entry*, not per target, so a dead `!filterlog` entry hides
            # behind the ~2h dhcpd WAN lease renewals (#581).
            #
            # Filterlog is also the only pfSense feed with a genuinely
            # continuous rate, which is what makes rate-zero a usable
            # absence signal for it and not for the others.
            #
            # `_unmatched` carries dhcpd/catch-all events on to the sink
            # unchanged — the split is for the counter, not for filtering.
            pfsense_route = {
              type = "route";
              inputs = [ "pfsense_enrich" ];
              route.filterlog = ''.unit == "filterlog"'';
            };

            # pfSense's filterlog ships one positional CSV row per
            # firewall event, which is queryable only by substring until
            # it is split into fields — `fw_action:block AND
            # fw_dst_port:22` is the shape alerts and dashboards need.
            #
            # The layout is NOT fixed-width: the first ten fields are
            # common, then the IP header differs by version, and the
            # tail differs by protocol. Observed on the live feed:
            # v4/tcp is 29 fields, v4/udp and v4/icmp are 23, v4/igmp
            # and v4/gre are 21 (their tail is a bare `datalength=N`,
            # not ports). So every read past the common prefix is
            # length-guarded rather than assumed present.
            #
            #   common   0 rule, 3 tracker, 4 interface, 6 action,
            #            7 direction, 8 IP version
            #   IPv4     16 proto name, 17 length, 18 src, 19 dst
            #   IPv6     12 proto name, 13 proto id, 14 length,
            #            15 src, 16 dst
            #
            # Note IPv6 orders the protocol *name* before its number
            # while IPv4 does the reverse, which is why the two branches
            # cannot share offsets. IPv6 also spells the name upper-case
            # ("TCP", "ICMPv6"), so it is downcased to keep `fw_proto`
            # queryable the same way across both.
            #
            # Ports stay strings like every other parsed field —
            # VictoriaLogs parses numerically for `range()` filters, so
            # nothing is lost, and a single type per column is kept.
            # The raw CSV stays in `.message`; these are additions, the
            # same "keep both" rationale as the enrich transforms above.
            # Deliberately NOT added to `_stream_fields` — source IPs
            # are unbounded and stream keys must stay low-cardinality.
            pfsense_filterlog = {
              type = "remap";
              inputs = [ "pfsense_route.filterlog" ];
              source = ''
                f = split(to_string(.message) ?? "", ",")
                if length(f) > 9 {
                  .fw_rule = f[0]
                  .fw_tracker = f[3]
                  .fw_interface = f[4]
                  .fw_action = f[6]
                  .fw_direction = f[7]
                  .fw_ipver = f[8]

                  if f[8] == "4" && length(f) > 19 {
                    proto = downcase(f[16]) ?? ""
                    .fw_proto = proto
                    .fw_src_ip = f[18]
                    .fw_dst_ip = f[19]
                    if (proto == "tcp" || proto == "udp") && length(f) > 21 {
                      .fw_src_port = f[20]
                      .fw_dst_port = f[21]
                    }
                  }

                  if f[8] == "6" && length(f) > 16 {
                    proto = downcase(f[12]) ?? ""
                    .fw_proto = proto
                    .fw_src_ip = f[15]
                    .fw_dst_ip = f[16]
                    if (proto == "tcp" || proto == "udp") && length(f) > 18 {
                      .fw_src_port = f[17]
                      .fw_dst_port = f[18]
                    }
                  }
                }
              '';
            };

            # Scrub credentials that programs echo in their own command
            # lines before they are indexed — e.g. pfSense's Tailscale
            # package logs its full `tailscale up` invocation,
            # `--auth-key=tskey-auth-…` included, on every restart (#876).
            # Same idea as caddy.nix's
            # `redactCredentials`, which covers query strings and auth
            # headers in access logs; this covers free-text messages.
            #
            # Two patterns, both checked against vector's `vrl` CLI:
            # - any Tailscale key, wherever it appears (`tskey-auth-`,
            #   `tskey-api-`, `tskey-client-`, …), since it is
            #   self-identifying and never legitimately worth indexing;
            # - the value after a credential-named CLI flag (`--auth-key=`,
            #   `--password `, `-token=`, quoted values included). The flag
            #   must start a whitespace-separated word, so `refresh-token
            #   rotated` and prose like "token expired" are left alone.
            #
            # Filterlog skips this: it is positional firewall CSV and
            # cannot carry a credential, and keeping it out leaves the
            # PfsenseLogsAbsent counter on `pfsense_filterlog` untouched.
            #
            # This only cleans the indexed copy. The source keeps the
            # original: pfSense's own /var/log/system.log until it rotates
            # out (512 KB × 8, about a week at the October 2026 rate), and
            # the local journal on the servers until journald's cap.
            redact_credentials = {
              type = "remap";
              inputs = [
                "journal_enrich"
                "pfsense_route._unmatched"
              ];
              source = ''
                if is_string(.message) {
                  msg = string!(.message)
                  msg = replace(msg, r'tskey-[a-z]+-[A-Za-z0-9-]+', "tskey-REDACTED")
                  .message = replace(msg, r'(?i)((?:^|\s)--?(?:auth-?key|api-?key|client-?secret|password|passwd|secret|token)(?:=|\s+))(?:"[^"]*"|\x27[^\x27]*\x27|\S+)', "''${1}REDACTED")
                }
              '';
            };
          };

          sinks = {
            # Loopback-only, like every other exporter on these hosts.
            vector_metrics = {
              type = "prometheus_exporter";
              inputs = [ "internal_metrics" ];
              address = "127.0.0.1:${toString metricsPort}";
            };

            victorialogs = {
              type = "elasticsearch";
              inputs = [
                "redact_credentials"
                "pfsense_filterlog"
              ];
              endpoints = [
                "${victorialogs.url}/insert/elasticsearch/"
              ];
              mode = "bulk";
              api_version = "v8";
              compression = "gzip";
              # VL's bulk endpoint doesn't implement the ES `/` healthcheck
              # vector probes by default; disabling it avoids a noisy
              # boot-time warning. Real liveness is the steady stream of
              # accepted events in vector's own logs.
              healthcheck.enabled = false;
              # VL ingest query params — define which field carries the
              # log body, which carries the timestamp, and which fields
              # form the stream key (low-cardinality identifier per log
              # stream). `host` + `unit` keeps stream count bounded; per-PID or
              # per-boot streams would explode cardinality and aren't
              # what stream fields are for.
              query = {
                _msg_field = "message";
                _time_field = "timestamp";
                _stream_fields = "host,unit";
              };
            };
          };
        };

      };

      # Open 514/udp to the router only. Source-restricted rather than
      # opened globally, following the flaresolverr precedent in
      # modules/apps/flaresolverr.nix: the NixOS allowlist
      # (`allowedUDPPorts`) emits a rule with no `-i` and no `-s`, which
      # here would also answer on tailscale0 and to any host on the mgmt
      # VLAN. Restricting by source IP keeps this interface-name-agnostic
      # (the LAN NIC is enp1s0 on hpp-1, enp8s0 on amos1) and narrows the
      # sender to the one device that is actually configured to send.
      #
      # Note this is *not* what keeps the IoT VLAN out — vlan30 is
      # already gated ahead of every accept by the `-i iot` jump that
      # iot-network.nix inserts at the head of nixos-fw (#477). This rule
      # is narrow on its own merits.
      #
      # IPv4-only (iptables, not ip46tables): the mgmt VLAN is v4 and
      # pfSense's `<ipproto>` is set to ipv4.
      #
      # The OUTPUT rule appended after the accept is what keeps a vector
      # restart from detaching the router (see the hazard note at the top
      # of this file). It stays here rather than in the source-rule helper
      # because its lifecycle differs: it has no delete. The accept
      # rule outlives the vector process — it is installed by
      # firewall.service, not by vector. Without it the packet would fall
      # through to `nixos-fw-refuse`, which DROPs
      # (`networking.firewall.rejectPackets` is false), so the ICMP is
      # manufactured by our own rule. Suppressing just that reply toward
      # the router restores the drop-on-the-floor behaviour, degrading a
      # vector outage to ordinary UDP packet loss.
      #
      # Code 3 (port unreachable) only, so frag-needed (code 4) still gets
      # through and PMTUD toward the router is unaffected. Nothing else on
      # this network wants port-unreachable from these hosts.
      #
      # Don't remove the DROP in extraStopCommands: the exposure *is*
      # firewall.service going away, so a suppression rule whose lifetime
      # is firewall.service's cannot cover it. Upstream's `firewall-stop`
      # removes `INPUT -j nixos-fw` first and runs extraStopCommands
      # after, so deleting the DROP there leaves the stack fully
      # unfiltered (`-P INPUT ACCEPT`) with no suppression while the NIC is
      # still up and vector already stopped — a 6-8s hole on every reboot,
      # and one escaped port-unreachable is enough to kill the
      # `!filterlog` forwarding entry on the router for good (#581).
      # Kept, the rule is installed on the first firewall start and lives
      # in the builtin OUTPUT chain until the host powers off. Nothing else
      # touches OUTPUT: `firewall-start` only flushes the `nixos-fw*`
      # chains, so the rule survives a restart rather than being
      # re-created by it.
      #
      # Hence the `-C … ||` guard on the add — without a matching delete,
      # every firewall start (and every reload, which runs stop-then-start)
      # would otherwise stack another copy. The accept rule needs no guard:
      # it lives in `nixos-fw`, which `firewall-start` recreates from
      # scratch each time.
      #
      # Reload is not part of the hazard either way: `firewall-reload`
      # brackets the stop/start pair with `INPUT -j nixos-drop`, so an
      # inbound datagram during a `nixos-rebuild switch` is dropped before
      # it can reach a closed port and no ICMP is generated at all.
      networking.firewall = {
        extraCommands = syslogAccept.extraCommands + ''
          iptables -C ${icmpDropRule} 2>/dev/null || iptables -A ${icmpDropRule}
        '';
        inherit (syslogAccept) extraStopCommands;
      };

      myServiceEndpoints.vector-metrics = lib.mkIf config.services.vector.enable {
        url = "http://127.0.0.1:${toString metricsPort}";
        unit = "vector.service";
      };

      # Vector has no purpose here without a destination, and its ingest
      # is the local VictoriaLogs' loopback endpoint, published only while
      # VictoriaLogs is enabled.
      assertions = [
        {
          assertion = hasVictorialogs;
          message = "modules.nixos.vector needs myServiceEndpoints.victorialogs, published by modules/system/victorialogs.nix while VictoriaLogs is enabled on the same host.";
        }
      ];
    };
}
