package com.kafeifei.xdial;

import android.content.Context;
import android.os.SystemClock;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.AtomicFile;

import io.nekohasekai.xdialbox.Xdialbox;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileNotFoundException;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.SocketTimeoutException;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.util.Arrays;
import java.util.HashSet;
import java.util.LinkedHashSet;
import java.util.Set;

import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import javax.net.ssl.HttpsURLConnection;

/** A single encrypted commit for the XDial library, its credentials and the Android selection.
 *  The activity and VPN service share one process. Keep network I/O outside the store lock. */
public final class ProfileStore {
    private ProfileStore() {}

    private static final String KEY = "xdial.library.v1";
    private static final int MAX_BODY = 8 * 1024 * 1024;
    private static final String SCENARIO = "scenario:";
    private static final String TARGET = "target:";

    private static JSONObject empty() throws JSONException {
        JSONObject direct = new JSONObject().put("id", "default").put("name", "默认直连")
                .put("icon", "globe").put("final_line_id", "direct");
        JSONObject settings = new JSONObject().put("active_scenario_id", "default")
                .put("ipv6_mode", "auto").put("remote_dns_server", "1.1.1.1")
                .put("remote_dns_path", "/dns-query").put("update_channel", "stable");
        JSONObject library = new JSONObject().put("schema_version", 1)
                .put("scenarios", new JSONArray().put(direct)).put("settings", settings);
        return new JSONObject().put("library", library).put("credentials", new JSONObject())
                .put("selection", SCENARIO + "default");
    }

    private static SecretKey key(boolean create) throws Exception {
        KeyStore keys = KeyStore.getInstance("AndroidKeyStore");
        keys.load(null);
        SecretKey existing = (SecretKey) keys.getKey(KEY, null);
        if (existing != null || !create) return existing;
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
        generator.init(new KeyGenParameterSpec.Builder(KEY,
                KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build());
        return generator.generateKey();
    }

    private static AtomicFile file(Context context) {
        return new AtomicFile(new File(context.getNoBackupFilesDir(), "library.enc"));
    }

    public static synchronized JSONObject read(Context context) throws Exception {
        AtomicFile file = file(context);
        try {
            byte[] bytes = file.readFully();
            if (bytes.length < 12 + 16) throw new IOException();
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.DECRYPT_MODE, key(false), new GCMParameterSpec(128, bytes, 0, 12));
            byte[] plain = cipher.doFinal(bytes, 12, bytes.length - 12);
            try {
                JSONObject snapshot = new JSONObject(new String(plain, StandardCharsets.UTF_8));
                if (snapshot.getJSONObject("library").getInt("schema_version") != 1) throw new IOException();
                snapshot.getJSONObject("credentials");
                snapshot.getString("selection");
                return snapshot;
            } finally {
                Arrays.fill(plain, (byte) 0);
            }
        } catch (FileNotFoundException e) {
            if (!file.getBaseFile().exists()) return empty();
        } catch (Exception ignored) {
            // Never replace a damaged or temporarily inaccessible profile with an empty library.
        }
        throw new IOException("无法读取本机配置，原文件已保留");
    }

    private static void save(Context context, JSONObject snapshot) throws IOException {
        AtomicFile file = file(context);
        FileOutputStream stream = null;
        try {
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.ENCRYPT_MODE, key(true));
            byte[] iv = cipher.getIV();
            if (iv.length != 12) throw new IOException();
            byte[] plain = snapshot.toString().getBytes(StandardCharsets.UTF_8);
            byte[] encrypted;
            try {
                encrypted = cipher.doFinal(plain);
            } finally {
                Arrays.fill(plain, (byte) 0);
            }
            stream = file.startWrite();
            stream.write(iv);
            stream.write(encrypted);
            stream.getFD().sync();
            file.finishWrite(stream);
        } catch (Exception e) {
            if (stream != null) file.failWrite(stream);
            throw new IOException("保存配置失败，请检查可用空间后重试");
        }
    }

    public static synchronized void clear(Context context) throws Exception {
        file(context).delete();
        if (file(context).getBaseFile().exists()) throw new IOException("清除配置失败");
        KeyStore keys = KeyStore.getInstance("AndroidKeyStore");
        keys.load(null);
        keys.deleteEntry(KEY);
    }

    private static JSONArray objects(JSONObject library, String field) {
        JSONArray value = library.optJSONArray(field);
        return value != null ? value : new JSONArray();
    }

    private static JSONObject find(JSONObject library, String field, String id) {
        JSONArray array = objects(library, field);
        for (int i = 0; i < array.length(); i++) {
            JSONObject item = array.optJSONObject(i);
            if (id.equals(item.optString("id"))) return item;
        }
        return null;
    }

    // Mirror EffectiveGroupMembers and the compiler's disabled-line filter. Never materialize
    // these implicit members back into the stored group: they must follow subscription changes.
    public static JSONArray members(JSONObject library, JSONObject group) {
        Set<String> ids = new LinkedHashSet<>();
        String source = group.optString("follow_source_id");
        JSONArray explicit = objects(group, "members");
        for (int i = 0; i < explicit.length(); i++) ids.add(explicit.optString(i));
        JSONArray lines = objects(library, "lines");
        for (int i = 0; i < lines.length(); i++) {
            JSONObject line = lines.optJSONObject(i);
            if (!line.optBoolean("enabled", true)) {
                ids.remove(line.optString("id"));
            } else if (!source.isEmpty() && source.equals(line.optString("source_id"))) {
                if ("urltest".equals(group.optString("mode")) &&
                        ("openconnect".equals(line.optString("type")) || "tailscale".equals(line.optString("type")))) continue;
                ids.add(line.optString("id"));
            }
        }
        return new JSONArray(ids);
    }

    public static synchronized void chooseMember(Context context, String groupID, String memberID) throws Exception {
        JSONObject snapshot = read(context);
        JSONObject library = snapshot.getJSONObject("library");
        JSONObject group = find(library, "groups", groupID);
        if (group != null && "selector".equals(group.optString("mode"))) {
            JSONArray candidates = members(library, group);
            for (int i = 0; i < candidates.length(); i++) {
                if (memberID.equals(candidates.getString(i))) {
                    group.put("selected", memberID);
                    save(context, snapshot);
                    return;
                }
            }
        }
        throw new IOException("此成员不可用，请重新选择");
    }

    private static void applySelection(JSONObject snapshot, String selection) throws Exception {
        JSONObject library = snapshot.getJSONObject("library");
        if (selection.startsWith(SCENARIO)) {
            String id = selection.substring(SCENARIO.length());
            if (find(library, "scenarios", id) == null) throw new IOException("场景不存在，请重新选择");
            library.getJSONObject("settings").put("active_scenario_id", id);
        } else if (selection.startsWith(TARGET)) {
            String id = selection.substring(TARGET.length());
            JSONObject line = find(library, "lines", id);
            JSONObject group = find(library, "groups", id);
            if ((line == null || !line.optBoolean("enabled", true)) &&
                    (group == null || members(library, group).length() == 0)) {
                throw new IOException("当前出口已不可用，请重新选择");
            }
        } else {
            throw new IOException("请先选择场景或出口");
        }
        snapshot.put("selection", selection);
    }

    public static synchronized void select(Context context, String selection) throws Exception {
        JSONObject snapshot = read(context);
        applySelection(snapshot, selection);
        save(context, snapshot);
    }

    public static String compile(Context context) throws Exception {
        JSONObject snapshot = read(context);
        String selected = snapshot.getString("selection");
        applySelection(snapshot, selected);
        JSONObject library = snapshot.getJSONObject("library");
        String id;
        if (selected.startsWith(TARGET)) {
            // A one-off global exit is a normal scenario in the compiler's private snapshot only.
            id = "android-global";
            JSONObject global = new JSONObject().put("id", id).put("name", "全局")
                    .put("final_line_id", selected.substring(TARGET.length()));
            library.put("scenarios", new JSONArray().put(global));
            library.getJSONObject("settings").put("active_scenario_id", id);
        } else {
            id = selected.substring(SCENARIO.length());
        }
        try {
            String payload = Xdialbox.compileScenario(library.toString(),
                    snapshot.getJSONObject("credentials").toString(), id,
                    context.getNoBackupFilesDir().getAbsolutePath(), false);
            return new JSONObject(payload).getString("sing_box_json");
        } catch (Exception e) {
            throw new IOException("当前配置无法连接，请检查线路和凭据或换一个出口");
        }
    }

    // A single HTTPS link fetches a subscription. Authenticated HTTP(S) proxy URIs are
    // passed unchanged to the core, as are URI lists, Base64, Clash and Surge text.
    public static String add(Context context, String name, String textOrUrl) throws Exception {
        String text = textOrUrl.trim();
        if (text.isEmpty()) throw new IOException("请填写订阅链接或节点内容");
        String link = "";
        if (!text.contains("\n") && !text.contains("\r") &&
                (text.regionMatches(true, 0, "https://", 0, 8) ||
                 text.regionMatches(true, 0, "http://", 0, 7))) {
            URL url = parseURL(text);
            if (url.getUserInfo() == null && ("https".equals(url.getProtocol()) ||
                    url.getQuery() != null || url.getPath().length() > 1)) link = text;
        }
        byte[] content = link.isEmpty() ? text.getBytes(StandardCharsets.UTF_8) : download(link);
        return merge(context, name.trim(), link, content, null);
    }

    public static String refresh(Context context, String sourceID) throws Exception {
        JSONObject source = find(read(context).getJSONObject("library"), "sources", sourceID);
        if (source == null || source.optString("url").isEmpty()) throw new IOException("此来源没有订阅链接");
        String link = source.getString("url");
        return merge(context, source.getString("name"), link, download(link), sourceID);
    }

    private static String sourceName(JSONObject library, String name, String url) throws IOException {
        JSONArray sources = objects(library, "sources");
        Set<String> names = new HashSet<>();
        for (int i = 0; i < sources.length(); i++) {
            JSONObject current = sources.optJSONObject(i);
            if (!url.isEmpty() && url.equals(current.optString("url"))) return current.optString("name");
            names.add(current.optString("name"));
        }
        if (!name.isEmpty()) {
            if (names.contains(name)) throw new IOException("已有同名来源，请换个名称或刷新原订阅");
            return name;
        }
        String base = url.isEmpty() ? "文本导入" : parseURL(url).getHost();
        String candidate = base;
        for (int i = 2; names.contains(candidate); i++) candidate = base + " " + i;
        return candidate;
    }

    private static synchronized String merge(Context context, String name, String url, byte[] content, String sourceID)
            throws Exception {
        if (content.length == 0) throw new IOException("订阅内容为空");
        if (content.length > MAX_BODY) throw new IOException("订阅内容超过 8 MB");
        JSONObject previous = read(context);
        JSONObject library = previous.getJSONObject("library");
        String credentials = previous.getJSONObject("credentials").toString();
        boolean refresh = sourceID != null;
        if (refresh) {
            JSONObject current = find(library, "sources", sourceID);
            if (current == null || !url.equals(current.optString("url"))) throw new IOException("来源已更改，请重试");
        } else {
            name = sourceName(library, name, url);
        }
        JSONObject payload;
        try {
            String merged = refresh
                    ? Xdialbox.refreshSubscription(library.toString(), credentials, sourceID, content)
                    : Xdialbox.importSubscriptionToLibrary(library.toString(), credentials, content, name, url, false);
            payload = new JSONObject(merged);
        } catch (Exception e) {
            // Parser diagnostics can include submitted URIs. Never pass them through to the UI.
            throw new IOException("无法导入，请检查链接或内容是否为 Clash、Surge、节点链接或 Base64 订阅");
        }
        if (!refresh) sourceID = payload.getJSONObject("source").getString("id");
        JSONObject updated = payload.getJSONObject("library");
        JSONArray lines = objects(updated, "lines");
        String first = null;
        int count = 0;
        for (int i = 0; i < lines.length(); i++) {
            JSONObject line = lines.getJSONObject(i);
            if (sourceID.equals(line.optString("source_id")) && line.optBoolean("enabled", true)) {
                if (first == null) first = line.getString("id");
                count++;
            }
        }
        if (first == null) throw new IOException("未找到可用线路，原配置已保留");

        JSONObject snapshot = new JSONObject().put("library", updated).put("credentials",
                payload.optJSONObject("credentials") != null ? payload.getJSONObject("credentials") : new JSONObject());
        String selection = previous.getString("selection");
        if (!refresh) {
            String id = payload.optString("scenario_id");
            JSONObject scenario = find(updated, "scenarios", id);
            // An import with no usable scenario must not silently activate the default direct route.
            selection = scenario != null && !isDirect(updated, scenario.optString("final_line_id"))
                    ? SCENARIO + id : TARGET + first;
        } else if (!isDirect(library, exit(library, selection)) && isDirect(updated, exit(updated, selection))) {
            throw new IOException("刷新会将当前出口改成直连，请先换一个出口");
        }
        applySelection(snapshot, selection);
        save(context, snapshot);
        int warnings = objects(payload, "warnings").length();
        String message = refresh ? "已刷新「" + name + "」" : "已导入 " + count + " 条可用线路";
        return warnings == 0 ? message : message + "，有 " + warnings + " 条警告";
    }

    private static String exit(JSONObject library, String selection) {
        if (selection.startsWith(TARGET)) return selection.substring(TARGET.length());
        JSONObject scenario = find(library, "scenarios", selection.substring(SCENARIO.length()));
        return scenario == null ? "" : scenario.optString("final_line_id");
    }

    // The Go merger has already rejected cycles. A selector whose chosen member is unavailable
    // falls back to the first enabled member, just as in compilerState.buildOutboundsAndEndpoints.
    private static boolean isDirect(JSONObject library, String target) {
        while (!target.isEmpty() && !"direct".equals(target)) {
            JSONObject group = find(library, "groups", target);
            if (group == null || !"selector".equals(group.optString("mode"))) return false;
            JSONArray ids = members(library, group);
            if (ids.length() == 0) return true;
            String selected = group.optString("selected");
            target = ids.optString(0);
            for (int i = 0; i < ids.length(); i++) {
                if (selected.equals(ids.optString(i))) {
                    target = selected;
                    break;
                }
            }
        }
        return true;
    }

    private static URL parseURL(String value) throws IOException {
        try {
            URL url = new URL(value);
            if (!url.getHost().isEmpty()) return url;
        } catch (Exception ignored) {}
        throw new IOException("订阅链接无效");
    }

    private static byte[] download(String link) throws IOException {
        URL url = parseURL(link);
        long deadline = SystemClock.elapsedRealtime() + 120_000;
        for (int redirect = 0; redirect <= 5; redirect++) {
            if (!"https".equals(url.getProtocol()) || url.getUserInfo() != null) {
                throw new IOException("请使用 HTTPS 订阅链接");
            }
            HttpsURLConnection connection = null;
            try {
                connection = (HttpsURLConnection) url.openConnection();
                connection.setInstanceFollowRedirects(false);
                connection.setUseCaches(false);
                connection.setConnectTimeout(15_000);
                connection.setReadTimeout(25_000);
                connection.setRequestProperty("User-Agent", "XDial/3 Android Clash");
                int status = connection.getResponseCode();
                if (status == 301 || status == 302 || status == 303 || status == 307 || status == 308) {
                    url = new URL(url, connection.getHeaderField("Location"));
                    continue;
                }
                if (status < 200 || status > 299) throw new DownloadFailure("服务器返回 " + status);
                try (InputStream input = connection.getInputStream();
                     ByteArrayOutputStream output = new ByteArrayOutputStream()) {
                    byte[] buffer = new byte[16384];
                    int n;
                    while ((n = input.read(buffer)) != -1) {
                        if (SystemClock.elapsedRealtime() > deadline) throw new SocketTimeoutException();
                        if (output.size() + n > MAX_BODY) throw new DownloadFailure("订阅内容超过 8 MB");
                        output.write(buffer, 0, n);
                    }
                    return output.toByteArray();
                }
            } catch (DownloadFailure e) {
                throw e;
            } catch (SocketTimeoutException e) {
                throw new IOException("订阅下载超时，请稍后重试");
            } catch (Exception e) {
                throw new IOException("无法连接订阅服务器，请检查网络和链接");
            } finally {
                if (connection != null) connection.disconnect();
            }
        }
        throw new IOException("订阅链接重定向次数过多");
    }

    private static final class DownloadFailure extends IOException {
        private static final long serialVersionUID = 1L;
        DownloadFailure(String message) { super(message); }
    }
}
