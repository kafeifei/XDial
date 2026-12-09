package subscription

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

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

	outLib, outCreds, warnings, err := ApplyToLibraryWithWarnings(lib, creds, res)
	if err != nil {
		return nil, nil, nil, nil, err
	}
	return outLib, outCreds, res, warnings, nil
}

// ApplyToLibraryWithWarnings merges a ParseResult into a deep copy of lib and creds,
// replacing previous items belonging to the same SourceID, validates the resulting Library,
// and returns deduplicated import and stale-reference fallback warnings.
func ApplyToLibraryWithWarnings(lib *model.Library, creds model.Credentials, res *ParseResult) (*model.Library, model.Credentials, []string, error) {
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

	// Upsert source
	srcUpdated := false
	for i := range outLib.Sources {
		if outLib.Sources[i].ID == src.ID {
			if outLib.Sources[i].AutoUpdateIntervalMinutes > 0 && src.AutoUpdateIntervalMinutes == 0 {
				src.AutoUpdateIntervalMinutes = outLib.Sources[i].AutoUpdateIntervalMinutes
			}
			outLib.Sources[i] = src
			srcUpdated = true
			break
		}
	}
	if !srcUpdated {
		outLib.Sources = append(outLib.Sources, src)
	}

	// Replace lines belonging to src.ID
	oldRefs := map[string]bool{}
	oldSourceLineIDs := map[string]bool{}
	var keptLines []model.Line
	for _, ln := range outLib.Lines {
		if ln.SourceID == src.ID {
			oldSourceLineIDs[ln.ID] = true
			collectLineCredRefs(ln, oldRefs)
			continue
		}
		keptLines = append(keptLines, ln)
	}
	outLib.Lines = append(keptLines, res.Lines...)

	// Upsert groups from res
	groupIdx := map[string]int{}
	for i, g := range outLib.Groups {
		groupIdx[g.ID] = i
	}
	for _, g := range res.Groups {
		if idx, ok := groupIdx[g.ID]; ok {
			outLib.Groups[idx] = g
		} else {
			groupIdx[g.ID] = len(outLib.Groups)
			outLib.Groups = append(outLib.Groups, g)
		}
	}

	// Replace rule sets belonging to src.ID
	var keptRuleSets []model.RuleSet
	for _, rs := range outLib.RuleSets {
		if rs.SourceID == src.ID {
			continue
		}
		keptRuleSets = append(keptRuleSets, rs)
	}
	outLib.RuleSets = append(keptRuleSets, res.RuleSets...)

	// Upsert scenario if provided
	if res.Scenario != nil {
		sc := *res.Scenario
		replaced := false
		for i := range outLib.Scenarios {
			if outLib.Scenarios[i].ID == sc.ID {
				outLib.Scenarios[i] = sc
				replaced = true
				break
			}
		}
		if !replaced {
			outLib.Scenarios = append(outLib.Scenarios, sc)
		}
		if outLib.Settings.ActiveScenarioID == "" {
			outLib.Settings.ActiveScenarioID = sc.ID
		}
	}

	pruneWarnings := pruneStaleReferences(outLib, src.ID, oldSourceLineIDs)
	pruneAndMergeCredentials(outLib, outCreds, oldRefs, res.Credentials)

	if err := outLib.Validate(); err != nil {
		return nil, nil, nil, fmt.Errorf("合并订阅后配置校验失败：%w", err)
	}
	warnings := mergeWarnings(res.Source.ImportWarnings, pruneWarnings)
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

	res, err := Parse(newContent, ParseOptions{
		SourceID:   existingSrc.ID,
		SourceName: existingSrc.Name,
		SourceURL:  existingSrc.URL,
		LinesOnly:  true,
	})
	if err != nil {
		return nil, nil, nil, err
	}

	outLib, err := cloneLibrary(lib)
	if err != nil {
		return nil, nil, nil, err
	}
	outCreds := cloneCredentials(creds)

	// Update source metadata while preserving user's auto-update interval.
	for i := range outLib.Sources {
		if outLib.Sources[i].ID == sourceID {
			outLib.Sources[i].UpdatedAt = time.Now().Unix()
			outLib.Sources[i].ImportWarnings = res.Source.ImportWarnings
			break
		}
	}

	// Replace lines from sourceID while tracking removed line IDs and credential refs.
	newLineIDs := map[string]bool{}
	for _, ln := range res.Lines {
		newLineIDs[ln.ID] = true
	}

	oldRefs := map[string]bool{}
	oldSourceLineIDs := map[string]bool{}
	var updatedLines []model.Line
	inserted := false
	for _, ln := range outLib.Lines {
		if ln.SourceID == sourceID {
			oldSourceLineIDs[ln.ID] = true
			collectLineCredRefs(ln, oldRefs)
			if !inserted {
				updatedLines = append(updatedLines, res.Lines...)
				inserted = true
			}
			continue
		}
		updatedLines = append(updatedLines, ln)
	}
	if !inserted {
		updatedLines = append(updatedLines, res.Lines...)
	}
	outLib.Lines = updatedLines

	// Prune stale member/selected references across all groups and scenarios.
	pruneWarnings := pruneStaleReferences(outLib, sourceID, oldSourceLineIDs)

	// Prune stale credentials from removed nodes and merge new credentials.
	pruneAndMergeCredentials(outLib, outCreds, oldRefs, res.Credentials)

	if err := outLib.Validate(); err != nil {
		return nil, nil, nil, fmt.Errorf("刷新订阅后配置校验失败：%w", err)
	}
	warnings := mergeWarnings(res.Source.ImportWarnings, pruneWarnings)
	return outLib, outCreds, warnings, nil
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
	ownedGroupPrefix := srcSlug + "-grp-"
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
