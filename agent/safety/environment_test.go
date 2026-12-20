package safety

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func TestFilterEnvironmentCredentials(t *testing.T) {
	for _, name := range []string{
		"OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GOOGLE_API_KEY", "GEMINI_API_KEY",
		"DEEPSEEK_API_KEY", "MOONSHOT_API_KEY", "OPENROUTER_API_KEY", "ZAI_API_KEY",
		"ANTHROPIC_AUTH_TOKEN", "AZURE_OPENAI_API_KEY", "AWS_ACCESS_KEY_ID",
		"AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN", "AWS_SECURITY_TOKEN",
		"GOOGLE_APPLICATION_CREDENTIALS", "AZURE_CLIENT_SECRET", "DOCKER_AUTH_CONFIG",
		"GH_TOKEN", "GITHUB_TOKEN", "GITHUB_ENTERPRISE_TOKEN", "HF_TOKEN", "NPM_TOKEN",
		"TOKEN", "PASSWORD", "PASSWD", "SECRET", "AUTHORIZATION", "CREDENTIALS",
		"MY_APIKEY", "service_private_key", "service-client-secret", "APP_REFRESH_TOKEN",
		"APP_ID_TOKEN", "APP_ACCESS_TOKEN", "APP_ACCESS_KEY", "APP_API_SECRET",
	} {
		t.Run(name, func(t *testing.T) {
			for _, value := range []string{"opaque", "", "one=two\nthree"} {
				got := filterEnvironment([]string{name + "=" + value}, nil)
				if got == nil || len(got) != 0 {
					t.Fatalf("credential %s survived or nil environment returned: %q", name, got)
				}
			}
		})
	}
}

func TestFilterEnvironmentPreservesRuntime(t *testing.T) {
	env := []string{
		"PATH=/nix/store/bash/bin:/usr/bin", "HOME=/home/user", "USER=user",
		"SHELL=/bin/bash", "LANG=en_US.UTF-8", "TERM=xterm", "TMPDIR=/cache/tmp",
		"XDG_RUNTIME_DIR=/run/user/1000", "XDG_CACHE_HOME=/cache", "XDG_CONFIG_HOME=/config",
		"GOCACHE=/cache/go", "GOMODCACHE=/cache/mod", "GOPATH=/home/user/go",
		"CGO_ENABLED=0", "CC=gcc", "CFLAGS=-O2", "PKG_CONFIG_PATH=/nix/lib/pkgconfig",
		"NIX_PATH=nixpkgs=/nix/store/src", "NIX_PROFILES=/nix/var/nix/profiles/default",
		"NIX_SSL_CERT_FILE=/etc/ssl/certs/ca.pem", "NIX_REMOTE=daemon",
		"NIX_CFLAGS_COMPILE=-I/nix/include", "IN_NIX_SHELL=impure", "buildInputs=/nix/store/lib",
		"NIX_CONFIG=experimental-features = nix-command flakes\nkeep-outputs = true",
		"NIX_USER_CONF_FILES=/home/user/.config/nix/nix.conf",
		"CARGO_HOME=/home/user/.cargo", "npm_config_cache=/cache/npm",
		"TOKENIZERS_PARALLELISM=false", "PASSWORD_STORE_DIR=/home/user/.password-store",
		"KEYBOARD_LAYOUT=us", "PUBLIC_KEY=/public/key", "AWS_REGION=eu-west-1",
		"SSH_AUTH_SOCK=/run/user/1000/ssh-agent", "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/bus",
		"EMPTY=", "MULTILINE=one\ntwo=three", "DUPLICATE=first", "DUPLICATE=second",
	}
	before := append([]string(nil), env...)
	got := filterEnvironment(env, nil)
	if !reflect.DeepEqual(got, env) {
		t.Fatalf("runtime environment changed:\ngot  %q\nwant %q", got, env)
	}
	got[0] = "changed"
	if !reflect.DeepEqual(env, before) {
		t.Fatal("output aliases input")
	}
}

func TestFilterEnvironmentMalformedAndDuplicates(t *testing.T) {
	env := []string{"OPENAI_API_KEY=first", "PATH=/bin", "OPENAI_API_KEY=second", "=empty-name", "NO_EQUALS"}
	if got := filterEnvironment(env, nil); !reflect.DeepEqual(got, []string{"PATH=/bin"}) {
		t.Fatalf("got %q", got)
	}
	if got := filterEnvironment(nil, nil); got == nil || len(got) != 0 {
		t.Fatalf("empty environment must not mean inherit: %#v", got)
	}
}

func TestFilterEnvironmentNixCredentialConfig(t *testing.T) {
	for _, value := range []string{
		"access-tokens = github.com=opaque",
		"experimental-features = flakes\n  extra-access-tokens = github.com=opaque\n",
		"secret-key-files = /private/key",
	} {
		if got := filterEnvironment([]string{"NIX_CONFIG=" + value}, nil); len(got) != 0 {
			t.Fatalf("credential-bearing NIX_CONFIG survived: %q", got)
		}
	}
}

func TestFilterEnvironmentConfiguredReferences(t *testing.T) {
	root := t.TempDir()
	t.Setenv("XDG_CONFIG_HOME", root)
	if err := os.Mkdir(filepath.Join(root, "yap"), 0o700); err != nil {
		t.Fatal(err)
	}
	settings := `{"providers":{"custom":{"api_key_env":"UNUSUAL_PROVIDER"}},"mcp":{
		"http":{"headers":{"Authorization":"Bearer UNUSUAL_HEADER","x-custom":"CUSTOM_HEADER"}},
		"stdio":{"env":{"API_KEY":"UNUSUAL_STDIO","PATH":"NORMAL_PATH"}}
	}}`
	if err := os.WriteFile(filepath.Join(root, "yap", "settings.json"), []byte(settings), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("UNUSUAL_PROVIDER", "parent-stays")
	env := []string{"UNUSUAL_PROVIDER=provider", "UNUSUAL_HEADER=header", "CUSTOM_HEADER=custom",
		"UNUSUAL_STDIO=stdio", "NORMAL_PATH=/bin", "HOME=/home/user"}
	want := []string{"NORMAL_PATH=/bin", "HOME=/home/user"}
	if got := FilterEnvironment(env); !reflect.DeepEqual(got, want) {
		t.Fatalf("got %q, want %q", got, want)
	}
	if os.Getenv("UNUSUAL_PROVIDER") != "parent-stays" {
		t.Fatal("changed parent credential")
	}
}

func TestFilterEnvironmentMissingOrInvalidSettings(t *testing.T) {
	root := t.TempDir()
	t.Setenv("XDG_CONFIG_HOME", root)
	check := func() {
		t.Helper()
		got := FilterEnvironment([]string{"OPENAI_API_KEY=opaque", "PATH=/bin", "UNUSUAL=keep"})
		if !reflect.DeepEqual(got, []string{"PATH=/bin", "UNUSUAL=keep"}) {
			t.Fatalf("got %q", got)
		}
	}
	check()
	if err := os.Mkdir(filepath.Join(root, "yap"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "yap", "settings.json"), []byte(`{"providers":`), 0o600); err != nil {
		t.Fatal(err)
	}
	check()
}
