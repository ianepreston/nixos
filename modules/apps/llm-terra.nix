# llm-terra - HTTPS + SSO front door for terra's Basalt server
#
# Route only. No service, no state, no database: terra runs the actual
# server (Basalt since #1232; see modules/system/basalt.nix and
# modules/hosts/terra.nix)
# and this is the reverse-proxy entry that gives it TLS and authentik
# without replicating caddy/authentik/tailscale onto a workstation.
# Nothing here to back up, hence no `recovery:` dispatcher — the restore
# story for this module is "rebuild the host".
#
# Imported by both servers, so the same backend is reachable as
# llm-terra.dnix.ipreston.net (hpp-1, dev) and llm-terra.amos.ipreston.net
# (amos1, prod). terra's firewall allowlist names both.
#
# Address: `terra.ipreston.net` is registered by the router from terra's
# DHCP lease, so terra needs a DHCP reservation for the route to stay
# pointed at the right machine. terra is a desktop that gets powered off,
# and this route 502s while it is down — that's expected, not a fault.
#
# Backend hop is plaintext HTTP over the LAN. That is a deliberate call:
# the only thing crossing it is prompt/completion traffic and terra's
# own API key, between two machines on the same trusted
# wired segment, and the alternative (a self-signed cert on terra plus
# `reverse_proxy https://` with a trust override) buys little against a
# threat model where an attacker already has the LAN.
#
# ## Why /v1/* bypasses forward-auth, and why the bypass is conditional
#
# OpenAI-compatible clients send a bearer token; they cannot follow an
# authentik login redirect. So the API paths skip forward_auth and are
# gated by a token instead.
#
# Path alone isn't the right condition, though. llama-server enforces its
# key on nearly everything it serves — `/props` and `/slots` as well as
# `/v1/chat/completions` — and only `/`, `/index.html` and the bundles are
# public. So the web UI loads, then its own XHRs 401, and it prompts the
# human for a shared API key they have just earned by logging into
# authentik. Gating on SSO and then demanding the shared secret anyway
# defeats the point of the SSO.
#
# Hence `upstreamBearerEnvVar`: the bypass additionally requires an
# `Authorization` header, so it catches API clients and not browsers, and
# the authentik-gated branch injects the key upstream itself. A browser
# logs into authentik and simply works; an API client presents its own
# token as before.
#
# That also closes a leak this route used to accept. Through b9190
# llama-server served `/v1/models` and `/v1/health` with no key even when
# `--api-key` was set, so a plain path bypass exposed the model list
# unauthenticated on these hostnames. With the header condition, an
# unauthenticated request to `/v1/*` lands on authentik instead of
# reaching llama-server at all.
#
# Router mode (#519) made that closure worth more: `/v1/models`
# enumerates every model the router knows *and* each one's full child
# argv and rendered preset — store path, context size, cache types. The
# API key is not among them (llama.cpp strips it before rendering), so
# this is a fingerprinting leak rather than a credential one. llama.cpp
# 1.0.0 now keys `/v1/models` upstream too (`/v1/health` stays public;
# #1185), but the header condition stays the gate here regardless of
# which version is running.
#
# ## Why caddy checks the token on this route (#1232)
#
# Basalt takes exactly one API key. llama-server took a list, which is how
# the coding sandbox got its own key (`llama-cpp/sandbox_api_key`, #998),
# revocable without touching the fleet's clients. So this route checks
# both tokens itself (`bypassBearerEnvVars`), swaps either for the primary
# key on the way upstream, and answers any other token with a 401. terra
# only ever sees the primary key. paperless-ngx, which calls terra
# directly, already sends that one.
#
# Basalt's `/v1/models` keys like llama.cpp's, so nothing here changed for
# it. Its own web page at `/` is a stats page, not a chat UI: the
# llama.cpp web UI and its MCP web search (#515) went with the engine.
{ inputs, ... }:
{
  flake.modules.nixos.llm-terra =
    _:
    let
      # Bound once and shared with the metrics endpoint below so the two
      # can't drift: both are "where terra's router is", and terra's
      # address is a DHCP-registered name (see the header).
      upstreamHost = "terra.ipreston.net";
      port = 8080;
    in
    {
      imports = [
        inputs.self.modules.nixos.llm-caddy-auth
        inputs.self.modules.nixos.llm-metrics
      ];

      # Per-model usage for terra's server (#553). Polled from here
      # rather than scraped directly, which is also what keeps a
      # powered-off terra out of `InstanceDown` — see
      # modules/apps/llm-metrics.nix.
      myLlmMetrics.endpoints.terra = {
        host = upstreamHost;
        inherit port;
        engine = "basalt";
      };

      myAuthentik.forwardAuthApps.llm-terra = {
        inherit upstreamHost port;
        displayName = "LLM (terra)";
        # dashboard-icons has no llama.cpp or Basalt entry; ollama is the
        # closest local-inference icon in the set.
        iconUrl = "https://raw.githubusercontent.com/homarr-labs/dashboard-icons/main/png/ollama.png";
        bypassAuthPaths = [ "/v1/*" ];
        upstreamBearerEnvVar = "LLAMA_API_KEY";
        bypassBearerEnvVars = [
          "LLAMA_API_KEY"
          "LLAMA_SANDBOX_API_KEY"
        ];
        homepage = {
          group = "Infrastructure";
          icon = "ollama";
          description = "Local inference on terra";
        };
      };
    };
}
