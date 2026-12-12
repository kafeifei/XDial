package com.kafeifei.xdial;

import android.app.AlertDialog;
import android.text.InputType;
import android.view.*;
import android.widget.*;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;
import java.util.*;

/** Edit a private draft. The store validates and commits the complete change in one write. */
final class ConfigEditor {
    private static final String[] TYPES = {"socks", "http", "shadowsocks", "trojan", "anytls",
            "vless", "vmess", "hysteria2", "openconnect", "tailscale", "tuic", "ssh", "wireguard"};
    private static final String[] LABELS = {"SOCKS", "HTTP", "Shadowsocks", "Trojan", "AnyTLS",
            "VLESS", "VMess", "Hysteria 2", "AnyConnect", "Tailscale", "TUIC", "SSH", "WireGuard"};
    private final MainActivity app;
    ConfigEditor(MainActivity app) { this.app = app; }

    static String protocol(String type) {
        int index = Arrays.asList(TYPES).indexOf(type);
        return index < 0 ? type : LABELS[index];
    }

    void list(String collection, String title, String sourceID) {
        JSONArray entries = app.items(collection);
        ArrayList<JSONObject> values = new ArrayList<>();
        ArrayList<String> labels = new ArrayList<>();
        for (int i = 0; i < entries.length(); i++) {
            JSONObject item = entries.optJSONObject(i);
            if (sourceID != null && !sourceID.equals(item.optString("source_id"))) continue;
            String name = app.displayName(collection, item);
            String detail;
            switch (collection) {
                case "groups":
                    detail = "urltest".equals(item.optString("mode")) ? "自动测速" : "手动选择";
                    break;
                case "scenarios":
                    detail = "default".equals(item.optString("id")) ? "内置，只读"
                            : "兜底 " + app.name(item.optString("final_line_id"));
                    break;
                case "rule_sets":
                    detail = "remote".equals(item.optString("kind")) ? "远程" : "内联";
                    break;
                default:
                    detail = protocol(item.optString("type")) + (item.optBoolean("enabled", true) ? "" : " · 已停用");
            }
            values.add(item);
            labels.add(name + "  ·  " + detail);
        }
        AlertDialog.Builder dialog = new AlertDialog.Builder(app).setTitle(title).setNegativeButton("关闭", null);
        if (sourceID == null) dialog.setPositiveButton("新建", (d, which) -> app.edit(() -> create(collection)));
        if (labels.isEmpty()) dialog.setMessage("暂无" + title);
        else dialog.setItems(labels.toArray(new String[0]), (d, which) -> {
            JSONObject selected = values.get(which);
            if ("scenarios".equals(collection) && "default".equals(selected.optString("id"))) {
                app.tell("默认直连是内置场景，请新建场景来添加规则");
            } else app.edit(() -> open(collection, selected));
        });
        app.show(dialog.create());
    }

    void create(String collection) {
        switch (collection) {
            case "lines":
                pick("选择协议", LABELS, type -> line(new JSONObject(), TYPES[type]));
                break;
            case "groups":
                pick("线路组模式", new String[]{"手动选择", "自动测速"},
                        mode -> group(new JSONObject(), mode == 0 ? "selector" : "urltest"));
                break;
            case "rule_sets":
                pick("规则集类型", new String[]{"内联", "远程"},
                        kind -> ruleSet(new JSONObject(), kind == 0 ? "inline" : "remote"));
                break;
            case "scenarios": scenario(new JSONObject()); break;
        }
    }

    private void pick(String title, String[] labels, java.util.function.IntConsumer action) {
        app.show(new AlertDialog.Builder(app).setTitle(title).setItems(labels, (d, i) -> action.accept(i))
                .setNegativeButton("取消", null).create());
    }

    void open(String collection, JSONObject object) {
        JSONObject draft;
        try { draft = new JSONObject(object.toString()); }
        catch (JSONException e) { app.tell("无法打开配置，请重新加载"); return; }
        switch (collection) {
            case "lines": line(draft, draft.optString("type")); break;
            case "groups": group(draft, draft.optString("mode")); break;
            case "rule_sets": ruleSet(draft, draft.optString("kind")); break;
            case "scenarios": scenario(draft); break;
            case "sources": new Form(draft).show("来源名称", collection, () -> {}); break;
        }
    }

    void remove(String collection, JSONObject object) {
        remove(collection, object.optString("id"), object.optString("name"), null);
    }

    private void remove(String collection, String id, String name, AlertDialog editor) {
        String message = "sources".equals(collection) ? "同时删除随来源导入的线路、线路组、规则集和场景。"
                : "scenarios".equals(collection) ? "场景里的分流规则也会删除。" : "删除后无法恢复。";
        app.edit(() -> app.show(new AlertDialog.Builder(app).setTitle("删除「" + name + "」？")
                .setMessage(message).setNegativeButton("取消", null)
                .setPositiveButton("删除", (d, i) -> {
                    MainActivity.Operation action = () -> ProfileStore.remove(app, collection, id);
                    if (editor != null) app.saveDialog(editor, action);
                    else app.edit(() -> app.runStore(action));
                }).create()));
    }

    private interface Apply { void run() throws JSONException; }

    // The editor never reads back a stored credential. An empty edit preserves it and only
    // an explicit clear sends null. Both fields use this contract independently.
    private static final class SecretField {
        final EditText field;
        final CheckBox clear;
        SecretField(EditText field, CheckBox clear) { this.field = field; this.clear = clear; }
        String read() {
            return clear != null && clear.isChecked() ? null : field.getText().toString();
        }
    }

    private final class Form {
        final JSONObject draft;
        final LinearLayout body = app.column();
        final EditText name;
        SecretField secret, secondary;
        Button login;
        final ArrayList<Apply> writers = new ArrayList<>();
        Form(JSONObject draft) { this(draft, true); }
        Form(JSONObject draft, boolean named) {
            this.draft = draft;
            body.setPadding(app.dp(20), app.dp(4), app.dp(20), app.dp(8));
            name = named ? input("名称", "必填", draft.optString("name"), false) : null;
        }
        void label(String title) {
            TextView text = new TextView(app);
            text.setText(title);
            text.setTextSize(14);
            text.setPadding(0, app.dp(14), 0, app.dp(6));
            body.addView(text);
        }
        EditText input(String title, String hint, String value, boolean multi) {
            label(title);
            EditText field = app.field(hint, multi);
            field.setContentDescription(title);
            field.setSaveEnabled(false);
            field.setText(value);
            body.addView(field);
            return field;
        }
        EditText text(JSONObject obj, String key, String label, String hint) {
            EditText field = input(label, hint, obj.optString(key), false);
            writers.add(() -> obj.put(key, value(field)));
            return field;
        }
        void privateField(JSONObject obj, String key, String title, String hint) {
            // Keep existing addresses and usernames private until explicitly revealed.
            // A reveal followed by clearing text must also clear an optional value.
            String original = obj.optString(key);
            label(title);
            LinearLayout row = new LinearLayout(app);
            EditText field = app.field(original.isEmpty() ? hint : "留空保留原值", false);
            field.setContentDescription(title);
            row.addView(field, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));
            Button reveal = new Button(app);
            if (!original.isEmpty()) {
                reveal.setText("查看");
                reveal.setContentDescription("查看" + title);
                reveal.setOnClickListener(v -> {
                    if (value(field).isEmpty()) field.setText(original);
                    field.setHint(hint);
                    field.setSelection(field.length());
                    reveal.setVisibility(View.GONE);
                });
                row.addView(reveal);
            }
            body.addView(row);
            writers.add(() -> {
                boolean untouched = reveal.getVisibility() == View.VISIBLE && value(field).isEmpty();
                String next = untouched ? original : value(field);
                if ("server".equals(key) && next.isEmpty()) {
                    field.setError("请填写" + title);
                    field.requestFocus();
                    throw new IllegalArgumentException();
                }
                if (next.isEmpty()) obj.remove(key); else obj.put(key, next);
            });
        }
        void protectedLink(JSONObject obj, String key, String title, String hint) {
            boolean existing = !obj.optString(key).isEmpty();
            EditText field = input(title, existing ? "留空保留原链接" : hint, "", false);
            field.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
            String original = obj.optString(key);
            writers.add(() -> obj.put(key, value(field).isEmpty() ? original : value(field)));
        }
        SecretField secretField(String title, String hint, boolean stored, boolean canClear) {
            return secretField(title, hint, stored, canClear, false);
        }
        SecretField secretField(String title, String hint, boolean stored, boolean canClear, boolean multi) {
            EditText field = input(title, stored ? "留空保留原值" : hint, "", multi);
            field.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD
                    | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS | (multi ? InputType.TYPE_TEXT_FLAG_MULTI_LINE : 0));
            if (multi) { field.setMinLines(2); field.setMaxLines(4); }
            CheckBox clear = null;
            if (stored && canClear) {
                clear = new CheckBox(app);
                clear.setText("清除已存" + title);
                clear.setOnCheckedChangeListener((box, checked) -> field.setEnabled(!checked));
                body.addView(clear);
            }
            return new SecretField(field, clear);
        }
        void number(JSONObject obj, String key, String title, String initial, long min, long max) {
            EditText field = input(title, min == 0 ? "可选" : min + "–" + max, obj.optString(key, initial), false);
            field.setInputType(InputType.TYPE_CLASS_NUMBER);
            writers.add(() -> {
                String text = value(field);
                if (min == 0 && text.isEmpty()) { obj.remove(key); return; }
                long parsed;
                try { parsed = Long.parseLong(text); }
                catch (NumberFormatException e) { parsed = -1; }
                check(field, parsed >= min && parsed <= max, "请输入 " + min + "–" + max);
                obj.put(key, parsed);
            });
        }
        void listField(JSONObject obj, String key, String title) {
            JSONArray array = obj.optJSONArray(key);
            StringBuilder existing = new StringBuilder();
            for (int i = 0; array != null && i < array.length(); i++) {
                if (i > 0) existing.append("\n");
                existing.append(array.optString(i));
            }
            EditText field = input(title, "每行一项", existing.toString(), true);
            field.setMinLines(2);
            writers.add(() -> {
                if (existing.toString().contentEquals(field.getText())) { obj.put(key, array); return; }
                JSONArray entries = new JSONArray();
                for (String item : value(field).split("\n")) if (!item.trim().isEmpty()) entries.put(item.trim());
                obj.put(key, entries);
            });
        }
        CheckBox toggle(JSONObject obj, String key, String title, boolean defaultValue) {
            CheckBox view = new CheckBox(app);
            view.setText(title);
            view.setChecked(obj.optBoolean(key, defaultValue));
            body.addView(view);
            writers.add(() -> obj.put(key, view.isChecked()));
            return view;
        }
        Spinner choose(JSONObject obj, String key, String title, LinkedHashMap<String, String> options) {
            label(title);
            String current = obj.optString(key);
            if (!current.isEmpty() && !options.containsKey(current)) options.put(current, "不可用，请重新选择");
            ArrayList<String> ids = new ArrayList<>(options.keySet());
            Spinner spinner = new Spinner(app);
            spinner.setMinimumHeight(app.dp(48));
            spinner.setAdapter(new ArrayAdapter<>(app, android.R.layout.simple_spinner_dropdown_item,
                    new ArrayList<>(options.values())));
            spinner.setSelection(Math.max(0, ids.indexOf(current)));
            body.addView(spinner);
            writers.add(() -> {
                int selected = spinner.getSelectedItemPosition();
                if (selected < 0 || selected >= ids.size()) throw new IllegalArgumentException();
                String next = ids.get(selected);
                if (!next.isEmpty() || obj.has(key)) obj.put(key, next);
            });
            return spinner;
        }
        void show(String title, String collection, Apply finish) {
            ScrollView scroll = new ScrollView(app);
            scroll.addView(body);
            AlertDialog.Builder builder = new AlertDialog.Builder(app).setTitle(title).setView(scroll)
                    .setNegativeButton("取消", null).setPositiveButton("保存", null);
            boolean deletable = draft.has("id") && !"sources".equals(collection);
            String originalName = app.displayName(collection, draft);
            if (deletable) builder.setNeutralButton("删除", null);
            AlertDialog dialog = builder.create();
            dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
            dialog.setCanceledOnTouchOutside(false);
            app.show(dialog);
            if (login != null) login.setOnClickListener(v -> app.edit(() -> app.show(
                    new AlertDialog.Builder(app).setTitle("登录 Tailscale？")
                            .setMessage("将使用已保存的设置，放弃本页修改。登录期间不会建立 VPN。")
                            .setNegativeButton("取消", null)
                            .setPositiveButton("登录", (d, which) -> {
                                dialog.dismiss();
                                app.signIn(draft.optString("id"));
                            }).create())));
            if (deletable) dialog.getButton(AlertDialog.BUTTON_NEUTRAL).setOnClickListener(
                    v -> remove(collection, draft.optString("id"), originalName, dialog));
            dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
                try {
                    if (name != null) {
                        if (value(name).isEmpty()) { name.setError("请填写名称"); return; }
                        draft.put("name", value(name));
                    }
                    for (Apply writer : writers) writer.run();
                    finish.run();
                    String password = secret == null ? "" : checkedSecret(draft.optString("type"), secret);
                    String other = secondary == null ? "" : secondary.read();
                    JSONObject update = new JSONObject(draft.toString());
                    app.saveDialog(dialog, () -> "settings".equals(collection)
                            ? ProfileStore.settings(app, update)
                            : ProfileStore.upsert(app, collection, update, password, other));
                } catch (IllegalArgumentException | JSONException e) {
                    app.tell("请检查填写的内容");
                }
            });
        }
    }

    private static String value(EditText field) { return field.getText().toString().trim(); }
    private static JSONObject child(JSONObject object, String key) {
        JSONObject child = object.optJSONObject(key);
        return child == null ? new JSONObject() : child;
    }

    private void line(JSONObject line, String type) {
        Form form = new Form(line);
        form.toggle(line, "enabled", "启用", true);
        boolean imported = !line.optString("source_id").isEmpty();
        if (imported) form.label("再次导入时，名称和启用状态会保留，其他修改会还原。");
        if (!Arrays.asList(TYPES).contains(type)) {
            form.label("此协议仅支持改名和启停。");
        } else if ("tailscale".equals(type)) {
            JSONObject ts = child(line, "tailscale");
            if (line.has("id") && line.optBoolean("enabled", true)) {
                form.login = new Button(app);
                form.login.setText("登录 Tailscale");
                form.body.addView(form.login);
            }
            form.privateField(ts, "hostname", "设备名称", "可选");
            form.privateField(ts, "exit_node", "出口节点", "可选");
            form.secret = form.secretField("认证密钥", "可选，可使用浏览器登录", !ts.optString("auth_key_ref").isEmpty(), !imported);
            form.toggle(ts, "accept_routes", "接受子网路由", false);
            form.toggle(ts, "exit_node_allow_lan", "允许访问局域网", false);
            form.listField(ts, "domains", "内网域名");
            form.writers.add(() -> line.put("tailscale", ts));
        } else if ("wireguard".equals(type)) {
            wireGuard(form, line, imported);
        } else {
            boolean vpn = "openconnect".equals(type);
            boolean ssh = "ssh".equals(type), tuic = "tuic".equals(type);
            boolean uuid = "vless".equals(type) || "vmess".equals(type) || tuic;
            form.privateField(line, "server", vpn ? "网关地址" : "服务器", "必填");
            if (!vpn) {
                String initial = line.has("id") ? "" : ssh ? "22" : tuic ? "443" : "";
                form.number(line, "server_port", "端口", initial, 1, 65535);
            }
            boolean user = vpn || ssh || "socks".equals(type) || "http".equals(type);
            if (user) form.privateField(line, "username", "用户名", "可选");
            if ("shadowsocks".equals(type)) {
                EditText method = form.text(line, "method", "加密方式", "如 aes-256-gcm");
                form.writers.add(() -> {
                    if (value(method).isEmpty()) {
                        method.setError("请填写加密方式");
                        method.requestFocus();
                        throw new IllegalArgumentException();
                    }
                });
            }
            if ("vless".equals(type)) {
                LinkedHashMap<String, String> flows = new LinkedHashMap<>();
                flows.put("", "默认");
                flows.put("xtls-rprx-vision", "XTLS Vision");
                flows.putIfAbsent(line.optString("flow"), line.optString("flow"));
                form.choose(line, "flow", "流控", flows);
            }
            if ("vmess".equals(type)) {
                LinkedHashMap<String, String> security = new LinkedHashMap<>();
                security.put("auto".equals(line.optString("security")) ? "auto" : "", "自动");
                for (String value : new String[]{"aes-128-gcm", "chacha20-poly1305", "aes-128-cfb", "zero", "none"})
                    security.put(value, value);
                security.putIfAbsent(line.optString("security"), line.optString("security"));
                form.choose(line, "security", "加密方式", security);
            }
            boolean optional = user || "hysteria2".equals(type);
            boolean hasRef = !line.optString("credential_ref").isEmpty();
            boolean hasUUID = uuid && !line.optString("uuid").isEmpty();
            if (ssh) {
                form.secret = form.secretField("密码或私钥", "可选，私钥请粘贴不带口令的全文", hasRef, !imported, true);
            } else {
                form.secret = form.secretField(uuid ? "UUID" : "密码", optional ? "可选" : "必填",
                        hasRef || hasUUID, optional && !imported);
            }
            if (tuic) form.secondary = form.secretField("密码", "可选", hasUUID && hasRef, !imported);
            if (vpn) {
                JSONObject options = child(line, "openconnect");
                form.privateField(options, "auth_group", "认证组", "可选");
                form.listField(options, "domains", "内网域名");
                form.toggle(options, "no_udp", "停用 UDP", false);
                form.writers.add(() -> line.put("openconnect", options));
            } else if (!ssh && !"socks".equals(type) && !"shadowsocks".equals(type)) {
                JSONObject tls = child(line, "tls");
                boolean required = "anytls".equals(type) || "hysteria2".equals(type) || tuic;
                CheckBox security = null;
                if (required) form.writers.add(() -> tls.put("enabled", true));
                else security = form.toggle(tls, "enabled", "启用 TLS", "trojan".equals(type) && !line.has("id"));
                form.privateField(tls, "server_name", "SNI", "可选");
                form.toggle(tls, "insecure", "跳过证书验证", false);
                form.writers.add(() -> line.put("tls", tls));
                if (tuic) moreOptions(form, extra -> tuicOptions(extra, line, tls));
                else if (uuid || "trojan".equals(type)) advanced(form, line, tls, security, "vmess".equals(type));
            }
        }
        form.show((line.has("id") ? "编辑 " : "新建 ") + protocol(type), "lines", () -> line.put("type", type));
    }

    // Build optional fields on demand. In particular, never rewrite an imported transport
    // simply because a user opened the editor to rename a line or switch it off.
    private void advanced(Form form, JSONObject line, JSONObject tls, CheckBox security, boolean vmess) {
        JSONObject reality = child(tls, "reality");
        if (reality.optBoolean("enabled")) {
            security.setChecked(true);
            security.setEnabled(false);
        }
        moreOptions(form, extra -> {
            if (vmess) extra.number(line, "alter_id", "Alter ID", "", 0, 65535);
            transport(extra, line);
            tlsOptions(extra, tls, security, reality);
        });
    }

    private void moreOptions(Form form, java.util.function.Consumer<Form> populate) {
        Button more = new Button(app);
        more.setText("更多选项");
        form.body.addView(more);
        Form extra = new Form(form.draft, false);
        extra.body.setPadding(0, 0, 0, 0);
        extra.body.setVisibility(View.GONE);
        form.body.addView(extra.body);
        more.setOnClickListener(v -> {
            if (extra.body.getChildCount() == 0) {
                populate.accept(extra);
                form.writers.add(() -> {
                    try { for (Apply writer : extra.writers) writer.run(); }
                    catch (IllegalArgumentException e) {
                        extra.body.setVisibility(View.VISIBLE);
                        more.setText("收起更多选项");
                        throw e;
                    }
                });
            }
            boolean expand = extra.body.getVisibility() != View.VISIBLE;
            extra.body.setVisibility(expand ? View.VISIBLE : View.GONE);
            more.setText(expand ? "收起更多选项" : "更多选项");
        });
    }

    private static void check(EditText field, boolean valid, String message) {
        if (valid) return;
        field.setError(message);
        field.requestFocus();
        throw new IllegalArgumentException();
    }

    private static String checkedSecret(String type, SecretField secret) {
        String raw = secret.read();
        if (raw == null || raw.isEmpty()) return raw;
        if ("tuic".equals(type)) {
            String id = raw.trim();
            if (id.startsWith("urn:uuid:")) id = id.substring(9);
            else if (id.startsWith("{") && id.endsWith("}")) id = id.substring(1, id.length() - 1);
            check(secret.field, id.matches("(?i)[0-9a-f]{32}|[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"),
                    "请填写有效的 UUID");
        }
        if (!"ssh".equals(type) || !raw.contains("-----BEGIN")) return raw;
        // The compiler sends any value containing -----BEGIN as a key, never as a password.
        String[] lines = raw.trim().replace("\r\n", "\n").replace('\r', '\n').split("\n");
        for (int i = 0; i < lines.length; i++) lines[i] = lines[i].trim();
        check(secret.field, lines.length >= 3 && lines[0].matches("-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----")
                && lines[lines.length - 1].equals(lines[0].replace("BEGIN ", "END ")),
                "请粘贴完整私钥，保留开头、换行和结尾");
        check(secret.field, !lines[0].contains("ENCRYPTED") && !lines[1].contains("ENCRYPTED"),
                "请使用不带口令的私钥");
        StringBuilder key = new StringBuilder();
        for (int i = 1; i < lines.length - 1; i++) key.append(lines[i]);
        check(secret.field, decodedLength(key.toString()) > 0, "请检查私钥内容");
        return String.join("\n", lines) + "\n";
    }

    private static int decodedLength(String input) {
        try { return Base64.getDecoder().decode(input).length; }
        catch (IllegalArgumentException e) { return -1; }
    }

    private static void checkWireGuardKey(EditText field, boolean required) {
        if (!field.isEnabled() || !required && field.length() == 0) return;
        String key = value(field);
        check(field, key.length() == 44 && decodedLength(key) == 32, "请填写 44 个字符的 Base64 密钥");
    }

    private void wireGuard(Form form, JSONObject line, boolean imported) {
        JSONObject wg = child(line, "wireguard");
        JSONArray peers = wg.optJSONArray("peers") == null ? new JSONArray() : wg.optJSONArray("peers");
        JSONObject peer = peers.optJSONObject(0) == null ? new JSONObject() : peers.optJSONObject(0);
        prefixes(form, wg, "local_address", "本机地址", "如 10.0.0.2/32, fd00::2/128");
        boolean stored = !wg.optString("private_key_ref").isEmpty();
        form.secret = form.secretField("私钥", "必填", stored, false);
        form.writers.add(() -> checkWireGuardKey(form.secret.field, !stored));
        if (peers.length() > 1) form.label("只编辑第一个 Peer，其余 " + (peers.length() - 1) + " 个原样保留。");
        form.privateField(peer, "server", "Peer 服务器", "必填");
        form.number(peer, "server_port", "Peer 端口", "", 1, 65535);
        EditText publicKey = form.text(peer, "public_key", "Peer 公钥", "必填");
        form.writers.add(() -> checkWireGuardKey(publicKey, true));
        form.secondary = form.secretField("预共享密钥", "可选", !peer.optString("pre_shared_key_ref").isEmpty(), !imported);
        form.writers.add(() -> checkWireGuardKey(form.secondary.field, false));
        prefixes(form, peer, "allowed_ips", "Allowed IPs", "全部流量填 0.0.0.0/0, ::/0");
        form.writers.add(() -> {
            // Edit the first peer in the private draft. Preserve all remaining peers,
            // extra fields and references, including PSKs not visible in the editor.
            peers.put(0, peer);
            wg.put("peers", peers);
            line.put("wireguard", wg);
        });
        moreOptions(form, extra -> {
            extra.number(wg, "mtu", "MTU", "", 0, 0xffffffffL);
            extra.number(peer, "persistent_keepalive", "Keepalive（秒）", "", 0, 65535);
            JSONArray bytes = peer.optJSONArray("reserved");
            ArrayList<String> items = new ArrayList<>();
            for (int i = 0; bytes != null && i < bytes.length(); i++) items.add(bytes.optString(i));
            if (bytes == null && !peer.optString("reserved").isEmpty()) {
                // The older JSON representation uses a Base64 string.
                String encoded = peer.optString("reserved");
                if (decodedLength(encoded) == 3) {
                    for (byte b : Base64.getDecoder().decode(encoded)) items.add(String.valueOf(b & 255));
                } else items.add(encoded);
            }
            String original = String.join(", ", items);
            EditText reserved = extra.input("Reserved", "可选，如 1, 2, 3", original, false);
            extra.writers.add(() -> {
                String entered = value(reserved);
                if (entered.equals(original)) return;
                if (entered.isEmpty()) { peer.remove("reserved"); return; }
                String[] parts = entered.split("[,，\\s]+");
                check(reserved, parts.length == 3, "请填写 3 个数字");
                JSONArray values = new JSONArray();
                for (String item : parts) {
                    check(reserved, item.matches("[0-9]{1,3}") && Integer.parseInt(item) <= 255,
                            "每个数字须为 0–255");
                    values.put(Integer.parseInt(item));
                }
                peer.put("reserved", values);
            });
        });
    }

    private void prefixes(Form form, JSONObject object, String key, String title, String hint) {
        JSONArray current = object.optJSONArray(key);
        ArrayList<String> items = new ArrayList<>();
        for (int i = 0; current != null && i < current.length(); i++) items.add(current.optString(i));
        EditText field = form.input(title, hint, String.join(", ", items), true);
        field.setMinLines(2);
        form.writers.add(() -> {
            JSONArray next = new JSONArray();
            for (String item : value(field).split("[,，\\s]+")) {
                if (item.isEmpty()) continue;
                String[] parts = item.split("/", -1);
                boolean v6 = parts[0].contains(":");
                int family = v6 ? android.system.OsConstants.AF_INET6 : android.system.OsConstants.AF_INET;
                // Parse numbers locally. Typing a host name here must never trigger DNS.
                check(field, parts.length <= 2 && android.system.Os.inet_pton(family, parts[0]) != null
                        && (parts.length == 1 || parts[1].matches("[0-9]{1,3}")
                        && Integer.parseInt(parts[1]) <= (v6 ? 128 : 32)), "请填写 IP 地址或 CIDR");
                next.put(item);
            }
            check(field, next.length() > 0, "请填写" + title);
            object.put(key, next);
        });
    }

    private void transport(Form form, JSONObject line) {
        JSONObject transport = child(line, "transport");
        String saved = transport.toString(), initial = transport.optString("type");
        LinkedHashMap<String, String> modes = new LinkedHashMap<>();
        modes.put("", "无");
        modes.put("ws", "WebSocket");
        modes.put("grpc", "gRPC");
        modes.putIfAbsent(initial, "沿用原传输");
        ArrayList<String> types = new ArrayList<>(modes.keySet());
        Spinner mode = form.choose(transport, "type", "传输方式", modes);
        Form ws = new Form(line, false), grpc = new Form(line, false);
        ws.body.setPadding(0, 0, 0, 0);
        grpc.body.setPadding(0, 0, 0, 0);
        boolean wasWS = "ws".equals(initial);
        EditText path = ws.input("路径", "可选", wasWS ? transport.optString("path") : "", false);
        JSONArray hosts = transport.optJSONArray("host");
        JSONObject headers = child(transport, "headers");
        String firstHost = headers.optString("Host", hosts == null ? "" : hosts.optString(0));
        EditText host = ws.input("Host", "可选", wasWS ? firstHost : "", false);
        EditText service = grpc.input("服务名称", "可选", "grpc".equals(initial)
                ? transport.optString("service_name") : "", false);
        form.body.addView(ws.body);
        form.body.addView(grpc.body);
        Runnable update = () -> {
            int selected = mode.getSelectedItemPosition();
            String chosen = selected < 0 ? initial : types.get(selected);
            ws.body.setVisibility("ws".equals(chosen) ? View.VISIBLE : View.GONE);
            grpc.body.setVisibility("grpc".equals(chosen) ? View.VISIBLE : View.GONE);
        };
        mode.setOnItemSelectedListener(new AdapterView.OnItemSelectedListener() {
            public void onItemSelected(AdapterView<?> parent, View v, int i, long id) { update.run(); }
            public void onNothingSelected(AdapterView<?> parent) { update.run(); }
        });
        update.run();
        form.writers.add(() -> {
            String chosen = transport.optString("type");
            if (chosen.isEmpty()) { line.remove("transport"); return; }
            // Carry headers, early-data options and unknown fields through unchanged only if
            // the transport type is unchanged. Never forward old headers to another protocol.
            JSONObject next = chosen.equals(initial) ? new JSONObject(saved) : new JSONObject().put("type", chosen);
            if ("ws".equals(chosen)) {
                if (!value(path).equals(next.optString("path"))) next.put("path", value(path));
                if (!value(host).equals(wasWS ? firstHost : "")) {
                    JSONObject nextHeaders = next.optJSONObject("headers");
                    if (nextHeaders != null) {
                        for (Iterator<String> it = nextHeaders.keys(); it.hasNext();)
                            if ("Host".equalsIgnoreCase(it.next())) it.remove();
                    }
                    if (value(host).isEmpty()) next.remove("host");
                    else next.put("host", new JSONArray().put(value(host)));
                }
            } else if ("grpc".equals(chosen) && !value(service).equals(next.optString("service_name"))) {
                next.put("service_name", value(service));
            }
            line.put("transport", next);
        });
    }

    private void tuicOptions(Form form, JSONObject line, JSONObject tls) {
        LinkedHashMap<String, String> congestion = new LinkedHashMap<>();
        congestion.put("", "默认");
        for (String name : new String[]{"cubic", "new_reno", "bbr"}) congestion.put(name, name);
        congestion.putIfAbsent(line.optString("congestion_control"), line.optString("congestion_control"));
        form.choose(line, "congestion_control", "拥塞控制", congestion);
        // UDP over Stream and a UDP relay mode are mutually exclusive in sing-box.
        String saved = line.optString("udp_relay_mode");
        boolean stream = line.optBoolean("udp_over_tcp");
        String[] choices = {"", "native", "quic", "stream"};
        ArrayList<String> labels = new ArrayList<>(Arrays.asList("默认", "native", "quic", "UDP over Stream"));
        int current = stream ? 3 : Arrays.asList(choices).indexOf(saved.trim().toLowerCase(Locale.ROOT));
        if (current < 0) labels.add("沿用原配置");
        int initial = current < 0 ? labels.size() - 1 : current;
        form.label("UDP 中继方式");
        Spinner mode = new Spinner(app);
        mode.setMinimumHeight(app.dp(48));
        mode.setAdapter(new ArrayAdapter<>(app, android.R.layout.simple_spinner_dropdown_item, labels));
        mode.setSelection(initial);
        form.body.addView(mode);
        form.writers.add(() -> {
            int index = mode.getSelectedItemPosition();
            if (index == initial || index < 0 || index >= choices.length) return;
            if (index == 1 || index == 2) line.put("udp_relay_mode", choices[index]);
            else line.remove("udp_relay_mode");
            if (index == 3) line.put("udp_over_tcp", true); else line.remove("udp_over_tcp");
        });
        form.toggle(line, "zero_rtt_handshake", "0-RTT 握手", false);
        alpn(form, tls, "如 h3");
    }

    private void alpn(Form form, JSONObject tls, String hint) {
        JSONArray alpn = tls.optJSONArray("alpn");
        ArrayList<String> protocols = new ArrayList<>();
        for (int i = 0; alpn != null && i < alpn.length(); i++) protocols.add(alpn.optString(i));
        String initial = String.join(", ", protocols);
        EditText names = form.input("ALPN", hint, initial, false);
        form.writers.add(() -> {
            String text = value(names);
            if (text.equals(initial)) return;
            JSONArray values = new JSONArray();
            for (String item : text.split("[,，]")) if (!item.trim().isEmpty()) values.put(item.trim());
            if (values.length() == 0) tls.remove("alpn"); else tls.put("alpn", values);
        });
    }

    private void tlsOptions(Form form, JSONObject tls, CheckBox security, JSONObject reality) {
        LinkedHashMap<String, String> fingerprints = new LinkedHashMap<>();
        fingerprints.put("", "默认");
        for (String fp : new String[]{"chrome", "firefox", "edge", "safari", "ios", "android", "random"})
            fingerprints.put(fp, fp);
        String current = tls.optString("utls_fingerprint");
        fingerprints.putIfAbsent(current, current);
        form.choose(tls, "utls_fingerprint", "uTLS 指纹", fingerprints);
        alpn(form, tls, "如 h2, http/1.1");
        CheckBox enabled = form.toggle(reality, "enabled", "使用 REALITY", false);
        Form keys = new Form(reality, false);
        keys.body.setPadding(0, 0, 0, 0);
        EditText publicKey = keys.input("公钥", "必填", reality.optString("public_key"), false);
        EditText shortID = keys.input("Short ID", "可选", reality.optString("short_id"), false);
        form.body.addView(keys.body);
        keys.body.setVisibility(enabled.isChecked() ? View.VISIBLE : View.GONE);
        enabled.setOnCheckedChangeListener((button, checked) -> {
            keys.body.setVisibility(checked ? View.VISIBLE : View.GONE);
            if (checked) security.setChecked(true);
            security.setEnabled(!checked);
        });
        form.writers.add(() -> {
            if (enabled.isChecked()) {
                check(publicKey, value(publicKey).matches("[A-Za-z0-9_-]{43}"), "请填写 43 位 Base64URL 公钥");
                check(shortID, value(shortID).matches("(?:[a-fA-F0-9]{2}){0,8}"), "最多 16 位十六进制字符，长度须为偶数");
                reality.put("public_key", value(publicKey));
                if (value(shortID).isEmpty()) reality.remove("short_id"); else reality.put("short_id", value(shortID));
                tls.put("reality", reality);
            } else if (tls.has("reality")) {
                // Keep the imported values available if the user switches it back on.
                tls.put("reality", reality);
            }
        });
    }

    private LinkedHashMap<String, String> options(String collection) {
        LinkedHashMap<String, String> result = new LinkedHashMap<>();
        JSONArray entries = app.items(collection);
        for (int i = 0; i < entries.length(); i++) {
            JSONObject item = entries.optJSONObject(i);
            if (item.optBoolean("enabled", true)) result.put(item.optString("id"), app.displayName(collection, item));
        }
        return result;
    }

    private LinkedHashMap<String, String> exits() {
        LinkedHashMap<String, String> result = new LinkedHashMap<>();
        result.put("direct", "直连");
        result.put("block", "阻断");
        options("groups").forEach((id, name) -> result.put(id, "组  ·  " + name));
        result.putAll(options("lines"));
        return result;
    }

    private void group(JSONObject group, String mode) {
        Form form = new Form(group);
        boolean auto = "urltest".equals(mode);
        LinkedHashMap<String, String> candidates = exits();
        candidates.remove(group.optString("id"));
        candidates.remove("block");
        if (auto) {
            candidates.remove("direct");
            candidates.entrySet().removeIf(entry -> {
                JSONObject line = app.find("lines", entry.getKey());
                return line != null && Arrays.asList("openconnect", "tailscale").contains(line.optString("type"));
            });
        }
        LinkedHashSet<String> members = new LinkedHashSet<>();
        JSONArray original = group.optJSONArray("members");
        for (int i = 0; original != null && i < original.length(); i++) {
            String id = original.optString(i);
            members.add(id);
            candidates.putIfAbsent(id, app.name(id) + "（已停用）");
        }
        Button pickMembers = new Button(app);
        pickMembers.setText("选择成员（" + members.size() + "）");
        form.body.addView(pickMembers);
        pickMembers.setOnClickListener(v -> {
            ArrayList<String> ids = new ArrayList<>(candidates.keySet());
            boolean[] checked = new boolean[ids.size()];
            for (int i = 0; i < ids.size(); i++) checked[i] = members.contains(ids.get(i));
            if (ids.isEmpty()) { app.tell("请先添加可用线路"); return; }
            app.show(new AlertDialog.Builder(app).setTitle("固定成员").setMultiChoiceItems(
                    candidates.values().toArray(new String[0]), checked, (d, index, enabled) -> checked[index] = enabled)
                    .setNegativeButton("取消", null).setPositiveButton("确定", (d, which) -> {
                        for (int i = 0; i < ids.size(); i++) {
                            if (checked[i]) members.add(ids.get(i)); else members.remove(ids.get(i));
                        }
                        pickMembers.setText("选择成员（" + members.size() + "）");
                    }).create());
        });
        LinkedHashMap<String, String> sources = new LinkedHashMap<>();
        sources.put("", "不跟随");
        sources.putAll(options("sources"));
        form.choose(group, "follow_source_id", "自动加入来源线路", sources);
        if (auto) {
            form.protectedLink(group, "test_url", "测速地址", "可选");
            form.text(group, "interval", "间隔", "3m");
        }
        form.show(auto ? "自动测速组" : "手动选择组", "groups", () -> {
            group.put("mode", mode).put("members", new JSONArray(members));
            String selected = group.optString("selected");
            JSONObject chosen = app.find("lines", selected);
            boolean followed = chosen != null && !group.optString("follow_source_id").isEmpty()
                    && group.optString("follow_source_id").equals(chosen.optString("source_id"));
            if (!followed && !members.contains(selected)) group.remove("selected");
        });
    }

    private void ruleSet(JSONObject rule, String kind) {
        Form form = new Form(rule);
        boolean remote = "remote".equals(kind);
        if (remote) {
            form.protectedLink(rule, "url", "规则集链接", "https://…");
            LinkedHashMap<String, String> formats = new LinkedHashMap<>();
            formats.put("", "自动");
            formats.put("binary", "二进制 .srs");
            formats.put("source", "JSON");
            form.choose(rule, "format", "格式", formats);
            LinkedHashMap<String, String> download = exits();
            download.remove("block");
            download.put("", "默认");
            form.choose(rule, "download_detour", "下载出口", download);
            form.text(rule, "update_interval", "更新间隔", "1d");
        } else {
            form.listField(rule, "domains", "域名");
            form.listField(rule, "domain_suffixes", "域名后缀");
            form.listField(rule, "domain_keywords", "域名关键词");
            form.listField(rule, "domain_regexes", "域名正则");
            form.listField(rule, "ip_cidrs", "IP 网段");
            JSONArray ports = rule.optJSONArray("ports"), ranges = rule.optJSONArray("port_ranges");
            ArrayList<String> existing = new ArrayList<>();
            for (JSONArray list : new JSONArray[]{ports, ranges}) {
                for (int i = 0; list != null && i < list.length(); i++) existing.add(list.optString(i));
            }
            EditText input = form.input("端口", "每行一项，如 443 或 8000:9000", String.join("\n", existing), true);
            input.setMinLines(2);
            form.writers.add(() -> {
                JSONArray numbers = new JSONArray(), spans = new JSONArray();
                for (String item : value(input).split("\n")) {
                    String port = item.trim();
                    if (port.isEmpty()) continue;
                    if (port.contains(":") || port.contains("-")) spans.put(port);
                    else {
                        int number;
                        try { number = Integer.parseInt(port); }
                        catch (NumberFormatException ignored) { number = 0; }
                        if (number < 1 || number > 65535) {
                            input.setError("每行填写一个端口或端口范围");
                            input.requestFocus();
                            throw new IllegalArgumentException();
                        }
                        numbers.put(number);
                    }
                }
                rule.put("ports", numbers).put("port_ranges", spans);
            });
        }
        form.show(remote ? "远程规则集" : "内联规则集", "rule_sets", () -> rule.put("kind", kind));
    }

    private void scenario(JSONObject scene) {
        Form form = new Form(scene);
        form.choose(scene, "final_line_id", "兜底出口", exits());
        form.label("规则（按顺序匹配）");
        LinearLayout rows = app.column();
        form.body.addView(rows);
        ArrayList<JSONObject> rules = new ArrayList<>();
        JSONArray original = scene.optJSONArray("rules");
        for (int i = 0; original != null && i < original.length(); i++) rules.add(original.optJSONObject(i));
        bindRules(rows, rules);
        Button add = new Button(app);
        add.setText("＋ 添加规则");
        add.setOnClickListener(v -> editRule(rows, rules, -1));
        form.body.addView(add);
        form.show(scene.has("id") ? "编辑场景" : "新建场景", "scenarios", () -> scene.put("rules", new JSONArray(rules)));
    }

    private void bindRules(LinearLayout rows, ArrayList<JSONObject> rules) {
        rows.removeAllViews();
        for (int i = 0; i < rules.size(); i++) {
            int index = i;
            JSONObject rule = rules.get(i);
            JSONObject ruleSet = app.find("rule_sets", rule.optString("rule_set_id"));
            String label = (ruleSet == null ? "不可用" : app.displayName("rule_sets", ruleSet))
                    + " → " + app.name(rule.optString("line_id"));
            String state = (!rule.optBoolean("enabled", true) ? "已停用 " : "") + (rule.optBoolean("invert") ? "反选" : "");
            rows.addView(app.entry(label, state.trim(), "⋯", false, view -> {
                PopupMenu menu = new PopupMenu(app, view);
                menu.getMenu().add("编辑").setOnMenuItemClickListener(item -> {
                    editRule(rows, rules, index);
                    return true;
                });
                if (index > 0) menu.getMenu().add("上移").setOnMenuItemClickListener(item -> {
                    Collections.swap(rules, index, index - 1); bindRules(rows, rules); return true;
                });
                if (index + 1 < rules.size()) menu.getMenu().add("下移").setOnMenuItemClickListener(item -> {
                    Collections.swap(rules, index, index + 1); bindRules(rows, rules); return true;
                });
                menu.getMenu().add("删除").setOnMenuItemClickListener(item -> {
                    rules.remove(index); bindRules(rows, rules); return true;
                });
                menu.show();
            }));
        }
    }

    private void editRule(LinearLayout rows, ArrayList<JSONObject> rules, int index) {
        if (app.items("rule_sets").length() == 0) { app.tell("请先创建规则集"); return; }
        JSONObject rule = index < 0 ? new JSONObject() : rules.get(index);
        Form form = new Form(rule, false);
        form.choose(rule, "rule_set_id", "规则集", options("rule_sets"));
        form.choose(rule, "line_id", "出口", exits());
        form.toggle(rule, "enabled", "启用", true);
        form.toggle(rule, "invert", "反选", false);
        ScrollView scroll = new ScrollView(app);
        scroll.addView(form.body);
        app.show(new AlertDialog.Builder(app).setTitle(index < 0 ? "添加规则" : "编辑规则").setView(scroll)
                .setNegativeButton("取消", null).setPositiveButton("确定", (d, i) -> {
                    try {
                        for (Apply writer : form.writers) writer.run();
                        if (index < 0) rules.add(rule);
                        bindRules(rows, rules);
                    } catch (JSONException | IllegalArgumentException e) { app.tell("无法保存规则"); }
                }).create());
    }

    void settings(JSONObject current) {
        JSONObject draft;
        try { draft = new JSONObject(current.toString()); }
        catch (JSONException e) { app.tell("无法读取设置"); return; }
        Form form = new Form(draft, false);
        LinkedHashMap<String, String> modes = new LinkedHashMap<>();
        modes.put("auto", "自动");
        modes.put("prefer_ipv4", "优先 IPv4");
        modes.put("ipv4_only", "仅 IPv4");
        form.choose(draft, "ipv6_mode", "IPv6", modes);
        form.text(draft, "remote_dns_server", "DNS 服务器", "1.1.1.1");
        form.text(draft, "remote_dns_path", "DNS 路径", "/dns-query");
        form.show("网络与 DNS", "settings", () -> {});
    }
}
