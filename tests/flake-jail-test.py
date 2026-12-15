"""Regression checks for the generated jail launcher (run by nix flake check)."""
from pathlib import Path

for name, sessions in (
    ("default", "/build/yap config/yap/sessions"),
    ("custom", "/build/custom sessions"),
):
    args = Path(f"{name}.args").read_bytes().decode().rstrip("\0").split("\0")
    binds = [(args[i + 1], args[i + 2]) for i, arg in enumerate(args) if arg == "--bind"]
    cache = "/build/yap cache/yap/sessions"
    assert (sessions, sessions) in binds, binds
    assert (cache, cache) in binds, binds
    assert set(binds) == {
        (str(Path.cwd()), str(Path.cwd())),
        ("/build/yap config/yap", "/build/yap config/yap"),
        (sessions, sessions),
        (cache, cache),
    }, binds  # No project-local or third session store.
    assert not any(".yap-sessions" in arg for arg in args), args
    assert not Path(".yap-sessions").exists()
    for root in (sessions, cache):
        assert Path(root).is_dir(), root
        assert not Path(root).is_relative_to(Path.cwd()), root
    env = {args[i + 1]: args[i + 2] for i, arg in enumerate(args) if arg == "--setenv"}
    assert env["XDG_CONFIG_HOME"] == "/build/yap config", env
    assert env["XDG_CACHE_HOME"] == "/build/yap cache", env
    # The writable roots must follow the read-only instruction mounts.
    instructions = max(
        i for i, arg in enumerate(args)
        if arg == "--ro-bind" and args[i + 1].startswith("/build/yap config/yap/")
    )
    for root in (sessions, cache):
        mount = next(i for i, arg in enumerate(args) if arg == "--bind" and args[i + 1] == root)
        assert mount > instructions, args
print("jail launcher: default/custom roots, same-path binds, XDG environment, no relocation: OK")
