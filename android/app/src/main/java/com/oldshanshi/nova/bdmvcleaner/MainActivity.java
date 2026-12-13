package com.oldshanshi.nova.bdmvcleaner;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Context;
import android.content.DialogInterface;
import android.content.res.Configuration;
import android.os.Bundle;
import android.view.View;
import android.widget.Button;
import android.widget.ScrollView;
import android.widget.TextView;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Minimal, remote friendly front end for Nova's BDMV fragment clean up.
 *
 * Everything privileged happens in "su -M -c sh <assets/cleaner.sh> ...";
 * this screen only shows the numbers and asks for confirmation.
 */
public class MainActivity extends Activity implements View.OnClickListener {

    private static final int T_INFO = 120;
    private static final int T_SCAN = 180;
    private static final int T_RUN = 600;
    private static final int T_RESTORE = 240;

    private static final String PREFS = "nova_bdmv_cleaner";
    private static final String KEY_LANG = "language";

    private TextView infoView;
    private TextView statusView;
    private ScrollView scrollView;
    private Button btnScan;
    private Button btnRun;
    private Button btnRestore;
    private Button btnLanguage;

    private final ExecutorService io = Executors.newSingleThreadExecutor();
    private File helperFile;
    private String pkg = "";
    private boolean busy;
    private boolean rootOk;
    private boolean mountMaster;

    // ------------------------------------------------------------ lifecycle

    @Override
    protected void attachBaseContext(Context base) {
        super.attachBaseContext(withLanguage(base));
    }

    /** Applies the language picked in the app, or the system one when unset. */
    private static Context withLanguage(Context base) {
        String tag = base.getSharedPreferences(PREFS, MODE_PRIVATE).getString(KEY_LANG, "");
        if (tag == null || tag.isEmpty()) {
            return base;
        }
        Locale locale = Locale.forLanguageTag(tag);
        Configuration config = new Configuration(base.getResources().getConfiguration());
        config.setLocale(locale);
        config.setLayoutDirection(locale);
        return base.createConfigurationContext(config);
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(R.layout.activity_main);

        infoView = (TextView) findViewById(R.id.info);
        statusView = (TextView) findViewById(R.id.status);
        scrollView = (ScrollView) findViewById(R.id.scroll);
        btnScan = (Button) findViewById(R.id.btn_scan);
        btnRun = (Button) findViewById(R.id.btn_run);
        btnRestore = (Button) findViewById(R.id.btn_restore);
        btnLanguage = (Button) findViewById(R.id.btn_language);

        btnScan.setOnClickListener(this);
        btnRun.setOnClickListener(this);
        btnRestore.setOnClickListener(this);
        btnLanguage.setOnClickListener(this);
        btnScan.requestFocus();

        helperFile = new File(getFilesDir(), "cleaner.sh");
        installHelper();

        bootstrap();
    }

    @Override
    public void onClick(View v) {
        if (v == btnLanguage) {
            showLanguageDialog();
            return;
        }
        if (busy) {
            return;
        }
        if (v == btnScan) {
            scan();
        } else if (v == btnRun) {
            startRunFlow();
        } else if (v == btnRestore) {
            startRestoreFlow();
        }
    }

    // ------------------------------------------------------------- language

    /**
     * Language list comes from R.array.language_tags, so a new translation
     * only needs resources: values-<tag>/strings.xml, the tag in the array
     * and a language_name_<tag> entry.
     */
    private void showLanguageDialog() {
        final String[] tags = getResources().getStringArray(R.array.language_tags);
        final String[] labels = new String[tags.length];
        for (int i = 0; i < tags.length; i++) {
            if (tags[i].isEmpty()) {
                labels[i] = getString(R.string.language_follow_system);
                continue;
            }
            String key = "language_name_" + tags[i].toLowerCase(Locale.ROOT).replace('-', '_');
            int id = getResources().getIdentifier(key, "string", getPackageName());
            labels[i] = id != 0 ? getString(id) : tags[i];
        }

        String current = getSharedPreferences(PREFS, MODE_PRIVATE).getString(KEY_LANG, "");
        int checked = 0;
        for (int i = 0; i < tags.length; i++) {
            if (tags[i].equals(current)) {
                checked = i;
            }
        }

        new AlertDialog.Builder(this)
                .setTitle(R.string.language_title)
                .setSingleChoiceItems(labels, checked, new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        dialog.dismiss();
                        getSharedPreferences(PREFS, MODE_PRIVATE)
                                .edit()
                                .putString(KEY_LANG, tags[which])
                                .apply();
                        recreate();
                    }
                })
                .setNegativeButton(R.string.cancel, null)
                .show();
    }

    // ------------------------------------------------------------ plumbing

    private void installHelper() {
        InputStream in = null;
        FileOutputStream out = null;
        try {
            in = getAssets().open("cleaner.sh");
            out = new FileOutputStream(helperFile);
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) {
                out.write(buf, 0, n);
            }
        } catch (IOException ignored) {
            // reported by the first su call
        } finally {
            if (in != null) {
                try {
                    in.close();
                } catch (IOException ignored) {
                }
            }
            if (out != null) {
                try {
                    out.close();
                } catch (IOException ignored) {
                }
            }
        }
    }

    private String cmd(String mode, String... extra) {
        StringBuilder sb = new StringBuilder("sh '");
        sb.append(helperFile.getAbsolutePath()).append("' ").append(mode);
        sb.append(" '").append(pkg).append('\'');
        for (String e : extra) {
            sb.append(" '").append(e).append('\'');
        }
        return sb.toString();
    }

    private void setBusy(final boolean busy, final String status) {
        this.busy = busy;
        btnScan.setEnabled(!busy);
        btnRun.setEnabled(!busy);
        btnRestore.setEnabled(!busy);
        if (status != null) {
            statusView.setText(status);
        }
        if (busy) {
            scrollView.scrollTo(0, 0);
        }
    }

    private void showStatus(String text) {
        statusView.setText(text);
        scrollView.scrollTo(0, 0);
        if (btnScan.isEnabled()) {
            btnScan.requestFocus();
        }
    }

    // ---------------------------------------------------------------- info

    /**
     * Finds a root shell that can really see /data/data: Magisk's -M flag
     * (global mount namespace) is needed when a plain su inherits the
     * app's masked view of it.
     */
    private void bootstrap() {
        statusView.setText(R.string.status_idle);
        io.execute(new Runnable() {
            @Override
            public void run() {
                Helper masterProbe = Helper.su(true, "id -u", T_INFO);
                boolean master = "0".equals(masterProbe.firstLine());
                boolean root = master;
                if (!root) {
                    root = "0".equals(Helper.su(false, "id -u", T_INFO).firstLine());
                }
                mountMaster = master;
                rootOk = root;
                final Helper info = root ? Helper.su(mountMaster, cmd("info"), T_INFO) : null;
                final boolean rootFound = root;
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        if (!rootFound) {
                            infoView.setText(R.string.info_no_root);
                            setBusy(false, describe(masterProbe));
                            return;
                        }
                        onInfo(info, true);
                    }
                });
            }
        });
    }

    private void refresh(final boolean thenScan) {
        io.execute(new Runnable() {
            @Override
            public void run() {
                final Helper h = Helper.su(mountMaster, cmd("info"), T_INFO);
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        onInfo(h, thenScan);
                    }
                });
            }
        });
    }

    private void onInfo(Helper h, boolean thenScan) {
        if (h.silent() || h.ioError != null || h.errorCode() != null) {
            rootOk = false;
            infoView.setText(R.string.info_no_root);
            setBusy(false, describe(h));
            return;
        }
        rootOk = true;
        pkg = h.text("PKG");

        String state = getString(h.text("NOVA_PID").isEmpty()
                ? R.string.info_state_closed : R.string.info_state_running);
        String version = h.text("NOVA_VERSION");
        String line1 = getString(R.string.info_line1, pkg,
                version.isEmpty() ? getString(R.string.info_version_unknown) : version, state);

        StringBuilder sb = new StringBuilder(line1).append('\n');
        int size = h.num("DB_SIZE", 0);
        sb.append(getString(R.string.info_line2, h.text("DB"), size(size))).append('\n');
        sb.append(getString(R.string.info_line3, h.text("BACKUP_DIR"), h.num("BACKUP_COUNT", 0))).append('\n');
        sb.append(h.flag("TRIGGERS_OK")
                ? getString(R.string.info_triggers_on)
                : getString(R.string.info_triggers_off));
        infoView.setText(sb.toString());

        if (thenScan) {
            scan();
        } else {
            setBusy(false, null);
        }
    }

    // ---------------------------------------------------------------- scan

    private void scan() {
        if (!rootOk) {
            bootstrap();
            return;
        }
        setBusy(true, getString(R.string.progress_scan));
        io.execute(new Runnable() {
            @Override
            public void run() {
                final Helper h = Helper.su(mountMaster, cmd("scan"), T_SCAN);
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        if (h.errorCode() != null || h.silent()) {
                            setBusy(false, describe(h));
                            return;
                        }
                        setBusy(false, null);
                        showStatus(scanSummary(h));
                    }
                });
            }
        });
    }

    private String scanSummary(Helper h) {
        StringBuilder sb = new StringBuilder(getString(R.string.scan_title)).append('\n');
        sb.append(getString(R.string.scan_fragments,
                num(h, "FRAG_TOTAL"), num(h, "FRAG_SMALL"), num(h, "FRAG_BIG"))).append('\n');
        sb.append(getString(R.string.scan_pending,
                num(h, "TO_DELETE"), num(h, "TO_HIDE"), num(h, "TO_MARK"))).append('\n');
        sb.append(getString(R.string.scan_quality,
                quality(h.text("QC")), num(h, "MOVIE_TOTAL")));
        if (h.flag("NOVA_RUNNING")) {
            sb.append('\n').append(getString(R.string.scan_nova_running));
        }
        return sb.toString();
    }

    // ---------------------------------------------------------- run (clean)

    private void startRunFlow() {
        if (!rootOk) {
            bootstrap();
            return;
        }
        setBusy(true, getString(R.string.progress_scan));
        io.execute(new Runnable() {
            @Override
            public void run() {
                final Helper h = Helper.su(mountMaster, cmd("scan"), T_SCAN);
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        if (h.errorCode() != null || h.silent()) {
                            setBusy(false, describe(h));
                            return;
                        }
                        setBusy(false, null);
                        confirmRun(h);
                    }
                });
            }
        });
    }

    private void confirmRun(final Helper h) {
        int small = h.num("FRAG_SMALL", 0);
        int big = h.num("FRAG_BIG", 0);
        int del = h.num("TO_DELETE", 0);
        int hide = h.num("TO_HIDE", 0);
        int mark = h.num("TO_MARK", 0);

        boolean cleaned = (del == 0 && hide == 0 && mark == 0);
        boolean guards = h.num("TRIGGERS", 0) >= 2;
        if (cleaned && guards) {
            showStatus(getString(R.string.nothing_to_do,
                    count(h.num("FRAG_TOTAL", 0)), count(small)));
            return;
        }

        // fragments already handled: the only thing left is the trigger install
        String message = cleaned
                ? getString(R.string.confirm_run_triggers_only)
                : getString(R.string.confirm_run_message,
                count(small), count(del), count(hide), count(mark), count(big));
        int title = cleaned ? R.string.confirm_triggers_title : R.string.confirm_run_title;

        showStatus(scanSummary(h));
        new AlertDialog.Builder(this)
                .setTitle(title)
                .setMessage(message)
                .setPositiveButton(R.string.confirm_run_ok, new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        doRun();
                    }
                })
                .setNegativeButton(R.string.cancel, new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        showStatus(scanSummary(h));
                    }
                })
                .show();
    }

    private void doRun() {
        setBusy(true, getString(R.string.progress_run));
        io.execute(new Runnable() {
            @Override
            public void run() {
                final Helper h = Helper.su(mountMaster, cmd("run"), T_RUN);
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        if (h.errorCode() != null || h.silent()) {
                            setBusy(false, describe(h));
                            refresh(false);
                            return;
                        }
                        setBusy(false, null);
                        if (h.flag("NOTHING_TO_DO")) {
                            showStatus(getString(R.string.nothing_to_do,
                                    num(h, "FRAG_TOTAL"), "0"));
                        } else {
                            showStatus(runSummary(h));
                        }
                        refresh(false);
                    }
                });
            }
        });
    }

    private String runSummary(Helper h) {
        StringBuilder sb = new StringBuilder(getString(R.string.run_title)).append('\n');
        sb.append(getString(R.string.run_counts,
                num(h, "DELETED"), num(h, "MARKED"), num(h, "HIDDEN"))).append('\n');
        sb.append(getString(R.string.run_verify,
                num(h, "LEFT"), num(h, "UNMARK"), num(h, "UNHIDE"),
                num(h, "BIG_HIDDEN"))).append('\n');
        sb.append(getString(R.string.scan_quality,
                quality(h.text("QC")), num(h, "MOVIE_TOTAL"))).append('\n');
        sb.append(getString(R.string.run_triggers, h.num("TRIGGERS", 0))).append('\n');
        String backup = h.text("BACKUP");
        if (!backup.isEmpty()) {
            sb.append(getString(R.string.run_backup,
                    backup.substring(backup.lastIndexOf('/') + 1),
                    size(h.num("BACKUP_BYTES", 0)))).append('\n');
        }
        sb.append(getString(R.string.run_footer));
        return sb.toString();
    }

    // ------------------------------------------------------------- restore

    private void startRestoreFlow() {
        if (!rootOk) {
            bootstrap();
            return;
        }
        setBusy(true, getString(R.string.progress_backups));
        io.execute(new Runnable() {
            @Override
            public void run() {
                final Helper h = Helper.su(mountMaster, cmd("backups"), T_INFO);
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        if (h.errorCode() != null || h.silent()) {
                            setBusy(false, describe(h));
                            return;
                        }
                        setBusy(false, null);
                        chooseBackup(h);
                    }
                });
            }
        });
    }

    private void chooseBackup(Helper h) {
        statusView.setText(R.string.status_pick_backup);
        List<String> paths = new ArrayList<String>();
        List<String> labels = new ArrayList<String>();
        for (String entry : h.all("BACKUP")) {
            String[] parts = entry.split("\\|");
            String path = parts[0];
            if (path.isEmpty()) {
                continue;
            }
            paths.add(path);
            StringBuilder label = new StringBuilder(path.substring(path.lastIndexOf('/') + 1));
            if (parts.length > 1) {
                try {
                    label.append("   ").append(size(Long.parseLong(parts[1].trim())));
                } catch (NumberFormatException ignored) {
                }
            }
            if (parts.length > 2) {
                label.append("   ").append(parts[2]);
            }
            labels.add(label.toString());
        }
        if (paths.isEmpty()) {
            showStatus(getString(R.string.restore_empty, h.text("BACKUP_DIR")));
            return;
        }

        final List<String> target = paths;
        new AlertDialog.Builder(this)
                .setTitle(R.string.restore_pick_title)
                .setItems(labels.toArray(new String[labels.size()]),
                        new DialogInterface.OnClickListener() {
                            @Override
                            public void onClick(DialogInterface dialog, int which) {
                                confirmRestore(target.get(which));
                            }
                        })
                .setNegativeButton(R.string.cancel, null)
                .show();
    }

    private void confirmRestore(final String path) {
        String name = path.substring(path.lastIndexOf('/') + 1);
        new AlertDialog.Builder(this)
                .setTitle(R.string.restore_confirm_title)
                .setMessage(getString(R.string.restore_confirm_message, name))
                .setPositiveButton(R.string.restore_ok, new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        doRestore(path);
                    }
                })
                .setNegativeButton(R.string.cancel, null)
                .show();
    }

    private void doRestore(final String path) {
        setBusy(true, getString(R.string.progress_restore));
        io.execute(new Runnable() {
            @Override
            public void run() {
                final Helper h = Helper.su(mountMaster, cmd("restore", path), T_RESTORE);
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        if (h.errorCode() != null || h.silent()) {
                            setBusy(false, describe(h));
                            refresh(false);
                            return;
                        }
                        String from = h.text("RESTORED_FROM");
                        StringBuilder sb = new StringBuilder(getString(R.string.restore_title)).append('\n');
                        sb.append(getString(R.string.restore_source,
                                from.substring(from.lastIndexOf('/') + 1))).append('\n');
                        sb.append(getString(R.string.restore_counts,
                                h.text("COUNTS").replace("/", " / "),
                                quality(h.text("QC")))).append('\n');
                        sb.append(getString(R.string.restore_triggers,
                                h.num("TRIGGERS_REMOVED", 0))).append('\n');
                        sb.append(getString(R.string.restore_footer));
                        setBusy(false, null);
                        showStatus(sb.toString());
                        refresh(false);
                    }
                });
            }
        });
    }

    // -------------------------------------------------------------- wording

    private String describe(Helper h) {
        if (h.ioError != null) {
            return getString(R.string.err_no_su, h.ioError);
        }
        if (h.timedOut) {
            return getString(R.string.err_timeout);
        }
        String code = h.errorCode();
        if (code == null) {
            return getString(R.string.err_root);
        }
        if ("E_ROOT".equals(code)) {
            return getString(R.string.err_root);
        }
        if ("E_SQLITE".equals(code)) {
            return getString(R.string.err_sqlite);
        }
        if ("E_NO_NOVA".equals(code)) {
            return getString(R.string.err_no_nova);
        }
        if ("E_MASKED".equals(code)) {
            return getString(R.string.err_masked);
        }
        if ("E_NO_DB".equals(code)) {
            return getString(R.string.err_no_db);
        }
        if ("E_SCHEMA".equals(code)) {
            return getString(R.string.err_schema, h.text("DETAIL"));
        }
        if ("E_LOCKED".equals(code)) {
            return getString(R.string.err_locked);
        }
        if ("E_CORRUPT".equals(code)) {
            return getString(R.string.err_corrupt);
        }
        if ("E_STOP_NOVA".equals(code)) {
            return getString(R.string.err_stop_nova);
        }
        if ("E_BACKUP".equals(code) || "E_BACKUP_VERIFY".equals(code)) {
            return getString(R.string.err_backup);
        }
        if ("E_QC".equals(code)) {
            return getString(R.string.err_qc);
        }
        if ("E_WRITE".equals(code)) {
            return getString(R.string.err_write, h.text("DETAIL"));
        }
        if ("E_NO_BACKUP".equals(code)) {
            return getString(R.string.err_no_backup);
        }
        if ("E_RESTORE".equals(code)) {
            return getString(R.string.err_restore);
        }
        if ("E_ARGS".equals(code) || "E_SCAN".equals(code)) {
            return getString(R.string.err_read, h.text("DETAIL"));
        }
        return getString(R.string.err_generic, code, h.text("DETAIL"));
    }

    private String quality(String qc) {
        if (qc == null || qc.isEmpty()) {
            return getString(R.string.quality_unknown);
        }
        return "ok".equals(qc) ? getString(R.string.quality_ok) : getString(R.string.quality_bad, qc);
    }

    private String num(Helper h, String key) {
        return count(h.num(key, 0));
    }

    private static String count(int value) {
        return String.format(Locale.getDefault(), "%,d", value);
    }

    private static String size(long bytes) {
        if (bytes <= 0) {
            return "0 B";
        }
        if (bytes < 1024 * 1024) {
            return String.format(Locale.getDefault(), "%.0f KB", bytes / 1024.0);
        }
        if (bytes < 1024L * 1024 * 1024) {
            return String.format(Locale.getDefault(), "%.1f MB", bytes / (1024.0 * 1024));
        }
        return String.format(Locale.getDefault(), "%.2f GB", bytes / (1024.0 * 1024 * 1024));
    }
}
