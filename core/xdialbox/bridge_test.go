package xdialbox

import (
	"encoding/json"
	"os"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

func TestBridgeCompileAndExplain(t *testing.T) {
	// Remove placeholder deps.go if still around? Handled in same package.
	lib := model.DefaultLibrary()
	raw, err := json.Marshal(lib)
	if err != nil {
		t.Fatal(err)
	}
	if err := ValidateLibrary(string(raw)); err != nil {
		t.Fatalf("ValidateLibrary failed: %v", err)
	}

	compiledStr, err := CompileScenario(string(raw), "{}", "default", t.TempDir(), false)
	if err != nil {
		t.Fatalf("CompileScenario failed: %v", err)
	}
	var payload CompileScenarioPayload
	if err := json.Unmarshal([]byte(compiledStr), &payload); err != nil {
		t.Fatalf("unmarshal payload: %v", err)
	}
	if payload.SingBoxJSON == "" {
		t.Fatal("expected non-empty sing_box_json")
	}

	explainStr, err := ExplainTarget(string(raw), "default", "https://example.com/test")
	if err != nil {
		t.Fatalf("ExplainTarget failed: %v", err)
	}
	if explainStr == "" {
		t.Fatal("expected non-empty explain output")
	}

	uriSub := []byte("trojan://secretpass@hk.example.com:443?sni=hk.example.com#HK-Trojan\n")
	subStr, err := ParseSubscription(uriSub, "src-test", "Test Sub", "https://example.com/sub", false)
	if err != nil {
		t.Fatalf("ParseSubscription failed: %v", err)
	}
	if subStr == "" {
		t.Fatal("expected non-empty subscription result")
	}
	_ = os.TempDir()
}
