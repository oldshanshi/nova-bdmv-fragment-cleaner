package com.oldshanshi.nova.bdmvcleaner;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Runs one "su -c <command>" call and splits the answer into
 * KEY=value pairs (the helper script protocol) plus a raw log.
 */
final class Helper {

    final Map<String, String> kv = new LinkedHashMap<String, String>();
    final Map<String, List<String>> multi = new LinkedHashMap<String, List<String>>();
    final StringBuilder raw = new StringBuilder();

    int exitCode = -1;
    boolean timedOut;
    String ioError;
    boolean mountMaster;

    private Helper() {
    }

    static Helper su(String command, int timeoutSeconds) {
        return su(false, command, timeoutSeconds);
    }

    /**
     * Runs "su [-M] -c <command>".  -M (Magisk "mount master") asks for the
     * global mount namespace: without it an app started shell can see a
     * masked /data/data that holds only a couple of packages, so other
     * apps' private databases are invisible.
     */
    static Helper su(boolean mountMaster, String command, int timeoutSeconds) {
        Helper h = new Helper();
        h.mountMaster = mountMaster;
        Process process;
        try {
            String[] argv = mountMaster
                    ? new String[]{"su", "-M", "-c", command}
                    : new String[]{"su", "-c", command};
            process = new ProcessBuilder(argv)
                    .redirectErrorStream(true)
                    .start();
        } catch (IOException e) {
            h.ioError = e.getMessage() == null ? e.toString() : e.getMessage();
            return h;
        }

        final Process running = process;
        Thread killer = new Thread(new Runnable() {
            @Override
            public void run() {
                try {
                    Thread.sleep(timeoutSeconds * 1000L);
                } catch (InterruptedException ignored) {
                    return;
                }
                running.destroy();
            }
        });
        killer.setDaemon(true);
        killer.start();

        BufferedReader reader = null;
        try {
            reader = new BufferedReader(new InputStreamReader(process.getInputStream(), "UTF-8"));
            String line;
            while ((line = reader.readLine()) != null) {
                h.feed(line);
            }
            h.exitCode = process.waitFor();
        } catch (InterruptedException ignored) {
            process.destroy();
        } catch (IOException ignored) {
            process.destroy();
        } finally {
            killer.interrupt();
            if (reader != null) {
                try {
                    reader.close();
                } catch (IOException ignored) {
                }
            }
            process.destroy();
        }
        return h;
    }

    private void feed(String line) {
        android.util.Log.d("NovaBdmvCleaner", line);
        raw.append(line).append('\n');
        int eq = line.indexOf('=');
        if (eq > 0) {
            String key = line.substring(0, eq);
            boolean valid = true;
            for (int i = 0; i < key.length(); i++) {
                char c = key.charAt(i);
                boolean ok = (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
                if (!ok || (i == 0 && (c < 'A' || c > 'Z'))) {
                    valid = false;
                    break;
                }
            }
            if (valid) {
                String value = line.substring(eq + 1);
                kv.put(key, value);
                List<String> list = multi.get(key);
                if (list == null) {
                    list = new ArrayList<String>();
                    multi.put(key, list);
                }
                list.add(value);
            }
        }
    }

    String get(String key) {
        return kv.get(key);
    }

    /** All values of a key that can repeat (BACKUP=...). */
    List<String> all(String key) {
        List<String> list = multi.get(key);
        return list == null ? new ArrayList<String>() : list;
    }

    String text(String key) {
        String v = kv.get(key);
        return v == null ? "" : v;
    }

    /** First non empty line of the raw output (used for "id -u" probes). */
    String firstLine() {
        for (String line : raw.toString().split("\n")) {
            String t = line.trim();
            if (!t.isEmpty()) {
                return t;
            }
        }
        return "";
    }

    int num(String key) {
        return num(key, -1);
    }

    int num(String key, int fallback) {
        String v = kv.get(key);
        if (v == null) {
            return fallback;
        }
        try {
            return Integer.parseInt(v.trim());
        } catch (NumberFormatException e) {
            return fallback;
        }
    }

    boolean flag(String key) {
        return "1".equals(kv.get(key));
    }

    String errorCode() {
        return kv.get("ERROR");
    }

    String detail() {
        return kv.get("DETAIL");
    }

    /** su produced no protocol output at all: no su binary, or the grant was denied. */
    boolean silent() {
        return kv.isEmpty() && ioError == null;
    }
}
