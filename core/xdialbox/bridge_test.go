package xdialbox

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/model"
)

func TestBridgeCompileAndExplain(t *testing.T) {
	// Remove placeholder deps.go if still around? Handled in same package.
	lib := model.DefaultLibrary()
	raw, err := json.Marshal(lib)
	if err != nil {
		t.Fatal(err)
	}
	if err := ValidateLibrary(string(raw)); err != nil {
		t.Fatalf("ValidateLibrary failed: %v", err)
	}

	compiledStr, err := CompileScenario(string(raw), "{}", "default", t.TempDir(), false)
	if err != nil {
		t.Fatalf("CompileScenario failed: %v", err)
	}
	var payload CompileScenarioPayload
	if err := json.Unmarshal([]byte(compiledStr), &payload); err != nil {
		t.Fatalf("unmarshal payload: %v", err)
	}
	if payload.SingBoxJSON == "" {
		t.Fatal("expected non-empty sing_box_json")
	}
	if !strings.HasPrefix(payload.RuntimeFingerprint, compiler.RuntimeFingerprintPrefix) {
		t.Fatalf("expected runtime_fingerprint prefix %q, got %q", compiler.RuntimeFingerprintPrefix, payload.RuntimeFingerprint)
	}

	explainStr, err := ExplainTarget(string(raw), "default", "https://example.com/test")
	if err != nil {
		t.Fatalf("ExplainTarget failed: %v", err)
	}
	if explainStr == "" {
		t.Fatal("expected non-empty explain output")
	}

	uriSub := []byte("trojan://secretpass@hk.example.com:443?sni=hk.example.com#HK-Trojan\n")
	subStr, err := ParseSubscription(uriSub, "src-test", "Test Sub", "https://example.com/sub", false)
	if err != nil {
		t.Fatalf("ParseSubscription failed: %v", err)
	}
	if subStr == "" {
		t.Fatal("expected non-empty subscription result")
	}
	_ = os.TempDir()
}

func TestBridgeCacheAndFingerprint(t *testing.T) {
	cacheDir := filepath.Join(t.TempDir(), "ruleset-cache")
	workingDir := t.TempDir()
	ruleURL := "https://example.com/domains.json"
	ruleJSON := []byte(`{"version":2,"rules":[{"domain_suffix":["example.org"]}]}`)

	metaStr, err := CacheRemoteRuleSet(cacheDir, ruleURL, "", ruleJSON, 0)
	if err != nil {
		t.Fatalf("CacheRemoteRuleSet failed: %v", err)
	}
	var meta compiler.CachedRuleSetMeta
	if err := json.Unmarshal([]byte(metaStr), &meta); err != nil {
		t.Fatalf("unmarshal CachedRuleSetMeta: %v", err)
	}
	if meta.Format != "binary" || filepath.Ext(meta.FilePath) != ".srs" || !meta.HasDomain || meta.HasIP || meta.HasOther {
		t.Fatalf("unexpected cached meta: %#v", meta)
	}

	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Sources: []model.Source{
			{ID: "src-1", Name: "Manual", Kind: model.SourceManual},
		},
		Lines: []model.Line{
			{
				ID:            "proxy-1",
				Name:          "Proxy",
				SourceID:      "src-1",
				Type:          model.LineTypeTrojan,
				Server:        "proxy.example.com",
				ServerPort:    443,
				CredentialRef: "cred:proxy",
			},
		},
		RuleSets: []model.RuleSet{
			{ID: "rs-remote", Name: "Remote Domains", Kind: model.RuleSetRemote, URL: ruleURL},
		},
		Scenarios: []model.Scenario{
			{
				ID:          "default",
				Name:        "Default",
				Rules:       []model.ScenarioRule{{RuleSetID: "rs-remote", LineID: "proxy-1"}},
				FinalLineID: model.LineDirect,
			},
		},
		Settings: model.Settings{
			ActiveScenarioID: "default",
			IPv6Mode:         "ipv4_only",
			RemoteDNSServer:  "1.1.1.1",
			RemoteDNSPath:    "/dns-query",
		},
	}
	libBytes, err := json.Marshal(lib)
	if err != nil {
		t.Fatalf("marshal library: %v", err)
	}
	credsJSON := `{"cred:proxy":"secret"}`

	compiledStr, err := CompileScenarioWithCache(string(libBytes), credsJSON, "default", workingDir, cacheDir, false)
	if err != nil {
		t.Fatalf("CompileScenarioWithCache failed: %v", err)
	}
	var payload CompileScenarioPayload
	if err := json.Unmarshal([]byte(compiledStr), &payload); err != nil {
		t.Fatalf("unmarshal payload: %v", err)
	}
	if !strings.Contains(payload.SingBoxJSON, `"type": "local"`) {
		t.Fatalf("expected cached ruleset to compile as local type, got:\n%s", payload.SingBoxJSON)
	}

	fp, err := ComputeRuntimeFingerprint(string(libBytes), credsJSON, "default", workingDir, cacheDir, false)
	if err != nil {
		t.Fatalf("ComputeRuntimeFingerprint failed: %v", err)
	}
	if fp != payload.RuntimeFingerprint {
		t.Fatalf("fingerprint mismatch: ComputeRuntimeFingerprint=%q vs CompileScenarioWithCache=%q", fp, payload.RuntimeFingerprint)
	}

	// Cosmetic edit preserves fingerprint; runtime edit changes it.
	lib.Scenarios[0].Name = "Renamed Scenario"
	cosmeticBytes, _ := json.Marshal(lib)
	cosmeticFP, err := ComputeRuntimeFingerprint(string(cosmeticBytes), credsJSON, "default", workingDir, cacheDir, false)
	if err != nil {
		t.Fatalf("ComputeRuntimeFingerprint (cosmetic) failed: %v", err)
	}
	if cosmeticFP != fp {
		t.Fatalf("cosmetic change altered fingerprint: %q -> %q", fp, cosmeticFP)
	}

	lib.Scenarios[0].FinalLineID = "proxy-1"
	changedBytes, _ := json.Marshal(lib)
	changedFP, err := ComputeRuntimeFingerprint(string(changedBytes), credsJSON, "default", workingDir, cacheDir, false)
	if err != nil {
		t.Fatalf("ComputeRuntimeFingerprint (changed) failed: %v", err)
	}
	if changedFP == fp {
		t.Fatalf("runtime change did not alter fingerprint: %q", fp)
	}

	// Verify CompileScenarioWithOptions / ComputeRuntimeFingerprintWithOptions when materializeLocalRuleSets=false (macOS System Extension sandbox mode).
	remoteCompiledStr, err := CompileScenarioWithOptions(string(libBytes), "default", credsJSON, workingDir, cacheDir, true, false, false)
	if err != nil {
		t.Fatalf("CompileScenarioWithOptions(materialize=false) failed: %v", err)
	}
	var remotePayload CompileScenarioPayload
	if err := json.Unmarshal([]byte(remoteCompiledStr), &remotePayload); err != nil {
		t.Fatalf("unmarshal remotePayload: %v", err)
	}
	var remoteSingBox map[string]any
	if err := json.Unmarshal([]byte(remotePayload.SingBoxJSON), &remoteSingBox); err != nil {
		t.Fatalf("unmarshal remote SingBoxJSON: %v", err)
	}
	remoteRoute := remoteSingBox["route"].(map[string]any)
	remoteRuleSets := remoteRoute["rule_set"].([]any)
	if len(remoteRuleSets) != 1 || remoteRuleSets[0].(map[string]any)["type"] != "remote" {
		t.Fatalf("expected materializeLocalRuleSets=false to emit remote ruleset, got: %#v", remoteRuleSets)
	}
	remoteFP, err := ComputeRuntimeFingerprintWithOptions(string(libBytes), "default", credsJSON, workingDir, cacheDir, true, false, false)
	if err != nil {
		t.Fatalf("ComputeRuntimeFingerprintWithOptions failed: %v", err)
	}
	if remoteFP != remotePayload.RuntimeFingerprint || remoteFP == fp {
		t.Fatalf("unexpected remote fingerprint: remoteFP=%q payload=%q localFP=%q", remoteFP, remotePayload.RuntimeFingerprint, fp)
	}
}

func TestBridgeImportAndRefreshSubscriptionWithWarnings(t *testing.T) {
	lib := model.DefaultLibrary()
	rawLib, err := json.Marshal(lib)
	if err != nil {
		t.Fatal(err)
	}

	subContent := []byte(strings.Join([]string{
		"trojan://pass1@hk.example.com:443?sni=hk.example.com#HK-01",
		"trojan://pass2@0.0.0.0:1#剩余流量：99 GB",
	}, "\n"))

	importedStr, err := ImportSubscriptionToLibrary(string(rawLib), "{}", subContent, "Airport", "https://sub.example.com/a", false)
	if err != nil {
		t.Fatalf("ImportSubscriptionToLibrary failed: %v", err)
	}
	var imported ImportSubscriptionPayload
	if err := json.Unmarshal([]byte(importedStr), &imported); err != nil {
		t.Fatalf("unmarshal ImportSubscriptionPayload: %v", err)
	}
	if imported.ImportedLines != 1 || imported.ScenarioID == "" || imported.Source.UpdatedAt == 0 {
		t.Fatalf("unexpected ImportSubscriptionPayload: %+v", imported)
	}
	// The remaining-traffic entry is the subscription's own information: a note, not a warning, and
	// not stored with the source.
	const infoNote = "已过滤订阅提示项：剩余流量 99 GB"
	if !slices.Contains(imported.Notes, infoNote) || len(imported.Warnings) != 0 || len(imported.Source.ImportWarnings) != 0 {
		t.Fatalf("expected the information entry as a note only, got notes %q, warnings %q, source warnings %q", imported.Notes, imported.Warnings, imported.Source.ImportWarnings)
	}

	// Re-importing the exact same URL deduplicates source & lines instead of duplicating.
	libAfterFirst, _ := json.Marshal(imported.Library)
	credsAfterFirst, _ := json.Marshal(imported.Credentials)
	reimportedStr, err := ImportSubscriptionToLibrary(string(libAfterFirst), string(credsAfterFirst), subContent, "Airport", "https://sub.example.com/a", false)
	if err != nil {
		t.Fatalf("re-import failed: %v", err)
	}
	var reimported ImportSubscriptionPayload
	if err := json.Unmarshal([]byte(reimportedStr), &reimported); err != nil {
		t.Fatal(err)
	}
	if len(reimported.Library.Sources) != 1 || len(reimported.Library.Lines) != 1 {
		t.Fatalf("expected deduplicated 1 source and 1 line, got sources=%d lines=%d", len(reimported.Library.Sources), len(reimported.Library.Lines))
	}

	refreshedStr, err := RefreshSubscription(string(libAfterFirst), string(credsAfterFirst), imported.Source.ID, subContent)
	if err != nil {
		t.Fatalf("RefreshSubscription failed: %v", err)
	}
	var refreshed RefreshSubscriptionPayload
	if err := json.Unmarshal([]byte(refreshedStr), &refreshed); err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(refreshed.Notes, infoNote) || len(refreshed.Warnings) != 0 {
		t.Fatalf("expected the information entry as a note of the refresh only, got notes %q, warnings %q", refreshed.Notes, refreshed.Warnings)
	}

	// Verify MigrateLegacySingleProfile bridge entry point
	profJSON := `{"format":"xdial-profile","schema_version":1,"revision":"r1","profile":{"active_scenario_id":"s1","lines":[{"id":"l1","name":"HK","type":"trojan","trojan_port":443}],"rule_sets":[],"scenarios":[{"id":"s1","name":"Default","default_line_id":"l1","bindings":[]}]}}`
	vaultJSON := `{"format":"xdial-secure-vault","entries":{"xdial-line-l1-trojan-server":"hk.example.com","xdial-line-l1-trojan":"secret123"}}`
	migStr, err := MigrateLegacySingleProfile(profJSON, vaultJSON)
	if err != nil {
		t.Fatalf("MigrateLegacySingleProfile failed: %v", err)
	}
	if !strings.Contains(migStr, "hk.example.com") || !strings.Contains(migStr, "secret123") {
		t.Fatalf("unexpected MigrateLegacySingleProfile output: %s", migStr)
	}
}
