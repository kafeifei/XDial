package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"slices"
	"strings"

	"github.com/kafeifei/xdial/core/model"
)

// libraryCounts matches the `counts` object the host returns from library_import.
type libraryCounts struct {
	Sources   int `json:"sources"`
	Lines     int `json:"lines"`
	Groups    int `json:"groups"`
	RuleSets  int `json:"rule_sets"`
	Scenarios int `json:"scenarios"`
}

func countLibrary(lib *model.Library) libraryCounts {
	return libraryCounts{
		Sources:   len(lib.Sources),
		Lines:     len(lib.Lines),
		Groups:    len(lib.Groups),
		RuleSets:  len(lib.RuleSets),
		Scenarios: len(lib.Scenarios),
	}
}

func (n libraryCounts) describe() string {
	return fmt.Sprintf("%d 个来源, %d 条线路, %d 个组, %d 个规则集, %d 个场景",
		n.Sources, n.Lines, n.Groups, n.RuleSets, n.Scenarios)
}

func (c *execContext) handleLibrary(args []string) int {
	const usageHint = "支持: xdial library export [--output <file>] 或 xdial library import <file> --replace"
	if len(args) == 0 {
		return c.fail("library", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "缺少 library 子命令",
			Hint:     usageHint,
		})
	}
	switch args[0] {
	case "export":
		return c.handleLibraryExport(args[1:])
	case "import":
		return c.handleLibraryImport(args[1:])
	default:
		return c.fail("library", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_UNKNOWN_COMMAND",
			Message:  fmt.Sprintf("未知 library 子命令 %q", args[0]),
			Hint:     usageHint,
		})
	}
}

// handleLibraryExport copies the host's live library (the one inside library.enc) into plaintext
// JSON so the offline commands can inspect it. Secrets never leave the keychain: only key names do.
func (c *execContext) handleLibraryExport(args []string) int {
	const cmdName = "library export"
	fs := flag.NewFlagSet("export", flag.ContinueOnError)
	outputPath := fs.String("output", "", "output library JSON file")
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail(cmdName, cliErr)
	}
	if len(pos) > 0 {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("library export 不接受多余位置参数: %v", pos),
			Hint:     "用法: xdial library export [--output <file>] [--json]",
		})
	}
	if cliErr := validatePlaintextJSONOutputPath("--output", *outputPath); cliErr != nil {
		return c.fail(cmdName, cliErr)
	}

	sockPath, _, _, sockErr := resolveControlSocket(c.Global.Identity)
	if sockErr != nil {
		return c.fail(cmdName, sockErr)
	}
	data, rpcErr := callControlSocket(sockPath, "library_export", nil)
	if rpcErr != nil {
		return c.fail(cmdName, rpcErr)
	}

	var resp struct {
		Library               json.RawMessage `json:"library"`
		CredentialRefs        []string        `json:"credential_refs"`
		MissingCredentialRefs []string        `json:"missing_credential_refs"`
	}
	if err := json.Unmarshal(data, &resp); err != nil {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_PROTOCOL_INVALID",
			Message:  fmt.Sprintf("解析宿主 library_export 响应失败: %v", err),
		})
	}
	if len(bytes.TrimSpace(resp.Library)) == 0 || string(bytes.TrimSpace(resp.Library)) == "null" {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_PROTOCOL_INVALID",
			Message:  "宿主 library_export 响应缺少 library 字段",
		})
	}
	lib, err := model.ParseLibrary(resp.Library)
	if err != nil {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_PROTOCOL_INVALID",
			Message:  fmt.Sprintf("宿主返回的配置库无法按 XDial Library 解析: %v", err),
		})
	}

	// Keep the host's document byte-for-byte (only re-indented) so the export stays a faithful backup.
	var pretty bytes.Buffer
	if err := json.Indent(&pretty, resp.Library, "", "  "); err != nil {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_JSON_ENCODE",
			Message:  err.Error(),
		})
	}
	pretty.WriteByte('\n')

	written := false
	if *outputPath != "" {
		if err := writeFileAtomic(*outputPath, pretty.Bytes(), 0o600); err != nil {
			return c.fail(cmdName, &cliError{
				ExitCode: ExitRuntime,
				Code:     "ERR_IO",
				Message:  fmt.Sprintf("写入配置文件失败: %v", err),
				Hint:     "检查目标目录权限与路径是否正确",
			})
		}
		written = true
	}

	counts := countLibrary(lib)
	credRefs := nonNilSlice(resp.CredentialRefs)
	missingRefs := nonNilSlice(resp.MissingCredentialRefs)
	payload := struct {
		Written               bool            `json:"written"`
		Path                  string          `json:"path,omitempty"`
		Counts                libraryCounts   `json:"counts"`
		CredentialRefs        []string        `json:"credential_refs"`
		MissingCredentialRefs []string        `json:"missing_credential_refs"`
		Library               json.RawMessage `json:"library,omitempty"`
	}{
		Written:               written,
		Path:                  *outputPath,
		Counts:                counts,
		CredentialRefs:        credRefs,
		MissingCredentialRefs: missingRefs,
	}
	if !written {
		payload.Library = resp.Library
	}

	return c.success(cmdName, payload, func(w io.Writer) error {
		if !written {
			// Keep stdout a pure JSON document so `xdial library export > lib.json` just works.
			if len(missingRefs) > 0 {
				fmt.Fprintf(c.Stderr, "警告: %d 个凭据键在宿主钥匙串中没有对应明文: %s\n", len(missingRefs), strings.Join(missingRefs, ", "))
			}
			_, err := w.Write(pretty.Bytes())
			return err
		}
		fmt.Fprintf(w, "已导出宿主配置库: %s (0600)\n", *outputPath)
		fmt.Fprintf(w, "配置库规模: %s\n", counts.describe())
		fmt.Fprintf(w, "引用的凭据键 (%d 个，仅键名；明文保存在钥匙串中，不会导出): %s\n", len(credRefs), strings.Join(credRefs, ", "))
		if len(missingRefs) > 0 {
			fmt.Fprintf(w, "警告: %d 个凭据键在宿主钥匙串中没有对应明文: %s\n", len(missingRefs), strings.Join(missingRefs, ", "))
		}
		fmt.Fprintf(w, "下一步: 可对该文件执行 xdial config check / config compile / explain；修改后用 `xdial library import %s --replace` 写回宿主\n", *outputPath)
		return nil
	})
}

// handleLibraryImport replaces the host's whole library with a plaintext JSON file. This is the
// only path by which the output of the offline commands (init, sub import, import-legacy) reaches the App.
func (c *execContext) handleLibraryImport(args []string) int {
	const cmdName = "library import"
	const usage = "用法: xdial library import <file> [--credentials <json-file>] --replace [--json]"
	fs := flag.NewFlagSet("import", flag.ContinueOnError)
	credsPath := fs.String("credentials", "", "credentials JSON file")
	replace := fs.Bool("replace", false, "confirm replacing the whole host library")
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail(cmdName, cliErr)
	}
	if len(pos) != 1 {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "library import 需要且仅需要 1 个配置文件路径参数",
			Hint:     usage,
		})
	}
	if !*replace {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "library import 将整体替换宿主当前配置库，必须加 --replace 确认",
			Hint:     "建议先 `xdial library export --output backup.json` 备份，再执行 `xdial library import <file> --replace`",
		})
	}

	// Validate locally first: an invalid file must never reach the host.
	libPath := pos[0]
	raw, lib, cliErr := loadLibraryFileRaw(libPath)
	if cliErr != nil {
		return c.fail(cmdName, cliErr)
	}
	if err := lib.Validate(); err != nil {
		return c.fail(cmdName, validationCLIError(err))
	}
	tree, err := libraryWireTree(raw)
	if err != nil {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitValidation,
			Code:     "ERR_CONFIG_INVALID",
			Message:  fmt.Sprintf("解析配置库 JSON 失败: %v", err),
			Hint:     "检查 JSON 语法与字段类型是否正确",
		})
	}

	// Only secrets the library actually references are sent; unrelated keys stay out of the keychain.
	required := collectRequiredCredentials(lib)
	sendCreds := map[string]any{}
	var ignoredKeys []string
	if *credsPath != "" {
		loaded, cErr := loadCredentialsFile(*credsPath)
		if cErr != nil {
			return c.fail(cmdName, cErr)
		}
		for key, secret := range loaded {
			if !slices.Contains(required, key) {
				ignoredKeys = append(ignoredKeys, key)
				continue
			}
			if secret != "" {
				sendCreds[key] = secret
			}
		}
		slices.Sort(ignoredKeys)
	}

	params := map[string]any{"library": tree, "replace": true}
	if len(sendCreds) > 0 {
		params["credentials"] = sendCreds
	}

	sockPath, _, _, sockErr := resolveControlSocket(c.Global.Identity)
	if sockErr != nil {
		return c.fail(cmdName, sockErr)
	}
	data, rpcErr := callControlSocket(sockPath, "library_import", params)
	if rpcErr != nil {
		return c.fail(cmdName, rpcErr)
	}

	var resp struct {
		Phase                 string        `json:"phase"`
		Counts                libraryCounts `json:"counts"`
		PendingRuntimeChanges bool          `json:"pending_runtime_changes"`
		CredentialsUpdated    int           `json:"credentials_updated"`
		MissingCredentialRefs []string      `json:"missing_credential_refs"`
	}
	fields := map[string]json.RawMessage{}
	if err := errors.Join(json.Unmarshal(data, &fields), json.Unmarshal(data, &resp)); err != nil {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_PROTOCOL_INVALID",
			Message:  "解析宿主 library_import 响应失败（配置库已被宿主接受）",
			Hint:     "执行 `xdial status` 确认宿主当前状态",
		})
	}

	var warnings []string
	if len(resp.MissingCredentialRefs) > 0 {
		warnings = append(warnings, fmt.Sprintf("%d 个凭据键在宿主钥匙串中没有对应明文，相关线路将无法连接: %s；请用 --credentials <json-file> 补充后重新导入",
			len(resp.MissingCredentialRefs), strings.Join(resp.MissingCredentialRefs, ", ")))
	}
	if len(ignoredKeys) > 0 {
		warnings = append(warnings, fmt.Sprintf("凭据文件中 %d 个键未被配置库引用，已忽略: %s", len(ignoredKeys), strings.Join(ignoredKeys, ", ")))
	}

	// Envelope data = the host's payload (status fields + counts) plus what the CLI itself did.
	payload := map[string]any{}
	for key, value := range fields {
		payload[key] = value
	}
	payload["library_file"] = libPath
	if *credsPath != "" {
		payload["credentials_file"] = *credsPath
		payload["ignored_credential_keys"] = nonNilSlice(ignoredKeys)
	}
	payload["warnings"] = nonNilSlice(warnings)

	return c.success(cmdName, payload, func(w io.Writer) error {
		fmt.Fprintf(w, "已将 %s 导入宿主配置库（整体替换）\n", libPath)
		fmt.Fprintf(w, "配置库规模: %s\n", resp.Counts.describe())
		if resp.CredentialsUpdated > 0 {
			fmt.Fprintf(w, "已写入 %d 项凭据到宿主钥匙串\n", resp.CredentialsUpdated)
		}
		for _, warn := range warnings {
			fmt.Fprintf(w, "警告: %s\n", warn)
		}
		switch {
		case resp.PendingRuntimeChanges:
			fmt.Fprintln(w, "隧道已连接，新配置尚未生效: 请执行 `xdial connect` 重新应用")
		case resp.Phase == "connected":
			fmt.Fprintln(w, "隧道已连接，本次导入没有改变当前运行的配置")
		default:
			fmt.Fprintln(w, "隧道未连接，新配置将在下次 `xdial connect` 时生效")
		}
		return nil
	})
}

// libraryWireTree turns a library file into the generic JSON tree sent to the host. It keeps the
// file's own fields and number literals, and only fixes encodings the host cannot decode.
func libraryWireTree(raw []byte) (map[string]any, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var tree map[string]any
	if err := dec.Decode(&tree); err != nil {
		return nil, err
	}
	if tree == nil {
		return nil, fmt.Errorf("配置库 JSON 顶层必须是对象")
	}
	normalizeWireGuardReserved(tree)
	return tree, nil
}

// normalizeWireGuardReserved rewrites lines[].wireguard.peers[].reserved from the legacy base64
// string (written by CLI builds before model.ByteList) into the number array the host's Swift
// model ([UInt8]) decodes. The file is forwarded as a raw tree, so the model's own decoder is not involved.
func normalizeWireGuardReserved(tree map[string]any) {
	lines, _ := tree["lines"].([]any)
	for _, rawLine := range lines {
		line, _ := rawLine.(map[string]any)
		wireGuard, _ := line["wireguard"].(map[string]any)
		peers, _ := wireGuard["peers"].([]any)
		for _, rawPeer := range peers {
			peer, _ := rawPeer.(map[string]any)
			encoded, ok := peer["reserved"].(string)
			if !ok {
				continue
			}
			decoded, err := base64.StdEncoding.DecodeString(encoded)
			if err != nil {
				continue
			}
			numbers := make([]any, len(decoded))
			for i, b := range decoded {
				numbers[i] = int(b)
			}
			peer["reserved"] = numbers
		}
	}
}
