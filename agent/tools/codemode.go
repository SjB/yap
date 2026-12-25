package tools

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"sync"
	"time"

	"github.com/dop251/goja"

	"boers.email/yap/agent/internal/codemode"
	"boers.email/yap/agent/utils"
	"boers.email/yap/agent/wire"
)

const codemodeDescription = "Prefer codemode when one tool call determines the next, or when you can return a small result " +
	"instead of dumping large intermediate outputs into the conversation. Use direct tools for simple one-off calls. " +
	`Send {"code":"..."} with the body of an async JavaScript function. ` +
	`Use await tools.read({path:"README.md"}) to get the tool's text. ` +
	"Use Promise.all or Promise.allSettled for independent calls, and await work before returning. " +
	"Use await api(...) for tool signatures, or ALL_TOOLS to list callable tools. " +
	"Use store(key, value) and load(key) for small JSON values across scripts. " +
	"Use text(value), image(value), return, or console.log() to send output back. Scripts cannot call codemode or subagent."

const (
	defaultCodemodeTimeout = 30 * time.Second
	maxCodemodeParallel    = 4
	maxCodemodePending     = 256
)

// CodemodeBridge is installed by the turn. Tools supplies the callable tool
// snapshot; Call rechecks authorization when the script invokes a tool.
type CodemodeBridge struct {
	Tools     func() []*Tool
	Parallel  func(string, json.RawMessage) bool
	Call      func(context.Context, string, json.RawMessage) (string, json.RawMessage, error)
	LoadState func() (string, error)
	SaveState func(context.Context, string) error
}

var (
	codemodeMu      sync.RWMutex
	codemodeOn      bool
	codemodeBridge  CodemodeBridge
	codemodeTimeout = defaultCodemodeTimeout
)

func SetCodemodeEnabled(on bool) {
	codemodeMu.Lock()
	defer codemodeMu.Unlock()
	codemodeOn = on
}

func CodemodeEnabled() bool {
	codemodeMu.RLock()
	defer codemodeMu.RUnlock()
	return codemodeOn
}

func SetCodemodeBridge(bridge CodemodeBridge) {
	codemodeMu.Lock()
	defer codemodeMu.Unlock()
	codemodeBridge = bridge
}

func setCodemodeTimeout(d time.Duration) {
	codemodeMu.Lock()
	defer codemodeMu.Unlock()
	codemodeTimeout = d
}

type codemodeArgs struct {
	Code string `json:"code" jsonschema:"description=body of an async JavaScript function"`
}

func init() {
	Register("codemode", codemodeDescription, func(a *codemodeArgs) (string, string, error) {
		text, err := runCodemode(wire.TurnContext(), a.Code)
		return text, "", err
	}, func(a *codemodeArgs, outcome **wire.ToolOutcome) (string, string, error) {
		var output codemodeOutput
		text, err := executeCodemode(wire.TurnContext(), a.Code, &output)
		if len(output.images.URLs) > 0 {
			*outcome = &wire.ToolOutcome{ImageURLs: output.images.URLs}
		}
		return text, "", err
	})
}

type codemodeCall struct {
	name            string
	args            json.RawMessage
	resolve, reject func(any) error
}

type codemodeResult struct {
	call codemodeCall
	text string
	json json.RawMessage
	err  error
}

func runCodemode(parent context.Context, code string) (string, error) {
	return executeCodemode(parent, code, &codemodeOutput{})
}

func executeCodemode(parent context.Context, code string, output *codemodeOutput) (string, error) {
	codemodeMu.RLock()
	on, bridge, timeout := codemodeOn, codemodeBridge, codemodeTimeout
	codemodeMu.RUnlock()
	if !on {
		return "", fmt.Errorf("codemode is disabled")
	}
	if strings.TrimSpace(code) == "" {
		return "", fmt.Errorf("empty code")
	}
	prog, err := goja.Compile("codemode.js", "(async function(){\n"+code+"\n})()", false)
	if err != nil {
		return "", fmt.Errorf("Script failed: %s", err)
	}
	ctx, cancel := context.WithTimeout(parent, timeout)
	var workers sync.WaitGroup
	defer func() {
		cancel()
		workers.Wait()
	}()
	vm := goja.New()
	stopInterrupt := context.AfterFunc(ctx, func() { vm.Interrupt("script cancelled") })
	defer stopInterrupt()
	jsonObject := vm.Get("JSON").ToObject(vm)
	stringify, _ := goja.AssertFunction(jsonObject.Get("stringify"))
	parseJSON, _ := goja.AssertFunction(jsonObject.Get("parse"))
	toString, _ := goja.AssertFunction(vm.Get("String"))
	if err := codemode.BindImages(vm, &output.images); err != nil {
		return "", err
	}
	formatOutput, err := bindCodemodeOutput(vm, output)
	if err != nil {
		return "", err
	}
	var queue []codemodeCall
	active := 0
	if err := bindTools(vm, bridge, stringify, func(call codemodeCall) error {
		if len(queue)+active >= maxCodemodePending {
			return fmt.Errorf("too many pending tool calls")
		}
		queue = append(queue, call)
		return nil
	}); err != nil {
		return "", err
	}
	fail := func(err error) (string, error) {
		switch ctx.Err() {
		case context.DeadlineExceeded:
			return output.render(), fmt.Errorf("Script failed: deadline exceeded (%s)", timeout)
		case context.Canceled:
			return output.render(), fmt.Errorf("Script aborted: %w", ctx.Err())
		}
		return output.render(), fmt.Errorf("Script failed: %w", err)
	}
	var snapshot string
	if bridge.LoadState != nil {
		snapshot, err = bridge.LoadState()
		if err != nil {
			return fail(err)
		}
	}
	state, err := codemode.BindState(vm, snapshot)
	if err != nil {
		return fail(err)
	}
	v, err := vm.RunProgram(prog)
	if err != nil {
		return fail(err)
	}
	if v.ExportType() != reflect.TypeFor[*goja.Promise]() {
		return fail(errors.New("expected an async script result"))
	}
	promise := v.Export().(*goja.Promise)
	completed := make(chan codemodeResult, maxCodemodeParallel)
	serial := false
	for promise.State() == goja.PromiseStatePending {
		for len(queue) > 0 && !serial && active < maxCodemodeParallel && ctx.Err() == nil {
			call := queue[0]
			parallel := bridge.Parallel != nil && bridge.Parallel(call.name, call.args)
			if !parallel && active != 0 {
				break
			}
			queue[0] = codemodeCall{}
			queue = queue[1:]
			serial = !parallel
			active++
			workers.Go(func() {
				text, raw, err := bridge.Call(ctx, call.name, call.args)
				completed <- codemodeResult{call, text, raw, err}
			})
		}
		if ctx.Err() != nil {
			return fail(ctx.Err())
		}
		if active == 0 {
			return fail(errors.New("script stalled with an unresolved promise"))
		}
		select {
		case <-ctx.Done():
			return fail(ctx.Err())
		case outcome := <-completed:
			active--
			serial = false
			if outcome.err != nil {
				err = outcome.call.reject(vm.NewGoError(outcome.err))
			} else if len(outcome.json) > 0 {
				value, parseErr := parseJSON(goja.Undefined(), vm.ToValue(string(outcome.json)))
				if parseErr != nil {
					return fail(fmt.Errorf("invalid structured result from %s", outcome.call.name))
				}
				err = outcome.call.resolve(value)
			} else {
				err = outcome.call.resolve(outcome.text)
			}
			if err != nil {
				return fail(err)
			}
		}
	}
	if ctx.Err() != nil {
		return fail(ctx.Err())
	}
	v = promise.Result()
	if promise.State() == goja.PromiseStateRejected {
		message, err := toString(goja.Undefined(), v)
		if err != nil {
			return fail(err)
		}
		return fail(errors.New(message.String()))
	}
	if !goja.IsUndefined(v) {
		rendered, err := formatOutput(goja.Undefined(), v, vm.ToValue(true))
		if err != nil {
			return fail(err)
		}
		if !goja.IsUndefined(rendered) {
			output.addText(rendered.String())
		}
	}
	if bridge.SaveState != nil {
		saved, err := state(goja.Undefined())
		if err != nil {
			return fail(err)
		}
		if !goja.IsUndefined(saved) {
			if err := bridge.SaveState(ctx, saved.String()); err != nil {
				return fail(err)
			}
		}
	}
	return output.render(), nil
}

// Bound each stream while collecting it. Text takes precedence over console
// at render time even if the console calls happened first.
type codemodeOutput struct {
	images           codemode.Images
	items            []string
	textBytes        int
	console          strings.Builder
	textTruncated    bool
	consoleTruncated bool
}

func (o *codemodeOutput) textFull() bool {
	return o.textTruncated || len(o.items) >= utils.MaxLines || o.textBytes >= utils.MaxBytes
}

func (o *codemodeOutput) addText(s string) {
	if o.textFull() {
		o.textTruncated = true
		return
	}
	clipped := utils.Cap(s, utils.MaxBytes-o.textBytes)
	if len(clipped) != len(s) {
		o.textTruncated = true
		clipped = strings.Clone(clipped) // don't retain the full string backing the prefix
	}
	o.items = append(o.items, clipped)
	o.textBytes += len(clipped)
}

func (o *codemodeOutput) addConsole(s string) {
	if o.consoleTruncated {
		return
	}
	clipped := utils.Cap(s, utils.MaxBytes-o.console.Len())
	o.consoleTruncated = len(clipped) != len(s)
	o.console.WriteString(clipped)
}

func (o *codemodeOutput) render() string {
	var out strings.Builder
	for i, item := range o.items {
		if i > 0 {
			out.WriteByte('\n')
		}
		if len(o.items) > 1 {
			fmt.Fprintf(&out, "==> text %d/%d <==\n", i+1, len(o.items))
		}
		out.WriteString(item)
	}
	if o.console.Len() > 0 {
		if len(o.items) > 0 {
			out.WriteByte('\n')
		}
		out.WriteString("<console_output>\n")
		out.WriteString(o.console.String())
		if !o.consoleTruncated {
			out.WriteString("</console_output>")
		}
	}
	text, truncated := truncateHead(out.String())
	if truncated || o.textTruncated || o.consoleTruncated {
		text += "\n[truncated at 2000 lines / 50KB]"
	}
	return text
}

func bindCodemodeOutput(vm *goja.Runtime, output *codemodeOutput) (goja.Callable, error) {
	// Keep PiG's Error formatting local to output. Tool arguments continue
	// to use plain JSON.stringify with no replacer.
	formatter, err := vm.RunString(`((stringify, toString, ErrorCtor, assign) => {
      const errorReplacer = (_, value) => {
        try {
          if (value instanceof ErrorCtor)
            return assign({name: toString(value.name), message: toString(value.message)}, value);
        } catch {}
        return value;
      };
      return (value, isReturn) => {
        if (typeof value === "string") return value;
        if (!isReturn && (value === null || typeof value !== "object" && typeof value !== "function"))
          return toString(value);
        const json = stringify(value, errorReplacer);
        return json === undefined && !isReturn ? toString(value) : json;
      };
    })(JSON.stringify, String, Error, Object.assign)`)
	if err != nil {
		return nil, err
	}
	format, _ := goja.AssertFunction(formatter)
	display := func(v goja.Value) string {
		s, err := format(goja.Undefined(), v)
		if err != nil {
			panic(vm.NewTypeError(err.Error()))
		}
		return s.String()
	}
	if err := vm.Set("text", func(call goja.FunctionCall) goja.Value {
		if output.textFull() {
			output.textTruncated = true
		} else {
			output.addText(display(call.Argument(0)))
		}
		return goja.Undefined()
	}); err != nil {
		return nil, err
	}
	console := vm.NewObject()
	log := func(call goja.FunctionCall) goja.Value {
		for i, arg := range call.Arguments {
			if output.consoleTruncated || output.console.Len() >= utils.MaxBytes {
				break
			}
			if i > 0 {
				output.addConsole(" ")
			}
			output.addConsole(display(arg))
		}
		output.addConsole("\n")
		return goja.Undefined()
	}
	for _, name := range []string{"log", "info", "warn", "error", "debug"} {
		if err := console.Set(name, log); err != nil {
			return nil, err
		}
	}
	return format, vm.Set("console", console)
}

func bindTools(vm *goja.Runtime, bridge CodemodeBridge, stringify goja.Callable, enqueue func(codemodeCall) error) error {
	obj := vm.NewObject()
	if err := obj.SetPrototype(nil); err != nil {
		return err
	}
	var catalog []codemode.ToolInfo
	if bridge.Tools != nil && bridge.Call != nil {
		for _, tool := range bridge.Tools() {
			name := tool.Name
			catalog = append(catalog, codemode.Describe(name, tool.Description, tool.Schema, tool.Namespace, tool.LocalName, tool.ScriptType))
			if err := obj.Set(name, func(call goja.FunctionCall) goja.Value {
				promise, resolve, reject := vm.NewPromise()
				args, err := callArgs(call, stringify)
				if err == nil {
					err = enqueue(codemodeCall{name, args, resolve, reject})
				}
				if err != nil {
					if err := reject(vm.NewGoError(err)); err != nil {
						panic(err)
					}
				}
				return vm.ToValue(promise)
			}); err != nil {
				return err
			}
		}
	}
	return codemode.Bind(vm, obj, catalog)
}

func callArgs(call goja.FunctionCall, stringify goja.Callable) (json.RawMessage, error) {
	arg := call.Argument(0)
	if goja.IsUndefined(arg) || goja.IsNull(arg) {
		return json.RawMessage(`{}`), nil
	}
	v, err := stringify(goja.Undefined(), arg)
	if err != nil {
		return nil, fmt.Errorf("invalid arguments: %w", err)
	}
	if goja.IsUndefined(v) {
		return nil, errors.New("invalid arguments: not JSON serializable")
	}
	return json.RawMessage(v.String()), nil
}
