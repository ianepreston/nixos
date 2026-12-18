# Typed route contributions for the wildcard vhost (modules/system/caddy.nix):
# the option declarations and Caddyfile renderers for a reverse-proxied
# upstream and a static file root, plus the guard that keeps a plain reverse
# proxy out of raw route text.
#
# Pure functions of `lib`, so caddy.nix and the forward-auth route generator
# in modules/apps/authentik.nix share one declaration and one rendering of
# each field, and checks.caddy-routes tests them without a host. The
# renderers emit text byte-for-byte equal to the hand-written directives they
# replace: a bare upstream is one `reverse_proxy` line, and a block body is
# indented two spaces, one directive per line.
{ lib }:
let
  inherit (lib) mkOption types;

  # RFC 9110 field-name token characters.
  headerName = types.strMatching "[A-Za-z0-9!#$%&'*+.^_`|~-]+";
  # One Caddyfile line: no control characters, so a value cannot open a new
  # directive.
  headerValue = types.strMatching "[^[:cntrl:]]*";
  # A Go duration Caddy parses, or -1 for "flush after every write".
  duration = types.strMatching "-1|([0-9]+(\\.[0-9]+)?(ns|us|ms|s|m|h))+";

  # `reverse_proxy` body fields, shared by a direct route's `upstream` and a
  # forward-auth app's `proxy`.
  proxyOptions = {
    headerUp = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            name = mkOption {
              type = headerName;
              description = "Request header field set on the upstream request.";
            };
            value = mkOption {
              type = headerValue;
              description = ''
                Value Caddy sets, placeholders (`{host}`, `{env.VAR}`)
                included. Quoted in the Caddyfile when it contains
                whitespace or a quote.
              '';
            };
          };
        }
      );
      default = [ ];
      example = [
        {
          name = "X-Forwarded-Port";
          value = "443";
        }
      ];
      description = ''
        `header_up` lines, rendered in list order. Each replaces the
        header on the upstream request. Caddy already preserves `Host` and
        sets `X-Forwarded-For` / `-Proto` / `-Host`; list only what the app
        needs beyond that.
      '';
    };
    flushInterval = mkOption {
      type = types.nullOr duration;
      default = null;
      example = "-1";
      description = ''
        `flush_interval`: `-1` flushes after every write, so streamed
        responses (SSE, chunked replies) reach the client unbuffered.
        Null leaves Caddy's default. WebSocket upgrades need no setting.
      '';
    };
    transport = {
      tls = mkOption {
        type = types.bool;
        default = false;
        description = "Speak TLS to the upstream (`transport http { tls }`).";
      };
      insecureSkipVerify = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Accept any upstream certificate (`tls_insecure_skip_verify`).
          Requires `tls`. Only for a loopback upstream whose self-signed
          certificate cannot be replaced: the hop is then encrypted but
          unauthenticated.
        '';
      };
      versions = mkOption {
        type = types.listOf (
          types.enum [
            "1.1"
            "2"
            "h2c"
            "3"
          ]
        );
        default = [ ];
        example = [ "1.1" ];
        description = ''
          HTTP versions offered to the upstream (`versions`), in order.
          Empty leaves Caddy's default. `[ "1.1" ]` keeps WebSockets
          working against a TLS upstream that would otherwise negotiate
          HTTP/2. `h2c` is cleartext and cannot be combined with `tls`;
          `3` requires it.
        '';
      };
    };
  };

  upstreamOptions = proxyOptions // {
    host = mkOption {
      type = types.strMatching "[A-Za-z0-9._-]+|[[][0-9A-Fa-f:.]+[]]";
      default = "localhost";
      description = "Host the upstream listens on, with `port`.";
    };
    port = mkOption {
      type = types.nullOr types.port;
      default = null;
      description = "Port on `host`. Set exactly one of `port` and `url`.";
    };
    url = mkOption {
      type = types.nullOr (types.strMatching "(https?|h2c)://[^/[:space:]]+");
      default = null;
      example = "http://127.0.0.1:8080";
      description = ''
        Complete upstream address, scheme included and no path, for an
        app whose module publishes its listen address as a URL. Used
        verbatim instead of `host` and `port`.
      '';
    };
  };

  staticOptions = {
    root = mkOption {
      type = types.path;
      description = "Directory served (`root *`), typically a package's web output.";
    };
    spaFallback = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Serve `/index.html` for paths that are neither a file nor a
        directory (`try_files {path} {path}/ /index.html`), for a
        single-page app that routes client-side.
      '';
    };
    encodings = mkOption {
      type = types.listOf (
        types.enum [
          "zstd"
          "gzip"
        ]
      );
      default = [ ];
      example = [
        "zstd"
        "gzip"
      ];
      description = ''
        Response compression (`encode`), in preference order. No site-wide
        `encode` exists to inherit, so a static app lists it here.
      '';
    };
  };

  # Caddyfile token: bare when it is one word, quoted otherwise.
  token =
    v:
    if builtins.match "[^[:space:]\"]+" v != null then
      v
    else
      ''"${lib.replaceStrings [ "\\" "\"" ] [ "\\\\" "\\\"" ] v}"'';

  transportLines =
    t:
    lib.optionals (t.tls || t.insecureSkipVerify || t.versions != [ ]) (
      [ "transport http {" ]
      ++ lib.optional t.tls "  tls"
      ++ lib.optional t.insecureSkipVerify "  tls_insecure_skip_verify"
      ++ lib.optional (t.versions != [ ]) "  versions ${lib.concatStringsSep " " t.versions}"
      ++ [ "}" ]
    );

  # Body directives of one `reverse_proxy` block, one line each, unindented.
  proxyLines =
    p:
    map (h: "header_up ${h.name} ${token h.value}") p.headerUp
    ++ lib.optional (p.flushInterval != null) "flush_interval ${p.flushInterval}"
    ++ transportLines p.transport;

  # Inconsistent `proxyOptions` settings, as messages under `path`.
  proxyProblems =
    path: p:
    let
      t = p.transport;
    in
    lib.optional (t.insecureSkipVerify && !t.tls)
      "${path}.transport.insecureSkipVerify requires `${path}.transport.tls`; without TLS there is no certificate to skip."
    ++
      lib.optional (t.tls && lib.elem "h2c" t.versions)
        "${path}.transport.versions: `h2c` is cleartext HTTP/2 and cannot be combined with `${path}.transport.tls`."
    ++ lib.optional (
      !t.tls && lib.elem "3" t.versions
    ) "${path}.transport.versions: `3` (HTTP/3) requires `${path}.transport.tls`.";

  scheme = u: lib.head (lib.splitString "://" u.url);
in
{
  inherit proxyOptions upstreamOptions staticOptions;

  # The upstream text of a reverse_proxy body (`proxyOptions`), one
  # directive per line with a trailing newline, for splicing into a body the
  # caller lays out; empty when every field is at its default.
  proxyBody = p: lib.concatMapStrings (l: "${l}\n") (proxyLines p);

  # A complete `reverse_proxy` directive for `upstreamOptions`.
  renderUpstream =
    u:
    let
      target = if u.url != null then u.url else "${u.host}:${toString u.port}";
      body = proxyLines u;
    in
    if body == [ ] then
      "reverse_proxy ${target}\n"
    else
      "reverse_proxy ${target} {\n${lib.concatMapStrings (l: "  ${l}\n") body}}\n";

  # Directives serving `staticOptions`.
  renderStatic =
    s:
    lib.concatMapStrings (l: "${l}\n") (
      lib.optional (s.encodings != [ ]) "encode ${lib.concatStringsSep " " s.encodings}"
      ++ [ "root * ${s.root}" ]
      ++ lib.optional s.spaFallback "try_files {path} {path}/ /index.html"
      ++ [ "file_server" ]
    );

  inherit proxyProblems;

  upstreamProblems =
    path: u:
    lib.optional (
      (u.port == null) == (u.url == null)
    ) "${path}: set exactly one of `port` (with `host`) and `url`."
    ++ lib.optional (
      u.url != null && u.transport.tls && scheme u != "https"
    ) "${path}.transport.tls: `${u.url}` names a cleartext scheme; use an `https://` URL or drop `tls`."
    ++ proxyProblems path u;

  # True when `text`, with comments and insignificant whitespace removed, is
  # a single `reverse_proxy <target>` directive: the case the typed fields
  # declare instead.
  isBareProxy =
    text:
    let
      lines = lib.filter (l: builtins.match "[[:space:]]*(#.*)?" l == null) (lib.splitString "\n" text);
      normalized = lib.concatStringsSep " " (
        lib.filter (w: lib.isString w && w != "") (
          builtins.split "[[:space:]]+" (lib.concatStringsSep " " lines)
        )
      );
    in
    builtins.match "reverse_proxy [^[:space:]{}]+" normalized != null;
}
