package subscription

import (
	"maps"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

func TestGeneratedOwnersRequireProof(t *testing.T) {
	lib := model.DefaultLibrary()
	const source = "sample"
	lib.Sources = []model.Source{{ID: source, Name: "Sample", Kind: model.SourceImported}}
	group := groupIDBase(source, "Group")
	lib.Groups = []model.LineGroup{
		{ID: group, Name: "Group", Mode: "selector", Members: []string{"direct"}},
		{ID: "manual", Name: "Group", Mode: "selector", FollowSourceID: source},
		{ID: groupIDBase(source, "Original"), Name: "Renamed", Mode: "selector", Members: []string{"direct"}},
	}
	scenario := generatedScenarioID(source)
	lib.Scenarios = append(lib.Scenarios,
		model.Scenario{ID: scenario, Name: "Sample", FinalLineID: "direct"},
		model.Scenario{ID: "manual", Name: "Sample", FinalLineID: group},
	)
	if err := lib.Validate(); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"groups:" + group: source}
	if got := GeneratedSourceOwners(lib); !maps.Equal(got, want) {
		t.Fatalf("claimed unverified objects: %v", got)
	}

	// An imported scenario can have a direct fallback and only direct rules.
	lib.RuleSets = []model.RuleSet{{ID: "rs", Name: "RS", SourceID: source, Kind: "inline", Domains: []string{"example.org"}}}
	lib.Scenarios[1].Rules = []model.ScenarioRule{{RuleSetID: "rs", LineID: "direct"}}
	want["scenarios:"+scenario] = source
	if got := GeneratedSourceOwners(lib); !maps.Equal(got, want) {
		t.Fatalf("rule ownership: %v, want %v", got, want)
	}
}

func TestGeneratedOwnersSkipAmbiguousScenarioIDs(t *testing.T) {
	short := strings.Repeat("a", scenarioIDSlugLen)
	for _, pair := range [][2]string{{"a.b", "a-b"}, {short, short + "-long"}} {
		lib := model.DefaultLibrary()
		for _, id := range pair {
			lib.Sources = append(lib.Sources, model.Source{ID: id, Name: id, Kind: model.SourceSubscription})
		}
		group := groupIDBase(pair[0], "Group")
		lib.Groups = []model.LineGroup{{ID: group, Name: "Group", Mode: "selector", Members: []string{"direct"}}}
		lib.Scenarios = append(lib.Scenarios, model.Scenario{
			ID: generatedScenarioID(pair[0]), Name: "Scenario", FinalLineID: group,
		})
		if err := lib.Validate(); err != nil {
			t.Fatal(err)
		}
		for range 2 {
			want := map[string]string{"groups:" + group: pair[0]}
			if got := GeneratedSourceOwners(lib); !maps.Equal(got, want) {
				t.Fatalf("ambiguous scenario for %v: %v, want %v", pair, got, want)
			}
			lib.Sources[0], lib.Sources[1] = lib.Sources[1], lib.Sources[0]
		}
	}
}
