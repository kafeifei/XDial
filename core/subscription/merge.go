package subscription

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/model"
)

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
// are kept as the user left them (existing static groups only gain newly appeared nodes).
func ImportAndApply(lib *model.Library, creds model.Credentials, content []byte, opts ParseOptions) (*model.Library, model.Credentials, *ParseResult, []string, error) {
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

	res, err := Parse(content, opts)
	if err != nil {
		return nil, nil, nil, nil, err
	}

	// A lines-only repeated import does not parse the subscription's own proxy groups, yet the static
	// groups it generated earlier still have to pick up newly appeared nodes (same as a refresh).
	var groupHints []model.LineGroup
	if opts.LinesOnly && lib != nil && hasOwnedStaticGroup(lib, res.Source.ID) {
		fullOpts := opts
		fullOpts.SourceID = res.Source.ID
		fullOpts.LinesOnly = false
		if full, fullErr := Parse(content, fullOpts); fullErr == nil {
			groupHints = full.Groups
		}
	}

	outLib, outCreds, warnings, err := applyParseResult(lib, creds, res, true, groupHints)
	if err != nil {
		return nil, nil, nil, nil, err
	}
	return outLib, outCreds, res, warnings, nil
}

// ApplyToLibraryWithWarnings merges a ParseResult into a deep copy of lib and creds, replacing the
// groups, rule sets and scenario previously generated for the same SourceID, validates the resulting
// Library, and returns deduplicated import and stale-reference fallback warnings.
//
// Lines the sing-box engine refuses to instantiate are imported disabled with a warning, and lines
// of an already existing source that the user disabled earlier stay disabled.
func ApplyToLibraryWithWarnings(lib *model.Library, creds model.Credentials, res *ParseResult) (*model.Library, model.Credentials, []string, error) {
	return applyParseResult(lib, creds, res, false, nil)
}

// applyParseResult is the shared merge behind ApplyToLibraryWithWarnings and ImportAndApply.
// fillGapsOnly selects what happens to an already existing source: false overwrites its generated
// groups, rule sets and scenario; true keeps the ones that are already in the library. groupHints
// optionally carries the subscription's current group membership when res itself was parsed
// lines-only; it is only used to append newly appeared nodes to groups that are kept.
func applyParseResult(lib *model.Library, creds model.Credentials, res *ParseResult, fillGapsOnly bool, groupHints []model.LineGroup) (*model.Library, model.Credentials, []string, error) {
	if res == nil {
		return nil, nil, nil, errors.New("订阅解析结果为空")
	}

	outLib, err := cloneLibrary(lib)
	if err != nil {
		return nil, nil, nil, err
	}
	outCreds := cloneCredentials(creds)

	src := res.Source
	if src.UpdatedAt == 0 {
		src.UpdatedAt = time.Now().Unix()
	}

	sourceExisted := false
	for i := range outLib.Sources {
		if outLib.Sources[i].ID == src.ID {
			sourceExisted = true
			break
		}
	}

	// Collect the lines currently owned by src.ID before they are replaced.
	oldRefs := map[string]bool{}
	oldSourceLineIDs := map[string]bool{}
	var oldSourceLines []model.Line
	var keptLines []model.Line
	for _, ln := range outLib.Lines {
		if ln.SourceID == src.ID {
			oldSourceLineIDs[ln.ID] = true
			oldSourceLines = append(oldSourceLines, ln)
			collectLineCredRefs(ln, oldRefs)
			continue
		}
		keptLines = append(keptLines, ln)
	}

	newLines := cloneLines(res.Lines)
	engineWarnings := disableEngineRejectedLines(src, newLines, res.Credentials)
	if sourceExisted {
		inheritUserDisabledLines(src, newLines, oldSourceLines, outCreds)
	}
	src.ImportWarnings = mergeWarnings(res.Source.ImportWarnings, engineWarnings)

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
	// that are already in the library and only adds the ones that are missing.
	keepExisting := fillGapsOnly && sourceExisted
	preserved := false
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
		default:
			groupIdx[g.ID] = len(outLib.Groups)
			outLib.Groups = append(outLib.Groups, g)
		}
	}
	if keepExisting {
		keptGroupSnapshots = append(keptGroupSnapshots, groupHints...)
	}
	groupWarnings := appendNewLinesToExistingGroups(outLib, keptGroupSnapshots, newLines, oldSourceLineIDs)

	// Scenario and rule sets: when the generated scenario is already in the library it is kept
	// together with every rule set of this source; a lines-only repeated import never touches them.
	scenarioIdx := -1
	if res.Scenario != nil {
		for i := range outLib.Scenarios {
			if outLib.Scenarios[i].ID == res.Scenario.ID {
				scenarioIdx = i
				break
			}
		}
	}
	keepRules := keepExisting && (res.Scenario == nil || scenarioIdx >= 0)
	if keepRules {
		if scenarioIdx >= 0 {
			preserved = true
		}
	} else {
		var keptRuleSets []model.RuleSet
		for _, rs := range outLib.RuleSets {
			if rs.SourceID == src.ID {
				continue
			}
			keptRuleSets = append(keptRuleSets, rs)
		}
		outLib.RuleSets = append(keptRuleSets, res.RuleSets...)

		if res.Scenario != nil {
			sc := *res.Scenario
			if scenarioIdx >= 0 {
				outLib.Scenarios[scenarioIdx] = sc
			} else {
				outLib.Scenarios = append(outLib.Scenarios, sc)
			}
		}
	}
	if res.Scenario != nil && outLib.Settings.ActiveScenarioID == "" {
		outLib.Settings.ActiveScenarioID = res.Scenario.ID
	}

	pruneWarnings := pruneStaleReferences(outLib, src.ID, oldSourceLineIDs)
	pruneAndMergeCredentials(outLib, outCreds, oldRefs, res.Credentials)

	if err := outLib.Validate(); err != nil {
		return nil, nil, nil, fmt.Errorf("合并订阅后配置校验失败：%w", err)
	}
	var preservedNotice []string
	if preserved {
		preservedNotice = []string{fmt.Sprintf("来源「%s」已存在：已更新节点，并保留你对该来源场景与线路组的修改", src.Name)}
	}
	warnings := mergeWarnings(preservedNotice, src.ImportWarnings, groupWarnings, pruneWarnings)
	return outLib, outCreds, warnings, nil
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
	if lib == nil {
		return nil, nil, nil, errors.New("配置库为空")
	}

	var existingSrc *model.Source
	for i := range lib.Sources {
		if lib.Sources[i].ID == sourceID {
			existingSrc = &lib.Sources[i]
			break
		}
	}
	if existingSrc == nil {
		return nil, nil, nil, fmt.Errorf("找不到来源 %q", sourceID)
	}

	parseOpts := ParseOptions{
		SourceID:   existingSrc.ID,
		SourceName: existingSrc.Name,
		SourceURL:  existingSrc.URL,
		LinesOnly:  true,
	}
	res, err := Parse(newContent, parseOpts)
	if err != nil {
		return nil, nil, nil, err
	}

	outLib, err := cloneLibrary(lib)
	if err != nil {
		return nil, nil, nil, err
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
	engineWarnings := disableEngineRejectedLines(res.Source, newLines, res.Credentials)
	inheritUserDisabledLines(res.Source, newLines, oldSourceLines, outCreds)
	importWarnings := mergeWarnings(res.Source.ImportWarnings, engineWarnings)

	// Update source metadata while preserving user's auto-update interval.
	for i := range outLib.Sources {
		if outLib.Sources[i].ID == sourceID {
			outLib.Sources[i].UpdatedAt = time.Now().Unix()
			outLib.Sources[i].ImportWarnings = importWarnings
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
	var groupWarnings []string
	if hasOwnedStaticGroup(outLib, sourceID) {
		fullOpts := parseOpts
		fullOpts.LinesOnly = false
		if full, fullErr := Parse(newContent, fullOpts); fullErr == nil {
			groupWarnings = appendNewLinesToExistingGroups(outLib, full.Groups, newLines, oldSourceLineIDs)
		}
	}

	// Prune stale member/selected references across all groups and scenarios.
	pruneWarnings := pruneStaleReferences(outLib, sourceID, oldSourceLineIDs)

	// Prune stale credentials from removed nodes and merge new credentials.
	pruneAndMergeCredentials(outLib, outCreds, oldRefs, res.Credentials)

	if err := outLib.Validate(); err != nil {
		return nil, nil, nil, fmt.Errorf("刷新订阅后配置校验失败：%w", err)
	}
	warnings := mergeWarnings(importWarnings, groupWarnings, pruneWarnings)
	return outLib, outCreds, warnings, nil
}

// ownedGroupIDPrefix is the ID prefix stableIDTracker.groupID gives every group generated for sourceID.
func ownedGroupIDPrefix(sourceID string) string {
	srcSlug := sanitizeSlug(sourceID, 20)
	if srcSlug == "" {
		srcSlug = "sub"
	}
	return srcSlug + "-grp-"
}

// hasOwnedStaticGroup reports whether lib holds a group generated for sourceID whose members are a
// static list (it does not follow the source and therefore never picks up new nodes by itself).
func hasOwnedStaticGroup(lib *model.Library, sourceID string) bool {
	prefix := ownedGroupIDPrefix(sourceID)
	for _, g := range lib.Groups {
		if g.FollowSourceID == "" && strings.HasPrefix(g.ID, prefix) {
			return true
		}
	}
	return false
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
		added := 0
		for _, m := range parsed.Members {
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
// (unsupported flow, cipher, plugin, obfs ...), disables those lines in place and returns one warning
// per rejected line. A single bad node must never keep a whole scenario from starting.
func disableEngineRejectedLines(src model.Source, lines []model.Line, creds model.Credentials) []string {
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
		warnings = append(warnings, fmt.Sprintf("节点「%s」已停用：sing-box 引擎不支持其配置（%s）", lines[i].Name, compiler.ShortEngineReason(rejectErr)))
	}
	return warnings
}

// findEngineRejectedLines probes every enabled line of lines in a library that contains nothing but
// the source and these lines, so the verdict depends only on the node definitions themselves.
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
	// Only the ID matters to the probe; name and kind are fixed so that an unusual source can never
	// make the probe library itself invalid (which would silently turn the probe off).
	probeSrc := model.Source{ID: src.ID, Name: "引擎探测", Kind: model.SourceImported}
	probeLib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Sources:       []model.Source{probeSrc},
		Lines:         lines,
		Settings:      model.DefaultLibrary().Settings,
	}
	return compiler.FindEngineRejectedLines(probeLib, creds, ids)
}

// inheritUserDisabledLines keeps lines the user disabled (matched by their stable line ID) disabled
// after the source's lines are replaced. A previous line that is disabled only because the engine
// rejected its old definition is not treated as a user choice: once the provider fixes that node the
// fresh engine probe alone decides whether it is enabled.
func inheritUserDisabledLines(src model.Source, newLines []model.Line, oldSourceLines []model.Line, oldCreds model.Credentials) {
	newIdx := make(map[string]int, len(newLines))
	for i, ln := range newLines {
		newIdx[ln.ID] = i
	}
	var disabledOld []model.Line
	for _, old := range oldSourceLines {
		if old.IsEnabled() {
			continue
		}
		if _, stillPresent := newIdx[old.ID]; !stillPresent {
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
	for _, old := range disabledOld {
		if _, byEngine := engineDisabled[old.ID]; byEngine {
			continue
		}
		newLines[newIdx[old.ID]].Enabled = model.BoolPtr(false)
	}
}

// cloneLines copies the slice so toggling Enabled on the merged lines never alters the ParseResult
// handed in by (and returned to) the caller.
func cloneLines(lines []model.Line) []model.Line {
	return append([]model.Line(nil), lines...)
}

func pruneStaleReferences(lib *model.Library, sourceID string, oldSourceLineIDs map[string]bool) []string {
	var warnings []string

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
	for _, g := range lib.Groups {
		validTargets[g.ID] = true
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
			delete(lib.Lines[i].Extra, "detour")
			continue
		}
		d := strings.TrimSpace(detour)
		if d == "" || d == model.LineDirect || d == model.LineBlock || d == lib.Lines[i].ID || !validTargets[d] {
			delete(lib.Lines[i].Extra, "detour")
			continue
		}
		if targetLine, isLine := lineByID[d]; isLine && !targetLine.IsEnabled() {
			delete(lib.Lines[i].Extra, "detour")
			continue
		}
		if d != detour {
			lib.Lines[i].Extra["detour"] = d
		}
	}

	srcSlug := sanitizeSlug(sourceID, 20)
	if srcSlug == "" {
		srcSlug = "sub"
	}
	ownedGroupPrefix := ownedGroupIDPrefix(sourceID)
	ownedLinePrefix := srcSlug + "-"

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
				if strings.HasPrefix(m, ownedLinePrefix) {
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
		if !hasEnabled && hadOldSourceMember && (strings.HasPrefix(grp.ID, ownedGroupPrefix) || shouldRefillPureSourceGroup) && len(newSourceEnabledLines) > 0 {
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

		if grp.Selected != "" {
			stillValid := false
			for _, m := range effective {
				if m == grp.Selected {
					stillValid = true
					break
				}
			}
			if !stillValid {
				if len(effective) > 0 {
					grp.Selected = effective[0]
				} else {
					grp.Selected = ""
				}
			}
		}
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

	// Second pass: drop any group member pointing to an empty sub-group so nested groups stay valid.
	for i := range lib.Groups {
		grp := &lib.Groups[i]
		var kept []string
		for _, m := range grp.Members {
			if _, isGrp := groupByID[m]; isGrp && !checkUsable(m) {
				continue
			}
			kept = append(kept, m)
		}
		grp.Members = kept
		groupByID[grp.ID] = *grp
		effective := effectiveGroupMembersFromIndex(*grp, enabledBySource)
		if grp.Selected != "" {
			found := false
			for _, m := range effective {
				if m == grp.Selected {
					found = true
					break
				}
			}
			if !found {
				if len(effective) > 0 {
					grp.Selected = effective[0]
				} else {
					grp.Selected = ""
				}
				groupByID[grp.ID] = *grp
			}
		}
	}

	// Clean any line extra.detour pointing to an unusable/empty group.
	for i := range lib.Lines {
		if lib.Lines[i].Extra == nil {
			continue
		}
		if d, ok := lib.Lines[i].Extra["detour"].(string); ok && d != "" {
			if _, isGrp := groupByID[d]; isGrp && !checkUsable(d) {
				delete(lib.Lines[i].Extra, "detour")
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

	// Clean remote rule-set download detours
	for i := range lib.RuleSets {
		rs := &lib.RuleSets[i]
		if rs.DownloadDetour != "" && (rs.DownloadDetour == model.LineBlock || !checkUsable(rs.DownloadDetour)) {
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
		if sc.FinalLineID != "" && !checkUsable(sc.FinalLineID) {
			oldFinal := sc.FinalLineID
			if sourceFallback != "" {
				sc.FinalLineID = sourceFallback
				warnings = append(warnings, fmt.Sprintf("场景「%s」原默认出口 %q 已下线，已自动切换至 %q", sc.Name, oldFinal, sourceFallback))
			} else {
				sc.FinalLineID = model.LineDirect
				warnings = append(warnings, fmt.Sprintf("场景「%s」原默认出口 %q 已下线且无可用替代节点，已回退为直连 (direct)", sc.Name, oldFinal))
			}
		}
		var cleanRules []model.ScenarioRule
		for _, r := range sc.Rules {
			if !validRuleSets[r.RuleSetID] {
				warnings = append(warnings, fmt.Sprintf("场景「%s」引用的规则集 %q 已下线，已清理对应规则", sc.Name, r.RuleSetID))
				continue
			}
			if !checkUsable(r.LineID) {
				oldLine := r.LineID
				if sourceFallback != "" {
					r.LineID = sourceFallback
					warnings = append(warnings, fmt.Sprintf("场景「%s」规则 %q 原出口 %q 已下线，已自动切换至 %q", sc.Name, r.RuleSetID, oldLine, sourceFallback))
				} else {
					warnings = append(warnings, fmt.Sprintf("场景「%s」规则 %q 原出口 %q 已下线且无可用替代节点，已移除该规则", sc.Name, r.RuleSetID, oldLine))
					continue
				}
			}
			cleanRules = append(cleanRules, r)
		}
		sc.Rules = cleanRules
	}
	return warnings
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
