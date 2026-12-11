package compiler

import (
	"fmt"
	"os"
	"testing"
)

// TestMain runs the package's tests from a throwaway working directory. Several tests instantiate
// configurations with Tailscale endpoints that were compiled without a WorkingDir; sing-box then
// creates the endpoint state directories (tailscale/<id>, Taildrop) relative to the process working
// directory, which would otherwise litter the package source directory on every run.
func TestMain(m *testing.M) {
	os.Exit(runInScratchDir(m))
}

func runInScratchDir(m *testing.M) int {
	dir, err := os.MkdirTemp("", "xdial-compiler-test-")
	if err != nil {
		fmt.Fprintln(os.Stderr, "create scratch working directory:", err)
		return 1
	}
	defer os.RemoveAll(dir)
	if err := os.Chdir(dir); err != nil {
		fmt.Fprintln(os.Stderr, "enter scratch working directory:", err)
		return 1
	}
	return m.Run()
}
