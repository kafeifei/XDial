package compiler

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/kafeifei/xdial/core/model"
)

const probeTestUUID = "11111111-1111-1111-1111-111111111111"

func probeTestLibrary(lines ...model.Line) *model.Library {
	for i := range lines {
		lines[i].SourceID = "src"
		if lines[i].Name == "" {
			lines[i].Name = lines[i].ID
		}
	}
	return &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Sources:       []model.Source{{ID: "src", Name: "Source", Kind: model.SourceImported}},
		Lines:         lines,
		Scenarios:     []model.Scenario{{ID: "default", Name: "Default", FinalLineID: model.LineDirect}},
		Settings:      model.Settings{ActiveScenarioID: "default"},
	}
}

func probeGoodTrojan(id string) model.Line {
	return model.Line{ID: id, Type: model.LineTypeTrojan, Server: "good.example.com", ServerPort: 443, CredentialRef: "pw"}
}

func probeBadFlow(id string) model.Line {
	return model.Line{
		ID: id, Type: model.LineTypeVLESS, Server: "vision.example.com", ServerPort: 443,
		CredentialRef: "uuid", Flow: "xtls-rprx-vision-udp443", TLS: &model.TLSOptions{Enabled: true},
	}
}

func probeCreds() model.Credentials {
	return model.Credentials{"pw": "password", "uuid": probeTestUUID}
}

func probeLineIDs(lib *model.Library) []string {
	ids := make([]string, 0, len(lib.Lines))
	for _, ln := range lib.Lines {
		ids = append(ids, ln.ID)
	}
	return ids
}

func sortedKeys(m map[string]error) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

func TestFindEngineRejectedLinesLocatesEveryRejectedLine(t *testing.T) {
	lines := []model.Line{
		{ID: "ok-ss", Type: model.LineTypeShadowsocks, Server: "a.example.com", ServerPort: 8388, Method: "aes-256-gcm", CredentialRef: "pw"},
		probeBadFlow("bad-flow"),
		{ID: "bad-method", Type: model.LineTypeShadowsocks, Server: "c.example.com", ServerPort: 8388, Method: "rc4-md5-unknown", CredentialRef: "pw"},
		{ID: "bad-plugin", Type: model.LineTypeShadowsocks, Server: "c.example.com", ServerPort: 8388, Method: "aes-256-gcm", CredentialRef: "pw", Plugin: "kcptun"},
		{ID: "bad-obfs", Type: model.LineTypeHysteria2, Server: "d.example.com", ServerPort: 443, CredentialRef: "pw", ObfsType: "weird", ObfsPasswordRef: "pw"},
		{
			ID: "bad-reality", Type: model.LineTypeVLESS, Server: "e.example.com", ServerPort: 443, CredentialRef: "uuid",
			TLS: &model.TLSOptions{Enabled: true, UTLSFingerprint: "chrome", Reality: &model.RealityOptions{Enabled: true, PublicKey: "pk_abc", ShortID: "01ab"}},
		},
		{ID: "bad-transport", Type: model.LineTypeVLESS, Server: "e.example.com", ServerPort: 443, CredentialRef: "uuid", Transport: &model.TransportOptions{Type: "xhttp"}},
		{ID: "ok-vless", Type: model.LineTypeVLESS, Server: "f.example.com", ServerPort: 443, CredentialRef: "uuid", Flow: "xtls-rprx-vision", TLS: &model.TLSOptions{Enabled: true}},
	}
	// Bury the bad lines in a realistically sized subscription so bisection has work to do.
	for i := 0; i < 60; i++ {
		lines = append(lines, probeGoodTrojan(fmt.Sprintf("bulk-%02d", i)))
	}
	lib := probeTestLibrary(lines...)
	before, err := json.Marshal(lib)
	if err != nil {
		t.Fatal(err)
	}

	rejected := FindEngineRejectedLines(lib, probeCreds(), probeLineIDs(lib))

	want := []string{"bad-flow", "bad-method", "bad-obfs", "bad-plugin", "bad-reality", "bad-transport"}
	if got := sortedKeys(rejected); strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("rejected lines = %v, want %v", got, want)
	}
	for id, wantReason := range map[string]string{
		"bad-flow":      "unsupported flow: xtls-rprx-vision-udp443",
		"bad-method":    "unknown method: rc4-md5-unknown",
		"bad-plugin":    "plugin not found: kcptun",
		"bad-reality":   "invalid public_key",
		"bad-transport": "transport: unknown transport type: xhttp",
		"bad-obfs":      "obfs: unknown obfs type: weird",
	} {
		if got := ShortEngineReason(rejected[id]); got != wantReason {
			t.Errorf("ShortEngineReason(%s) = %q, want %q (raw: %v)", id, got, wantReason, rejected[id])
		}
	}

	after, err := json.Marshal(lib)
	if err != nil {
		t.Fatal(err)
	}
	if string(before) != string(after) {
		t.Fatalf("FindEngineRejectedLines must not mutate the library")
	}

	// Once the rejected lines are disabled, everything that is left is accepted by the engine as a whole.
	var members []string
	for i := range lib.Lines {
		if _, bad := rejected[lib.Lines[i].ID]; bad {
			lib.Lines[i].Enabled = model.BoolPtr(false)
			continue
		}
		members = append(members, lib.Lines[i].ID)
	}
	lib.Groups = []model.LineGroup{{ID: "all", Name: "All", Mode: model.GroupModeSelector, Members: members}}
	lib.Scenarios[0].FinalLineID = "all"
	noV6 := false
	res, err := Compile(lib, CompileOptions{ScenarioID: "default", Credentials: probeCreds(), DisableLocalRuleSetMaterialization: true, HostHasGlobalIPv6: &noV6})
	if err != nil {
		t.Fatalf("Compile after disabling rejected lines: %v", err)
	}
	if err := CheckSingBoxConfig(res.SingBoxJSON); err != nil {
		t.Fatalf("remaining lines must pass the engine: %v", err)
	}
}

func TestFindEngineRejectedLinesAcceptsHealthyLibrary(t *testing.T) {
	var lines []model.Line
	for i := 0; i < 20; i++ {
		lines = append(lines, probeGoodTrojan(fmt.Sprintf("node-%02d", i)))
	}
	lib := probeTestLibrary(lines...)
	if rejected := FindEngineRejectedLines(lib, probeCreds(), probeLineIDs(lib)); len(rejected) != 0 {
		t.Fatalf("healthy lines must not be rejected, got %v", rejected)
	}
	if rejected := FindEngineRejectedLines(nil, probeCreds(), []string{"node-00"}); rejected != nil {
		t.Fatalf("nil library must yield nil, got %v", rejected)
	}
	if rejected := FindEngineRejectedLines(lib, probeCreds(), nil); rejected != nil {
		t.Fatalf("no candidates must yield nil, got %v", rejected)
	}
}

// A single rejected line must be found even when it is the only candidate and when it is one of two.
func TestFindEngineRejectedLinesSmallBatches(t *testing.T) {
	lib := probeTestLibrary(probeGoodTrojan("good"), probeBadFlow("bad"))

	if got := sortedKeys(FindEngineRejectedLines(lib, probeCreds(), []string{"bad"})); strings.Join(got, ",") != "bad" {
		t.Fatalf("single candidate: rejected = %v, want [bad]", got)
	}
	if got := sortedKeys(FindEngineRejectedLines(lib, probeCreds(), []string{"good", "bad"})); strings.Join(got, ",") != "bad" {
		t.Fatalf("two candidates: rejected = %v, want [bad]", got)
	}
	// Only the requested lines are probed.
	if got := FindEngineRejectedLines(lib, probeCreds(), []string{"good"}); len(got) != 0 {
		t.Fatalf("bad line was not requested, got %v", got)
	}
}

// Failures that happen before the engine sees the configuration are not engine rejections.
func TestFindEngineRejectedLinesIgnoresNonEngineFailures(t *testing.T) {
	disabledBad := probeBadFlow("disabled-bad")
	disabledBad.Enabled = model.BoolPtr(false)
	lib := probeTestLibrary(
		probeGoodTrojan("good"),
		model.Line{ID: "no-cred", Type: model.LineTypeTrojan, Server: "f.example.com", ServerPort: 443, CredentialRef: "missing"},
		disabledBad,
		probeBadFlow("bad"),
	)
	ids := append(probeLineIDs(lib), "does-not-exist", "bad", "bad")

	// With credentials present for the other lines, only the genuinely unsupported line is rejected:
	// the missing credential, the disabled line and the unknown ID are all left alone.
	if got := sortedKeys(FindEngineRejectedLines(lib, probeCreds(), ids)); strings.Join(got, ",") != "bad" {
		t.Fatalf("rejected = %v, want [bad]", got)
	}

	// Without any credentials nothing can be compiled, so nothing may be blamed on the engine.
	if got := FindEngineRejectedLines(lib, nil, ids); len(got) != 0 {
		t.Fatalf("missing credentials must never count as an engine rejection, got %v", got)
	}
}

// A line is checked together with its real detour dependencies, and the probe group/scenario IDs never
// clash with IDs that already exist in the library.
func TestFindEngineRejectedLinesKeepsDetoursAndAvoidsIDClashes(t *testing.T) {
	viaGood := probeGoodTrojan("via-good")
	viaGood.Extra = map[string]any{"detour": "hop-good"}
	viaBad := probeGoodTrojan("via-bad")
	viaBad.Extra = map[string]any{"detour": "hop-bad"}
	viaGroup := probeGoodTrojan("via-group")
	viaGroup.Extra = map[string]any{"detour": engineProbeIDPrefix + "-group"}

	lib := probeTestLibrary(probeGoodTrojan("hop-good"), probeBadFlow("hop-bad"), viaGood, viaBad, viaGroup)
	// A user group that happens to use the probe's own base IDs.
	lib.Groups = []model.LineGroup{{ID: engineProbeIDPrefix + "-group", Name: "User Group", Mode: model.GroupModeSelector, Members: []string{"hop-good"}}}
	lib.Scenarios = append(lib.Scenarios, model.Scenario{ID: engineProbeIDPrefix + "-scenario", Name: "User Scenario", FinalLineID: engineProbeIDPrefix + "-group"})
	if err := lib.Validate(); err != nil {
		t.Fatalf("fixture library invalid: %v", err)
	}

	got := sortedKeys(FindEngineRejectedLines(lib, probeCreds(), probeLineIDs(lib)))
	// via-bad cannot be instantiated either: its detour is the rejected line.
	if want := "hop-bad,via-bad"; strings.Join(got, ",") != want {
		t.Fatalf("rejected = %v, want [%s]", got, want)
	}
}

// OpenConnect / Tailscale lines are probed one at a time (a scenario may hold only one of each) and
// probing them leaves nothing behind in the working directory.
func TestFindEngineRejectedLinesProbesEndpointsIndividually(t *testing.T) {
	const tailscaleID = "ts-probe-leaves-no-state"
	lib := probeTestLibrary(
		probeGoodTrojan("good"),
		model.Line{ID: tailscaleID, Type: model.LineTypeTailscale},
		model.Line{ID: "ts-second", Type: model.LineTypeTailscale},
		model.Line{ID: "oc-good", Type: model.LineTypeOpenConnect, Server: "vpn.example.com"},
		model.Line{ID: "oc-bad", Type: model.LineTypeOpenConnect, Server: "vpn2.example.com", OpenConnect: &model.OpenConnectOptions{Flavor: "nonsense"}},
		probeBadFlow("bad"),
	)

	got := sortedKeys(FindEngineRejectedLines(lib, probeCreds(), probeLineIDs(lib)))
	if want := "bad,oc-bad"; strings.Join(got, ",") != want {
		t.Fatalf("rejected = %v, want [%s]", got, want)
	}

	cwd, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	for _, leftover := range []string{filepath.Join(cwd, "tailscale", tailscaleID), filepath.Join(cwd, "tailscale", "ts-second")} {
		if _, err := os.Stat(leftover); err == nil {
			_ = os.RemoveAll(leftover)
			t.Errorf("probe left Tailscale state behind at %s", leftover)
		}
	}
}

// More rejected lines than the bisection limit are still all found (the probe switches to checking
// the remaining suspects one by one).
func TestFindEngineRejectedLinesBeyondBisectLimit(t *testing.T) {
	var lines []model.Line
	var want []string
	for i := 0; i < 3*engineProbeBisectLimit; i++ {
		id := fmt.Sprintf("bad-%02d", i)
		lines = append(lines, probeBadFlow(id), probeGoodTrojan(fmt.Sprintf("good-%02d", i)))
		want = append(want, id)
	}
	lib := probeTestLibrary(lines...)

	got := sortedKeys(FindEngineRejectedLines(lib, probeCreds(), probeLineIDs(lib)))
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("rejected = %v, want %v", got, want)
	}
}

// Once the time budget is spent the probe stops and reports only what it has already established.
func TestEngineProbeStopsWhenBudgetIsSpent(t *testing.T) {
	lib := probeTestLibrary(probeGoodTrojan("good-1"), probeBadFlow("bad-1"), probeGoodTrojan("good-2"), probeBadFlow("bad-2"))
	p := newEngineProbe(lib, probeCreds())
	p.deadline = time.Now().Add(-time.Second)
	if !p.exhausted() {
		t.Fatalf("probe with a past deadline must be exhausted")
	}
	p.bisect(probeLineIDs(lib))
	if len(p.rejected) != 0 {
		t.Fatalf("an exhausted probe must not keep probing, got %v", p.rejected)
	}
}

func TestShortEngineReason(t *testing.T) {
	for raw, want := range map[string]string{
		"validate sing-box instance: initialize outbound[12]: unsupported flow: xtls-rprx-vision-udp443": "unsupported flow: xtls-rprx-vision-udp443",
		"decode sing-box config: outbounds[3].transport: unknown transport type: xhttp":                  "transport: unknown transport type: xhttp",
		"validate sing-box instance: initialize endpoint[0]: unsupported openconnect flavor: nonsense":   "unsupported openconnect flavor: nonsense",
		"something else entirely": "something else entirely",
	} {
		if got := ShortEngineReason(fmt.Errorf("%s", raw)); got != want {
			t.Errorf("ShortEngineReason(%q) = %q, want %q", raw, got, want)
		}
	}
	if got := ShortEngineReason(nil); got != "" {
		t.Errorf("ShortEngineReason(nil) = %q, want empty", got)
	}
}

// WireGuard endpoints (the only endpoint type subscriptions produce) are probed like any other line:
// a well-formed one is accepted, a malformed key is an engine rejection.
func TestFindEngineRejectedLinesWireGuard(t *testing.T) {
	key := func(seed byte) string {
		raw := make([]byte, 32)
		for i := range raw {
			raw[i] = seed + byte(i)
		}
		return base64.StdEncoding.EncodeToString(raw)
	}
	wireGuard := func(id, privateKeyRef string) model.Line {
		return model.Line{ID: id, Type: model.LineTypeWireGuard, WireGuard: &model.WireGuardOptions{
			LocalAddress:  []string{"10.0.0.2/32"},
			PrivateKeyRef: privateKeyRef,
			Peers:         []model.WireGuardPeer{{Server: "wg.example.com", ServerPort: 51820, PublicKey: key(100), AllowedIPs: []string{"0.0.0.0/0"}}},
		}}
	}
	lib := probeTestLibrary(probeGoodTrojan("good"), wireGuard("wg-good", "wg-key"), wireGuard("wg-bad", "wg-bad-key"))
	creds := probeCreds()
	creds["wg-key"] = key(1)
	creds["wg-bad-key"] = "not-a-wireguard-key"

	got := sortedKeys(FindEngineRejectedLines(lib, creds, probeLineIDs(lib)))
	if strings.Join(got, ",") != "wg-bad" {
		t.Fatalf("rejected = %v, want [wg-bad]", got)
	}
}

// The isolated check keeps a Tailscale endpoint's state out of the working directory, and the
// redirect it uses for that never shows up in the caller's compiled configuration.
func TestCheckCompiledConfigIsolatedLeavesNoTraceAndKeepsTheConfig(t *testing.T) {
	t.Chdir(t.TempDir())
	lib := probeTestLibrary(model.Line{ID: "ts-isolated", Type: model.LineTypeTailscale})
	lib.Scenarios[0].FinalLineID = "ts-isolated"
	res, err := Compile(lib, CompileOptions{ScenarioID: "default", DisableLocalRuleSetMaterialization: true})
	if err != nil {
		t.Fatalf("Compile: %v", err)
	}
	before, err := json.Marshal(res.Config)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(before), `"state_directory":"tailscale/ts-isolated"`) {
		t.Fatalf("expected the compiled endpoint to carry its own state directory, got %s", before)
	}

	if err := CheckCompiledConfigIsolated(res); err != nil {
		t.Fatalf("CheckCompiledConfigIsolated: %v", err)
	}

	after, err := json.Marshal(res.Config)
	if err != nil {
		t.Fatal(err)
	}
	if string(after) != string(before) {
		t.Fatalf("the check must not change the compiled configuration\nbefore: %s\nafter:  %s", before, after)
	}
	entries, err := os.ReadDir(".")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 0 {
		t.Fatalf("the check left %d entries in the working directory, first: %s", len(entries), entries[0].Name())
	}
}
