package subscription

import (
	"encoding/base64"
	"encoding/json"
	"slices"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/model"
)

func mustLine(t *testing.T, lib *model.Library, name string) model.Line {
	t.Helper()
	for _, ln := range lib.Lines {
		if ln.Name == name {
			return ln
		}
	}
	t.Fatalf("line %q not found in %d lines", name, len(lib.Lines))
	return model.Line{}
}

func hasLine(lib *model.Library, name string) bool {
	for _, ln := range lib.Lines {
		if ln.Name == name {
			return true
		}
	}
	return false
}

func mustGroup(t *testing.T, lib *model.Library, name string) *model.LineGroup {
	t.Helper()
	for i := range lib.Groups {
		if lib.Groups[i].Name == name {
			return &lib.Groups[i]
		}
	}
	t.Fatalf("group %q not found in %d groups", name, len(lib.Groups))
	return nil
}

func hasGroup(lib *model.Library, name string) bool {
	for _, g := range lib.Groups {
		if g.Name == name {
			return true
		}
	}
	return false
}

func setLineEnabled(t *testing.T, lib *model.Library, name string, enabled bool) {
	t.Helper()
	for i := range lib.Lines {
		if lib.Lines[i].Name == name {
			lib.Lines[i].Enabled = model.BoolPtr(enabled)
			return
		}
	}
	t.Fatalf("line %q not found", name)
}

// memberNames maps group member IDs back to line / group names so assertions read naturally.
func memberNames(lib *model.Library, grp *model.LineGroup) string {
	names := map[string]string{}
	for _, ln := range lib.Lines {
		names[ln.ID] = ln.Name
	}
	for _, g := range lib.Groups {
		names[g.ID] = g.Name
	}
	out := make([]string, 0, len(grp.Members))
	for _, m := range grp.Members {
		if n, ok := names[m]; ok {
			out = append(out, n)
		} else {
			out = append(out, "?"+m)
		}
	}
	return strings.Join(out, ",")
}

func containsWarning(warnings []string, substr string) bool {
	for _, w := range warnings {
		if strings.Contains(w, substr) {
			return true
		}
	}
	return false
}

func cloneLibForTest(t *testing.T, lib *model.Library) *model.Library {
	t.Helper()
	out, err := cloneLibrary(lib)
	if err != nil {
		t.Fatalf("cloneLibrary: %v", err)
	}
	return out
}

// ---------------------------------------------------------------------------------------------
// A1: lines the user disabled stay disabled across refresh / re-import
// ---------------------------------------------------------------------------------------------

const userDisabledSubV1 = `
proxies:
  - {name: "HK 01", type: ss, server: hk1.example.com, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "SG 01", type: trojan, server: sg1.example.com, port: 443, password: pw2}
  - {name: "JP 01", type: ss, server: jp1.example.com, port: 8388, cipher: aes-256-gcm, password: pw3}
proxy-groups:
  - {name: Proxy, type: select, proxies: ["HK 01", "SG 01", "JP 01"]}
rules:
  - MATCH,Proxy
`

const userDisabledSubV2 = `
proxies:
  - {name: "HK 01", type: ss, server: hk1.example.com, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "SG 01", type: trojan, server: sg1-new.example.com, port: 443, password: pw2-new}
  - {name: "JP 01", type: ss, server: jp1.example.com, port: 8388, cipher: aes-256-gcm, password: pw3}
  - {name: "US 01", type: trojan, server: us1.example.com, port: 443, password: pw4}
proxy-groups:
  - {name: Proxy, type: select, proxies: ["HK 01", "SG 01", "JP 01", "US 01"]}
rules:
  - MATCH,Proxy
`

func TestUserDisabledLinesStayDisabledAcrossUpdates(t *testing.T) {
	const subURL = "https://sub.example.com/user-disabled.yaml"
	lib, creds, res, _, err := ImportAndApply(nil, nil, []byte(userDisabledSubV1), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("initial import failed: %v", err)
	}
	for _, name := range []string{"HK 01", "SG 01", "JP 01"} {
		if !mustLine(t, lib, name).IsEnabled() {
			t.Fatalf("line %q must be enabled after the first import", name)
		}
	}
	setLineEnabled(t, lib, "SG 01", false)
	if err := lib.Validate(); err != nil {
		t.Fatalf("library with a user-disabled line must be valid: %v", err)
	}
	sourceID := res.Source.ID

	check := func(t *testing.T, updated *model.Library, updatedCreds model.Credentials) {
		t.Helper()
		if err := updated.Validate(); err != nil {
			t.Fatalf("updated library invalid: %v", err)
		}
		sg := mustLine(t, updated, "SG 01")
		if sg.IsEnabled() {
			t.Errorf("SG 01 was disabled by the user and must stay disabled")
		}
		if sg.Server != "sg1-new.example.com" || updatedCreds[sg.CredentialRef] != "pw2-new" {
			t.Errorf("a disabled line must still receive the provider's new definition, got %+v", sg)
		}
		for _, name := range []string{"HK 01", "JP 01", "US 01"} {
			if !mustLine(t, updated, name).IsEnabled() {
				t.Errorf("line %q must be enabled", name)
			}
		}
		// The caller's library is never mutated.
		if mustLine(t, lib, "SG 01").Server != "sg1.example.com" {
			t.Errorf("input library was mutated")
		}
	}

	t.Run("refresh", func(t *testing.T) {
		updated, updatedCreds, _, err := RefreshWithWarnings(lib, creds, sourceID, []byte(userDisabledSubV2))
		if err != nil {
			t.Fatalf("RefreshWithWarnings failed: %v", err)
		}
		check(t, updated, updatedCreds)
	})
	t.Run("re-import by URL", func(t *testing.T) {
		updated, updatedCreds, _, _, err := ImportAndApply(lib, creds, []byte(userDisabledSubV2), ParseOptions{SourceURL: subURL})
		if err != nil {
			t.Fatalf("ImportAndApply failed: %v", err)
		}
		check(t, updated, updatedCreds)
	})
	t.Run("apply parse result onto existing source", func(t *testing.T) {
		parsed, err := Parse([]byte(userDisabledSubV2), ParseOptions{SourceID: sourceID, SourceName: "机场", SourceURL: subURL})
		if err != nil {
			t.Fatalf("Parse failed: %v", err)
		}
		updated, updatedCreds, _, err := ApplyToLibraryWithWarnings(lib, creds, parsed)
		if err != nil {
			t.Fatalf("ApplyToLibraryWithWarnings failed: %v", err)
		}
		check(t, updated, updatedCreds)
		for _, ln := range parsed.Lines {
			if !ln.IsEnabled() {
				t.Errorf("the caller's ParseResult must not be mutated, line %q got disabled", ln.Name)
			}
		}
	})
}

// ---------------------------------------------------------------------------------------------
// A7 (+ its interaction with A1): nodes the engine rejects are imported disabled
// ---------------------------------------------------------------------------------------------

const engineTestUUID = "11111111-2222-3333-4444-555555555555"

func TestImportDisablesNodesTheEngineRejects(t *testing.T) {
	content := strings.Join([]string{
		"trojan://good-password@good.example.com:443#Good%20Node",
		"vless://" + engineTestUUID + "@bad.example.com:443?security=tls&sni=bad.example.com&flow=xtls-rprx-vision-udp443&type=tcp#Bad%20Flow",
		"ss://" + base64.StdEncoding.EncodeToString([]byte("aes-256-gcm:ss-password")) + "@ss.example.com:8388#Good%20SS",
	}, "\n")

	lib, creds, res, warnings, err := ImportAndApply(nil, nil, []byte(content), ParseOptions{SourceName: "节点列表"})
	if err != nil {
		t.Fatalf("one node the engine rejects must not fail the whole import: %v", err)
	}
	if len(lib.Lines) != 3 {
		t.Fatalf("expected all 3 nodes to be imported, got %d", len(lib.Lines))
	}
	bad := mustLine(t, lib, "Bad Flow")
	if bad.IsEnabled() {
		t.Fatalf("the node the engine rejects must be imported disabled")
	}
	if !mustLine(t, lib, "Good Node").IsEnabled() || !mustLine(t, lib, "Good SS").IsEnabled() {
		t.Fatalf("healthy nodes must stay enabled")
	}
	const wantWarning = "节点「Bad Flow」已停用：它的配置无法使用（unsupported flow: xtls-rprx-vision-udp443）"
	if !containsWarning(warnings, wantWarning) {
		t.Fatalf("expected warning %q, got %v", wantWarning, warnings)
	}
	var storedWarnings []string
	for _, src := range lib.Sources {
		if src.ID == res.Source.ID {
			storedWarnings = src.ImportWarnings
		}
	}
	if !containsWarning(storedWarnings, wantWarning) {
		t.Errorf("the warning must also be stored on the source, got %v", storedWarnings)
	}
	for _, ln := range res.Lines {
		if !ln.IsEnabled() {
			t.Errorf("the returned ParseResult must stay as parsed, line %q got disabled", ln.Name)
		}
	}

	// Everything that is left can be started by the real engine.
	sel := mustGroup(t, lib, "节点列表")
	lib.Scenarios = append(lib.Scenarios, model.Scenario{ID: "engine-check", Name: "Engine Check", FinalLineID: sel.ID})
	if err := lib.Validate(); err != nil {
		t.Fatalf("library invalid: %v", err)
	}
	noV6 := false
	compiled, err := compiler.Compile(lib, compiler.CompileOptions{
		ScenarioID:                         "engine-check",
		Credentials:                        creds,
		DisableLocalRuleSetMaterialization: true,
		HostHasGlobalIPv6:                  &noV6,
	})
	if err != nil {
		t.Fatalf("Compile failed: %v", err)
	}
	if err := compiler.CheckSingBoxConfig(compiled.SingBoxJSON); err != nil {
		t.Fatalf("the imported library must pass the engine once the bad node is disabled: %v", err)
	}
	if strings.Contains(string(compiled.SingBoxJSON), "xtls-rprx-vision-udp443") {
		t.Fatalf("the disabled node must not be compiled into the configuration")
	}
}

func TestImportIsolatesOverlongRealityShortIDAndRefreshRecovers(t *testing.T) {
	const maxID = "0123456789ABCDEF"
	const warning = "节点「Repair」已停用：它的配置无法使用（REALITY Short ID 最多 16 个十六进制字符）"
	content := func(id string) []byte {
		const prefix = "vless://" + engineTestUUID + "@edge.example.com:443?security=reality&sni=edge.example.com&pbk=Z1XXLsKYkYxuiYjJIkRvtIKFepCYHTgON-GwPq7SOV4&sid="
		return []byte(prefix + maxID + "#Ready\n" + prefix + id + "#Repair")
	}
	lib, creds, parsed, warnings, err := ImportAndApply(nil, nil, content(maxID+"0"), ParseOptions{
		SourceName: "机场", SourceURL: "https://sub.example.com/nodes",
	})
	if err != nil {
		t.Fatal(err)
	}
	if !mustLine(t, lib, "Ready").IsEnabled() || mustLine(t, lib, "Repair").IsEnabled() || !containsWarning(warnings, warning) {
		t.Fatalf("expected just Repair disabled with its own warning, got %v", warnings)
	}
	fixed, _, warnings, err := RefreshWithWarnings(lib, creds, parsed.Source.ID, content("01"))
	if err != nil {
		t.Fatal(err)
	}
	if !mustLine(t, fixed, "Ready").IsEnabled() || !mustLine(t, fixed, "Repair").IsEnabled() || containsWarning(warnings, warning) {
		t.Fatalf("both nodes should be enabled after correction, got %v", warnings)
	}
}

func engineRejectClashSub(flow string) string {
	return `
proxies:
  - {name: "HK 01", type: ss, server: hk1.example.com, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "VL 01", type: vless, server: vl1.example.com, port: 443, uuid: ` + engineTestUUID + `, tls: true, servername: vl1.example.com, flow: ` + flow + `}
proxy-groups:
  - {name: Proxy, type: select, proxies: ["VL 01", "HK 01"]}
rules:
  - MATCH,Proxy
`
}

func TestRefreshReEnablesNodeOnceTheEngineAcceptsIt(t *testing.T) {
	const subURL = "https://sub.example.com/engine.yaml"
	const rejectWarning = "节点「VL 01」已停用：它的配置无法使用"

	lib, creds, res, warnings, err := ImportAndApply(nil, nil, []byte(engineRejectClashSub("xtls-rprx-vision-udp443")), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("initial import failed: %v", err)
	}
	if mustLine(t, lib, "VL 01").IsEnabled() || !containsWarning(warnings, rejectWarning) {
		t.Fatalf("expected VL 01 to be disabled with a warning on import, warnings=%v", warnings)
	}
	// The generated scenario starts on the real engine even though its group lists the rejected node first.
	noV6 := false
	compiled, err := compiler.Compile(lib, compiler.CompileOptions{
		ScenarioID:                         res.Scenario.ID,
		Credentials:                        creds,
		DisableLocalRuleSetMaterialization: true,
		HostHasGlobalIPv6:                  &noV6,
	})
	if err != nil {
		t.Fatalf("Compile failed: %v", err)
	}
	if err := compiler.CheckSingBoxConfig(compiled.SingBoxJSON); err != nil {
		t.Fatalf("the imported scenario must pass the engine: %v", err)
	}
	sourceID := res.Source.ID

	// Still broken upstream: stays disabled and the warning is repeated.
	stillBad, stillBadCreds, warnings, err := RefreshWithWarnings(lib, creds, sourceID, []byte(engineRejectClashSub("xtls-rprx-vision-udp443")))
	if err != nil {
		t.Fatalf("refresh failed: %v", err)
	}
	if mustLine(t, stillBad, "VL 01").IsEnabled() || !containsWarning(warnings, rejectWarning) {
		t.Fatalf("expected VL 01 to stay disabled with a warning, warnings=%v", warnings)
	}

	// The provider fixes the node: the engine-imposed disable must not stick like a user choice.
	fixed, _, warnings, err := RefreshWithWarnings(stillBad, stillBadCreds, sourceID, []byte(engineRejectClashSub("xtls-rprx-vision")))
	if err != nil {
		t.Fatalf("refresh failed: %v", err)
	}
	if !mustLine(t, fixed, "VL 01").IsEnabled() {
		t.Fatalf("VL 01 must be enabled again once the engine accepts it")
	}
	if containsWarning(warnings, rejectWarning) {
		t.Fatalf("no rejection warning expected after the fix, got %v", warnings)
	}

	// A node the user disabled stays disabled even when its new definition is rejected by the engine.
	userDisabled := cloneLibForTest(t, fixed)
	setLineEnabled(t, userDisabled, "VL 01", false)
	again, _, _, err := RefreshWithWarnings(userDisabled, stillBadCreds, sourceID, []byte(engineRejectClashSub("xtls-rprx-vision")))
	if err != nil {
		t.Fatalf("refresh failed: %v", err)
	}
	if mustLine(t, again, "VL 01").IsEnabled() {
		t.Fatalf("a user-disabled node must stay disabled")
	}
}

// ---------------------------------------------------------------------------------------------
// A2: refresh appends newly appeared nodes to the subscription's own static groups
// ---------------------------------------------------------------------------------------------

const staticGroupSubV1 = `
proxies:
  - {name: "HK 01", type: ss, server: hk1.example.com, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "SG 01", type: trojan, server: sg1.example.com, port: 443, password: pw2}
proxy-groups:
  - {name: Proxy, type: select, proxies: [Auto, "HK 01", "SG 01"]}
  - {name: Auto, type: url-test, proxies: ["HK 01", "SG 01"], url: "http://www.gstatic.com/generate_204", interval: 300}
rules:
  - MATCH,Proxy
`

const staticGroupSubV2 = `
proxies:
  - {name: "HK 01", type: ss, server: hk1.example.com, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "SG 01", type: trojan, server: sg1.example.com, port: 443, password: pw2}
  - {name: "JP 01", type: ss, server: jp1.example.com, port: 8388, cipher: aes-256-gcm, password: pw3}
  - {name: "US 01", type: trojan, server: us1.example.com, port: 443, password: pw4}
proxy-groups:
  - {name: Proxy, type: select, proxies: [Auto, "HK 01", "SG 01", "JP 01", "US 01"]}
  - {name: Auto, type: url-test, proxies: ["HK 01", "SG 01", "JP 01"], url: "http://www.gstatic.com/generate_204", interval: 300}
  - {name: Streaming, type: select, proxies: ["US 01"]}
rules:
  - MATCH,Proxy
`

func TestRefreshAppendsNewNodesToExistingStaticGroups(t *testing.T) {
	lib, creds, res, _, err := ImportAndApply(nil, nil, []byte(staticGroupSubV1), ParseOptions{SourceName: "机场", SourceURL: "https://sub.example.com/static.yaml"})
	if err != nil {
		t.Fatalf("initial import failed: %v", err)
	}
	sourceID := res.Source.ID
	hk := mustLine(t, lib, "HK 01")

	// The user trims and re-arranges the subscription's own group.
	proxy := mustGroup(t, lib, "Proxy")
	if got := memberNames(lib, proxy); got != "Auto,HK 01,SG 01" {
		t.Fatalf("unexpected initial Proxy members: %s", got)
	}
	auto := mustGroup(t, lib, "Auto")
	proxy.Members = []string{hk.ID, auto.ID} // SG 01 removed, order changed
	proxy.Selected = hk.ID
	if err := lib.Validate(); err != nil {
		t.Fatalf("edited library invalid: %v", err)
	}

	updated, updatedCreds, report, err := RefreshWithNotes(lib, creds, sourceID, []byte(staticGroupSubV2))
	warnings := report.Notes
	if err != nil {
		t.Fatalf("RefreshWithWarnings failed: %v", err)
	}
	if err := updated.Validate(); err != nil {
		t.Fatalf("refreshed library invalid: %v", err)
	}

	gotProxy := mustGroup(t, updated, "Proxy")
	// Existing order kept, the member the user removed is not re-added, new nodes go to the end.
	if got := memberNames(updated, gotProxy); got != "HK 01,Auto,JP 01,US 01" {
		t.Errorf("Proxy members = %s, want HK 01,Auto,JP 01,US 01", got)
	}
	if gotProxy.Selected != hk.ID || gotProxy.Mode != model.GroupModeSelector {
		t.Errorf("Selected / Mode must be untouched, got selected=%q mode=%q", gotProxy.Selected, gotProxy.Mode)
	}
	gotAuto := mustGroup(t, updated, "Auto")
	if got := memberNames(updated, gotAuto); got != "HK 01,SG 01,JP 01" {
		t.Errorf("Auto members = %s, want HK 01,SG 01,JP 01", got)
	}
	if gotAuto.Mode != model.GroupModeURLTest {
		t.Errorf("Auto mode changed to %q", gotAuto.Mode)
	}
	// A group that only exists in the subscription is not created by a refresh.
	if hasGroup(updated, "Streaming") {
		t.Errorf("refresh must not add groups that are not in the library")
	}
	if len(updated.Groups) != len(lib.Groups) {
		t.Errorf("group count changed from %d to %d", len(lib.Groups), len(updated.Groups))
	}
	if !containsWarning(warnings, "线路组「Proxy」已加入 2 个新节点") || !containsWarning(warnings, "线路组「Auto」已加入 1 个新节点") {
		t.Errorf("expected group growth notes, got %v", warnings)
	}
	if containsWarning(report.Warnings, "已加入") {
		t.Errorf("group growth is a note, not a warning: %v", report.Warnings)
	}

	// JP 01 / US 01 are no longer new: a further refresh adds nothing, even after the user removed one.
	gotProxy.Members = []string{hk.ID, auto.ID, mustLine(t, updated, "US 01").ID}
	again, _, report, err := RefreshWithNotes(updated, updatedCreds, sourceID, []byte(staticGroupSubV2))
	warnings = report.Notes
	if err != nil {
		t.Fatalf("second refresh failed: %v", err)
	}
	if got := memberNames(again, mustGroup(t, again, "Proxy")); got != "HK 01,Auto,US 01" {
		t.Errorf("a node the user removed must not come back, Proxy members = %s", got)
	}
	if containsWarning(warnings, "已加入") {
		t.Errorf("no growth warning expected when nothing new appeared, got %v", warnings)
	}
}

func TestAppendNewLinesToExistingGroupsRules(t *testing.T) {
	lines := []model.Line{
		{ID: "old", Name: "Old", SourceID: "src", Type: model.LineTypeTrojan},
		{ID: "new-proxy", Name: "New Proxy", SourceID: "src", Type: model.LineTypeTrojan},
		{ID: "new-ts", Name: "New Tailscale", SourceID: "src", Type: model.LineTypeTailscale},
		{ID: "new-oc", Name: "New OpenConnect", SourceID: "src", Type: model.LineTypeOpenConnect},
	}
	lib := &model.Library{
		Lines: lines,
		Groups: []model.LineGroup{
			{ID: "sel", Name: "Selector", Mode: model.GroupModeSelector, Members: []string{"old"}, Selected: "old"},
			{ID: "auto", Name: "Auto", Mode: model.GroupModeURLTest, Members: []string{"old"}},
			{ID: "follow", Name: "Follow", Mode: model.GroupModeSelector, FollowSourceID: "src"},
		},
	}
	all := []string{"old", "new-proxy", "new-ts", "new-oc", "not-a-line"}
	parsed := []model.LineGroup{
		{ID: "sel", Members: all},
		{ID: "auto", Members: all},
		{ID: "follow", Members: all},
		{ID: "missing", Name: "Missing", Mode: model.GroupModeSelector, Members: all},
	}
	warnings := appendNewLinesToExistingGroups(lib, parsed, lines, map[string]bool{"old": true})

	if got := strings.Join(lib.Groups[0].Members, ","); got != "old,new-proxy,new-ts,new-oc" {
		t.Errorf("selector members = %s", got)
	}
	if lib.Groups[0].Selected != "old" {
		t.Errorf("selector selection changed to %q", lib.Groups[0].Selected)
	}
	// A urltest group never receives OpenConnect / Tailscale endpoints.
	if got := strings.Join(lib.Groups[1].Members, ","); got != "old,new-proxy" {
		t.Errorf("urltest members = %s", got)
	}
	// Groups that follow the source pick up new nodes by themselves.
	if len(lib.Groups[2].Members) != 0 {
		t.Errorf("follow-source group must be left alone, got %v", lib.Groups[2].Members)
	}
	if len(lib.Groups) != 3 {
		t.Errorf("no group may be created, got %d groups", len(lib.Groups))
	}
	want := []string{"线路组「Selector」已加入 3 个新节点", "线路组「Auto」已加入 1 个新节点"}
	if strings.Join(warnings, "|") != strings.Join(want, "|") {
		t.Errorf("warnings = %v, want %v", warnings, want)
	}
}

// ---------------------------------------------------------------------------------------------
// A3: importing a source that already exists only fills gaps
// ---------------------------------------------------------------------------------------------

const fillGapsSubV1 = `
proxies:
  - {name: "HK 01", type: ss, server: hk1.example.com, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "SG 01", type: trojan, server: sg1.example.com, port: 443, password: pw2}
proxy-groups:
  - {name: Proxy, type: select, proxies: ["HK 01", "SG 01"]}
  - {name: Media, type: select, proxies: ["SG 01"]}
rules:
  - DOMAIN-SUFFIX,netflix.com,Media
  - DOMAIN-SUFFIX,google.com,Proxy
  - MATCH,Proxy
`

const fillGapsSubV2 = `
proxies:
  - {name: "HK 01", type: ss, server: hk1-v2.example.com, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "SG 01", type: trojan, server: sg1.example.com, port: 443, password: pw2}
  - {name: "JP 01", type: ss, server: jp1.example.com, port: 8388, cipher: aes-256-gcm, password: pw3}
proxy-groups:
  - {name: Proxy, type: select, proxies: ["HK 01", "SG 01", "JP 01"]}
  - {name: Media, type: select, proxies: ["SG 01", "JP 01"]}
rules:
  - DOMAIN-SUFFIX,netflix.com,Media
  - DOMAIN-SUFFIX,google.com,Proxy
  - DOMAIN-SUFFIX,openai.com,HK 01
  - MATCH,Proxy
`

func TestImportAndApplyExistingSourceOnlyFillsGaps(t *testing.T) {
	const subURL = "https://sub.example.com/fill-gaps.yaml"
	const preservedNotice = "来源「机场」已存在：已更新节点，并保留你对该来源场景与线路组的修改"

	lib, creds, res, warnings, err := ImportAndApply(nil, nil, []byte(fillGapsSubV1), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("initial import failed: %v", err)
	}
	if containsWarning(warnings, "已存在") {
		t.Fatalf("a first import must not report preserved content, got %v", warnings)
	}
	if res.Scenario == nil || len(res.Scenario.Rules) != 2 {
		t.Fatalf("unexpected parsed scenario: %+v", res.Scenario)
	}
	scenarioID := res.Scenario.ID
	sourceID := res.Source.ID
	hk, sg := mustLine(t, lib, "HK 01"), mustLine(t, lib, "SG 01")

	sourceRuleSets := func(l *model.Library) []model.RuleSet {
		var out []model.RuleSet
		for _, rs := range l.RuleSets {
			if rs.SourceID == sourceID {
				out = append(out, rs)
			}
		}
		return out
	}
	scenarioOf := func(l *model.Library) *model.Scenario {
		for i := range l.Scenarios {
			if l.Scenarios[i].ID == scenarioID {
				return &l.Scenarios[i]
			}
		}
		return nil
	}

	// --- the user makes the imported scenario, groups and rule sets their own -------------------
	var googleRuleSetID string
	for i := range lib.RuleSets {
		if strings.Join(lib.RuleSets[i].DomainSuffixes, ",") == "google.com" {
			googleRuleSetID = lib.RuleSets[i].ID
			lib.RuleSets[i].DomainSuffixes = append(lib.RuleSets[i].DomainSuffixes, "youtube.com")
		}
	}
	if googleRuleSetID == "" {
		t.Fatalf("google rule set not found in %+v", lib.RuleSets)
	}
	sc := scenarioOf(lib)
	sc.Rules = []model.ScenarioRule{{RuleSetID: googleRuleSetID, LineID: sg.ID}} // netflix rule dropped, exit changed
	sc.FinalLineID = model.LineDirect
	proxy := mustGroup(t, lib, "Proxy")
	proxy.Members = []string{sg.ID, hk.ID}
	proxy.Selected = sg.ID
	var keptGroups []model.LineGroup
	for _, g := range lib.Groups {
		if g.Name != "Media" { // the user deleted this group
			keptGroups = append(keptGroups, g)
		}
	}
	lib.Groups = keptGroups
	if err := lib.Validate(); err != nil {
		t.Fatalf("edited library invalid: %v", err)
	}
	ruleSetsBefore, err := json.Marshal(sourceRuleSets(lib))
	if err != nil {
		t.Fatal(err)
	}
	scenarioBefore, err := json.Marshal(scenarioOf(lib))
	if err != nil {
		t.Fatal(err)
	}

	// --- the same subscription is imported again ------------------------------------------------
	lib2, creds2, res2, report, err := ImportAndApplyWithNotes(lib, creds, []byte(fillGapsSubV2), ParseOptions{SourceURL: subURL})
	if err != nil {
		t.Fatalf("re-import failed: %v", err)
	}
	warnings = report.Notes
	if containsWarning(report.Warnings, "已存在") || containsWarning(report.Warnings, "已加入") {
		t.Errorf("notes must not be reported as warnings: %v", report.Warnings)
	}
	if err := lib2.Validate(); err != nil {
		t.Fatalf("re-imported library invalid: %v", err)
	}
	if res2.Source.ID != sourceID {
		t.Fatalf("expected the existing source to be reused, got %q", res2.Source.ID)
	}
	if len(warnings) == 0 || warnings[0] != preservedNotice {
		t.Fatalf("expected the preserved-content notice first, got %v", warnings)
	}

	// Lines are replaced as usual.
	if got := mustLine(t, lib2, "HK 01").Server; got != "hk1-v2.example.com" {
		t.Errorf("HK 01 server = %q, want the updated one", got)
	}
	jp := mustLine(t, lib2, "JP 01")
	if creds2[jp.CredentialRef] != "pw3" {
		t.Errorf("credential of the new node missing")
	}

	// An existing group keeps the user's arrangement and only gains the new node.
	gotProxy := mustGroup(t, lib2, "Proxy")
	if got := memberNames(lib2, gotProxy); got != "SG 01,HK 01,JP 01" {
		t.Errorf("Proxy members = %s, want SG 01,HK 01,JP 01", got)
	}
	if gotProxy.Selected != sg.ID {
		t.Errorf("Proxy selection changed to %q", gotProxy.Selected)
	}
	if !containsWarning(warnings, "线路组「Proxy」已加入 1 个新节点") {
		t.Errorf("expected a growth warning for Proxy, got %v", warnings)
	}
	// A group that is missing from the library is added.
	if got := memberNames(lib2, mustGroup(t, lib2, "Media")); got != "SG 01,JP 01" {
		t.Errorf("Media members = %s, want SG 01,JP 01", got)
	}

	// The scenario and every rule set of the source are exactly as the user left them.
	if scenarioAfter, _ := json.Marshal(scenarioOf(lib2)); string(scenarioAfter) != string(scenarioBefore) {
		t.Errorf("scenario was modified:\n before %s\n after  %s", scenarioBefore, scenarioAfter)
	}
	if ruleSetsAfter, _ := json.Marshal(sourceRuleSets(lib2)); string(ruleSetsAfter) != string(ruleSetsBefore) {
		t.Errorf("rule sets were modified:\n before %s\n after  %s", ruleSetsBefore, ruleSetsAfter)
	}
	if len(lib2.Scenarios) != len(lib.Scenarios) {
		t.Errorf("scenario count changed from %d to %d", len(lib.Scenarios), len(lib2.Scenarios))
	}

	// --- the user deleted the generated scenario: a re-import neither rebuilds it nor touches the
	// source's rule sets, which the user's own scenarios may be using ----------------------------
	lib3 := cloneLibForTest(t, lib2)
	var keptScenarios []model.Scenario
	for _, s := range lib3.Scenarios {
		if s.ID != scenarioID {
			keptScenarios = append(keptScenarios, s)
		}
	}
	keptScenarios = append(keptScenarios, model.Scenario{
		ID:          "mine",
		Name:        "我的场景",
		Rules:       []model.ScenarioRule{{RuleSetID: googleRuleSetID, LineID: sg.ID}},
		FinalLineID: model.LineDirect,
	})
	lib3.Scenarios = keptScenarios
	lib3.Settings.ActiveScenarioID = "mine"
	if err := lib3.Validate(); err != nil {
		t.Fatalf("library without the generated scenario invalid: %v", err)
	}
	ruleSetsBefore, err = json.Marshal(sourceRuleSets(lib3))
	if err != nil {
		t.Fatal(err)
	}
	lib4, _, res4, report4, err := ImportAndApplyWithNotes(lib3, creds2, []byte(fillGapsSubV2), ParseOptions{SourceURL: subURL})
	warnings = append(slices.Clone(report4.Notes), report4.Warnings...)
	if err != nil {
		t.Fatalf("re-import after deleting the scenario failed: %v", err)
	}
	if got := scenarioOf(lib4); got != nil {
		t.Fatalf("a generated scenario the user deleted must not be rebuilt, got %+v", got)
	}
	if len(lib4.Scenarios) != len(lib3.Scenarios) {
		t.Errorf("scenario count changed from %d to %d", len(lib3.Scenarios), len(lib4.Scenarios))
	}
	if lib4.Settings.ActiveScenarioID != "mine" {
		t.Errorf("active scenario changed to %q", lib4.Settings.ActiveScenarioID)
	}
	if ruleSetsAfter, _ := json.Marshal(sourceRuleSets(lib4)); string(ruleSetsAfter) != string(ruleSetsBefore) {
		t.Errorf("rule sets must stay exactly as they were:\n before %s\n after  %s", ruleSetsBefore, ruleSetsAfter)
	}
	var mine *model.Scenario
	for i := range lib4.Scenarios {
		if lib4.Scenarios[i].ID == "mine" {
			mine = &lib4.Scenarios[i]
		}
	}
	if mine == nil || len(mine.Rules) != 1 || mine.Rules[0].RuleSetID != googleRuleSetID {
		t.Errorf("the user's scenario must keep its rule on the source's rule set, got %+v", mine)
	}
	const deletedNotice = "来源「机场」自带的场景已被删除，本次未重建；如需恢复请删除来源后重新导入"
	if !containsWarning(warnings, deletedNotice) {
		t.Errorf("expected the not-rebuilt notice, got %v", warnings)
	}
	if containsWarning(warnings, "已清理对应规则") {
		t.Errorf("no rule of another scenario may be cleaned up, got %v", warnings)
	}
	if res4.Scenario == nil || res4.Scenario.ID != scenarioID {
		t.Errorf("the parse result still describes the subscription's scenario, got %+v", res4.Scenario)
	}
	// Groups are still the user's, and lines are updated as usual.
	if got := mustGroup(t, lib4, "Proxy").Selected; got != sg.ID {
		t.Errorf("Proxy selection changed to %q", got)
	}
	if len(warnings) == 0 || warnings[0] != preservedNotice {
		t.Errorf("groups were preserved, so the notice is still expected first, got %v", warnings)
	}

	// --- ApplyToLibraryWithWarnings keeps its documented "replace" semantics ---------------------
	parsed, err := Parse([]byte(fillGapsSubV2), ParseOptions{SourceID: sourceID, SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	replaced, _, warnings, err := ApplyToLibraryWithWarnings(lib, creds, parsed)
	if err != nil {
		t.Fatalf("ApplyToLibraryWithWarnings failed: %v", err)
	}
	if got := scenarioOf(replaced); got == nil || len(got.Rules) != 3 {
		t.Errorf("ApplyToLibraryWithWarnings must overwrite the generated scenario, got %+v", got)
	}
	if containsWarning(warnings, "已存在") {
		t.Errorf("no preserved-content notice expected from ApplyToLibraryWithWarnings, got %v", warnings)
	}
}

// A lines-only re-import still lets the subscription's own static groups pick up new nodes.
func TestImportAndApplyLinesOnlyReimportGrowsStaticGroups(t *testing.T) {
	const subURL = "https://sub.example.com/lines-only.yaml"
	lib, creds, _, _, err := ImportAndApply(nil, nil, []byte(staticGroupSubV1), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("initial import failed: %v", err)
	}
	rulesBefore := len(lib.RuleSets)
	lib2, _, _, report, err := ImportAndApplyWithNotes(lib, creds, []byte(staticGroupSubV2), ParseOptions{SourceURL: subURL, LinesOnly: true})
	warnings := report.Notes
	if err != nil {
		t.Fatalf("lines-only re-import failed: %v", err)
	}
	if got := memberNames(lib2, mustGroup(t, lib2, "Proxy")); got != "Auto,HK 01,SG 01,JP 01,US 01" {
		t.Errorf("Proxy members = %s", got)
	}
	if !containsWarning(warnings, "线路组「Proxy」已加入 2 个新节点") {
		t.Errorf("expected a growth warning, got %v", warnings)
	}
	if len(lib2.RuleSets) != rulesBefore || len(lib2.Scenarios) != len(lib.Scenarios) {
		t.Errorf("a lines-only re-import must not touch rule sets or scenarios")
	}
}

// ---------------------------------------------------------------------------------------------
// A4: Surge udp-relay is not UDP-over-TCP
// ---------------------------------------------------------------------------------------------

func TestSurgeUDPRelayIsNotUDPOverTCP(t *testing.T) {
	surgeConf := `
[Proxy]
SS-Default = ss, a.example.com, 8388, encrypt-method=aes-256-gcm, password=p1
SS-UDP = ss, b.example.com, 8388, encrypt-method=aes-256-gcm, password=p2, udp-relay=true
SS-NoUDP = ss, c.example.com, 8388, encrypt-method=aes-256-gcm, password=p3, udp-relay=false

[Proxy Group]
Proxy = select, SS-Default, SS-UDP, SS-NoUDP

[Rule]
FINAL,Proxy
`
	res, err := Parse([]byte(surgeConf), ParseOptions{SourceID: "surge-udp", SourceName: "Surge"})
	if err != nil {
		t.Fatalf("Parse Surge failed: %v", err)
	}
	wantNetwork := map[string]string{"SS-Default": "", "SS-UDP": "", "SS-NoUDP": "tcp"}
	if len(res.Lines) != len(wantNetwork) {
		t.Fatalf("expected %d lines, got %d", len(wantNetwork), len(res.Lines))
	}
	for _, ln := range res.Lines {
		if ln.UDPOverTCP {
			t.Errorf("%s: udp-relay must never enable UDP-over-TCP", ln.Name)
		}
		if ln.Network != wantNetwork[ln.Name] {
			t.Errorf("%s: Network = %q, want %q", ln.Name, ln.Network, wantNetwork[ln.Name])
		}
	}

	// End to end: only the explicit udp-relay=false node is restricted to TCP, and nothing uses UoT.
	lib, creds, err := ApplyToLibrary(nil, nil, res)
	if err != nil {
		t.Fatalf("ApplyToLibrary failed: %v", err)
	}
	noV6 := false
	compiled, err := compiler.Compile(lib, compiler.CompileOptions{
		ScenarioID:                         res.Scenario.ID,
		Credentials:                        creds,
		DisableLocalRuleSetMaterialization: true,
		HostHasGlobalIPv6:                  &noV6,
	})
	if err != nil {
		t.Fatalf("Compile failed: %v", err)
	}
	var cfg struct {
		Outbounds []map[string]any `json:"outbounds"`
	}
	if err := json.Unmarshal(compiled.SingBoxJSON, &cfg); err != nil {
		t.Fatalf("decode compiled config: %v", err)
	}
	seen := 0
	for _, ob := range cfg.Outbounds {
		if ob["type"] != "shadowsocks" {
			continue
		}
		seen++
		if _, hasUoT := ob["udp_over_tcp"]; hasUoT {
			t.Errorf("outbound %v must not enable udp_over_tcp", ob["tag"])
		}
		wantTCPOnly := ob["server"] == "c.example.com"
		if gotTCPOnly := ob["network"] == "tcp"; gotTCPOnly != wantTCPOnly {
			t.Errorf("outbound %v: network=%v, tcp-only expected=%v", ob["tag"], ob["network"], wantTCPOnly)
		}
	}
	if seen != 3 {
		t.Fatalf("expected 3 shadowsocks outbounds, got %d", seen)
	}
}

// ---------------------------------------------------------------------------------------------
// A5: nodes with a transport XDial cannot express are skipped instead of imported as plain TCP
// ---------------------------------------------------------------------------------------------

func TestURIUnsupportedTransportIsSkipped(t *testing.T) {
	vmessJSON := func(name, netType string) string {
		raw, _ := json.Marshal(map[string]any{
			"v": "2", "ps": name, "add": "vm.example.com", "port": "443", "id": engineTestUUID,
			"aid": "0", "net": netType, "type": "none", "tls": "tls",
		})
		return "vmess://" + base64.StdEncoding.EncodeToString(raw)
	}
	content := strings.Join([]string{
		"vless://" + engineTestUUID + "@a.example.com:443?security=tls&type=xhttp&path=%2Fx#VLESS%20XHTTP",
		"trojan://pw@b.example.com:443?type=kcp#Trojan%20KCP",
		"vmess://" + engineTestUUID + "@c.example.com:443?type=splithttp#VMess%20SplitHTTP",
		vmessJSON("VMess JSON KCP", "kcp"),
		// Plain TCP spellings and supported transports are still imported.
		"vless://" + engineTestUUID + "@d.example.com:443?security=tls&type=tcp#VLESS%20TCP",
		"vless://" + engineTestUUID + "@e.example.com:443?security=tls&type=raw#VLESS%20RAW",
		"vless://" + engineTestUUID + "@f.example.com:443?security=tls#VLESS%20Default",
		"trojan://pw@g.example.com:443?type=ws&path=%2Fws&host=cdn.example.com#Trojan%20WS",
		"vless://" + engineTestUUID + "@h.example.com:443?security=tls&type=grpc&serviceName=svc#VLESS%20gRPC",
		vmessJSON("VMess JSON TCP", "tcp"),
		vmessJSON("VMess JSON WS", "ws"),
	}, "\n")

	res, err := Parse([]byte(content), ParseOptions{SourceID: "uri-transport", SourceName: "URI"})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	gotTransport := map[string]string{}
	for _, ln := range res.Lines {
		if ln.Transport == nil {
			gotTransport[ln.Name] = ""
		} else {
			gotTransport[ln.Name] = ln.Transport.Type
		}
	}
	wantTransport := map[string]string{
		"VLESS TCP": "", "VLESS RAW": "", "VLESS Default": "", "Trojan WS": "ws", "VLESS gRPC": "grpc",
		"VMess JSON TCP": "", "VMess JSON WS": "ws",
	}
	if len(gotTransport) != len(wantTransport) {
		t.Fatalf("imported lines = %v, want %v", gotTransport, wantTransport)
	}
	for name, want := range wantTransport {
		got, ok := gotTransport[name]
		if !ok || got != want {
			t.Errorf("line %q: transport=%q present=%v, want %q", name, got, ok, want)
		}
	}
	for _, want := range []string{
		"已跳过节点「VLESS XHTTP」：不支持的传输方式 xhttp",
		"已跳过节点「Trojan KCP」：不支持的传输方式 kcp",
		"已跳过节点「VMess SplitHTTP」：不支持的传输方式 splithttp",
		"已跳过节点「VMess JSON KCP」：不支持的传输方式 kcp",
	} {
		found := false
		for _, w := range res.Source.ImportWarnings {
			if w == want {
				found = true
			}
		}
		if !found {
			t.Errorf("missing warning %q in %v", want, res.Source.ImportWarnings)
		}
	}
	// No credential is left behind for a skipped node.
	if len(res.Credentials) != len(res.Lines) {
		t.Errorf("expected one credential per imported line, got %d credentials for %d lines", len(res.Credentials), len(res.Lines))
	}
}

func TestClashUnsupportedTransportIsSkipped(t *testing.T) {
	clashYAML := `
proxies:
  - {name: "VLESS XHTTP", type: vless, server: a.example.com, port: 443, uuid: ` + engineTestUUID + `, tls: true, network: xhttp}
  - {name: "VMess KCP", type: vmess, server: b.example.com, port: 443, uuid: ` + engineTestUUID + `, alterId: 0, cipher: auto, network: kcp}
  - {name: "Trojan SplitHTTP", type: trojan, server: c.example.com, port: 443, password: pw, network: splithttp}
  - {name: "VLESS TCP", type: vless, server: d.example.com, port: 443, uuid: ` + engineTestUUID + `, tls: true, network: tcp}
  - {name: "VMess Default", type: vmess, server: e.example.com, port: 443, uuid: ` + engineTestUUID + `, alterId: 0, cipher: auto}
  - {name: "Trojan WS", type: trojan, server: f.example.com, port: 443, password: pw, network: ws, ws-opts: {path: /ws}}
proxy-groups:
  - {name: Proxy, type: select, proxies: ["VLESS XHTTP", "VMess KCP", "Trojan SplitHTTP", "VLESS TCP", "VMess Default", "Trojan WS"]}
rules:
  - MATCH,Proxy
`
	res, err := Parse([]byte(clashYAML), ParseOptions{SourceID: "clash-transport", SourceName: "Clash"})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	var names []string
	for _, ln := range res.Lines {
		names = append(names, ln.Name)
		wantType := ""
		if ln.Name == "Trojan WS" {
			wantType = "ws"
		}
		gotType := ""
		if ln.Transport != nil {
			gotType = ln.Transport.Type
		}
		if gotType != wantType {
			t.Errorf("line %q: transport=%q, want %q", ln.Name, gotType, wantType)
		}
	}
	if got := strings.Join(names, ","); got != "VLESS TCP,VMess Default,Trojan WS" {
		t.Fatalf("imported lines = %s, want VLESS TCP,VMess Default,Trojan WS", got)
	}
	for _, want := range []string{
		"已跳过节点「VLESS XHTTP」：不支持的传输方式 xhttp",
		"已跳过节点「VMess KCP」：不支持的传输方式 kcp",
		"已跳过节点「Trojan SplitHTTP」：不支持的传输方式 splithttp",
	} {
		if !containsWarning(res.Source.ImportWarnings, want) {
			t.Errorf("missing warning %q in %v", want, res.Source.ImportWarnings)
		}
	}
	if len(res.Credentials) != len(res.Lines) {
		t.Errorf("expected one credential per imported line, got %d credentials for %d lines", len(res.Credentials), len(res.Lines))
	}
	// The skipped nodes are not members of the generated group and the result still applies cleanly.
	lib, _, err := ApplyToLibrary(nil, nil, res)
	if err != nil {
		t.Fatalf("ApplyToLibrary failed: %v", err)
	}
	if got := memberNames(lib, mustGroup(t, lib, "Proxy")); got != "VLESS TCP,VMess Default,Trojan WS" {
		t.Errorf("Proxy members = %s", got)
	}
}

// ---------------------------------------------------------------------------------------------
// A6: one headline warning for rule-providers that cannot be imported
// ---------------------------------------------------------------------------------------------

func TestClashUnsupportedRuleProvidersGetHeadlineWarning(t *testing.T) {
	clashYAML := `
proxies:
  - {name: "剩余流量：10 GB", type: ss, server: 127.0.0.1, port: 80, cipher: aes-256-gcm, password: fake}
  - {name: "HK 01", type: ss, server: hk1.example.com, port: 8388, cipher: aes-256-gcm, password: pw1}
proxy-groups:
  - {name: Proxy, type: select, proxies: ["HK 01"]}
rule-providers:
  ads: {type: http, behavior: domain, format: mrs, url: "https://rules.example.com/ads.mrs"}
  streaming: {type: http, behavior: classical, format: yaml, url: "https://rules.example.com/streaming.yaml"}
  cn: {type: http, behavior: ipcidr, format: text, url: "https://rules.example.com/cn.txt"}
  ai: {type: http, behavior: domain, url: "https://rules.example.com/ai.srs"}
  unused: {type: http, behavior: domain, format: mrs, url: "https://rules.example.com/unused.mrs"}
rules:
  - RULE-SET,ads,REJECT
  - RULE-SET,streaming,Proxy
  - RULE-SET,streaming,Proxy
  - RULE-SET,cn,DIRECT
  - RULE-SET,ai,Proxy
  - MATCH,Proxy
`
	const headline = "订阅中有 3 个规则集格式不受支持（mrs/yaml/text），对应分流规则未导入，流量会落到兜底出口"

	res, err := Parse([]byte(clashYAML), ParseOptions{SourceID: "clash-providers", SourceName: "Clash"})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	warnings := res.Source.ImportWarnings
	if len(warnings) == 0 || warnings[0] != headline {
		t.Fatalf("expected the headline warning first, got %v", warnings)
	}
	// The per-provider details are still there, after the headline.
	for _, provider := range []string{"rule-provider「ads」", "rule-provider「streaming」", "rule-provider「cn」"} {
		if !containsWarning(warnings[1:], provider) {
			t.Errorf("missing detail warning for %s in %v", provider, warnings)
		}
	}
	if !containsWarning(warnings, "rule-provider「ads」是 mrs 格式，只支持 .srs 和 .json 规则集，已忽略（https://rules.example.com/ads.mrs）") || containsWarning(warnings, "sing-box") {
		t.Errorf("the detail warnings say what is supported, in the user's words: %v", warnings)
	}
	// The remaining-traffic entry is not a warning: it is the subscription's own information.
	if containsWarning(warnings, "已过滤订阅提示项") || !slices.Contains(res.Notes(), "已过滤订阅提示项：剩余流量 10 GB") {
		t.Errorf("the information entry must be a note, got warnings %v, notes %v", warnings, res.Notes())
	}
	// The supported provider is imported and is not counted.
	if len(res.RuleSets) != 1 || res.RuleSets[0].URL != "https://rules.example.com/ai.srs" {
		t.Fatalf("expected only the .srs provider to be imported, got %+v", res.RuleSets)
	}

	_, _, _, applied, err := ImportAndApply(nil, nil, []byte(clashYAML), ParseOptions{SourceName: "Clash"})
	if err != nil {
		t.Fatalf("ImportAndApply failed: %v", err)
	}
	if len(applied) == 0 || applied[0] != headline {
		t.Fatalf("expected the headline first in the import warnings, got %v", applied)
	}

	// No unsupported provider, no headline.
	clean, err := Parse([]byte(staticGroupSubV1), ParseOptions{SourceID: "clean", SourceName: "Clean"})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	if containsWarning(clean.Source.ImportWarnings, "规则集格式不受支持") {
		t.Errorf("unexpected headline: %v", clean.Source.ImportWarnings)
	}
}

// ---------------------------------------------------------------------------------------------
// A9: a subscription link pasted as "nodes" is reported instead of imported as an HTTP proxy
// ---------------------------------------------------------------------------------------------

func TestSingleSubscriptionLinkIsNotImportedAsNode(t *testing.T) {
	const wantErr = "这看起来是订阅链接而不是节点：请改用「订阅链接」方式导入"
	for _, link := range []string{
		"https://sub.example.com/api/v1/client/subscribe?token=abcdef",
		"http://sub.example.com/link/abcdef",
		"https://sub.example.com/?token=abcdef",
		"  https://sub.example.com:8443/s/abcdef  \n",
		"# my subscription\nhttps://sub.example.com/s/abcdef\n",
	} {
		_, err := Parse([]byte(link), ParseOptions{SourceID: "pasted", SourceName: "Pasted"})
		if err == nil || !strings.Contains(err.Error(), wantErr) {
			t.Errorf("Parse(%q) error = %v, want %q", link, err, wantErr)
		}
		// The same content is rejected when it arrives base64 encoded.
		encoded := base64.StdEncoding.EncodeToString([]byte(strings.TrimSpace(link)))
		if strings.HasPrefix(strings.TrimSpace(link), "#") {
			continue
		}
		if _, err := Parse([]byte(encoded), ParseOptions{SourceID: "pasted", SourceName: "Pasted"}); err == nil || !strings.Contains(err.Error(), wantErr) {
			t.Errorf("Parse(base64 %q) error = %v, want %q", link, err, wantErr)
		}
	}

	// Real HTTP proxy nodes are still nodes.
	for link, wantServer := range map[string]string{
		"http://user:pass@proxy.example.com:8080":      "proxy.example.com",
		"https://user:pass@proxy.example.com:8443/pac": "proxy.example.com",
		"https://proxy.example.com:8443":               "proxy.example.com",
		"http://proxy.example.com:3128/":               "proxy.example.com",
	} {
		res, err := Parse([]byte(link), ParseOptions{SourceID: "http-node", SourceName: "HTTP"})
		if err != nil {
			t.Errorf("Parse(%q) failed: %v", link, err)
			continue
		}
		if len(res.Lines) != 1 || res.Lines[0].Type != model.LineTypeHTTP || res.Lines[0].Server != wantServer {
			t.Errorf("Parse(%q) lines = %+v, want one HTTP proxy on %s", link, res.Lines, wantServer)
		}
	}

	// The rule only applies to a lone link: inside a node list an http(s) URL is still a node.
	list := "trojan://pw@a.example.com:443#A\nhttps://sub.example.com/s/abcdef\n"
	res, err := Parse([]byte(list), ParseOptions{SourceID: "list", SourceName: "List"})
	if err != nil {
		t.Fatalf("Parse(list) failed: %v", err)
	}
	if len(res.Lines) != 2 {
		t.Errorf("expected both entries of the list to be imported, got %+v", res.Lines)
	}
}
