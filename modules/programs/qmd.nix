# QMD: on-device keyword and semantic search over the Obsidian vault
# (#1044). Operator docs: docs/runbooks/vault-search.md.
#
# The package is upstream's flake build with one change: its wrapper's
# LD_LIBRARY_PATH also carries vulkan-loader. node-llama-cpp ships prebuilt
# CUDA and Vulkan backends that link `libvulkan.so.1` / `libcudart.so.13` by
# soname, and the upstream wrapper `--set`s LD_LIBRARY_PATH (so nothing
# outside can extend it). Without the loader every backend fails to load and
# QMD silently falls back to CPU. Vulkan is used rather than CUDA because
# the loader is a small dependency, while CUDA would pull in cudart and cuBLAS
# 13. The loader comes from the qmd input's own nixpkgs so it matches the
# glibc that upstream's bun runs with. The NVIDIA ICD is found through
# /run/opengl-driver as usual on NixOS.
{ inputs, ... }:
{
  flake.modules.homeManager.qmd =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      inherit (pkgs.stdenv.hostPlatform) system;
      upstream = inputs.qmd.packages.${system}.default;
      inherit (inputs.qmd.inputs.nixpkgs.legacyPackages.${system}) vulkan-loader;

      # --replace-fail: if upstream changes how its wrapper sets the path,
      # the build fails instead of shipping a CPU-only qmd.
      qmd =
        pkgs.runCommand "qmd-${upstream.version}"
          {
            inherit (upstream) version;
            meta = upstream.meta // {
              mainProgram = "qmd";
            };
          }
          ''
            mkdir -p $out/bin
            substitute ${upstream}/bin/qmd $out/bin/qmd \
              --replace-fail "export LD_LIBRARY_PATH='" \
                             "export LD_LIBRARY_PATH='${vulkan-loader}/lib:"
            chmod +x $out/bin/qmd
          '';

      # `update` rescans the collections; `embed` vectorises only chunks whose
      # content hash has no vector yet, so a repeat run is cheap.
      # Serialise overlapping runs with a blocking lock: QMD's own locks do
      # not cover separate processes, and concurrent SQLite writes fail with
      # "database is locked" while a concurrent embed is skipped rather than
      # awaited. Waiting (not `-n`) keeps the guarantee that a caller returns
      # with a fresh index.
      qmd-refresh = pkgs.writeShellApplication {
        name = "qmd-refresh";
        runtimeInputs = [
          qmd
          pkgs.util-linux
        ];
        text = ''
          lock_dir="''${XDG_CACHE_HOME:-$HOME/.cache}/qmd"
          mkdir -p "$lock_dir"
          exec 9>"$lock_dir/refresh.lock"
          flock 9
          qmd update
          qmd embed
        '';
      };

      vault = "${config.home.homeDirectory}/src/second-brain";
      indexConfig = (pkgs.formats.yaml { }).generate "qmd-index.yml" {
        # Shown beside every result, so kept short.
        global_context = "Personal Obsidian vault: home, homelab, health, family, hobbies, life admin.";
        # Declare these because QMD otherwise rewrites index.yml with its defaults.
        # Changing embed requires qmd embed -f to re-vectorise the vault.
        models = {
          embed = "hf:ggml-org/embeddinggemma-300M-GGUF/embeddinggemma-300M-Q8_0.gguf";
          rerank = "hf:ggml-org/Qwen3-Reranker-0.6B-Q8_0-GGUF/qwen3-reranker-0.6b-q8_0.gguf";
          generate = "hf:tobil/qmd-query-expansion-1.7B-gguf/qmd-query-expansion-1.7B-q4_k_m.gguf";
        };
        collections = {
          notes = {
            path = "${vault}/notes";
            pattern = "**/*.md";
            context."/" = "Main note store. The frontmatter `category` field gives the note type.";
          };
          ai-summaries = {
            path = "${vault}/ai-summaries";
            pattern = "**/*.md";
            context."/" = "LLM-generated syntheses of raw sources (category: ai-summary). Regenerable.";
          };
          # Raw agent-retrieved sources: large and noisy, so only searched
          # when named (`-c ai-research`).
          ai-research = {
            path = "${vault}/sources/ai-research";
            pattern = "**/*.md";
            includeByDefault = false;
            context."/" = "Raw sources retrieved by research agents; summarised in ai-summaries.";
          };
        };
      };
    in
    {
      options.myQmd.packages = lib.mkOption {
        type = lib.types.attrsOf lib.types.package;
        readOnly = true;
        description = ''
          The QMD CLI and its refresh command, keyed by name, for consumers
          that need them on another PATH (the Omnigent host).
        '';
      };

      config = {
        myQmd.packages = { inherit qmd qmd-refresh; };

        home.packages = builtins.attrValues config.myQmd.packages;

        # Declared here, so the collection set is reviewable rather than
        # accumulated by `qmd collection add`. Activation copies it in as a
        # plain file on every switch, which discards CLI edits
        # (`collection add/rm`, `context add`): change this instead. It can't
        # be an `xdg.configFile` symlink, because QMD resolves the symlink
        # and opens its lock sidecar (`index.yml.lock.sqlite`) beside the
        # target, which is read-only in the store, so every command fails.
        # The index and GGUF models live under $XDG_CACHE_HOME/qmd, QMD's
        # default.
        home.activation.qmdIndexConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          run install -D -m 0644 ${indexConfig} \
            ${lib.escapeShellArg "${config.xdg.configHome}/qmd/index.yml"}
        '';
      };
    };
}
