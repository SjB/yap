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

	"boers.email/yap/agent/utils"
	"boers.email/yap/agent/wire"
)

const codemodeDescription = "Prefer codemode when one tool call determines the next, or when you can return a small result " +
	"instead of dumping large intermediate outputs into the conversation. Use direct tools for simple one-off calls. " +
	`Send {"code":"..."} with the body of an async JavaScript function. ` +
	`Use await tools.read({path:"README.md"}) to get the tool's text. ` +
	"Use Promise.all or Promise.allSettled for independent calls, and await work before returning. " +
	"The return value and console output are sent back. Scripts cannot call codemode or subagent."

const (
	defaultCodemodeTimeout = 30 * time.Second
	maxCodemodeParallel    = 4
	maxCodemodePending     = 256
)

// CodemodeBridge is installed by the turn. Names supplies the callable tool
// snapshot; Call rechecks authorization when the script invokes a tool.
type CodemodeBridge struct {
	Names    func() []string
	Parallel func(string, json.RawMessage) bool
	Call     func(context.Context, string, json.RawMessage) (string, error)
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
	err  error
}

func runCodemode(parent context.Context, code string) (string, error) {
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
	stringify, _ := goja.AssertFunction(vm.Get("JSON").ToObject(vm).Get("stringify"))
	toString, _ := goja.AssertFunction(vm.Get("String"))
	var consoleOutput strings.Builder
	if err := bindConsole(vm, stringify, &consoleOutput); err != nil {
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
			return "", fmt.Errorf("Script failed: deadline exceeded (%s)", timeout)
		case context.Canceled:
			return "", fmt.Errorf("Script aborted: %w", ctx.Err())
		}
		return "", fmt.Errorf("Script failed: %w", err)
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
				text, err := bridge.Call(ctx, call.name, call.args)
				completed <- codemodeResult{call, text, err}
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
	text, err := formatCodemodeReturn(v, stringify)
	if err != nil {
		return fail(err)
	}
	if consoleOutput.Len() > 0 {
		if text != "" {
			text += "\n"
		}
		text += "<console_output>\n" + consoleOutput.String() + "</console_output>"
	}
	text, truncated := truncateHead(text)
	if truncated {
		text += "\n[truncated at 2000 lines / 50KB]"
	}
	return text, nil
}

// Keep at most a result's worth of console text. The final output cap also
// counts the enclosing console block and the script's return value.
func bindConsole(vm *goja.Runtime, stringify goja.Callable, output *strings.Builder) error {
	console := vm.NewObject()
	appendText := func(s string) {
		if room := utils.MaxBytes - output.Len(); room > 0 {
			output.WriteString(utils.Cap(s, room))
		}
	}
	log := func(call goja.FunctionCall) goja.Value {
		for i, arg := range call.Arguments {
			if output.Len() >= utils.MaxBytes {
				break
			}
			if i != 0 {
				appendText(" ")
			}
			if s, ok := arg.(goja.String); ok {
				appendText(s.String())
				continue
			}
			v, err := stringify(goja.Undefined(), arg)
			if err != nil {
				panic(vm.NewGoError(err))
			}
			appendText(v.String())
		}
		appendText("\n")
		return goja.Undefined()
	}
	for _, name := range []string{"log", "info", "warn", "error", "debug"} {
		if err := console.Set(name, log); err != nil {
			return err
		}
	}
	return vm.Set("console", console)
}

func bindTools(vm *goja.Runtime, bridge CodemodeBridge, stringify goja.Callable, enqueue func(codemodeCall) error) error {
	obj := vm.NewObject()
	if err := obj.SetPrototype(nil); err != nil {
		return err
	}
	if bridge.Names != nil && bridge.Call != nil {
		for _, name := range bridge.Names() {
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
	return vm.Set("tools", obj)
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

func formatCodemodeReturn(v goja.Value, stringify goja.Callable) (string, error) {
	if goja.IsUndefined(v) || goja.IsNull(v) {
		return "", nil
	}
	if s, ok := v.(goja.String); ok {
		return s.String(), nil
	}
	value, err := stringify(goja.Undefined(), v)
	if err != nil || goja.IsUndefined(value) {
		return "", err
	}
	return value.String(), nil
}
