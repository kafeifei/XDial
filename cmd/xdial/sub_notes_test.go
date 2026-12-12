package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// The remaining-traffic entry a provider lists as a node is the subscription's own information:
// sub preview and sub import report it in notes, never in warnings, while a real problem (a SOCKS
// node with TLS) stays a warning, worded without implementation details.
func TestSubInformationEntriesAreNotesNotWarnings(t *testing.T) {
	tmp := t.TempDir()
	subFile := filepath.Join(tmp, "sub.txt")
	content := strings.Join([]string{
		"trojan://pass1@hk.example.com:443?sni=hk.example.com#HK-01",
		"trojan://pass2@0.0.0.0:1#剩余流量：99 GB",
		"socks5://u:p@s.example.com:1080?tls=1&sni=s.example.com#S",
	}, "\n")
	if err := os.WriteFile(subFile, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	const infoNote = "已过滤订阅提示项：剩余流量 99 GB"
	const socksWarning = "「S」是 SOCKS 节点，不支持 TLS，已按不加密导入"

	type report struct {
		SourceID string   `json:"source_id"`
		Warnings []string `json:"warnings"`
		Notes    []string `json:"notes"`
		Source   struct {
			ImportWarnings []string `json:"import_warnings"`
		} `json:"source"`
	}
	run := func(args ...string) report {
		t.Helper()
		code, out, errOut := runCLI(t, args...)
		if code != ExitOK {
			t.Fatalf("%v: code=%d out=%s err=%s", args, code, out, errOut)
		}
		var data report
		if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &data); err != nil {
			t.Fatal(err)
		}
		return data
	}
	check := func(label string, data report) {
		t.Helper()
		if !slices.Equal(data.Notes, []string{infoNote}) {
			t.Errorf("%s: notes %q, want the information entry", label, data.Notes)
		}
		if !slices.Equal(data.Warnings, []string{socksWarning}) {
			t.Errorf("%s: warnings %q, want only the SOCKS warning", label, data.Warnings)
		}
	}

	preview := run("sub", "preview", subFile, "--name", "机场", "--json")
	check("sub preview", preview)
	if !slices.Equal(preview.Source.ImportWarnings, []string{socksWarning}) {
		t.Errorf("sub preview: source warnings %q", preview.Source.ImportWarnings)
	}
	if code, out, _ := runCLI(t, "sub", "preview", subFile, "--name", "机场"); code != ExitOK || !strings.Contains(out, "说明: "+infoNote) || !strings.Contains(out, "警告: "+socksWarning) {
		t.Errorf("sub preview text output: code=%d\n%s", code, out)
	}

	libPath := filepath.Join(tmp, "lib.json")
	credsPath := filepath.Join(tmp, "creds.json")
	if code, _, _ := runCLI(t, "init", "--output", libPath); code != ExitOK {
		t.Fatal("init failed")
	}
	imported := run("sub", "import", libPath, subFile, "--name", "机场", "--credentials-out", credsPath, "--json")
	check("sub import", imported)
	refreshed := run("sub", "import", libPath, subFile, "--id", imported.SourceID, "--credentials-out", credsPath, "--json")
	if !slices.Contains(refreshed.Notes, infoNote) || slices.ContainsFunc(refreshed.Warnings, func(w string) bool { return strings.Contains(w, "提示项") }) {
		t.Errorf("sub import --id (refresh): notes %q, warnings %q", refreshed.Notes, refreshed.Warnings)
	}
}
