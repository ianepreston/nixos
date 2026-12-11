# The gpu_unlock kernel module, built against the host's kernel. It
# installs under `extra/`, so it adds a module and replaces nothing.
{
  lib,
  stdenv,
  callPackage,
  kernel,
  kernelModuleMakeFlags,
}:
let
  src = callPackage ./src.nix { };
in
stdenv.mkDerivation {
  pname = "gpu-unlock";
  version = "2.0.0-unstable-2026-10-28-${kernel.version}";
  inherit src;
  sourceRoot = "${src.name}/kernel/gpu_unlock";

  hardeningDisable = [ "pic" ];
  nativeBuildInputs = kernel.moduleBuildDependencies;

  # Kbuild directly (upstream's wrapper Makefile has no install target).
  # `modules_install` matters: it runs nixpkgs' `cmd_sign` override
  # (kmodigest, from kernelModuleMakeFlags), which writes the
  # `gpu_unlock.ko.cer` the kernel-modules aggregator merges into
  # modules.cer. A bare `install` of the .ko fails that aggregation.
  makeFlags = kernelModuleMakeFlags ++ [
    "-C"
    "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
    "INSTALL_MOD_PATH=${placeholder "out"}"
    "INSTALL_MOD_DIR=extra"
  ];
  # M= is the unpacked source, known only at build time.
  preConfigure = ''
    makeFlagsArray+=("M=$PWD")
  '';
  buildFlags = [ "modules" ];
  installTargets = [ "modules_install" ];

  meta = {
    description = "Ampere pre-driver unlock of full-rate FP16/BF16/TF32 tensor-core math";
    homepage = "https://github.com/zagitta/gpu-unlock";
    license = lib.licenses.gpl2Only;
    platforms = [ "x86_64-linux" ];
  };
}
