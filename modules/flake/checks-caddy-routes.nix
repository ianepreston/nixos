# Contract checks for typed Caddy route contributions
# (modules/system/_caddy/routes.nix) and the forward-auth route generator
# (modules/apps/_authentik/forward-auth-route.nix).
#
# `caddy-routes` needs no host, so it runs on every system. It evaluates the
# caddy module on its own (`_module.check = false`, only the options it reads
# declared) with fixture `myCaddy.apps`, and calls the forward-auth generator
# on fixture entries, then compares:
#   - the rendered `handle` body of each typed alternative with the exact
#     text expected, so a rendering change shows up as a diff;
#   - the complete set of `myCaddy.apps` assertion messages per case:
#     exactly one of `upstream`, `static` and `routeConfig`; consistent TLS
#     settings; the plain-reverse-proxy guard, which rejects a raw body that
#     is only `reverse_proxy <target>` and accepts retained complex, header
#     and transport bodies; and host ownership across alternatives;
#   - the generator's route text (gate, bypass and bearer ordering) and its
#     problems, including the same guard on `proxyConfig` and the
#     single-hostname check over a probe matrix of accepted and rejected
#     `host` spellings;
#   - the same-name guard against a generated route that another
#     `myCaddy.apps` definition merges into;
#   - that malformed typed values (header names, durations, URLs) fail
#     evaluation.
#
# `caddy-routes-composition` extends tests-server with the route consumers
# its profiles leave out: bambuddy, which no host imports; omada, which
# server-apps imports only on prod (amos1); and Omnigent, which hpp-1 and
# amos1 enable. Bambuddy's route is evaluated nowhere else, so profile gating
# cannot hide a consumer from the guard: the check fails on any
# `myCaddy.apps` or `myAuthentik.forwardAuthApps` assertion, or if one of
# those routes is missing.
# Like the registry-conflicts checks it evaluates a full host, so it exists
# only for the system the servers run.
{ inputs, ... }:
{
  perSystem =
    {
      pkgs,
      lib,
      system,
      ...
    }:
    let
      caddyRoutes = import ../system/_caddy/routes.nix { inherit lib; };
      forwardAuthRoute = import ../apps/_authentik/forward-auth-route.nix { inherit lib caddyRoutes; };
      domain = "fixture.example";

      evalCaddy =
        apps:
        (lib.evalModules {
          specialArgs = {
            hostSpec = {
              serverDomain = domain;
              serverLanIp = "192.0.2.10";
              email = { };
            };
            inputs.nix-secrets = "/nix-secrets-fixture";
            inherit pkgs;
          };
          modules = [
            inputs.self.modules.nixos.caddy
            {
              options = {
                assertions = lib.mkOption {
                  type = lib.types.listOf lib.types.unspecified;
                  default = [ ];
                };
                # Read only for the rendered vhost.
                services = lib.mkOption {
                  type = lib.types.unspecified;
                  default = { };
                };
              };
              config = {
                _module.check = false;
                myCaddy.apps = apps;
              };
            }
          ];
        }).config;

      # `assertion` first: the messages only evaluate when failing.
      failures =
        cfg:
        lib.sort lib.lessThan (
          lib.filter (lib.hasPrefix "myCaddy.apps") (
            map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions)
          )
        );
      vhost = cfg: cfg.services.caddy.virtualHosts."*.${domain}".extraConfig;
      # The text `mkRoute` renders for one app with handle body `body`.
      routeText = name: body: ''
        @${name} host ${name}.${domain}
        handle @${name} {
          ${body}
        }
      '';

      app = name: "myCaddy.apps.${name}";
      exactlyOne =
        name: n:
        "${app name}: set exactly one of `upstream`, `static` and `routeConfig` (${toString n} set).";
      h2cTls =
        name:
        "${app name}.upstream.transport.versions: `h2c` is cleartext HTTP/2 and cannot be combined with TLS (`${app name}.upstream.transport.tls` or an `https://` URL).";
      h3Only =
        name:
        "${app name}.upstream.transport.versions: `3` (HTTP/3) must be the only version; Caddy offers no fallback from HTTP/3 to the upstream.";
      bare =
        name:
        "${app name}.routeConfig: a body that is only `reverse_proxy <target>` is a plain reverse proxy; declare it with `${app name}.upstream` and keep `routeConfig` for routing the typed fields cannot express.";

      sparkyLike = ''
        request_body {
          max_size 10MB
        }
        encode zstd gzip
        handle /mcp* {
          reverse_proxy localhost:3010 {
            flush_interval -1
          }
        }
        handle {
          reverse_proxy localhost:3004
        }
      '';

      # `render`: route name -> exact handle body; `fail`: every
      # `myCaddy.apps` assertion message the case must produce.
      # Single-token targets, placeholders included, and every bare form
      # they are rejected in.
      bareTargets = {
        placeholder-host = "{env.UPSTREAM_HOST}:8080";
        placeholder-url = "http://{env.H}:{env.P}";
        ipv6 = "[::1]:8080";
        placeholder-port = "localhost:{env.PORT}";
      };
      bareForms = {
        plain = t: "reverse_proxy ${t}\n";
        comment = t: "reverse_proxy ${t} # backend\n";
        star = t: "reverse_proxy * ${t}\n";
        to = t: "reverse_proxy {\n  to ${t}\n}\n";
      };
      bareSpellings = lib.concatLists (
        lib.mapAttrsToList (
          tn: t:
          lib.mapAttrsToList (fn: f: {
            name = "${tn}-${fn}";
            value = f t;
          }) bareForms
        ) bareTargets
      );

      cases = {
        render-typed = {
          apps = {
            plain.upstream.port = 8080;
            remote.upstream = {
              host = "127.0.0.1";
              port = 8083;
            };
            headers.upstream = {
              port = 3214;
              headerUp = [
                {
                  name = "X-Forwarded-Ssl";
                  value = "on";
                }
                {
                  name = "X-Forwarded-Host";
                  value = "headers.${domain}";
                }
                {
                  name = "X-Spaced";
                  value = ''a "b" c'';
                }
              ];
            };
            streaming.upstream = {
              url = "http://127.0.0.1:8400";
              flushInterval = "-1";
            };
            tls.upstream = {
              port = 8043;
              transport = {
                tls = true;
                insecureSkipVerify = true;
                versions = [ "1.1" ];
              };
            };
            files.static = {
              root = "/srv/fixture-web";
              spaFallback = true;
              encodings = [
                "zstd"
                "gzip"
              ];
            };
            plainfiles.static.root = "/srv/fixture-plain";
            raw.routeConfig = sparkyLike;
          };
          render = {
            plain = "reverse_proxy localhost:8080\n";
            remote = "reverse_proxy 127.0.0.1:8083\n";
            headers = ''
              reverse_proxy localhost:3214 {
                header_up X-Forwarded-Ssl on
                header_up X-Forwarded-Host headers.${domain}
                header_up X-Spaced "a \"b\" c"
              }
            '';
            streaming = ''
              reverse_proxy http://127.0.0.1:8400 {
                flush_interval -1
              }
            '';
            tls = ''
              reverse_proxy localhost:8043 {
                transport http {
                  tls
                  tls_insecure_skip_verify
                  versions 1.1
                }
              }
            '';
            files = ''
              encode zstd gzip
              root * /srv/fixture-web
              try_files {path} {path}/ /index.html
              file_server
            '';
            plainfiles = ''
              root * /srv/fixture-plain
              file_server
            '';
            raw = sparkyLike;
          };
        };

        alternatives-exactly-one = {
          apps = {
            none = { };
            both = {
              upstream.port = 1;
              routeConfig = "respond 204";
            };
            all = {
              upstream.port = 1;
              static.root = "/srv/x";
              routeConfig = "respond 204";
            };
          };
          fail = [
            (exactlyOne "all" 3)
            (exactlyOne "both" 2)
            (exactlyOne "none" 0)
          ];
        };

        upstream-address-and-tls = {
          apps = {
            neither.upstream = { };
            twice.upstream = {
              port = 1;
              url = "http://127.0.0.1:1";
            };
            plaintls.upstream = {
              url = "http://127.0.0.1:1";
              transport.tls = true;
            };
            skiponly.upstream = {
              port = 1;
              transport.insecureSkipVerify = true;
            };
            h2ctls.upstream = {
              port = 1;
              transport = {
                tls = true;
                versions = [ "h2c" ];
              };
            };
            h3plain.upstream = {
              port = 1;
              transport.versions = [ "3" ];
            };
            httpsurl.upstream = {
              url = "https://127.0.0.1:1";
              transport = {
                tls = true;
                insecureSkipVerify = true;
              };
            };
            # An https:// URL is TLS without `transport.tls`.
            httpsurl-skip.upstream = {
              url = "https://127.0.0.1:1";
              transport.insecureSkipVerify = true;
            };
            httpsurl-h3.upstream = {
              url = "https://127.0.0.1:1";
              transport.versions = [ "3" ];
            };
            httpsurl-h2c.upstream = {
              url = "https://127.0.0.1:1";
              transport.versions = [ "h2c" ];
            };
            h3only.upstream = {
              port = 1;
              transport = {
                tls = true;
                versions = [ "3" ];
              };
            };
            # Caddy refuses HTTP/3 alongside any other version at load.
            h3with2.upstream = {
              port = 1;
              transport = {
                tls = true;
                versions = [
                  "3"
                  "2"
                ];
              };
            };
            h3with11.upstream = {
              url = "https://127.0.0.1:1";
              transport.versions = [
                "1.1"
                "3"
              ];
            };
          };
          fail = [
            (h2cTls "h2ctls")
            (h2cTls "httpsurl-h2c")
            "${app "h3plain"}.upstream.transport.versions: `3` (HTTP/3) requires `${app "h3plain"}.upstream.transport.tls` (or an `https://` `${app "h3plain"}.upstream.url`)."
            (h3Only "h3with11")
            (h3Only "h3with2")
            "${app "neither"}.upstream: set exactly one of `port` (with `host`) and `url`."
            "${app "plaintls"}.upstream.transport.tls: `http://127.0.0.1:1` names a cleartext scheme; use an `https://` URL or drop `tls`."
            "${app "skiponly"}.upstream.transport.insecureSkipVerify requires `${app "skiponly"}.upstream.transport.tls` (or an `https://` `${app "skiponly"}.upstream.url`); without TLS there is no certificate to skip."
            "${app "twice"}.upstream: set exactly one of `port` (with `host`) and `url`."
          ];
        };

        # A plain reverse proxy is rejected however it is spelled; anything
        # the typed fields cannot say, or that says more, is kept.
        guard-rejects-bare-proxy = {
          apps = {
            bare.routeConfig = "reverse_proxy localhost:8080\n";
            spaced.routeConfig = "\n  # the app\n    reverse_proxy\t   http://127.0.0.1:1   \n\n";
            headerbody.routeConfig = ''
              reverse_proxy localhost:1 {
                header_up -X-Drop
              }
            '';
            transportbody.routeConfig = ''
              reverse_proxy localhost:1 {
                transport http {
                  tls
                }
              }
            '';
            trailingcomment.routeConfig = "reverse_proxy localhost:8080 # backend\n";
            placeholder.routeConfig = "reverse_proxy {env.UPSTREAM}";
            hostplaceholder.routeConfig = "reverse_proxy localhost:{env.PORT}";
            unixsocket.routeConfig = "reverse_proxy unix//run/app/app.sock";
            httpsscheme.routeConfig = "reverse_proxy https://127.0.0.1:8443";
            quoted.routeConfig = ''reverse_proxy "localhost:1"'';
            starmatcher.routeConfig = "reverse_proxy * localhost:1";
            emptyblock.routeConfig = "reverse_proxy localhost:1 {\n  # nothing yet\n}\n";
            toblock.routeConfig = "reverse_proxy {\n  to localhost:1\n}\n";
            # Kept: each says something the typed fields don't, or more.
            twoupstreams.routeConfig = "reverse_proxy localhost:1 localhost:2";
            tworeaders.routeConfig = "reverse_proxy {\n  to localhost:1 localhost:2\n}\n";
            twoplaceholders.routeConfig = "reverse_proxy {env.A} {env.B}\n";
            toplaceholders.routeConfig = "reverse_proxy {\n  to {env.A} {env.B}\n}\n";
            pathmatcher.routeConfig = "reverse_proxy /api/* localhost:1";
            namedmatcher.routeConfig = "@api path /api/*\nreverse_proxy @api localhost:1";
            commentedheader.routeConfig = "reverse_proxy localhost:1 { # keep\n  header_up X-A b\n}\n";
            complex.routeConfig = sparkyLike;
            respond.routeConfig = "respond 204";
          }
          // lib.listToAttrs (
            map (b: lib.nameValuePair "bare-${b.name}" { routeConfig = b.value; }) bareSpellings
          );
          fail = map bare (
            [
              "bare"
              "emptyblock"
              "hostplaceholder"
              "httpsscheme"
              "placeholder"
              "quoted"
              "spaced"
              "starmatcher"
              "toblock"
              "trailingcomment"
              "unixsocket"
            ]
            ++ map (b: "bare-${b.name}") bareSpellings
          );
        };

        # Host ownership is checked whichever alternative a route uses.
        hosts-across-alternatives = {
          apps = {
            proxied = {
              host = "shared.${domain}";
              upstream.port = 1;
            };
            served = {
              host = "shared.${domain}";
              static.root = "/srv/x";
            };
            wild = {
              host = "*.lab.${domain}";
              routeConfig = "respond 204";
            };
            exact = {
              host = "x.lab.${domain}";
              upstream.port = 2;
            };
          };
          fail = [
            "myCaddy.apps: host `x.lab.${domain}` (myCaddy.apps.exact) overlaps host `*.lab.${domain}` (myCaddy.apps.wild); only one route per host can be served."
            "myCaddy.apps: host `shared.${domain}` is claimed by myCaddy.apps.proxied, myCaddy.apps.served; only one route per host can be served."
          ];
        };
      };

      # Values the option types refuse outright.
      typeErrors = {
        header-name.upstream = {
          port = 1;
          headerUp = [
            {
              name = "X Bad";
              value = "v";
            }
          ];
        };
        header-value-newline.upstream = {
          port = 1;
          headerUp = [
            {
              name = "X-Ok";
              value = "a\nreverse_proxy evil:1";
            }
          ];
        };
        flush-interval.upstream = {
          port = 1;
          flushInterval = "soon";
        };
        url-with-path.upstream.url = "http://127.0.0.1:1/sub";
        host-with-scheme.upstream = {
          host = "http://x";
          port = 1;
        };
        version.upstream = {
          port = 1;
          transport.versions = [ "1.0" ];
        };
        encoding.static = {
          root = "/srv/x";
          encodings = [ "br" ];
        };
      };

      caseReport =
        name: c:
        let
          cfg = evalCaddy c.apps;
          got = failures cfg;
          want = lib.sort lib.lessThan (c.fail or [ ]);
          text = vhost cfg;
          show = ls: lib.concatMapStrings (l: "\n    ${l}") ls;
          missing = lib.filterAttrs (r: body: !(lib.hasInfix (routeText r body) text)) (c.render or { });
        in
        lib.optional (got != want) ''
          ${name}: assertion messages differ
            want:${show want}
            got:${show got}''
        ++ lib.mapAttrsToList (
          r: body: "${name}: route `${r}` does not render as\n${routeText r body}\nvhost:\n${text}"
        ) missing;

      typeErrorReport =
        name: apps:
        let
          r = builtins.tryEval (builtins.deepSeq (evalCaddy { ${name} = apps; }).myCaddy.apps true);
        in
        lib.optional r.success "type-error ${name}: evaluated without an error";

      # Forward-auth entries as the option declarations default them.
      upstreamValue =
        u:
        (lib.evalModules {
          modules = [
            {
              options = caddyRoutes.upstreamOptions;
              config = u;
            }
          ];
        }).config;
      staticValue =
        s:
        (lib.evalModules {
          modules = [
            {
              options = caddyRoutes.staticOptions;
              config = s;
            }
          ];
        }).config;
      fwApp =
        name: a:
        {
          host = "${name}.${domain}";
          proxyConfig = "";
          staticRouteConfig = null;
          bypassAuthPaths = [ ];
          upstreamBearerEnvVar = null;
          bypassBearerEnvVars = [ ];
        }
        // removeAttrs a [
          "upstream"
          "static"
        ]
        // {
          upstream = if a ? upstream then upstreamValue a.upstream else null;
          static = if a ? static then staticValue a.static else null;
        };
      fw = name: "myAuthentik.forwardAuthApps.${name}";
      fwBare =
        name:
        "${fw name}.proxyConfig: a value that is only `reverse_proxy <target>` is a plain reverse proxy, and inside the generated `reverse_proxy` body it is not a valid directive; declare the backend and its settings with `upstream`.";
      fwStaticMessage = name: ''
        ${fw name}: set exactly one of `upstream`,
        `static` or `staticRouteConfig`; static routes cannot use
        `proxyConfig`, bypass paths, or an upstream bearer token.
      '';
      fwHostMessage = name: host: ''
        ${fw name}.host: ${builtins.toJSON host} is not one plain
        hostname. Authentik's provider holds a single `external_host`, so
        write one ASCII name (Punycode for an internationalized one) with no
        whitespace, quotes, `*` label, trailing dot, port or placeholder.
      '';
      fwOwnerMessage = name: ''
        ${fw name}: the route `myCaddy.apps.${name}` is generated from this
        entry, and another definition changed it; declare nothing in
        `myCaddy.apps.${name}`.
      '';
      omadaUpstream = {
        port = 8043;
        transport = {
          tls = true;
          insecureSkipVerify = true;
          versions = [ "1.1" ];
        };
      };

      # Probe matrix for the single-hostname check: the canonical form is
      # `([a-z0-9-]+.)+[a-z0-9-]+` after lowercasing, and everything else is
      # refused, including spellings Caddy itself would accept.
      hostsAccepted = {
        plain = "app.${domain}";
        uppercase = "App.FIXTURE.example";
        punycode = "xn--bcher-kva.${domain}";
        hyphen-digit = "a-1.b2";
        ipv4 = "192.0.2.30";
      };
      hostsRejected = {
        empty = "";
        single-label = "app";
        two-hosts = "a.${domain} b.${domain}";
        tab = "a.${domain}\tb.${domain}";
        newline = "a.${domain}\n";
        leading-space = " a.${domain}";
        comma = "a.${domain},b.${domain}";
        double-quoted = ''"a.${domain}"'';
        single-quoted = "'a.${domain}'";
        backticks = "`a.${domain}`";
        wildcard-label = "*.${domain}";
        partial-wildcard = "a*.${domain}";
        trailing-dot = "a.${domain}.";
        leading-dot = ".a.${domain}";
        empty-label = "a..${domain}";
        port = "a.${domain}:8443";
        placeholder = "{env.HOST}";
        placeholder-label = "a.{env.LABEL}.${domain}";
        unicode = "bücher.${domain}";
        underscore = "a_b.${domain}";
        path = "a.${domain}/x";
        scheme = "https://a.${domain}";
      };

      # `route`: the exact generated `routeConfig`; `fail`: its problems.
      fwCases = {
        gated = {
          app.upstream.port = 1;
          route = ''
            import authentik_forward_auth
            reverse_proxy localhost:1
          '';
        };

        # A producer's published URL is used verbatim.
        gated-url = {
          app.upstream.url = "http://127.0.0.1:8400";
          route = ''
            import authentik_forward_auth
            reverse_proxy http://127.0.0.1:8400
          '';
        };

        # Omada's controller: a self-signed HTTPS upstream kept on HTTP/1.1.
        gated-transport = {
          app.upstream = omadaUpstream;
          route = "import authentik_forward_auth\nreverse_proxy localhost:8043 {\n  transport http {\n  tls\n  tls_insecure_skip_verify\n  versions 1.1\n}\n\n}\n";
        };

        bypass = {
          app = {
            upstream.port = 1;
            bypassAuthPaths = [
              "/api/*"
              "/ping"
            ];
          };
          route = "@bypass_auth path /api/* /ping\nhandle @bypass_auth {\n  reverse_proxy localhost:1\n}\nhandle {\n  import authentik_forward_auth\nreverse_proxy localhost:1\n\n}\n";
        };

        bypass-url = {
          app = {
            upstream.url = "https://192.0.2.21:8443";
            bypassAuthPaths = [ "/api/*" ];
          };
          route = "@bypass_auth path /api/*\nhandle @bypass_auth {\n  reverse_proxy https://192.0.2.21:8443\n}\nhandle {\n  import authentik_forward_auth\nreverse_proxy https://192.0.2.21:8443\n\n}\n";
        };

        # Typed backend settings reach both branches; proxyConfig only the
        # gated one, after them.
        bypass-transport = {
          app = {
            upstream = omadaUpstream // {
              port = 2;
            };
            bypassAuthPaths = [ "/api/*" ];
            proxyConfig = "header_up Remote-User {http.reverse_proxy.header.X-authentik-username}";
          };
          route = "@bypass_auth path /api/*\nhandle @bypass_auth {\n  reverse_proxy localhost:2 {\n    transport http {\n  tls\n  tls_insecure_skip_verify\n  versions 1.1\n}\n\n  }\n}\nhandle {\n  import authentik_forward_auth\nreverse_proxy localhost:2 {\n  transport http {\n  tls\n  tls_insecure_skip_verify\n  versions 1.1\n}\n\nheader_up Remote-User {http.reverse_proxy.header.X-authentik-username}\n}\n\n}\n";
        };

        # Bypass needs a client Authorization header; caddy checks the
        # client tokens, swaps in the upstream's, and refuses any other.
        bearer = {
          app = {
            upstream = {
              port = 3;
              host = "192.0.2.20";
            };
            bypassAuthPaths = [ "/v1/*" ];
            upstreamBearerEnvVar = "UPSTREAM_KEY";
            bypassBearerEnvVars = [
              "CLIENT_A"
              "CLIENT_B"
            ];
          };
          route = "@bypass_auth {\n  path /v1/*\n  header Authorization \"Bearer {env.CLIENT_A}\"\nheader Authorization \"Bearer {env.CLIENT_B}\"\n}\nhandle @bypass_auth {\n  reverse_proxy 192.0.2.20:3 {\n    header_up Authorization \"Bearer {env.UPSTREAM_KEY}\"\n  }\n}\n@bypass_refused {\n  path /v1/*\n  header Authorization *\n}\nhandle @bypass_refused {\n  respond \"invalid API key\" 401\n}\nhandle {\n  import authentik_forward_auth\nreverse_proxy 192.0.2.20:3 {\n  header_up Authorization \"Bearer {env.UPSTREAM_KEY}\"\n}\n\n}\n";
        };

        bearer-bypass-header-only = {
          app = {
            upstream.port = 4;
            bypassAuthPaths = [ "/v1/*" ];
            upstreamBearerEnvVar = "UPSTREAM_KEY";
          };
          route = "@bypass_auth {\n  path /v1/*\n  header Authorization *\n}\nhandle @bypass_auth {\n  reverse_proxy localhost:4\n}\nhandle {\n  import authentik_forward_auth\nreverse_proxy localhost:4 {\n  header_up Authorization \"Bearer {env.UPSTREAM_KEY}\"\n}\n\n}\n";
        };

        # A single-page app served from a store path, as acb is.
        static = {
          app.static = {
            root = "/srv/fixture-web";
            spaFallback = true;
            encodings = [
              "zstd"
              "gzip"
            ];
          };
          route = "import authentik_forward_auth\nencode zstd gzip\nroot * /srv/fixture-web\ntry_files {path} {path}/ /index.html\nfile_server\n\n";
        };

        raw-static = {
          app.staticRouteConfig = "root * /srv/x\nfile_server\n";
          route = "import authentik_forward_auth\nroot * /srv/x\nfile_server\n\n";
        };

        bare-proxy-config = {
          app = {
            upstream.port = 5;
            proxyConfig = "  reverse_proxy   localhost:5\n";
          };
          fail = [ (fwBare "bare-proxy-config") ];
        };

        twoplaceholder-proxy-config = {
          app = {
            upstream.port = 11;
            proxyConfig = "header_up X-Upstream {env.A}\n";
          };
        };
      }
      // lib.mapAttrs' (
        tn: t:
        lib.nameValuePair "bare-proxy-config-${tn}" {
          app = {
            upstream.port = 12;
            proxyConfig = bareForms.comment t;
          };
          fail = [ (fwBare "bare-proxy-config-${tn}") ];
        }
      ) bareTargets
      // {
        bare-proxy-config-placeholder = {
          app = {
            upstream.port = 5;
            proxyConfig = "reverse_proxy {env.UPSTREAM} # same backend\n";
          };
          fail = [ (fwBare "bare-proxy-config-placeholder") ];
        };

        h3-with-other-version = {
          app = {
            upstream = {
              port = 9;
              transport = {
                tls = true;
                versions = [
                  "3"
                  "1.1"
                ];
              };
            };
          };
          fail = [
            "${fw "h3-with-other-version"}.upstream.transport.versions: `3` (HTTP/3) must be the only version; Caddy offers no fallback from HTTP/3 to the upstream."
          ];
        };

        h3-only = {
          app.upstream = {
            port = 10;
            transport = {
              tls = true;
              versions = [ "3" ];
            };
          };
          route = "import authentik_forward_auth\nreverse_proxy localhost:10 {\n  transport http {\n  tls\n  versions 3\n}\n\n}\n";
        };

        header-proxy-config = {
          app = {
            upstream.port = 6;
            proxyConfig = "header_up -X-authentik-meta\n";
          };
        };

        static-with-bypass = {
          app = {
            static.root = "/srv/x";
            bypassAuthPaths = [ "/api/*" ];
          };
          fail = [ (fwStaticMessage "static-with-bypass") ];
        };

        static-with-proxy-config = {
          app = {
            static.root = "/srv/x";
            proxyConfig = "header_up X-A b\n";
          };
          fail = [ (fwStaticMessage "static-with-proxy-config") ];
        };

        upstream-and-static = {
          app = {
            upstream.port = 7;
            staticRouteConfig = "file_server\n";
          };
          fail = [ (fwStaticMessage "upstream-and-static") ];
        };

        upstream-without-target = {
          app.upstream.flushInterval = "-1";
          fail = [
            "${fw "upstream-without-target"}.upstream: set exactly one of `port` (with `host`) and `url`."
          ];
        };

        no-backend = {
          app = { };
          fail = [ (fwStaticMessage "no-backend") ];
        };

        skip-verify-without-tls = {
          app.upstream = {
            port = 8;
            transport.insecureSkipVerify = true;
          };
          fail = [
            "${fw "skip-verify-without-tls"}.upstream.transport.insecureSkipVerify requires `${fw "skip-verify-without-tls"}.upstream.transport.tls` (or an `https://` `${fw "skip-verify-without-tls"}.upstream.url`); without TLS there is no certificate to skip."
          ];
        };
      }
      // lib.mapAttrs' (
        k: host:
        lib.nameValuePair "host-ok-${k}" {
          app = {
            inherit host;
            upstream.port = 13;
          };
        }
      ) hostsAccepted
      // lib.mapAttrs' (
        k: host:
        lib.nameValuePair "host-bad-${k}" {
          app = {
            inherit host;
            upstream.port = 14;
          };
          fail = [ (fwHostMessage "host-bad-${k}" host) ];
        }
      ) hostsRejected;

      fwReport =
        name: c:
        let
          a = fwApp name c.app;
          got = lib.sort lib.lessThan (forwardAuthRoute.problems name a);
          want = lib.sort lib.lessThan (c.fail or [ ]);
          show = ls: lib.concatMapStrings (l: "\n    ${l}") ls;
          route = forwardAuthRoute.routeConfig a;
        in
        lib.optional (got != want) ''
          forward-auth ${name}: problems differ
            want:${show want}
            got:${show got}''
        ++
          lib.optional (c ? route && route != c.route)
            "forward-auth ${name}: route differs\n  want: ${builtins.toJSON c.route}\n  got:  ${builtins.toJSON route}";

      # The same-name guard, against `myCaddy.apps` as the caddy module
      # merges it. `extra`: further definitions of the generated route;
      # `fail`: the guard's messages; `caddyFail`: the route's own
      # `myCaddy.apps` messages, which miss a concatenated `routeConfig`.
      ownerApp = fwApp "owned" { upstream.port = 15; };
      ownerCases = {
        generated-only.extra = [ ];
        concatenated-route = {
          extra = [ { routeConfig = "respond 403\n"; } ];
          fail = [ (fwOwnerMessage "owned") ];
        };
        repeated-route = {
          extra = [ { routeConfig = forwardAuthRoute.routeConfig ownerApp; } ];
          fail = [ (fwOwnerMessage "owned") ];
        };
        added-upstream = {
          extra = [ { upstream.port = 16; } ];
          caddyFail = [ (exactlyOne "owned" 2) ];
        };
      };
      ownerReport =
        name: c:
        let
          cfg = evalCaddy {
            owned = lib.mkMerge (
              [
                {
                  inherit (ownerApp) host;
                  routeConfig = forwardAuthRoute.routeConfig ownerApp;
                }
              ]
              ++ c.extra
            );
          };
          got = forwardAuthRoute.routeOwnerProblems "owned" ownerApp cfg.myCaddy.apps.owned;
          want = c.fail or [ ];
          gotCaddy = failures cfg;
          wantCaddy = c.caddyFail or [ ];
          show = ls: lib.concatMapStrings (l: "\n    ${l}") ls;
        in
        lib.optional (got != want) ''
          route-owner ${name}: problems differ
            want:${show want}
            got:${show got}''
        ++ lib.optional (gotCaddy != wantCaddy) ''
          route-owner ${name}: myCaddy.apps messages differ
            want:${show wantCaddy}
            got:${show gotCaddy}'';

      report = lib.concatStringsSep "\n" (
        lib.concatLists (lib.mapAttrsToList caseReport cases)
        ++ lib.concatLists (lib.mapAttrsToList typeErrorReport typeErrors)
        ++ lib.concatLists (lib.mapAttrsToList fwReport fwCases)
        ++ lib.concatLists (lib.mapAttrsToList ownerReport ownerCases)
      );

      reportCheck =
        name: summary: report:
        pkgs.runCommand name
          {
            passAsFile = [ "report" ];
            inherit report;
          }
          ''
            ${if report == "" then "echo ${lib.escapeShellArg summary}" else ''cat "$reportPath"; exit 1''}
            touch "$out"
          '';

      # Composition: tests-server plus every route consumer it leaves dormant.
      dormantRoutes = [
        "bambuddy"
        "omada"
        "omnigent"
      ];
      composed =
        (inputs.self.nixosConfigurations.tests-server.extendModules {
          modules = [
            inputs.self.modules.nixos.bambuddy
            inputs.self.modules.nixos.omada
            { myOmnigent.enable = true; }
          ];
        }).config;
      composedFailures = lib.filter (
        m: lib.hasPrefix "myCaddy.apps" m || lib.hasPrefix "myAuthentik.forwardAuthApps" m
      ) (map (a: a.message) (lib.filter (a: !a.assertion) composed.assertions));
      composedMissing = lib.subtractLists (lib.attrNames composed.myCaddy.apps) dormantRoutes;
      compositionReport = lib.concatStringsSep "\n" (
        map (m: "composition: ${m}") composedFailures
        ++ lib.optional (
          composedMissing != [ ]
        ) "composition: dormant routes not rendered: ${toString composedMissing}"
      );
    in
    {
      checks = {
        caddy-routes =
          reportCheck "caddy-routes"
            "caddy-routes: ${toString (lib.length (lib.attrNames cases))} route cases, ${toString (lib.length (lib.attrNames typeErrors))} type errors, ${toString (lib.length (lib.attrNames fwCases))} forward-auth cases (${toString (lib.length (lib.attrNames hostsAccepted))} accepted and ${toString (lib.length (lib.attrNames hostsRejected))} rejected hosts), ${toString (lib.length (lib.attrNames ownerCases))} route-owner cases passed"
            report;
      }
      // lib.optionalAttrs (system == "x86_64-linux") {
        caddy-routes-composition =
          reportCheck "caddy-routes-composition"
            "caddy-routes-composition: ${toString (lib.length (lib.attrNames composed.myCaddy.apps))} routes on tests-server with ${toString dormantRoutes} composed passed"
            compositionReport;
      };
    };
}
