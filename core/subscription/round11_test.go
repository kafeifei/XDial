package subscription

import (
	"fmt"
	"slices"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

// labRules sends traffic to direct three times, to AutoSelect twice and to block once, each in a
// segment of its own.
const labRules = `
proxies:
  - {name: HK, type: ss, server: hk.example.com, port: 8388, cipher: aes-256-gcm, password: pw}
proxy-groups:
  - {name: AutoSelect, type: select, proxies: [HK]}
rules:
  - DOMAIN-SUFFIX,a.example,DIRECT
  - DOMAIN-SUFFIX,b.example,AutoSelect
  - DOMAIN-SUFFIX,c.example,DIRECT
  - DOMAIN-SUFFIX,ads.example,REJECT
  - DOMAIN-SUFFIX,d.example,DIRECT
  - DOMAIN-SUFFIX,e.example,AutoSelect
  - MATCH,AutoSelect
`

// labRuleSetNames are the names of the inline rule sets labRules gives a source called "Lab".
var labRuleSetNames = []string{"Lab · 直连", "Lab · AutoSelect", "Lab · 直连 2", "Lab · 阻断", "Lab · 直连 3", "Lab · AutoSelect 2"}

// labLegacyRuleSetNames are the names earlier builds gave the same rule sets.
var labLegacyRuleSetNames = []string{
	"订阅规则 -> direct (#1)", "订阅规则 -> AutoSelect (#2)", "订阅规则 -> direct (#3)",
	"订阅规则 -> block (#4)", "订阅规则 -> direct (#5)", "订阅规则 -> AutoSelect (#6)",
}

func ruleSetNames(sets []model.RuleSet, sourceID string) []string {
	var names []string
	for _, rs := range sets {
		if rs.SourceID == sourceID {
			names = append(names, rs.Name)
		}
	}
	return names
}

// An imported rule set is named after its source and its exit, in words: the built-in exits are
// 直连 and 阻断, and the later segments that go to the same exit are numbered from 2. The IDs are
// generated exactly as before.
func TestInlineRuleSetsAreNamedBySourceAndExit(t *testing.T) {
	const srcID = "sub-lab"
	res, err := Parse([]byte(labRules), ParseOptions{SourceID: srcID, SourceName: "Lab"})
	if err != nil {
		t.Fatal(err)
	}
	if got := ruleSetNames(res.RuleSets, srcID); !slices.Equal(got, labRuleSetNames) {
		t.Fatalf("rule set names:\n got %q\nwant %q", got, labRuleSetNames)
	}

	tracker := newStableIDTracker(srcID)
	_ = tracker.lineID(res.Lines[0].Name, string(res.Lines[0].Type))
	_ = tracker.groupID(res.Groups[0].Name)
	group := res.Groups[0].ID
	targets := []string{model.LineDirect, group, model.LineDirect, model.LineBlock, model.LineDirect, group}
	if len(res.RuleSets) != len(targets) || len(res.Scenario.Rules) != len(targets) {
		t.Fatalf("expected %d rule sets and rules, got %d and %d", len(targets), len(res.RuleSets), len(res.Scenario.Rules))
	}
	for i, target := range targets {
		wantID := tracker.ruleSetID(fmt.Sprintf("%s-%d", target, i+1))
		if res.RuleSets[i].ID != wantID || res.Scenario.Rules[i].RuleSetID != wantID || res.Scenario.Rules[i].LineID != target {
			t.Fatalf("rule set %d: got ID %q (rule %+v), want ID %q to %q", i, res.RuleSets[i].ID, res.Scenario.Rules[i], wantID, target)
		}
		if res.legacyRuleSetNames[wantID] != labLegacyRuleSetNames[i] {
			t.Fatalf("rule set %d: legacy name %q, want %q", i, res.legacyRuleSetNames[wantID], labLegacyRuleSetNames[i])
		}
	}
}

// Two subscriptions with the same rules give rule sets that tell them apart; content imported
// without a name is named after the placeholder name its source gets, and the aggregator falls back
// to 订阅规则 when it has no source name at all.
func TestInlineRuleSetNamesTellSourcesApart(t *testing.T) {
	lib, creds, lab, _, err := ImportAndApply(nil, nil, []byte(labRules), ParseOptions{SourceName: "Lab", SourceURL: "https://lab.example.com/sub"})
	if err != nil {
		t.Fatal(err)
	}
	lib, _, home, _, err := ImportAndApply(lib, creds, []byte(labRules), ParseOptions{SourceName: "Home", SourceURL: "https://home.example.com/sub"})
	if err != nil {
		t.Fatal(err)
	}
	labNames, homeNames := ruleSetNames(lib.RuleSets, lab.Source.ID), ruleSetNames(lib.RuleSets, home.Source.ID)
	if !slices.Equal(labNames, labRuleSetNames) {
		t.Fatalf("Lab rule sets: %q", labNames)
	}
	for i, name := range homeNames {
		if want := "Home" + labRuleSetNames[i][len("Lab"):]; name != want {
			t.Fatalf("Home rule set %d: %q, want %q", i, name, want)
		}
		if slices.Contains(labNames, name) {
			t.Fatalf("Home rule set %q has the name of a Lab rule set", name)
		}
	}

	_, _, unnamed, _, err := ImportAndApply(nil, nil, []byte(labRules), ParseOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if got := unnamed.RuleSets[0].Name; got != unnamed.Source.Name+" · 直连" || unnamed.Source.Name == "" {
		t.Fatalf("unnamed import: source %q, rule set %q", unnamed.Source.Name, got)
	}

	agg := newRuleAggregator("sub-x", " ", newStableIDTracker("sub-x"))
	agg.addInlineRule("DOMAIN", "a.example", model.LineDirect, func(string) {})
	agg.addInlineRule("DOMAIN", "b.example", model.LineBlock, func(string) {})
	agg.addInlineRule("DOMAIN", "c.example", model.LineDirect, func(string) {})
	sets, _ := agg.finish()
	if got, want := ruleSetNames(sets, "sub-x"), []string{"订阅规则 · 直连", "订阅规则 · 阻断", "订阅规则 · 直连 2"}; !slices.Equal(got, want) {
		t.Fatalf("rule sets without a source name: %q, want %q", got, want)
	}
}

// A library written by an earlier build has its generated rule set names in the old form. Merging
// the source again (refresh, repeated import, repeated lines-only import) renames exactly the ones
// that still read as generated for their segment; a name the user gave, even one in the old form
// but of another segment, stays.
func TestMergingAgainRenamesRuleSetsStillNamedTheOldWay(t *testing.T) {
	for _, tc := range []struct {
		label string
		opts  ParseOptions
		again func(lib *model.Library, creds model.Credentials, sourceID string) (*model.Library, error)
	}{
		{"refresh", ParseOptions{SourceName: "Lab", SourceURL: "https://lab.example.com/sub"}, func(lib *model.Library, creds model.Credentials, sourceID string) (*model.Library, error) {
			out, _, _, err := RefreshWithNotes(lib, creds, sourceID, []byte(labRules))
			return out, err
		}},
		{"import again", ParseOptions{SourceName: "Lab"}, func(lib *model.Library, creds model.Credentials, _ string) (*model.Library, error) {
			out, _, _, _, err := ImportAndApplyWithNotes(lib, creds, []byte(labRules), ParseOptions{SourceName: "Lab"})
			return out, err
		}},
		{"import nodes again", ParseOptions{SourceName: "Lab"}, func(lib *model.Library, creds model.Credentials, _ string) (*model.Library, error) {
			out, _, _, _, err := ImportAndApplyWithNotes(lib, creds, []byte(labRules), ParseOptions{SourceName: "Lab", LinesOnly: true})
			return out, err
		}},
	} {
		lib, creds, res, _, err := ImportAndApply(nil, nil, []byte(labRules), tc.opts)
		if err != nil {
			t.Fatal(err)
		}
		var own []*model.RuleSet
		for i := range lib.RuleSets {
			if lib.RuleSets[i].SourceID == res.Source.ID {
				own = append(own, &lib.RuleSets[i])
			}
		}
		if len(own) != len(labLegacyRuleSetNames) {
			t.Fatalf("%s: %d rule sets", tc.label, len(own))
		}
		// The library as an earlier build left it, after the user renamed two rule sets.
		for i, rs := range own {
			rs.Name = labLegacyRuleSetNames[i]
		}
		own[1].Name = "谷歌"
		own[4].Name = labLegacyRuleSetNames[2]
		if err := lib.Validate(); err != nil {
			t.Fatal(err)
		}

		out, err := tc.again(lib, creds, res.Source.ID)
		if err != nil {
			t.Fatalf("%s: %v", tc.label, err)
		}
		want := []string{"Lab · 直连", "谷歌", "Lab · 直连 2", "Lab · 阻断", labLegacyRuleSetNames[2], "Lab · AutoSelect 2"}
		if got := ruleSetNames(out.RuleSets, res.Source.ID); !slices.Equal(got, want) {
			t.Fatalf("%s: rule set names after merging again:\n got %q\nwant %q", tc.label, got, want)
		}
		if err := out.Validate(); err != nil {
			t.Fatalf("%s: %v", tc.label, err)
		}
	}
}
