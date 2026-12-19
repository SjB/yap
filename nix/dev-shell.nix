{ nixpkgs, system }:
let
  # Test the supported floor, not the user's ambient/nightly editor.
  # Keep this release override local to the dev shell and its launchers;
  # consumers and the nixpkgs lock retain their own package choices.
  pkgs = nixpkgs.legacyPackages.${system}.extend (
    final: prev: {
      neovim-unwrapped = prev.neovim-unwrapped.overrideAttrs (old: {
        version = "0.13.0";
        src = final.fetchFromGitHub {
          owner = "neovim";
          repo = "neovim";
          tag = "v0.13.0";
          hash = "sha256-eV7Ur/mQdD7X5rk3MNDKn+If/b/e72tuX1P+AM25z6I=";
        };
        # Match v0.13.0's cmake.deps/deps.txt without changing the
        # lock or grammars used by other packages (e.g. nvim-treesitter).
        treesitter-parsers =
          old.treesitter-parsers
          // builtins.listToAttrs (
            map
              (name: {
                inherit name;
                value = old.treesitter-parsers.${name}.overrideAttrs {
                  src = final.fetchurl {
                    url = "https://github.com/tree-sitter-grammars/tree-sitter-markdown/archive/v0.5.4.tar.gz";
                    hash = "sha256:481ce2c1cce7b1130bc8455c186052bd0fa461f1ff488666994c6a3da7fca2ac";
                  };
                };
              })
              [
                "markdown"
                "markdown_inline"
              ]
          );
      });
      # v0.13.0 renamed the desktop file; the pinned wrapper still
      # recreates it under the old name. Keep all other wrapper hooks.
      neovim = prev.neovim.overrideAttrs (old: {
        postBuild =
          builtins.replaceStrings
            [ "/share/applications/nvim.desktop" ]
            [ "/share/applications/org.neovim.nvim.desktop" ]
            old.postBuild;
      });
    }
  );

  # markdown + markdown_inline grammars for Neovim's built-in
  # treesitter (auto-discovered from parser/*.so on the runtimepath).
  markdownParsers = pkgs.symlinkJoin {
    name = "yap-markdown-parsers";
    paths = [
      pkgs.vimPlugins.nvim-treesitter.grammarPlugins.markdown
      pkgs.vimPlugins.nvim-treesitter.grammarPlugins.markdown_inline
    ];
  };

  # Same grammars plus nvim-treesitter's highlight queries.
  markdownTreesitter = pkgs.symlinkJoin {
    name = "yap-markdown-treesitter";
    paths = [
      pkgs.vimPlugins.nvim-treesitter
      markdownParsers
    ];
  };

  # Clean dev Neovim, this plugin only. The launcher below adds
  # treesitter highlighting on top of the same clean base.
  yap-nvim = pkgs.writeShellApplication {
    name = "yap-nvim";
    runtimeInputs = [ pkgs.neovim ];
    text = ''
      root="''${YAP_ROOT:-$(pwd)}"
      # Ignore an ambient Neovim install (e.g. a home-manager nightly):
      # otherwise its VIMRUNTIME shadows the Nix neovim's own runtime.
      unset VIM VIMRUNTIME
      exec nvim -u NONE -i NONE --cmd "set rtp^=$root" -c "runtime! plugin/yap.lua" -c "lua require('harness').setup()" "$@"
    '';
  };

  # Clean + markdown treesitter syntax highlighting.
  yap-nvim-treesitter = pkgs.writeShellApplication {
    name = "yap-nvim-treesitter";
    runtimeInputs = [ pkgs.neovim ];
    text = ''
      root="''${YAP_ROOT:-$(pwd)}"
      unset VIM VIMRUNTIME
      exec nvim -u NONE -i NONE \
        --cmd "set rtp^=$root,${markdownTreesitter}" \
        -c "runtime! plugin/yap.lua" \
        -c "lua require('harness').setup()" \
        -c "lua vim.api.nvim_create_autocmd('FileType', { pattern = 'markdown', callback = function(e) vim.treesitter.start(e.buf, 'markdown') end })" \
        "$@"
    '';
  };
in
{
  default = pkgs.mkShell {
    packages = [
      pkgs.go
      pkgs.neovim
      pkgs.python3 # mock providers
      pkgs.vimPlugins.mini-nvim # mini.test: the Lua suite's framework (tests/minitest.lua)
      # Test/lint tooling the suite shells out to: ripgrep backs the
      # search/glob tools' tests; golangci-lint enforces .golangci.yml.
      pkgs.ripgrep
      pkgs.golangci-lint
      yap-nvim
      yap-nvim-treesitter
    ];

    shellHook = ''
      export YAP_ROOT="$(pwd)"
      # The Lua suite runs under mini.test; tests/run.sh falls back to
      # nixpkgs when this is unset (and outside the devShell).
      export YAP_MINI_NVIM="${pkgs.vimPlugins.mini-nvim}"
      if [ -d "$YAP_ROOT/agent" ]; then
        export YAP_CACHE="''${XDG_CACHE_HOME:-$HOME/.cache}/yap"
        export YAP_BIN="$YAP_CACHE/bin/yap"
        mkdir -p "$YAP_CACHE/bin"
        # tests/run.sh (and tests/fast.sh) build the agent themselves,
        # so CI steps that call them set YAP_SKIP_BUILD=1 to avoid a
        # redundant eager build. Interactive dev shells keep the build
        # so `yap send` works without an explicit build step.
        if [ -z "''${YAP_SKIP_BUILD:-}" ]; then
          if ( cd "$YAP_ROOT" && CGO_ENABLED=0 ${pkgs.go}/bin/go build -o "$YAP_BIN" ./agent ); then
            echo "yap: built agent -> $YAP_BIN"
          else
            echo "yap: agent build failed (see above); Neovim still usable, send() will not work" >&2
          fi
        fi
        export PATH="$YAP_CACHE/bin:$PATH"
      else
        echo "yap: run 'nix develop' from the repo root (agent/ not found)" >&2
      fi
      echo "yap: yap-nvim (clean) | yap-nvim-treesitter"
    '';
  };
}
