{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.yap;
  json = pkgs.formats.json { };
  system = pkgs.stdenv.hostPlatform.system;
  defaultAgent = self.packages.${system}.agent;

  # --- optional bubblewrap filesystem jail --------------------------
  # `programs.yap.jail` builds a launcher that runs the editor (and
  # therefore the yap backend it spawns) inside a bwrap namespace
  # whose filesystem is reduced to the launch directory plus the
  # binds below. That is what bounds a prompt-injected model: it can
  # only touch the case directory and the explicitly mounted Yap data,
  # not the rest of the home dir.
  jailCfg = cfg.jail;
  jailHome = config.home.homeDirectory;
  jailConfigHome = config.xdg.configHome;
  jailCacheHome = config.xdg.cacheHome;
  jailCacheDir = "${jailCacheHome}/yap/sessions";

  # These targets must match harness.setup() when the consumer overrides
  # the harness defaults.
  jailSessionsDir =
    if jailCfg.sessionsDir != null then jailCfg.sessionsDir else "${jailConfigHome}/yap/sessions";
  jailAgentsPath =
    if jailCfg.agentsTargetFile != null then
      jailCfg.agentsTargetFile
    else
      "${jailConfigHome}/yap/AGENTS.md";

  # Env-var names the configured providers and MCP servers read
  # credentials from. MCP servers reference them through their `env`
  # and `headers` maps (values are source env-var names; a header
  # value may carry a literal scheme prefix such as "Bearer ").
  jailEnvNames = lib.unique (
    lib.filter (v: v != null && v != "") (
      lib.mapAttrsToList (_: p: p.api_key_env or null) (cfg.settings.providers or { })
      ++ lib.concatMap (
        s:
        lib.attrValues (s.env or { })
        ++ map (v: lib.last (lib.splitString " " v)) (lib.attrValues (s.headers or { }))
      ) (lib.attrValues (cfg.settings.mcp or { }))
    )
  );

  sourceEnv =
    envFile:
    lib.optionalString (envFile != null) ''
      # Expand shell variables in paths such as $XDG_RUNTIME_DIR at launch.
      if [ -f "${envFile}" ]; then
        set -a
        . "${envFile}"
        set +a
      fi
    '';

  backendLauncher = pkgs.writeShellScriptBin "yap" ''
    ${sourceEnv cfg.envFile}
    exec ${lib.getExe cfg.agentPackage} "$@"
  '';

  jailLib = self.inputs.jail-nix.lib.extend {
    inherit pkgs;
    # jail.nix's default base permissions re-bind every store path in
    # the command's runtime closure. That collides with the wholesale
    # `--ro-bind /nix /nix` added below (a symlinked store path such
    # as Chromium's sandbox cannot be mounted over read-only /nix),
    # and the wholesale bind already exposes the whole closure.
    basePermissions =
      combinators: with combinators; [
        base
        fake-passwd
      ];
  };

  # What to run inside the jail. Defaults to the declarative Neovim
  # build (with wrapRc = false the config itself lives on disk, which
  # the module binds read-only below).
  jailCommand =
    if jailCfg.package != null then
      jailCfg.package
    else if config.programs.nixvim.enable or false then
      config.programs.nixvim.build.package
    else
      throw "programs.yap.jail: `package` must be set (programs.nixvim is not enabled, so there is nothing to wrap)";

  jailedPackage = jailLib "${jailCfg.name}-jailed" jailCommand (
    with jailLib.combinators;
    [
      # nvim is a TUI: `--new-session` would break ^C and the tty.
      no-new-session
      # Bind the launch directory read-write at its real path. jails'
      # base permissions tmpfs the home directory, which removes the
      # parents of any cwd beneath it, so recreate the immediate
      # parent first and then chdir back to the real path so `:pwd`
      # (and the agent's cwd) is the directory you launched from.
      (add-runtime ''
        RUNTIME_ARGS+=(--dir "$(dirname "$PWD")")
        RUNTIME_ARGS+=(--bind "$PWD" "$PWD")
      '')
      (unsafe-add-raw-args "--chdir \"$PWD\"")
      # Expose the whole toolchain: the nix store read-only plus the
      # system and user profile symlink-farms (resolved at runtime —
      # they move on rebuild) and the host PATH.
      (ro-bind "/nix" "/nix")
      (add-runtime ''
        for p in /run/current-system/sw ${escape "${jailHome}/.nix-profile"}; do
          if [ -e "$p" ] || [ -L "$p" ]; then
            t=$(readlink -f "$p" 2>/dev/null || true)
            [ -n "$t" ] && RUNTIME_ARGS+=(--ro-bind "$t" "$p")
          fi
        done
      '')
      (fwd-env "PATH")
      # Yap's config directory stays read-write: the ChatGPT login
      # rewrites its credential via a same-directory rename
      # (chatgpt.json.tmp -> chatgpt.json) and takes a lock file
      # beside it, both of which need the directory itself writable.
      # The rules and provider config are then re-mounted read-only
      # over it, so the only writable leftovers are the session tree
      # and the auth state (chatgpt.json/.lock). The instruction dirs
      # are pre-created on the host so their read-only bind always
      # covers the name — an absent dir must not become writable
      # because the model created it.
      (add-runtime ''
        mkdir -p \
          ${escape "${jailConfigHome}/yap"} \
          ${escape "${jailConfigHome}/yap/skills"} \
          ${escape "${jailConfigHome}/yap/templates"} \
          ${escape "${jailConfigHome}/yap/agents"}
        RUNTIME_ARGS+=(--bind ${escape "${jailConfigHome}/yap"} ${escape "${jailConfigHome}/yap"})
        # Read-only on top of the writable bind above; they must come
        # after it to win.
        RUNTIME_ARGS+=(--ro-bind ${escape "${jailConfigHome}/yap/skills"} ${escape "${jailConfigHome}/yap/skills"})
        RUNTIME_ARGS+=(--ro-bind ${escape "${jailConfigHome}/yap/templates"} ${escape "${jailConfigHome}/yap/templates"})
        RUNTIME_ARGS+=(--ro-bind ${escape "${jailConfigHome}/yap/agents"} ${escape "${jailConfigHome}/yap/agents"})
        # Home Manager config files are symlinks into /nix/store,
        # which is already bound read-only. bwrap cannot mount over
        # a symlink destination; keep the bind for ordinary files.
        for p in ${escape "${jailConfigHome}/yap/settings.json"} ${escape jailAgentsPath}; do
          if [ -L "$p" ]; then
            case "$(readlink -f "$p")" in
              /nix/store/*) continue ;;
            esac
          fi
          RUNTIME_ARGS+=(--ro-bind-try "$p" "$p")
        done
      '')
      # The editor's own config (keymaps, theme, plugins). With
      # wrapRc = false this is a directory in the config home; bind it
      # only when it exists so non-nixvim setups still work.
      (add-runtime ''
        if [ -d ${escape "${jailConfigHome}/nvim"} ]; then
          RUNTIME_ARGS+=(--ro-bind ${escape "${jailConfigHome}/nvim"} ${escape "${jailConfigHome}/nvim"})
        fi
      '')
    ]
    ++ lib.optional jailCfg.network network
    # Skills/agents/templates are instructions the model follows, so
    # they are read-only inside the jail: a prompt-injected model
    # must not be able to rewrite its own rules.
    ++ lib.optionals (jailCfg.extraReadOnlyPaths != [ ]) (
      map (p: try-ro-bind p p) jailCfg.extraReadOnlyPaths
    )
    ++ lib.optionals (jailCfg.extraWritablePaths != [ ]) [
      (add-runtime (
        lib.concatMapStrings (p: ''
          mkdir -p ${escape p}
          RUNTIME_ARGS+=(--bind ${escape p} ${escape p})
        '') jailCfg.extraWritablePaths
      ))
    ]
    # Mount after instruction-directory binds so read-only parents
    # cannot hide the writable session or cache root.
    ++ [
      (add-runtime ''
        mkdir -p ${escape jailSessionsDir} ${escape jailCacheDir}
        RUNTIME_ARGS+=(--bind ${escape jailSessionsDir} ${escape jailSessionsDir})
        RUNTIME_ARGS+=(--bind ${escape jailCacheDir} ${escape jailCacheDir})
      '')
      (set-env "XDG_CONFIG_HOME" jailConfigHome)
      (set-env "XDG_CACHE_HOME" jailCacheHome)
    ]
    # Last, so it wins over the instruction-directory bind above. Guarded at
    # runtime: the override file is user-managed and may not exist yet.
    ++ lib.optional (jailCfg.agentsFile != null) (add-runtime ''
      if [ -f ${escape jailCfg.agentsFile} ]; then
        RUNTIME_ARGS+=(--ro-bind ${escape jailCfg.agentsFile} ${escape jailAgentsPath})
      fi
    '')
    ++ lib.optional (jailCfg.modelGroups != { }) (
      set-env "YAP_MODEL_GROUPS" (builtins.toJSON jailCfg.modelGroups)
    )
    ++ map (v: try-fwd-env v) jailEnvNames
  );

  jailLauncher = pkgs.writeShellScriptBin jailCfg.name ''
    ${sourceEnv (if jailCfg.envFile != null then jailCfg.envFile else cfg.envFile)}
    exec ${lib.concatStringsSep " " jailCfg.preExec} ${lib.getExe jailedPackage} "$@"
  '';
in
{
  options.programs.yap = with lib; {
    enable = mkEnableOption "yap — buffer-as-conversation LLM chat for Neovim";

    agentPackage = mkOption {
      type = types.package;
      default = defaultAgent;
      defaultText = literalExpression "inputs.yap.packages.\${system}.agent";
      description = "The yap backend binary package.";
    };

    settings = mkOption {
      type = json.type;
      default = { };
      example = {
        providers.moonshot = {
          base_url = "https://api.moonshot.ai/v1";
          api_key_env = "MOONSHOT_API_KEY";
        };
        mcp = {
          exa = {
            url = "https://mcp.exa.ai/mcp";
            headers = {
              "x-api-key" = "EXA_API_KEY";
            };
          };
        };
      };
      description = ''
        Agent configuration, written to
        {file}`$XDG_CONFIG_HOME/yap/settings.json` (default
        {file}`~/.config/yap/settings.json`).
        Keys are `providers` (name → base_url + api_key_env, or
        auth = "chatgpt" for a `yap login` subscription) and `mcp`
        (server name → stdio command/args/env or http url/headers,
        with credentials referenced by environment-variable name).
        Model prices come from the committed catalog in agent/price.
      '';
    };

    envFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = literalExpression ''"/run/agenix/my-api-keys"'';
      description = ''
        Shell file sourced by the generated backend launcher before
        starting the agent. Keep key values out of Nix settings.
      '';
    };

    backendPackage = mkOption {
      type = types.package;
      readOnly = true;
      default = backendLauncher;
      description = "Generated backend launcher; pass its executable to harness.setup({ bin = ... }).";
    };

    jail = {
      enable = mkEnableOption ''
        a bubblewrap launcher that runs the editor in a filesystem jail.
        The jail exposes the launch directory (read-write), the nix
        store and profile toolchain (read-only), yap's own config,
        session root and session-cache root, and nothing else: the rest
        of the home directory — `~/.ssh`,
        other projects, notes — simply is not mounted. This is what
        bounds a prompt-injected model. Linux only, and NOT a network
        boundary: it does not isolate the network namespace, so pair
        it with a VPN wrapper (see {option}`preExec`) if you need
        anonymity'';

      name = mkOption {
        type = types.str;
        default = "yap-jail";
        description = "Name of the launcher this adds to {file}`$PATH`.";
      };

      package = mkOption {
        type = types.nullOr types.package;
        default = null;
        defaultText = literalExpression "config.programs.nixvim.build.package";
        example = literalExpression "config.programs.nixvim.build.package";
        description = ''
          Command to run inside the jail. Defaults to the declarative
          Neovim build when {option}`programs.nixvim.enable` is set.
          With `wrapRc = false` the editor config lives in
          {file}`$XDG_CONFIG_HOME/nvim`, which the jail binds
          read-only; editor *state* (shada/undo/sessions) stays
          ephemeral on the jail's tmpfs home.
        '';
      };

      preExec = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = literalExpression ''[ "/run/wrappers/bin/tunnel" ]'';
        description = ''
          Command words to place in front of the jailed command, for
          hooks that must run *outside* bubblewrap. A setuid network
          namespace wrapper belongs here: bwrap sets `NoNewPrivs`, so
          it has to be the outermost process, never the inner one.
        '';
      };

      envFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Override {option}`programs.yap.envFile` for the jail.
          Sourced outside bubblewrap; only configured credential
          variable names are forwarded inside.
        '';
      };

      sessionsDir = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Absolute host session root, mounted read-write at the same
          path inside the jail. Set this to match harness.setup() when
          it uses a non-default `sessions_dir`. Sessions are not moved
          into the project. The session cache is mounted separately at
          {file}`${jailCacheDir}`, also at its real host path.
        '';
      };

      agentsTargetFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Target for the jail's `agentsFile` override. Set this when
          harness.setup() uses a non-default `agents_file`.
        '';
      };

      network = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Share the host network namespace (plus TLS/DNS files).
          Setting this to false removes network access entirely, which
          makes exfiltration from the jail impossible but also breaks
          model providers — it is only useful with a pre-populated
          local model endpoint.
        '';
      };

      agentsFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Bind this file over the harness's `agents_file` path inside
          the jail, so this launcher gets different system prompt
          rules while a normal session keeps the shared ones. The
          content is read by the harness at session creation; the
          file is not merged with the normal harness rules.
        '';
      };

      modelGroups = mkOption {
        type = types.attrsOf types.str;
        default = { };
        example = {
          flash = "deepseek/deepseek-flash";
        };
        description = ''
          Model groups to override inside the jail, merged over the
          harness's configured `model_groups` (highest priority).
          Forwarded as `YAP_MODEL_GROUPS` (JSON), which the harness
          merges during setup(). Use this to pin the jail to
          providers reachable through its egress — for example a
          public deepseek endpoint instead of a tailscale-only local
          model.
        '';
      };

      extraReadOnlyPaths = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = ''
          Additional host paths to bind read-only at the same path
          inside the jail. Missing paths are ignored.
        '';
      };

      extraWritablePaths = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = literalExpression ''[ "''${config.home.homeDirectory}/.local/share/nvim/site/spell" ]'';
        description = ''
          Additional host paths to bind read-write at the same path
          inside the jail (created if absent). Use for data that is
          expensive to regenerate — spell dictionaries, for instance,
          are re-downloaded on every launch without this.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    xdg.configFile."yap/settings.json" = lib.mkIf (cfg.settings != { }) {
      source = json.generate "settings.json" cfg.settings;
    };

    assertions = [
      {
        assertion = !jailCfg.enable || lib.hasPrefix "/" jailSessionsDir;
        message = "programs.yap.jail.sessionsDir must be an absolute host path matching harness.setup().";
      }
      {
        assertion = !jailCfg.enable || pkgs.stdenv.hostPlatform.isLinux;
        message = "programs.yap.jail: bubblewrap jails are Linux-only.";
      }
    ];

    home.packages = [
      backendLauncher
    ]
    ++ lib.optional (jailCfg.enable && pkgs.stdenv.hostPlatform.isLinux) jailLauncher;
  };
}
