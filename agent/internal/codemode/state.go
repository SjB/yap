package codemode

import (
	_ "embed"
	"errors"

	"github.com/dop251/goja"
)

//go:embed state.js
var stateJS string

var stateProgram = goja.MustCompile("codemode-state.js", stateJS, false)

// BindState installs transactional state and returns a snapshotter. An
// undefined snapshot means the script did not change the store.
func BindState(vm *goja.Runtime, snapshot string) (goja.Callable, error) {
	if snapshot == "" {
		snapshot = "[]"
	}
	prelude, err := vm.RunProgram(stateProgram)
	if err != nil {
		return nil, err
	}
	init, _ := goja.AssertFunction(prelude)
	v, err := init(goja.Undefined(), vm.ToValue(snapshot))
	if err != nil {
		return nil, err
	}
	snapshotter, ok := goja.AssertFunction(v)
	if !ok {
		return nil, errors.New("invalid Code Mode state prelude")
	}
	return snapshotter, nil
}
