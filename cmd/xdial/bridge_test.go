package main

import (
	"bufio"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/kafeifei/xdial/core/legacy"
	"github.com/kafeifei/xdial/core/model"
)

// fakeHost is a stand-in for the App's ControlSocketServer: one JSON line in, one JSON line out.
type fakeHost struct {
	mu       sync.Mutex
	requests []controlRequest
}

func (h *fakeHost) recorded() []controlRequest {
	h.mu.Lock()
	defer h.mu.Unlock()
	return slices.Clone(h.requests)
}

func (h *fakeHost) methods() []string {
	var out []string
	for _, req := range h.recorded() {
		out = append(out, req.Method)
	}
	return out
}

// startFakeHost listens on a temp Unix socket and points XDIAL_SOCKET at it. A handler returning
// nil never answers, which is how a hung host looks from the CLI.
func startFakeHost(t *testing.T, handler func(req controlRequest) map[string]any) *fakeHost {
	t.Helper()
	// Short temp dir so the socket path stays under the 104-byte sun_path limit on macOS.
	sockDir, err := os.MkdirTemp("", "xd-fh-*")
	if err != nil {
		t.Fatal(err)
	}
	sockPath := filepath.Join(sockDir, "control.sock")
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("listen unix failed: %v", err)
	}
	done := make(chan struct{})
	t.Cleanup(func() {
		close(done)
		_ = ln.Close()
		_ = os.RemoveAll(sockDir)
	})
	t.Setenv("XDIAL_SOCKET", sockPath)

	host := &fakeHost{}
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				line, err := bufio.NewReaderSize(c, 1<<20).ReadBytes('\n')
				if err != nil {
					return
				}
				var req controlRequest
				if err := json.Unmarshal(line, &req); err != nil {
					return
				}
				host.mu.Lock()
				host.requests = append(host.requests, req)
				host.mu.Unlock()

				resp := handler(req)
				if resp == nil {
					<-done
					return
				}
				b, _ := json.Marshal(resp)
				_, _ = c.Write(append(b, '\n'))
			}(conn)
		}
	}()
	return host
}

func okResponse(data map[string]any) map[string]any {
	return map[string]any{"ok": true, "data": data}
}

func failResponse(code, message, hint string) map[string]any {
	return map[string]any{"ok": false, "error": map[string]any{"code": code, "message": message, "hint": hint}}
}

func errorDetails(t *testing.T, env parsedEnvelope) map[string]any {
	t.Helper()
	if env.Error == nil {
		t.Fatalf("expected an error envelope, got %+v", env)
	}
	details, ok := env.Error.Details.(map[string]any)
	if !ok {
		t.Fatalf("expected error.details to be an object, got %#v", env.Error.Details)
	}
	return details
}

func schemaCommand(t *testing.T, name string) commandSchema {
	t.Helper()
	for _, cmd := range buildSchemaDoc().Commands {
		if cmd.Name == name {
			return cmd
		}
	}
	t.Fatalf("command %q missing from schema", name)
	return commandSchema{}
}

func writeJSONFile(t *testing.T, path string, value any) {
	t.Helper()
	raw, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		t.Fatal(err)
	}
}

// sealLegacyVault writes a legacy profiles.enc with one Trojan line and returns its key in hex.
func sealLegacyVault(t *testing.T, vaultPath, secret string) string {
	t.Helper()
	plain := `{"schemaVersion":3,"profiles":[{"id":"p1","name":"P","profile":{"lines":[{"id":"l1","name":"HK","type":"trojan","trojan_server":"hk.example.com","trojan_port":443,"trojan_password":"` + secret + `"}]}}],"scenarios":[{"id":"s1","name":"Main","default_line_id":"l1"}]}`
	key := make([]byte, legacy.KeySize)
	if _, err := rand.Read(key); err != nil {
		t.Fatal(err)
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatal(err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatal(err)
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(vaultPath), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(vaultPath, gcm.Seal(nonce, nonce, []byte(plain), []byte(legacy.LegacyVaultAAD)), 0o600); err != nil {
		t.Fatal(err)
	}
	return hex.EncodeToString(key)
}

// hostLibraryJSON is a library as the Swift host encodes it: sorted keys, and WireGuard `reserved`
// as a number array (Go itself would emit base64 for that field).
const hostLibraryJSON = `{"groups":[{"id":"proxy","members":["hk"],"mode":"selector","name":"Proxy"}],"lines":[{"credential_ref":"cred:hk","id":"hk","name":"HK","server":"hk.example.com","server_port":443,"type":"trojan"},{"id":"wg","name":"WG","type":"wireguard","wireguard":{"local_address":["10.66.0.2/32"],"peers":[{"allowed_ips":["10.66.0.0/16"],"public_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","reserved":[1,2,3],"server":"wg.example.com","server_port":51820}],"private_key_ref":"cred:wg"}}],"scenarios":[{"final_line_id":"proxy","id":"default","name":"默认","rules":[]}],"schema_version":1,"settings":{"active_scenario_id":"default"}}`

// B1: the App's live library can be pulled out as plaintext JSON and fed to the offline commands.
func TestLibraryExportToStdoutAndFile(t *testing.T) {
	host := startFakeHost(t, func(req controlRequest) map[string]any {
		if req.Method != "library_export" {
			return failResponse("unknown_method", "不支持的方法", "")
		}
		return okResponse(map[string]any{
			"library":                 json.RawMessage(hostLibraryJSON),
			"credential_refs":         []string{"cred:hk", "cred:wg"},
			"missing_credential_refs": []string{"cred:wg"},
		})
	})
	tmp := t.TempDir()

	// Without --output: --json carries the document in data.library.
	code, out, errOut := runCLI(t, "library", "export", "--json")
	if code != ExitOK || errOut != "" {
		t.Fatalf("library export --json failed: code=%d stdout=%s stderr=%s", code, out, errOut)
	}
	env := mustDecodeEnvelope(t, out)
	if !env.OK || env.Command != "library export" {
		t.Fatalf("unexpected envelope: %+v", env)
	}
	var exported struct {
		Written               bool            `json:"written"`
		Path                  string          `json:"path"`
		Counts                libraryCounts   `json:"counts"`
		CredentialRefs        []string        `json:"credential_refs"`
		MissingCredentialRefs []string        `json:"missing_credential_refs"`
		Library               json.RawMessage `json:"library"`
	}
	if err := json.Unmarshal(env.Data, &exported); err != nil {
		t.Fatal(err)
	}
	if exported.Written || exported.Path != "" {
		t.Fatalf("expected written=false without --output, got %+v", exported)
	}
	if exported.Counts != (libraryCounts{Lines: 2, Groups: 1, Scenarios: 1}) {
		t.Fatalf("unexpected counts: %+v", exported.Counts)
	}
	if !slices.Equal(exported.CredentialRefs, []string{"cred:hk", "cred:wg"}) || !slices.Equal(exported.MissingCredentialRefs, []string{"cred:wg"}) {
		t.Fatalf("unexpected credential refs: %+v", exported)
	}
	if lib, err := model.ParseLibrary(exported.Library); err != nil || len(lib.Lines) != 2 {
		t.Fatalf("data.library is not a usable library: lib=%+v err=%v", lib, err)
	}

	// Without --output and without --json: stdout is the bare document, the warning goes to stderr.
	code, out, errOut = runCLI(t, "library", "export")
	if code != ExitOK {
		t.Fatalf("library export failed: code=%d stderr=%s", code, errOut)
	}
	if lib, err := model.ParseLibrary([]byte(out)); err != nil || len(lib.Lines) != 2 {
		t.Fatalf("stdout must be a pure library JSON document, got err=%v out=%s", err, out)
	}
	if !strings.Contains(errOut, "cred:wg") {
		t.Fatalf("expected a missing-credential warning on stderr, got %q", errOut)
	}

	// With --output: a 0600 file, and the envelope carries path + counts instead of the document.
	outPath := filepath.Join(tmp, "exported.json")
	code, out, _ = runCLI(t, "library", "export", "--output", outPath, "--json")
	if code != ExitOK {
		t.Fatalf("library export --output failed: code=%d out=%s", code, out)
	}
	env = mustDecodeEnvelope(t, out)
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(env.Data, &fields); err != nil {
		t.Fatal(err)
	}
	if _, present := fields["library"]; present {
		t.Fatalf("data.library must be omitted when --output is given: %s", out)
	}
	if string(fields["written"]) != "true" || !strings.Contains(string(fields["path"]), "exported.json") || len(fields["counts"]) == 0 {
		t.Fatalf("expected written/path/counts in envelope, got %s", out)
	}
	info, err := os.Stat(outPath)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 export file, got info=%v err=%v", info, err)
	}
	// The export is the host's document re-indented, not a lossy re-encode.
	written, _ := os.ReadFile(outPath)
	if !strings.Contains(string(written), `"reserved": [`) {
		t.Fatalf("export should keep the host's own encoding, got:\n%s", written)
	}

	// Closing the loop: the exported file is accepted by the offline commands.
	if code, out, _ := runCLI(t, "config", "check", outPath, "--json"); code != ExitOK {
		t.Fatalf("config check on the exported library failed: code=%d out=%s", code, out)
	}
	if code, out, _ := runCLI(t, "explain", outPath, "example.com", "--json"); code != ExitOK {
		t.Fatalf("explain on the exported library failed: code=%d out=%s", code, out)
	}

	// Refuses to write plaintext over an encrypted vault, and never contacts the host for it.
	before := len(host.recorded())
	code, out, _ = runCLI(t, "library", "export", "--output", filepath.Join(tmp, "library.enc"), "--json")
	if code != ExitInvalidArg || mustDecodeEnvelope(t, out).Error.Code != "ERR_INVALID_ARGS" {
		t.Fatalf("expected ERR_INVALID_ARGS for .enc output, got code=%d out=%s", code, out)
	}
	if len(host.recorded()) != before {
		t.Fatal("a rejected --output path must not reach the host")
	}
}

// B1: an invalid file or a missing --replace never reaches the host.
func TestLibraryImportValidatesLocallyAndRequiresReplace(t *testing.T) {
	host := startFakeHost(t, func(req controlRequest) map[string]any {
		return okResponse(map[string]any{})
	})
	tmp := t.TempDir()
	libPath := filepath.Join(tmp, "lib.json")
	if code, _, errOut := runCLI(t, "init", "--output", libPath); code != ExitOK {
		t.Fatalf("init failed: %s", errOut)
	}

	code, out, _ := runCLI(t, "library", "import", libPath, "--json")
	if code != ExitInvalidArg {
		t.Fatalf("expected ExitInvalidArg without --replace, got %d out=%s", code, out)
	}
	env := mustDecodeEnvelope(t, out)
	if env.Error == nil || env.Error.Code != "ERR_INVALID_ARGS" ||
		!strings.Contains(env.Error.Message, "整体替换") || !strings.Contains(env.Error.Hint, "xdial library export") {
		t.Fatalf("missing --replace must explain the replacement and suggest a backup, got %+v", env.Error)
	}

	badPath := filepath.Join(tmp, "bad.json")
	if err := os.WriteFile(badPath, []byte(`{"schema_version": 1, "scenarios": []}`), 0o600); err != nil {
		t.Fatal(err)
	}
	code, out, _ = runCLI(t, "library", "import", badPath, "--replace", "--json")
	if code != ExitValidation {
		t.Fatalf("expected ExitValidation for an invalid library, got %d out=%s", code, out)
	}
	if env := mustDecodeEnvelope(t, out); env.Error == nil || env.Error.Code != "ERR_VALIDATION" {
		t.Fatalf("expected ERR_VALIDATION, got %+v", env.Error)
	}

	code, out, _ = runCLI(t, "library", "import", filepath.Join(tmp, "missing.json"), "--replace", "--json")
	if code != ExitRuntime || mustDecodeEnvelope(t, out).Error.Code != "ERR_IO" {
		t.Fatalf("expected ERR_IO for a missing file, got code=%d out=%s", code, out)
	}

	code, out, _ = runCLI(t, "library", "bogus", "--json")
	if code != ExitInvalidArg || mustDecodeEnvelope(t, out).Error.Code != "ERR_UNKNOWN_COMMAND" {
		t.Fatalf("expected ERR_UNKNOWN_COMMAND, got code=%d out=%s", code, out)
	}

	if got := host.methods(); len(got) != 0 {
		t.Fatalf("no request may be sent for rejected imports, host saw %v", got)
	}
}

// B1: the full offline -> App loop: init, sub import, then library import with credentials.
func TestOfflineProductsReachTheHostThroughLibraryImport(t *testing.T) {
	const secret = "loop-secret-pw-123"
	host := startFakeHost(t, func(req controlRequest) map[string]any {
		if req.Method != "library_import" {
			return failResponse("unknown_method", "不支持的方法", "")
		}
		return okResponse(map[string]any{
			"phase":                   "connected",
			"active_scenario_id":      "default",
			"has_pending_changes":     true,
			"counts":                  map[string]any{"sources": 1, "lines": 1, "groups": 0, "rule_sets": 0, "scenarios": 1},
			"pending_runtime_changes": true,
			"credentials_updated":     1,
			"missing_credential_refs": []string{},
		})
	})
	tmp := t.TempDir()
	libPath := filepath.Join(tmp, "lib.json")
	credsPath := filepath.Join(tmp, "creds.json")
	subPath := filepath.Join(tmp, "sub.txt")
	if err := os.WriteFile(subPath, []byte("trojan://"+secret+"@example.com:443#Node1\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if code, _, errOut := runCLI(t, "init", "--output", libPath); code != ExitOK {
		t.Fatalf("init failed: %s", errOut)
	}
	if code, out, _ := runCLI(t, "sub", "import", libPath, subPath, "--lines-only", "--credentials-out", credsPath, "--json"); code != ExitOK {
		t.Fatalf("sub import failed: %s", out)
	}

	// Add a key the library does not reference: it must be ignored, not pushed into the keychain.
	creds, cliErr := loadCredentialsFile(credsPath)
	if cliErr != nil || len(creds) != 1 {
		t.Fatalf("expected exactly one credential from sub import, got %v err=%v", creds, cliErr)
	}
	var usedKey string
	for key := range creds {
		usedKey = key
	}
	creds["cred:unrelated"] = "other-secret"
	writeJSONFile(t, credsPath, creds)

	code, out, errOut := runCLI(t, "library", "import", libPath, "--credentials", credsPath, "--replace", "--json")
	if code != ExitOK || errOut != "" {
		t.Fatalf("library import failed: code=%d stdout=%s stderr=%s", code, out, errOut)
	}
	if strings.Contains(out, secret) || strings.Contains(out, "other-secret") {
		t.Fatal("library import leaked a plaintext credential to stdout")
	}
	env := mustDecodeEnvelope(t, out)
	if !env.OK || env.Command != "library import" {
		t.Fatalf("unexpected envelope: %+v", env)
	}
	var imported struct {
		Phase                 string        `json:"phase"`
		Counts                libraryCounts `json:"counts"`
		PendingRuntimeChanges bool          `json:"pending_runtime_changes"`
		CredentialsUpdated    int           `json:"credentials_updated"`
		LibraryFile           string        `json:"library_file"`
		IgnoredCredentialKeys []string      `json:"ignored_credential_keys"`
		Warnings              []string      `json:"warnings"`
	}
	if err := json.Unmarshal(env.Data, &imported); err != nil {
		t.Fatal(err)
	}
	if imported.Phase != "connected" || !imported.PendingRuntimeChanges || imported.Counts.Lines != 1 ||
		imported.CredentialsUpdated != 1 || imported.LibraryFile != libPath {
		t.Fatalf("unexpected import data: %+v", imported)
	}
	if !slices.Equal(imported.IgnoredCredentialKeys, []string{"cred:unrelated"}) || len(imported.Warnings) != 1 {
		t.Fatalf("expected the unreferenced key to be reported as ignored, got %+v", imported)
	}

	reqs := host.recorded()
	if len(reqs) != 1 || reqs[0].Method != "library_import" {
		t.Fatalf("expected one library_import request, got %+v", host.methods())
	}
	params := reqs[0].Params
	if params["replace"] != true {
		t.Fatalf("library_import must carry replace=true, got %#v", params["replace"])
	}
	sentLib, _ := params["library"].(map[string]any)
	sentLines, _ := sentLib["lines"].([]any)
	if len(sentLines) != 1 {
		t.Fatalf("expected the imported line in params.library, got %#v", sentLib["lines"])
	}
	sentCreds, _ := params["credentials"].(map[string]any)
	if len(sentCreds) != 1 || sentCreds[usedKey] != secret {
		t.Fatalf("expected only the referenced credential to be sent, got keys %v", mapKeys(sentCreds))
	}

	// Human output: tells the user the running tunnel still needs `xdial connect`.
	code, out, _ = runCLI(t, "library", "import", libPath, "--replace")
	if code != ExitOK || !strings.Contains(out, "整体替换") || !strings.Contains(out, "xdial connect") {
		t.Fatalf("expected a human summary mentioning `xdial connect`, got code=%d out=%s", code, out)
	}
}

func mapKeys(m map[string]any) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	slices.Sort(out)
	return out
}

// B1: older CLI builds wrote WireGuard `reserved` as base64 while the host decodes a number array,
// so such a file must be normalized on the way in. Host validation errors come back verbatim.
func TestLibraryImportNormalizesReservedAndPassesHostErrorsThrough(t *testing.T) {
	const hostMessage = "合并后配置校验失败：线路 wg 的私钥无效"
	var reject atomic.Bool
	host := startFakeHost(t, func(req controlRequest) map[string]any {
		if reject.Load() {
			return failResponse("import_failed", hostMessage, "请根据错误信息修正后重试")
		}
		return okResponse(map[string]any{"phase": "disconnected", "active_scenario_id": "default", "pending_runtime_changes": false})
	})
	tmp := t.TempDir()
	libPath := filepath.Join(tmp, "wg.json")
	writeJSONFile(t, libPath, &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{{
			ID:   "wg",
			Name: "WG",
			Type: model.LineTypeWireGuard,
			WireGuard: &model.WireGuardOptions{
				LocalAddress:  []string{"10.66.0.2/32"},
				PrivateKeyRef: "cred:wg",
				Peers: []model.WireGuardPeer{{
					Server:     "wg.example.com",
					ServerPort: 51820,
					PublicKey:  "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
					AllowedIPs: []string{"10.66.0.0/16"},
					Reserved:   []uint8{1, 2, 3},
				}},
			},
		}},
		Scenarios: []model.Scenario{{ID: "default", Name: "默认", FinalLineID: "wg"}},
		Settings:  model.Settings{ActiveScenarioID: "default"},
	})
	// Current builds already write a number array; files produced by older CLI builds carry Go's
	// default base64 string, so rewrite the fixture into that legacy form to exercise the conversion.
	onDisk, _ := os.ReadFile(libPath)
	var legacyTree map[string]any
	if err := json.Unmarshal(onDisk, &legacyTree); err != nil {
		t.Fatalf("decode fixture: %v", err)
	}
	legacyPeer := legacyTree["lines"].([]any)[0].(map[string]any)["wireguard"].(map[string]any)["peers"].([]any)[0].(map[string]any)
	if _, isArray := legacyPeer["reserved"].([]any); !isArray {
		t.Fatalf("precondition: Go must now encode reserved as a number array, got:\n%s", onDisk)
	}
	legacyPeer["reserved"] = "AQID"
	legacyBytes, _ := json.MarshalIndent(legacyTree, "", "  ")
	if err := os.WriteFile(libPath, legacyBytes, 0o600); err != nil {
		t.Fatalf("rewrite fixture: %v", err)
	}

	code, out, _ := runCLI(t, "library", "import", libPath, "--replace")
	if code != ExitOK || !strings.Contains(out, "下次") {
		t.Fatalf("library import failed or lacks the disconnected hint: code=%d out=%s", code, out)
	}
	reqs := host.recorded()
	if len(reqs) != 1 {
		t.Fatalf("expected one request, got %d", len(reqs))
	}
	encoded, _ := json.Marshal(reqs[0].Params["library"])
	if !strings.Contains(string(encoded), `"reserved":[1,2,3]`) {
		t.Fatalf("reserved must reach the host as a number array, got %s", encoded)
	}
	if _, hasCreds := reqs[0].Params["credentials"]; hasCreds {
		t.Fatal("params.credentials must be absent when --credentials is not given")
	}

	reject.Store(true)
	code, out, _ = runCLI(t, "library", "import", libPath, "--replace", "--json")
	if code != ExitRuntime {
		t.Fatalf("expected ExitRuntime when the host rejects the library, got %d out=%s", code, out)
	}
	env := mustDecodeEnvelope(t, out)
	if env.Error.Code != "ERR_REMOTE_ERROR" || env.Error.Message != hostMessage || errorDetails(t, env)["remote_code"] != "import_failed" {
		t.Fatalf("host validation text must come back verbatim, got %+v", env.Error)
	}
}

// B1: `xdial reload` drives the host's existing reload method.
func TestReloadCommandCallsHostReload(t *testing.T) {
	host := startFakeHost(t, func(req controlRequest) map[string]any {
		return okResponse(map[string]any{"phase": "disconnected", "active_scenario_id": "default"})
	})
	code, out, errOut := runCLI(t, "reload", "--json")
	if code != ExitOK || errOut != "" {
		t.Fatalf("reload failed: code=%d out=%s stderr=%s", code, out, errOut)
	}
	if env := mustDecodeEnvelope(t, out); !env.OK || env.Command != "reload" {
		t.Fatalf("unexpected envelope: %+v", env)
	}
	if got := host.methods(); !slices.Equal(got, []string{"reload"}) {
		t.Fatalf("expected a single reload RPC, got %v", got)
	}
	if code, _, _ := runCLI(t, "reload", "extra", "--json"); code != ExitInvalidArg {
		t.Fatalf("expected ExitInvalidArg for extra args, got %d", code)
	}
}

// B2: whatever lowercase code the host uses, the CLI reports the declared ERR_REMOTE_ERROR.
func TestRemoteErrorsAreWrappedAsRemoteError(t *testing.T) {
	startFakeHost(t, func(req controlRequest) map[string]any {
		switch req.Method {
		case "select":
			return failResponse("select_failed", "目标节点 hk-9 不在线路组「Proxy」的有效启用成员中", "请确认隧道已连接且目标成员存在于该线路组")
		case "switch":
			return failResponse("scenario_not_found", "找不到场景 missing", "可通过 status 或配置库查看可用场景")
		case "urltest":
			return failResponse("no_urltest_group", "没有可测速的线路组", "")
		default:
			return failResponse("unknown_method", "不支持的方法："+req.Method, "支持的方法：status")
		}
	})

	for _, tc := range []struct {
		args       []string
		remoteCode string
		message    string
		hintPart   string
	}{
		{[]string{"select", "proxy", "hk-9", "--json"}, "select_failed", "目标节点 hk-9 不在线路组「Proxy」的有效启用成员中", "请确认隧道已连接"},
		{[]string{"switch", "missing", "--json"}, "scenario_not_found", "找不到场景 missing", "status"},
		{[]string{"urltest", "--json"}, "no_urltest_group", "没有可测速的线路组", ""},
		// A host too old to know the method: say so instead of echoing its method list.
		{[]string{"library", "export", "--json"}, "unknown_method", "不支持的方法：library_export", "更新应用"},
	} {
		code, out, errOut := runCLI(t, tc.args...)
		if code != ExitRuntime || errOut != "" {
			t.Fatalf("args=%v: expected ExitRuntime, got %d stdout=%s stderr=%s", tc.args, code, out, errOut)
		}
		env := mustDecodeEnvelope(t, out)
		if env.OK || env.Error == nil || env.Error.Code != "ERR_REMOTE_ERROR" {
			t.Fatalf("args=%v: expected error.code ERR_REMOTE_ERROR, got %+v", tc.args, env.Error)
		}
		if env.Error.Message != tc.message || !strings.Contains(env.Error.Hint, tc.hintPart) {
			t.Fatalf("args=%v: message/hint must pass through, got %+v", tc.args, env.Error)
		}
		if got := errorDetails(t, env)["remote_code"]; got != tc.remoteCode {
			t.Fatalf("args=%v: expected details.remote_code=%q, got %#v", tc.args, tc.remoteCode, got)
		}
	}

	// Every command that talks to the host declares the codes it can actually return.
	for _, cmd := range buildSchemaDoc().Commands {
		if cmd.Mode == "offline" {
			continue
		}
		// doctor reports host failures inside its result (host_responsive=false) and never fails on them.
		if cmd.Name != "doctor" && !slices.Contains(cmd.ErrorCodes, "ERR_REMOTE_ERROR") {
			t.Errorf("command %q does not declare ERR_REMOTE_ERROR", cmd.Name)
		}
		if cmd.Mode == "online" && !slices.Contains(cmd.ErrorCodes, "ERR_HOST_TIMEOUT") {
			t.Errorf("command %q does not declare ERR_HOST_TIMEOUT", cmd.Name)
		}
	}
	if doc := buildSchemaDoc(); !strings.Contains(doc.ControlProtocol.RemoteErrorMapping, "details.remote_code") {
		t.Errorf("schema must document the remote_code mapping, got %q", doc.ControlProtocol.RemoteErrorMapping)
	}
}

// B3: schema documents what each online command returns, with the host's real field names.
func TestSchemaOnlineCommandsDeclareDataFields(t *testing.T) {
	for _, cmd := range buildSchemaDoc().Commands {
		if cmd.Mode != "offline" && len(cmd.DataFields) == 0 {
			t.Errorf("online command %q is missing DataFields", cmd.Name)
		}
	}
	for name, wantFields := range map[string][]string{
		"select":         {"group_id", "outbound_id"},
		"urltest":        {"tested_groups"},
		"logs":           {"count", "entries"},
		"library export": {"written", "path", "counts", "credential_refs", "missing_credential_refs", "library"},
		"library import": {"counts", "pending_runtime_changes", "credentials_updated", "phase", "library_groups"},
		"doctor":         {"host_running", "host_responsive", "checks", "host"},
	} {
		cmd := schemaCommand(t, name)
		for _, field := range wantFields {
			if _, ok := cmd.DataFields[field]; !ok {
				t.Errorf("command %q is missing data field %q", name, field)
			}
		}
	}
	// status, connect, disconnect, switch and reload all return the status payload.
	for _, name := range []string{"status", "connect", "disconnect", "switch", "reload"} {
		cmd := schemaCommand(t, name)
		for field := range statusDataFields() {
			if _, ok := cmd.DataFields[field]; !ok {
				t.Errorf("command %q is missing status field %q", name, field)
			}
		}
	}

	logs := schemaCommand(t, "logs")
	for _, phrase := range []string{"最多返回 500 条", "最近一次连接会话的运行日志", "隧道从未连上（例如连接失败）时为空"} {
		if !strings.Contains(logs.Summary, phrase) {
			t.Errorf("logs summary must state %q, got %q", phrase, logs.Summary)
		}
	}
	if sel := schemaCommand(t, "select"); !strings.Contains(sel.Summary, "未连接时只写入配置，下次连接生效") {
		t.Errorf("select summary must state the disconnected behaviour, got %q", sel.Summary)
	}

	// B10 / B11: the two fields that only make sense once their difference is spelled out.
	fields := statusDataFields()
	if !strings.Contains(fields["library_groups"], "未连接时也有") || !strings.Contains(fields["groups"], "未连接时为空数组") {
		t.Errorf("status must explain groups (runtime) vs library_groups (saved): %q / %q", fields["groups"], fields["library_groups"])
	}
	if !strings.Contains(fields["active_scenario_id"], "选中") || !strings.Contains(fields["applied_scenario_id"], "已生效") ||
		!strings.Contains(fields["applied_scenario_id"], "null") {
		t.Errorf("status must explain selected vs applied scenario: %q / %q", fields["active_scenario_id"], fields["applied_scenario_id"])
	}
}

// B3 / B10 / B11: the schema is only useful while it matches what the Swift host really emits, so
// compare it against the host source. Skipped when the Apple sources are not checked out.
func TestSchemaMatchesHostControlServerSource(t *testing.T) {
	src, err := os.ReadFile(filepath.Join("..", "..", "apple", "macos", "Sources", "ControlSocketServer.swift"))
	if err != nil {
		t.Skipf("host source not available: %v", err)
	}
	text := string(src)

	// 1. Top-level keys of the status payload (12-space indent inside the final `.object([`).
	start := strings.Index(text, "private func buildStatusPayload()")
	end := strings.Index(text, "private func buildDoctorPayload()")
	if start < 0 || end < start {
		t.Fatal("could not locate buildStatusPayload in the host source")
	}
	body := text[start:end]
	payloadStart := strings.LastIndex(body, "return .object([")
	if payloadStart < 0 {
		t.Fatal("could not locate the status payload literal in the host source")
	}
	var hostKeys []string
	for _, m := range regexp.MustCompile(`(?m)^ {12}"([a-z0-9_]+)":`).FindAllStringSubmatch(body[payloadStart:], -1) {
		hostKeys = append(hostKeys, m[1])
	}
	slices.Sort(hostKeys)
	var schemaKeys []string
	for key := range statusDataFields() {
		schemaKeys = append(schemaKeys, key)
	}
	slices.Sort(schemaKeys)
	if !slices.Equal(hostKeys, schemaKeys) {
		t.Errorf("status fields differ between host and schema\n host:   %v\n schema: %v", hostKeys, schemaKeys)
	}

	// 2. RPC methods the host dispatches vs. the ones the schema lists and the commands use.
	var hostMethods []string
	for _, m := range regexp.MustCompile(`(?m)^ {8}case "([a-z_]+)":`).FindAllStringSubmatch(text, -1) {
		hostMethods = append(hostMethods, m[1])
	}
	slices.Sort(hostMethods)
	doc := buildSchemaDoc()
	schemaMethods := slices.Clone(doc.ControlProtocol.Methods)
	slices.Sort(schemaMethods)
	if !slices.Equal(hostMethods, schemaMethods) {
		t.Errorf("RPC methods differ between host and schema\n host:   %v\n schema: %v", hostMethods, schemaMethods)
	}
	for _, cmd := range doc.Commands {
		if cmd.RPCMethod != "" && !slices.Contains(hostMethods, cmd.RPCMethod) {
			t.Errorf("command %q uses RPC method %q that the host does not implement", cmd.Name, cmd.RPCMethod)
		}
	}
	for _, method := range hostMethods {
		if !strings.Contains(text, "支持的方法：") || !regexp.MustCompile(`支持的方法：[^"]*\b`+method+`\b`).MatchString(text) {
			t.Errorf("host unknown_method hint does not list %q", method)
		}
	}

	// 3. Limits mirrored on both sides.
	if !strings.Contains(text, "semaphore.wait(timeout: .now() + 30)") {
		t.Error("host processing timeout is no longer 30s; update hostProcessingTimeout and the CLI deadlines")
	}
	if !strings.Contains(text, fmt.Sprintf("maxRequestBytes = %d * 1024 * 1024", maxControlReqBytes>>20)) {
		t.Errorf("host maxRequestBytes no longer matches maxControlReqBytes (%d MiB)", maxControlReqBytes>>20)
	}
}

// B4: a host that accepts the connection but never answers is "running but stuck", not "not running".
func TestHostTimeoutIsNotReportedAsHostUnavailable(t *testing.T) {
	if controlTimeout <= hostProcessingTimeout {
		t.Fatalf("the CLI deadline (%s) must exceed the host's %s processing timeout", controlTimeout, hostProcessingTimeout)
	}

	origTimeout := controlTimeout
	controlTimeout = 200 * time.Millisecond
	t.Cleanup(func() { controlTimeout = origTimeout })

	var hung atomic.Bool
	hung.Store(true)
	startFakeHost(t, func(req controlRequest) map[string]any {
		if hung.Load() {
			return nil // accept the request, never answer
		}
		// The host's own watchdog answering for a stuck main thread.
		return failResponse("request_timeout", "宿主处理控制请求超时（30s）", "请检查宿主应用主线程或网络扩展状态")
	})

	for _, args := range [][]string{{"status", "--json"}, {"connect", "--json"}} {
		code, out, _ := runCLI(t, args...)
		if code != ExitRuntime {
			t.Fatalf("args=%v: a timeout must not use the host-unavailable exit code, got %d out=%s", args, code, out)
		}
		env := mustDecodeEnvelope(t, out)
		if env.Error == nil || env.Error.Code != "ERR_HOST_TIMEOUT" {
			t.Fatalf("args=%v: expected ERR_HOST_TIMEOUT, got %+v", args, env.Error)
		}
		if !strings.Contains(env.Error.Message, "宿主在 0.2 秒内没有响应（宿主在运行但可能卡住）") {
			t.Fatalf("args=%v: unexpected timeout message %q", args, env.Error.Message)
		}
	}

	// doctor still succeeds, and says the host is running but unresponsive.
	code, out, _ := runCLI(t, "doctor", "--json")
	if code != ExitOK {
		t.Fatalf("doctor should still report when the host hangs, got %d out=%s", code, out)
	}
	var report doctorReport
	if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &report); err != nil {
		t.Fatal(err)
	}
	if !report.HostRunning || report.HostResponsive {
		t.Fatalf("expected host_running=true, host_responsive=false, got %+v", report)
	}
	if len(report.Checks) == 0 || report.Checks[0].Name != "control_socket" || report.Checks[0].Status != "error" ||
		!strings.Contains(report.Checks[0].Detail, "没有响应") {
		t.Fatalf("expected a control_socket error check, got %+v", report.Checks)
	}
	if _, human, _ := runCLI(t, "doctor"); !strings.Contains(human, "在运行但无响应") || strings.Contains(human, "宿主未运行") {
		t.Fatalf("doctor must not call a hung host 'not running', got:\n%s", human)
	}

	// The host's own 30s watchdog reply is the same situation and gets the same code.
	hung.Store(false)
	code, out, _ = runCLI(t, "status", "--json")
	env := mustDecodeEnvelope(t, out)
	if code != ExitRuntime || env.Error == nil || env.Error.Code != "ERR_HOST_TIMEOUT" ||
		!strings.Contains(env.Error.Message, "宿主在 30 秒内没有响应") || errorDetails(t, env)["remote_code"] != "request_timeout" {
		t.Fatalf("host request_timeout must map to ERR_HOST_TIMEOUT, got code=%d err=%+v", code, env.Error)
	}
	code, out, _ = runCLI(t, "doctor", "--json")
	if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &report); err != nil || code != ExitOK {
		t.Fatalf("doctor failed: code=%d err=%v", code, err)
	}
	if !report.HostRunning || report.HostResponsive {
		t.Fatalf("expected running-but-unresponsive after a host watchdog timeout, got %+v", report)
	}

	// And a host that is simply not there stays ERR_HOST_UNAVAILABLE / exit 4.
	t.Setenv("XDIAL_SOCKET", filepath.Join(t.TempDir(), "absent.sock"))
	code, out, _ = runCLI(t, "status", "--json")
	if code != ExitHostUnavail || mustDecodeEnvelope(t, out).Error.Code != "ERR_HOST_UNAVAILABLE" {
		t.Fatalf("a missing host must stay ERR_HOST_UNAVAILABLE, got code=%d out=%s", code, out)
	}
	code, out, _ = runCLI(t, "doctor", "--json")
	if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &report); err != nil || code != ExitOK {
		t.Fatalf("doctor failed: code=%d err=%v", code, err)
	}
	if report.HostRunning || report.HostResponsive {
		t.Fatalf("expected host_running=false for a missing host, got %+v", report)
	}
}

// B5: with no output target at all, import-legacy is a preview and must say so.
func TestImportLegacyWithoutOutputsIsPreviewOnly(t *testing.T) {
	tmp := t.TempDir()
	vaultPath := filepath.Join(tmp, "profiles.enc")
	keyHex := sealLegacyVault(t, vaultPath, "legacy-pw")

	code, out, _ := runCLI(t, "import-legacy", "--vault", vaultPath, "--key-hex", keyHex)
	if code != ExitOK {
		t.Fatalf("import-legacy failed: code=%d out=%s", code, out)
	}
	if strings.Contains(out, "迁移完成") || !strings.Contains(out, "仅预览，未写入任何文件") || !strings.Contains(out, "--output") {
		t.Fatalf("a run without outputs must be reported as a preview with a --output hint, got:\n%s", out)
	}

	var data struct {
		DryRun  bool `json:"dry_run"`
		Written bool `json:"written"`
	}
	code, out, _ = runCLI(t, "import-legacy", "--vault", vaultPath, "--key-hex", keyHex, "--json")
	if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &data); err != nil || code != ExitOK {
		t.Fatalf("import-legacy --json failed: code=%d err=%v", code, err)
	}
	if data.Written || data.DryRun {
		t.Fatalf("expected written=false, dry_run=false, got %+v", data)
	}

	outLib := filepath.Join(tmp, "migrated.json")
	code, out, _ = runCLI(t, "import-legacy", "--vault", vaultPath, "--key-hex", keyHex, "--output", outLib, "--dry-run", "--json")
	if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &data); err != nil || code != ExitOK || data.Written {
		t.Fatalf("--dry-run must report written=false, got code=%d data=%+v err=%v", code, data, err)
	}

	code, out, _ = runCLI(t, "import-legacy", "--vault", vaultPath, "--key-hex", keyHex, "--output", outLib, "--json")
	if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &data); err != nil || code != ExitOK || !data.Written {
		t.Fatalf("a real write must report written=true, got code=%d data=%+v err=%v", code, data, err)
	}
	code, out, _ = runCLI(t, "import-legacy", "--vault", vaultPath, "--key-hex", keyHex, "--output", outLib)
	if code != ExitOK || !strings.Contains(out, "迁移完成") || !strings.Contains(out, "xdial library import "+outLib+" --replace") {
		t.Fatalf("a real write must say 迁移完成 and point at library import, got:\n%s", out)
	}
}

// B6: parsed secrets that are not saved anywhere must be called out, and credential_refs must be
// about this source only.
func TestSubImportWarnsWhenCredentialsAreNotSaved(t *testing.T) {
	tmp := t.TempDir()
	libPath := filepath.Join(tmp, "lib.json")
	if code, _, errOut := runCLI(t, "init", "--output", libPath); code != ExitOK {
		t.Fatalf("init failed: %s", errOut)
	}
	subA := filepath.Join(tmp, "a.txt")
	subB := filepath.Join(tmp, "b.txt")
	if err := os.WriteFile(subA, []byte("trojan://secret-a@a.example.com:443#NodeA\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(subB, []byte("trojan://secret-b@b.example.com:443#NodeB\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	type importData struct {
		CredentialRefs         []string `json:"credential_refs"`
		CredentialsSaved       bool     `json:"credentials_saved"`
		UnsavedCredentialCount int      `json:"unsaved_credential_count"`
		Warnings               []string `json:"warnings"`
	}
	decode := func(out string) importData {
		t.Helper()
		var data importData
		if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &data); err != nil {
			t.Fatal(err)
		}
		return data
	}

	// No --credentials-out: the secret is dropped, so say so in both output modes.
	code, out, errOut := runCLI(t, "sub", "import", libPath, subA, "--id", "src-a", "--lines-only", "--json")
	if code != ExitOK || errOut != "" {
		t.Fatalf("sub import failed: code=%d out=%s stderr=%s", code, out, errOut)
	}
	data := decode(out)
	if data.CredentialsSaved || data.UnsavedCredentialCount != 1 || len(data.CredentialRefs) != 1 {
		t.Fatalf("expected one unsaved credential, got %+v", data)
	}
	if !slices.ContainsFunc(data.Warnings, func(w string) bool {
		return strings.Contains(w, "1 条凭据未保存") && strings.Contains(w, "--credentials-out")
	}) {
		t.Fatalf("expected an unsaved-credentials warning in data.warnings, got %v", data.Warnings)
	}
	if strings.Contains(out, "secret-a") {
		t.Fatal("sub import leaked a plaintext credential")
	}

	code, out, errOut = runCLI(t, "sub", "import", libPath, subA, "--id", "src-a")
	if code != ExitOK {
		t.Fatalf("sub import (human) failed: code=%d stderr=%s", code, errOut)
	}
	if !strings.Contains(errOut, "警告") || !strings.Contains(errOut, "1 条凭据未保存") || !strings.Contains(errOut, "--credentials-out") {
		t.Fatalf("expected a prominent unsaved-credentials warning on stderr, got %q", errOut)
	}
	if !strings.Contains(out, "xdial library import "+libPath+" --replace") {
		t.Fatalf("expected the next-step hint on stdout, got:\n%s", out)
	}

	// With --credentials-out everything is saved; credential_refs lists only this source's key
	// even though the credentials file accumulates keys from both sources.
	credsPath := filepath.Join(tmp, "creds.json")
	code, out, errOut = runCLI(t, "sub", "import", libPath, subA, "--id", "src-a", "--credentials-out", credsPath, "--json")
	if code != ExitOK || errOut != "" {
		t.Fatalf("sub import with --credentials-out failed: code=%d out=%s", code, out)
	}
	first := decode(out)
	if !first.CredentialsSaved || first.UnsavedCredentialCount != 0 {
		t.Fatalf("expected credentials_saved=true, got %+v", first)
	}
	code, out, _ = runCLI(t, "sub", "import", libPath, subB, "--id", "src-b", "--lines-only", "--credentials-out", credsPath, "--json")
	if code != ExitOK {
		t.Fatalf("second sub import failed: code=%d out=%s", code, out)
	}
	second := decode(out)
	fileCreds, cliErr := loadCredentialsFile(credsPath)
	if cliErr != nil || len(fileCreds) != 2 {
		t.Fatalf("expected two keys in the credentials file, got %v err=%v", fileCreds, cliErr)
	}
	if len(second.CredentialRefs) != 1 || slices.Equal(second.CredentialRefs, first.CredentialRefs) {
		t.Fatalf("credential_refs must list only this source's key, got first=%v second=%v", first.CredentialRefs, second.CredentialRefs)
	}
	if fileCreds[second.CredentialRefs[0]] != "secret-b" {
		t.Fatalf("credential_refs %v does not point at this source's secret", second.CredentialRefs)
	}
	code, out, _ = runCLI(t, "sub", "import", libPath, subB, "--id", "src-b", "--credentials-out", credsPath)
	if code != ExitOK || !strings.Contains(out, "xdial library import "+libPath+" --credentials "+credsPath+" --replace") {
		t.Fatalf("expected the next-step hint to include --credentials, got:\n%s", out)
	}

	// The documentation must match: the file holds plaintext, it is not redacted.
	cmd := schemaCommand(t, "sub import")
	if strings.Contains(cmd.Summary, "脱敏") || !strings.Contains(cmd.Summary, "明文") {
		t.Errorf("sub import summary still misdescribes --credentials-out: %q", cmd.Summary)
	}
	for _, flag := range cmd.Flags {
		if flag.Name == "--credentials-out" && (!strings.Contains(flag.Description, "明文") || !strings.Contains(flag.Description, "0600")) {
			t.Errorf("--credentials-out description must say plaintext + 0600, got %q", flag.Description)
		}
	}
}

// fakeSecurity installs a stand-in for /usr/bin/security. findMode: "notfound" (exit 44),
// "denied" (another failure), or "found" (prints stored as the password). It returns a reader for
// whatever `security -i` was asked to write, or nil if nothing was written.
func fakeSecurity(t *testing.T, findMode string, stored []byte) func() model.Credentials {
	t.Helper()
	if runtime.GOOS != "darwin" {
		t.Skip("keychain sync is macOS only")
	}
	dir := t.TempDir()
	writtenPath := filepath.Join(dir, "written.txt")
	script := "#!/bin/sh\n" +
		"if [ \"$1\" = \"find-generic-password\" ]; then\n" +
		"  case \"" + findMode + "\" in\n" +
		"    notfound) echo 'security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain.' >&2; exit 44;;\n" +
		"    denied) echo 'security: SecKeychainSearchCopyNext: User interaction is not allowed.' >&2; exit 36;;\n" +
		"    found) printf 'keychain: \"login.keychain-db\"\\npassword: 0x%s  \"...\"\\n' '" + strings.ToUpper(hex.EncodeToString(stored)) + "' >&2; exit 0;;\n" +
		"  esac\n" +
		"fi\n" +
		"if [ \"$1\" = \"-i\" ]; then cat > '" + writtenPath + "'; exit 0; fi\n" +
		"exit 1\n"
	scriptPath := filepath.Join(dir, "security")
	if err := os.WriteFile(scriptPath, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	orig := securityBinaryPath
	securityBinaryPath = scriptPath
	t.Cleanup(func() { securityBinaryPath = orig })

	return func() model.Credentials {
		t.Helper()
		raw, err := os.ReadFile(writtenPath)
		if os.IsNotExist(err) {
			return nil
		}
		if err != nil {
			t.Fatal(err)
		}
		_, hexSecret, ok := strings.Cut(strings.TrimSpace(string(raw)), " -X ")
		if !ok || !strings.HasPrefix(string(raw), "add-generic-password -U ") {
			t.Fatalf("unexpected security -i input: %q", raw)
		}
		decoded, err := hex.DecodeString(hexSecret)
		if err != nil {
			t.Fatal(err)
		}
		var creds model.Credentials
		if err := json.Unmarshal(decoded, &creds); err != nil {
			t.Fatal(err)
		}
		return creds
	}
}

// B7: only a definite "item not found" may be treated as an empty keychain.
func TestKeychainSyncNeverOverwritesWhatItCouldNotRead(t *testing.T) {
	incoming := model.Credentials{"cred:new": "new-secret", "cred:empty": ""}

	t.Run("item not found starts from empty", func(t *testing.T) {
		written := fakeSecurity(t, "notfound", nil)
		if cliErr := syncCredentialsToKeychain("svc", "acct", incoming); cliErr != nil {
			t.Fatalf("a missing item is normal, got %+v", cliErr)
		}
		if got := written(); len(got) != 1 || got["cred:new"] != "new-secret" {
			t.Fatalf("expected only the incoming credential to be written, got %v", got)
		}
	})

	t.Run("existing credentials are merged and kept", func(t *testing.T) {
		written := fakeSecurity(t, "found", []byte(`{"cred:old":"old-secret","cred:new":"stale"}`))
		if cliErr := syncCredentialsToKeychain("svc", "acct", incoming); cliErr != nil {
			t.Fatalf("sync failed: %+v", cliErr)
		}
		got := written()
		if len(got) != 2 || got["cred:old"] != "old-secret" || got["cred:new"] != "new-secret" {
			t.Fatalf("expected the user's existing credential to survive the merge, got %v", got)
		}
	})

	t.Run("read failure aborts without writing", func(t *testing.T) {
		written := fakeSecurity(t, "denied", nil)
		cliErr := syncCredentialsToKeychain("svc", "acct", incoming)
		if cliErr == nil || cliErr.Code != "ERR_KEYCHAIN_SYNC" || !strings.Contains(cliErr.Message, "已中止") {
			t.Fatalf("a read failure must abort with ERR_KEYCHAIN_SYNC, got %+v", cliErr)
		}
		if strings.Contains(cliErr.Message, "new-secret") {
			t.Fatal("the error must not echo secrets")
		}
		if got := written(); got != nil {
			t.Fatalf("nothing may be written after a read failure, got %v", got)
		}
	})

	t.Run("unparseable existing item aborts without writing", func(t *testing.T) {
		written := fakeSecurity(t, "found", []byte(`not-json-at-all`))
		cliErr := syncCredentialsToKeychain("svc", "acct", incoming)
		if cliErr == nil || cliErr.Code != "ERR_KEYCHAIN_SYNC" || !strings.Contains(cliErr.Message, "无法解析") {
			t.Fatalf("an unparseable item must abort with ERR_KEYCHAIN_SYNC, got %+v", cliErr)
		}
		if got := written(); got != nil {
			t.Fatalf("nothing may be written over an unparseable item, got %v", got)
		}
	})
}

// B7: after a keychain sync a running host is told to reload, so its next save does not write the
// old in-memory credentials back; a host that is not running is not an error.
func TestImportLegacySyncKeychainReloadsRunningHost(t *testing.T) {
	tmp := t.TempDir()
	vaultPath := filepath.Join(tmp, "profiles.enc")
	keyHex := sealLegacyVault(t, vaultPath, "pw-sync")
	written := fakeSecurity(t, "found", []byte(`{"cred:keep":"keep-me"}`))

	type syncData struct {
		Written          bool   `json:"written"`
		SyncedKeychain   string `json:"synced_keychain"`
		HostReload       string `json:"host_reload"`
		HostReloadDetail string `json:"host_reload_detail"`
	}
	run := func(args ...string) (syncData, string) {
		t.Helper()
		// --identity is explicit: the tests reach the host through XDIAL_SOCKET, which does not say
		// which install is behind it (TestSyncKeychainNeverGuessesTheIdentityBehindACustomSocket).
		code, out, _ := runCLI(t, append([]string{"--identity", "release", "import-legacy", "--vault", vaultPath, "--key-hex", keyHex, "--sync-keychain"}, args...)...)
		if code != ExitOK {
			t.Fatalf("import-legacy --sync-keychain failed: code=%d out=%s", code, out)
		}
		if strings.Contains(out, "pw-sync") || strings.Contains(out, "keep-me") {
			t.Fatal("import-legacy leaked a secret")
		}
		var data syncData
		if slices.Contains(args, "--json") {
			if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &data); err != nil {
				t.Fatal(err)
			}
		}
		return data, out
	}

	// No host running (TestMain points the socket nowhere): still a success.
	data, _ := run("--json")
	if !data.Written || data.SyncedKeychain == "" || data.HostReload != hostReloadNotRunning {
		t.Fatalf("expected a successful sync with host_reload=%q, got %+v", hostReloadNotRunning, data)
	}
	if got := written(); len(got) != 2 || got["cred:keep"] != "keep-me" {
		t.Fatalf("existing keychain credentials must survive the sync, got keys %v", sortedCredentialKeys(got))
	}
	if _, human := run(); !strings.Contains(human, "宿主未运行") || !strings.Contains(human, "只同步凭据") {
		t.Fatalf("human output must explain the reload outcome and the credentials-only scope, got:\n%s", human)
	}

	// Host running: it is asked which install it is (--identity is explicit and XDIAL_SOCKET does not
	// say), then gets a reload request.
	var failReload atomic.Bool
	host := startFakeHost(t, func(req controlRequest) map[string]any {
		if req.Method == "doctor" {
			return okResponse(map[string]any{"identity": "release", "phase": "connected"})
		}
		if failReload.Load() {
			return failResponse("reload_failed", "配置库文件已损坏", "请检查配置库文件与钥匙串权限状态")
		}
		return okResponse(map[string]any{"phase": "connected", "active_scenario_id": "default"})
	})
	data, _ = run("--json")
	if data.HostReload != hostReloadDone {
		t.Fatalf("expected host_reload=%q with a running host, got %+v", hostReloadDone, data)
	}
	if got := host.methods(); !slices.Equal(got, []string{"doctor", "reload"}) {
		t.Fatalf("expected an identity check and exactly one reload RPC, got %v", got)
	}
	if _, human := run(); !strings.Contains(human, "已通知运行中的宿主重新加载凭据") {
		t.Fatalf("human output must confirm the reload, got:\n%s", human)
	}

	// A reload that fails is reported but does not fail the command: the keychain write already happened.
	failReload.Store(true)
	data, _ = run("--json")
	if data.HostReload != hostReloadFailed || !strings.Contains(data.HostReloadDetail, "配置库文件已损坏") {
		t.Fatalf("expected host_reload=%q with the host's reason, got %+v", hostReloadFailed, data)
	}
	if _, human := run(); !strings.Contains(human, "xdial reload") {
		t.Fatalf("human output must tell the user to run `xdial reload`, got:\n%s", human)
	}

	// Without --sync-keychain nothing is reloaded and the fields stay absent.
	before := len(host.recorded())
	code, out, _ := runCLI(t, "import-legacy", "--vault", vaultPath, "--key-hex", keyHex, "--json")
	if code != ExitOK || strings.Contains(out, "host_reload") || len(host.recorded()) != before {
		t.Fatalf("no reload may happen without --sync-keychain: code=%d out=%s", code, out)
	}

	cmd := schemaCommand(t, "import-legacy")
	for _, flag := range cmd.Flags {
		if flag.Name == "--sync-keychain" && (!strings.Contains(flag.Description, "只同步凭据") || !strings.Contains(flag.Description, "xdial library import")) {
			t.Errorf("--sync-keychain help must say it only syncs credentials, got %q", flag.Description)
		}
	}
}

// B8: with XDIAL_HOME set, the App reads <XDIAL_HOME>/configuration/profiles.enc, and so must the CLI.
func TestLegacyVaultPathFollowsXDIALHome(t *testing.T) {
	fakeHome := t.TempDir()
	t.Setenv("HOME", fakeHome)
	t.Setenv("XDIAL_HOME", "")
	defaultPath := filepath.Join(fakeHome, ".xdial", "configuration", "profiles.enc")
	if got := resolveLegacyVaultPath(fakeHome); got != defaultPath {
		t.Fatalf("expected the default legacy path %q, got %q", defaultPath, got)
	}

	customHome := t.TempDir()
	t.Setenv("XDIAL_HOME", customHome)
	customPath := filepath.Join(customHome, "configuration", "profiles.enc")
	if got := resolveLegacyVaultPath(fakeHome); got != customPath {
		t.Fatalf("expected the legacy path to follow XDIAL_HOME (%q), got %q", customPath, got)
	}

	// A vault only at the default location must NOT be picked up once XDIAL_HOME is set.
	sealLegacyVault(t, defaultPath, "wrong-place")
	for _, chk := range collectLocalDoctorChecks("release") {
		if chk.Name == "legacy_vault" {
			t.Fatalf("doctor found a legacy vault outside XDIAL_HOME: %+v", chk)
		}
	}

	keyHex := sealLegacyVault(t, customPath, "right-place")
	found := false
	for _, chk := range collectLocalDoctorChecks("release") {
		if chk.Name == "legacy_vault" {
			found = true
			if !strings.Contains(chk.Detail, customPath) {
				t.Fatalf("doctor must report the vault under XDIAL_HOME, got %+v", chk)
			}
		}
	}
	if !found {
		t.Fatal("doctor did not find the legacy vault under XDIAL_HOME")
	}

	// import-legacy without --vault reads the same file.
	code, out, _ := runCLI(t, "import-legacy", "--key-hex", keyHex, "--dry-run", "--json")
	if code != ExitOK {
		t.Fatalf("import-legacy without --vault failed: code=%d out=%s", code, out)
	}
	var data struct {
		VaultPath string `json:"vault_path"`
	}
	if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &data); err != nil || data.VaultPath != customPath {
		t.Fatalf("expected vault_path=%q, got %q (err=%v)", customPath, data.VaultPath, err)
	}
}

// B9: --local-port on a library without settings.local_mixed_port does nothing, so warn about it.
func TestConfigCompileLocalPortWarnsWithoutMixedPort(t *testing.T) {
	const warning = "配置库未设置本地混合端口（settings.local_mixed_port），--local-port 未生效"
	tmp := t.TempDir()
	libPath := filepath.Join(tmp, "lib.json")
	if code, _, errOut := runCLI(t, "init", "--output", libPath); code != ExitOK {
		t.Fatalf("init failed: %s", errOut)
	}
	warningsOf := func(args ...string) []string {
		t.Helper()
		code, out, _ := runCLI(t, append([]string{"config", "compile", "--json"}, args...)...)
		if code != ExitOK {
			t.Fatalf("config compile %v failed: code=%d out=%s", args, code, out)
		}
		var data struct {
			Warnings      []string       `json:"warnings"`
			SingBoxConfig map[string]any `json:"sing_box_config"`
		}
		if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &data); err != nil {
			t.Fatal(err)
		}
		return data.Warnings
	}

	if got := warningsOf(libPath, "--local-port"); !slices.Contains(got, warning) {
		t.Fatalf("expected the --local-port warning, got %v", got)
	}
	if got := warningsOf(libPath); slices.Contains(got, warning) {
		t.Fatalf("no warning expected without --local-port, got %v", got)
	}

	// Human mode: stdout stays a pure sing-box document, the warning goes to stderr.
	code, out, errOut := runCLI(t, "config", "compile", libPath, "--local-port")
	if code != ExitOK || !strings.Contains(errOut, warning) {
		t.Fatalf("expected the warning on stderr, got code=%d stderr=%q", code, errOut)
	}
	var singBox map[string]any
	if err := json.Unmarshal([]byte(out), &singBox); err != nil || singBox["inbounds"] == nil {
		t.Fatalf("stdout must remain a pure sing-box JSON document, err=%v", err)
	}

	// Once the library sets a port the flag works and the warning disappears.
	lib, cliErr := loadLibraryFile(libPath)
	if cliErr != nil {
		t.Fatal(cliErr)
	}
	lib.Settings.LocalMixedPort = 7890
	withPort := filepath.Join(tmp, "with-port.json")
	writeJSONFile(t, withPort, lib)
	if got := warningsOf(withPort, "--local-port"); slices.Contains(got, warning) {
		t.Fatalf("no warning expected once local_mixed_port is set, got %v", got)
	}

	for _, flag := range schemaCommand(t, "config compile").Flags {
		if flag.Name == "--local-port" && !strings.Contains(flag.Description, "settings.local_mixed_port") {
			t.Errorf("--local-port help must state its precondition, got %q", flag.Description)
		}
	}
}

// B11: `status` spells out selected vs applied scenario instead of leaving one ambiguous ID.
func TestStatusHumanOutputDistinguishesSelectedAndAppliedScenario(t *testing.T) {
	var payload atomic.Value // map[string]any
	payload.Store(map[string]any{})
	startFakeHost(t, func(req controlRequest) map[string]any {
		return okResponse(payload.Load().(map[string]any))
	})
	status := func() string {
		t.Helper()
		code, out, errOut := runCLI(t, "status")
		if code != ExitOK || errOut != "" {
			t.Fatalf("status failed: code=%d stderr=%s", code, errOut)
		}
		return out
	}

	// Selected "home" but the tunnel still runs "work".
	payload.Store(map[string]any{
		"phase": "connected", "active_scenario_id": "home", "active_scenario_name": "家",
		"applied_scenario_id": "work", "has_pending_changes": true,
	})
	out := status()
	for _, want := range []string{
		"连接状态: connected",
		"选中场景 (active_scenario_id): home（家）",
		"已生效场景 (applied_scenario_id): work",
		"尚未生效",
		"xdial connect",
		`"applied_scenario_id": "work"`, // the full payload is still printed below the summary
	} {
		if !strings.Contains(out, want) {
			t.Fatalf("status output is missing %q:\n%s", want, out)
		}
	}

	// Disconnected: nothing is applied.
	payload.Store(map[string]any{
		"phase": "disconnected", "active_scenario_id": "home", "active_scenario_name": "家",
		"applied_scenario_id": nil, "has_pending_changes": false,
	})
	out = status()
	if !strings.Contains(out, "已生效场景 (applied_scenario_id): 无（隧道未连接）") || strings.Contains(out, "尚未生效") {
		t.Fatalf("unexpected disconnected status output:\n%s", out)
	}

	// An older host that does not report the field: say "unknown" rather than "none".
	payload.Store(map[string]any{"phase": "connected", "active_scenario_id": "home"})
	if out = status(); !strings.Contains(out, "已生效场景 (applied_scenario_id): 未知") {
		t.Fatalf("expected an explicit 'unknown' for hosts without applied_scenario_id:\n%s", out)
	}

	// --json passes the host payload through untouched.
	payload.Store(map[string]any{"phase": "connected", "active_scenario_id": "home", "applied_scenario_id": "work", "has_pending_changes": true})
	code, jsonOut, _ := runCLI(t, "status", "--json")
	var data map[string]any
	if err := json.Unmarshal(mustDecodeEnvelope(t, jsonOut).Data, &data); err != nil || code != ExitOK {
		t.Fatalf("status --json failed: code=%d err=%v", code, err)
	}
	if data["active_scenario_id"] != "home" || data["applied_scenario_id"] != "work" || data["has_pending_changes"] != true {
		t.Fatalf("status --json must pass both scenario IDs through, got %v", data)
	}

	// Payloads that are not status-shaped (select, logs, ...) get no summary.
	if lines := statusSummaryLines(json.RawMessage(`{"group_id":"proxy","outbound_id":"hk"}`)); lines != nil {
		t.Fatalf("expected no summary for a non-status payload, got %v", lines)
	}
}

// The new commands show up in help the same way the existing two-word commands do.
func TestLibraryAndReloadAppearInHelp(t *testing.T) {
	code, out, errOut := runCLI(t, "--help")
	if code != ExitOK || errOut != "" {
		t.Fatalf("--help failed: code=%d stderr=%s", code, errOut)
	}
	for _, want := range []string{"library export", "library import", "reload [--json]"} {
		if !strings.Contains(out, want) {
			t.Fatalf("root help is missing %q:\n%s", want, out)
		}
	}
	code, out, _ = runCLI(t, "library", "--help")
	if code != ExitOK || !strings.Contains(out, "library export") || !strings.Contains(out, "library import") {
		t.Fatalf("library --help must list both subcommands, got:\n%s", out)
	}
	code, out, _ = runCLI(t, "library", "import", "--help")
	if code != ExitOK || !strings.Contains(out, "--replace") || strings.Contains(out, "library export [") {
		t.Fatalf("library import --help must describe only that subcommand, got:\n%s", out)
	}
}
