package main

import (
	"flag"
	"fmt"
	"io"
)

type schemaDoc struct {
	CLIVersion      string           `json:"cli_version"`
	SchemaVersion   int              `json:"schema_version"`
	JSONEnvelope    envelopeSchema   `json:"json_envelope"`
	GlobalFlags     []flagSchema     `json:"global_flags"`
	ExitCodes       []exitCodeSchema `json:"exit_codes"`
	ControlProtocol controlProtoDoc  `json:"control_protocol"`
	Commands        []commandSchema  `json:"commands"`
}

type envelopeSchema struct {
	Success string `json:"success"`
	Failure string `json:"failure"`
}

type flagSchema struct {
	Name        string `json:"name"`
	Type        string `json:"type"`
	Default     string `json:"default,omitempty"`
	Description string `json:"description"`
}

type argSchema struct {
	Name        string `json:"name"`
	Required    bool   `json:"required"`
	Description string `json:"description"`
}

type exitCodeSchema struct {
	Code    int    `json:"code"`
	Name    string `json:"name"`
	Meaning string `json:"meaning"`
}

type controlProtoDoc struct {
	DefaultSocketTemplate       string   `json:"default_socket_template"`
	SocketEnvOverride           string   `json:"socket_env_override"`
	Framing                     string   `json:"framing"`
	RequestFormat               string   `json:"request_format"`
	SuccessResponseFormat       string   `json:"success_response_format"`
	FailureResponseFormat       string   `json:"failure_response_format"`
	DefaultTimeoutSeconds       int      `json:"default_timeout_seconds"`
	LongOperationTimeoutSeconds int      `json:"long_operation_timeout_seconds"`
	LongOperationMethods        []string `json:"long_operation_methods"`
	MaxResponseBytes            int      `json:"max_response_bytes"`
}

type commandSchema struct {
	Name       string            `json:"name"`
	Mode       string            `json:"mode"` // "offline", "online", "hybrid"
	Usage      string            `json:"usage"`
	Summary    string            `json:"summary"`
	Args       []argSchema       `json:"args,omitempty"`
	Flags      []flagSchema      `json:"flags,omitempty"`
	DataFields map[string]string `json:"data_fields,omitempty"`
	ErrorCodes []string          `json:"error_codes,omitempty"`
	RPCMethod  string            `json:"rpc_method,omitempty"`
}

func buildSchemaDoc() schemaDoc {
	return schemaDoc{
		CLIVersion:    Version,
		SchemaVersion: SchemaVersion,
		JSONEnvelope: envelopeSchema{
			Success: `{"schema_version": 1, "ok": true, "command": "<cmd>", "data": ...}`,
			Failure: `{"schema_version": 1, "ok": false, "command": "<cmd>", "error": {"code": "<ERR_CODE>", "message": "...", "hint": "...", "details": ...}}`,
		},
		GlobalFlags: []flagSchema{
			{
				Name:        "--json",
				Type:        "bool",
				Default:     "false",
				Description: "以结构化 JSON 信封输出结果（可放在子命令前、中、后任意位置）",
			},
			{
				Name:        "--identity",
				Type:        "string",
				Default:     "auto (release if present, else debug, fallback release)",
				Description: "宿主安装身份（release 或 debug）；支持环境变量 XDIAL_SOCKET 直接覆盖控制 socket 路径",
			},
			{
				Name:        "-h, --help",
				Type:        "bool",
				Default:     "false",
				Description: "显示帮助信息",
			},
		},
		ExitCodes: []exitCodeSchema{
			{Code: ExitOK, Name: "EXIT_OK", Meaning: "执行成功"},
			{Code: ExitInvalidArg, Name: "EXIT_INVALID_ARGS", Meaning: "命令行参数或用法错误"},
			{Code: ExitValidation, Name: "EXIT_VALIDATION", Meaning: "配置、订阅或 sing-box 实例校验错误"},
			{Code: ExitHostUnavail, Name: "EXIT_HOST_UNAVAILABLE", Meaning: "宿主应用未运行或控制 socket 连接失败"},
			{Code: ExitRuntime, Name: "EXIT_RUNTIME", Meaning: "运行时操作、IO、网络或迁移错误"},
		},
		ControlProtocol: controlProtoDoc{
			DefaultSocketTemplate:       "~/.xdial/v3/run/<release|debug>/control.sock",
			SocketEnvOverride:           "XDIAL_SOCKET",
			Framing:                     "Single-line UTF-8 JSON delimited by \\n over Unix domain socket",
			RequestFormat:               `{"method": "<method>", "params": {...}}`,
			SuccessResponseFormat:       `{"ok": true, "data": ...}`,
			FailureResponseFormat:       `{"ok": false, "error": {"code": "...", "message": "...", "hint": "...", "details": ...}}`,
			DefaultTimeoutSeconds:       10,
			LongOperationTimeoutSeconds: 25,
			LongOperationMethods:        []string{"connect", "switch", "urltest"},
			MaxResponseBytes:            maxControlRespBytes,
		},
		Commands: []commandSchema{
			{
				Name:    "version",
				Mode:    "offline",
				Usage:   "version [--json]",
				Summary: "输出 CLI 版本、sing-box 版本与 Go 运行时版本",
				DataFields: map[string]string{
					"cli_version":      "XDial CLI 版本号",
					"sing_box_version": "内嵌 sing-box 引擎版本",
					"go_version":       "Go 编译版本",
					"os":               "操作系统",
					"arch":             "CPU 架构",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS"},
			},
			{
				Name:    "schema",
				Mode:    "offline",
				Usage:   "schema [--json]",
				Summary: "输出完整的自描述命令树、参数说明、返回字段、退出码表与控制协议文档",
				DataFields: map[string]string{
					"cli_version":      "XDial CLI 版本号",
					"schema_version":   "Schema 版本号（固定为 1）",
					"json_envelope":    "统一 JSON 响应信封格式",
					"global_flags":     "全局选项列表",
					"exit_codes":       "固定退出码表",
					"control_protocol": "宿主控制 Unix socket 协议说明（常规超时 10s，connect/switch/urltest 长操作超时 25s）",
					"commands":         "全部子命令定义列表",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS"},
			},
			{
				Name:    "init",
				Mode:    "offline",
				Usage:   "init [--output <file>] [--json]",
				Summary: "生成一份干净的默认 XDial v3 配置库 JSON",
				Flags: []flagSchema{
					{Name: "--output", Type: "string", Description: "将生成的默认配置库写入指定文件路径"},
				},
				DataFields: map[string]string{
					"written": "是否已写入文件",
					"path":    "写入路径（提供 --output 时）",
					"library": "生成的 model.Library 文档",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_JSON_ENCODE"},
			},
			{
				Name:    "config check",
				Mode:    "offline",
				Usage:   "config check <file> [--credentials <json-file>] [--json]",
				Summary: "校验配置库模型不变量并对全部场景试编译及运行 sing-box 实例级校验",
				Args: []argSchema{
					{Name: "file", Required: true, Description: "XDial Library JSON 文件路径"},
				},
				Flags: []flagSchema{
					{Name: "--credentials", Type: "string", Description: "凭据字典 JSON 文件路径（未传时注入结构校验占位凭据）"},
				},
				DataFields: map[string]string{
					"valid":                        "是否全部校验通过",
					"schema_version":               "配置 Schema 版本",
					"scenarios_checked":            "各场景编译摘要（scenario_id/scenario_name/runtime_fingerprint/active_lines/active_groups/rule_sets/warnings）",
					"required_credentials":         "配置中线路引用的全部 CredentialRef 键名",
					"used_placeholder_credentials": "是否使用了占位凭据进行结构校验",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_CONFIG_INVALID", "ERR_VALIDATION", "ERR_CREDENTIALS_INVALID", "ERR_COMPILE_FAILED", "ERR_SINGBOX_CHECK_FAILED"},
			},
			{
				Name:    "config compile",
				Mode:    "offline",
				Usage:   "config compile <file> [--scenario <id>] [--credentials <json-file>] [--local-port] [--working-dir <dir>] [--json]",
				Summary: "编译指定场景并运行 sing-box 实例校验，输出标准 sing-box v1.14+ JSON 配置",
				Args: []argSchema{
					{Name: "file", Required: true, Description: "XDial Library JSON 文件路径"},
				},
				Flags: []flagSchema{
					{Name: "--scenario", Type: "string", Description: "目标场景 ID（默认使用 active_scenario_id 或首个场景）"},
					{Name: "--credentials", Type: "string", Description: "凭据字典 JSON 文件路径"},
					{Name: "--local-port", Type: "bool", Default: "false", Description: "是否启用本地 mixed 入站（127.0.0.1:local_mixed_port）"},
					{Name: "--working-dir", Type: "string", Description: "运行时工作目录（用于 Tailscale state_directory 等）"},
				},
				DataFields: map[string]string{
					"scenario_id":         "编译的场景 ID",
					"scenario_name":       "编译的场景名称",
					"runtime_fingerprint": "编译产物确定性运行时指纹（runtime-v1:...）",
					"active_lines":        "有效依赖闭包中的线路 ID 列表",
					"active_groups":       "有效依赖闭包中的线路组 ID 列表",
					"rule_sets":           "启用的规则集 ID 列表",
					"warnings":            "编译警告（例如未注入凭据或 SOCKS TLS 提示）",
					"sing_box_config":     "标准 sing-box JSON 配置对象",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_CONFIG_INVALID", "ERR_CREDENTIALS_INVALID", "ERR_COMPILE_FAILED", "ERR_SINGBOX_CHECK_FAILED"},
			},
			{
				Name:    "explain",
				Mode:    "offline",
				Usage:   "explain <file> <target> [--scenario <id>] [--json]",
				Summary: "模拟三层 DNS 与路由规则，解释目标域名/IP/URL 命中的规则集、出口线路与 DNS 视角",
				Args: []argSchema{
					{Name: "file", Required: true, Description: "XDial Library JSON 文件路径"},
					{Name: "target", Required: true, Description: "目标域名、IP、host:port 或 URL"},
				},
				Flags: []flagSchema{
					{Name: "--scenario", Type: "string", Description: "目标场景 ID（默认使用 active_scenario_id）"},
				},
				DataFields: map[string]string{
					"target":                     "原始查询目标",
					"parsed_host":                "解析出的主机名",
					"parsed_ip":                  "解析出的 IP 地址",
					"parsed_port":                "解析出的端口",
					"scenario_id":                "评估的场景 ID",
					"scenario_name":              "评估的场景名称",
					"matched_rule_index":         "命中规则序号（-1 表示命中第一层内网后缀或回落 final）",
					"matched_rule_set_id":        "命中的规则集 ID",
					"matched_reason":             "命中原因说明",
					"selected_line_id":           "最终选定的出口线路或组 ID",
					"selected_line_type":         "出口类型",
					"dns_server_tag":             "对应的 sing-box DNS 服务器 tag",
					"dns_perspective":            "DNS 解析视角说明",
					"candidate_remote_rule_sets": "此前经过的远程规则集 ID（需运行时 .srs 匹配）",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_CONFIG_INVALID", "ERR_EXPLAIN_FAILED"},
			},
			{
				Name:    "sub preview",
				Mode:    "offline",
				Usage:   "sub preview <file-or-url> [--name <name>] [--lines-only] [--json]",
				Summary: "解析本地文件或 HTTP(S) 订阅 URL 并预览节点、组、规则集与警告（不输出明文凭据）",
				Args: []argSchema{
					{Name: "file-or-url", Required: true, Description: "订阅文件路径或 http(s):// URL（请求超时 15s）"},
				},
				Flags: []flagSchema{
					{Name: "--name", Type: "string", Description: "来源显示名称"},
					{Name: "--lines-only", Type: "bool", Default: "false", Description: "仅解析节点并生成默认组，忽略订阅内分流规则"},
				},
				DataFields: map[string]string{
					"source":          "解析出的 Source 元信息与导入警告",
					"line_count":      "节点数量",
					"group_count":     "线路组数量",
					"rule_set_count":  "规则集数量",
					"has_scenario":    "是否生成了默认场景",
					"credential_refs": "凭据引用键名列表（明文密码已隐藏）",
					"lines":           "解析出的线路摘要列表",
					"groups":          "解析出的线路组列表",
					"rule_sets":       "解析出的规则集列表",
					"scenario":        "生成的场景（若有）",
					"warnings":        "导入警告列表",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_SUBSCRIPTION_INVALID", "ERR_FETCH_FAILED", "ERR_IO"},
			},
			{
				Name:    "sub import",
				Mode:    "offline",
				Usage:   "sub import <library-file> <sub-file-or-url> [--id <source-id>] [--name <name>] [--credentials-out <file>] [--lines-only] [--json]",
				Summary: "导入新订阅或增量刷新已有来源并写回配置库 JSON（可选写出脱敏后的凭据字典）",
				Args: []argSchema{
					{Name: "library-file", Required: true, Description: "目标 XDial Library JSON 文件路径"},
					{Name: "sub-file-or-url", Required: true, Description: "订阅文件路径或 http(s):// URL"},
				},
				Flags: []flagSchema{
					{Name: "--id", Type: "string", Description: "指定来源 ID（若已存在则按增量刷新模式更新）"},
					{Name: "--name", Type: "string", Description: "来源显示名称"},
					{Name: "--credentials-out", Type: "string", Description: "合并写入凭据字典的 JSON 文件路径（权限 0600）"},
					{Name: "--lines-only", Type: "bool", Default: "false", Description: "仅导入节点，忽略订阅内分流规则"},
				},
				DataFields: map[string]string{
					"library_file":     "写回的配置库文件路径",
					"credentials_file": "写回的凭据文件路径（若提供 --credentials-out）",
					"refreshed":        "是否按已有来源执行了增量刷新",
					"source_id":        "来源 ID",
					"source_name":      "来源名称",
					"total_lines":      "合并后配置库总线路数",
					"total_groups":     "合并后总线路组数",
					"total_rule_sets":  "合并后总规则集数",
					"total_scenarios":  "合并后总场景数",
					"credential_refs":  "本次相关凭据引用键名列表（不含明文）",
					"warnings":         "导入/刷新警告",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_CONFIG_INVALID", "ERR_CREDENTIALS_INVALID", "ERR_FETCH_FAILED", "ERR_SUBSCRIPTION_INVALID", "ERR_JSON_ENCODE"},
			},
			{
				Name:    "import-legacy",
				Mode:    "offline",
				Usage:   "import-legacy [--vault <profiles.enc>] [--key-hex <64-hex>] [--output <library.json>] [--credentials-out <creds.json>] [--sync-keychain] [--dry-run] [--json]",
				Summary: "只读解密并迁移旧版 ~/.xdial/configuration/profiles.enc（绝不回写或删除旧库，绝不打印明文凭据）",
				Flags: []flagSchema{
					{Name: "--vault", Type: "string", Default: "~/.xdial/configuration/profiles.enc", Description: "旧版加密配置库路径"},
					{Name: "--key-hex", Type: "string", Description: "64 位十六进制 AES-256 密钥（未传时在 macOS 自动从系统钥匙串只读获取）"},
					{Name: "--output", Type: "string", Description: "写出迁移后的 Library JSON 文件路径（权限 0600，禁止直接写入 .enc）"},
					{Name: "--credentials-out", Type: "string", Description: "写出迁移后的凭据字典 JSON 文件路径（权限 0600，禁止直接写入 .enc）"},
					{Name: "--sync-keychain", Type: "bool", Default: "false", Description: "将迁移出的凭据同步合并写入 macOS 系统钥匙串（按 --identity 区分 release/debug）"},
					{Name: "--dry-run", Type: "bool", Default: "false", Description: "仅输出迁移统计报告，绝不写盘、绝不写入钥匙串、绝不印出明文密码"},
				},
				DataFields: map[string]string{
					"vault_path":      "读取的旧加密库路径",
					"dry_run":         "是否为演练模式",
					"report":          "迁移统计报告（sources/lines/groups/rule_sets/scenarios/secrets/skipped）",
					"written_library": "写出的配置库路径（非 dry-run 且提供 --output）",
					"written_creds":   "写出的凭据文件路径（非 dry-run 且提供 --credentials-out）",
					"synced_keychain": "已同步凭据的目标钥匙串 service/account 标识（非 dry-run 且启用 --sync-keychain）",
					"credential_refs": "迁移出的凭据引用键名列表（不含明文）",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_INVALID_KEY", "ERR_LEGACY_KEYCHAIN", "ERR_LEGACY_MIGRATION", "ERR_KEYCHAIN_SYNC", "ERR_IO", "ERR_JSON_ENCODE"},
			},
			{
				Name:       "status",
				Mode:       "online",
				Usage:      "status [--json]",
				Summary:    "查询宿主运行状态、活动场景、隧道连接与分组选线摘要",
				RPCMethod:  "status",
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_HOST_UNAVAILABLE", "ERR_JSON_ENCODE", "ERR_SOCKET_WRITE", "ERR_SOCKET_READ", "ERR_PROTOCOL_INVALID", "ERR_REMOTE_ERROR"},
			},
			{
				Name:      "connect",
				Mode:      "online",
				Usage:     "connect [scenario-id] [--json]",
				Summary:   "启动宿主隧道连接（可选指定目标场景 ID，长操作超时 25s）",
				RPCMethod: "connect",
				Args: []argSchema{
					{Name: "scenario-id", Required: false, Description: "要连接的场景 ID"},
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_HOST_UNAVAILABLE", "ERR_JSON_ENCODE", "ERR_SOCKET_WRITE", "ERR_SOCKET_READ", "ERR_PROTOCOL_INVALID", "ERR_REMOTE_ERROR"},
			},
			{
				Name:       "disconnect",
				Mode:       "online",
				Usage:      "disconnect [--json]",
				Summary:    "断开宿主隧道连接",
				RPCMethod:  "disconnect",
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_HOST_UNAVAILABLE", "ERR_JSON_ENCODE", "ERR_SOCKET_WRITE", "ERR_SOCKET_READ", "ERR_PROTOCOL_INVALID", "ERR_REMOTE_ERROR"},
			},
			{
				Name:      "switch",
				Mode:      "online",
				Usage:     "switch <scenario-id> [--json]",
				Summary:   "切换宿主当前活动场景并触发配置重载（长操作超时 25s）",
				RPCMethod: "switch",
				Args: []argSchema{
					{Name: "scenario-id", Required: true, Description: "目标场景 ID"},
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_HOST_UNAVAILABLE", "ERR_JSON_ENCODE", "ERR_SOCKET_WRITE", "ERR_SOCKET_READ", "ERR_PROTOCOL_INVALID", "ERR_REMOTE_ERROR"},
			},
			{
				Name:      "select",
				Mode:      "online",
				Usage:     "select <group-id> <outbound-id> [--json]",
				Summary:   "在 selector 线路组内切换当前选中出口（不断流热切换）",
				RPCMethod: "select",
				Args: []argSchema{
					{Name: "group-id", Required: true, Description: "selector 线路组 ID"},
					{Name: "outbound-id", Required: true, Description: "组内目标线路或子组 ID"},
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_HOST_UNAVAILABLE", "ERR_JSON_ENCODE", "ERR_SOCKET_WRITE", "ERR_SOCKET_READ", "ERR_PROTOCOL_INVALID", "ERR_REMOTE_ERROR"},
			},
			{
				Name:      "urltest",
				Mode:      "online",
				Usage:     "urltest [group-id] [--json]",
				Summary:   "触发线路组测速（可指定 group-id 或测速全部组，长操作超时 25s）",
				RPCMethod: "urltest",
				Args: []argSchema{
					{Name: "group-id", Required: false, Description: "要测速的线路组 ID"},
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_HOST_UNAVAILABLE", "ERR_JSON_ENCODE", "ERR_SOCKET_WRITE", "ERR_SOCKET_READ", "ERR_PROTOCOL_INVALID", "ERR_REMOTE_ERROR"},
			},
			{
				Name:      "logs",
				Mode:      "online",
				Usage:     "logs [--limit <n>] [--json]",
				Summary:   "获取宿主最近运行日志",
				RPCMethod: "logs",
				Flags: []flagSchema{
					{Name: "--limit", Type: "int", Default: "100", Description: "返回日志最大条数"},
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_HOST_UNAVAILABLE", "ERR_JSON_ENCODE", "ERR_SOCKET_WRITE", "ERR_SOCKET_READ", "ERR_PROTOCOL_INVALID", "ERR_REMOTE_ERROR"},
			},
			{
				Name:      "doctor",
				Mode:      "hybrid",
				Usage:     "doctor [--json]",
				Summary:   "运行宿主与本地环境诊断；宿主未启动时也会离线返回诊断条目与启动提示",
				RPCMethod: "doctor",
				DataFields: map[string]string{
					"host_running": "宿主控制服务是否在线",
					"identity":     "解析使用的宿主身份 (release/debug/custom)",
					"socket_path":  "检查的控制 socket 路径",
					"checks":       "诊断检查项列表 (name, status, detail, hint)",
					"host":         "宿主在线返回的详细诊断数据",
					"hints":        "建议操作提示",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_JSON_ENCODE", "ERR_SOCKET_WRITE", "ERR_SOCKET_READ", "ERR_PROTOCOL_INVALID", "ERR_REMOTE_ERROR"},
			},
		},
	}
}

func (c *execContext) handleSchema(args []string) int {
	fs := flag.NewFlagSet("schema", flag.ContinueOnError)
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail("schema", cliErr)
	}
	if len(pos) > 0 {
		return c.fail("schema", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("schema 不接受多余位置参数: %v", pos),
			Hint:     "用法: xdial schema [--json]",
		})
	}
	doc := buildSchemaDoc()
	return c.success("schema", doc, func(w io.Writer) error {
		fmt.Fprintf(w, "XDial CLI Schema v%d (CLI %s)\n", doc.SchemaVersion, doc.CLIVersion)
		fmt.Fprintf(w, "Control Socket: %s (env: %s)\n\n", doc.ControlProtocol.DefaultSocketTemplate, doc.ControlProtocol.SocketEnvOverride)
		fmt.Fprintln(w, "Commands:")
		for _, cmd := range doc.Commands {
			fmt.Fprintf(w, "  %-30s [%-7s] %s\n", cmd.Usage, cmd.Mode, cmd.Summary)
		}
		fmt.Fprintln(w, "\nExit Codes:")
		for _, ec := range doc.ExitCodes {
			fmt.Fprintf(w, "  %d  %-22s %s\n", ec.Code, ec.Name, ec.Meaning)
		}
		return nil
	})
}
