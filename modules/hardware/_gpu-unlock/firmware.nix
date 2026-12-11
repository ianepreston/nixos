# The NVIDIA-signed Falcon/GSP images gpu_unlock loads, extracted from the
# pinned 610.43.03 driver with the project's own scripts. 610 is only the
# firmware source; it is independent of the running driver (upstream
# README FAQ). The extracted bytes are NVIDIA's, unchanged.
#
# The two inputs and their hashes are upstream's
# (packaging/arch/PKGBUILD, firmware/fetch_artifacts.py at the pinned
# rev). Bump them only together with src.nix, when upstream moves its pin.
{
  lib,
  stdenvNoCC,
  callPackage,
  fetchurl,
  python3,
  zstd,
}:
let
  nv = "610.43.03";
  src = callPackage ./src.nix { };
  kernelSource = fetchurl {
    url = "https://download.nvidia.com/XFree86/NVIDIA-kernel-module-source/NVIDIA-kernel-module-source-${nv}.tar.xz";
    hash = "sha256-fhGJI8eiPtw2EU1jJzpG4+BOmvmGlaQiA+esLf6fwdw=";
  };
  installer = fetchurl {
    url = "https://download.nvidia.com/XFree86/Linux-x86_64/${nv}/NVIDIA-Linux-x86_64-${nv}-no-compat32.run";
    hash = "sha256-4IRFHbcwpt8p09dPZVdJxNI248lF99lLUgXoQxj+L5A=";
  };
in
stdenvNoCC.mkDerivation {
  pname = "gpu-unlock-firmware";
  version = nv;
  inherit src;

  nativeBuildInputs = [
    python3
    zstd
  ];

  dontConfigure = true;
  buildPhase = ''
    runHook preBuild
    mkdir nv assets
    tar -xf ${kernelSource} -C nv
    python3 -I firmware/extract_gsp.py ${installer} assets
    python3 -I firmware/extract_boot_assets.py nv/NVIDIA-kernel-module-source-${nv} assets
    runHook postBuild
  '';

  # Only the GA10x (GA102/103/104/106) family's four files: the module's
  # MODULE_FIRMWARE lists every family, and the initrd's modules closure
  # copies whatever of that list exists. Shipping all of it would add
  # gsp_tu10x.bin (15 MB compressed) to every initrd on the ESP for a
  # card amos1 doesn't have. The closure build then logs "missing
  # firmware" for the other families, which is expected.
  installPhase = ''
    runHook preInstall
    fw=$out/lib/firmware/gpu-unlock/${nv}
    install -Dm444 -t $fw \
      assets/gsp_ga10x.bin \
      assets/gsp_boot_ga102.bin \
      assets/gsp_boot_desc_ga102.bin \
      assets/booter_load_ga102.bin
    install -Dm444 assets/NVIDIA-LICENSE $out/share/licenses/gpu-unlock-firmware/NVIDIA-LICENSE
    install -Dm444 firmware/NOTICE.md $out/share/licenses/gpu-unlock-firmware/NOTICE.md
    runHook postInstall
  '';

  meta = {
    description = "NVIDIA ${nv} Falcon/GSP firmware extracted for gpu-unlock";
    homepage = "https://github.com/zagitta/gpu-unlock";
    license = lib.licenses.unfreeRedistributable;
    sourceProvenance = [ lib.sourceTypes.binaryFirmware ];
    platforms = [ "x86_64-linux" ];
  };
}
