package com.kafeifei.xdial;

import android.app.Instrumentation;
import android.content.Context;
import android.content.Intent;
import android.os.SystemClock;
import android.view.View;
import android.view.ViewGroup;
import android.view.inspector.WindowInspector;
import android.widget.AdapterView;
import android.widget.EditText;
import android.widget.TextView;

import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.filters.SdkSuppress;
import androidx.test.platform.app.InstrumentationRegistry;

import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.After;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;

import java.io.File;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.UUID;
import java.util.concurrent.FutureTask;
import java.util.function.Predicate;

import static org.junit.Assert.*;

/** Exercise real screens and dialogs without sending input to other apps or starting a VPN. */
@RunWith(AndroidJUnit4.class)
@SdkSuppress(minSdkVersion = 29) // WindowInspector exposes only windows in this process.
public final class EditorFlowTest {
    private final Instrumentation instrumentation = InstrumentationRegistry.getInstrumentation();
    private final String original = UUID.randomUUID().toString();
    private final String replacement = UUID.randomUUID().toString();
    private MainActivity activity;
    private File encrypted;

    @Before public void startEmptyDebugApp() {
        Context app = instrumentation.getTargetContext();
        assertEquals("com.kafeifei.xdial.debug", app.getPackageName());
        File dir = app.getNoBackupFilesDir();
        String[] contents = dir.list();
        assertNotNull(contents);
        assertEquals("Use a fresh debug install", 0, contents.length);
        encrypted = new File(dir, "library.enc");
        Intent launch = new Intent(app, MainActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        activity = (MainActivity) instrumentation.startActivitySync(launch);
    }

    @After public void finishAndRemoveOurFixture() throws Exception {
        if (activity == null) return;
        instrumentation.runOnMainSync(activity::finish);
        instrumentation.waitForIdleSync();
        if (!encrypted.exists()) return;
        JSONObject data = ProfileStore.read(activity);
        JSONObject library = data.getJSONObject("library");
        JSONArray lines = library.getJSONArray("lines");
        assertEquals(1, lines.length());
        assertEquals(1, library.getJSONArray("scenarios").length());
        for (String key : new String[]{"sources", "rule_sets", "groups"}) {
            assertTrue(library.optJSONArray(key) == null || library.getJSONArray(key).length() == 0);
        }
        JSONObject secrets = data.getJSONObject("credentials");
        assertEquals(1, secrets.length());
        String saved = secrets.optString(lines.getJSONObject(0).optString("credential_ref"));
        assertTrue("Unexpected data in debug sandbox", original.equals(saved) || replacement.equals(saved));
        ProfileStore.clear(activity);
    }

    @Test public void createEditAndExplainWithoutConnecting() throws Exception {
        see("＋ 导入");
        tap("配置");
        tap("线路");
        tap("SOCKS");
        fill("名称", "测试出口");
        fill("服务器", "192.0.2.1");
        fill("端口", "1080");
        fill("用户名", "example");
        fill("密码", original);
        tap("保存");
        see("我的配置");
        byte[] before = Files.readAllBytes(encrypted.toPath());

        tap("线路");
        tap("测试出口  ·  SOCKS");
        see("编辑 SOCKS");
        await("password must not be revealed", root -> {
            EditText password = input(root, "密码");
            return password != null && password.length() == 0;
        });
        fill("名称", "备用出口");
        fill("服务器", "192.0.2.2");
        tap("保存");
        await("credential change warning", root -> {
            View save = label(root, "保存");
            return save != null && save.isEnabled() && label(activity.getWindow().getDecorView(),
                    "服务器或认证设置有变，请重新填写凭据") != null;
        });
        assertTrue("Failed edit changed the profile", Arrays.equals(before, Files.readAllBytes(encrypted.toPath())));
        await("preserved draft", root -> "备用出口".contentEquals(input(root, "名称").getText())
                && "192.0.2.2".contentEquals(input(root, "服务器").getText()));
        fill("密码", replacement);
        tap("保存");
        see("我的配置");
        JSONObject data = ProfileStore.read(activity);
        JSONObject line = data.getJSONObject("library").getJSONArray("lines").getJSONObject(0);
        assertTrue("Unexpected server", "192.0.2.2".equals(line.optString("server")));
        JSONObject secrets = data.getJSONObject("credentials");
        assertEquals(1, secrets.length());
        assertTrue("Password was not replaced", replacement.equals(secrets.optString(line.optString("credential_ref"))));

        tap("连接");
        see("未连接");
        see("备用出口");
        tap("诊断与设置");
        tap("分流测试");
        fill("输入网址或 IP，如 example.com", "www.example.org");
        tap("测试");
        await("selected exit in routing explanation", root -> find(root, v -> v instanceof TextView
                && ((TextView) v).getText().toString().startsWith("出口  ·  备用出口\n")) != null);
        tap("关闭");
        tap("连接");
        see("未连接");
    }

    // UI work and assertions run on the main thread. The test thread waits between
    // attempts so asynchronous profile saves can render or re-enable the dialog.
    private void await(String step, Predicate<View> operation) throws Exception {
        long deadline = SystemClock.elapsedRealtime() + 120_000;
        do {
            FutureTask<Boolean> attempt = new FutureTask<>(() -> {
                for (View root : WindowInspector.getGlobalWindowViews()) {
                    if (root.hasWindowFocus() && root.isShown()
                            && activity.getPackageName().equals(root.getContext().getPackageName())) {
                        return operation.test(root);
                    }
                }
                return false;
            });
            instrumentation.runOnMainSync(attempt);
            if (attempt.get()) return;
            SystemClock.sleep(150);
        } while (SystemClock.elapsedRealtime() < deadline);
        fail("Timed out waiting for " + step);
    }

    private static View find(View view, Predicate<View> matches) {
        if (view.getVisibility() != View.VISIBLE) return null;
        if (matches.test(view)) return view;
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup) view;
            for (int i = 0; i < group.getChildCount(); i++) {
                View child = find(group.getChildAt(i), matches);
                if (child != null) return child;
            }
        }
        return null;
    }

    private static View label(View root, String text) {
        return find(root, v -> v instanceof TextView && !(v instanceof EditText)
                && text.contentEquals(((TextView) v).getText()));
    }

    private static EditText input(View root, String field) {
        return (EditText) find(root, v -> v instanceof EditText && (field.equals(v.getContentDescription())
                || field.equals(((EditText) v).getHint())));
    }

    private void see(String text) throws Exception {
        await(text, root -> label(root, text) != null);
    }

    private void fill(String field, String value) throws Exception {
        await(field, root -> {
            EditText input = input(root, field);
            if (input == null || !input.isEnabled()) return false;
            input.setText(value);
            return true;
        });
    }

    private void tap(String text) throws Exception {
        await(text, root -> {
            View child = label(root, text);
            while (child != null && child.isEnabled()) {
                if (child.getParent() instanceof AdapterView) {
                    AdapterView<?> list = (AdapterView<?>) child.getParent();
                    int index = list.getPositionForView(child);
                    return index >= 0 && list.performItemClick(child, index, list.getItemIdAtPosition(index));
                }
                if (child.isClickable()) return child.performClick();
                child = child.getParent() instanceof View ? (View) child.getParent() : null;
            }
            return false;
        });
    }
}
