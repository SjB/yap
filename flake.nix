{
  description = "yap — the Neovim buffer is the conversation; a Go backend streams LLM replies into it";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  # Only used by `programs.yap.jail` (the optional bubblewrap launcher).
  # jail.nix is a dependency-free Nix library, so this costs consumers a
  # single small source fetch and nothing else.
  inputs.jail-nix.url = "sourcehut:~alexdavid/jail.nix";

  outputs =
    { self, nixpkgs, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      packages = forAllSystems (
        system:
        import ./nix/packages.nix {
          inherit self system;
          pkgs = nixpkgs.legacyPackages.${system};
        }
      );

      devShells = forAllSystems (
        system:
        import ./nix/dev-shell.nix {
          inherit nixpkgs system;
        }
      );

      checks = forAllSystems (system: {
        jail = import ./tests/flake-jail.nix {
          inherit self;
          pkgs = nixpkgs.legacyPackages.${system};
        };
      });

      homeManagerModules.default = import ./nix/home-manager.nix { inherit self; };
    };
}
