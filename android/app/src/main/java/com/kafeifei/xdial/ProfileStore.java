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
import java.nio.file.Files;
import java.security.KeyStore;
import java.util.Arrays;
import java.util.HashSet;
import java.util.Iterator;
import java.util.LinkedHashSet;
import java.util.Set;
import java.util.UUID;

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
        eraseState(new File(context.getNoBackupFilesDir(), "tailscale"));
    }

    private static void eraseState(File file) throws IOException {
        // Never follow a link out of this app's state directory.
        try {
            if (!Files.isSymbolicLink(file.toPath()) && file.isDirectory()) {
                File[] entries = file.listFiles();
                if (entries == null) throw new IOException();
                for (File entry : entries) eraseState(entry);
            }
            Files.deleteIfExists(file.toPath());
        } catch (IOException e) {
            throw new IOException("配置已更新，但未能清除设备登录状态");
        }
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

    private static final String[] COLLECTIONS = {"sources", "lines", "groups", "rule_sets", "scenarios"};

    private static void editable(String field, String id) throws IOException {
        if (!Arrays.asList(COLLECTIONS).contains(field)) throw new IOException("无法修改此项");
        if ("scenarios".equals(field) && "default".equals(id)) throw new IOException("默认直连场景不能修改");
    }

    private static void validate(JSONObject library, boolean removing) throws IOException {
        try {
            Xdialbox.validateLibrary(library.toString());
        } catch (Exception e) {
            // A Go error may contain values from an untrusted subscription. Only expose our copy.
            if (removing) throw new IOException("还有其他配置在使用，请先更换相关线路、组或规则");
            String reason = String.valueOf(e.getMessage());
            if (reason.contains("循环")) throw new IOException("线路或线路组不能相互引用");
            if (reason.contains("已停用") || reason.contains("没有可用"))
                throw new IOException("场景仍在使用，请先更换出口或启用线路");
            if (reason.contains("规则集") || reason.contains("rule_sets"))
                throw new IOException("请检查规则集的条件、网段、端口或链接");
            if (reason.contains("OpenConnect") || reason.contains("Tailscale"))
                throw new IOException("请检查网关地址，同一场景只能使用一个同类企业网络");
            throw new IOException("保存失败，请检查服务器、线路组成员和场景规则");
        }
    }

    private static void collectRefs(Object value, Set<String> refs) throws JSONException {
        if (value instanceof JSONArray) {
            JSONArray array = (JSONArray) value;
            for (int i = 0; i < array.length(); i++) collectRefs(array.get(i), refs);
        } else if (value instanceof JSONObject) {
            JSONObject object = (JSONObject) value;
            for (Iterator<String> it = object.keys(); it.hasNext();) {
                String key = it.next();
                if (key.endsWith("_ref")) refs.add(object.optString(key));
                else if (!"extra".equals(key)) collectRefs(object.get(key), refs);
            }
        }
    }

    private static void pruneCredentials(JSONObject snapshot) throws JSONException {
        Set<String> refs = new HashSet<>();
        collectRefs(objects(snapshot.getJSONObject("library"), "lines"), refs);
        JSONObject secrets = snapshot.getJSONObject("credentials");
        for (Iterator<String> it = secrets.keys(); it.hasNext();) {
            if (!refs.contains(it.next())) it.remove();
        }
    }

    private static JSONObject options(JSONObject line, String name) {
        JSONObject value = line.optJSONObject(name);
        return value == null ? new JSONObject() : value;
    }

    private static boolean differs(JSONObject a, JSONObject b, String... keys) {
        for (String key : keys) if (!a.optString(key).equals(b.optString(key))) return true;
        return false;
    }

    private static String hostHeader(JSONObject transport) {
        JSONObject headers = options(transport, "headers");
        for (Iterator<String> it = headers.keys(); it.hasNext();) {
            String key = it.next();
            if ("host".equalsIgnoreCase(key)) return headers.optString(key);
        }
        return "";
    }

    private static boolean identityChanged(JSONObject old, JSONObject line) {
        if (differs(old, line, "server", "server_port", "username", "method", "security") ||
                old.optInt("alter_id") != line.optInt("alter_id")) return true;
        JSONObject a = options(old, "tls"), b = options(line, "tls");
        JSONObject ar = options(a, "reality"), br = options(b, "reality");
        JSONObject at = options(old, "transport"), bt = options(line, "transport");
        return differs(a, b, "server_name", "certificate_pem")
                || a.optBoolean("enabled") && !b.optBoolean("enabled")
                || !a.optBoolean("insecure") && b.optBoolean("insecure")
                || ar.optBoolean("enabled") != br.optBoolean("enabled")
                || differs(ar, br, "public_key", "short_id")
                || differs(at, bt, "type", "host", "path", "service_name")
                || !hostHeader(at).equals(hostHeader(bt))
                || !options(old, "openconnect").optString("auth_group")
                        .equals(options(line, "openconnect").optString("auth_group"))
                || !options(old, "tailscale").optString("control_url")
                        .equals(options(line, "tailscale").optString("control_url"));
    }

    private static void putSecret(JSONObject target, String key, String value, JSONObject secrets)
            throws JSONException {
        if (value == null || value.isEmpty()) {
            target.remove(key);
            return;
        }
        String ref = "secret-" + UUID.randomUUID();
        target.put(key, ref);
        secrets.put(ref, value);
    }

    private static void prepareWireGuard(JSONObject old, JSONObject line, String secret, String psk,
                                         JSONObject secrets) throws Exception {
        JSONObject before = old == null ? new JSONObject() : options(old, "wireguard");
        JSONObject wg = line.getJSONObject("wireguard");
        JSONArray peers = wg.getJSONArray("peers"), prior = objects(before, "peers");
        if (peers.length() == 0) throw new IOException("请填写 WireGuard 对端");
        if (old != null && prior.length() != peers.length()) throw new IOException("对端已改变，请重新打开线路");
        JSONObject first = peers.getJSONObject(0);
        if (old != null) {
            JSONObject original = prior.getJSONObject(0);
            if (differs(before, wg, "private_key_ref") || differs(original, first, "pre_shared_key_ref"))
                throw new IOException("密钥已改变，请重新打开线路");
            if (differs(original, first, "server", "server_port", "public_key")
                    && !original.optString("pre_shared_key_ref").isEmpty() && "".equals(psk))
                throw new IOException("对端已改变，请重填预共享密钥或选择不再使用");
            // The editor only owns the first peer. Never persist a stale copy of the others.
            for (int i = 1; i < prior.length(); i++) peers.put(i, prior.get(i));
        }
        if (!"".equals(secret)) putSecret(wg, "private_key_ref", secret == null ? null : secret.trim(), secrets);
        if (!"".equals(psk)) putSecret(first, "pre_shared_key_ref", psk == null ? null : psk.trim(), secrets);
        if (secrets.optString(wg.optString("private_key_ref")).isEmpty())
            throw new IOException("请填写 WireGuard 私钥");
    }

    private static void prepareTuic(JSONObject old, JSONObject line, String uuid, String password,
                                    JSONObject secrets) throws Exception {
        JSONObject previous = old == null ? new JSONObject() : old;
        String saved = previous.optString("uuid");
        String prior = secrets.optString(previous.optString("credential_ref"));
        String priorUUID = saved.isEmpty() ? prior : saved;
        String priorPassword = saved.isEmpty() ? "" : prior;
        if (old != null && differs(old, line, "credential_ref", "uuid"))
            throw new IOException("凭据已改变，请重新打开线路");
        if (old != null && identityChanged(old, line) &&
                ("".equals(uuid) || "".equals(password) && !priorPassword.isEmpty()))
            throw new IOException("服务器或认证设置有变，请重新填写凭据");
        if (uuid == null) throw new IOException("请填写 UUID");
        String id = uuid.isEmpty() ? priorUUID : uuid.trim();
        if (id.isEmpty()) throw new IOException("请填写 UUID");
        if (!id.equals(priorUUID) && !priorPassword.isEmpty() && "".equals(password))
            throw new IOException("UUID 已改变，请重填密码或选择不再使用");
        if (!id.equals(priorUUID) || !"".equals(password)) {
            String pwd = "".equals(password) ? priorPassword : password;
            boolean hasPassword = pwd != null && !pwd.isEmpty();
            // The shared compiler reads credential_ref as UUID only when uuid is absent.
            if (hasPassword) line.put("uuid", id);
            else line.remove("uuid");
            putSecret(line, "credential_ref", hasPassword ? pwd : id, secrets);
        }
    }

    // Empty means keep. A null is sent only after the user explicitly asks to clear a secret.
    private static void prepareLine(JSONObject old, JSONObject line, String secret, String secondary, JSONObject secrets)
            throws Exception {
        String type = line.getString("type");
        boolean ts = "tailscale".equals(type);
        boolean uuid = "vless".equals(type) || "vmess".equals(type);
        if (old != null && !type.equals(old.getString("type"))) throw new IOException("更改协议请新建线路");
        if ("wireguard".equals(type)) {
            prepareWireGuard(old, line, secret, secondary, secrets);
            return;
        }
        if ("tuic".equals(type)) {
            prepareTuic(old, line, secret, secondary, secrets);
            return;
        }
        JSONObject target = ts ? options(line, "tailscale") : line;
        if (ts) line.put("tailscale", target);
        String key = ts ? "auth_key_ref" : "credential_ref";
        String existing = old == null ? "" : (ts ? options(old, "tailscale") : old).optString(key);
        boolean keep = "".equals(secret);
        if (old != null && identityChanged(old, line)) {
            if (keep && (!existing.isEmpty() || uuid && !old.optString("uuid").isEmpty()))
                throw new IOException("服务器或认证设置有变，请重新填写凭据");
            JSONObject oc = options(old, "openconnect");
            if (oc.has("cookie_ref") || oc.has("totp_credential_ref") || old.has("obfs_password_ref"))
                throw new IOException("此线路还有其他凭据，请新建线路或重新导入");
        }
        if (!keep) {
            if (uuid) line.remove("uuid");
            putSecret(target, key, uuid && secret != null ? secret.trim() : secret, secrets);
        } else if (!existing.equals(target.optString(key))) {
            throw new IOException("凭据已更改，请重新打开线路");
        }
        if ("shadowsocks".equals(type) && line.optString("method").trim().isEmpty())
            throw new IOException("请填写加密方式");
        boolean required = uuid || "anytls".equals(type) || "trojan".equals(type) ||
                "shadowsocks".equals(type) && !"none".equalsIgnoreCase(line.optString("method"));
        if (required && secrets.optString(target.optString(key)).isEmpty() && !(uuid && !line.optString("uuid").isEmpty()))
            throw new IOException(uuid ? "请填写 UUID" : "请填写密码");
    }

    public static synchronized String upsert(Context context, String field, JSONObject draft, String secret)
            throws Exception {
        return upsert(context, field, draft, secret, "");
    }

    public static synchronized String upsert(Context context, String field, JSONObject draft, String secret,
                                              String secondary) throws Exception {
        JSONObject snapshot = read(context);
        JSONObject library = snapshot.getJSONObject("library");
        String selection = snapshot.getString("selection");
        Set<String> routed = protectedExits(library, selection);
        String id = draft.optString("id");
        editable(field, id);
        JSONArray entries = objects(library, field);
        String name = draft.optString("name").trim();
        if (name.isEmpty()) throw new IOException("请填写名称");
        int position = -1;
        for (int i = 0; i < entries.length(); i++) {
            JSONObject other = entries.getJSONObject(i);
            if (other.getString("id").equals(id)) position = i;
            else if (name.equals(other.optString("name")) && ("sources".equals(field) ||
                    id.isEmpty() || other.optString("source_id").isEmpty()))
                throw new IOException("已有同名项，请换一个名称");
        }
        if (!id.isEmpty() && position < 0) throw new IOException("这项配置已删除，请重新打开");
        JSONObject old = position < 0 ? null : entries.getJSONObject(position);
        JSONObject value = new JSONObject(draft.toString()).put("name", name);
        if (old == null) value.put("id", field + "-" + UUID.randomUUID());
        switch (field) {
            case "sources":
                if (old == null) throw new IOException("请从导入入口添加来源");
                value = old.put("name", name);
                break;
            case "lines":
                prepareLine(old, value, secret, secondary, snapshot.getJSONObject("credentials"));
                if (entries.length() == 0 && value.optBoolean("enabled", true)
                        && objects(library, "scenarios").length() == 1 && "scenario:default".equals(selection))
                    selection = TARGET + value.getString("id");
                break;
            case "groups":
                if (members(library, value).length() == 0) throw new IOException("请至少选择一个可用成员");
                break;
        }
        if (position < 0) entries.put(value);
        else entries.put(position, value);
        library.put(field, entries);
        validate(library, false);
        applySelection(snapshot, selection);
        if (!"scenarios".equals(field) && fallsBackToDirect(library, selection, routed))
            throw new IOException("修改会把当前出口切成直连，请先选择其他出口");
        if ("lines".equals(field)) pruneCredentials(snapshot);
        checkEdit(context, snapshot, field, value);
        save(context, snapshot);
        if ("lines".equals(field) && "tailscale".equals(value.optString("type"))
                && old != null && !"".equals(secret)) eraseLogin(context, id);
        return "已保存「" + name + "」";
    }

    // Validate the edited route even if it isn't selected. Avoid writing a temporary
    // scenario, creating a TUN or changing the running app's endpoint directories.
    private static void checkEdit(Context context, JSONObject snapshot, String field, JSONObject value)
            throws Exception {
        boolean scenario = "scenarios".equals(field);
        boolean ruleSet = "rule_sets".equals(field);
        if (!scenario && !ruleSet && !"groups".equals(field)
                && !("lines".equals(field) && value.optBoolean("enabled", true))) return;
        JSONObject current = snapshot.getJSONObject("library");
        JSONObject probe = new JSONObject();
        for (Iterator<String> iterator = current.keys(); iterator.hasNext();) {
            String key = iterator.next();
            probe.put(key, current.get(key));
        }
        String id = value.getString("id");
        if (!scenario) {
            JSONObject test = new JSONObject().put("id", "android-check").put("name", "检查")
                    .put("final_line_id", id);
            if (ruleSet) {
                test.put("final_line_id", "direct").put("rules", new JSONArray().put(
                        new JSONObject().put("line_id", "block").put("rule_set_id", id)));
            }
            probe.put("scenarios", new JSONArray().put(test));
            id = test.getString("id");
        }
        probe.put("settings", new JSONObject(current.getJSONObject("settings").toString())
                .put("active_scenario_id", id));
        try {
            Xdialbox.compileScenarioWithOptions(probe.toString(), id, snapshot.getJSONObject("credentials").toString(),
                    context.getCacheDir().getAbsolutePath(), "", false, false, false);
        } catch (Exception e) {
            if (ruleSet) throw new IOException("请检查规则集内容、下载地址和更新间隔");
            if ("lines".equals(field)) throw new IOException("此线路无法使用，请检查协议参数和凭据");
            throw new IOException("无法使用这个出口，请检查所选线路、规则和凭据");
        }
    }

    public static synchronized String remove(Context context, String field, String id) throws Exception {
        editable(field, id);
        JSONObject snapshot = read(context);
        JSONObject library = snapshot.getJSONObject("library");
        JSONObject current = find(library, field, id);
        if (current == null) throw new IOException("这项配置已删除");
        String selection = snapshot.getString("selection");
        Set<String> routed = protectedExits(library, selection);
        boolean source = "sources".equals(field);
        JSONObject owners = source ? sourceOwners(snapshot) : options(snapshot, "owners");
        Set<String> states = new HashSet<>();
        for (String kind : COLLECTIONS) {
            JSONArray array = objects(library, kind);
            for (int i = array.length() - 1; i >= 0; i--) {
                JSONObject item = array.getJSONObject(i);
                String key = item.getString("id");
                boolean owned = source && (id.equals(item.optString("source_id"))
                        || id.equals(owners.optString(kind + ":" + key)));
                if (!owned && !(field.equals(kind) && id.equals(key))) continue;
                if (("scenarios".equals(kind) && selection.equals(SCENARIO + key)) ||
                        (("lines".equals(kind) || "groups".equals(kind)) && selection.equals(TARGET + key)))
                    throw new IOException("正在使用此配置，请先选择其他场景或线路");
                if ("lines".equals(kind) && "tailscale".equals(item.optString("type"))) states.add(key);
                owners.remove(kind + ":" + key);
                array.remove(i);
            }
        }
        JSONObject settings = library.getJSONObject("settings");
        if (find(library, "scenarios", settings.optString("active_scenario_id")) == null)
            settings.put("active_scenario_id", "default");
        validate(library, true);
        applySelection(snapshot, selection);
        if (fallsBackToDirect(library, selection, routed))
            throw new IOException("删除会把当前出口切成直连，请先选择其他出口");
        pruneCredentials(snapshot);
        save(context, snapshot);
        for (String key : states) eraseLogin(context, key);
        return "已删除「" + current.getString("name") + "」";
    }

    private static void eraseLogin(Context context, String id) throws IOException {
        File root = new File(context.getNoBackupFilesDir(), "tailscale");
        if (!id.matches("[A-Za-z0-9][A-Za-z0-9._:-]{0,127}") || Files.isSymbolicLink(root.toPath()))
            throw new IOException("无法清除设备登录状态，请检查应用存储");
        eraseState(new File(root, id));
    }

    public static synchronized String settings(Context context, JSONObject draft) throws Exception {
        JSONObject snapshot = read(context);
        JSONObject library = snapshot.getJSONObject("library");
        JSONObject settings = library.getJSONObject("settings");
        String server = draft.optString("remote_dns_server").trim();
        String path = draft.optString("remote_dns_path").trim();
        if (server.contains("://")) {
            URL url = parseURL(server);
            if (!"https".equals(url.getProtocol()) || url.getUserInfo() != null ||
                    url.getQuery() != null || url.getRef() != null) throw new IOException("请使用 HTTPS 的 DNS 地址");
        } else if (server.matches(".*[\\s/?#@].*")) throw new IOException("请检查 DNS 服务器地址");
        if (path.matches(".*[\\s#].*")) throw new IOException("请检查 DNS 路径");
        settings.put("ipv6_mode", draft.optString("ipv6_mode", "auto"))
                .put("remote_dns_server", server.isEmpty() ? "1.1.1.1" : server)
                .put("remote_dns_path", path.isEmpty() ? "/dns-query" : path);
        validate(library, false);
        save(context, snapshot);
        return "已保存网络设置";
    }

    private static String effectiveScenario(JSONObject snapshot) throws Exception {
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
        return id;
    }

    public static JSONObject explain(Context context, String target) throws Exception {
        JSONObject snapshot = read(context);
        String id = effectiveScenario(snapshot);
        try {
            return new JSONObject(Xdialbox.explainTarget(snapshot.getJSONObject("library").toString(), id, target.trim()));
        } catch (Exception e) {
            throw new IOException("无法测试，请检查网址、IP 或当前场景");
        }
    }

    public static String compile(Context context) throws Exception {
        return compile(context, read(context), true);
    }

    public static String compileLogin(Context context, String lineID) throws Exception {
        JSONObject snapshot = read(context);
        JSONObject line = find(snapshot.getJSONObject("library"), "lines", lineID);
        if (line == null || !"tailscale".equals(line.optString("type")) || !line.optBoolean("enabled", true))
            throw new IOException("请先启用要登录的 Tailscale 线路");
        snapshot.put("selection", TARGET + lineID);
        return compile(context, snapshot, false);
    }

    private static String compile(Context context, JSONObject snapshot, boolean enableTun) throws Exception {
        String id = effectiveScenario(snapshot);
        JSONObject library = snapshot.getJSONObject("library");
        try {
            String payload = Xdialbox.compileScenarioWithOptions(library.toString(), id,
                    snapshot.getJSONObject("credentials").toString(),
                    context.getNoBackupFilesDir().getAbsolutePath(), "", enableTun, false, true);
            return new JSONObject(payload).getString("sing_box_json");
        } catch (Exception e) {
            throw new IOException("当前配置无法连接，请检查线路和凭据或换一个出口");
        }
    }

    // A single HTTPS link fetches a subscription. Authenticated HTTP(S) proxy URIs are
    // passed unchanged to the core, as are URI lists, Base64, Clash and Surge text.
    public static String add(Context context, String name, String textOrUrl, boolean linesOnly) throws Exception {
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
        return merge(context, name.trim(), link, content, null, linesOnly);
    }

    public static String refresh(Context context, String sourceID) throws Exception {
        JSONObject source = find(read(context).getJSONObject("library"), "sources", sourceID);
        if (source == null || source.optString("url").isEmpty()) throw new IOException("此来源没有订阅链接");
        String link = source.getString("url");
        return merge(context, source.getString("name"), link, download(link), sourceID, true);
    }

    public static String replaceSource(Context context, String id, String input) throws Exception {
        return merge(context, "", "", input.trim().getBytes(StandardCharsets.UTF_8), id, true);
    }

    // The first preview had no ownership index. Only use source-derived IDs which
    // the shared parser can actually prove. User-created groups can also follow a source.
    private static JSONObject sourceOwners(JSONObject snapshot) throws Exception {
        JSONObject owners = snapshot.optJSONObject("owners");
        if (owners == null) {
            JSONObject library = snapshot.getJSONObject("library");
            owners = objects(library, "sources").length() == 0 ? new JSONObject()
                    : new JSONObject(Xdialbox.generatedSourceOwners(library.toString()));
            snapshot.put("owners", owners);
        }
        return owners;
    }

    private static String sourceName(JSONObject library, String name, String url, Set<String> names) throws IOException {
        JSONArray sources = objects(library, "sources");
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

    private static synchronized String merge(Context context, String name, String url, byte[] content,
                                              String sourceID, boolean linesOnly)
            throws Exception {
        if (content.length == 0) throw new IOException("订阅内容为空");
        if (content.length > MAX_BODY) throw new IOException("订阅内容超过 8 MB");
        JSONObject previous = read(context);
        JSONObject library = previous.getJSONObject("library");
        String credentials = previous.getJSONObject("credentials").toString();
        if (sourceID == null && !url.isEmpty()) {
            JSONArray sources = objects(library, "sources");
            for (int i = 0; i < sources.length(); i++) {
                JSONObject saved = sources.getJSONObject(i);
                if (url.equals(saved.optString("url"))) sourceID = saved.getString("id");
            }
        }
        boolean refresh = sourceID != null;
        if (refresh) {
            JSONObject current = find(library, "sources", sourceID);
            if (current == null || !url.equals(current.optString("url"))) throw new IOException("来源已更改，请重试");
            name = current.getString("name");
        }
        JSONObject payload;
        Set<String> unavailable = new HashSet<>();
        String proposed = name;
        while (true) {
            if (!refresh) name = sourceName(library, proposed, url, unavailable);
            try {
                String merged = refresh
                        ? Xdialbox.refreshSubscription(library.toString(), credentials, sourceID, content)
                        : Xdialbox.importSubscriptionToLibrary(library.toString(), credentials, content, name, url, linesOnly);
                payload = new JSONObject(merged);
            } catch (Exception e) {
                // Parser diagnostics can include submitted URIs. Never pass them through to the UI.
                throw new IOException("无法导入，请检查链接或内容是否为 Clash、Surge、节点链接或 Base64 订阅");
            }
            if (refresh) break;
            sourceID = payload.getJSONObject("source").getString("id");
            if (find(library, "sources", sourceID) == null) break;
            // Renaming a source preserves its ID. The original name may still map
            // to that ID, in which case the core would return an in-place refresh.
            if (!url.isEmpty() || !proposed.isEmpty() || unavailable.size() > objects(library, "sources").length() + 3)
                throw new IOException("与已有来源冲突，未覆盖任何配置。请换个名称或从原来源更新");
            unavailable.add(name);
        }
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

        // Groups and scenarios in the portable model have no source_id. Record only objects
        // actually created by this import. Never infer ownership from a user-chosen name.
        JSONObject owners = sourceOwners(previous);
        for (String field : new String[]{"groups", "scenarios"}) {
            JSONArray items = objects(updated, field);
            for (int i = 0; i < items.length(); i++) {
                String key = items.getJSONObject(i).getString("id");
                if (find(library, field, key) == null) owners.put(field + ":" + key, sourceID);
            }
        }
        JSONObject snapshot = previous.put("owners", owners).put("library", updated).put("credentials",
                payload.optJSONObject("credentials") != null ? payload.getJSONObject("credentials") : new JSONObject());
        String selection = previous.getString("selection");
        if (!refresh) {
            String id = payload.optString("scenario_id");
            JSONObject scenario = find(updated, "scenarios", id);
            // An import with no usable scenario must not silently activate the default direct route.
            selection = scenario != null && (objects(scenario, "rules").length() > 0 ||
                    !isDirect(updated, scenario.optString("final_line_id")))
                    ? SCENARIO + id : TARGET + first;
        } else if (fallsBackToDirect(updated, selection, protectedExits(library, selection))) {
            throw new IOException("刷新会将当前出口改成直连，请先换一个出口");
        }
        applySelection(snapshot, selection);
        save(context, snapshot);
        int warnings = objects(payload, "warnings").length();
        String message = refresh ? (url.isEmpty() ? "已更新「" : "已刷新「") + name + "」"
                : "已导入 " + count + " 条可用线路";
        return warnings == 0 ? message : message + "，有 " + warnings + " 条警告";
    }

    private static String exit(JSONObject library, String selection) {
        if (selection.startsWith(TARGET)) return selection.substring(TARGET.length());
        JSONObject scenario = find(library, "scenarios", selection.substring(SCENARIO.length()));
        return scenario == null ? "" : scenario.optString("final_line_id");
    }

    // A group referenced by a rule can silently fall back to its first enabled
    // member even when the scenario's final outbound itself did not change.
    private static Set<String> protectedExits(JSONObject library, String selection) {
        Set<String> exits = new HashSet<>();
        if (!isDirect(library, exit(library, selection))) exits.add("");
        if (selection.startsWith(SCENARIO)) {
            JSONObject scene = find(library, "scenarios", selection.substring(SCENARIO.length()));
            if (scene != null) {
                JSONArray rules = objects(scene, "rules");
                for (int i = 0; i < rules.length(); i++) {
                    JSONObject rule = rules.optJSONObject(i);
                    if (rule.optBoolean("enabled", true)) exits.add(rule.optString("line_id"));
                }
                exits.removeIf(id -> !id.isEmpty() && isDirect(library, id));
            }
        }
        return exits;
    }

    private static boolean fallsBackToDirect(JSONObject library, String selection, Set<String> protectedExits) {
        for (String id : protectedExits) {
            if (isDirect(library, id.isEmpty() ? exit(library, selection) : id)) return true;
        }
        return false;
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
