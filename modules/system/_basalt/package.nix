# Basalt built from source (#1232). Upstream ships no Nix packaging, and
# its release archives assume an FHS system with CUDA and a Python env
# already installed, so this builds the pinned commit the way its README
# does and lays the result out as `basalt serve` expects to find it: the
# engine in bin/, the Python server in serve/ and tools/, and the expert
# profiles in data/, all under one install root (`install_root()` is the
# directory above the executable).
{
  lib,
  cudaPackages,
  fetchFromGitHub,
  cmake,
  ninja,
  autoAddDriverRunpath,
  python3,
  # Architecture ids for -DBASALT_MODELS. A pack of a model left out
  # fails at load and names the rebuild it needs.
  models,
  # Basalt compiles for exactly one capability, 12.0 or 12.1.
  cudaCapability,
}:
let
  # The server's own requirements.txt, from nixpkgs rather than its pins.
  pythonEnv = python3.withPackages (
    ps: with ps; [
      numpy
      jinja2
      markupsafe
      regex
      pyyaml
      tqdm
      pillow
      pypdf
      psutil
    ]
  );
in
cudaPackages.backendStdenv.mkDerivation {
  pname = "basalt";
  version = "0.7.2";

  src = fetchFromGitHub {
    owner = "jesdga95";
    repo = "basalt";
    rev = "c696074aa19b348df8efcdf2ce5da31f3a61293e";
    hash = "sha256-XL+FJri0ESYZNHGE+plkNxU4AdAB1q+jVQsAbRKDewY=";
  };

  patches = [
    # An alias of "text,code" answers to both names, so one engine serves
    # two roles without a swap between them. Upstream takes one alias per
    # entry, and two entries for one file restart the engine on every
    # switch between them.
    ./aliases.patch
  ];

  nativeBuildInputs = [
    cmake
    ninja
    cudaPackages.cuda_nvcc
    autoAddDriverRunpath
  ];

  buildInputs = with cudaPackages; [
    cuda_cudart
    cuda_crt
    cccl
    libcublas
    cuda_nvrtc
  ];

  cmakeFlags = [
    (lib.cmakeFeature "BASALT_MODELS" (lib.concatStringsSep ";" models))
    (lib.cmakeFeature "CMAKE_CUDA_ARCHITECTURES" (lib.replaceStrings [ "." ] [ "" ] cudaCapability))
    (lib.cmakeBool "BUILD_TESTING" false)
    # NVTX ranges need the header from a CUDA profiler install; nothing
    # here attaches a profiler.
    (lib.cmakeBool "BASALT_NVTX" false)
  ];

  # The build writes its executables into the source tree's bin/, not the
  # build directory, and has no install rules.
  installPhase = ''
    runHook preInstall
    mkdir -p $out/share/doc/basalt
    cp -r ../bin ../serve ../tools ../data $out/
    cp ../LICENSE ../THIRD_PARTY_LICENSES $out/share/doc/basalt/
    rm -rf $out/serve/tests
    runHook postInstall
  '';

  passthru = {
    inherit pythonEnv;
    # `basalt serve` defaults to a venv in the source tree, else python3 on
    # PATH; the module passes this explicitly with --python.
    python = lib.getExe pythonEnv;
  };

  meta = {
    description = "Local LLM inference engine for Blackwell GPUs";
    homepage = "https://github.com/jesdga95/basalt";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
    mainProgram = "basalt";
  };
}
