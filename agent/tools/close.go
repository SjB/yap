package tools

import "boers.email/yap/agent/wire"

// close_session emits the close_session frame; the frontend closes the buffer
// once the turn completes and the session file is saved.
type closeArgs struct{}

func init() {
	Register("close_session",
		"Ask Neovim to close this yap session buffer once the current turn has finished streaming and the session file has been saved. Use it only when the user has asked to end/close the session (e.g. \"close the session when done\").",
		func(a *closeArgs) (string, string, error) {
			wire.EmitCloseSession()
			return "session close requested; the buffer will be closed once this turn completes", "", nil
		})
}
