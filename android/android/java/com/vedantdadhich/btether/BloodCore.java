package com.vedantdadhich.btether;

import android.util.Log;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * JNI boundary to the Blood core in libbtether.so.
 *
 * Contract (owned by ws/apps/btether):
 *   nativeVersion() -> int
 *   nativeCreate(filesDirUtf8) -> handle (0 = failure)
 *   nativeOnPacket(handle, lineUtf8) -> JSON envelope bytes (may be null/empty)
 *   nativeOnEvent(handle, eventJsonUtf8) -> JSON envelope bytes (may be null/empty)
 *   nativeDestroy(handle)
 *
 * Envelope: {"send":["<json line>", ...], "actions":[{"type":"...", ...}, ...]}
 *
 * The library is a push API: there is no nativePoll. Everything the core wants to do is
 * returned synchronously from nativeOnPacket / nativeOnEvent and dispatched via {@link Sink}.
 * Failures (missing symbols in a stub .so, bad JSON, exceptions) degrade to an empty Result.
 */
public final class BloodCore {
    private static final String TAG = "btether-core";
    private static final boolean LOADED;

    static {
        boolean ok = false;
        try {
            System.loadLibrary("btether");
            ok = true;
        } catch (Throwable t) {
            Log.e(TAG, "System.loadLibrary(\"btether\") failed", t);
        }
        LOADED = ok;
    }

    private BloodCore() {}

    // Package-private natives; JNI symbol names are derived from this class's package/name.
    static native int nativeVersion();
    static native long nativeCreate(byte[] filesDirUtf8);
    static native byte[] nativeOnPacket(long handle, byte[] lineUtf8);
    static native byte[] nativeOnEvent(long handle, byte[] eventJson);
    static native void nativeDestroy(long handle);

    public static boolean isLibraryLoaded() {
        return LOADED;
    }

    public static final class CoreException extends Exception {
        public CoreException(String message) {
            super(message);
        }

        public CoreException(String message, Throwable cause) {
            super(message, cause);
        }
    }

    /** Safe wrapper around nativeVersion(); returns -1 when the library/symbol is unavailable. */
    public static int version() {
        if (!LOADED) return -1;
        try {
            return nativeVersion();
        } catch (Throwable t) {
            Log.w(TAG, "nativeVersion() unavailable: " + t);
            return -1;
        }
    }

    /** Creates a core handle. Throws CoreException instead of leaking UnsatisfiedLinkError. */
    public static long create(File filesDir) throws CoreException {
        if (!LOADED) throw new CoreException("libbtether.so could not be loaded");
        if (filesDir == null) throw new CoreException("filesDir is null");
        byte[] path = filesDir.getAbsolutePath().getBytes(StandardCharsets.UTF_8);
        try {
            long h = nativeCreate(path);
            if (h == 0L) throw new CoreException("nativeCreate returned NULL handle");
            return h;
        } catch (CoreException e) {
            throw e;
        } catch (UnsatisfiedLinkError e) {
            throw new CoreException("nativeCreate is not exported by libbtether.so (stub build?)");
        } catch (Throwable t) {
            throw new CoreException("nativeCreate threw " + t, t);
        }
    }

    public static Result onPacket(long handle, String line) {
        if (!LOADED || handle == 0L || line == null || line.isEmpty()) return Result.empty();
        try {
            byte[] out = nativeOnPacket(handle, line.getBytes(StandardCharsets.UTF_8));
            return parseResult(out);
        } catch (Throwable t) {
            Log.e(TAG, "nativeOnPacket failed", t);
            return Result.empty();
        }
    }

    public static Result onEvent(long handle, String eventJson) {
        if (!LOADED || handle == 0L || eventJson == null || eventJson.isEmpty()) return Result.empty();
        try {
            byte[] out = nativeOnEvent(handle, eventJson.getBytes(StandardCharsets.UTF_8));
            return parseResult(out);
        } catch (Throwable t) {
            Log.e(TAG, "nativeOnEvent failed", t);
            return Result.empty();
        }
    }

    public static void destroy(long handle) {
        if (!LOADED || handle == 0L) return;
        try {
            nativeDestroy(handle);
        } catch (Throwable t) {
            Log.w(TAG, "nativeDestroy failed: " + t);
        }
    }

    /** Sink for the parsed core envelope. */
    public interface Sink {
        void onSendLine(String jsonLine);

        void onAction(JSONObject action);
    }

    public static void dispatch(Result result, Sink sink) {
        if (result == null || sink == null) return;
        for (String line : result.send) {
            try {
                sink.onSendLine(line);
            } catch (Throwable t) {
                Log.w(TAG, "send sink failed", t);
            }
        }
        for (JSONObject action : result.actions) {
            try {
                sink.onAction(action);
            } catch (Throwable t) {
                Log.w(TAG, "action sink failed", t);
            }
        }
    }

    public static Result parseResult(byte[] raw) {
        if (raw == null || raw.length == 0) return Result.empty();
        return parseResult(new String(raw, StandardCharsets.UTF_8));
    }

    public static Result parseResult(String json) {
        if (json == null) return Result.empty();
        String trimmed = json.trim();
        if (trimmed.isEmpty()) return Result.empty();
        try {
            JSONObject root = new JSONObject(trimmed);
            List<String> send = new ArrayList<>();
            List<JSONObject> actions = new ArrayList<>();

            JSONArray sendArr = root.optJSONArray("send");
            if (sendArr != null) {
                for (int i = 0; i < sendArr.length(); i++) {
                    Object o = sendArr.opt(i);
                    if (o == null || o == JSONObject.NULL) continue;
                    String line;
                    if (o instanceof JSONObject || o instanceof JSONArray) {
                        line = o.toString();
                    } else if (o instanceof String) {
                        line = ((String) o).trim();
                    } else {
                        Log.w(TAG, "ignoring non-JSON send entry at index " + i);
                        continue;
                    }
                    if (line.isEmpty()) continue;
                    if (line.indexOf('\n') >= 0 || line.indexOf('\r') >= 0) {
                        Log.w(TAG, "ignoring multi-line send entry at index " + i);
                        continue;
                    }
                    send.add(line);
                }
            }

            JSONArray actArr = root.optJSONArray("actions");
            if (actArr != null) {
                for (int i = 0; i < actArr.length(); i++) {
                    Object o = actArr.opt(i);
                    if (o instanceof JSONObject) {
                        actions.add((JSONObject) o);
                    } else if (o instanceof String) {
                        try {
                            actions.add(new JSONObject(((String) o).trim()));
                        } catch (JSONException e) {
                            Log.w(TAG, "ignoring unparseable action at index " + i);
                        }
                    }
                }
            }

            if (send.isEmpty() && actions.isEmpty()) return Result.empty();
            return new Result(Collections.unmodifiableList(send), Collections.unmodifiableList(actions));
        } catch (JSONException e) {
            Log.w(TAG, "core returned non-JSON envelope: " + abbreviate(trimmed), e);
            return Result.empty();
        }
    }

    private static String abbreviate(String s) {
        if (s == null) return "null";
        return s.length() <= 240 ? s : s.substring(0, 240) + "...";
    }

    public static final class Result {
        private static final Result EMPTY = new Result(
                Collections.<String>emptyList(), Collections.<JSONObject>emptyList());

        public final List<String> send;
        public final List<JSONObject> actions;

        public Result(List<String> send, List<JSONObject> actions) {
            this.send = send == null ? Collections.<String>emptyList() : send;
            this.actions = actions == null ? Collections.<JSONObject>emptyList() : actions;
        }

        public static Result empty() {
            return EMPTY;
        }

        public boolean isEmpty() {
            return send.isEmpty() && actions.isEmpty();
        }
    }
}
