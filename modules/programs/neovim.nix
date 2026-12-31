# Neovim - HM module
# Heavy developer setup: LSPs, formatters, linters, language runtimes.
# Lives outside `core` so server profiles can ship vanilla nvim instead.
_: {
  flake.modules.homeManager.neovim =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    let
      # Vendor languages beyond Neovim's core parsers/queries (c, lua, markdown,
      # markdown_inline, query, vim, vimdoc). Duplicating those risks ABI skew.
      # Add filetype aliases in lua/treesitter.lua when a parser name differs.
      tsLangs = [
        "nix"
        "python"
        "yaml"
        "bash"
        "json"
        "hcl"
        "go"
        "rust"
        "toml"
      ];

      # nvim-dap launches the debug adapter with this wrapper instead of
      # whichever `python3` is first on PATH, which rarely has debugpy. The
      # debuggee still runs under the `pythonPath` in plugins/dap.lua.
      debugpyAdapter = pkgs.writeShellScriptBin "debugpy-adapter" ''
        exec ${pkgs.python313.withPackages (ps: [ ps.debugpy ])}/bin/python -m debugpy.adapter "$@"
      '';

      tsPlugin = pkgs.vimPlugins.nvim-treesitter;
      tsTextobjectsSrc = pkgs.vimPlugins.nvim-treesitter-textobjects.src;

      # Parser, query and textobject sources all follow the nixpkgs pin. Only
      # artifacts are used; runtime activation uses Neovim's native API.
      # Copy files into real directories: symlinkJoin can link a whole query
      # directory from the first source and hide the second source's textobjects.
      nvimTreesitterVendored = pkgs.runCommandLocal "nvim-treesitter-vendored" { } ''
        mkdir -p "$out/parser"
        ${lib.concatMapStringsSep "\n" (l: ''
          cp -L ${tsPlugin.passthru.grammarPlugins.${l}}/parser/*.so "$out/parser/"
          mkdir -p "$out/queries/${l}"
          cp -L ${tsPlugin.passthru.queries.${l}}/queries/${l}/*.scm "$out/queries/${l}/"
          if [ -d "${tsTextobjectsSrc}/queries/${l}" ]; then
            cp -L "${tsTextobjectsSrc}/queries/${l}"/*.scm "$out/queries/${l}/"
          fi
        '') tsLangs}
      '';
    in
    {
      programs.neovim = {
        enable = true;

        withPython3 = true;
        withNodeJs = true;
        # Default in HM 26.05 is `false`; set explicitly to silence the
        # `home.stateVersion < 26.05` migration warning.
        withRuby = true;

        extraPackages = with pkgs; [
          bash-language-server
          codespell
          clang
          lua-language-server
          stylua
          lua51Packages.lua
          lua51Packages.luv
          lua51Packages.luarocks-nix
          lua51Packages.jsregexp
          statix
          nixpkgs-fmt
          dockerfile-language-server
          hadolint
          emmet-language-server
          vscode-langservers-extracted
          nixd
          nil
          prettierd
          prettier
          typescript-language-server
          eslint
          debugpyAdapter
          shellcheck
          taplo
          yaml-language-server
          yamlfmt
          yamllint
          ruff
          shfmt
          isort
          terraform-ls
          tflint
          opentofu
          basedpyright
          ty
          tree-sitter
        ];
      };

      # HM emits its own nvim/init.lua entry, which conflicts with the editable
      # directory symlink. Disable the child so home-manager-files can build.
      xdg.configFile = {
        "nvim".source =
          config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/src/nixos/modules/programs/neovim";
        "nvim/init.lua".enable = lib.mkForce false;

        # Make yamlfmt not fight with yamllint
        "yamlfmt/.yamlfmt".text = ''
          formatter:
            type: basic
            include_document_start: true
        '';
      };

      # Vendored tree-sitter parsers + queries on Neovim's packpath. Neovim
      # auto-adds `pack/*/start/*` dirs, and lazy.nvim re-adds it via
      # `performance.rtp.paths` in lua/plugin-loader.lua (lazy resets the rtp,
      # so the explicit path entry is what keeps it discoverable).
      xdg.dataFile."nvim/site/pack/nix-ts/start/nvim-treesitter-vendored".source = nvimTreesitterVendored;
      home.extraActivationPath = with pkgs; [
        git
        gnumake
        gcc
        config.programs.neovim.finalPackage
      ];

      home.activation.updateNeovimState = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        args=""
        if [[ -z "''${VERBOSE+x}" ]]; then
          args="--quiet"
        fi
        run $args nvim --headless '+Lazy! restore' +qa
      '';
    };
}
