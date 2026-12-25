package tools

import (
	"context"
	"strings"
	"testing"
)

func TestCodemodeStoreJSONAndLimits(t *testing.T) {
	enableCodemode(t)
	var snapshot string
	var commits int
	SetCodemodeBridge(CodemodeBridge{
		LoadState: func() (string, error) { return snapshot, nil },
		SaveState: func(_ context.Context, value string) error {
			commits++
			snapshot = value
			return nil
		},
	})
	check := func(code, want string) {
		t.Helper()
		got, err := runCodemode(t.Context(), code)
		if err != nil || got != want {
			t.Fatalf("got %q (%v), want %q", got, err, want)
		}
	}
	check(`
		if (load("missing") !== undefined) throw Error("missing");
		const input = {n: 7};
		store("__proto__", input);
		input.n++;
		load("__proto__").n++;
		store("null", null);
		store("\ud800", "unpaired key");
		Array.prototype.toJSON = () => { throw Error("unexpected snapshot hook"); };
		return load("__proto__").n;
	`, "7")
	check(`
		const value = load("__proto__").n;
		store("__proto__", undefined);
		return [value, load("__proto__") === undefined, load("null"), load("\ud800")];
	`, `[7,true,null,"unpaired key"]`)
	check(`return load("__proto__") === undefined;`, "true")
	if commits != 2 {
		t.Fatalf("got %d commits, want 2", commits)
	}
	check(`
		let failures = 0;
		const cycle = {}; cycle.self = cycle;
		for (const bad of [() => store(1, 1), () => load({}), () => store("x", cycle), () => store("x", () => 1)]) {
			try { bad(); } catch (e) { if (e instanceof TypeError) failures++; }
		}
		const within = "😀".repeat(131071);  // string plus quotes: 262144 UTF-16 units
		try { store("oversize", within + "a"); } catch (e) { if (e instanceof RangeError) failures++; }
		for (let i = 0; i < 3; i++) store("v" + i, within);
		try { store("overflow", within); } catch (e) { if (e instanceof RangeError) failures++; }
		return failures;
	`, "6")
	if _, err := runCodemode(t.Context(), `store("null", 42); return { toJSON() { throw new Error("format failure"); } };`); err == nil || !strings.Contains(err.Error(), "format failure") {
		t.Fatalf("expected formatting failure, got %v", err)
	}
	check(`return load("null") === null;`, "true")
	if commits != 3 {
		t.Fatalf("formatting failure should not commit; got %d commits", commits)
	}
}
