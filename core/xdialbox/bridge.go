// Package xdialbox provides gomobile-friendly functions exported alongside
// github.com/sagernet/sing-box/experimental/libbox into Libbox.xcframework.
package xdialbox

import (
	"encoding/json"
	"fmt"

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/legacy"
	"github.com/kafeifei/xdial/core/model"
	"github.com/kafeifei/xdial/core/subscription"

	_ "github.com/sagernet/sing-box"
	_ "github.com/sagernet/sing-box/experimental/libbox"
	_ "github.com/sagernet/sing-box/include"
	_ "gopkg.in/yaml.v3"
)

// CompileScenarioPayload is the JSON envelope returned by CompileScenario.
type CompileScenarioPayload struct {
	ScenarioID         string   `json:"scenario_id"`
	ScenarioName       string   `json:"scenario_name"`
	RuntimeFingerprint string   `json:"runtime_fingerprint"`
	SingBoxJSON        string   `json:"sing_box_json"`
	ActiveLines        []string `json:"active_lines"`
	ActiveGroups       []string `json:"active_groups"`
	RuleSets           []string `json:"rule_sets"`
	Warnings           []string `json:"warnings,omitempty"`
}

// RefreshSubscriptionPayload is the JSON envelope returned by RefreshSubscription. Warnings need the
// user's attention; Notes only say what the refresh did (new nodes joined a group, migrated nodes
// were matched ...). The same split as the CLI's `sub import` (warnings / notes).
type RefreshSubscriptionPayload struct {
	Library     *model.Library    `json:"library"`
	Credentials model.Credentials `json:"credentials"`
	Warnings    []string          `json:"warnings,omitempty"`
	Notes       []string          `json:"notes,omitempty"`
}

// ImportSubscriptionPayload is the JSON envelope returned by ImportSubscriptionToLibrary. Warnings
// need the user's attention; Notes only say what the import did (the source already existed and the
// user's changes were kept, new nodes joined a group ...). Source.ImportWarnings holds warnings only.
type ImportSubscriptionPayload struct {
	Library          *model.Library    `json:"library"`
	Credentials      model.Credentials `json:"credentials"`
	Source           model.Source      `json:"source"`
	ImportedLines    int               `json:"imported_lines"`
	ImportedGroups   int               `json:"imported_groups"`
	ImportedRuleSets int               `json:"imported_rule_sets"`
	ScenarioID       string            `json:"scenario_id,omitempty"`
	Warnings         []string          `json:"warnings,omitempty"`
	Notes            []string          `json:"notes,omitempty"`
}

// ValidateLibrary validates a JSON-encoded XDial Library document.
func ValidateLibrary(libraryJSON string) error {
	lib, err := model.ParseLibrary([]byte(libraryJSON))
	if err != nil {
		return fmt.Errorf("解析配置失败: %w", err)
	}
	return lib.Validate()
}

// GeneratedSourceOwners returns a JSON object mapping "groups:<id>" and
// "scenarios:<id>" to the source that generated each verified object.
func GeneratedSourceOwners(libraryJSON string) (string, error) {
	lib, err := model.ParseLibrary([]byte(libraryJSON))
	if err != nil {
		return "", fmt.Errorf("解析配置失败: %w", err)
	}
	if err := lib.Validate(); err != nil {
		return "", err
	}
	out, err := json.Marshal(subscription.GeneratedSourceOwners(lib))
	return string(out), err
}

func parseLibraryAndCreds(libraryJSON, credentialsJSON string) (*model.Library, model.Credentials, error) {
	lib, err := model.ParseLibrary([]byte(libraryJSON))
	if err != nil {
		return nil, nil, fmt.Errorf("解析配置失败: %w", err)
	}
	var creds model.Credentials
	if credentialsJSON != "" {
		if err := json.Unmarshal([]byte(credentialsJSON), &creds); err != nil {
			return nil, nil, fmt.Errorf("解析凭据失败: %w", err)
		}
	}
	return lib, creds, nil
}

// CompileScenario compiles the active or specified scenario into a validated sing-box v1.14 JSON configuration.
func CompileScenario(libraryJSON string, credentialsJSON string, scenarioID string, workingDir string, includeLocalPort bool) (string, error) {
	return CompileScenarioWithCache(libraryJSON, credentialsJSON, scenarioID, workingDir, "", includeLocalPort)
}

// CompileScenarioWithCache compiles the active or specified scenario using pre-materialized cached remote rule-sets.
func CompileScenarioWithCache(libraryJSON, credentialsJSON, scenarioID, workingDir, ruleSetCacheDir string, includeLocalPort bool) (string, error) {
	return CompileScenarioWithOptions(libraryJSON, scenarioID, credentialsJSON, workingDir, ruleSetCacheDir, true, includeLocalPort, true)
}

// CompileScenarioWithOptions compiles the active or specified scenario with explicit TUN, local port, and local rule-set materialization controls.
func CompileScenarioWithOptions(libraryJSON, scenarioID, credentialsJSON, workingDir, ruleSetCacheDir string, enableTUN, includeLocalPort, materializeLocalRuleSets bool) (string, error) {
	lib, creds, err := parseLibraryAndCreds(libraryJSON, credentialsJSON)
	if err != nil {
		return "", err
	}
	res, err := compiler.Compile(lib, compiler.CompileOptions{
		ScenarioID:                         scenarioID,
		Credentials:                        creds,
		WorkingDir:                         workingDir,
		RuleSetCacheDir:                    ruleSetCacheDir,
		DisableLocalRuleSetMaterialization: !materializeLocalRuleSets,
		EnableTUN:                          enableTUN,
		TUNStack:                           "mixed",
		IncludeLocalPort:                   includeLocalPort,
	})
	if err != nil {
		return "", err
	}
	if err := compiler.CheckSingBoxConfig(res.SingBoxJSON); err != nil {
		return "", fmt.Errorf("生成的 sing-box 配置校验未通过: %w", err)
	}
	payload := CompileScenarioPayload{
		ScenarioID:         res.ScenarioID,
		ScenarioName:       res.ScenarioName,
		RuntimeFingerprint: res.RuntimeFingerprint,
		SingBoxJSON:        string(res.SingBoxJSON),
		ActiveLines:        res.ActiveLines,
		ActiveGroups:       res.ActiveGroups,
		RuleSets:           res.RuleSets,
		Warnings:           res.Warnings,
	}
	out, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	return string(out), nil
}

// ComputeRuntimeFingerprint computes the deterministic runtime fingerprint for the specified scenario.
func ComputeRuntimeFingerprint(libraryJSON, credentialsJSON, scenarioID, workingDir, ruleSetCacheDir string, includeLocalPort bool) (string, error) {
	return ComputeRuntimeFingerprintWithOptions(libraryJSON, scenarioID, credentialsJSON, workingDir, ruleSetCacheDir, true, includeLocalPort, true)
}

// ComputeRuntimeFingerprintWithOptions computes the deterministic runtime fingerprint with explicit TUN, local port, and rule-set materialization controls.
func ComputeRuntimeFingerprintWithOptions(libraryJSON, scenarioID, credentialsJSON, workingDir, ruleSetCacheDir string, enableTUN, includeLocalPort, materializeLocalRuleSets bool) (string, error) {
	lib, creds, err := parseLibraryAndCreds(libraryJSON, credentialsJSON)
	if err != nil {
		return "", err
	}
	return compiler.ComputeRuntimeFingerprint(lib, compiler.CompileOptions{
		ScenarioID:                         scenarioID,
		Credentials:                        creds,
		WorkingDir:                         workingDir,
		RuleSetCacheDir:                    ruleSetCacheDir,
		DisableLocalRuleSetMaterialization: !materializeLocalRuleSets,
		EnableTUN:                          enableTUN,
		TUNStack:                           "mixed",
		IncludeLocalPort:                   includeLocalPort,
	})
}

// CacheRemoteRuleSet parses, validates, classifies, and caches a remote rule-set, returning JSON-encoded CachedRuleSetMeta.
func CacheRemoteRuleSet(cacheDir, rawURL, formatHint string, content []byte, maxBytes int) (string, error) {
	meta, err := compiler.CacheRemoteRuleSet(cacheDir, rawURL, formatHint, content, maxBytes)
	if err != nil {
		return "", err
	}
	out, err := json.Marshal(meta)
	if err != nil {
		return "", err
	}
	return string(out), nil
}

// ExplainTarget explains how a domain, IP, or URL is routed and resolved under a scenario.
func ExplainTarget(libraryJSON string, scenarioID string, target string) (string, error) {
	lib, err := model.ParseLibrary([]byte(libraryJSON))
	if err != nil {
		return "", fmt.Errorf("解析配置失败: %w", err)
	}
	res, err := compiler.Explain(lib, scenarioID, target)
	if err != nil {
		return "", err
	}
	out, err := json.Marshal(res)
	if err != nil {
		return "", err
	}
	return string(out), nil
}

// ParseSubscription parses Clash YAML, Surge conf, or Base64/URI subscription bytes.
func ParseSubscription(content []byte, sourceID string, sourceName string, sourceURL string, linesOnly bool) (string, error) {
	res, err := subscription.Parse(content, subscription.ParseOptions{
		SourceID:   sourceID,
		SourceName: sourceName,
		SourceURL:  sourceURL,
		LinesOnly:  linesOnly,
	})
	if err != nil {
		return "", err
	}
	out, err := json.Marshal(res)
	if err != nil {
		return "", err
	}
	return string(out), nil
}

// ImportSubscriptionToLibrary parses subscription content and merges it into libraryJSON using ApplyToLibrary,
// deduplicating repeated imports of the same sourceURL, preserving generated Scenarios, and returning warnings.
func ImportSubscriptionToLibrary(libraryJSON string, credentialsJSON string, content []byte, sourceName string, sourceURL string, linesOnly bool) (string, error) {
	lib, creds, err := parseLibraryAndCreds(libraryJSON, credentialsJSON)
	if err != nil {
		return "", err
	}
	updatedLib, updatedCreds, parsed, report, err := subscription.ImportAndApplyWithNotes(lib, creds, content, subscription.ParseOptions{
		SourceName: sourceName,
		SourceURL:  sourceURL,
		LinesOnly:  linesOnly,
	})
	if err != nil {
		return "", err
	}
	// Only a scenario that is really in the library is reported: a generated scenario the user
	// deleted earlier is not rebuilt by a repeated import.
	scenarioID := ""
	if parsed.Scenario != nil {
		for _, sc := range updatedLib.Scenarios {
			if sc.ID == parsed.Scenario.ID {
				scenarioID = sc.ID
				break
			}
		}
	}
	var src model.Source
	for _, s := range updatedLib.Sources {
		if s.ID == parsed.Source.ID {
			src = s
			break
		}
	}
	if src.ID == "" {
		src = parsed.Source
	}
	out, err := json.Marshal(ImportSubscriptionPayload{
		Library:          updatedLib,
		Credentials:      updatedCreds,
		Source:           src,
		ImportedLines:    len(parsed.Lines),
		ImportedGroups:   len(parsed.Groups),
		ImportedRuleSets: len(parsed.RuleSets),
		ScenarioID:       scenarioID,
		Warnings:         report.Warnings,
		Notes:            report.Notes,
	})
	if err != nil {
		return "", err
	}
	return string(out), nil
}

// RefreshSubscription refreshes an existing subscription source while preserving user scenarios and selections.
func RefreshSubscription(libraryJSON string, credentialsJSON string, sourceID string, content []byte) (string, error) {
	lib, creds, err := parseLibraryAndCreds(libraryJSON, credentialsJSON)
	if err != nil {
		return "", err
	}
	updatedLib, updatedCreds, report, err := subscription.RefreshWithNotes(lib, creds, sourceID, content)
	if err != nil {
		return "", err
	}
	out, err := json.Marshal(RefreshSubscriptionPayload{
		Library:     updatedLib,
		Credentials: updatedCreds,
		Warnings:    report.Warnings,
		Notes:       report.Notes,
	})
	if err != nil {
		return "", err
	}
	return string(out), nil
}

// MigrateLegacyVault decrypts and converts an AES-256-GCM encrypted legacy profiles.enc payload.
func MigrateLegacyVault(encryptedData []byte, keyData []byte) (string, error) {
	normKey, err := legacy.ParseKeychainKey(keyData)
	if err != nil {
		return "", err
	}
	plain, err := legacy.DecryptVault(encryptedData, normKey)
	if err != nil {
		return "", err
	}
	res, err := legacy.MigratePlaintext(plain)
	if err != nil {
		return "", err
	}
	out, err := json.Marshal(res)
	if err != nil {
		return "", err
	}
	return string(out), nil
}

// MigrateLegacySingleProfile rehydrates a single legacy Profile + secure vault payload and migrates it to XDial v3.
func MigrateLegacySingleProfile(profileJSON, vaultJSON string) (string, error) {
	res, err := legacy.MigrateSingleProfileVault([]byte(profileJSON), []byte(vaultJSON))
	if err != nil {
		return "", err
	}
	out, err := json.Marshal(res)
	if err != nil {
		return "", err
	}
	return string(out), nil
}
