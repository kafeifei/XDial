package xdialbox

import (
	"encoding/json"
	"maps"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

func TestPreviewOneGeneratedSourceOwners(t *testing.T) {
	empty, err := json.Marshal(model.DefaultLibrary())
	if err != nil {
		t.Fatal(err)
	}
	if got, err := GeneratedSourceOwners(string(empty)); err != nil || got != "{}" {
		t.Fatalf("empty library: %q, %v", got, err)
	}
	if _, err := GeneratedSourceOwners("{"); err == nil {
		t.Fatal("accepted invalid JSON")
	}
	if _, err := GeneratedSourceOwners("{}"); err == nil {
		t.Fatal("accepted invalid library")
	}
	// Preview 1 wrote only the library, credentials and selection. The library
	// by itself must identify both generic groups and their scenario.
	input := []byte("trojan://test@hk.example.org:443?sni=hk.example.org#HK")
	merged, err := ImportSubscriptionToLibrary(string(empty), "{}", input, "文本导入", "", false)
	if err != nil {
		t.Fatal(err)
	}
	var data ImportSubscriptionPayload
	if err := json.Unmarshal([]byte(merged), &data); err != nil {
		t.Fatal(err)
	}
	if len(data.Library.Groups) != 2 || data.ScenarioID == "" {
		t.Fatal("missing default groups or scenario")
	}
	want := map[string]string{"scenarios:" + data.ScenarioID: data.Source.ID}
	for _, g := range data.Library.Groups {
		want["groups:"+g.ID] = data.Source.ID
	}
	raw, err := json.Marshal(data.Library)
	if err != nil {
		t.Fatal(err)
	}
	result, err := GeneratedSourceOwners(string(raw))
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]string
	if err := json.Unmarshal([]byte(result), &got); err != nil {
		t.Fatal(err)
	}
	if !maps.Equal(got, want) {
		t.Fatalf("owners: %v, want %v", got, want)
	}
}
