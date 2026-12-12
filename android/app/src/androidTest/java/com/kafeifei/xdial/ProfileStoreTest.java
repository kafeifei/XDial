package com.kafeifei.xdial;

import android.content.Context;
import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;
import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.After;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Arrays;

import static org.junit.Assert.*;

/** Uses a disposable Android sandbox, real Keystore and the same native core as the app. */
@RunWith(AndroidJUnit4.class)
public final class ProfileStoreTest {
    private Context app;
    private File encrypted;

    @Before public void requireEmptyDebugApp() {
        Context target = InstrumentationRegistry.getInstrumentation().getTargetContext();
        assertEquals("com.kafeifei.xdial.debug", target.getPackageName());
        encrypted = new File(target.getNoBackupFilesDir(), "library.enc");
        assertFalse("Use a fresh debug install", encrypted.exists());
        assertFalse(new File(target.getNoBackupFilesDir(), "tailscale").exists());
        app = target;
    }

    @After public void cleanUp() throws Exception {
        if (app != null) ProfileStore.clear(app);
    }

    private JSONObject snapshot() throws Exception { return ProfileStore.read(app); }
    private JSONObject library() throws Exception { return snapshot().getJSONObject("library"); }
    private JSONObject item(String key, int i) throws Exception { return library().getJSONArray(key).getJSONObject(i); }
    private JSONObject line(String name) throws Exception {
        return new JSONObject().put("type", "socks").put("name", name)
                .put("server", "proxy.example.org").put("server_port", 1080).put("username", "guest");
    }
    private interface Edit { void run() throws Exception; }
    private void rejected(Edit edit) throws Exception {
        byte[] before = Files.readAllBytes(encrypted.toPath());
        try { edit.run(); fail("Unexpected write"); } catch (IOException expected) {
            assertFalse(expected.getMessage().contains("test-secret"));
        }
        assertArrayEquals(before, Files.readAllBytes(encrypted.toPath()));
    }

    @Test public void keepReplaceClearAndProtectPasswords() throws Exception {
        ProfileStore.upsert(app, "lines", line("示例"), "test-secret");
        assertFalse(new String(Files.readAllBytes(encrypted.toPath()), StandardCharsets.UTF_8).contains("test-secret"));
        JSONObject line = item("lines", 0);
        String id = line.getString("id");
        assertEquals("target:" + id, snapshot().getString("selection"));
        ProfileStore.upsert(app, "lines", line.put("name", "备用"), "");
        assertTrue(ProfileStore.compile(app).contains("test-secret"));
        rejected(() -> ProfileStore.upsert(app, "lines", line.put("server", "other.example.org"), ""));
        ProfileStore.upsert(app, "lines", line, "new-secret");
        assertFalse(snapshot().toString().contains("test-secret"));
        assertTrue(ProfileStore.compile(app).contains("new-secret"));
        ProfileStore.upsert(app, "lines", item("lines", 0), null);
        assertEquals(0, snapshot().getJSONObject("credentials").length());
        assertFalse(ProfileStore.compile(app).contains("new-secret"));
        rejected(() -> ProfileStore.remove(app, "lines", id));
        ProfileStore.select(app, "scenario:default");
        ProfileStore.remove(app, "lines", id);
        assertEquals(0, library().getJSONArray("lines").length());
        rejected(() -> ProfileStore.upsert(app, "lines", line, ""));
        rejected(() -> ProfileStore.remove(app, "scenarios", "default"));
    }

    @Test public void changingSecuritySettingsRequiresNewCredentials() throws Exception {
        JSONObject tls = new JSONObject().put("enabled", true).put("server_name", "example.org");
        ProfileStore.upsert(app, "lines", line("TLS").put("type", "anytls").put("tls", tls), "test-secret");
        JSONObject line = item("lines", 0);
        line.getJSONObject("tls").put("insecure", true);
        rejected(() -> ProfileStore.upsert(app, "lines", line, ""));
        line.getJSONObject("tls").put("insecure", false).put("server_name", "other.example.org");
        rejected(() -> ProfileStore.upsert(app, "lines", line, ""));
        line.getJSONObject("tls").put("server_name", "example.org").put("reality",
                new JSONObject().put("enabled", true).put("public_key", "new-key"));
        rejected(() -> ProfileStore.upsert(app, "lines", line, ""));
        line.getJSONObject("tls").remove("reality");
        line.put("transport", new JSONObject().put("type", "ws").put("headers",
                new JSONObject().put("HOST", "other.example.org")));
        rejected(() -> ProfileStore.upsert(app, "lines", line, ""));
        assertTrue(ProfileStore.compile(app).contains("test-secret"));
    }

    @Test public void tuicUuidAndPasswordSurviveIndependentEdits() throws Exception {
        String id = "98722222-0000-4a16-8421-8649fff11111";
        JSONObject draft = line("测试").put("type", "tuic").put("tls", new JSONObject().put("enabled", true));
        ProfileStore.upsert(app, "lines", draft, id, "");
        assertTrue(ProfileStore.compile(app).contains(id));
        assertFalse(item("lines", 0).has("uuid"));
        ProfileStore.upsert(app, "lines", item("lines", 0), "", "test-secret");
        assertEquals(id, item("lines", 0).getString("uuid"));
        assertTrue(ProfileStore.compile(app).contains("test-secret"));
        rejected(() -> ProfileStore.upsert(app, "lines",
                item("lines", 0).put("server", "other.example.org"), id, ""));
        ProfileStore.upsert(app, "lines", item("lines", 0).put("name", "新名"), "", "");
        assertTrue(ProfileStore.compile(app).contains("test-secret"));
        ProfileStore.upsert(app, "lines", item("lines", 0), "", null);
        assertTrue(ProfileStore.compile(app).contains(id));
        assertFalse(snapshot().toString().contains("test-secret"));
        assertFalse(item("lines", 0).has("uuid"));
        assertEquals(1, snapshot().getJSONObject("credentials").length());
    }

    @Test public void wireGuardKeepsOtherPeersAndRequiresExplicitPskChange() throws Exception {
        String key = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=";
        String psk = "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=";
        JSONObject first = new JSONObject().put("server", "192.0.2.1").put("server_port", 51820)
                .put("public_key", "AwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwM=")
                .put("allowed_ips", new JSONArray().put("0.0.0.0/0"));
        JSONObject second = new JSONObject().put("server", "192.0.2.2").put("server_port", 51820)
                .put("public_key", "BAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ=")
                .put("allowed_ips", new JSONArray().put("192.168.50.0/24"));
        JSONObject wg = new JSONObject().put("local_address", new JSONArray().put("10.7.0.2/32"))
                .put("peers", new JSONArray().put(first).put(second));
        ProfileStore.upsert(app, "lines", new JSONObject().put("name", "工作")
                .put("type", "wireguard").put("wireguard", wg), key, psk);
        JSONObject line = item("lines", 0);
        assertTrue(ProfileStore.compile(app).contains(psk));
        JSONArray peers = line.getJSONObject("wireguard").getJSONArray("peers");
        peers.getJSONObject(0).put("server_port", 51821);
        rejected(() -> ProfileStore.upsert(app, "lines", line, "", ""));
        peers.getJSONObject(1).put("server", "192.0.2.3");
        ProfileStore.upsert(app, "lines", line, "", null);
        assertTrue(ProfileStore.compile(app).contains(key));
        assertFalse(ProfileStore.compile(app).contains(psk));
        assertEquals("192.0.2.2", item("lines", 0).getJSONObject("wireguard")
                .getJSONArray("peers").getJSONObject(1).getString("server"));
    }

    @Test public void invalidCipherCannotReplaceWorkingProfile() throws Exception {
        ProfileStore.upsert(app, "lines", line("可用"), "test-secret");
        rejected(() -> ProfileStore.upsert(app, "lines", line("错误").put("type", "shadowsocks")
                .put("method", "invalid-test-cipher"), "irrelevant"));
        assertTrue(ProfileStore.compile(app).contains("test-secret"));
    }

    @Test public void routingAndExplainUseSameSelectionAndReferences() throws Exception {
        ProfileStore.upsert(app, "lines", line("主线"), "test-secret");
        String id = item("lines", 0).getString("id");
        ProfileStore.upsert(app, "groups", new JSONObject().put("name", "手选").put("mode", "selector")
                .put("members", new JSONArray().put(id).put("direct")), "");
        JSONObject group = item("groups", 0);
        String gid = group.getString("id");
        ProfileStore.chooseMember(app, gid, id);
        rejected(() -> ProfileStore.chooseMember(app, gid, "missing"));
        rejected(() -> ProfileStore.upsert(app, "groups", group.put("members", new JSONArray().put(gid)), ""));
        ProfileStore.upsert(app, "rule_sets", new JSONObject().put("name", "测试域名").put("kind", "inline")
                .put("domain_suffixes", new JSONArray().put("example.org")), "");
        String rid = item("rule_sets", 0).getString("id");
        JSONObject rule = new JSONObject().put("rule_set_id", rid).put("line_id", gid);
        ProfileStore.upsert(app, "scenarios", new JSONObject().put("name", "分流").put("final_line_id", "direct")
                .put("rules", new JSONArray().put(rule)), "");
        String scene = "scenario:" + item("scenarios", 1).getString("id");
        ProfileStore.select(app, scene);
        assertEquals(gid, ProfileStore.explain(app, "https://www.example.org").getString("selected_line_id"));
        assertEquals("direct", ProfileStore.explain(app, "example.net").getString("selected_line_id"));
        assertTrue(ProfileStore.compile(app).contains("example.org"));
        rejected(() -> ProfileStore.remove(app, "rule_sets", rid));
        rejected(() -> ProfileStore.remove(app, "groups", gid));
        rejected(() -> ProfileStore.remove(app, "lines", id));
        ProfileStore.select(app, "target:" + id);
        assertEquals(id, ProfileStore.explain(app, "example.net").getString("selected_line_id"));
        assertEquals(2, library().getJSONArray("scenarios").length());
        ProfileStore.settings(app, new JSONObject().put("ipv6_mode", "ipv4_only").put("remote_dns_server", "1.0.0.1"));
        assertTrue(ProfileStore.compile(app).contains("1.0.0.1"));
        rejected(() -> ProfileStore.settings(app, new JSONObject().put("ipv6_mode", "unknown")));
    }

    private static final String CLASH = "proxies:\n"
            + "  - { name: Test, type: socks5, server: proxy.example.org, port: 1080, username: user, password: test-secret }\n"
            + "proxy-groups:\n  - { name: Select, type: select, proxies: [Test, DIRECT] }\n"
            + "rules:\n  - DOMAIN-SUFFIX,example.org,Select\n  - MATCH,DIRECT\n";

    @Test public void renamingSourceDoesNotFreeItsOriginalIdentity() throws Exception {
        ProfileStore.add(app, "", CLASH, false);
        String name = item("sources", 0).getString("name");
        String original = item("sources", 0).getString("id");
        String selection = snapshot().getString("selection");
        ProfileStore.upsert(app, "sources", item("sources", 0).put("name", "旧资料"), "");
        String other = CLASH.replace("test-secret", "second-secret");
        rejected(() -> ProfileStore.add(app, name, other, false));
        ProfileStore.add(app, "", other, false);
        assertEquals(2, library().getJSONArray("sources").length());
        assertEquals(original, item("sources", 0).getString("id"));
        assertNotEquals(original, item("sources", 1).getString("id"));
        assertTrue(ProfileStore.compile(app).contains("second-secret"));
        ProfileStore.select(app, selection);
        assertTrue(ProfileStore.compile(app).contains("test-secret"));
    }

    @Test public void disablingMemberCannotSilentlyRouteAnActiveRuleDirect() throws Exception {
        ProfileStore.add(app, "原线路", CLASH, false);
        assertTrue(snapshot().getString("selection").startsWith("scenario:"));
        String group = item("groups", 0).getString("id");
        ProfileStore.chooseMember(app, group, item("lines", 0).getString("id"));
        rejected(() -> ProfileStore.upsert(app, "lines", item("lines", 0).put("enabled", false), ""));
        assertTrue(ProfileStore.compile(app).contains("test-secret"));
    }

    @Test public void rejectInvalidIntervalsBeforeSaving() throws Exception {
        ProfileStore.upsert(app, "lines", line("主线"), "test-secret");
        JSONObject group = new JSONObject().put("name", "测速").put("mode", "urltest")
                .put("members", new JSONArray().put(item("lines", 0).getString("id"))).put("interval", "-1s");
        rejected(() -> ProfileStore.upsert(app, "groups", group, ""));
        JSONObject rules = new JSONObject().put("name", "外部").put("kind", "remote")
                .put("url", "https://example.org/list.srs").put("update_interval", "nonsense");
        rejected(() -> ProfileStore.upsert(app, "rule_sets", rules, ""));
        ProfileStore.upsert(app, "rule_sets", rules.put("update_interval", "1d"), "");
    }

    @Test public void importRefreshDeleteAndPreserveManualObjects() throws Exception {
        ProfileStore.add(app, "来源", CLASH, false);
        String id = item("sources", 0).getString("id");
        assertEquals("scenario:" + item("scenarios", 1).getString("id"), snapshot().getString("selection"));
        assertFalse(ProfileStore.explain(app, "example.org").getBoolean("is_fallback"));
        rejected(() -> ProfileStore.replaceSource(app, id, "bad-content/test-secret"));
        ProfileStore.upsert(app, "lines", item("lines", 0).put("name", "保留名称"), "");
        ProfileStore.replaceSource(app, id, CLASH.replace("test-secret", "rotated"));
        assertEquals("保留名称", item("lines", 0).getString("name"));
        assertTrue(ProfileStore.compile(app).contains("rotated"));
        assertFalse(snapshot().toString().contains("test-secret"));
        ProfileStore.upsert(app, "lines", line("手工"), "unrelated");
        rejected(() -> ProfileStore.remove(app, "sources", id));
        ProfileStore.select(app, "scenario:default");
        ProfileStore.remove(app, "sources", id);
        JSONObject lib = library();
        assertEquals(1, lib.getJSONArray("scenarios").length());
        assertEquals(0, lib.getJSONArray("groups").length());
        assertEquals(0, lib.getJSONArray("rule_sets").length());
        assertEquals(1, lib.getJSONArray("lines").length());
        assertEquals(1, snapshot().getJSONObject("credentials").length());
        assertEquals("手工", item("lines", 0).getString("name"));
    }

    @Test public void linesOnlyAndBadInputKeepWorkingRoute() throws Exception {
        ProfileStore.add(app, "仅线路", CLASH, true);
        assertEquals(1, library().getJSONArray("scenarios").length());
        assertTrue(snapshot().getString("selection").startsWith("target:"));
        rejected(() -> ProfileStore.add(app, "失败", "http://example.org/test-secret", false));
        rejected(() -> ProfileStore.select(app, "target:unknown"));
        rejected(() -> ProfileStore.add(app, "仅线路", CLASH, false));
        assertTrue(ProfileStore.compile(app).contains("test-secret"));
    }

    @Test public void tailscaleLoginNeverAltersTheChosenRoute() throws Exception {
        ProfileStore.upsert(app, "lines", line("主线"), "");
        String before = snapshot().getString("selection");
        ProfileStore.upsert(app, "lines", new JSONObject().put("type", "tailscale").put("name", "设备"), "");
        String id = item("lines", 1).getString("id");
        JSONObject config = new JSONObject(ProfileStore.compileLogin(app, id));
        assertTrue(config.optJSONArray("inbounds") == null || config.getJSONArray("inbounds").length() == 0);
        assertEquals("tailscale", config.getJSONArray("endpoints").getJSONObject(0).getString("type"));
        assertEquals(before, snapshot().getString("selection"));
        File folder = new File(app.getNoBackupFilesDir(), "tailscale/" + id);
        assertTrue(folder.isDirectory() || folder.mkdirs());
        Files.write(new File(folder, "test").toPath(), new byte[]{1});
        ProfileStore.remove(app, "lines", id);
        assertFalse(folder.exists());
    }

    @Test public void damagedLibraryIsNotReplaced() throws Exception {
        ProfileStore.upsert(app, "lines", line("主线"), "test-secret");
        byte[] data = Files.readAllBytes(encrypted.toPath());
        Files.write(encrypted.toPath(), Arrays.copyOf(data, data.length - 1));
        rejected(() -> ProfileStore.read(app));
        rejected(() -> ProfileStore.upsert(app, "lines", line("覆盖"), ""));
    }
}
