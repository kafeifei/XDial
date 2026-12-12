package main

import (
	"flag"
	"fmt"
	"io"
	"time"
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
	DefaultSocketTemplate        string   `json:"default_socket_template"`
	SocketEnvOverride            string   `json:"socket_env_override"`
	Framing                      string   `json:"framing"`
	RequestFormat                string   `json:"request_format"`
	SuccessResponseFormat        string   `json:"success_response_format"`
	FailureResponseFormat        string   `json:"failure_response_format"`
	Methods                      []string `json:"methods"`
	HostProcessingTimeoutSeconds int      `json:"host_processing_timeout_seconds"`
	DefaultTimeoutSeconds        int      `json:"default_timeout_seconds"`
	TimeoutBehavior              string   `json:"timeout_behavior"`
	RemoteErrorMapping           string   `json:"remote_error_mapping"`
	MaxRequestBytes              int      `json:"max_request_bytes"`
	MaxResponseBytes             int      `json:"max_response_bytes"`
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

// onlineErrorCodes lists the codes any command that talks to the host can return, plus extras.
// Host business failures always surface as ERR_REMOTE_ERROR (host code in error.details.remote_code).
func onlineErrorCodes(extra ...string) []string {
	codes := []string{
		"ERR_INVALID_ARGS", "ERR_IO", "ERR_HOST_UNAVAILABLE", "ERR_HOST_TIMEOUT", "ERR_JSON_ENCODE",
		"ERR_SOCKET_WRITE", "ERR_SOCKET_READ", "ERR_PROTOCOL_INVALID", "ERR_REMOTE_ERROR",
	}
	return append(codes, extra...)
}

// statusDataFields documents the status payload built by the host (ControlSocketServer.buildStatusPayload).
// status, connect, disconnect, switch and reload all return it; library import returns it plus extras.
func statusDataFields() map[string]string {
	return map[string]string{
		"app_version":          "string，宿主应用版本号",
		"build_number":         "string，宿主应用构建号",
		"library_loaded":       "bool，宿主是否已加载配置库。为 false 时，下面由配置库得出的字段（active_scenario_*、scenarios、library_groups 等）只是占位内容，不是用户的配置；并且除 status / doctor / logs / reload / disconnect 外的方法一律返回 library_not_loaded，需先 xdial reload 或在 App 里恢复配置库。旧版宿主不返回这个字段，按已加载处理",
		"library_error":        "string 或 null，配置库未加载的原因（仍在加载中，或加载失败的具体原因，已脱敏）；已加载时为 null。旧版宿主不返回这个字段",
		"phase":                "string，隧道连接阶段：disconnected / connecting / connected / reasserting / disconnecting / failed",
		"active_scenario_id":   "string，用户【选中】的场景 ID（下次连接/应用时使用）；不代表隧道正在运行它，正在运行的见 applied_scenario_id",
		"active_scenario_name": "string，选中场景的名称",
		"applied_scenario_id":  "string 或 null，隧道里【已生效/正在运行】的场景 ID；未连接时为 null。与 active_scenario_id 不同表示选了新场景但还没应用",
		"has_pending_changes":  "bool，已连接时选中的场景或配置与正在运行的不一致（需要 xdial connect 重新应用）；未连接时恒为 false",
		"scenarios":            "array，配置库中的全部场景，每项 {id: string, name: string}",
		"uplink_bps":           "int，当前上行速率（字节/秒）",
		"downlink_bps":         "int，当前下行速率（字节/秒）",
		"uplink_total":         "int，本次连接累计上行字节数",
		"downlink_total":       "int，本次连接累计下行字节数",
		"connections":          "int，当前连接数（入站 + 出站）",
		"memory_bytes":         "int，隧道进程内存占用（字节）",
		"groups":               "array，【运行时】线路组，未连接时为空数组；每项 {tag: string, type: string, selectable: bool, selected: string, members: [{tag: string, type: string, url_test_time: int（最近测速的 Unix 秒，0 表示未测）, url_test_delay_ms: int}]}",
		"library_groups":       "array，【配置库里】的线路组，未连接时也有；每项 {id: string, name: string, mode: \"selector\"|\"urltest\", selected: string 或 null（库里保存的默认选中）, members: [string]（有效成员 ID，含按来源自动收录的线路）}。select 的 group-id / outbound-id 取自这里",
		"tailscale":            "array，Tailscale 端点运行状态，每项 {endpoint_tag: string, backend_state: string, state_text: string, auth_url: string 或 null（已脱敏）, network_name: string 或 null, magic_dns_suffix: string 或 null, self_ips: [string], exit_node_id: string 或 null, peers_count: int}",
		"openconnect":          "array，OpenConnect 端点运行状态，每项 {endpoint_tag: string, state: string, state_text: string, error: string 或 null（已脱敏）, ipv4: [string], ipv6: [string], dns: [string], mtu: int, has_auth_challenge: bool}",
		"last_error":           "string 或 null，最近一次运行错误（已脱敏）",
	}
}

// withFields returns base plus extra entries, without mutating base.
func withFields(base map[string]string, extra map[string]string) map[string]string {
	out := make(map[string]string, len(base)+len(extra))
	for k, v := range base {
		out[k] = v
	}
	for k, v := range extra {
		out[k] = v
	}
	return out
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
				Description: "宿主安装身份（release 或 debug）；支持环境变量 XDIAL_SOCKET 直接覆盖控制 socket 路径。XDIAL_SOCKET 只决定连哪个 socket，不说明对面是哪种安装：需要区分身份的操作（如 import-legacy --sync-keychain 写哪个钥匙串条目）在没给 --identity 时会向该 socket 的宿主询问（doctor 返回的 identity），问不到就报错要求显式指定",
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
			{Code: ExitHostUnavail, Name: "EXIT_HOST_UNAVAILABLE", Meaning: "宿主应用未运行：控制 socket 连不上（只有 ERR_HOST_UNAVAILABLE 用这个退出码）"},
			{Code: ExitRuntime, Name: "EXIT_RUNTIME", Meaning: "运行时操作、IO、网络或迁移错误；也包括宿主在运行但没有给出可用答复的情况：超时未响应（ERR_HOST_TIMEOUT）、连接建立后通信中断或响应过大（ERR_SOCKET_WRITE、ERR_SOCKET_READ）、响应无法解析（ERR_PROTOCOL_INVALID），以及宿主返回的业务错误（ERR_REMOTE_ERROR）"},
		},
		ControlProtocol: controlProtoDoc{
			DefaultSocketTemplate: "~/.xdial/v3/run/<release|debug>/control.sock",
			SocketEnvOverride:     "XDIAL_SOCKET",
			Framing:               "Single-line UTF-8 JSON delimited by \\n over Unix domain socket",
			RequestFormat:         `{"method": "<method>", "params": {...}}`,
			SuccessResponseFormat: `{"ok": true, "data": ...}`,
			FailureResponseFormat: `{"ok": false, "error": {"code": "<host_code>", "message": "...", "hint": "..."}}`,
			Methods: []string{
				"status", "connect", "disconnect", "switch", "select", "urltest", "logs", "reload", "doctor",
				"library_export", "library_import",
			},
			HostProcessingTimeoutSeconds: int(hostProcessingTimeout / time.Second),
			DefaultTimeoutSeconds:        int(controlTimeout / time.Second),
			TimeoutBehavior:              "所有方法共用同一个等待时间 default_timeout_seconds（35 秒），不按方法区分。宿主自己把单个请求的处理限制在 host_processing_timeout_seconds（30 秒），到时返回 request_timeout；CLI 等得更久，因此不会抢在宿主之前放弃。两种超时都报 ERR_HOST_TIMEOUT（退出码 5，表示宿主在运行但可能卡住），与连不上控制 socket 的 ERR_HOST_UNAVAILABLE（退出码 4，宿主未运行）区分",
			RemoteErrorMapping:           "宿主返回的业务错误在 CLI 信封里统一为 error.code = \"ERR_REMOTE_ERROR\"，宿主原始小写码（如 scenario_not_found、connect_failed、switch_failed、group_not_found、select_failed、no_urltest_group、urltest_failed、reload_failed、library_not_loaded、replace_required、invalid_library、import_failed、missing_param、invalid_param、unknown_method）放在 error.details.remote_code，message 与 hint 原样透传；唯一例外是宿主自己的处理超时 request_timeout，映射为 ERR_HOST_TIMEOUT。library_not_loaded 表示宿主还没加载配置库（status 的 library_loaded 为 false，原因见 library_error）：此时除 status / doctor / logs / reload / disconnect 外的方法一律返回它，先 xdial reload 或在 App 里恢复配置库",
			MaxRequestBytes:              maxControlReqBytes,
			MaxResponseBytes:             maxControlRespBytes,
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
					"control_protocol": "宿主控制 Unix socket 协议说明（方法列表、超时、错误码映射与请求/响应大小上限）",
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
					{Name: "--local-port", Type: "bool", Default: "false", Description: "启用本地 mixed 入站（127.0.0.1:<端口>）。前提：配置库已设置 settings.local_mixed_port（非 0）；未设置时不会生成入站，warnings 里会给出“--local-port 未生效”"},
					{Name: "--working-dir", Type: "string", Description: "运行时工作目录（用于 Tailscale state_directory 等）"},
				},
				DataFields: map[string]string{
					"scenario_id":         "编译的场景 ID",
					"scenario_name":       "编译的场景名称",
					"runtime_fingerprint": "编译产物确定性运行时指纹（runtime-v1:...）",
					"active_lines":        "有效依赖闭包中的线路 ID 列表",
					"active_groups":       "有效依赖闭包中的线路组 ID 列表",
					"rule_sets":           "启用的规则集 ID 列表",
					"warnings":            "编译警告（例如未注入凭据、SOCKS TLS 提示，或 --local-port 因 settings.local_mixed_port 未设置而未生效）",
					"sing_box_config":     "标准 sing-box JSON 配置对象",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_CONFIG_INVALID", "ERR_CREDENTIALS_INVALID", "ERR_COMPILE_FAILED", "ERR_SINGBOX_CHECK_FAILED"},
			},
			{
				Name:    "explain",
				Mode:    "offline",
				Usage:   "explain <file> <target> [--scenario <id>] [--json]",
				Summary: "模拟三层 DNS 与路由规则，解释目标域名/IP/URL 命中的规则集、出口线路与 DNS 视角。远程规则集的内容离线拿不到：结论之前有远程规则集时结果是不确定的（见 candidate_remote_rule_sets）",
				Args: []argSchema{
					{Name: "file", Required: true, Description: "XDial Library JSON 文件路径"},
					{Name: "target", Required: true, Description: "目标域名、IP、host:port 或 URL"},
				},
				Flags: []flagSchema{
					{Name: "--scenario", Type: "string", Description: "目标场景 ID（默认使用 active_scenario_id）"},
				},
				DataFields: map[string]string{
					"target":                          "原始查询目标",
					"parsed_host":                     "解析出的主机名",
					"parsed_ip":                       "解析出的 IP 地址",
					"parsed_port":                     "解析出的端口",
					"scenario_id":                     "评估的场景 ID",
					"scenario_name":                   "评估的场景名称",
					"matched_rule_index":              "命中的场景规则序号（从 0 起）；-1 表示不是场景规则命中：第一层内网权威后缀（Tailscale / OpenConnect 域名）、Tailscale / OpenConnect 内网网段自动捕获、本地域名与局域网/私网地址的直连保护，或没有任何规则命中（走兜底出口，含 candidate_remote_rule_sets 非空的不确定情况）",
					"matched_rule_set_id":             "命中的规则集 ID",
					"matched_rule_set_name":           "命中的规则集名称（规则集没有名称时为其 ID；没有命中规则集时省略）",
					"matched_reason":                  "给人看的命中原因说明，用名称（「名称」）指代规则集、线路与组，不含内部 ID；结论不确定时会写明运行时可能命中哪些远程规则集",
					"is_fallback":                     "bool，始终输出。是否【确定】落到场景兜底出口 final：没有任何规则命中、且前面没有需要运行时判定的远程规则集时为 true；candidate_remote_rule_sets 非空时一律为 false",
					"selected_line_id":                "选定的出口线路或组 ID。candidate_remote_rule_sets 非空时，这是这些远程规则集都没命中时的出口，不是确定结论",
					"selected_line_name":              "选定出口的名称：线路或组的名称（没有名称时为其 ID），内置出口为「直连」「阻断」",
					"selected_line_type":              "出口类型",
					"dns_server_tag":                  "对应的 sing-box DNS 服务器 tag",
					"dns_perspective":                 "给人看的 DNS 解析视角说明，用名称指代出口线路与端点，不含内部 ID",
					"candidate_remote_rule_sets":      "[string]，排在结论之前、离线无法判定的远程规则集 ID（按规则顺序，去重；没有时省略）。非空表示结论不确定：运行时其中任何一个先命中，都会改走它绑定的出口",
					"candidate_remote_rule_set_names": "[string]，与 candidate_remote_rule_sets 一一对应的规则集名称（没有名称时为其 ID；没有时省略）",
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
					"notes":           "[string]，订阅自带、不需要处理的信息（没有时省略），例如被过滤掉的剩余流量、到期时间这类提示项",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_SUBSCRIPTION_INVALID", "ERR_FETCH_FAILED", "ERR_IO"},
			},
			{
				Name:    "sub import",
				Mode:    "offline",
				Usage:   "sub import <library-file> <sub-file-or-url> [--id <source-id>] [--name <name>] [--credentials-out <file>] [--lines-only] [--json]",
				Summary: "导入新订阅或增量刷新已有来源并写回配置库 JSON 文件；解析出的凭据明文只会写进 --credentials-out 指定的文件，不带该参数时凭据不保存（线路将无法连接，输出里会警告）。只改文件，要进 App 需再执行 library import",
				Args: []argSchema{
					{Name: "library-file", Required: true, Description: "目标 XDial Library JSON 文件路径"},
					{Name: "sub-file-or-url", Required: true, Description: "订阅文件路径或 http(s):// URL"},
				},
				Flags: []flagSchema{
					{Name: "--id", Type: "string", Description: "指定来源 ID。先按导入规则规范化（如 \"My Sub\" 会变成合法 ID，规范化时 notes 里会说明），再判断是否已存在：已存在则按增量刷新模式更新该来源（notes 里说明“来源已存在”），不会新建第二个来源"},
					{Name: "--name", Type: "string", Description: "来源显示名称"},
					{Name: "--credentials-out", Type: "string", Description: "把解析出的凭据【明文】合并写入该 JSON 文件（凭据键名 → 明文，权限 0600，未脱敏，请妥善保管）；不提供时凭据不会保存到任何地方"},
					{Name: "--lines-only", Type: "bool", Default: "false", Description: "仅导入节点，忽略订阅内分流规则"},
				},
				DataFields: map[string]string{
					"library_file":             "写回的配置库文件路径",
					"credentials_file":         "写回的明文凭据文件路径（若提供 --credentials-out）",
					"refreshed":                "是否按已有来源执行了增量刷新",
					"source_id":                "来源 ID",
					"source_name":              "来源名称",
					"total_lines":              "合并后配置库总线路数",
					"total_groups":             "合并后总线路组数",
					"total_rule_sets":          "合并后总规则集数",
					"total_scenarios":          "合并后总场景数",
					"credential_refs":          "本次来源的线路引用的凭据键名列表（不含明文，不含其他来源的键）",
					"credentials_saved":        "bool，本次解析出的凭据是否都已保存；未带 --credentials-out 而订阅含凭据时为 false",
					"unsaved_credential_count": "int，未保存的凭据条数（>0 时这些线路无法连接）",
					"warnings":                 "导入/刷新警告；凭据未保存时包含“N 条凭据未保存…”",
					"notes":                    "[string]，给人看的说明（没有时省略），不需要用户处理：--id 被规范化成了什么、被过滤掉的订阅提示项（剩余流量、到期时间等）、来源已存在而改为增量刷新、保留了你对来源场景与线路组的修改、线路组加入了几个新节点、旧版迁移来的节点与线路组已对应等。需要注意的问题只在 warnings 里",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_CONFIG_INVALID", "ERR_CREDENTIALS_INVALID", "ERR_FETCH_FAILED", "ERR_SUBSCRIPTION_INVALID", "ERR_JSON_ENCODE"},
			},
			{
				Name:    "import-legacy",
				Mode:    "offline",
				Usage:   "import-legacy [--vault <profiles.enc>] [--key-hex <64-hex>] [--output <library.json>] [--credentials-out <creds.json>] [--sync-keychain] [--dry-run] [--json]",
				Summary: "只读解密并迁移旧版 profiles.enc（绝不回写或删除旧库，绝不打印明文凭据）。不带 --output / --credentials-out / --sync-keychain 时只是预览，不写任何东西；写出的文件要进 App 需再执行 library import。写出顺序固定为 凭据文件 → 配置库文件 → 钥匙串，任何一步失败时已完成的步骤不会回滚，失败信封的 error.details 带 written_creds / written_library / synced_keychain 三个键说明失败前做到了哪一步（未完成为空字符串）",
				Flags: []flagSchema{
					{Name: "--vault", Type: "string", Default: "~/.xdial/configuration/profiles.enc（设置了 XDIAL_HOME 时为 <XDIAL_HOME>/configuration/profiles.enc，与 App 一致）", Description: "旧版加密配置库路径"},
					{Name: "--key-hex", Type: "string", Description: "64 位十六进制 AES-256 密钥（未传时在 macOS 自动从系统钥匙串只读获取）"},
					{Name: "--output", Type: "string", Description: "写出迁移后的 Library JSON 文件路径（权限 0600，禁止直接写入 .enc）"},
					{Name: "--credentials-out", Type: "string", Description: "写出迁移后的凭据字典 JSON 文件路径（权限 0600，禁止直接写入 .enc）"},
					{Name: "--sync-keychain", Type: "bool", Default: "false", Description: "【只同步凭据】把迁移出的凭据合并写入 macOS 系统钥匙串（按 --identity 区分 release/debug；设置了 XDIAL_SOCKET 又没给 --identity 时向该 socket 的宿主询问身份，问不到就报 ERR_IDENTITY_REQUIRED，不猜）；配置库本身不会进 App，要用 xdial library import。钥匙串是最后一步：先写 --credentials-out / --output 的文件，都成功后才同步。读取现有钥匙串条目失败时中止、不覆盖；同步后自动通知运行中的宿主重新加载凭据"},
					{Name: "--dry-run", Type: "bool", Default: "false", Description: "仅输出迁移统计报告，绝不写盘、绝不写入钥匙串、绝不印出明文密码"},
				},
				DataFields: map[string]string{
					"vault_path":         "读取的旧加密库路径",
					"dry_run":            "是否为演练模式",
					"written":            "bool，本次是否真的写入了文件或钥匙串；false 表示只是预览（--dry-run，或没给任何输出参数）",
					"report":             "迁移统计报告（sources/lines/groups/rule_sets/scenarios/secrets/skipped）",
					"written_library":    "写出的配置库路径（非 dry-run 且提供 --output）",
					"written_creds":      "写出的明文凭据文件路径（非 dry-run 且提供 --credentials-out）",
					"synced_keychain":    "已同步凭据的目标钥匙串 service/account 标识（非 dry-run 且启用 --sync-keychain）",
					"host_reload":        "同步钥匙串后通知宿主重新加载的结果：reloaded（已重新加载）/ host_not_running（宿主未运行，下次启动生效）/ failed（未通知到，需手动 xdial reload）；仅 --sync-keychain 时出现",
					"host_reload_detail": "host_reload 为 failed 时的原因",
					"credential_refs":    "迁移出的凭据引用键名列表（不含明文）",
				},
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_INVALID_KEY", "ERR_LEGACY_KEYCHAIN", "ERR_LEGACY_MIGRATION", "ERR_KEYCHAIN_SYNC", "ERR_IDENTITY_REQUIRED", "ERR_IO", "ERR_JSON_ENCODE"},
			},
			{
				Name:       "status",
				Mode:       "online",
				Usage:      "status [--json]",
				Summary:    "查询宿主运行状态：连接阶段、选中场景与已生效场景、流量、运行时线路组与配置库线路组",
				RPCMethod:  "status",
				DataFields: statusDataFields(),
				ErrorCodes: onlineErrorCodes(),
			},
			{
				Name:      "connect",
				Mode:      "online",
				Usage:     "connect [scenario-id] [--json]",
				Summary:   "启动隧道，或在已连接时重新应用当前配置（可选指定场景 ID）；成功后返回 status 负载",
				RPCMethod: "connect",
				Args: []argSchema{
					{Name: "scenario-id", Required: false, Description: "要连接的场景 ID（缺省为选中的场景 active_scenario_id）"},
				},
				DataFields: statusDataFields(),
				ErrorCodes: onlineErrorCodes(),
			},
			{
				Name:       "disconnect",
				Mode:       "online",
				Usage:      "disconnect [--json]",
				Summary:    "断开隧道连接；返回 status 负载",
				RPCMethod:  "disconnect",
				DataFields: statusDataFields(),
				ErrorCodes: onlineErrorCodes(),
			},
			{
				Name:      "switch",
				Mode:      "online",
				Usage:     "switch <scenario-id> [--json]",
				Summary:   "切换选中的场景：已连接时立即重载隧道并生效，未连接时只改选中场景（下次连接生效）；返回 status 负载",
				RPCMethod: "switch",
				Args: []argSchema{
					{Name: "scenario-id", Required: true, Description: "目标场景 ID（见 status 的 scenarios）"},
				},
				DataFields: statusDataFields(),
				ErrorCodes: onlineErrorCodes(),
			},
			{
				Name:      "select",
				Mode:      "online",
				Usage:     "select <group-id> <outbound-id> [--json]",
				Summary:   "在 selector 线路组内切换选中出口：已连接时不断流热切换并写入配置；未连接时只写入配置，下次连接生效",
				RPCMethod: "select",
				Args: []argSchema{
					{Name: "group-id", Required: true, Description: "selector 线路组 ID（见 status 的 library_groups[].id）"},
					{Name: "outbound-id", Required: true, Description: "组内目标线路或子组 ID（见 status 的 library_groups[].members）"},
				},
				DataFields: map[string]string{
					"group_id":    "string，已切换的线路组 ID",
					"outbound_id": "string，新选中的成员 ID",
				},
				ErrorCodes: onlineErrorCodes(),
			},
			{
				Name:      "urltest",
				Mode:      "online",
				Usage:     "urltest [group-id] [--json]",
				Summary:   "触发线路组测速（需隧道已连接；可指定 group-id，缺省测全部组）。只触发不等结果，延迟见之后 status 的 groups[].members[].url_test_delay_ms",
				RPCMethod: "urltest",
				Args: []argSchema{
					{Name: "group-id", Required: false, Description: "要测速的线路组 ID"},
				},
				DataFields: map[string]string{
					"tested_groups": "array of string，已触发测速的线路组 ID 列表",
				},
				ErrorCodes: onlineErrorCodes(),
			},
			{
				Name:      "logs",
				Mode:      "online",
				Usage:     "logs [--limit <n>] [--json]",
				Summary:   "获取宿主运行日志。最多返回 500 条；内容是最近一次连接会话的运行日志，隧道从未连上（例如连接失败）时为空",
				RPCMethod: "logs",
				Flags: []flagSchema{
					{Name: "--limit", Type: "int", Default: "100", Description: "返回日志最大条数（宿主上限 500，超过按 500 处理）"},
				},
				DataFields: map[string]string{
					"count":   "int，本次返回的日志条数",
					"entries": "array，按时间先后排列，每项 {timestamp: string（ISO 8601）, level: int（sing-box 日志级别数值）, message: string（敏感字段已脱敏）}",
				},
				ErrorCodes: onlineErrorCodes(),
			},
			{
				Name:       "reload",
				Mode:       "online",
				Usage:      "reload [--json]",
				Summary:    "让宿主从磁盘上的加密配置库与钥匙串重新加载配置和凭据（外部改过钥匙串或配置库后使用）；返回 status 负载。已连接时不会重载隧道，是否需要重新应用见 has_pending_changes",
				RPCMethod:  "reload",
				DataFields: statusDataFields(),
				ErrorCodes: onlineErrorCodes(),
			},
			{
				Name:      "library export",
				Mode:      "online",
				Usage:     "library export [--output <file>] [--json]",
				Summary:   "把 App 正在使用的配置库导出为明文 JSON（凭据明文不导出，只给键名），之后可用 config check / config compile / explain 等离线命令检查",
				RPCMethod: "library_export",
				Flags: []flagSchema{
					{Name: "--output", Type: "string", Description: "写入该文件（权限 0600，禁止 .enc 路径）；不提供时把配置库 JSON 打到 stdout（--json 时放在 data.library）"},
				},
				DataFields: map[string]string{
					"written":                 "bool，是否已写入文件",
					"path":                    "string，写入路径（提供 --output 时）",
					"counts":                  "object，各类对象数量 {sources: int, lines: int, groups: int, rule_sets: int, scenarios: int}",
					"credential_refs":         "array of string，配置库线路引用的凭据键名（已排序，不含明文）",
					"missing_credential_refs": "array of string，被引用但宿主钥匙串里没有明文的凭据键名（对应线路无法连接）",
					"library":                 "object，配置库文档（model.Library）；仅在未提供 --output 时出现",
				},
				ErrorCodes: onlineErrorCodes(),
			},
			{
				Name:      "library import",
				Mode:      "online",
				Usage:     "library import <file> [--credentials <json-file>] --replace [--json]",
				Summary:   "用明文 JSON 配置库【整体替换】App 的配置库（离线命令的产物进 App 的唯一通道）。先在本地校验，不通过不发请求；已连接时不会自动重载隧道，需再执行 xdial connect 应用。建议先 library export 备份",
				RPCMethod: "library_import",
				Args: []argSchema{
					{Name: "file", Required: true, Description: "XDial Library JSON 文件路径（init / sub import / import-legacy / library export 的产物）"},
				},
				Flags: []flagSchema{
					{Name: "--credentials", Type: "string", Description: "明文凭据 JSON 文件（凭据键名 → 明文，例如 sub import --credentials-out 的产物）；只发送配置库引用到的键，与宿主钥匙串现有凭据合并（同名覆盖，其余保留）"},
					{Name: "--replace", Type: "bool", Default: "false", Description: "必填确认：本命令会整体替换宿主当前配置库；缺少时报 ERR_INVALID_ARGS"},
				},
				DataFields: withFields(statusDataFields(), map[string]string{
					"counts":                  "object，替换后各类对象数量 {sources: int, lines: int, groups: int, rule_sets: int, scenarios: int}",
					"pending_runtime_changes": "bool，true 表示隧道已连接且新配置尚未生效，需要 xdial connect 重新应用",
					"credentials_updated":     "int，本次写入宿主钥匙串的凭据条数",
					"missing_credential_refs": "array of string，被引用但宿主钥匙串里没有明文的凭据键名",
					"library_file":            "string，导入的配置库文件路径",
					"credentials_file":        "string，使用的凭据文件路径（提供 --credentials 时）",
					"ignored_credential_keys": "array of string，凭据文件中未被配置库引用而被忽略的键名（提供 --credentials 时）",
					"warnings":                "array of string，CLI 给出的警告（凭据缺失、凭据键被忽略）",
				}),
				ErrorCodes: onlineErrorCodes("ERR_CONFIG_INVALID", "ERR_VALIDATION", "ERR_CREDENTIALS_INVALID", "ERR_REQUEST_TOO_LARGE"),
			},
			{
				Name:      "doctor",
				Mode:      "hybrid",
				Usage:     "doctor [--json]",
				Summary:   "运行宿主与本地环境诊断；宿主未启动、无响应、通信中断、答复无法解析或返回错误时也会返回本地诊断条目与提示（退出码 0）",
				RPCMethod: "doctor",
				DataFields: map[string]string{
					"host_running":    "bool，宿主进程是否在运行：只有控制 socket 连不上（ERR_HOST_UNAVAILABLE）才是 false",
					"host_responsive": "bool，宿主是否给出了可用的答复；host_running=true 且 host_responsive=false 表示宿主在运行但没答复：超时卡住（ERR_HOST_TIMEOUT）、连接建立后通信中断（ERR_SOCKET_WRITE / ERR_SOCKET_READ，多半正在退出或重启）、答复无法解析（ERR_PROTOCOL_INVALID）或宿主返回错误（ERR_REMOTE_ERROR）；具体错误码见 checks 里 control_socket 项的 code",
					"identity":        "string，宿主身份 release / debug。设置了 XDIAL_SOCKET 又没给 --identity 时取宿主自己报告的身份；宿主没答复或版本过旧报不出来时为 custom（此时不检查本地加密配置库文件）",
					"socket_path":     "string，检查的控制 socket 路径",
					"library_loaded":  "bool，仅在宿主报告配置库未加载时出现且为 false（此时宿主只接受 status / doctor / logs / reload / disconnect）；宿主没答复或配置库已加载时省略",
					"library_error":   "string，配置库未加载的原因；仅与 library_loaded=false 一起出现",
					"checks":          "array，诊断检查项，每项 {name: string, status: \"ok\"|\"warn\"|\"error\", detail: string, hint: string（可缺省）, code: string（可缺省）}；control_socket 项失败时 code 为对应的 CLI 错误码；宿主未通过的检查以 host.<name> 出现，其中配置库未加载是 host.library_bootstrapped（status=error，detail 以“配置库未加载：”开头）",
					"host":            "object，宿主在线时返回的诊断数据 {identity: string, app_version: string, build_number: string, app_bundle_id: string, tunnel_bundle_id: string, phase: string, has_pending_changes: bool, scenario_count: int, line_count: int, group_count: int, rule_set_count: int, control_socket_path: string, checks: [{name: string, ok: bool, detail: string}]}",
					"hints":           "array of string，建议操作提示",
				},
				// Host failures are reported inside the result (host_responsive=false), never as errors.
				ErrorCodes: []string{"ERR_INVALID_ARGS", "ERR_IO", "ERR_JSON_ENCODE"},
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
