package subscription

import (
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/model"
)

// MergeReport is what a merge has to tell the user. Warnings need attention (a node the engine
// refused, a scenario exit that had to change, a node that could not be matched ...); Notes only say
// what the merge did or what the subscription itself says (the source already existed and the user's
// changes were kept, new nodes joined a group, migrated nodes were matched, the remaining traffic and
// expiry entries the provider lists as nodes were left out ...). Source.ImportWarnings, stored with
// the source, holds warnings only.
type MergeReport struct {
	Warnings []string
	Notes    []string
}

// ApplyToLibrary merges a ParseResult into a deep copy of lib and creds,
// replacing previous items belonging to the same SourceID, and validates the resulting Library.
func ApplyToLibrary(lib *model.Library, creds model.Credentials, res *ParseResult) (*model.Library, model.Credentials, error) {
	outLib, outCreds, _, err := ApplyToLibraryWithWarnings(lib, creds, res)
	return outLib, outCreds, err
}

// ImportAndApply parses subscription content (deduplicating repeated imports by SourceURL)
// and merges the result into lib and creds, returning any import or fallback warnings.
//
// A first import adds the source with its lines, groups, rule sets and scenario. When the source is
// already in the library (the same subscription imported again) the merge only fills gaps: lines are
// replaced, while the groups, the generated scenario and the source's rule sets that already exist
// are kept as the user left them (existing static groups only gain newly appeared nodes). A generated
// scenario the user deleted is not brought back, and a source that already has groups of its own
// does not get the generic default groups added again.
func ImportAndApply(lib *model.Library, creds model.Credentials, content []byte, opts ParseOptions) (*model.Library, model.Credentials, *ParseResult, []string, error) {
	outLib, outCreds, res, report, err := ImportAndApplyWithNotes(lib, creds, content, opts)
	return outLib, outCreds, res, report.Warnings, err
}

// ImportAndApplyWithNotes is ImportAndApply returning the merge's notes next to its warnings.
func ImportAndApplyWithNotes(lib *model.Library, creds model.Credentials, content []byte, opts ParseOptions) (*model.Library, model.Credentials, *ParseResult, MergeReport, error) {
	if trimmedURL := strings.TrimSpace(opts.SourceURL); trimmedURL != "" && lib != nil {
		for _, existing := range lib.Sources {
			if strings.TrimSpace(existing.URL) == trimmedURL {
				opts.SourceID = existing.ID
				if strings.TrimSpace(opts.SourceName) == "" {
					opts.SourceName = existing.Name
				}
				break
			}
		}
	}

	res, err := parseForMerge(lib, content, opts)
	if err != nil {
		return nil, nil, nil, MergeReport{}, err
	}

	// A lines-only repeated import does not parse the subscription's own proxy groups, yet the static
	// groups it generated earlier still have to pick up newly appeared nodes (same as a refresh), and
	// groups migrated from the legacy library are matched to them by name.
	var groupHints []model.LineGroup
	var full *ParseResult
	if opts.LinesOnly && hasSource(lib, res.Source.ID) {
		fullOpts := opts
		fullOpts.LinesOnly = false
		if parsed, fullErr := parseWithSourceID(content, fullOpts, res.Source.ID); fullErr == nil {
			full = parsed
			if !full.defaultGroups {
				groupHints = full.Groups
			}
		}
	}

	outLib, outCreds, report, err := applyParseResult(lib, creds, res, true, groupHints)
	if err != nil {
		return nil, nil, nil, MergeReport{}, err
	}
	// Only names change, which the validation applyParseResult ran does not depend on.
	renameLegacyRuleSets(outLib, res.Source.ID, full)
	return outLib, outCreds, res, report, nil
}

// ApplyToLibraryWithWarnings merges a ParseResult into a deep copy of lib and creds, replacing the
// groups, rule sets and scenario previously generated for the same SourceID, validates the resulting
// Library, and returns deduplicated import and stale-reference fallback warnings.
//
// Lines the sing-box engine refuses to instantiate are imported disabled with a warning, and lines
// of an already existing source that the user disabled earlier stay disabled. A rule set of the
// source that the subscription no longer produces is kept for as long as another scenario uses it,
// and a result without a scenario (lines-only) leaves rule sets and scenarios alone.
func ApplyToLibraryWithWarnings(lib *model.Library, creds model.Credentials, res *ParseResult) (*model.Library, model.Credentials, []string, error) {
	outLib, outCreds, report, err := applyParseResult(lib, creds, res, false, nil)
	return outLib, outCreds, report.Warnings, err
}

// ApplyToLibraryWithNotes is ApplyToLibraryWithWarnings returning the merge's notes next to its
// warnings.
func ApplyToLibraryWithNotes(lib *model.Library, creds model.Credentials, res *ParseResult) (*model.Library, model.Credentials, MergeReport, error) {
	return applyParseResult(lib, creds, res, false, nil)
}

// applyParseResult is the shared merge behind ApplyToLibraryWithWarnings and ImportAndApply.
// fillGapsOnly selects what happens to an already existing source: false overwrites its generated
// groups, rule sets and scenario; true keeps the ones that are already in the library. groupHints
// optionally carries the subscription's current group membership when res itself was parsed
// lines-only; it is only used to append newly appeared nodes to groups that are kept.
func applyParseResult(lib *model.Library, creds model.Credentials, res *ParseResult, fillGapsOnly bool, groupHints []model.LineGroup) (*model.Library, model.Credentials, MergeReport, error) {
	if res == nil {
		return nil, nil, MergeReport{}, errors.New("订阅解析结果为空")
	}

	outLib, err := cloneLibrary(lib)
	if err != nil {
		return nil, nil, MergeReport{}, err
	}
	outCreds := cloneCredentials(creds)

	src := res.Source
	if src.UpdatedAt == 0 {
		src.UpdatedAt = time.Now().Unix()
	}

	sourceExisted := hasSource(outLib, src.ID)

	// Collect the lines currently owned by src.ID before they are replaced.
	oldRefs := map[string]bool{}
	oldSourceLineIDs := map[string]bool{}
	var oldSourceLines []model.Line
	for _, ln := range outLib.Lines {
		if ln.SourceID == src.ID {
			oldSourceLineIDs[ln.ID] = true
			oldSourceLines = append(oldSourceLines, ln)
			collectLineCredRefs(ln, oldRefs)
		}
	}

	newLines := cloneLines(res.Lines)

	// A source migrated by an earlier build gets its nodes and groups renamed to the stable IDs
	// first, so that everything below matches them like any other source's.
	var remap legacyRemap
	if sourceExisted {
		declared := groupHints
		if !res.defaultGroups {
			declared = append(append([]model.LineGroup(nil), res.Groups...), groupHints...)
		}
		remap = remapLegacySourceIDs(outLib, src, oldSourceLines, newLines, declared, creds, res.Credentials)
		remap.settleOldLineIDs(oldSourceLineIDs)
		keepUserLineNames(newLines, oldSourceLines, remap)
	}
	var keptLines []model.Line
	for _, ln := range outLib.Lines {
		if ln.SourceID != src.ID {
			keptLines = append(keptLines, ln)
		}
	}

	state := &mergeState{
		sourceID:         src.ID,
		oldSourceLineIDs: oldSourceLineIDs,
		oldRefs:          oldRefs,
		newCreds:         res.Credentials,
		newLineIDs:       lineIDSet(newLines),
		engineDisabled:   map[string]bool{},
		names:            newNameBook(lib),
		sourceName:       src.Name,
		sourceLinked:     strings.TrimSpace(src.URL) != "",
	}
	state.detoursBefore, state.usableBefore = targetsBefore(outLib, src.ID, remap)
	engineWarnings := disableEngineRejectedLines(src, newLines, res.Credentials, state.engineDisabled)
	if sourceExisted {
		inheritUserDisabledLines(lib, src, newLines, oldSourceLines, outCreds, remap)
	}

	// Upsert source
	if sourceExisted {
		for i := range outLib.Sources {
			if outLib.Sources[i].ID == src.ID {
				if outLib.Sources[i].AutoUpdateIntervalMinutes > 0 && src.AutoUpdateIntervalMinutes == 0 {
					src.AutoUpdateIntervalMinutes = outLib.Sources[i].AutoUpdateIntervalMinutes
				}
				outLib.Sources[i] = src
				break
			}
		}
	} else {
		outLib.Sources = append(outLib.Sources, src)
	}

	// Replace lines belonging to src.ID
	outLib.Lines = append(keptLines, newLines...)

	// Groups: parsed groups are upserted, except that a gap-filling repeated import keeps the groups
	// that are already in the library and only adds the ones that are missing. The generic default
	// groups are not a gap: a source that already has groups of its own does not get them again.
	keepExisting := fillGapsOnly && sourceExisted
	sourceLineIDs := unionIDSets(oldSourceLineIDs, state.newLineIDs)
	skipDefaultGroups := keepExisting && res.defaultGroups && len(sourceGroupIDs(outLib, src.ID, sourceLineIDs)) > 0
	preserved := false
	parsedGroupRenames := map[string]string{}
	groupIdx := map[string]int{}
	for i, g := range outLib.Groups {
		groupIdx[g.ID] = i
	}
	var keptGroupSnapshots []model.LineGroup
	for _, g := range res.Groups {
		idx, exists := groupIdx[g.ID]
		switch {
		case exists && keepExisting:
			preserved = true
			keptGroupSnapshots = append(keptGroupSnapshots, g)
		case exists:
			outLib.Groups[idx] = g
		case skipDefaultGroups:
		default:
			// A group of the source that has another ID but the same name is the same group (for
			// instance one that could not be matched to its stable ID): it is kept, and it picks up
			// the new nodes the subscription lists for it, instead of getting a twin.
			if keepExisting {
				if same := findSameNameSourceGroup(outLib, g.Name, src.ID, sourceLineIDs, remap.legacy); same >= 0 {
					preserved = true
					snapshot := g
					snapshot.ID = outLib.Groups[same].ID
					keptGroupSnapshots = append(keptGroupSnapshots, snapshot)
					parsedGroupRenames[g.ID] = snapshot.ID
					continue
				}
			}
			groupIdx[g.ID] = len(outLib.Groups)
			outLib.Groups = append(outLib.Groups, g)
		}
	}
	// What was parsed refers to such a group by its parsed ID.
	pendingDetours := append([]pendingGroupDetour(nil), res.pendingGroupDetours...)
	if len(parsedGroupRenames) > 0 {
		rewriteTargetRefs(outLib, parsedGroupRenames)
		for i := range pendingDetours {
			if to, ok := parsedGroupRenames[pendingDetours[i].groupID]; ok {
				pendingDetours[i].groupID = to
			}
		}
	}
	if keepExisting {
		keptGroupSnapshots = append(keptGroupSnapshots, groupHints...)
	}
	groupNotes := appendNewLinesToExistingGroups(outLib, keptGroupSnapshots, newLines, oldSourceLineIDs)
	detourWarnings := settleNewLineDetours(outLib, pendingDetours, state.newLineIDs)

	// Scenario and rule sets. A lines-only result never touches them. Otherwise the generated
	// scenario that is already in the library is kept together with every rule set of this source,
	// and one the user deleted is not brought back (nor are the source's rule sets, which other
	// scenarios may be using, rebuilt underneath them).
	scenarioIdx := -1
	if res.Scenario != nil {
		ownedGroups := sourceGroupIDs(outLib, src.ID, sourceLineIDs)
		scenarioIdx = generatedScenarioIndex(outLib, src.ID, res.Scenario.ID, func(target string) bool {
			return sourceLineIDs[target] || ownedGroups[target]
		})
	}
	ruleSetOrigin := sourceRuleSetOrigin(outLib, src.ID)
	var scenarioNotice []string
	switch {
	case res.Scenario == nil:
	case keepExisting && scenarioIdx >= 0:
		preserved = true
	case keepExisting && ruleSetOrigin != noSourceRuleSets:
		scenarioNotice = []string{keptRuleSetsNotice(src.Name, ruleSetOrigin)}
	default:
		sc := *res.Scenario
		if len(parsedGroupRenames) > 0 {
			sc.Rules = append([]model.ScenarioRule(nil), sc.Rules...)
			if to, ok := parsedGroupRenames[sc.FinalLineID]; ok {
				sc.FinalLineID = to
			}
			for i := range sc.Rules {
				if to, ok := parsedGroupRenames[sc.Rules[i].LineID]; ok {
					sc.Rules[i].LineID = to
				}
			}
		}
		ownScenarioID := ""
		if scenarioIdx >= 0 {
			ownScenarioID = outLib.Scenarios[scenarioIdx].ID
			sc.ID = ownScenarioID
		}
		replaceSourceRuleSets(outLib, src.ID, res.RuleSets, ownScenarioID)
		if scenarioIdx >= 0 {
			outLib.Scenarios[scenarioIdx] = sc
		} else {
			scenarioIdx = len(outLib.Scenarios)
			outLib.Scenarios = append(outLib.Scenarios, sc)
		}
	}
	if res.Scenario != nil {
		if scenarioIdx >= 0 {
			// Report the ID the scenario really has in the library (an earlier build may have named it).
			res.Scenario.ID = outLib.Scenarios[scenarioIdx].ID
			if outLib.Settings.ActiveScenarioID == "" {
				outLib.Settings.ActiveScenarioID = res.Scenario.ID
			}
		}
	}

	if sourceExisted {
		renameLegacyRuleSets(outLib, src.ID, res)
	}

	chainWarnings, pruneWarnings, err := settleMergedLibrary(outLib, outCreds, state)
	if err != nil {
		return nil, nil, MergeReport{}, fmt.Errorf("合并订阅后配置校验失败：%w", err)
	}
	summary := allLinesDisabledSummary(outLib, src, state)
	importWarnings := mergeWarnings(summary, res.Source.ImportWarnings, engineWarnings, chainWarnings, detourWarnings)
	setSourceImportWarnings(outLib, src.ID, importWarnings)

	var preservedNotice []string
	if preserved {
		preservedNotice = []string{fmt.Sprintf("来源「%s」已存在：已更新节点，并保留你对该来源场景与线路组的修改", src.Name)}
	}
	return outLib, outCreds, MergeReport{
		Warnings: mergeWarnings(importWarnings, remap.warnings, pruneWarnings),
		Notes:    mergeWarnings(res.notes, preservedNotice, scenarioNotice, remap.notes, groupNotes),
	}, nil
}

// hasSource reports whether lib holds a source with the given ID.
func hasSource(lib *model.Library, sourceID string) bool {
	if lib == nil {
		return false
	}
	for _, s := range lib.Sources {
		if s.ID == sourceID {
			return true
		}
	}
	return false
}

// ruleSetOrigin tells where the rule sets of a source in the library came from.
type ruleSetOrigin int

const (
	noSourceRuleSets ruleSetOrigin = iota
	parsedRuleSets                 // all generated by a subscription parse, which always comes with a scenario
	mixedRuleSets                  // some generated by a parse, some not (migrated from the legacy library)
	migratedRuleSets               // none generated by a parse: the source never had a scenario of its own
)

// sourceRuleSetOrigin classifies the rule sets of sourceID in lib by their IDs: a parse names them
// "<source slug>-rs-…-<hash>"; the legacy migration names them after their content.
func sourceRuleSetOrigin(lib *model.Library, sourceID string) ruleSetOrigin {
	parsed, other := 0, 0
	for _, rs := range lib.RuleSets {
		if rs.SourceID != sourceID {
			continue
		}
		if looksGeneratedFor(sourceID, "rs-", rs.ID) {
			parsed++
		} else {
			other++
		}
	}
	switch {
	case parsed == 0 && other == 0:
		return noSourceRuleSets
	case other == 0:
		return parsedRuleSets
	case parsed == 0:
		return migratedRuleSets
	default:
		return mixedRuleSets
	}
}

// keptRuleSetsNotice explains why a repeated import did not create the source's scenario. Only rule
// sets a parse generated prove the source once had a scenario of its own that the user deleted; and
// "delete the source and import it again" would also delete the groups and rule sets that scenarios
// migrated from the legacy library use, so it is only suggested when every rule set came from a parse.
func keptRuleSetsNotice(sourceName string, origin ruleSetOrigin) string {
	switch origin {
	case parsedRuleSets:
		return fmt.Sprintf("来源「%s」自带的场景已被删除，本次未重建；如需恢复请删除来源后重新导入", sourceName)
	case mixedRuleSets:
		return fmt.Sprintf("来源「%s」自带的场景已被删除，本次未重建；该来源的规则保留在你现有的场景里", sourceName)
	default:
		return fmt.Sprintf("来源「%s」的规则保留在你现有的场景里，本次未新建场景", sourceName)
	}
}

// Refresh re-parses newContent for an existing sourceID, preserves user scenarios and manual
// selector groups, cleans up removed node references and stale credentials, and validates the library.
func Refresh(lib *model.Library, creds model.Credentials, sourceID string, newContent []byte) (*model.Library, model.Credentials, error) {
	outLib, outCreds, _, err := RefreshWithWarnings(lib, creds, sourceID, newContent)
	return outLib, outCreds, err
}

// RefreshWithWarnings re-parses newContent for an existing sourceID, preserves user scenarios and manual
// selector groups, cleans up removed node references and stale credentials, validates the library,
// and returns deduplicated import and fallback warnings.
//
// Lines the user disabled stay disabled, lines the sing-box engine refuses to instantiate are
// disabled with a warning, and nodes that newly appeared in the subscription are appended to the
// subscription's own static groups that already exist in the library.
func RefreshWithWarnings(lib *model.Library, creds model.Credentials, sourceID string, newContent []byte) (*model.Library, model.Credentials, []string, error) {
	outLib, outCreds, report, err := RefreshWithNotes(lib, creds, sourceID, newContent)
	return outLib, outCreds, report.Warnings, err
}

// RefreshWithNotes is RefreshWithWarnings returning the merge's notes next to its warnings.
func RefreshWithNotes(lib *model.Library, creds model.Credentials, sourceID string, newContent []byte) (*model.Library, model.Credentials, MergeReport, error) {
	if lib == nil {
		return nil, nil, MergeReport{}, errors.New("配置库为空")
	}

	var existingSrc *model.Source
	for i := range lib.Sources {
		if lib.Sources[i].ID == sourceID {
			existingSrc = &lib.Sources[i]
			break
		}
	}
	if existingSrc == nil {
		return nil, nil, MergeReport{}, fmt.Errorf("找不到来源 %q", sourceID)
	}

	parseOpts := ParseOptions{
		SourceID:   existingSrc.ID,
		SourceName: existingSrc.Name,
		SourceURL:  existingSrc.URL,
		LinesOnly:  true,
	}
	// The stored ID is used verbatim; normalizing it again could attach the lines to another ID.
	res, err := parseWithSourceID(newContent, parseOpts, existingSrc.ID)
	if err != nil {
		return nil, nil, MergeReport{}, err
	}

	outLib, err := cloneLibrary(lib)
	if err != nil {
		return nil, nil, MergeReport{}, err
	}
	outCreds := cloneCredentials(creds)

	// Collect the lines currently owned by sourceID before they are replaced.
	oldRefs := map[string]bool{}
	oldSourceLineIDs := map[string]bool{}
	var oldSourceLines []model.Line
	for _, ln := range outLib.Lines {
		if ln.SourceID == sourceID {
			oldSourceLineIDs[ln.ID] = true
			oldSourceLines = append(oldSourceLines, ln)
			collectLineCredRefs(ln, oldRefs)
		}
	}

	newLines := cloneLines(res.Lines)

	// The subscription's own proxy groups: migrated groups are matched to them by name, and the
	// static ones in the library pick up the nodes the provider added.
	fullOpts := parseOpts
	fullOpts.LinesOnly = false
	var declaredGroups []model.LineGroup
	full, fullErr := parseWithSourceID(newContent, fullOpts, existingSrc.ID)
	if fullErr != nil {
		full = nil
	}
	if full != nil && !full.defaultGroups {
		declaredGroups = full.Groups
	}

	// A source migrated by an earlier build gets its nodes and groups renamed to the stable IDs
	// first, so that everything below matches them like any other source's.
	remap := remapLegacySourceIDs(outLib, *existingSrc, oldSourceLines, newLines, declaredGroups, creds, res.Credentials)
	remap.settleOldLineIDs(oldSourceLineIDs)
	keepUserLineNames(newLines, oldSourceLines, remap)

	state := &mergeState{
		sourceID:         sourceID,
		oldSourceLineIDs: oldSourceLineIDs,
		oldRefs:          oldRefs,
		newCreds:         res.Credentials,
		newLineIDs:       lineIDSet(newLines),
		engineDisabled:   map[string]bool{},
		names:            newNameBook(lib),
		sourceName:       existingSrc.Name,
		sourceLinked:     strings.TrimSpace(existingSrc.URL) != "",
	}
	state.detoursBefore, state.usableBefore = targetsBefore(outLib, sourceID, remap)
	engineWarnings := disableEngineRejectedLines(res.Source, newLines, res.Credentials, state.engineDisabled)
	inheritUserDisabledLines(lib, res.Source, newLines, oldSourceLines, outCreds, remap)

	// Update source metadata while preserving user's auto-update interval.
	for i := range outLib.Sources {
		if outLib.Sources[i].ID == sourceID {
			outLib.Sources[i].UpdatedAt = time.Now().Unix()
			break
		}
	}

	// Replace lines from sourceID in place.
	var updatedLines []model.Line
	inserted := false
	for _, ln := range outLib.Lines {
		if ln.SourceID == sourceID {
			if !inserted {
				updatedLines = append(updatedLines, newLines...)
				inserted = true
			}
			continue
		}
		updatedLines = append(updatedLines, ln)
	}
	if !inserted {
		updatedLines = append(updatedLines, newLines...)
	}
	outLib.Lines = updatedLines

	// Subscription-owned static groups (Clash / Surge proxy groups) do not follow the source, so
	// nodes the provider added since the last update are appended to them here.
	var groupNotes []string
	if hasOwnedStaticGroup(outLib, sourceID) {
		groupNotes = appendNewLinesToExistingGroups(outLib, declaredGroups, newLines, oldSourceLineIDs)
	}
	detourWarnings := settleNewLineDetours(outLib, res.pendingGroupDetours, state.newLineIDs)
	renameLegacyRuleSets(outLib, sourceID, full)

	// Prune stale references and credentials, validate, and check front-proxy chains.
	chainWarnings, pruneWarnings, err := settleMergedLibrary(outLib, outCreds, state)
	if err != nil {
		return nil, nil, MergeReport{}, fmt.Errorf("刷新订阅后配置校验失败：%w", err)
	}
	summary := allLinesDisabledSummary(outLib, res.Source, state)
	importWarnings := mergeWarnings(summary, res.Source.ImportWarnings, engineWarnings, chainWarnings, detourWarnings)
	setSourceImportWarnings(outLib, sourceID, importWarnings)

	return outLib, outCreds, MergeReport{
		Warnings: mergeWarnings(importWarnings, remap.warnings, pruneWarnings),
		Notes:    mergeWarnings(res.notes, remap.notes, groupNotes),
	}, nil
}

// keepUserLineNames gives each new line that continues an old line of the source (same stable ID,
// the ID a migrated line was matched to, or the ID one of several same-named nodes shifted to) the
// name the old line had. A line's stable ID is derived from the name the subscription gives it, so
// the two can only differ when the user renamed the line in XDial (or a migrated node was matched by
// its server and port); that name stays. A node that left while another one took its ID
// (remap.replaced) passes nothing on.
func keepUserLineNames(newLines, oldSourceLines []model.Line, remap legacyRemap) {
	oldName := make(map[string]string, len(oldSourceLines))
	for _, old := range oldSourceLines {
		if !remap.continuesOldLine(old) {
			continue
		}
		if name := strings.TrimSpace(old.Name); name != "" {
			oldName[remap.mappedLineID(old.ID)] = old.Name
		}
	}
	for i := range newLines {
		if name, ok := oldName[newLines[i].ID]; ok && name != newLines[i].Name {
			newLines[i].Name = name
		}
	}
}

// mergeState is what the closing steps of a merge need to know about the source being updated.
type mergeState struct {
	sourceID         string
	oldSourceLineIDs map[string]bool   // the source's line IDs before this merge
	oldRefs          map[string]bool   // credential refs of the source's previous lines
	newCreds         model.Credentials // credentials parsed from the subscription
	newLineIDs       map[string]bool   // the source's line IDs after this merge
	engineDisabled   map[string]bool   // lines this merge disabled because the engine refused them
	names            nameBook          // names of the library before the merge, for warnings
	selectedBefore   map[string]string // each group's selection before the cleanup, by group ID
	// detoursBefore is the front proxy (extra.detour, "" for none) every line had before the merge,
	// and usableBefore whether a line or group could be used then, both keyed by the ID after the
	// merge (see targetsBefore). A line or group missing from them is new.
	detoursBefore map[string]string
	usableBefore  map[string]bool
	// sourceName and sourceLinked (the source has a subscription link) say how the source's lines
	// are merged again: by a refresh, or by importing the same content under the same name.
	sourceName   string
	sourceLinked bool

	// scenariosFellBackToDirect counts the scenarios whose fallback exit the cleanup had to set to
	// direct because nothing usable was left.
	scenariosFellBackToDirect int
}

// targetsBefore records, for lib, the library about to be merged into, the front proxy (extra.detour,
// "" for none) of every line and whether every line and group could be used (an enabled line, a group
// with a usable member), by the ID each has after the merge. It must run after remapLegacySourceIDs,
// which has already pointed the references at the new IDs and renamed the groups: an old line of the
// source is recorded under the ID it continues as (remap.mappedLineID), and one that left while
// another node took its ID (remap.replaced) is not recorded, since the line with that ID is new.
func targetsBefore(lib *model.Library, sourceID string, remap legacyRemap) (detours map[string]string, usable map[string]bool) {
	detours = make(map[string]string, len(lib.Lines))
	usable = map[string]bool{model.LineDirect: true, model.LineBlock: true}
	enabledBySource := map[string][]model.Line{}
	for _, ln := range lib.Lines {
		if ln.SourceID == sourceID {
			if remap.replaced[ln.ID] {
				continue
			}
			ln.ID = remap.mappedLineID(ln.ID)
		}
		detour, _ := ln.Extra["detour"].(string)
		detours[ln.ID] = strings.TrimSpace(detour)
		usable[ln.ID] = ln.IsEnabled()
		if ln.IsEnabled() && ln.SourceID != "" {
			enabledBySource[ln.SourceID] = append(enabledBySource[ln.SourceID], ln)
		}
	}
	groupByID := make(map[string]model.LineGroup, len(lib.Groups))
	for _, g := range lib.Groups {
		groupByID[g.ID] = g
	}
	var groupUsable func(id string, visiting map[string]bool) bool
	groupUsable = func(id string, visiting map[string]bool) bool {
		if ok, known := usable[id]; known {
			return ok
		}
		grp, isGroup := groupByID[id]
		if !isGroup || visiting[id] {
			return false
		}
		visiting[id] = true
		defer delete(visiting, id)
		for _, m := range effectiveGroupMembersFromIndex(grp, enabledBySource) {
			if groupUsable(m, visiting) {
				usable[id] = true
				return true
			}
		}
		return false
	}
	for _, g := range lib.Groups {
		usable[g.ID] = groupUsable(g.ID, map[string]bool{})
	}
	return detours, usable
}

func lineIDSet(lines []model.Line) map[string]bool {
	out := make(map[string]bool, len(lines))
	for _, ln := range lines {
		out[ln.ID] = true
	}
	return out
}

func unionIDSets(sets ...map[string]bool) map[string]bool {
	out := map[string]bool{}
	for _, set := range sets {
		for id := range set {
			out[id] = true
		}
	}
	return out
}

// settleMergedLibrary finishes a merge once the source's lines, groups, rule sets and scenario are in
// place: stale references are pruned, credentials are merged and the library is validated. Lines that
// carry a front proxy are then checked by the engine together with their whole chain (which only
// exists in the merged library); if that disables a line the references are pruned once more.
//
// The cleanup runs a second time when the engine refuses a chain it left in place, and either run
// may move a group's selection. The selections are taken once, before the first run, and the moves
// are reported once, from what the user had selected to what the last run left selected: a
// selection the first run only picked in passing is never presented as the user's.
func settleMergedLibrary(outLib *model.Library, outCreds model.Credentials, st *mergeState) (chainWarnings, pruneWarnings []string, err error) {
	st.selectedBefore = groupSelections(outLib)
	pruneWarnings, reselections := pruneStaleReferences(outLib, st)
	pruneAndMergeCredentials(outLib, outCreds, st.oldRefs, st.newCreds)
	if err := outLib.Validate(); err != nil {
		return nil, nil, err
	}
	chainWarnings = disableEngineRejectedChains(outLib, outCreds, st.newLineIDs, st.engineDisabled)
	if len(chainWarnings) > 0 {
		var again []string
		again, reselections = pruneStaleReferences(outLib, st)
		pruneWarnings = mergeWarnings(pruneWarnings, again)
		if err := outLib.Validate(); err != nil {
			return nil, nil, err
		}
	}
	return chainWarnings, mergeWarnings(pruneWarnings, reselections), nil
}

// groupSelections maps each group's ID to its selection.
func groupSelections(lib *model.Library) map[string]string {
	out := make(map[string]string, len(lib.Groups))
	for _, g := range lib.Groups {
		out[g.ID] = g.Selected
	}
	return out
}

// frontProxyDroppedWarning tells the user that ln lost its front proxy (called targetName), which is
// unusable for reason, and what that means for ln; restore says how the front proxy comes back
// (restoreFrontProxyHint), "" when it does not by itself.
func frontProxyDroppedWarning(ln model.Line, targetName, reason, restore string) string {
	msg := fmt.Sprintf("线路「%s」的前置代理「%s」%s，已取消前置代理", ln.Name, targetName, reason)
	switch {
	case restore == "" && ln.IsEnabled():
		return msg + "，该线路将直接连接"
	case restore == "":
		return msg + "，该线路当前已停用，重新启用后将直接连接"
	case ln.IsEnabled():
		return msg + "，该线路将直接连接；" + restore
	default:
		return msg + "（这条线路本身当前也已停用）；" + restore
	}
}

// restoreFrontProxyHint says how the front proxy (called targetName) dropped from line lineID comes
// back, or "" when it does not by itself. Only a line of the merged source gets it back: its
// definition is the source's content, which names the front proxy again on every merge, and a later
// merge keeps it once the target, still in the library (exists), can be used again. A line of
// another source lost it for good.
//
// A source with a subscription link is merged again by refreshing it. One imported from text or a
// file has no refresh: the same content imported again under the same source name (or with the name
// left empty, for the unnamed import source) lands on it. A target the engine refused needs content
// in which it is fixed, so for that one the import is not of "the same content".
func restoreFrontProxyHint(st *mergeState, lineID, targetName string, exists, byEngine, isGroup bool) string {
	if !exists || !st.newLineIDs[lineID] {
		return ""
	}
	var condition string
	switch {
	case byEngine && st.sourceLinked:
		condition = fmt.Sprintf("订阅里的「%s」配置修好后", targetName)
	case byEngine:
		condition = fmt.Sprintf("导入内容里的「%s」配置修好后", targetName)
	case isGroup:
		condition = fmt.Sprintf("线路组「%s」里有可用节点后", targetName)
	default:
		condition = fmt.Sprintf("启用「%s」后", targetName)
	}
	if st.sourceLinked {
		return condition + "，下次刷新订阅会恢复前置代理"
	}
	content := "同一份内容"
	if byEngine {
		content = ""
	}
	var again string
	switch name := strings.TrimSpace(st.sourceName); {
	case st.sourceID == unnamedImportSourceID:
		again = "来源名称留空再次导入" + content
	case name != "":
		again = fmt.Sprintf("用同一个来源名称「%s」再次导入%s", name, content)
	default:
		again = "再次导入" + content + "到这个来源"
	}
	return condition + "，" + again + "时会恢复前置代理"
}

// allLinesDisabledSummary is the headline warning for a source this merge left without a usable
// node because the engine refused some of them. Without it the user only sees one warning per node
// and has to add them up. Nodes the user disabled are the user's own decision and never trigger it;
// the scenarios are only said to have fallen back to direct when the cleanup really did that.
func allLinesDisabledSummary(lib *model.Library, src model.Source, st *mergeState) []string {
	total, enabled, byEngine := 0, 0, 0
	for _, ln := range lib.Lines {
		if ln.SourceID != src.ID {
			continue
		}
		total++
		if ln.IsEnabled() {
			enabled++
		} else if st.engineDisabled[ln.ID] {
			byEngine++
		}
	}
	if total == 0 || enabled > 0 || byEngine == 0 {
		return nil
	}
	if st.scenariosFellBackToDirect > 0 {
		return []string{fmt.Sprintf("来源「%s」的 %d 个节点全部被停用，相关场景已回退为直连", src.Name, total)}
	}
	return []string{fmt.Sprintf("来源「%s」的 %d 个节点全部被停用", src.Name, total)}
}

func setSourceImportWarnings(lib *model.Library, sourceID string, warnings []string) {
	for i := range lib.Sources {
		if lib.Sources[i].ID == sourceID {
			lib.Sources[i].ImportWarnings = warnings
			return
		}
	}
}

// settleNewLineDetours finishes the front proxies of the lines that were just merged: a front proxy
// naming a group the parse did not import is pointed at that group if lib holds it (and dropped with
// a warning otherwise), and chains that lead back to their own line are cut.
func settleNewLineDetours(lib *model.Library, pending []pendingGroupDetour, newLineIDs map[string]bool) []string {
	var warnings []string
	if len(pending) > 0 {
		groupIDs := make(map[string]bool, len(lib.Groups))
		for _, g := range lib.Groups {
			groupIDs[g.ID] = true
		}
		lineIdx := make(map[string]int, len(lib.Lines))
		for i, ln := range lib.Lines {
			lineIdx[ln.ID] = i
		}
		for _, p := range pending {
			idx, ok := lineIdx[p.lineID]
			if !ok {
				continue
			}
			if groupIDs[p.groupID] {
				setLineDetour(&lib.Lines[idx], p.groupID)
				continue
			}
			warnings = append(warnings, fmt.Sprintf("节点「%s」的前置代理是线路组「%s」，配置库中没有这个组，已忽略前置代理，该节点将直接连接", p.lineName, p.groupName))
		}
	}
	dropCyclicDetours(lib.Lines, lib.Groups, newLineIDs, func(msg string) {
		warnings = append(warnings, msg)
	})
	return warnings
}

// generatedScenarioIndex finds the scenario generated for sourceID in lib: the one carrying parsedID,
// or, for a source whose ID is long enough to need a hash in it, the short form an earlier build
// used. The short form can coincide with another source's scenario, so it only counts when the
// scenario visibly belongs to this source (it uses one of its rule sets, lines or groups).
func generatedScenarioIndex(lib *model.Library, sourceID, parsedID string, ownsTarget func(string) bool) int {
	for i := range lib.Scenarios {
		if lib.Scenarios[i].ID == parsedID {
			return i
		}
	}
	legacyID := legacyGeneratedScenarioID(sourceID)
	if legacyID == parsedID {
		return -1
	}
	ruleSetSource := make(map[string]string, len(lib.RuleSets))
	for _, rs := range lib.RuleSets {
		ruleSetSource[rs.ID] = rs.SourceID
	}
	for i, sc := range lib.Scenarios {
		if sc.ID != legacyID {
			continue
		}
		if ownsTarget(sc.FinalLineID) {
			return i
		}
		for _, r := range sc.Rules {
			if ruleSetSource[r.RuleSetID] == sourceID || ownsTarget(r.LineID) {
				return i
			}
		}
	}
	return -1
}

// renameLegacyRuleSets gives the inline rule sets of sourceID that still carry the name an earlier
// build generated for them ("订阅规则 -> direct (#3)") the name parsed now ("Lab · 直连"). Only a
// name that reads exactly as generated for the same segment is replaced: any other name is the
// user's. parsed must be a full (not lines-only) parse of the source; nil does nothing.
func renameLegacyRuleSets(lib *model.Library, sourceID string, parsed *ParseResult) {
	if lib == nil || parsed == nil || len(parsed.legacyRuleSetNames) == 0 {
		return
	}
	current := make(map[string]string, len(parsed.RuleSets))
	for _, rs := range parsed.RuleSets {
		current[rs.ID] = rs.Name
	}
	for i := range lib.RuleSets {
		rs := &lib.RuleSets[i]
		if rs.SourceID != sourceID || rs.Kind != model.RuleSetInline {
			continue
		}
		if legacy, ok := parsed.legacyRuleSetNames[rs.ID]; ok && rs.Name == legacy && current[rs.ID] != "" {
			rs.Name = current[rs.ID]
		}
	}
}

// replaceSourceRuleSets swaps in the rule sets parsed for sourceID. The source's rule sets are never
// wiped and rebuilt: one that is parsed again is replaced where it stands, and one the subscription
// no longer produces is only dropped when no scenario other than the source's own generated scenario
// (ownScenarioID, about to be replaced as well) still uses it.
func replaceSourceRuleSets(lib *model.Library, sourceID string, parsed []model.RuleSet, ownScenarioID string) {
	parsedByID := make(map[string]model.RuleSet, len(parsed))
	for _, rs := range parsed {
		parsedByID[rs.ID] = rs
	}
	usedElsewhere := map[string]bool{}
	for _, sc := range lib.Scenarios {
		if ownScenarioID != "" && sc.ID == ownScenarioID {
			continue
		}
		for _, r := range sc.Rules {
			usedElsewhere[r.RuleSetID] = true
		}
	}
	placed := make(map[string]bool, len(parsed))
	out := make([]model.RuleSet, 0, len(lib.RuleSets)+len(parsed))
	for _, rs := range lib.RuleSets {
		if fresh, reparsed := parsedByID[rs.ID]; reparsed {
			placed[rs.ID] = true
			if rs.SourceID == sourceID {
				out = append(out, fresh)
			} else {
				out = append(out, rs)
			}
			continue
		}
		if rs.SourceID == sourceID && !usedElsewhere[rs.ID] {
			continue
		}
		out = append(out, rs)
	}
	for _, rs := range parsed {
		if !placed[rs.ID] {
			placed[rs.ID] = true
			out = append(out, rs)
		}
	}
	lib.RuleSets = out
}

// ownedGroupIDPrefix is the ID prefix stableIDTracker.groupID gives every group generated for sourceID.
func ownedGroupIDPrefix(sourceID string) string {
	return sourceIDSlug(sourceID) + "-grp-"
}

// isGeneratedGroupOf reports whether g carries exactly the ID a parse of sourceID gives a group with
// g's name: the proxy groups of the subscription, and the default urltest group, are hashed on their
// own name; the default selector (named like the source) on that name plus " 节点选择". A group the
// user renamed no longer verifies.
func isGeneratedGroupOf(sourceID string, g model.LineGroup) bool {
	name := strings.TrimSpace(g.Name)
	return isGeneratedIDFrom(g.ID, groupIDBase(sourceID, name)) ||
		isGeneratedIDFrom(g.ID, groupIDBase(sourceID, defaultSelectorGroupHashName(name)))
}

// generatedGroupOwner returns the source of lib a parse of which generates exactly g's ID, or "" when
// no source verifies (a renamed group, or one that was not generated at all).
func generatedGroupOwner(lib *model.Library, g model.LineGroup) string {
	for _, src := range lib.Sources {
		if strings.HasPrefix(g.ID, ownedGroupIDPrefix(src.ID)) && isGeneratedGroupOf(src.ID, g) {
			return src.ID
		}
	}
	return ""
}

// mayBeGeneratedStaticGroup reports whether g is a static group that a parse of sourceID may have
// generated: its ID has the source's group prefix, and the ID's hash does not prove it was generated
// for another source whose ID happens to start with the same 20 characters.
func mayBeGeneratedStaticGroup(lib *model.Library, g model.LineGroup, sourceID string) bool {
	if g.FollowSourceID != "" || !strings.HasPrefix(g.ID, ownedGroupIDPrefix(sourceID)) {
		return false
	}
	owner := generatedGroupOwner(lib, g)
	return owner == "" || owner == sourceID
}

// hasOwnedStaticGroup reports whether lib holds a group generated for sourceID whose members are a
// static list (it does not follow the source and therefore never picks up new nodes by itself).
func hasOwnedStaticGroup(lib *model.Library, sourceID string) bool {
	for _, g := range lib.Groups {
		if mayBeGeneratedStaticGroup(lib, g, sourceID) {
			return true
		}
	}
	return false
}

// sourceGroupIDs returns the IDs of lib's groups that belong to sourceID: the groups that follow it
// and the static groups generated for it. A static group belongs to the source when its ID is exactly
// what a parse of the source generates for its name (see isGeneratedGroupOf); when the ID only has
// the source's prefix (it carries just the first 20 characters of the source ID) and its hash does
// not verify against any source (renamed group), it counts unless all of its nodes come from other
// sources. sourceLineIDs holds the source's line IDs, old and new.
func sourceGroupIDs(lib *model.Library, sourceID string, sourceLineIDs map[string]bool) map[string]bool {
	isLine := make(map[string]bool, len(lib.Lines))
	for _, ln := range lib.Lines {
		isLine[ln.ID] = true
	}
	out := map[string]bool{}
	for _, g := range lib.Groups {
		switch {
		case g.FollowSourceID == sourceID:
			out[g.ID] = true
		case !mayBeGeneratedStaticGroup(lib, g, sourceID):
		case generatedGroupOwner(lib, g) == sourceID:
			out[g.ID] = true
		default:
			hasOwnLine, hasForeignLine := false, false
			for _, m := range g.Members {
				if sourceLineIDs[m] {
					hasOwnLine = true
				} else if isLine[m] {
					hasForeignLine = true
				}
			}
			if hasOwnLine || !hasForeignLine {
				out[g.ID] = true
			}
		}
	}
	return out
}

// appendNewLinesToExistingGroups syncs newly appeared nodes into static groups that already exist in
// lib. For every parsed group with the same ID it appends the members the subscription currently
// lists for that group which are lines that did not belong to the source before this update.
// Existing member order, members the user removed, Selected and Mode are left untouched, and groups
// missing from lib are not created.
func appendNewLinesToExistingGroups(lib *model.Library, parsedGroups []model.LineGroup, newLines []model.Line, oldSourceLineIDs map[string]bool) []string {
	if len(parsedGroups) == 0 {
		return nil
	}
	newLineByID := make(map[string]model.Line, len(newLines))
	for _, ln := range newLines {
		if !oldSourceLineIDs[ln.ID] {
			newLineByID[ln.ID] = ln
		}
	}
	if len(newLineByID) == 0 {
		return nil
	}
	groupIdx := make(map[string]int, len(lib.Groups))
	for i, g := range lib.Groups {
		groupIdx[g.ID] = i
	}

	var warnings []string
	for _, parsed := range parsedGroups {
		idx, ok := groupIdx[parsed.ID]
		if !ok {
			continue
		}
		grp := &lib.Groups[idx]
		if grp.FollowSourceID != "" {
			continue
		}
		present := make(map[string]bool, len(grp.Members))
		for _, m := range grp.Members {
			present[m] = true
		}
		// What the subscription lists for this group now; a group it declares as "all nodes"
		// (follows the source) lists every line, even if the library's copy is a static list.
		parsedMembers := parsed.Members
		if parsed.FollowSourceID != "" {
			parsedMembers = append([]string(nil), parsed.Members...)
			for _, ln := range newLines {
				if ln.SourceID == parsed.FollowSourceID {
					parsedMembers = append(parsedMembers, ln.ID)
				}
			}
		}
		added := 0
		for _, m := range parsedMembers {
			ln, isNewLine := newLineByID[m]
			if !isNewLine || present[m] {
				continue
			}
			if grp.Mode == model.GroupModeURLTest && (ln.Type == model.LineTypeOpenConnect || ln.Type == model.LineTypeTailscale) {
				continue
			}
			present[m] = true
			grp.Members = append(grp.Members, m)
			added++
		}
		if added > 0 {
			warnings = append(warnings, fmt.Sprintf("线路组「%s」已加入 %d 个新节点", grp.Name, added))
		}
	}
	return warnings
}

// disableEngineRejectedLines asks the sing-box engine itself which of lines it cannot instantiate
// (unsupported flow, cipher, plugin, obfs ...), disables those lines in place, records them in
// engineDisabled and returns one warning per rejected line. A single bad node must never keep a whole
// scenario from starting.
func disableEngineRejectedLines(src model.Source, lines []model.Line, creds model.Credentials, engineDisabled map[string]bool) []string {
	rejected := findEngineRejectedLines(src, lines, creds)
	if len(rejected) == 0 {
		return nil
	}
	var warnings []string
	for i := range lines {
		rejectErr, bad := rejected[lines[i].ID]
		if !bad {
			continue
		}
		lines[i].Enabled = model.BoolPtr(false)
		engineDisabled[lines[i].ID] = true
		warnings = append(warnings, fmt.Sprintf("节点「%s」已停用：它的配置无法使用（%s）", lines[i].Name, compiler.ShortEngineReason(rejectErr)))
	}
	return warnings
}

// findEngineRejectedLines probes every enabled line of lines in a library that contains nothing but
// the source and these lines, so the verdict depends only on the node definitions themselves: front
// proxies (extra.detour) are left out of the probe copies, because their targets (other lines, or
// groups that only exist in the real library) are judged on their own and the chain as a whole is
// checked by disableEngineRejectedChains once the library is merged. Credentials that are missing
// are stood in for by placeholders, so a lost secret never hides what the engine thinks of the node.
func findEngineRejectedLines(src model.Source, lines []model.Line, creds model.Credentials) map[string]error {
	var ids []string
	for _, ln := range lines {
		if ln.IsEnabled() {
			ids = append(ids, ln.ID)
		}
	}
	if len(ids) == 0 {
		return nil
	}
	probeLines := cloneLines(lines)
	for i := range probeLines {
		delete(probeLines[i].Extra, "detour")
	}
	// Only the ID matters to the probe; name and kind are fixed so that an unusual source can never
	// make the probe library itself invalid (which would silently turn the probe off).
	probeSrc := model.Source{ID: src.ID, Name: "引擎探测", Kind: model.SourceImported}
	probeLib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Sources:       []model.Source{probeSrc},
		Lines:         probeLines,
		Settings:      model.DefaultLibrary().Settings,
	}
	return compiler.FindEngineRejectedLines(probeLib, compiler.FillMissingCredentials(probeLib, creds), ids)
}

// disableEngineRejectedChains lets the engine instantiate the candidate lines that carry a front
// proxy together with their real detour targets, in the merged (and already valid) library. Every
// line was accepted on its own before, so a rejection here is about the combination; the line is
// disabled, recorded in engineDisabled and reported.
func disableEngineRejectedChains(lib *model.Library, creds model.Credentials, candidates map[string]bool, engineDisabled map[string]bool) []string {
	var ids []string
	for _, ln := range lib.Lines {
		if candidates[ln.ID] && ln.IsEnabled() && lineDetour(ln) != "" {
			ids = append(ids, ln.ID)
		}
	}
	if len(ids) == 0 {
		return nil
	}
	rejected := compiler.FindEngineRejectedLines(lib, compiler.FillMissingCredentials(lib, creds), ids)
	if len(rejected) == 0 {
		return nil
	}
	var warnings []string
	for i := range lib.Lines {
		rejectErr, bad := rejected[lib.Lines[i].ID]
		if !bad {
			continue
		}
		lib.Lines[i].Enabled = model.BoolPtr(false)
		engineDisabled[lib.Lines[i].ID] = true
		warnings = append(warnings, fmt.Sprintf("节点「%s」已停用：它接上前置代理后无法使用（%s）", lib.Lines[i].Name, compiler.ShortEngineReason(rejectErr)))
	}
	return warnings
}

// inheritUserDisabledLines keeps lines the user disabled (matched by their stable line ID, or by the
// stable ID remap gave a line migrated from the legacy library) disabled after the source's lines are
// replaced. A previous line that is disabled only because the engine rejected its old definition is
// not treated as a user choice: once the provider fixes that node the fresh engine probe alone
// decides whether it is enabled.
//
// The old definition is probed the way it was judged when it got disabled: on its own with
// placeholders for credentials that are no longer stored (a missing secret is not a user decision),
// and, if it carries a front proxy, together with its chain in oldLib, the library before this merge.
func inheritUserDisabledLines(oldLib *model.Library, src model.Source, newLines []model.Line, oldSourceLines []model.Line, oldCreds model.Credentials, remap legacyRemap) {
	newIdx := make(map[string]int, len(newLines))
	for i, ln := range newLines {
		newIdx[ln.ID] = i
	}
	// newIndexOf finds the new line an old one continues as.
	newIndexOf := func(oldID string) (int, bool) {
		i, ok := newIdx[remap.mappedLineID(oldID)]
		return i, ok
	}
	var disabledOld []model.Line
	for _, old := range oldSourceLines {
		if old.IsEnabled() || !remap.continuesOldLine(old) {
			continue
		}
		if _, stillPresent := newIndexOf(old.ID); !stillPresent {
			continue
		}
		probe := old
		probe.Enabled = nil
		disabledOld = append(disabledOld, probe)
	}
	if len(disabledOld) == 0 {
		return
	}
	engineDisabled := findEngineRejectedLines(src, disabledOld, oldCreds)

	// Chains: only the lines whose own definition the engine accepts are worth a second look.
	chained := map[string]bool{}
	for _, old := range disabledOld {
		if _, byEngine := engineDisabled[old.ID]; !byEngine && lineDetour(old) != "" {
			chained[old.ID] = true
		}
	}
	if len(chained) > 0 && oldLib != nil {
		probeLib := *oldLib
		probeLib.Lines = append([]model.Line(nil), oldLib.Lines...)
		var ids []string
		for i := range probeLib.Lines {
			if chained[probeLib.Lines[i].ID] {
				probeLib.Lines[i].Enabled = nil
				ids = append(ids, probeLib.Lines[i].ID)
			}
		}
		for id, rejectErr := range compiler.FindEngineRejectedLines(&probeLib, compiler.FillMissingCredentials(&probeLib, oldCreds), ids) {
			if engineDisabled == nil {
				engineDisabled = map[string]error{}
			}
			engineDisabled[id] = rejectErr
		}
	}

	for _, old := range disabledOld {
		if _, byEngine := engineDisabled[old.ID]; byEngine {
			continue
		}
		if i, ok := newIndexOf(old.ID); ok {
			newLines[i].Enabled = model.BoolPtr(false)
		}
	}
}

// cloneLines copies the lines so that what the merge does to them (toggling Enabled, setting or
// dropping extra.detour) never alters the ParseResult handed in by (and returned to) the caller.
// Extra is the only part the merge writes into, so it is the part that is copied deeply.
func cloneLines(lines []model.Line) []model.Line {
	out := append([]model.Line(nil), lines...)
	for i := range out {
		if out[i].Extra != nil {
			out[i].Extra, _ = cloneExtraValue(out[i].Extra).(map[string]any)
		}
	}
	return out
}

func cloneExtraValue(v any) any {
	switch x := v.(type) {
	case map[string]any:
		out := make(map[string]any, len(x))
		for k, item := range x {
			out[k] = cloneExtraValue(item)
		}
		return out
	case []any:
		out := make([]any, len(x))
		for i, item := range x {
			out[i] = cloneExtraValue(item)
		}
		return out
	case []string:
		return append([]string(nil), x...)
	default:
		return v
	}
}

// pruneStaleReferences repairs every reference the replaced lines of st.sourceID left dangling: group
// members, selections, front proxies, rule-set download detours and scenario exits. Each repair that
// changes where traffic goes is reported by the names the user knows (st.names keeps the ones of
// objects the merge removed), and the report says why the old target is unusable: the engine
// disabled it (st.engineDisabled), it is disabled, or the subscription no longer has it.
//
// Only what this merge broke is repaired: a reference to a target that no longer exists, or to an
// unusable target that is one of the source's lines or a group that depends on them (see
// sourceAffectedTargets). A reference to anything else, such as a manual line the user disabled, is
// left exactly as it was, and so is a switched-off scenario rule whose exit still exists.
func pruneStaleReferences(lib *model.Library, st *mergeState) (warnings, reselections []string) {
	sourceID, oldSourceLineIDs, engineDisabled := st.sourceID, st.oldSourceLineIDs, st.engineDisabled
	names := newNameBook()
	for id, n := range st.names.targets {
		names.targets[id] = n
	}
	for id, n := range st.names.ruleSets {
		names.ruleSets[id] = n
	}
	names.add(lib)

	validTargets := map[string]bool{
		model.LineDirect: true,
		model.LineBlock:  true,
	}
	lineByID := make(map[string]model.Line, len(lib.Lines))
	enabledBySource := map[string][]model.Line{}
	var newSourceEnabledLines []model.Line
	for _, ln := range lib.Lines {
		validTargets[ln.ID] = true
		lineByID[ln.ID] = ln
		if ln.IsEnabled() && ln.SourceID != "" {
			enabledBySource[ln.SourceID] = append(enabledBySource[ln.SourceID], ln)
		}
		if ln.SourceID == sourceID && ln.IsEnabled() {
			newSourceEnabledLines = append(newSourceEnabledLines, ln)
		}
	}
	isGroupID := make(map[string]bool, len(lib.Groups))
	for _, g := range lib.Groups {
		validTargets[g.ID] = true
		isGroupID[g.ID] = true
	}
	// Taken before the groups are cleaned, which drops the members the merge removed.
	affected := sourceAffectedTargets(lib, st)

	// unusableReason words why a target can no longer be used, for the fallback warnings.
	unusableReason := func(id string) string {
		switch {
		case engineDisabled[id]:
			return "因配置无法使用已停用"
		case isGroupID[id]:
			return "已没有可用节点"
		case validTargets[id]:
			return "已停用"
		case oldSourceLineIDs[id]:
			return "在订阅里已不存在"
		default:
			return "已不存在"
		}
	}
	// reselect points a selector group whose selection is no longer among its usable members at
	// its first usable member (or at nothing). Both passes below may move a selection, possibly
	// twice; reportReselections words each group's move once, from its selection before the
	// cleanup (st.selectedBefore, taken once per merge by settleMergedLibrary) to the one it ends
	// up with. They are returned apart (reselections) since a later run replaces them.
	selectedBefore := st.selectedBefore
	if selectedBefore == nil {
		selectedBefore = groupSelections(lib)
	}
	reselect := func(grp *model.LineGroup, effective []string) {
		if grp.Selected == "" || slices.Contains(effective, grp.Selected) {
			return
		}
		grp.Selected = ""
		if len(effective) > 0 {
			grp.Selected = effective[0]
		}
	}
	reportReselections := func() {
		for _, grp := range lib.Groups {
			old := selectedBefore[grp.ID]
			switch {
			case old == "" || old == grp.Selected:
			case grp.Selected == "":
				reselections = append(reselections, fmt.Sprintf("线路组「%s」原来选中的「%s」%s，组里已没有可选的节点", grp.Name, names.target(old), unusableReason(old)))
			default:
				reselections = append(reselections, fmt.Sprintf("线路组「%s」原来选中的「%s」%s，已改选「%s」", grp.Name, names.target(old), unusableReason(old), names.target(grp.Selected)))
			}
		}
	}
	// A line that loses its front proxy connects to its server directly from then on. That is
	// reported when it changes something: the line had a front proxy before the merge, or it is new.
	// A subscription line whose front proxy was already gone before the merge gets it back from every
	// parse and loses it again here; that changes nothing and is not reported again on every refresh.
	// Disabled lines are reported too: the user would otherwise only find out after enabling one. A
	// detour that named nothing usable at all (target "") is dropped silently.
	dropDetour := func(i int, target string) {
		ln := &lib.Lines[i]
		delete(ln.Extra, "detour")
		if target == "" {
			return
		}
		if before, existed := st.detoursBefore[ln.ID]; existed && before == "" {
			return
		}
		targetName := names.target(target)
		restore := restoreFrontProxyHint(st, ln.ID, targetName, validTargets[target], engineDisabled[target], isGroupID[target])
		warnings = append(warnings, frontProxyDroppedWarning(*ln, targetName, unusableReason(target), restore))
	}

	// mergeMadeUnusable reports whether this merge is what made target unusable: it was usable before
	// the merge, or it is new. A line of another source keeps a front proxy that was already unusable
	// before (the user disabled a subscription node for a while): validation accepts that for a line
	// nothing uses, and the merge has nothing to repair there. Such kept front proxies (the indexes
	// of their lines in keptUnusable) are checked again once the cleanup is done, see below.
	mergeMadeUnusable := func(target string) bool {
		usable, existed := st.usableBefore[target]
		return !existed || usable
	}
	var keptUnusable []int
	dropUnusableDetour := func(i int, target string) {
		if lib.Lines[i].SourceID != sourceID && !mergeMadeUnusable(target) {
			keptUnusable = append(keptUnusable, i)
			return
		}
		dropDetour(i, target)
	}

	// Clean any line extra.detour pointing to direct, block, self, missing, or disabled targets
	for i := range lib.Lines {
		if lib.Lines[i].Extra == nil {
			continue
		}
		rawDetour, has := lib.Lines[i].Extra["detour"]
		if !has {
			continue
		}
		detour, ok := rawDetour.(string)
		if !ok {
			dropDetour(i, "")
			continue
		}
		d := strings.TrimSpace(detour)
		if d == "" || d == model.LineDirect || d == model.LineBlock || d == lib.Lines[i].ID {
			dropDetour(i, "")
			continue
		}
		if !validTargets[d] {
			dropDetour(i, d)
			continue
		}
		if targetLine, isLine := lineByID[d]; isLine && !targetLine.IsEnabled() && affected[d] {
			dropUnusableDetour(i, d)
			continue
		}
		if d != detour {
			lib.Lines[i].Extra["detour"] = d
		}
	}

	referencedTargets := map[string]bool{}
	for _, sc := range lib.Scenarios {
		if sc.FinalLineID != "" {
			referencedTargets[sc.FinalLineID] = true
		}
		for _, r := range sc.Rules {
			if r.LineID != "" {
				referencedTargets[r.LineID] = true
			}
		}
	}
	for _, g := range lib.Groups {
		for _, m := range g.Members {
			if m != g.ID {
				referencedTargets[m] = true
			}
		}
	}
	for _, ln := range lib.Lines {
		if d, ok := ln.Extra["detour"].(string); ok && d != "" {
			referencedTargets[d] = true
		}
	}
	for _, rs := range lib.RuleSets {
		if rs.DownloadDetour != "" {
			referencedTargets[rs.DownloadDetour] = true
		}
	}

	// Clean groups and repopulate subscription-owned static groups whose members from sourceID were all renamed/replaced.
	for i := range lib.Groups {
		grp := &lib.Groups[i]
		hadOldSourceMember := false
		allPriorMembersFromSource := len(grp.Members) > 0
		allPriorMembersMigratedID := len(grp.Members) > 0
		var cleanMembers []string
		seen := map[string]bool{}
		for _, m := range grp.Members {
			if oldSourceLineIDs[m] {
				hadOldSourceMember = true
				if looksGeneratedFor(sourceID, "", m) {
					allPriorMembersMigratedID = false
				}
			} else {
				allPriorMembersFromSource = false
				allPriorMembersMigratedID = false
			}
			if !validTargets[m] || m == grp.ID || seen[m] {
				continue
			}
			if grp.Mode == model.GroupModeURLTest {
				lt := lineByID[m].Type
				if m == model.LineDirect || lt == model.LineTypeOpenConnect || lt == model.LineTypeTailscale {
					continue
				}
			}
			seen[m] = true
			cleanMembers = append(cleanMembers, m)
		}
		grp.Members = cleanMembers

		effective := effectiveGroupMembersFromIndex(*grp, enabledBySource)
		hasEnabled := false
		for _, m := range effective {
			if m == model.LineDirect {
				hasEnabled = true
				break
			}
			if ln, isLine := lineByID[m]; !isLine || ln.IsEnabled() {
				hasEnabled = true
				break
			}
		}

		shouldRefillPureSourceGroup := allPriorMembersFromSource && (referencedTargets[grp.ID] || allPriorMembersMigratedID)
		if !hasEnabled && hadOldSourceMember && (mayBeGeneratedStaticGroup(lib, *grp, sourceID) || shouldRefillPureSourceGroup) && len(newSourceEnabledLines) > 0 {
			for _, ln := range newSourceEnabledLines {
				if grp.Mode == model.GroupModeURLTest && (ln.Type == model.LineTypeOpenConnect || ln.Type == model.LineTypeTailscale) {
					continue
				}
				if !seen[ln.ID] {
					seen[ln.ID] = true
					grp.Members = append(grp.Members, ln.ID)
				}
			}
			if len(grp.Members) > 0 {
				warnings = append(warnings, fmt.Sprintf("线路组「%s」原订阅节点已全部变更，已自动切换为该来源最新节点", grp.Name))
			}
			effective = effectiveGroupMembersFromIndex(*grp, enabledBySource)
		}

		reselect(grp, effective)
	}

	groupByID := make(map[string]model.LineGroup, len(lib.Groups))
	for _, g := range lib.Groups {
		groupByID[g.ID] = g
	}
	usableCache := map[string]bool{
		model.LineDirect: true,
		model.LineBlock:  true,
	}
	var isTargetUsable func(id string, visiting map[string]bool) (bool, bool)
	isTargetUsable = func(id string, visiting map[string]bool) (bool, bool) {
		if id == "" {
			return false, false
		}
		if cached, ok := usableCache[id]; ok {
			return cached, false
		}
		if visiting[id] {
			return false, true
		}
		visiting[id] = true
		defer delete(visiting, id)

		if ln, ok := lineByID[id]; ok {
			en := ln.IsEnabled()
			usableCache[id] = en
			return en, false
		}
		if grp, ok := groupByID[id]; ok {
			hitCycle := false
			for _, m := range effectiveGroupMembersFromIndex(grp, enabledBySource) {
				ok, cyc := isTargetUsable(m, visiting)
				if ok {
					usableCache[id] = true
					return true, false
				}
				if cyc {
					hitCycle = true
				}
			}
			if !hitCycle {
				usableCache[id] = false
			}
			return false, hitCycle
		}
		usableCache[id] = false
		return false, false
	}
	checkUsable := func(id string) bool {
		ok, _ := isTargetUsable(id, map[string]bool{})
		return ok
	}

	// Second pass: drop any group member pointing to a sub-group the merge emptied so nested groups stay valid.
	for i := range lib.Groups {
		grp := &lib.Groups[i]
		var kept []string
		for _, m := range grp.Members {
			if _, isGrp := groupByID[m]; isGrp && affected[m] && !checkUsable(m) {
				continue
			}
			kept = append(kept, m)
		}
		grp.Members = kept
		groupByID[grp.ID] = *grp
		reselect(grp, effectiveGroupMembersFromIndex(*grp, enabledBySource))
		groupByID[grp.ID] = *grp
	}
	reportReselections()

	// Clean any line extra.detour pointing to an unusable/empty group.
	for i := range lib.Lines {
		if lib.Lines[i].Extra == nil {
			continue
		}
		if d, ok := lib.Lines[i].Extra["detour"].(string); ok && d != "" {
			if _, isGrp := groupByID[d]; isGrp && affected[d] && !checkUsable(d) {
				dropUnusableDetour(i, d)
			}
		}
	}

	// Find a usable fallback target for sourceID if a scenario directly targeted a removed line or empty group.
	sourceFallback := ""
	for _, g := range lib.Groups {
		if g.FollowSourceID == sourceID && checkUsable(g.ID) {
			sourceFallback = g.ID
			break
		}
	}
	if sourceFallback == "" && len(newSourceEnabledLines) > 0 {
		sourceFallback = newSourceEnabledLines[0].ID
	}

	// broken reports whether a reference to target is one this merge has to repair: the target is
	// gone, or the merge made it unusable.
	broken := func(target string) bool {
		if target == model.LineDirect || target == model.LineBlock {
			return false
		}
		if !validTargets[target] {
			return true
		}
		return affected[target] && !checkUsable(target)
	}

	// Clean remote rule-set download detours
	for i := range lib.RuleSets {
		rs := &lib.RuleSets[i]
		if rs.DownloadDetour != "" && (rs.DownloadDetour == model.LineBlock || broken(rs.DownloadDetour)) {
			rs.DownloadDetour = ""
		}
	}

	// Clean scenario rules and final_line_id
	validRuleSets := map[string]bool{}
	for _, rs := range lib.RuleSets {
		validRuleSets[rs.ID] = true
	}
	for i := range lib.Scenarios {
		sc := &lib.Scenarios[i]
		if sc.FinalLineID != "" && broken(sc.FinalLineID) {
			oldFinal := sc.FinalLineID
			if sourceFallback != "" {
				sc.FinalLineID = sourceFallback
				warnings = append(warnings, fmt.Sprintf("场景「%s」原兜底出口「%s」%s，已自动切换至「%s」", sc.Name, names.target(oldFinal), unusableReason(oldFinal), names.target(sourceFallback)))
			} else {
				sc.FinalLineID = model.LineDirect
				st.scenariosFellBackToDirect++
				warnings = append(warnings, fmt.Sprintf("场景「%s」原兜底出口「%s」%s且无可用替代节点，已回退为直连", sc.Name, names.target(oldFinal), unusableReason(oldFinal)))
			}
		}
		var cleanRules []model.ScenarioRule
		for _, r := range sc.Rules {
			if !validRuleSets[r.RuleSetID] {
				warnings = append(warnings, fmt.Sprintf("场景「%s」引用的规则集「%s」已不存在，已清理对应规则", sc.Name, names.ruleSet(r.RuleSetID)))
				continue
			}
			switch {
			case !r.IsEnabled() && validTargets[r.LineID]:
				// A switched-off rule keeps its exit for as long as that exists.
			case !r.IsEnabled() && broken(r.LineID):
				// Its exit is gone: point it at the source's fallback (or direct), but keep the rule.
				oldLine := r.LineID
				r.LineID = model.LineDirect
				if sourceFallback != "" {
					r.LineID = sourceFallback
				}
				warnings = append(warnings, fmt.Sprintf("场景「%s」中已关闭的规则「%s」原出口「%s」%s，已改为「%s」（规则仍保持关闭）", sc.Name, names.ruleSet(r.RuleSetID), names.target(oldLine), unusableReason(oldLine), names.target(r.LineID)))
			case broken(r.LineID):
				oldLine := r.LineID
				if sourceFallback != "" {
					r.LineID = sourceFallback
					warnings = append(warnings, fmt.Sprintf("场景「%s」规则「%s」原出口「%s」%s，已自动切换至「%s」", sc.Name, names.ruleSet(r.RuleSetID), names.target(oldLine), unusableReason(oldLine), names.target(sourceFallback)))
				} else {
					warnings = append(warnings, fmt.Sprintf("场景「%s」规则「%s」原出口「%s」%s且无可用替代节点，已移除该规则", sc.Name, names.ruleSet(r.RuleSetID), names.target(oldLine), unusableReason(oldLine)))
					continue
				}
			}
			cleanRules = append(cleanRules, r)
		}
		sc.Rules = cleanRules
	}

	// A front proxy kept on an unusable target is only valid on a line no scenario reaches. The
	// cleanup above may have made one reachable (a fallback exit now going through a group that lists
	// it); that one loses its front proxy after all, like any line whose front proxy the merge broke.
	if len(keptUnusable) > 0 {
		reachable := map[string]bool{}
		for i := range lib.Scenarios {
			for _, ln := range lib.ScenarioReachableLines(&lib.Scenarios[i]) {
				reachable[ln.ID] = true
			}
		}
		for _, i := range keptUnusable {
			if target, _ := lib.Lines[i].Extra["detour"].(string); reachable[lib.Lines[i].ID] {
				dropDetour(i, strings.TrimSpace(target))
			}
		}
	}
	return warnings, reselections
}

// sourceAffectedTargets returns the targets whose usability a merge of st.sourceID decides: the
// source's lines before and after the merge, the groups that follow the source or list one of those
// lines, and, transitively, the groups that list such a group. A reference to an unusable target
// outside this set was already in that state before the merge and is not the merge's to change.
func sourceAffectedTargets(lib *model.Library, st *mergeState) map[string]bool {
	affected := map[string]bool{}
	for id := range st.oldSourceLineIDs {
		affected[id] = true
	}
	for id := range st.newLineIDs {
		affected[id] = true
	}
	for _, ln := range lib.Lines {
		if ln.SourceID == st.sourceID {
			affected[ln.ID] = true
		}
	}
	for changed := true; changed; {
		changed = false
		for _, g := range lib.Groups {
			if affected[g.ID] {
				continue
			}
			hit := g.FollowSourceID == st.sourceID
			for _, m := range g.Members {
				if affected[m] {
					hit = true
					break
				}
			}
			if hit {
				affected[g.ID] = true
				changed = true
			}
		}
	}
	return affected
}

func effectiveGroupMembersFromIndex(grp model.LineGroup, enabledBySource map[string][]model.Line) []string {
	sourceLines := enabledBySource[grp.FollowSourceID]
	out := make([]string, 0, len(grp.Members)+len(sourceLines))
	seen := make(map[string]bool, len(grp.Members)+len(sourceLines))
	for _, m := range grp.Members {
		if !seen[m] {
			seen[m] = true
			out = append(out, m)
		}
	}
	if grp.FollowSourceID != "" {
		for _, ln := range sourceLines {
			if !seen[ln.ID] {
				if grp.Mode == model.GroupModeURLTest && (ln.Type == model.LineTypeOpenConnect || ln.Type == model.LineTypeTailscale) {
					continue
				}
				seen[ln.ID] = true
				out = append(out, ln.ID)
			}
		}
	}
	return out
}

func mergeWarnings(groups ...[]string) []string {
	var out []string
	seen := map[string]bool{}
	for _, g := range groups {
		for _, w := range g {
			if w == "" || seen[w] {
				continue
			}
			seen[w] = true
			out = append(out, w)
		}
	}
	return out
}

func collectLineCredRefs(ln model.Line, out map[string]bool) {
	if ln.CredentialRef != "" {
		out[ln.CredentialRef] = true
	}
	if ln.ObfsPasswordRef != "" {
		out[ln.ObfsPasswordRef] = true
	}
	if ln.OpenConnect != nil {
		if ln.OpenConnect.TOTPCredentialRef != "" {
			out[ln.OpenConnect.TOTPCredentialRef] = true
		}
		if ln.OpenConnect.CookieRef != "" {
			out[ln.OpenConnect.CookieRef] = true
		}
	}
	if ln.Tailscale != nil && ln.Tailscale.AuthKeyRef != "" {
		out[ln.Tailscale.AuthKeyRef] = true
	}
	if ln.WireGuard != nil {
		if ln.WireGuard.PrivateKeyRef != "" {
			out[ln.WireGuard.PrivateKeyRef] = true
		}
		for _, p := range ln.WireGuard.Peers {
			if p.PreSharedKeyRef != "" {
				out[p.PreSharedKeyRef] = true
			}
		}
	}
}

func pruneAndMergeCredentials(lib *model.Library, creds model.Credentials, oldCandidateRefs map[string]bool, newCreds model.Credentials) {
	stillUsed := map[string]bool{}
	for _, ln := range lib.Lines {
		collectLineCredRefs(ln, stillUsed)
	}
	for ref := range oldCandidateRefs {
		if !stillUsed[ref] {
			delete(creds, ref)
		}
	}
	for k, v := range newCreds {
		creds[k] = v
	}
}

func cloneLibrary(lib *model.Library) (*model.Library, error) {
	if lib == nil {
		return model.DefaultLibrary(), nil
	}
	data, err := json.Marshal(lib)
	if err != nil {
		return nil, err
	}
	return model.ParseLibrary(data)
}

func cloneCredentials(creds model.Credentials) model.Credentials {
	out := model.Credentials{}
	for k, v := range creds {
		out[k] = v
	}
	return out
}
