package main

import (
	"bufio"
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/legacy"
	"github.com/kafeifei/xdial/core/model"
)

type parsedEnvelope struct {
	SchemaVersion int             `json:"schema_version"`
	OK            bool            `json:"ok"`
	Command       string          `json:"command"`
	Data          json.RawMessage `json:"data"`
	Error         *errorBody      `json:"error"`
}

// TestMain keeps every test away from the developer's real XDial host and keychain: unless a test
// sets up its own fake, the control socket points nowhere and the `security` tool does not exist.
func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "xd-test-*")
	if err != nil {
		panic(err)
	}
	_ = os.Setenv("XDIAL_SOCKET", filepath.Join(dir, "no-host.sock"))
	securityBinaryPath = filepath.Join(dir, "no-security")
	code := m.Run()
	_ = os.RemoveAll(dir)
	os.Exit(code)
}

func runCLI(t *testing.T, args ...string) (int, string, string) {
	t.Helper()
	var stdout, stderr bytes.Buffer
	code := run(args, &stdout, &stderr)
	return code, stdout.String(), stderr.String()
}

func mustDecodeEnvelope(t *testing.T, out string) parsedEnvelope {
	t.Helper()
	var env parsedEnvelope
	if err := json.Unmarshal([]byte(out), &env); err != nil {
		t.Fatalf("failed to decode JSON envelope: %v\nraw output:\n%s", err, out)
	}
	if env.SchemaVersion != 1 {
		t.Fatalf("expected schema_version == 1, got %d\nraw:\n%s", env.SchemaVersion, out)
	}
	return env
}

func TestVersionAndSchema(t *testing.T) {
	code, out, errOut := runCLI(t, "version", "--json")
	if code != ExitOK || errOut != "" {
		t.Fatalf("version --json failed: code=%d stderr=%s", code, errOut)
	}
	env := mustDecodeEnvelope(t, out)
	if !env.OK || env.Command != "version" {
		t.Fatalf("unexpected envelope: %+v", env)
	}
	var verData struct {
		CLIVersion     string `json:"cli_version"`
		SingBoxVersion string `json:"sing_box_version"`
		GoVersion      string `json:"go_version"`
	}
	if err := json.Unmarshal(env.Data, &verData); err != nil {
		t.Fatal(err)
	}
	if verData.CLIVersion == "" || verData.SingBoxVersion == "" || verData.GoVersion == "" {
		t.Fatalf("incomplete version data: %+v", verData)
	}

	// Test --json placed BEFORE subcommand
	code, out, errOut = runCLI(t, "--json", "schema")
	if code != ExitOK || errOut != "" {
		t.Fatalf("--json schema failed: code=%d stderr=%s", code, errOut)
	}
	env = mustDecodeEnvelope(t, out)
	if !env.OK || env.Command != "schema" {
		t.Fatalf("unexpected schema envelope: %+v", env)
	}
	var sDoc schemaDoc
	if err := json.Unmarshal(env.Data, &sDoc); err != nil {
		t.Fatal(err)
	}
	if sDoc.SchemaVersion != 1 || len(sDoc.Commands) < 15 || len(sDoc.ExitCodes) != 5 {
		t.Fatalf("unexpected schema doc: %+v", sDoc)
	}
}

func TestGlobalFlagPositionsAndArgErrors(t *testing.T) {
	// Missing subcommand
	code, out, _ := runCLI(t, "--json")
	if code != ExitInvalidArg {
		t.Fatalf("expected exit %d, got %d", ExitInvalidArg, code)
	}
	env := mustDecodeEnvelope(t, out)
	if env.OK || env.Error == nil || env.Error.Code != "ERR_INVALID_ARGS" {
		t.Fatalf("unexpected error envelope: %+v", env)
	}

	// Invalid identity
	code, out, _ = runCLI(t, "--identity", "invalid-id", "version", "--json")
	if code != ExitInvalidArg {
		t.Fatalf("expected exit %d, got %d", ExitInvalidArg, code)
	}
	env = mustDecodeEnvelope(t, out)
	if env.OK || env.Error == nil {
		t.Fatalf("expected JSON error envelope")
	}

	// Unknown command in human mode -> stderr
	code, out, errOut := runCLI(t, "nonexistent-cmd")
	if code != ExitInvalidArg || out != "" || errOut == "" {
		t.Fatalf("expected exit 2 and stderr output, got code=%d stdout=%q stderr=%q", code, out, errOut)
	}
}

func TestInitConfigCheckCompileAndExplain(t *testing.T) {
	tmp := t.TempDir()
	libPath := filepath.Join(tmp, "library.json")

	// 1. xdial init --output
	code, out, _ := runCLI(t, "init", "--output", libPath, "--json")
	if code != ExitOK {
		t.Fatalf("init failed: code=%d out=%s", code, out)
	}
	env := mustDecodeEnvelope(t, out)
	if !env.OK || env.Command != "init" {
		t.Fatalf("unexpected init envelope: %+v", env)
	}

	// 2. xdial config check on default library
	code, out, _ = runCLI(t, "config", "check", libPath, "--json")
	if code != ExitOK {
		t.Fatalf("config check failed: code=%d out=%s", code, out)
	}
	env = mustDecodeEnvelope(t, out)
	if !env.OK || env.Command != "config check" {
		t.Fatalf("unexpected check envelope: %+v", env)
	}

	// 3. Complex library with CredentialRef (SS2022, VLESS, WireGuard) without --credentials
	complexLib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{
				ID:            "ss2022-hk",
				Name:          "SS2022 HK",
				Type:          model.LineTypeShadowsocks,
				Server:        "hk.example.com",
				ServerPort:    8388,
				Method:        "2022-blake3-aes-128-gcm",
				CredentialRef: "cred:ss2022-hk",
			},
			{
				ID:            "vless-us",
				Name:          "VLESS US",
				Type:          model.LineTypeVLESS,
				Server:        "us.example.com",
				ServerPort:    443,
				CredentialRef: "cred:vless-us",
				TLS:           &model.TLSOptions{Enabled: true, ServerName: "us.example.com"},
			},
			{
				ID:   "wg-corp",
				Name: "WG Corp",
				Type: model.LineTypeWireGuard,
				WireGuard: &model.WireGuardOptions{
					LocalAddress:  []string{"10.66.0.2/32"},
					PrivateKeyRef: "cred:wg-priv",
					Peers: []model.WireGuardPeer{
						{
							Server:          "wg.example.com",
							ServerPort:      51820,
							PublicKey:       "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
							PreSharedKeyRef: "cred:wg-psk",
							AllowedIPs:      []string{"10.66.0.0/16"},
						},
					},
				},
			},
		},
		Groups: []model.LineGroup{
			{
				ID:      "proxy-select",
				Name:    "Proxy",
				Mode:    model.GroupModeSelector,
				Members: []string{"ss2022-hk", "vless-us"},
			},
		},
		RuleSets: []model.RuleSet{
			{
				ID:             "rs-google",
				Name:           "Google",
				Kind:           model.RuleSetInline,
				DomainSuffixes: []string{"google.com"},
			},
			{
				ID:      "rs-corp",
				Name:    "Corp CIDR",
				Kind:    model.RuleSetInline,
				IPCIDRs: []string{"10.66.0.0/16"},
			},
		},
		Scenarios: []model.Scenario{
			{
				ID:          "work",
				Name:        "Work",
				FinalLineID: model.LineDirect,
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-corp", LineID: "wg-corp"},
					{RuleSetID: "rs-google", LineID: "proxy-select"},
				},
			},
		},
		Settings: model.Settings{
			ActiveScenarioID: "work",
			LocalMixedPort:   7890,
		},
	}

	complexPath := filepath.Join(tmp, "complex.json")
	rawComplex, _ := json.MarshalIndent(complexLib, "", "  ")
	if err := os.WriteFile(complexPath, rawComplex, 0o644); err != nil {
		t.Fatal(err)
	}

	// Test --json placed between subcommands and positional args
	code, out, _ = runCLI(t, "config", "--json", "check", complexPath)
	if code != ExitOK {
		t.Fatalf("complex config check failed: code=%d out=%s", code, out)
	}
	env = mustDecodeEnvelope(t, out)
	var chkData struct {
		Valid                      bool     `json:"valid"`
		RequiredCredentials        []string `json:"required_credentials"`
		UsedPlaceholderCredentials bool     `json:"used_placeholder_credentials"`
	}
	if err := json.Unmarshal(env.Data, &chkData); err != nil {
		t.Fatal(err)
	}
	if !chkData.Valid || !chkData.UsedPlaceholderCredentials || len(chkData.RequiredCredentials) != 4 {
		t.Fatalf("unexpected check data: %+v", chkData)
	}

	// 4. Write real credentials and run config compile
	credsPath := filepath.Join(tmp, "creds.json")
	credsJSON, _ := json.Marshal(model.Credentials{
		"cred:ss2022-hk": "AAAAAAAAAAAAAAAAAAAAAA==",
		"cred:vless-us":  "11111111-2222-4333-8444-555555555555",
		"cred:wg-priv":   "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
		"cred:wg-psk":    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
	})
	if err := os.WriteFile(credsPath, credsJSON, 0o600); err != nil {
		t.Fatal(err)
	}

	code, out, _ = runCLI(t, "config", "compile", complexPath, "--scenario", "work", "--credentials", credsPath, "--local-port", "--working-dir", tmp, "--json")
	if code != ExitOK {
		t.Fatalf("config compile failed: code=%d out=%s", code, out)
	}
	env = mustDecodeEnvelope(t, out)
	var compData struct {
		ScenarioID    string          `json:"scenario_id"`
		ActiveLines   []string        `json:"active_lines"`
		SingBoxConfig json.RawMessage `json:"sing_box_config"`
	}
	if err := json.Unmarshal(env.Data, &compData); err != nil {
		t.Fatal(err)
	}
	if compData.ScenarioID != "work" || len(compData.ActiveLines) != 3 {
		t.Fatalf("unexpected compile data: %+v", compData)
	}
	if err := compiler.CheckSingBoxConfig(compData.SingBoxConfig); err != nil {
		t.Fatalf("CheckSingBoxConfig on compiled output failed: %v", err)
	}

	// 5. Invalid config -> ExitValidation (3)
	badPath := filepath.Join(tmp, "bad.json")
	_ = os.WriteFile(badPath, []byte(`{"schema_version": 1, "scenarios": []}`), 0o644)
	code, out, _ = runCLI(t, "config", "check", badPath, "--json")
	if code != ExitValidation {
		t.Fatalf("expected ExitValidation (%d), got %d out=%s", ExitValidation, code, out)
	}
	env = mustDecodeEnvelope(t, out)
	if env.OK || env.Error == nil || env.Error.Code != "ERR_VALIDATION" {
		t.Fatalf("unexpected validation error envelope: %+v", env)
	}

	// 6. Explain
	code, out, _ = runCLI(t, "explain", complexPath, "https://mail.google.com/mail", "--scenario", "work", "--json")
	if code != ExitOK {
		t.Fatalf("explain failed: code=%d out=%s", code, out)
	}
	env = mustDecodeEnvelope(t, out)
	var expRes compiler.ExplainResult
	if err := json.Unmarshal(env.Data, &expRes); err != nil {
		t.Fatal(err)
	}
	if expRes.SelectedLineID != "proxy-select" || expRes.MatchedRuleSetID != "rs-google" || expRes.DNSServerTag != "dns-via-proxy-select" {
		t.Fatalf("unexpected explain result: %+v", expRes)
	}
}

func TestSubPreviewAndImport(t *testing.T) {
	tmp := t.TempDir()
	secretPass := "super-secret-trojan-password-999"

	clashYAML := `
proxies:
  - name: "HK-Trojan-01"
    type: trojan
    server: hk1.example.com
    port: 443
    password: "` + secretPass + `"
    sni: hk1.example.com
proxy-groups:
  - name: "Proxy"
    type: select
    proxies:
      - HK-Trojan-01
rules:
  - DOMAIN-SUFFIX,google.com,Proxy
  - MATCH,DIRECT
`
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(clashYAML))
	}))
	defer srv.Close()

	// 1. Preview from HTTP URL
	code, out, _ := runCLI(t, "sub", "preview", srv.URL, "--name", "Airport", "--json")
	if code != ExitOK {
		t.Fatalf("sub preview failed: code=%d out=%s", code, out)
	}
	if strings.Contains(out, secretPass) {
		t.Fatalf("sub preview leaked plaintext credential in output!")
	}
	env := mustDecodeEnvelope(t, out)
	var prevData struct {
		LineCount      int      `json:"line_count"`
		CredentialRefs []string `json:"credential_refs"`
	}
	if err := json.Unmarshal(env.Data, &prevData); err != nil {
		t.Fatal(err)
	}
	if prevData.LineCount != 1 || len(prevData.CredentialRefs) != 1 {
		t.Fatalf("unexpected preview data: %+v", prevData)
	}

	// 2. Init library and import subscription
	libPath := filepath.Join(tmp, "lib.json")
	credsPath := filepath.Join(tmp, "creds.json")
	code, _, _ = runCLI(t, "init", "--output", libPath)
	if code != ExitOK {
		t.Fatalf("init failed")
	}

	subFile := filepath.Join(tmp, "sub.yaml")
	_ = os.WriteFile(subFile, []byte(clashYAML), 0o644)

	code, out, _ = runCLI(t, "sub", "import", libPath, subFile, "--id", "airport-1", "--name", "Airport", "--credentials-out", credsPath, "--json")
	if code != ExitOK {
		t.Fatalf("sub import failed: code=%d out=%s", code, out)
	}
	if strings.Contains(out, secretPass) {
		t.Fatalf("sub import leaked plaintext credential to stdout!")
	}
	env = mustDecodeEnvelope(t, out)
	var impData struct {
		Refreshed      bool     `json:"refreshed"`
		SourceID       string   `json:"source_id"`
		TotalLines     int      `json:"total_lines"`
		CredentialRefs []string `json:"credential_refs"`
	}
	if err := json.Unmarshal(env.Data, &impData); err != nil {
		t.Fatal(err)
	}
	if impData.Refreshed || impData.SourceID != "airport-1" || impData.TotalLines != 1 || len(impData.CredentialRefs) != 1 {
		t.Fatalf("unexpected import data: %+v", impData)
	}

	// Verify credentials file permissions (0600) and contents
	info, err := os.Stat(credsPath)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 permissions on creds file, got %o", info.Mode().Perm())
	}
	credsRaw, _ := os.ReadFile(credsPath)
	if !strings.Contains(string(credsRaw), secretPass) {
		t.Fatalf("expected secret password in creds file")
	}

	// 3. Re-import with same --id triggers Refresh
	code, out, _ = runCLI(t, "sub", "import", libPath, subFile, "--id", "airport-1", "--credentials-out", credsPath, "--json")
	if code != ExitOK {
		t.Fatalf("sub refresh failed: code=%d out=%s", code, out)
	}
	env = mustDecodeEnvelope(t, out)
	if err := json.Unmarshal(env.Data, &impData); err != nil {
		t.Fatal(err)
	}
	if !impData.Refreshed {
		t.Fatalf("expected refreshed=true on second import with existing source id")
	}
}

func TestImportLegacyDryRunAndWrite(t *testing.T) {
	tmp := t.TempDir()
	legacySecret := "legacy-trojan-secret-42"
	legacyPlain := `{
  "schemaVersion": 3,
  "profiles": [
    {
      "id": "p1",
      "name": "Legacy Profile",
      "profile": {
        "lines": [
          {
            "id": "l1",
            "name": "JP Trojan",
            "type": "trojan",
            "trojan_server": "jp.example.com",
            "trojan_port": 443,
            "trojan_password": "` + legacySecret + `",
            "trojan_sni": "jp.example.com"
          }
        ],
        "rule_sets": [
          {
            "id": "rs1",
            "name": "Work Domains",
            "type": "domain",
            "domains": ["internal.example.com"]
          }
        ]
      }
    }
  ],
  "scenarios": [
    {
      "id": "s1",
      "name": "Office",
      "bindings": [
        {"rule_set_id": "rs1", "line_id": "l1"}
      ],
      "default_line_id": "direct"
    }
  ],
  "activeScenarioID": "s1"
}`

	key := make([]byte, 32)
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
	sealed := gcm.Seal(nonce, nonce, []byte(legacyPlain), []byte(legacy.LegacyVaultAAD))

	vaultPath := filepath.Join(tmp, "profiles.enc")
	if err := os.WriteFile(vaultPath, sealed, 0o600); err != nil {
		t.Fatal(err)
	}
	keyHex := hex.EncodeToString(key)

	// 1. --dry-run must NOT write files and must NOT leak plaintext secrets
	outLib := filepath.Join(tmp, "migrated.json")
	outCreds := filepath.Join(tmp, "migrated-creds.json")
	code, out, _ := runCLI(t, "import-legacy", "--vault", vaultPath, "--key-hex", keyHex, "--output", outLib, "--credentials-out", outCreds, "--dry-run", "--json")
	if code != ExitOK {
		t.Fatalf("import-legacy --dry-run failed: code=%d out=%s", code, out)
	}
	if strings.Contains(out, legacySecret) {
		t.Fatalf("import-legacy --dry-run leaked plaintext secret!")
	}
	if _, err := os.Stat(outLib); !os.IsNotExist(err) {
		t.Fatalf("--dry-run should not write output library file")
	}
	if _, err := os.Stat(outCreds); !os.IsNotExist(err) {
		t.Fatalf("--dry-run should not write credentials file")
	}
	env := mustDecodeEnvelope(t, out)
	var dryData struct {
		DryRun bool                   `json:"dry_run"`
		Report legacy.MigrationReport `json:"report"`
	}
	if err := json.Unmarshal(env.Data, &dryData); err != nil {
		t.Fatal(err)
	}
	if !dryData.DryRun || dryData.Report.Lines != 1 || dryData.Report.Secrets != 1 || dryData.Report.Scenarios != 1 {
		t.Fatalf("unexpected dry-run report: %+v", dryData)
	}

	// 2. Real write without --dry-run
	code, out, _ = runCLI(t, "import-legacy", "--vault", vaultPath, "--key-hex", keyHex, "--output", outLib, "--credentials-out", outCreds, "--json")
	if code != ExitOK {
		t.Fatalf("import-legacy failed: code=%d out=%s", code, out)
	}
	if strings.Contains(out, legacySecret) {
		t.Fatalf("import-legacy leaked plaintext secret to stdout!")
	}
	if _, err := os.Stat(outLib); err != nil {
		t.Fatalf("expected output library file: %v", err)
	}
	credsInfo, err := os.Stat(outCreds)
	if err != nil {
		t.Fatalf("expected output creds file: %v", err)
	}
	if credsInfo.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 on migrated creds, got %o", credsInfo.Mode().Perm())
	}

	// 3. Wrong key -> ExitRuntime (5)
	wrongHex := strings.Repeat("00", 32)
	code, out, _ = runCLI(t, "import-legacy", "--vault", vaultPath, "--key-hex", wrongHex, "--dry-run", "--json")
	if code != ExitRuntime {
		t.Fatalf("expected ExitRuntime (%d), got %d out=%s", ExitRuntime, code, out)
	}
	env = mustDecodeEnvelope(t, out)
	if env.OK || env.Error == nil || env.Error.Code != "ERR_LEGACY_MIGRATION" {
		t.Fatalf("unexpected wrong key envelope: %+v", env)
	}
}

func TestOnlineControlCommandsAndOfflineDoctor(t *testing.T) {
	// Use short temp dir so Unix socket sun_path stays well under 104 bytes on macOS.
	sockDir, err := os.MkdirTemp("", "xd-sock-*")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(sockDir) })
	sockPath := filepath.Join(sockDir, "control.sock")

	// 1. Before starting server: normal online command returns ExitHostUnavail (4),
	//    while `doctor` still succeeds offline with diagnostic entries.
	t.Setenv("XDIAL_SOCKET", sockPath)

	code, out, _ := runCLI(t, "status", "--json")
	if code != ExitHostUnavail {
		t.Fatalf("expected ExitHostUnavail (%d) when socket missing, got %d out=%s", ExitHostUnavail, code, out)
	}
	env := mustDecodeEnvelope(t, out)
	if env.OK || env.Error == nil || env.Error.Code != "ERR_HOST_UNAVAILABLE" {
		t.Fatalf("unexpected missing socket error: %+v", env)
	}

	code, out, _ = runCLI(t, "doctor", "--json")
	if code != ExitOK {
		t.Fatalf("offline doctor should succeed with exit 0, got %d out=%s", code, out)
	}
	env = mustDecodeEnvelope(t, out)
	var offlineDoc doctorReport
	if err := json.Unmarshal(env.Data, &offlineDoc); err != nil {
		t.Fatal(err)
	}
	if offlineDoc.HostRunning || len(offlineDoc.Checks) == 0 || len(offlineDoc.Hints) == 0 {
		t.Fatalf("unexpected offline doctor report: %+v", offlineDoc)
	}

	// 2. Start Unix socket mock server
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("listen unix failed: %v", err)
	}
	defer ln.Close()

	var mu sync.Mutex
	var recorded []controlRequest

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				r := bufio.NewReader(c)
				line, err := r.ReadBytes('\n')
				if err != nil {
					return
				}
				var req controlRequest
				if err := json.Unmarshal(line, &req); err != nil {
					_, _ = c.Write([]byte(`{"ok":false,"error":{"code":"BAD_REQUEST","message":"invalid json"}}` + "\n"))
					return
				}
				mu.Lock()
				recorded = append(recorded, req)
				mu.Unlock()

				var resp map[string]any
				switch req.Method {
				case "status":
					resp = map[string]any{"ok": true, "data": map[string]any{"connected": true, "scenario_id": "work"}}
				case "connect":
					resp = map[string]any{"ok": true, "data": map[string]any{"state": "connected", "scenario_id": req.Params["scenario_id"]}}
				case "switch":
					if req.Params["scenario_id"] == "missing" {
						resp = map[string]any{"ok": false, "error": map[string]any{"code": "ERR_SCENARIO_NOT_FOUND", "message": "scenario not found", "hint": "check scenario id"}}
					} else {
						resp = map[string]any{"ok": true, "data": map[string]any{"scenario_id": req.Params["scenario_id"]}}
					}
				case "select":
					resp = map[string]any{"ok": true, "data": map[string]any{"group_id": req.Params["group_id"], "outbound_id": req.Params["outbound_id"]}}
				case "urltest":
					resp = map[string]any{"ok": true, "data": map[string]any{"tested": true, "group_id": req.Params["group_id"]}}
				case "logs":
					resp = map[string]any{"ok": true, "data": map[string]any{"limit": req.Params["limit"], "entries": []string{"line1", "line2"}}}
				case "doctor":
					resp = map[string]any{"ok": true, "data": map[string]any{"extension_running": true}}
				case "disconnect":
					resp = map[string]any{"ok": true, "data": map[string]any{"state": "disconnected"}}
				default:
					resp = map[string]any{"ok": false, "error": map[string]any{"code": "UNKNOWN_METHOD", "message": "unknown method"}}
				}
				b, _ := json.Marshal(resp)
				b = append(b, '\n')
				_, _ = c.Write(b)
			}(conn)
		}
	}()

	// Exercise every online command
	cases := []struct {
		args     []string
		wantCode int
		wantCmd  string
	}{
		{[]string{"status", "--json"}, ExitOK, "status"},
		{[]string{"connect", "work", "--json"}, ExitOK, "connect"},
		{[]string{"--json", "connect"}, ExitOK, "connect"},
		{[]string{"switch", "home", "--json"}, ExitOK, "switch"},
		{[]string{"select", "proxy-select", "hk-1", "--json"}, ExitOK, "select"},
		{[]string{"urltest", "auto-group", "--json"}, ExitOK, "urltest"},
		{[]string{"urltest", "--json"}, ExitOK, "urltest"},
		{[]string{"logs", "--limit", "25", "--json"}, ExitOK, "logs"},
		{[]string{"doctor", "--json"}, ExitOK, "doctor"},
		{[]string{"disconnect", "--json"}, ExitOK, "disconnect"},
		// Remote error -> ExitRuntime (5)
		{[]string{"switch", "missing", "--json"}, ExitRuntime, "switch"},
		// Missing required args -> ExitInvalidArg (2)
		{[]string{"switch", "--json"}, ExitInvalidArg, "switch"},
		{[]string{"select", "only-group", "--json"}, ExitInvalidArg, "select"},
		{[]string{"logs", "--limit", "0", "--json"}, ExitInvalidArg, "logs"},
	}

	for _, tc := range cases {
		code, out, errOut := runCLI(t, tc.args...)
		if code != tc.wantCode {
			t.Fatalf("args=%v: want exit %d, got %d; stdout=%s stderr=%s", tc.args, tc.wantCode, code, out, errOut)
		}
		if errOut != "" {
			t.Fatalf("args=%v: unexpected stderr in --json mode: %s", tc.args, errOut)
		}
		env := mustDecodeEnvelope(t, out)
		if env.Command != tc.wantCmd {
			t.Fatalf("args=%v: want command %q, got %q", tc.args, tc.wantCmd, env.Command)
		}
		if tc.wantCode == ExitOK && !env.OK {
			t.Fatalf("args=%v: expected ok=true, got error=%+v", tc.args, env.Error)
		}
		if tc.wantCode != ExitOK && env.OK {
			t.Fatalf("args=%v: expected ok=false, got ok=true", tc.args)
		}
	}

	// Verify online doctor returned HostRunning == true
	code, out, _ = runCLI(t, "doctor", "--json")
	if code != ExitOK {
		t.Fatalf("online doctor failed: %d", code)
	}
	env = mustDecodeEnvelope(t, out)
	var onlineDoc doctorReport
	if err := json.Unmarshal(env.Data, &onlineDoc); err != nil {
		t.Fatal(err)
	}
	if !onlineDoc.HostRunning || len(onlineDoc.Host) == 0 {
		t.Fatalf("expected HostRunning=true and host data, got %+v", onlineDoc)
	}

	mu.Lock()
	defer mu.Unlock()
	if len(recorded) != 12 {
		t.Fatalf("expected 12 RPC calls recorded by mock server, got %d", len(recorded))
	}
}

func TestHelpMultiSubcommandsAndUnknownCommand(t *testing.T) {
	// 1. config --help lists both config check and config compile
	code, out, errOut := runCLI(t, "config", "--help")
	if code != ExitOK || errOut != "" {
		t.Fatalf("config --help failed: code=%d stderr=%s", code, errOut)
	}
	if !strings.Contains(out, "config check") || !strings.Contains(out, "config compile") {
		t.Fatalf("expected config --help to list both config check and config compile, got:\n%s", out)
	}

	// 2. sub --help lists both sub preview and sub import
	code, out, errOut = runCLI(t, "sub", "--help")
	if code != ExitOK || errOut != "" {
		t.Fatalf("sub --help failed: code=%d stderr=%s", code, errOut)
	}
	if !strings.Contains(out, "sub preview") || !strings.Contains(out, "sub import") {
		t.Fatalf("expected sub --help to list both sub preview and sub import, got:\n%s", out)
	}

	// 3. Unknown command with --help fails with ExitInvalidArg and ERR_UNKNOWN_COMMAND
	for _, args := range [][]string{
		{"nonexistent", "--help", "--json"},
		{"config", "bogus", "--help", "--json"},
	} {
		code, out, _ := runCLI(t, args...)
		if code != ExitInvalidArg {
			t.Fatalf("args=%v: expected ExitInvalidArg (%d), got %d out=%s", args, ExitInvalidArg, code, out)
		}
		env := mustDecodeEnvelope(t, out)
		if env.OK || env.Error == nil || env.Error.Code != "ERR_UNKNOWN_COMMAND" {
			t.Fatalf("args=%v: expected ERR_UNKNOWN_COMMAND, got %+v", args, env)
		}
	}
}

func TestSubImportCredentialsWriteFailureDoesNotTouchLibrary(t *testing.T) {
	tmp := t.TempDir()
	libPath := filepath.Join(tmp, "library.json")
	if code, _, errOut := runCLI(t, "init", "--output", libPath); code != ExitOK {
		t.Fatalf("init failed: %s", errOut)
	}
	origLibBytes, err := os.ReadFile(libPath)
	if err != nil {
		t.Fatal(err)
	}

	subPath := filepath.Join(tmp, "sub.txt")
	if err := os.WriteFile(subPath, []byte("trojan://secretpw@example.com:443#Node1\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	// Create a regular file as the parent path of --credentials-out so writing credentials fails
	blockingFile := filepath.Join(tmp, "not-a-dir")
	if err := os.WriteFile(blockingFile, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	badCredsOut := filepath.Join(blockingFile, "creds.json")

	code, out, _ := runCLI(t, "sub", "import", libPath, subPath, "--credentials-out", badCredsOut, "--json")
	if code != ExitRuntime {
		t.Fatalf("expected ExitRuntime (%d) when credentials write fails, got %d out=%s", ExitRuntime, code, out)
	}
	env := mustDecodeEnvelope(t, out)
	if env.OK || env.Error == nil || env.Error.Code != "ERR_IO" {
		t.Fatalf("expected ERR_IO, got %+v", env)
	}

	afterLibBytes, err := os.ReadFile(libPath)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(origLibBytes, afterLibBytes) {
		t.Fatal("library file was modified even though --credentials-out failed")
	}
}

func TestControlSocketOversizeAndPartialReadErrors(t *testing.T) {
	sockDir, err := os.MkdirTemp("", "xd-sock-err-*")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(sockDir) })
	sockPath := filepath.Join(sockDir, "control.sock")

	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("listen unix failed: %v", err)
	}
	defer ln.Close()

	go func() {
		// Conn 1: empty immediate close -> ERR_SOCKET_READ
		c1, err := ln.Accept()
		if err != nil {
			return
		}
		_, _ = bufio.NewReader(c1).ReadBytes('\n')
		_ = c1.Close()

		// Conn 2: truncated JSON response without newline -> ERR_PROTOCOL_INVALID
		c2, err := ln.Accept()
		if err != nil {
			return
		}
		_, _ = bufio.NewReader(c2).ReadBytes('\n')
		_, _ = c2.Write([]byte(`{"ok":true`))
		_ = c2.Close()
	}()

	t.Setenv("XDIAL_SOCKET", sockPath)

	// 1. Empty close on Unix socket -> ERR_SOCKET_READ. The connection was accepted, so this is a
	// host that is running, not exit code 4 ("host not running").
	code, out, _ := runCLI(t, "status", "--json")
	if code != ExitRuntime {
		t.Fatalf("expected ExitRuntime (%d) for a connection that broke after it was accepted, got %d out=%s", ExitRuntime, code, out)
	}
	env := mustDecodeEnvelope(t, out)
	if env.OK || env.Error == nil || env.Error.Code != "ERR_SOCKET_READ" {
		t.Fatalf("expected ERR_SOCKET_READ for empty close, got env=%+v err=%+v", env, env.Error)
	}

	// 2. Truncated response without newline -> ERR_PROTOCOL_INVALID (cannot parse incomplete JSON)
	code, out, _ = runCLI(t, "status", "--json")
	if code != ExitRuntime {
		t.Fatalf("expected ExitRuntime (%d) for truncated JSON, got %d out=%s", ExitRuntime, code, out)
	}
	env = mustDecodeEnvelope(t, out)
	if env.OK || env.Error == nil || env.Error.Code != "ERR_PROTOCOL_INVALID" {
		t.Fatalf("expected ERR_PROTOCOL_INVALID, got %+v", env)
	}

	// 3. Oversize > 16 MiB response -> ERR_SOCKET_READ ("控制端响应超过 16 MiB 上限")
	oversizeReader := io.MultiReader(
		strings.NewReader(`{"ok":true,"data":"`),
		&repeatByteReader{b: 'a', remaining: maxControlRespBytes + 64},
		strings.NewReader("\"\n"),
	)
	if _, cliErr := parseControlResponse(oversizeReader, 10*time.Second); cliErr == nil || cliErr.Code != "ERR_SOCKET_READ" || !strings.Contains(cliErr.Message, "16 MiB") {
		t.Fatalf("expected ERR_SOCKET_READ with 16 MiB message, got %+v", cliErr)
	}

	// 4. Partial bytes accompanied by a non-EOF read error -> ERR_SOCKET_READ
	partialErrReader := &partialReadErrorReader{payload: []byte(`{"ok":true`), err: errors.New("i/o timeout")}
	if _, cliErr := parseControlResponse(partialErrReader, 10*time.Second); cliErr == nil || cliErr.Code != "ERR_SOCKET_READ" {
		t.Fatalf("expected ERR_SOCKET_READ on partial read + non-EOF error, got %+v", cliErr)
	}
}

type repeatByteReader struct {
	b         byte
	remaining int
}

func (r *repeatByteReader) Read(p []byte) (int, error) {
	if r.remaining <= 0 {
		return 0, io.EOF
	}
	n := len(p)
	if n > r.remaining {
		n = r.remaining
	}
	for i := 0; i < n; i++ {
		p[i] = r.b
	}
	r.remaining -= n
	return n, nil
}

type partialReadErrorReader struct {
	payload []byte
	err     error
	done    bool
}

func (r *partialReadErrorReader) Read(p []byte) (int, error) {
	if r.done {
		return 0, r.err
	}
	r.done = true
	n := copy(p, r.payload)
	return n, r.err
}

func TestSchemaDocCompleteness(t *testing.T) {
	doc := buildSchemaDoc()
	if !strings.Contains(doc.JSONEnvelope.Failure, `"details"`) {
		t.Errorf("expected failure envelope schema to document details, got %s", doc.JSONEnvelope.Failure)
	}
	// The CLI must outwait the host's own per-request deadline, otherwise a busy host looks dead.
	hostSeconds := doc.ControlProtocol.HostProcessingTimeoutSeconds
	if hostSeconds != 30 {
		t.Errorf("expected HostProcessingTimeoutSeconds=30 (ControlSocketServer.processLineBlocking), got %d", hostSeconds)
	}
	if doc.ControlProtocol.DefaultTimeoutSeconds <= hostSeconds {
		t.Errorf("the CLI timeout (%ds) must exceed the host processing timeout (%ds)", doc.ControlProtocol.DefaultTimeoutSeconds, hostSeconds)
	}
	// One waiting time for every method: the per-method "long operation" class said nothing (both
	// values were the same) and must not come back in the self-description.
	rawDoc, err := json.Marshal(doc)
	if err != nil {
		t.Fatal(err)
	}
	for _, gone := range []string{"long_operation_timeout_seconds", "long_operation_methods"} {
		if strings.Contains(string(rawDoc), gone) {
			t.Errorf("schema still documents %q", gone)
		}
	}
	if !strings.Contains(doc.ControlProtocol.TimeoutBehavior, "所有方法共用同一个等待时间") {
		t.Errorf("timeout_behavior must say that every method shares one timeout, got %q", doc.ControlProtocol.TimeoutBehavior)
	}
	byName := map[string]commandSchema{}
	for _, cmd := range doc.Commands {
		byName[cmd.Name] = cmd
		if len(cmd.ErrorCodes) == 0 {
			t.Errorf("command %q is missing ErrorCodes in schema doc", cmd.Name)
		}
	}
	if _, ok := byName["config compile"].DataFields["runtime_fingerprint"]; !ok {
		t.Errorf("config compile missing runtime_fingerprint in DataFields")
	}
	if !strings.Contains(byName["config check"].DataFields["scenarios_checked"], "runtime_fingerprint") {
		t.Errorf("config check scenarios_checked missing runtime_fingerprint")
	}
	if _, ok := byName["explain"].DataFields["scenario_name"]; !ok {
		t.Errorf("explain missing scenario_name in DataFields")
	}
}

func TestDoctorSurfacesFailingHostChecks(t *testing.T) {
	sockDir, err := os.MkdirTemp("", "xd-doc-sock-*")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(sockDir) })
	sockPath := filepath.Join(sockDir, "control.sock")

	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("listen unix failed: %v", err)
	}
	defer ln.Close()

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				line, err := bufio.NewReader(c).ReadBytes('\n')
				if err != nil {
					return
				}
				var req controlRequest
				if err := json.Unmarshal(line, &req); err != nil {
					return
				}
				if req.Method != "doctor" {
					return
				}
				resp := map[string]any{
					"ok": true,
					"data": map[string]any{
						"checks": []map[string]any{
							{
								"name":   "library_bootstrapped",
								"ok":     true,
								"detail": "ok",
							},
							{
								"name":   "tunnel_extension_identity",
								"ok":     false,
								"detail": "com.kafeifei.xdial.app.transparent-proxy (等待系统设置审批)",
							},
						},
					},
				}
				b, _ := json.Marshal(resp)
				b = append(b, '\n')
				_, _ = c.Write(b)
			}(conn)
		}
	}()

	t.Setenv("XDIAL_SOCKET", sockPath)

	code, out, errOut := runCLI(t, "doctor", "--json")
	if code != ExitOK || errOut != "" {
		t.Fatalf("doctor --json failed: code=%d stderr=%s stdout=%s", code, errOut, out)
	}
	env := mustDecodeEnvelope(t, out)
	if !env.OK {
		t.Fatalf("expected ok=true, got error=%+v", env.Error)
	}
	var report doctorReport
	if err := json.Unmarshal(env.Data, &report); err != nil {
		t.Fatalf("unmarshal doctorReport failed: %v", err)
	}
	if !report.HostRunning {
		t.Fatalf("expected HostRunning=true, got false")
	}

	wantDetail := "com.kafeifei.xdial.app.transparent-proxy (等待系统设置审批)"
	wantHint := "请在“系统设置 → 通用 → 登录项与扩展 → 网络扩展”中启用 XDial 系统扩展"

	var foundFailCheck *doctorCheck
	for i := range report.Checks {
		chk := &report.Checks[i]
		if chk.Name == "host.library_bootstrapped" {
			t.Fatalf("passing host check should not be surfaced as failing check: %+v", chk)
		}
		if chk.Name == "host.tunnel_extension_identity" {
			foundFailCheck = chk
		}
	}
	if foundFailCheck == nil {
		t.Fatalf("expected host.tunnel_extension_identity in checks, got %+v", report.Checks)
	}
	if foundFailCheck.Status != "warn" || foundFailCheck.Detail != wantDetail || foundFailCheck.Hint != wantHint {
		t.Fatalf("unexpected failing host check: %+v", *foundFailCheck)
	}

	foundHint := false
	for _, h := range report.Hints {
		if h == wantHint {
			foundHint = true
			break
		}
	}
	if !foundHint {
		t.Fatalf("expected report.Hints to contain %q, got %v", wantHint, report.Hints)
	}
}

func TestBinaryKeychainParsingEncWriteGuardFilePermsSyncKeychainAndDoctorLibraryPath(t *testing.T) {
	// 1. Lossless binary secret parsing from `security find-generic-password -g` stderr
	wantBinKey := make([]byte, legacy.KeySize)
	wantBinKey[0] = 0x20 // leading space
	wantBinKey[1] = 0x00 // embedded NUL
	for i := 2; i < legacy.KeySize-1; i++ {
		wantBinKey[i] = byte(0x80 + i)
	}
	wantBinKey[legacy.KeySize-1] = 0x0a // trailing newline
	mockStderr := []byte("keychain: \"/Users/test/Library/Keychains/login.keychain-db\"\nversion: 512\npassword: 0x" + strings.ToUpper(hex.EncodeToString(wantBinKey)) + "  \" ...\"\n")
	gotBin, err := parseSecurityGenericPasswordOutput(mockStderr)
	if err != nil || !bytes.Equal(gotBin, wantBinKey) {
		t.Fatalf("parseSecurityGenericPasswordOutput binary mismatch: got %x, want %x (err=%v)", gotBin, wantBinKey, err)
	}
	normBin, err := legacy.ParseKeychainKey(gotBin)
	if err != nil || !bytes.Equal(normBin, wantBinKey) {
		t.Fatalf("ParseKeychainKey after binary decode mismatch: got %x, want %x (err=%v)", normBin, wantBinKey, err)
	}

	asciiSpaces := "  0123456789012345678901234567  " // 32 ASCII bytes with leading & trailing spaces
	gotASCII, err := parseSecurityGenericPasswordOutput([]byte("password: \"" + asciiSpaces + "\"\n"))
	if err != nil || string(gotASCII) != asciiSpaces {
		t.Fatalf("parseSecurityGenericPasswordOutput ASCII spaces mismatch: got %q, want %q (err=%v)", string(gotASCII), asciiSpaces, err)
	}

	// 2. Refuse writing plaintext JSON to .enc paths across init, sub import, and import-legacy
	tmp := t.TempDir()
	for _, args := range [][]string{
		{"init", "--output", filepath.Join(tmp, "library.enc"), "--json"},
		{"sub", "import", filepath.Join(tmp, "library.enc"), filepath.Join(tmp, "sub.txt"), "--json"},
		{"import-legacy", "--output", filepath.Join(tmp, "library-debug.enc"), "--json"},
		{"import-legacy", "--credentials-out", filepath.Join(tmp, "creds.ENC"), "--json"},
	} {
		code, out, _ := runCLI(t, args...)
		if code != ExitInvalidArg {
			t.Fatalf("args=%v: expected ExitInvalidArg (%d), got %d out=%s", args, ExitInvalidArg, code, out)
		}
		env := mustDecodeEnvelope(t, out)
		if env.OK || env.Error == nil || env.Error.Code != "ERR_INVALID_ARGS" {
			t.Fatalf("args=%v: expected ERR_INVALID_ARGS, got %+v", args, env.Error)
		}
	}

	// 3. Verify 0600 permissions on written library JSON from `xdial init`
	initLibPath := filepath.Join(tmp, "init-lib.json")
	if code, out, _ := runCLI(t, "init", "--output", initLibPath, "--json"); code != ExitOK {
		t.Fatalf("init failed: %s", out)
	}
	if info, err := os.Stat(initLibPath); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 on init library file, got info=%v err=%v", info, err)
	}

	// 4. Verify `import-legacy --sync-keychain` respects --identity and XDIAL_HOME, and writes 0600 --output
	legacyPlain := []byte(`{"schemaVersion":3,"profiles":[{"id":"p1","name":"P","profile":{"lines":[{"id":"l1","name":"HK","type":"trojan","trojan_server":"hk.example.com","trojan_port":443,"trojan_password":"pw-sync"}]}}],"scenarios":[{"id":"s1","name":"Main","default_line_id":"l1"}]}`)
	block, err := aes.NewCipher(wantBinKey)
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
	sealed := gcm.Seal(nonce, nonce, legacyPlain, []byte(legacy.LegacyVaultAAD))
	vaultPath := filepath.Join(tmp, "profiles.enc")
	if err := os.WriteFile(vaultPath, sealed, 0o600); err != nil {
		t.Fatal(err)
	}

	var syncedSvc, syncedAcct string
	var syncedCreds model.Credentials
	origSyncFn := keychainSyncFn
	keychainSyncFn = func(service, account string, incoming model.Credentials) *cliError {
		syncedSvc = service
		syncedAcct = account
		syncedCreds = incoming
		return nil
	}
	t.Cleanup(func() { keychainSyncFn = origSyncFn })

	var reloadedIdentity string
	origReloadFn := hostReloadFn
	hostReloadFn = func(identity string, _ bool) (string, string) {
		reloadedIdentity = identity
		return hostReloadDone, ""
	}
	t.Cleanup(func() { hostReloadFn = origReloadFn })

	migratedOut := filepath.Join(tmp, "migrated-out.json")
	code, out, _ := runCLI(t, "--identity", "debug", "import-legacy", "--vault", vaultPath, "--key-hex", hex.EncodeToString(wantBinKey), "--output", migratedOut, "--sync-keychain", "--json")
	if code != ExitOK {
		t.Fatalf("import-legacy --sync-keychain failed: code=%d out=%s", code, out)
	}
	if strings.Contains(out, "pw-sync") {
		t.Fatal("import-legacy leaked secret to stdout")
	}
	if syncedSvc != "com.kafeifei.xdial.v3.credentials" || syncedAcct != "credentials-v3-debug" {
		t.Fatalf("unexpected keychain target for --identity debug: service=%q account=%q", syncedSvc, syncedAcct)
	}
	if len(syncedCreds) != 1 {
		t.Fatalf("expected 1 synced credential, got %+v", syncedCreds)
	}
	if reloadedIdentity != "debug" {
		t.Fatalf("expected the debug host to be asked to reload after --sync-keychain, got %q", reloadedIdentity)
	}
	if info, err := os.Stat(migratedOut); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 on migrated library JSON, got info=%v err=%v", info, err)
	}

	// 5. Verify `doctor` checks library-debug.enc for debug identity, library.enc for release, and library.enc under custom XDIAL_HOME
	fakeHome := filepath.Join(tmp, "fake-home")
	v3Dir := filepath.Join(fakeHome, ".xdial", "v3")
	if err := os.MkdirAll(v3Dir, 0o700); err != nil {
		t.Fatal(err)
	}
	debugLibEnc := filepath.Join(v3Dir, "library-debug.enc")
	if err := os.WriteFile(debugLibEnc, []byte("encrypted-debug"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", fakeHome)

	debugChecks := collectLocalDoctorChecks("debug")
	foundDebugVault := false
	for _, chk := range debugChecks {
		if chk.Name == "library_vault" {
			if chk.Status != "ok" || !strings.Contains(chk.Detail, "library-debug.enc") {
				t.Fatalf("expected debug doctor check to find library-debug.enc ok, got %+v", chk)
			}
			foundDebugVault = true
		}
	}
	if !foundDebugVault {
		t.Fatal("missing library_vault check")
	}

	releaseChecks := collectLocalDoctorChecks("release")
	for _, chk := range releaseChecks {
		if chk.Name == "library_vault" {
			if chk.Status != "warn" || !strings.Contains(chk.Detail, filepath.Join(v3Dir, "library.enc")) {
				t.Fatalf("expected release doctor check to look for library.enc and warn when absent, got %+v", chk)
			}
		}
	}

	customHome := filepath.Join(tmp, "custom-xdial-home")
	if err := os.MkdirAll(customHome, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(customHome, "library.enc"), []byte("custom-enc"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("XDIAL_HOME", customHome)
	customDebugChecks := collectLocalDoctorChecks("debug")
	for _, chk := range customDebugChecks {
		if chk.Name == "library_vault" {
			if chk.Status != "ok" || !strings.Contains(chk.Detail, filepath.Join(customHome, "library.enc")) {
				t.Fatalf("expected custom XDIAL_HOME debug check to use library.enc matching BuildIdentity.libraryFileURL, got %+v", chk)
			}
		}
	}
}
