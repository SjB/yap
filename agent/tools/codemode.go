package tools

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/dop251/goja"
)

// codemodeHint is the only response a script that uses async JavaScript gets.
// It is returned before the script runs.
const codemodeHint = `Script failed: this codemode tool is synchronous and does not accept await, async, or Promise. Call tools.read({path:"README.md"}) and use the returned value. Do not retry the same script.`

const codemodeDescription = "Prefer codemode when one tool call determines the next, or when you can return a small result " +
	"instead of dumping large intermediate outputs into the conversation. Use direct tools for simple one-off calls. " +
	"Run a synchronous JavaScript script and return only its result. " +
	`The tool argument is JSON: {"source":"..."}. source is the body of a function, and return ends it. ` +
	`Calls return values, not promises. Write tools.read({path:"README.md"}), then use the string. ` +
	"Do not send raw JavaScript as the tool input. Do not write await, async, Promise, or Promise.all. " +
	"Those are syntax errors and the script will not run. Call tools one after another. " +
	"Do not call codemode or subagent from a script."

// NestedCaller runs one tool call made by a codemode script. The turn installs
// it so the call uses that turn's allowlist and guard. A nil caller means the
// script cannot call tools.
type NestedCaller func(name string, args json.RawMessage) (string, error)

var (
	codemodeMu      sync.RWMutex
	codemodeOn      bool
	nestedCaller    NestedCaller
	codemodeTimeout = 30 * time.Second
)

// SetCodemodeEnabled reports whether this turn offers and runs codemode.
// The tool stays registered either way; offering it is separate.
func SetCodemodeEnabled(on bool) {
	codemodeMu.Lock()
	codemodeOn = on
	codemodeMu.Unlock()
}

// CodemodeEnabled reports the turn flag set by SetCodemodeEnabled.
func CodemodeEnabled() bool {
	codemodeMu.RLock()
	defer codemodeMu.RUnlock()
	return codemodeOn
}

// SetNestedCaller installs the function a script's tools.* calls use.
// Pass nil to clear it at the end of a turn.
func SetNestedCaller(c NestedCaller) {
	codemodeMu.Lock()
	nestedCaller = c
	codemodeMu.Unlock()
}

func currentCaller() NestedCaller {
	codemodeMu.RLock()
	defer codemodeMu.RUnlock()
	return nestedCaller
}

func scriptTimeout() time.Duration {
	codemodeMu.RLock()
	defer codemodeMu.RUnlock()
	if codemodeTimeout <= 0 {
		return 30 * time.Second
	}
	return codemodeTimeout
}

func setCodemodeTimeout(d time.Duration) time.Duration {
	codemodeMu.Lock()
	defer codemodeMu.Unlock()
	old := codemodeTimeout
	codemodeTimeout = d
	return old
}

type codemodeArgs struct {
	Source string `json:"source" jsonschema:"description=body of a synchronous function; return ends it"`
}

func init() {
	Register("codemode", codemodeDescription, func(a *codemodeArgs) (string, string, error) {
		text, err := runCodemode(a.Source)
		return text, "", err
	})
}

func runCodemode(source string) (string, error) {
	if !CodemodeEnabled() {
		return "", fmt.Errorf("codemode is disabled")
	}
	if strings.TrimSpace(source) == "" {
		return "", fmt.Errorf("empty source")
	}
	if forbidsAsync(source) {
		return "", errors.New(codemodeHint)
	}
	wrapped := "(function(){\n" + source + "\n})()"
	prog, err := goja.Compile("codemode.js", wrapped, false)
	if err != nil {
		if asyncRelated(err) {
			return "", errors.New(codemodeHint)
		}
		return "", fmt.Errorf("Script failed: %s", err)
	}
	vm := goja.New()
	if err := bindTools(vm); err != nil {
		return "", err
	}
	timeout := scriptTimeout()
	timer := time.AfterFunc(timeout, func() { vm.Interrupt("deadline exceeded") })
	defer timer.Stop()
	v, err := vm.RunProgram(prog)
	if err != nil {
		var interrupted *goja.InterruptedError
		if errors.As(err, &interrupted) {
			return "", fmt.Errorf("Script failed: deadline exceeded (%s)", timeout)
		}
		if asyncRelated(err) {
			return "", errors.New(codemodeHint)
		}
		return "", fmt.Errorf("Script failed: %s", err)
	}
	text := formatReturn(v)
	text, truncated := truncateHead(text)
	if truncated {
		text += "\n[truncated at 2000 lines / 50KB]"
	}
	return text, nil
}

func bindTools(vm *goja.Runtime) error {
	obj := vm.NewObject()
	for _, t := range All() {
		name := t.Name
		if err := obj.Set(name, toolFunc(vm, name)); err != nil {
			return err
		}
	}
	return vm.Set("tools", obj)
}

func toolFunc(vm *goja.Runtime, name string) func(goja.FunctionCall) goja.Value {
	return func(call goja.FunctionCall) goja.Value {
		raw, err := callArgs(call)
		if err != nil {
			panic(vm.NewGoError(err))
		}
		caller := currentCaller()
		if caller == nil {
			panic(vm.NewGoError(fmt.Errorf("codemode caller is not available")))
		}
		result, err := caller(name, raw)
		if err != nil {
			panic(vm.NewGoError(err))
		}
		return vm.ToValue(result)
	}
}

func callArgs(call goja.FunctionCall) (json.RawMessage, error) {
	if len(call.Arguments) == 0 || goja.IsUndefined(call.Argument(0)) || goja.IsNull(call.Argument(0)) {
		return json.RawMessage(`{}`), nil
	}
	b, err := json.Marshal(call.Argument(0).Export())
	if err != nil {
		return nil, fmt.Errorf("invalid arguments: %v", err)
	}
	return b, nil
}

func formatReturn(v goja.Value) string {
	if v == nil || goja.IsUndefined(v) || goja.IsNull(v) {
		return ""
	}
	switch exported := v.Export().(type) {
	case string:
		return exported
	case nil:
		return ""
	default:
		b, err := json.Marshal(exported)
		if err != nil {
			return v.String()
		}
		return string(b)
	}
}

func asyncRelated(err error) bool {
	if err == nil {
		return false
	}
	msg := err.Error()
	return strings.Contains(msg, "await") || strings.Contains(msg, "async") || strings.Contains(msg, "Promise")
}

// forbidsAsync reports whether source uses await, async, or Promise as an
// identifier outside strings and comments. Template text is ignored;
// ${...} expressions are scanned.
func forbidsAsync(src string) bool {
	return scanCode(src, 0, len(src))
}

func scanCode(src string, i, end int) bool {
	for i < end {
		c := src[i]
		switch c {
		case ' ', '\t', '\n', '\r':
			i++
		case '/':
			if i+1 < end && src[i+1] == '/' {
				i += 2
				for i < end && src[i] != '\n' {
					i++
				}
				continue
			}
			if i+1 < end && src[i+1] == '*' {
				i += 2
				for i+1 < end && !(src[i] == '*' && src[i+1] == '/') {
					i++
				}
				if i+1 < end {
					i += 2
				} else {
					i = end
				}
				continue
			}
			i++
		case '"', '\'':
			i = skipQuoted(src, i, end)
		case '`':
			var forbidden bool
			forbidden, i = scanTemplate(src, i, end)
			if forbidden {
				return true
			}
		default:
			if isIdentStart(c) {
				word, next := identAt(src, i, end)
				if word == "await" || word == "async" || word == "Promise" {
					return true
				}
				i = next
				continue
			}
			i++
		}
	}
	return false
}

func scanTemplate(src string, i, end int) (bool, int) {
	i++ // opening backtick
	for i < end {
		c := src[i]
		if c == '\\' && i+1 < end {
			i += 2
			continue
		}
		if c == '`' {
			return false, i + 1
		}
		if c == '$' && i+1 < end && src[i+1] == '{' {
			forbidden, next := consumeInterpolation(src, i+2, end)
			if forbidden {
				return true, next
			}
			i = next
			continue
		}
		i++
	}
	return false, i
}

func consumeInterpolation(src string, i, end int) (bool, int) {
	depth := 1
	for i < end && depth > 0 {
		c := src[i]
		switch c {
		case '"', '\'':
			i = skipQuoted(src, i, end)
		case '`':
			forbidden, next := scanTemplate(src, i, end)
			if forbidden {
				return true, next
			}
			i = next
		case '/':
			if i+1 < end && (src[i+1] == '/' || src[i+1] == '*') {
				if src[i+1] == '/' {
					i += 2
					for i < end && src[i] != '\n' {
						i++
					}
					continue
				}
				i += 2
				for i+1 < end && !(src[i] == '*' && src[i+1] == '/') {
					i++
				}
				if i+1 < end {
					i += 2
				} else {
					i = end
				}
				continue
			}
			i++
		default:
			if isIdentStart(c) {
				word, next := identAt(src, i, end)
				if word == "await" || word == "async" || word == "Promise" {
					return true, next
				}
				i = next
				continue
			}
			if c == '{' {
				depth++
			} else if c == '}' {
				depth--
				if depth == 0 {
					return false, i + 1
				}
			}
			i++
		}
	}
	return false, i
}

func skipQuoted(src string, i, end int) int {
	q := src[i]
	i++
	for i < end {
		if src[i] == '\\' && i+1 < end {
			i += 2
			continue
		}
		if src[i] == q {
			return i + 1
		}
		i++
	}
	return end
}

func identAt(src string, i, end int) (string, int) {
	start := i
	i++
	for i < end && isIdentCont(src[i]) {
		i++
	}
	return src[start:i], i
}

func isIdentStart(c byte) bool {
	return c == '_' || c == '$' || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
}

func isIdentCont(c byte) bool {
	return isIdentStart(c) || (c >= '0' && c <= '9')
}
