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
	ScenarioID   string   `json:"scenario_id"`
	ScenarioName string   `json:"scenario_name"`
	SingBoxJSON  string   `json:"sing_box_json"`
	ActiveLines  []string `json:"active_lines"`
	ActiveGroups []string `json:"active_groups"`
	RuleSets     []string `json:"rule_sets"`
	Warnings     []string `json:"warnings,omitempty"`
}

// RefreshSubscriptionPayload is the JSON envelope returned by RefreshSubscription.
type RefreshSubscriptionPayload struct {
	Library     *model.Library    `json:"library"`
	Credentials model.Credentials `json:"credentials"`
}

// ValidateLibrary validates a JSON-encoded XDial Library document.
func ValidateLibrary(libraryJSON string) error {
	lib, err := model.ParseLibrary([]byte(libraryJSON))
	if err != nil {
		return fmt.Errorf("解析配置失败: %w", err)
	}
	return lib.Validate()
}

// CompileScenario compiles the active or specified scenario into a validated sing-box v1.14 JSON configuration.
func CompileScenario(libraryJSON string, credentialsJSON string, scenarioID string, workingDir string, includeLocalPort bool) (string, error) {
	lib, err := model.ParseLibrary([]byte(libraryJSON))
	if err != nil {
		return "", fmt.Errorf("解析配置失败: %w", err)
	}
	var creds model.Credentials
	if credentialsJSON != "" {
		if err := json.Unmarshal([]byte(credentialsJSON), &creds); err != nil {
			return "", fmt.Errorf("解析凭据失败: %w", err)
		}
	}
	res, err := compiler.Compile(lib, compiler.CompileOptions{
		ScenarioID:       scenarioID,
		Credentials:      creds,
		WorkingDir:       workingDir,
		EnableTUN:        true,
		TUNStack:         "mixed",
		IncludeLocalPort: includeLocalPort,
	})
	if err != nil {
		return "", err
	}
	if err := compiler.CheckSingBoxConfig(res.SingBoxJSON); err != nil {
		return "", fmt.Errorf("生成的 sing-box 配置校验未通过: %w", err)
	}
	payload := CompileScenarioPayload{
		ScenarioID:   res.ScenarioID,
		ScenarioName: res.ScenarioName,
		SingBoxJSON:  string(res.SingBoxJSON),
		ActiveLines:  res.ActiveLines,
		ActiveGroups: res.ActiveGroups,
		RuleSets:     res.RuleSets,
		Warnings:     res.Warnings,
	}
	out, err := json.Marshal(payload)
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

// RefreshSubscription refreshes an existing subscription source while preserving user scenarios and selections.
func RefreshSubscription(libraryJSON string, credentialsJSON string, sourceID string, content []byte) (string, error) {
	lib, err := model.ParseLibrary([]byte(libraryJSON))
	if err != nil {
		return "", fmt.Errorf("解析配置失败: %w", err)
	}
	creds := model.Credentials{}
	if credentialsJSON != "" {
		if err := json.Unmarshal([]byte(credentialsJSON), &creds); err != nil {
			return "", fmt.Errorf("解析凭据失败: %w", err)
		}
	}
	updatedLib, updatedCreds, err := subscription.Refresh(lib, creds, sourceID, content)
	if err != nil {
		return "", err
	}
	out, err := json.Marshal(RefreshSubscriptionPayload{
		Library:     updatedLib,
		Credentials: updatedCreds,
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
