package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// `sub import --id "My Sub"` used to check for an existing source under the raw ID while the parse
// stored the normalized one, so a second import with the same --id added a second source (or
// re-imported over the first) instead of refreshing it.
func TestSubImportNormalizesIDBeforeLookingForTheSource(t *testing.T) {
	tmp := t.TempDir()
	libPath := filepath.Join(tmp, "lib.json")
	credsPath := filepath.Join(tmp, "creds.json")
	if code, out, _ := runCLI(t, "init", "--output", libPath); code != ExitOK {
		t.Fatalf("init failed: %s", out)
	}
	subFile := filepath.Join(tmp, "sub.yaml")
	const sub = `
proxies:
  - {name: HK, type: trojan, server: hk.example.com, port: 443, password: pw-hk}
`
	if err := os.WriteFile(subFile, []byte(sub), 0o600); err != nil {
		t.Fatal(err)
	}

	type importData struct {
		Refreshed bool     `json:"refreshed"`
		SourceID  string   `json:"source_id"`
		Notes     []string `json:"notes"`
	}
	run := func() importData {
		t.Helper()
		code, out, errOut := runCLI(t, "sub", "import", libPath, subFile, "--id", "My Sub", "--name", "My Sub", "--credentials-out", credsPath, "--json")
		if code != ExitOK {
			t.Fatalf("sub import failed: code=%d out=%s stderr=%s", code, out, errOut)
		}
		var data importData
		if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &data); err != nil {
			t.Fatal(err)
		}
		return data
	}
	hasNote := func(notes []string, substr string) bool {
		return slices.ContainsFunc(notes, func(n string) bool { return strings.Contains(n, substr) })
	}

	first := run()
	if first.Refreshed || first.SourceID == "" || first.SourceID == "My Sub" {
		t.Fatalf("first import: %+v", first)
	}
	if !hasNote(first.Notes, "已规范化为 \""+first.SourceID+"\"") {
		t.Errorf("the normalization must be explained, notes: %v", first.Notes)
	}

	second := run()
	if !second.Refreshed || second.SourceID != first.SourceID {
		t.Fatalf("the same --id must refresh the same source: first=%+v second=%+v", first, second)
	}
	if !hasNote(second.Notes, "来源「My Sub」（"+first.SourceID+"）已存在") {
		t.Errorf("the refresh must say the source already exists, notes: %v", second.Notes)
	}

	lib, cliErr := loadLibraryFile(libPath)
	if cliErr != nil {
		t.Fatal(cliErr)
	}
	count := 0
	for _, src := range lib.Sources {
		if src.Name == "My Sub" {
			count++
		}
	}
	if count != 1 {
		t.Errorf("expected exactly one source called My Sub, got %d: %+v", count, lib.Sources)
	}
	if len(lib.Lines) != 1 {
		t.Errorf("the refresh must not duplicate the line, got %d lines", len(lib.Lines))
	}

	// Human output says it too.
	code, out, _ := runCLI(t, "sub", "import", libPath, subFile, "--id", "My Sub", "--credentials-out", credsPath)
	if code != ExitOK || !strings.Contains(out, "说明: 来源「My Sub」") || !strings.Contains(out, "已刷新订阅") {
		t.Errorf("human output must explain the refresh, got:\n%s", out)
	}
}
