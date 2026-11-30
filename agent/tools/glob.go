package tools

import (
	"fmt"
	"strings"

	"boers.email/yap/agent/utils"
)

type globArgs struct {
	Pattern string `json:"pattern" jsonschema:"description=glob pattern to match file paths (e.g. **/*.go)"`
	Path    string `json:"path,omitempty" jsonschema:"description=directory to search from (default: current working directory)"`
}

func init() {
	Register("glob",
		"List files matching a glob pattern (ripgrep --files: recursive, gitignore-aware, sorted). "+
			"Truncated to the first 2000 lines / 50KB.",
		func(a *globArgs) (string, string, error) { return runGlob(a) })
}

func runGlob(a *globArgs) (string, string, error) {
	if strings.TrimSpace(a.Pattern) == "" {
		return "", "", fmt.Errorf("empty pattern")
	}
	a.Path = utils.ScratchPath(utils.ExpandHome(a.Path))
	args := []string{"--files", "--sort", "path", "--glob", a.Pattern}
	if a.Path != "" {
		args = append(args, a.Path)
	}

	text, err := runRG(args, rgOpts{
		label:   "rg --files",
		timeout: "rg --files timed out",
		notice:  "\n[truncated: narrow the glob]",
	})
	if err != nil {
		return "", "", err
	}
	return text, "", nil
}
