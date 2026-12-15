# Evaluate the Home Manager module without adding Home Manager as a flake input.
# Capture the real jail.nix launcher's argv; no user namespaces are needed in CI.
{ self, pkgs }:
let
  inherit (pkgs) lib;
  capture = pkgs.writeShellScriptBin "bwrap" ''
    printf '%s\0' "$@"
  '';
  testPkgs = pkgs // {
    bubblewrap = capture;
  };
  evaluate =
    sessionsDir:
    lib.evalModules {
      specialArgs.pkgs = testPkgs;
      modules = [
        self.homeManagerModules.default
        ({ ... }: {
          options = {
            home.homeDirectory = lib.mkOption { type = lib.types.str; };
            home.packages = lib.mkOption {
              type = lib.types.listOf lib.types.package;
              default = [ ];
            };
            xdg.configHome = lib.mkOption { type = lib.types.str; };
            xdg.cacheHome = lib.mkOption { type = lib.types.str; };
            xdg.configFile = lib.mkOption {
              type = lib.types.attrs;
              default = { };
            };
            assertions = lib.mkOption {
              type = lib.types.listOf lib.types.attrs;
              default = [ ];
            };
          };
          config = {
            home.homeDirectory = "/build/yap home";
            xdg.configHome = "/build/yap config";
            xdg.cacheHome = "/build/yap cache";
            programs.yap = {
              enable = true;
              agentPackage = pkgs.hello;
              jail = {
                enable = true;
                package = pkgs.hello;
                network = false;
                inherit sessionsDir;
              };
            };
          };
        })
      ];
    };
  defaults = evaluate null;
  custom = evaluate "/build/custom sessions";
  relative = evaluate "relative/sessions";
  launcher = evaluation: lib.getExe (lib.last evaluation.config.home.packages);
in
assert !(defaults.options.programs.yap.jail ? sessionsInCwd);
assert lib.all (a: a.assertion) defaults.config.assertions;
assert lib.all (a: a.assertion) custom.config.assertions;
assert lib.any (a: !a.assertion) relative.config.assertions;
pkgs.runCommand "yap-flake-jail-test" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  mkdir -p "/build/yap home" /build/project
  export HOME="/build/yap home" LANG=C TERM=dumb
  # Deliberately conflicting ambient XDG paths: the launcher must supply the
  # configured paths to Lua rather than clearing them and using ~/.config.
  export XDG_CONFIG_HOME=/build/wrong-config XDG_CACHE_HOME=/build/wrong-cache
  cd /build/project
  ${launcher defaults} > default.args
  ${launcher custom} > custom.args
  python3 ${./flake-jail-test.py}
  touch "$out"
''
