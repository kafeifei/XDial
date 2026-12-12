package subscription

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/model"
)

// compileEveryScenario does what the host does before connecting, for every scenario of lib.
func compileEveryScenario(t *testing.T, lib *model.Library, creds model.Credentials) {
	t.Helper()
	noV6 := false
	for _, sc := range lib.Scenarios {
		res, err := compiler.Compile(lib, compiler.CompileOptions{ScenarioID: sc.ID, Credentials: creds, HostHasGlobalIPv6: &noV6})
		if err != nil {
			t.Fatalf("scenario %q does not compile: %v", sc.Name, err)
		}
		if err := compiler.CheckCompiledConfigIsolated(res); err != nil {
			t.Fatalf("scenario %q is refused by the engine: %v", sc.Name, err)
		}
	}
}

func warningIndex(warnings []string, substr string) int {
	for i, w := range warnings {
		if strings.Contains(w, substr) {
			return i
		}
	}
	return -1
}

func detourOf(ln model.Line) string {
	d, _ := ln.Extra["detour"].(string)
	return d
}

// ---------------------------------------------------------------------------------------------
// A generated scenario the user deleted stays deleted, and the source's rule sets are never
// wiped and rebuilt underneath the scenarios that use them.
// ---------------------------------------------------------------------------------------------

const deletedScenarioSubV1 = `
proxies:
  - {name: A, type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw}
  - {name: B, type: ss, server: 1.1.1.2, port: 8388, cipher: aes-256-gcm, password: pw}
proxy-groups:
  - {name: PROXY, type: select, proxies: [A, B]}
rules:
  - DOMAIN-SUFFIX,google.com,PROXY
  - DOMAIN-SUFFIX,baidu.com,DIRECT
  - MATCH,PROXY
`

// The new first rule shifts every generated rule-set ID, which is what used to orphan the user's rules.
const deletedScenarioSubV2 = `
proxies:
  - {name: A, type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw}
  - {name: B, type: ss, server: 1.1.1.2, port: 8388, cipher: aes-256-gcm, password: pw}
proxy-groups:
  - {name: PROXY, type: select, proxies: [A, B]}
rules:
  - DOMAIN-SUFFIX,apple.com,DIRECT
  - DOMAIN-SUFFIX,google.com,PROXY
  - DOMAIN-SUFFIX,baidu.com,DIRECT
  - MATCH,PROXY
`

func TestReimportDoesNotRebuildDeletedScenarioOrItsRuleSets(t *testing.T) {
	const subURL = "https://sub.example.com/deleted-scenario.yaml"
	lib, creds, res, _, err := ImportAndApply(nil, nil, []byte(deletedScenarioSubV1), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("initial import failed: %v", err)
	}
	generatedID := res.Scenario.ID
	if len(lib.RuleSets) != 2 {
		t.Fatalf("expected 2 generated rule sets, got %+v", lib.RuleSets)
	}

	// The user builds a scenario of their own on the source's rule sets and deletes the generated one.
	mine := model.Scenario{ID: "mine", Name: "我的场景", FinalLineID: model.LineDirect}
	for _, rs := range lib.RuleSets {
		mine.Rules = append(mine.Rules, model.ScenarioRule{RuleSetID: rs.ID, LineID: mustGroup(t, lib, "PROXY").ID})
	}
	var kept []model.Scenario
	for _, sc := range lib.Scenarios {
		if sc.ID != generatedID {
			kept = append(kept, sc)
		}
	}
	lib.Scenarios = append(kept, mine)
	lib.Settings.ActiveScenarioID = "mine"
	if err := lib.Validate(); err != nil {
		t.Fatalf("edited library invalid: %v", err)
	}
	ruleSetsBefore, _ := json.Marshal(lib.RuleSets)

	check := func(label string, out *model.Library, warnings []string) {
		t.Helper()
		for _, sc := range out.Scenarios {
			if sc.ID == generatedID {
				t.Errorf("%s: the deleted scenario was rebuilt", label)
			}
			if sc.ID == "mine" && len(sc.Rules) != 2 {
				t.Errorf("%s: the user's scenario lost rules: %+v", label, sc.Rules)
			}
		}
		if after, _ := json.Marshal(out.RuleSets); string(after) != string(ruleSetsBefore) {
			t.Errorf("%s: rule sets changed:\n before %s\n after  %s", label, ruleSetsBefore, after)
		}
		if containsWarning(warnings, "已清理对应规则") {
			t.Errorf("%s: a rule of the user's scenario was cleaned up: %v", label, warnings)
		}
	}

	out, _, _, report, err := ImportAndApplyWithNotes(lib, creds, []byte(deletedScenarioSubV2), ParseOptions{SourceURL: subURL})
	if err != nil {
		t.Fatalf("re-import failed: %v", err)
	}
	check("re-import", out, report.Warnings)
	if !containsWarning(report.Notes, "来源「机场」自带的场景已被删除，本次未重建；如需恢复请删除来源后重新导入") {
		t.Errorf("expected the not-rebuilt notice, got %v", report.Notes)
	}
	var warnings []string

	// A lines-only re-import and a refresh never touch scenarios or rule sets either.
	out, _, _, warnings, err = ImportAndApply(lib, creds, []byte(deletedScenarioSubV2), ParseOptions{SourceURL: subURL, LinesOnly: true})
	if err != nil {
		t.Fatalf("lines-only re-import failed: %v", err)
	}
	check("lines-only re-import", out, warnings)
	out, _, warnings, err = RefreshWithWarnings(lib, creds, res.Source.ID, []byte(deletedScenarioSubV2))
	if err != nil {
		t.Fatalf("refresh failed: %v", err)
	}
	check("refresh", out, warnings)
}

// ApplyToLibraryWithWarnings overwrites what the source generated, but a rule set another scenario
// still uses survives even when the subscription no longer produces it, and a lines-only result
// leaves rule sets and scenarios alone.
func TestOverwriteKeepsRuleSetsOtherScenariosUse(t *testing.T) {
	const subURL = "https://sub.example.com/overwrite.yaml"
	lib, creds, res, _, err := ImportAndApply(nil, nil, []byte(deletedScenarioSubV1), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("initial import failed: %v", err)
	}
	sourceID := res.Source.ID
	var googleID, baiduID string
	for _, rs := range lib.RuleSets {
		switch strings.Join(rs.DomainSuffixes, ",") {
		case "google.com":
			googleID = rs.ID
		case "baidu.com":
			baiduID = rs.ID
		}
	}
	if googleID == "" || baiduID == "" {
		t.Fatalf("generated rule sets not found: %+v", lib.RuleSets)
	}
	lib.Scenarios = append(lib.Scenarios, model.Scenario{
		ID:          "mine",
		Name:        "我的场景",
		Rules:       []model.ScenarioRule{{RuleSetID: googleID, LineID: mustGroup(t, lib, "PROXY").ID}},
		FinalLineID: model.LineDirect,
	})
	if err := lib.Validate(); err != nil {
		t.Fatalf("edited library invalid: %v", err)
	}

	parsed, err := Parse([]byte(deletedScenarioSubV2), ParseOptions{SourceID: sourceID, SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	out, _, warnings, err := ApplyToLibraryWithWarnings(lib, creds, parsed)
	if err != nil {
		t.Fatalf("overwrite failed: %v", err)
	}
	ruleSetByID := map[string]model.RuleSet{}
	for _, rs := range out.RuleSets {
		ruleSetByID[rs.ID] = rs
	}
	if _, ok := ruleSetByID[googleID]; !ok {
		t.Errorf("the rule set the user's scenario uses was dropped; rule sets: %+v", out.RuleSets)
	}
	// The old baidu rule set is used by nobody but the generated scenario, which is replaced: unless
	// the new parse happens to reuse its ID it is gone.
	reused := false
	for _, rs := range parsed.RuleSets {
		if rs.ID == baiduID {
			reused = true
		}
	}
	if _, ok := ruleSetByID[baiduID]; ok && !reused {
		t.Errorf("a rule set nobody uses any more must be dropped: %+v", ruleSetByID[baiduID])
	}
	for _, sc := range out.Scenarios {
		switch sc.ID {
		case "mine":
			if len(sc.Rules) != 1 || sc.Rules[0].RuleSetID != googleID {
				t.Errorf("the user's scenario lost its rule: %+v", sc.Rules)
			}
		case res.Scenario.ID:
			if len(sc.Rules) != len(parsed.Scenario.Rules) {
				t.Errorf("the generated scenario must be overwritten, got %+v", sc.Rules)
			}
		}
	}
	if containsWarning(warnings, "已清理对应规则") {
		t.Errorf("no rule of another scenario may be cleaned up, got %v", warnings)
	}
	compileEveryScenario(t, out, creds)

	linesOnly, err := Parse([]byte(deletedScenarioSubV2), ParseOptions{SourceID: sourceID, SourceName: "机场", SourceURL: subURL, LinesOnly: true})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	out, _, _, err = ApplyToLibraryWithWarnings(lib, creds, linesOnly)
	if err != nil {
		t.Fatalf("lines-only overwrite failed: %v", err)
	}
	if len(out.RuleSets) != len(lib.RuleSets) || len(out.Scenarios) != len(lib.Scenarios) {
		t.Errorf("a lines-only result must leave rule sets and scenarios alone, got %d rule sets / %d scenarios", len(out.RuleSets), len(out.Scenarios))
	}
}

// ---------------------------------------------------------------------------------------------
// Source IDs longer than 48 characters
// ---------------------------------------------------------------------------------------------

func TestLongSourceIDIsNeverTruncated(t *testing.T) {
	// Two IDs that only differ after the 48th character (and after every generated-ID prefix).
	const prefix = "legacy-subscription-of-a-very-long-profile-name-0123456789"
	idA, idB := prefix+"-alpha", prefix+"-bravo"
	if len(idA) <= 48 {
		t.Fatalf("test ID is not long enough: %d", len(idA))
	}

	// A new source keeps the ID it was given.
	parsedA, err := Parse([]byte(deletedScenarioSubV1), ParseOptions{SourceID: idA, SourceName: "甲"})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	if parsedA.Source.ID != idA {
		t.Fatalf("source ID = %q, want %q", parsedA.Source.ID, idA)
	}
	lib, creds, _, err := ApplyToLibraryWithWarnings(nil, nil, parsedA)
	if err != nil {
		t.Fatalf("import of A failed: %v", err)
	}
	parsedB, err := Parse([]byte(deletedScenarioSubV1), ParseOptions{SourceID: idB, SourceName: "乙"})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	lib, creds, _, err = ApplyToLibraryWithWarnings(lib, creds, parsedB)
	if err != nil {
		t.Fatalf("import of B next to A failed (generated IDs collide?): %v", err)
	}
	if parsedA.Scenario.ID == parsedB.Scenario.ID {
		t.Fatalf("both sources generated the scenario ID %q", parsedA.Scenario.ID)
	}
	countLines := func(l *model.Library, sourceID string) int {
		n := 0
		for _, ln := range l.Lines {
			if ln.SourceID == sourceID {
				n++
			}
		}
		return n
	}
	if countLines(lib, idA) != 2 || countLines(lib, idB) != 2 {
		t.Fatalf("lines per source: A=%d B=%d, want 2 and 2", countLines(lib, idA), countLines(lib, idB))
	}
	idsBefore := map[string]bool{}
	for _, ln := range lib.Lines {
		idsBefore[ln.ID] = true
	}

	// Refreshing A updates A's lines under the very same source ID and leaves B alone.
	const refreshed = `
proxies:
  - {name: A, type: ss, server: 9.9.9.9, port: 8388, cipher: aes-256-gcm, password: pw}
  - {name: B, type: ss, server: 1.1.1.2, port: 8388, cipher: aes-256-gcm, password: pw}
  - {name: C, type: ss, server: 1.1.1.3, port: 8388, cipher: aes-256-gcm, password: pw}
proxy-groups:
  - {name: PROXY, type: select, proxies: [A, B, C]}
`
	out, outCreds, _, err := RefreshWithWarnings(lib, creds, idA, []byte(refreshed))
	if err != nil {
		t.Fatalf("refresh of a long source ID failed: %v", err)
	}
	if countLines(out, idA) != 3 || countLines(out, idB) != 2 {
		t.Fatalf("after refresh: A=%d B=%d lines, want 3 and 2", countLines(out, idA), countLines(out, idB))
	}
	for _, src := range out.Sources {
		if src.ID != idA && src.ID != idB {
			t.Errorf("unexpected source %q appeared", src.ID)
		}
	}
	for _, ln := range out.Lines {
		if ln.SourceID == idA && ln.Name == "A" && ln.Server != "9.9.9.9" {
			t.Errorf("A's line was not updated: %+v", ln)
		}
		if ln.Name != "C" && !idsBefore[ln.ID] {
			t.Errorf("line %q got a new ID %q on refresh", ln.Name, ln.ID)
		}
	}
	compileEveryScenario(t, out, outCreds)

	// Importing A's URL again finds the source by URL and must not shorten its ID either.
	for i := range out.Sources {
		if out.Sources[i].ID == idA {
			out.Sources[i].URL = "https://sub.example.com/long-id.yaml"
			out.Sources[i].Kind = model.SourceSubscription
		}
	}
	again, _, res, _, err := ImportAndApply(out, outCreds, []byte(refreshed), ParseOptions{SourceURL: "https://sub.example.com/long-id.yaml"})
	if err != nil {
		t.Fatalf("re-import of a long source ID failed: %v", err)
	}
	if res.Source.ID != idA || countLines(again, idA) != 3 {
		t.Errorf("re-import used source %q with %d lines, want %q with 3", res.Source.ID, countLines(again, idA), idA)
	}
}

// A scenario generated by an earlier build for a long source ID carries the short ID form; it is
// still recognized as the source's own instead of being generated a second time.
func TestLongSourceIDRecognizesScenarioFromEarlierBuild(t *testing.T) {
	const sourceID = "legacy-subscription-of-a-very-long-profile-name"
	const subURL = "https://sub.example.com/long-legacy.yaml"
	lib, creds, res, _, err := ImportAndApply(nil, nil, []byte(deletedScenarioSubV1), ParseOptions{SourceID: sourceID, SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("import failed: %v", err)
	}
	if res.Source.ID != sourceID {
		t.Fatalf("source ID = %q", res.Source.ID)
	}
	legacyID := legacyGeneratedScenarioID(sourceID)
	if res.Scenario.ID == legacyID {
		t.Fatalf("a long source ID must not use the short scenario ID %q", legacyID)
	}
	for i := range lib.Scenarios {
		if lib.Scenarios[i].ID == res.Scenario.ID {
			lib.Scenarios[i].ID = legacyID
		}
	}
	lib.Settings.ActiveScenarioID = legacyID
	if err := lib.Validate(); err != nil {
		t.Fatalf("library with the earlier scenario ID invalid: %v", err)
	}

	out, _, res2, warnings, err := ImportAndApply(lib, creds, []byte(deletedScenarioSubV2), ParseOptions{SourceURL: subURL})
	if err != nil {
		t.Fatalf("re-import failed: %v", err)
	}
	if len(out.Scenarios) != len(lib.Scenarios) {
		t.Errorf("scenario count changed from %d to %d", len(lib.Scenarios), len(out.Scenarios))
	}
	if res2.Scenario.ID != legacyID {
		t.Errorf("the result must name the scenario that is in the library, got %q", res2.Scenario.ID)
	}
	if containsWarning(warnings, "已被删除") {
		t.Errorf("the scenario exists and must not be reported as deleted: %v", warnings)
	}
}

// ---------------------------------------------------------------------------------------------
// A lines-only re-import does not add the default groups to a source that has groups of its own
// ---------------------------------------------------------------------------------------------

func TestLinesOnlyReimportDoesNotAddDefaultGroups(t *testing.T) {
	const subURL = "https://sub.example.com/no-default-groups.yaml"
	lib, creds, _, _, err := ImportAndApply(nil, nil, []byte(deletedScenarioSubV1), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("initial import failed: %v", err)
	}
	groupsBefore := len(lib.Groups)

	out, _, _, _, err := ImportAndApply(lib, creds, []byte(deletedScenarioSubV2), ParseOptions{SourceURL: subURL, LinesOnly: true})
	if err != nil {
		t.Fatalf("lines-only re-import failed: %v", err)
	}
	if len(out.Groups) != groupsBefore {
		var names []string
		for _, g := range out.Groups {
			names = append(names, g.Name)
		}
		t.Errorf("groups went from %d to %d: %v", groupsBefore, len(out.Groups), names)
	}

	// A source without any group of its own still gets them (first lines-only import, or the user
	// removed every group).
	fresh, _, _, _, err := ImportAndApply(nil, nil, []byte(deletedScenarioSubV1), ParseOptions{SourceName: "机场", SourceURL: subURL, LinesOnly: true})
	if err != nil {
		t.Fatalf("lines-only first import failed: %v", err)
	}
	if !hasGroup(fresh, "机场") || !hasGroup(fresh, "机场 自动选优") {
		t.Errorf("a first lines-only import must create the default groups, got %+v", fresh.Groups)
	}
	stripped := cloneLibForTest(t, lib)
	stripped.Groups = nil
	for i := range stripped.Scenarios {
		stripped.Scenarios[i].Rules = nil
		stripped.Scenarios[i].FinalLineID = model.LineDirect
	}
	if err := stripped.Validate(); err != nil {
		t.Fatalf("library without groups invalid: %v", err)
	}
	refilled, _, _, _, err := ImportAndApply(stripped, creds, []byte(deletedScenarioSubV2), ParseOptions{SourceURL: subURL, LinesOnly: true})
	if err != nil {
		t.Fatalf("lines-only re-import without groups failed: %v", err)
	}
	if !hasGroup(refilled, "机场") {
		t.Errorf("a source without groups gets the default groups, got %+v", refilled.Groups)
	}
}

// ---------------------------------------------------------------------------------------------
// Every node disabled: one headline warning, and fallback warnings that say why
// ---------------------------------------------------------------------------------------------

const allRejectedSub = `
proxies:
  - {name: V1, type: vless, server: 2.2.2.2, port: 443, uuid: b831381d-6324-4d53-ad4f-8cda48b30811, flow: xtls-rprx-vision-udp443, tls: true, servername: a.example.com}
  - {name: V2, type: vless, server: 2.2.2.3, port: 443, uuid: b831381d-6324-4d53-ad4f-8cda48b30811, flow: xtls-rprx-direct, tls: true, servername: a.example.com}
proxy-groups:
  - {name: PROXY, type: select, proxies: [V1, V2]}
rules:
  - DOMAIN-SUFFIX,google.com,PROXY
  - MATCH,PROXY
`

func TestAllNodesRejectedGetsHeadlineWarning(t *testing.T) {
	lib, creds, _, warnings, err := ImportAndApply(nil, nil, []byte(allRejectedSub), ParseOptions{SourceName: "坏机场", SourceURL: "https://sub.example.com/all-bad.yaml"})
	if err != nil {
		t.Fatalf("import failed: %v", err)
	}
	const headline = "来源「坏机场」的 2 个节点全部被停用，相关场景已回退为直连"
	if len(warnings) == 0 || warnings[0] != headline {
		t.Fatalf("expected the headline first, got %v", warnings)
	}
	var src model.Source
	for _, s := range lib.Sources {
		if s.Name == "坏机场" {
			src = s
		}
	}
	if len(src.ImportWarnings) == 0 || src.ImportWarnings[0] != headline {
		t.Errorf("the headline must also lead the source's stored warnings, got %v", src.ImportWarnings)
	}
	for _, sc := range lib.Scenarios {
		if sc.FinalLineID != model.LineDirect && sc.Name == "坏机场" {
			t.Errorf("scenario still exits through %q", sc.FinalLineID)
		}
	}
	compileEveryScenario(t, lib, creds)

	// One good node is enough for the headline to go away.
	_, _, _, warnings, err = ImportAndApply(nil, nil, []byte(engineRejectClashSub("xtls-rprx-vision-udp443")), ParseOptions{SourceName: "半坏", SourceURL: "https://sub.example.com/half-bad.yaml"})
	if err != nil {
		t.Fatalf("import failed: %v", err)
	}
	if containsWarning(warnings, "全部被停用") {
		t.Errorf("no headline expected while a node is usable, got %v", warnings)
	}
}

func TestFallbackWarningsSayWhyTheTargetIsUnusable(t *testing.T) {
	const subURL = "https://sub.example.com/why.yaml"
	const v1 = `
proxies:
  - {name: Gone, type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw}
  - {name: Broken, type: vless, server: 2.2.2.2, port: 443, uuid: b831381d-6324-4d53-ad4f-8cda48b30811, flow: xtls-rprx-vision, tls: true, servername: a.example.com}
  - {name: Good, type: ss, server: 1.1.1.3, port: 8388, cipher: aes-256-gcm, password: pw}
`
	const v2 = `
proxies:
  - {name: Broken, type: vless, server: 2.2.2.2, port: 443, uuid: b831381d-6324-4d53-ad4f-8cda48b30811, flow: xtls-rprx-vision-udp443, tls: true, servername: a.example.com}
  - {name: Good, type: ss, server: 1.1.1.3, port: 8388, cipher: aes-256-gcm, password: pw}
`
	lib, creds, _, _, err := ImportAndApply(nil, nil, []byte(v1), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("initial import failed: %v", err)
	}
	gone, broken := mustLine(t, lib, "Gone"), mustLine(t, lib, "Broken")
	lib.RuleSets = append(lib.RuleSets, model.RuleSet{ID: "rs-mine", Name: "mine", Kind: model.RuleSetInline, Domains: []string{"example.org"}})
	lib.Scenarios = append(lib.Scenarios, model.Scenario{
		ID:          "mine",
		Name:        "我的场景",
		Rules:       []model.ScenarioRule{{RuleSetID: "rs-mine", LineID: broken.ID}},
		FinalLineID: gone.ID,
	})
	if err := lib.Validate(); err != nil {
		t.Fatalf("edited library invalid: %v", err)
	}

	_, _, _, warnings, err := ImportAndApply(lib, creds, []byte(v2), ParseOptions{SourceURL: subURL})
	if err != nil {
		t.Fatalf("re-import failed: %v", err)
	}
	if i := warningIndex(warnings, "场景「我的场景」原兜底出口"); i < 0 || !strings.Contains(warnings[i], "在订阅里已不存在") {
		t.Errorf("a node the subscription dropped must be reported as gone from the subscription, got %v", warnings)
	}
	if i := warningIndex(warnings, "场景「我的场景」规则"); i < 0 || !strings.Contains(warnings[i], "因配置无法使用已停用") {
		t.Errorf("a node the engine refused must be reported as disabled by the engine, got %v", warnings)
	}
	if containsWarning(warnings, "已下线") || containsWarning(warnings, "默认出口") {
		t.Errorf("outdated wording in %v", warnings)
	}
}

// ---------------------------------------------------------------------------------------------
// A lost credential is not a user decision
// ---------------------------------------------------------------------------------------------

func TestEngineDisabledLineRecoversEvenWhenItsCredentialIsGone(t *testing.T) {
	const subURL = "https://sub.example.com/recover.yaml"
	lib, _, _, warnings, err := ImportAndApply(nil, nil, []byte(engineRejectClashSub("xtls-rprx-vision-udp443")), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("initial import failed: %v", err)
	}
	if !containsWarning(warnings, "节点「VL 01」已停用") {
		t.Fatalf("expected the node to be disabled by the engine, got %v", warnings)
	}
	if mustLine(t, lib, "VL 01").IsEnabled() {
		t.Fatalf("VL 01 must start out disabled")
	}

	// The stored credentials are gone (imported without --credentials-out, Keychain item removed ...).
	for _, lostCreds := range []model.Credentials{nil, {}} {
		out, _, _, err := RefreshWithWarnings(lib, lostCreds, lib.Sources[len(lib.Sources)-1].ID, []byte(engineRejectClashSub("xtls-rprx-vision")))
		if err != nil {
			t.Fatalf("refresh failed: %v", err)
		}
		if !mustLine(t, out, "VL 01").IsEnabled() {
			t.Errorf("a node the engine disabled must come back once the provider fixed it, even without its old credential (creds=%v)", lostCreds)
		}
		again, _, _, _, err := ImportAndApply(lib, lostCreds, []byte(engineRejectClashSub("xtls-rprx-vision")), ParseOptions{SourceURL: subURL})
		if err != nil {
			t.Fatalf("re-import failed: %v", err)
		}
		if !mustLine(t, again, "VL 01").IsEnabled() {
			t.Errorf("re-import: the node must come back as well (creds=%v)", lostCreds)
		}
	}

	// A node the user switched off stays off, with or without its credential.
	userLib, _, _, _, err := ImportAndApply(nil, nil, []byte(engineRejectClashSub("xtls-rprx-vision")), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("import failed: %v", err)
	}
	setLineEnabled(t, userLib, "VL 01", false)
	out, _, _, err := RefreshWithWarnings(userLib, nil, userLib.Sources[len(userLib.Sources)-1].ID, []byte(engineRejectClashSub("xtls-rprx-vision")))
	if err != nil {
		t.Fatalf("refresh failed: %v", err)
	}
	if mustLine(t, out, "VL 01").IsEnabled() {
		t.Errorf("a node the user disabled must stay disabled")
	}
}

// ---------------------------------------------------------------------------------------------
// Front proxies: Clash dialer-proxy / Surge underlying-proxy
// ---------------------------------------------------------------------------------------------

const dialerProxySub = `
proxies:
  - {name: Front, type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw}
  - {name: Chained, type: trojan, server: 3.3.3.3, port: 443, password: pw, sni: a.example.com, dialer-proxy: Front}
  - {name: ViaGroup, type: trojan, server: 3.3.3.4, port: 443, password: pw, sni: a.example.com, dialer-proxy: Relay}
  - {name: Missing, type: trojan, server: 3.3.3.5, port: 443, password: pw, sni: a.example.com, dialer-proxy: Nowhere}
  - {name: Self, type: trojan, server: 3.3.3.6, port: 443, password: pw, sni: a.example.com, dialer-proxy: Self}
  - {name: Plain, type: trojan, server: 3.3.3.7, port: 443, password: pw, sni: a.example.com, dialer-proxy: DIRECT}
  - {name: LoopA, type: trojan, server: 3.3.3.8, port: 443, password: pw, sni: a.example.com, dialer-proxy: LoopB}
  - {name: LoopB, type: trojan, server: 3.3.3.9, port: 443, password: pw, sni: a.example.com, dialer-proxy: LoopA}
  - {name: ViaEmpty, type: trojan, server: 3.3.4.1, port: 443, password: pw, sni: a.example.com, dialer-proxy: Empty}
proxy-groups:
  - {name: Relay, type: select, proxies: [Front]}
  - {name: Empty, type: select, proxies: [NoSuchNode]}
  - {name: PROXY, type: select, proxies: [Chained, ViaGroup, Missing, Self, Plain, LoopA, LoopB, ViaEmpty]}
rules:
  - MATCH,PROXY
`

func TestClashDialerProxyBecomesDetour(t *testing.T) {
	res, err := Parse([]byte(dialerProxySub), ParseOptions{SourceName: "链式"})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	lineByName := map[string]model.Line{}
	for _, ln := range res.Lines {
		lineByName[ln.Name] = ln
	}
	groupByName := map[string]model.LineGroup{}
	for _, g := range res.Groups {
		groupByName[g.Name] = g
	}
	if got := detourOf(lineByName["Chained"]); got != lineByName["Front"].ID {
		t.Errorf("Chained detour = %q, want the Front line %q", got, lineByName["Front"].ID)
	}
	if got := detourOf(lineByName["ViaGroup"]); got == "" || got != groupByName["Relay"].ID {
		t.Errorf("ViaGroup detour = %q, want the Relay group %q", got, groupByName["Relay"].ID)
	}
	for _, name := range []string{"Front", "Missing", "Self", "Plain", "ViaEmpty"} {
		if got := detourOf(lineByName[name]); got != "" {
			t.Errorf("%s must not get a detour, got %q", name, got)
		}
	}
	// A two-node loop keeps one direction at most.
	if detourOf(lineByName["LoopA"]) != "" && detourOf(lineByName["LoopB"]) != "" {
		t.Errorf("a detour loop survived: LoopA -> %q, LoopB -> %q", detourOf(lineByName["LoopA"]), detourOf(lineByName["LoopB"]))
	}
	warnings := res.Source.ImportWarnings
	for _, want := range []string{
		"节点「Missing」的前置代理（dialer-proxy）「Nowhere」不存在或未被导入，已忽略前置代理",
		"节点「Self」的前置代理（dialer-proxy）「Self」指向节点自身，已忽略前置代理",
		"节点「ViaEmpty」的前置代理（dialer-proxy）「Empty」是未被导入的线路组，已忽略前置代理",
		"的前置代理链会绕回它自己，已忽略前置代理",
	} {
		if !containsWarning(warnings, want) {
			t.Errorf("missing warning %q in %v", want, warnings)
		}
	}
	if containsWarning(warnings, "节点「Plain」") {
		t.Errorf("a DIRECT front proxy is no front proxy and needs no warning: %v", warnings)
	}

	lib, creds, _, err := ApplyToLibraryWithWarnings(nil, nil, res)
	if err != nil {
		t.Fatalf("merge failed: %v", err)
	}
	if got := detourOf(mustLine(t, lib, "Chained")); got != mustLine(t, lib, "Front").ID {
		t.Errorf("merged Chained detour = %q", got)
	}
	for _, name := range []string{"Chained", "ViaGroup", "Front"} {
		if !mustLine(t, lib, name).IsEnabled() {
			t.Errorf("%s must be enabled: the engine probe has to cope with front proxies", name)
		}
	}
	compileEveryScenario(t, lib, creds)

	// The compiled outbound really dials through the front proxy.
	noV6 := false
	compiled, err := compiler.Compile(lib, compiler.CompileOptions{ScenarioID: res.Scenario.ID, Credentials: creds, HostHasGlobalIPv6: &noV6})
	if err != nil {
		t.Fatalf("compile failed: %v", err)
	}
	if !strings.Contains(string(compiled.SingBoxJSON), `"detour":"`+mustLine(t, lib, "Front").ID+`"`) &&
		!strings.Contains(string(compiled.SingBoxJSON), `"detour": "`+mustLine(t, lib, "Front").ID+`"`) {
		t.Errorf("the compiled configuration does not dial Chained through Front")
	}
}

// The merge writes into its own copy of the lines: the ParseResult handed in stays as parsed.
func TestMergeDoesNotAlterTheParseResult(t *testing.T) {
	const sub = `
proxies:
  - {name: Front, type: vless, server: 2.2.2.2, port: 443, uuid: b831381d-6324-4d53-ad4f-8cda48b30811, flow: xtls-rprx-vision-udp443, tls: true, servername: a.example.com}
  - {name: Chained, type: trojan, server: 3.3.3.3, port: 443, password: pw, sni: a.example.com, dialer-proxy: Front}
`
	res, err := Parse([]byte(sub), ParseOptions{SourceName: "链式"})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	var chained *model.Line
	for i := range res.Lines {
		if res.Lines[i].Name == "Chained" {
			chained = &res.Lines[i]
		}
	}
	if chained == nil || detourOf(*chained) == "" {
		t.Fatalf("parsed Chained has no detour: %+v", res.Lines)
	}
	wantDetour := detourOf(*chained)

	lib, _, warnings, err := ApplyToLibraryWithWarnings(nil, nil, res)
	if err != nil {
		t.Fatalf("merge failed: %v", err)
	}
	// The front proxy is refused by the engine, so the merged line loses its detour ...
	if mustLine(t, lib, "Front").IsEnabled() {
		t.Fatalf("Front must be disabled by the engine")
	}
	merged := mustLine(t, lib, "Chained")
	if !merged.IsEnabled() || detourOf(merged) != "" {
		t.Errorf("Chained must stay enabled without its unusable front proxy, got enabled=%v detour=%q", merged.IsEnabled(), detourOf(merged))
	}
	if i := warningIndex(warnings, "线路「Chained」的前置代理"); i < 0 || !strings.Contains(warnings[i], "因配置无法使用已停用") || !strings.Contains(warnings[i], "该线路将直接连接") {
		t.Errorf("expected a warning about the dropped front proxy, got %v", warnings)
	}
	// ... while the caller's parse result still has it, and its lines are still enabled.
	if got := detourOf(*chained); got != wantDetour {
		t.Errorf("the merge altered the caller's ParseResult: detour = %q, want %q", got, wantDetour)
	}
	for _, ln := range res.Lines {
		if !ln.IsEnabled() {
			t.Errorf("the merge disabled %q inside the caller's ParseResult", ln.Name)
		}
	}
}

// A refresh parses lines only, yet a front proxy that names one of the subscription's groups keeps
// pointing at that group as long as the library has it.
func TestRefreshKeepsFrontProxyThatIsAGroup(t *testing.T) {
	const subURL = "https://sub.example.com/chain.yaml"
	lib, creds, _, _, err := ImportAndApply(nil, nil, []byte(dialerProxySub), ParseOptions{SourceName: "链式", SourceURL: subURL})
	if err != nil {
		t.Fatalf("initial import failed: %v", err)
	}
	relay := mustGroup(t, lib, "Relay")
	sourceID := mustLine(t, lib, "Front").SourceID

	out, outCreds, warnings, err := RefreshWithWarnings(lib, creds, sourceID, []byte(dialerProxySub))
	if err != nil {
		t.Fatalf("refresh failed: %v", err)
	}
	if got := detourOf(mustLine(t, out, "ViaGroup")); got != relay.ID {
		t.Errorf("after refresh ViaGroup detour = %q, want the Relay group %q", got, relay.ID)
	}
	if got := detourOf(mustLine(t, out, "Chained")); got != mustLine(t, out, "Front").ID {
		t.Errorf("after refresh Chained detour = %q", got)
	}
	if containsWarning(warnings, "节点「ViaGroup」") {
		t.Errorf("no warning expected for a front proxy that resolved, got %v", warnings)
	}
	if !mustLine(t, out, "ViaGroup").IsEnabled() || !mustLine(t, out, "Chained").IsEnabled() {
		t.Errorf("chained lines must stay enabled after a refresh")
	}
	compileEveryScenario(t, out, outCreds)

	// Once the user deleted that group the front proxy cannot be honoured and says so.
	noRelay := cloneLibForTest(t, lib)
	var kept []model.LineGroup
	for _, g := range noRelay.Groups {
		if g.ID != relay.ID {
			kept = append(kept, g)
		}
	}
	noRelay.Groups = kept
	for i := range noRelay.Lines {
		delete(noRelay.Lines[i].Extra, "detour")
	}
	if err := noRelay.Validate(); err != nil {
		t.Fatalf("library without the Relay group invalid: %v", err)
	}
	out, _, warnings, err = RefreshWithWarnings(noRelay, creds, sourceID, []byte(dialerProxySub))
	if err != nil {
		t.Fatalf("refresh without the group failed: %v", err)
	}
	if got := detourOf(mustLine(t, out, "ViaGroup")); got != "" {
		t.Errorf("ViaGroup detour = %q, want none", got)
	}
	if !containsWarning(warnings, "节点「ViaGroup」的前置代理是线路组「Relay」，配置库中没有这个组，已忽略前置代理") {
		t.Errorf("expected a warning about the missing group, got %v", warnings)
	}

	// A plain lines-only parse has nowhere to resolve the group and reports it right away.
	parsed, err := Parse([]byte(dialerProxySub), ParseOptions{SourceName: "链式", LinesOnly: true})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	if !containsWarning(parsed.Source.ImportWarnings, "节点「ViaGroup」的前置代理是线路组「Relay」，仅导入节点时不会导入线路组") {
		t.Errorf("expected the lines-only warning, got %v", parsed.Source.ImportWarnings)
	}
	for _, ln := range parsed.Lines {
		if ln.Name == "ViaGroup" && detourOf(ln) != "" {
			t.Errorf("a lines-only parse result must not point at a group it does not contain")
		}
	}
}

// A user-disabled line that sits behind a front proxy stays disabled across updates: probing its old
// definition must not trip over the detour target and mistake the result for an engine verdict.
func TestUserDisabledChainedLineStaysDisabled(t *testing.T) {
	const subURL = "https://sub.example.com/chain-disabled.yaml"
	lib, creds, _, _, err := ImportAndApply(nil, nil, []byte(dialerProxySub), ParseOptions{SourceName: "链式", SourceURL: subURL})
	if err != nil {
		t.Fatalf("initial import failed: %v", err)
	}
	setLineEnabled(t, lib, "Chained", false)
	setLineEnabled(t, lib, "ViaGroup", false)
	if err := lib.Validate(); err != nil {
		t.Fatalf("edited library invalid: %v", err)
	}
	sourceID := mustLine(t, lib, "Front").SourceID
	out, _, _, err := RefreshWithWarnings(lib, creds, sourceID, []byte(dialerProxySub))
	if err != nil {
		t.Fatalf("refresh failed: %v", err)
	}
	for _, name := range []string{"Chained", "ViaGroup"} {
		if mustLine(t, out, name).IsEnabled() {
			t.Errorf("%s was disabled by the user and must stay disabled", name)
		}
	}
	if !mustLine(t, out, "Front").IsEnabled() {
		t.Errorf("Front must stay enabled")
	}
}

func TestSurgeUnderlyingProxyBecomesDetour(t *testing.T) {
	const conf = `
[Proxy]
Front = ss, 1.1.1.1, 8388, encrypt-method=aes-256-gcm, password=pw
Chained = trojan, 3.3.3.3, 443, password=pw, sni=a.example.com, underlying-proxy=Front
ViaGroup = trojan, 3.3.3.4, 443, password=pw, sni=a.example.com, underlying-proxy=Relay
Missing = trojan, 3.3.3.5, 443, password=pw, sni=a.example.com, underlying-proxy=Nowhere

[Proxy Group]
Relay = select, Front
PROXY = select, Chained, ViaGroup, Missing

[Rule]
FINAL,PROXY
`
	lib, creds, res, warnings, err := ImportAndApply(nil, nil, []byte(conf), ParseOptions{SourceName: "Surge 链式"})
	if err != nil {
		t.Fatalf("import failed: %v", err)
	}
	if got := detourOf(mustLine(t, lib, "Chained")); got != mustLine(t, lib, "Front").ID {
		t.Errorf("Chained detour = %q, want the Front line", got)
	}
	if got := detourOf(mustLine(t, lib, "ViaGroup")); got != mustGroup(t, lib, "Relay").ID {
		t.Errorf("ViaGroup detour = %q, want the Relay group", got)
	}
	if got := detourOf(mustLine(t, lib, "Missing")); got != "" {
		t.Errorf("Missing detour = %q, want none", got)
	}
	if !containsWarning(warnings, "节点「Missing」的前置代理（underlying-proxy）「Nowhere」不存在或未被导入，已忽略前置代理") {
		t.Errorf("expected a warning for the unknown underlying-proxy, got %v", warnings)
	}
	compileEveryScenario(t, lib, creds)

	out, _, _, err := RefreshWithWarnings(lib, creds, res.Source.ID, []byte(conf))
	if err != nil {
		t.Fatalf("refresh failed: %v", err)
	}
	if got := detourOf(mustLine(t, out, "ViaGroup")); got != mustGroup(t, out, "Relay").ID {
		t.Errorf("after refresh ViaGroup detour = %q, want the Relay group", got)
	}
}
