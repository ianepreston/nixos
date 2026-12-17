# Python package-set overlay replacing `orjson` with Trail of Bits'
# `meteorjson` fork.
#
# orjson 3.10.6 through 3.13.0 carry unpatched critical
# bugs, including arbitrary code execution when serializing untrusted data
# and deserialization-cache poisoning (CVE-2026-111182, CVE-2026-111186,
# CVE-2026-111189, CVE-2026-120505, CVE-2026-120506):
# https://blog.trailofbits.com/2026/12/10/unpatched-critical-vulnerabilities-in-orjson/
#
# meteorjson keeps the orjson 3.13 API and only fixes those issues. It is
# maintained until 2027-05-31, so this overlay is a stopgap. Drop it once
# orjson ships a fixed release (or nixpkgs swaps it out); move the consumers
# to stdlib json/pydantic_core if that never happens.
#
# Shape: `meteorjson` is built from source as its own package. `orjson` then
# becomes a tiny pure-python package whose dist-info is still "orjson 3.13.0",
# so dependents' runtime-deps checks pass. Its `orjson` module is the
# fork's own compat alias (orjson-compat/_meteorjson_orjson/orjson), which
# sets sys.modules["orjson"] to meteorjson. The upstream compat wheel uses a
# .pth import hook instead, but nix python deps arrive on sys.path without
# site processing, so .pth files are not run for them. A real module works.
#
# Apply with `python.override { packageOverrides = ...; }` (or HA's
# `packageOverrides` argument) on the package sets that need it.
final: _prev:
let
  # renovate: datasource=github-releases depName=trailofbits/meteorjson
  version = "3.13.0";
  src = final.pkgs.fetchFromGitHub {
    owner = "trailofbits";
    repo = "meteorjson";
    rev = "v3.13.0";
    hash = "sha256-NqBn9pSzHWKkMtzb1Ck7KUdK+Ea/t4bvIbz2vuGrqnU=";
  };
  meteorjson = final.buildPythonPackage {
    pname = "meteorjson";
    inherit version src;
    pyproject = true;

    cargoDeps = final.pkgs.rustPlatform.fetchCargoVendor {
      inherit src;
      name = "meteorjson-${version}";
      # regen-hash: nixosConfigurations.hpp-1.config.services.home-assistant.package.python3Packages.meteorjson.cargoDeps
      hash = "sha256-UsBdRcU6YmRNJOQ9KPR182Xvf3cLsyNrt3Jnp6Y2JLQ=";
    };

    nativeBuildInputs = with final.pkgs.rustPlatform; [
      cargoSetupHook
      maturinBuildHook
    ];

    pythonImportsCheck = [ "meteorjson" ];
  };
in
{
  inherit meteorjson;

  orjson = final.buildPythonPackage {
    pname = "orjson";
    inherit version src;
    pyproject = true;
    build-system = [ final.setuptools ];
    dependencies = [ meteorjson ];

    # Replace the source tree with a minimal "orjson" distribution around
    # the fork's alias module.
    postUnpack = ''
      shim=$(mktemp -d)
      mkdir -p "$shim/orjson"
      cp "$sourceRoot/orjson-compat/_meteorjson_orjson/orjson/__init__.py" "$shim/orjson/"
      cp "$sourceRoot/orjson-compat/startup/orjson-stubs/orjson.pyi" "$shim/orjson/__init__.pyi"
      touch "$shim/orjson/py.typed"
      cat > "$shim/pyproject.toml" <<EOF
      [project]
      name = "orjson"
      version = "${version}"
      [build-system]
      requires = ["setuptools"]
      build-backend = "setuptools.build_meta"
      [tool.setuptools.package-data]
      orjson = ["*.pyi", "py.typed"]
      EOF
      sourceRoot=$shim
    '';

    # The alias must resolve to the fork and behave like orjson.
    postInstall = ''
      PYTHONPATH="$out/${final.python.sitePackages}:$PYTHONPATH" ${final.python.interpreter} -c '
      import orjson, meteorjson
      assert orjson is meteorjson, orjson
      assert orjson.loads(b"{\"a\": [1, 2]}") == {"a": [1, 2]}
      assert orjson.dumps({"a": 1}, option=orjson.OPT_SORT_KEYS) == b"{\"a\":1}"
      from orjson import JSONDecodeError, Fragment
      '
    '';
  };
}
