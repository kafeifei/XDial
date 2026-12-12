package subscription

import (
	"strings"

	"github.com/kafeifei/xdial/core/model"
)

// GeneratedSourceOwners recovers missing Android import metadata from a validated
// library. Deletion uses this result, so intentionally omit uncertain matches.
// In particular, following a source does not make a hand-built group its property.
func GeneratedSourceOwners(lib *model.Library) map[string]string {
	owners := make(map[string]string)
	scenarios := make(map[string]string)
	claim := func(index map[string]string, key, source string) {
		if prior, exists := index[key]; exists && prior != source {
			source = "" // Ambiguous even if a later source claims this key again.
		}
		index[key] = source
	}
	for _, src := range lib.Sources {
		if src.Kind != model.SourceImported && src.Kind != model.SourceSubscription {
			continue
		}
		prefix := ownedGroupIDPrefix(src.ID)
		for _, g := range lib.Groups {
			if g.FollowSourceID != "" && g.FollowSourceID != src.ID {
				continue
			}
			if strings.HasPrefix(g.ID, prefix) && isGeneratedGroupOf(src.ID, g) {
				claim(owners, "groups:"+g.ID, src.ID)
			}
		}
		id := generatedScenarioID(src.ID)
		claim(scenarios, id, src.ID)
		if legacy := legacyGeneratedScenarioID(src.ID); legacy != id {
			// A long source's old, truncated ID may equal a shorter source's ID.
			scenarios[legacy] = ""
		}
	}
	for key, source := range owners {
		if source == "" {
			delete(owners, key)
		}
	}

	// Short scenario IDs contain only a slug. Require a second piece of
	// evidence from the scenario, even when the slug is unique today.
	lines := make(map[string]string, len(lib.Lines))
	for _, line := range lib.Lines {
		lines[line.ID] = line.SourceID
	}
	rules := make(map[string]string, len(lib.RuleSets))
	for _, rs := range lib.RuleSets {
		rules[rs.ID] = rs.SourceID
	}
	for _, sc := range lib.Scenarios {
		source := scenarios[sc.ID]
		if source == "" {
			continue
		}
		owns := func(id string) bool { return lines[id] == source || owners["groups:"+id] == source }
		if owns(sc.FinalLineID) {
			owners["scenarios:"+sc.ID] = source
			continue
		}
		for _, rule := range sc.Rules {
			if owns(rule.LineID) || rules[rule.RuleSetID] == source {
				owners["scenarios:"+sc.ID] = source
				break
			}
		}
	}
	return owners
}
