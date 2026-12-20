# Typed route contributions for the wildcard vhost (modules/system/caddy.nix):
# the option declarations and Caddyfile renderers for a reverse-proxied
# upstream and a static file root, plus the guard that keeps a plain reverse
# proxy out of raw route text.
#
# Pure functions of `lib`, so caddy.nix and the forward-auth route generator
# in modules/apps/authentik.nix share one declaration and one rendering of
# each field, and checks.caddy-routes tests them without a host. The
# renderers lay a route out as it would be written by hand: a bare upstream is
# one `reverse_proxy` line, and a block body is indented two spaces, one
# directive per line.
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

  # `reverse_proxy` body fields of an `upstream`, shared by a direct route
  # and a forward-auth app.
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
        description = ''
          Speak TLS to the upstream (`transport http { tls }`). An
          `https://` upstream `url` implies it.
        '';
      };
      insecureSkipVerify = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Accept any upstream certificate (`tls_insecure_skip_verify`).
          Requires TLS: `tls`, or an `https://` upstream `url`. Only for a loopback upstream whose self-signed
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
          HTTP/2. `h2c` is cleartext and cannot be combined with TLS. `3`
          (HTTP/3) requires TLS and must be the only version: Caddy cannot
          fall back from it.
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
  # `httpsUrl`: the upstream is an `https://` URL, which speaks TLS whatever
  # `transport.tls` says. Stricter than Caddy's own validation where Caddy
  # would accept a contradiction (`h2c` over TLS) or defer the failure to the
  # first request (HTTP/3 or a certificate skip without TLS).
  transportProblems =
    {
      path,
      p,
      httpsUrl ? false,
    }:
    let
      t = p.transport;
      tlsOn = t.tls || httpsUrl;
      tlsName =
        "`${path}.transport.tls`"
        + lib.optionalString (lib.hasSuffix ".upstream" path) " (or an `https://` `${path}.url`)";
    in
    lib.optional (t.insecureSkipVerify && !tlsOn)
      "${path}.transport.insecureSkipVerify requires ${tlsName}; without TLS there is no certificate to skip."
    ++
      lib.optional (tlsOn && lib.elem "h2c" t.versions)
        "${path}.transport.versions: `h2c` is cleartext HTTP/2 and cannot be combined with TLS (`${path}.transport.tls` or an `https://` URL)."
    ++ lib.optional (
      !tlsOn && lib.elem "3" t.versions
    ) "${path}.transport.versions: `3` (HTTP/3) requires ${tlsName}."
    # Caddy refuses this at load: "if HTTP/3 is enabled to the upstream, no
    # other HTTP versions are supported".
    ++
      lib.optional (lib.elem "3" t.versions && t.versions != [ "3" ])
        "${path}.transport.versions: `3` (HTTP/3) must be the only version; Caddy offers no fallback from HTTP/3 to the upstream.";

  scheme = u: lib.head (lib.splitString "://" u.url);

  # The `reverse_proxy` target of `upstreamOptions`: the `url` verbatim, or
  # `<host>:<port>`.
  upstreamTarget = u: if u.url != null then u.url else "${u.host}:${toString u.port}";
in
{
  inherit upstreamOptions staticOptions;

  # The upstream text of a reverse_proxy body (`proxyOptions`), one
  # directive per line with a trailing newline, for splicing into a body the
  # caller lays out; empty when every field is at its default.
  proxyBody = p: lib.concatMapStrings (l: "${l}\n") (proxyLines p);

  inherit upstreamTarget;

  # A complete `reverse_proxy` directive for `upstreamOptions`.
  renderUpstream =
    u:
    let
      target = upstreamTarget u;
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

  upstreamProblems =
    path: u:
    lib.optional (
      (u.port == null) == (u.url == null)
    ) "${path}: set exactly one of `port` (with `host`) and `url`."
    ++ lib.optional (
      u.url != null && u.transport.tls && scheme u != "https"
    ) "${path}.transport.tls: `${u.url}` names a cleartext scheme; use an `https://` URL or drop `tls`."
    ++ transportProblems {
      inherit path;
      p = u;
      httpsUrl = u.url != null && scheme u == "https";
    };

  # True when `text`, with comments and insignificant whitespace removed, is
  # a single `reverse_proxy` to one target with nothing else to say: the case
  # the typed fields declare instead. Bare forms: `reverse_proxy <target>`,
  # optionally after a `*` matcher, and either followed by an empty block or
  # written as a block holding only `to <target>`. The target is any one
  # token, whatever it contains, or one quoted string; only a lone `{` or `}`
  # is block syntax rather than a target. A path or named matcher, a second
  # upstream, or any directive in the block makes it routing the typed fields
  # may not express, and it is accepted.
  isBareProxy =
    text:
    let
      # A Caddyfile comment starts at a `#` that begins a token.
      uncommented = map (l: lib.head (builtins.split "(^|[[:space:]])#" l)) (lib.splitString "\n" text);
      normalized = lib.concatStringsSep " " (
        lib.filter (w: lib.isString w && w != "") (
          builtins.split "[[:space:]]+" (lib.concatStringsSep " " uncommented)
        )
      );
      target = ''("[^"]*"|[^{}[:space:]][^[:space:]]*|[{}][^[:space:]]+)'';
    in
    builtins.match "reverse_proxy ([*] )?(${target}( [{] [}])?|[{] to ${target} [}])" normalized
    != null;
}
