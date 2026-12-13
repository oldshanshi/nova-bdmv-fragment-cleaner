# Nova BDMV Fragment Cleaner (Android)

An Android TV app that removes the fake movie entries Blu-ray (BDMV) fragments leave inside
[Nova Video Player](https://github.com/nova-video-player). Everything runs **on the box itself** —
no PC, no IP address, no adb. Install the APK, press Scan, press Clean up.

![Chinese UI](docs/screenshot-zh.png)

---

## The problem

A Blu-ray folder copied to a NAS looks like this:

```
Movie (2011)/BDMV/STREAM/00000.m2ts   35 GB   <- the real feature
Movie (2011)/BDMV/STREAM/00001.m2ts   42 MB   <- menu / logo fragment
Movie (2011)/BDMV/STREAM/00002.m2ts    8 MB   <- menu / logo fragment
```

Nova lists **every** `.m2ts` it finds. The fragments are 4–6 digit file names, they are tiny,
and the scraper happily picks a poster and a title for each one — so the library fills up with
duplicates, wrong posters and entries that play three seconds of a studio logo.

This app finds those fragments and makes Nova forget them, without touching a single video file.

## What it changes

Only Nova's database: `/data/data/<nova>/databases/media.db`.

| Rule | What the app does |
| --- | --- |
| fragment = `media_type = 3`, path contains `/BDMV/STREAM/`, `.mts`/`.m2ts`, 4–6 digit name | – |
| fragment **smaller than 200 MB** | delete its `MOVIE` row (poster + title), set `ArchosMediaScraper_id = -1` and `ArchosMediaScraper_type = -1`, set `Archos_hideFile = 1` and `Archos_hiddenByUser = 1` |
| fragment **200 MB or larger** (the real feature) | only `ArchosMediaScraper_id/type = -1`, so a rescan cannot scrape it again — it stays visible and playable |

Sizes are read with `ifnull(_size, 0)`, so unknown sizes count as small.

After a cleanup two triggers are installed **inside** the database:

* `nova_frag_hide_insert` / `nova_frag_hide_update` — whenever Nova inserts or updates a `files`
  row that matches the rule above and is under 200 MB, the row is forced to `-1 / -1 / hidden`
  by SQLite itself. A full rescan therefore cannot bring the fragments back.
* **Restore** drops both triggers again, together with the marks, so the app can always go back
  to a completely untouched database.

## Safety

* Scan is read only and shows the numbers before anything is written. It opens the database
  through SQLite's `file:...?mode=ro` URI, so not even a `-wal` file is created — an external
  `sqlite3` opened while Nova is scanning can leave a **zero byte database** behind. Every write
  path force-stops Nova first and waits until the process is really gone.
* Clean up asks for confirmation, then: close Nova → `wal_checkpoint` → backup → `REINDEX` →
  `quick_check` → **one** transaction (`.bail on`, `BEGIN IMMEDIATE` … `COMMIT`) → fix owner
  (`chown`) and SELinux label (`restorecon`) → verify.
* Backups: `/sdcard/nova-db-backup/nova-media-<date>-<time>.db`, the newest 10 are kept.
  Restore copies one back, so a cleanup is always reversible.
* `REINDEX` runs on every cleanup: Nova databases often carry damaged localized sort indexes
  that `quick_check` reports as fine but that make every `UPDATE` fail with
  *database disk image is malformed*.
* If any step fails the transaction is rolled back and the app says so — it never pretends the
  cleanup worked.

## Requirements

* Android TV / TV box with **root** (Magisk tested) — the database lives in another app's data dir.
* [Nova Video Player](https://github.com/nova-video-player), already scanned once.
* A `sqlite3` binary on the box. Most ROMs ship `/system/bin/sqlite3`; if yours does not, install
  a sqlite3 module for Magisk.
* Magisk: if the app reports *“root works, but Nova's data folder is not visible”*, set
  **Magisk → Settings → Magisk → Mount namespace mode** to **Global**. The app already tries
  `su -M` (global mount namespace) first, this setting is the fallback.

## Usage

1. Install `nova-bdmv-cleaner-v1.1.1.apk` (`adb install -r nova-bdmv-cleaner-v1.1.1.apk`).
2. Open **Nova Fragment Cleaner**. The first screen already scans and shows
   *how many fragments were found*, *how many are smaller than 200 MB*, *what is left to do* and
   whether the rescan guards are installed.
3. **Clean up** → read the confirmation → **Start**. Takes a few seconds, and it also installs
   the rescan guards, so a later full rescan stays clean.
4. Open Nova again: the fragments are gone, the feature files are still there.
5. **Restore** → pick a backup if you ever want the old state back.
6. **Language** → follow the system / 简体中文 / 繁體中文 / English, remembered across launches.

Remote only: `←` `→` moves between the buttons, `OK` confirms. The app has **no permissions**
and no network access, and it never plays or changes any audio.

## Build from source

No Gradle. `aapt2`, `javac`, `d8`, `zipalign` and `apksigner` straight from the Android SDK
build-tools; JDK 11+ for `javac`, `jar`, `keytool`.

```bash
# Linux / macOS
./build.sh                     # SDK_DIR=/opt/android-sdk ./build.sh
```

```powershell
# Windows
.\build.ps1                    # .\build.ps1 -SdkDir C:\Android\Sdk
```

Output: `dist/nova-bdmv-cleaner-v1.1.1.apk`. The build signs it with
`keystore/nova-bdmv-cleaner.jks` and generates that key on first run if it is missing — no signing
key is shipped in this repository. Consequence: an APK you build yourself is signed with a
different key than the one attached to the releases, so uninstall the released app first (or keep
the keystore from your own first build) if you want to install your own build over it.

The device side logic lives in [`app/src/main/assets/cleaner.sh`](app/src/main/assets/cleaner.sh)
and can be run by hand for debugging:

```sh
adb push app/src/main/assets/cleaner.sh /data/local/tmp/
adb shell su -c 'sh /data/local/tmp/cleaner.sh info'
adb shell su -c 'sh /data/local/tmp/cleaner.sh scan'
```

Modes: `info`, `scan`, `run`, `backups`, `restore <file>`. Output is `KEY=value` lines, failures
are a single `ERROR=<code>` line.

## Translations

| File | Language |
| --- | --- |
| `app/src/main/res/values/strings.xml` | English (default) |
| `app/src/main/res/values-zh-rCN/strings.xml` | 简体中文 |
| `app/src/main/res/values-zh-rTW/strings.xml` | 繁體中文 |

Adding a language needs resources only, no Java:

1. copy `values/strings.xml` to `values-<tag>/strings.xml` (for example `values-ja`) and translate;
2. add `<item><tag></item>` to `app/src/main/res/values/arrays.xml`;
3. add `language_name_<tag>` to `values/strings.xml` with the language name in that language
   (`<string name="language_name_ja">日本語</string>`).

The picker is built from `R.array.language_tags`, so a new language shows up automatically.
Machine translated strings are worse than a missing language: the app falls back to English.

## Tested on

SK1 TV box, Android 14 (SDK 34), Nova 6.6.13, 6,664 BDMV fragments — 5,955 under 200 MB,
709 feature files.

* Scan reported 6,664; the cleanup removed 49 stale scraped entries, marked 6,664 fragments as
  skipped, hid 5,955 of them, verified 0 leftovers, and left the 709 feature files visible.
* Trigger test on a copy of the library: a fake `BDMV/STREAM/88999.m2ts` (50 MB, explicit `_id`)
  came out `-1 / -1 / hidden / hidden`, clearing those flags with a plain `UPDATE` was undone
  immediately, while a 500 MB fragment, a 3 digit name, a name with a letter and a normal `.mkv`
  were left alone.
* Restore dropped both triggers and rolled the marks back, a second cleanup then reinstalled
  them, and a third run answered *nothing left to clean* without touching anything.

`minSdk 23`, `targetSdk 34`, pure Java (any ABI), package `com.oldshanshi.nova.bdmvcleaner`.

## Changelog

* **1.1.1** — rescan guard triggers are installed by Clean up and dropped by Restore; their
  state is shown on the first screen; read only scan opens the database through
  `file:...?mode=ro` so it cannot leave a zero byte database behind.
* **1.1.0** — first APK: scan / clean up / restore / language picker, remote friendly UI,
  same rules as the shell script of the same version.

## License

MIT — see [LICENSE](LICENSE).

---

# 中文说明

一个装在电视盒子上的 Android 应用，用来清掉蓝光原盘（BDMV）小分片在
[Nova Video Player](https://github.com/nova-video-player) 里留下的假条目。
全程在盒子上跑：不用电脑、不用填 IP、不用连 adb，装上点两下就行。

## 问题出在哪

蓝光原盘目录里除了正片，还有一堆几 MB 到几十 MB 的小分片：

```
电影 (2011)/BDMV/STREAM/00000.m2ts   35 GB   <- 正片
电影 (2011)/BDMV/STREAM/00001.m2ts   42 MB   <- 菜单/片头碎片
电影 (2011)/BDMV/STREAM/00002.m2ts    8 MB   <- 菜单/片头碎片
```

Nova 会把每一个 `.m2ts` 都当成一部影片。这些碎片文件名是 4–6 位纯数字、体积很小，
刮削器却照样给它们配上海报和片名，于是列表里全是重复条目、错海报，点开只播三秒片头。

这个应用就是把这些碎片找出来、让 Nova 忘掉它们，**不动任何视频文件**。

## 它到底改了什么

只改 Nova 的数据库：`/data/data/<nova>/databases/media.db`。

| 规则 | 处理 |
| --- | --- |
| 碎片 = `media_type = 3`，路径含 `/BDMV/STREAM/`，扩展名 `.mts`/`.m2ts`，文件名 4–6 位纯数字 | – |
| **小于 200 MB** 的碎片 | 删掉它的 `MOVIE` 记录（海报+片名），置 `ArchosMediaScraper_id = -1`、`ArchosMediaScraper_type = -1`，再置 `Archos_hideFile = 1`、`Archos_hiddenByUser = 1` |
| **200 MB 以上**的分片（正片） | 只置 `ArchosMediaScraper_id/type = -1`，重扫也刮不到它 —— 条目保留，照常显示、照常播放 |

体积用 `ifnull(_size, 0)` 判断，读不出大小的按小分片处理。

清理完会在数据库里装两个触发器：

* `nova_frag_hide_insert` / `nova_frag_hide_update` —— Nova 只要插入或更新一条命中上面规则、
  小于 200 MB 的 `files` 记录，就会被 SQLite 自己压成 `-1 / -1 / 隐藏`。所以整库重扫也不会
  再冒出碎片。
* 「还原」会把这两个触发器连同标记一起撤掉，随时可以退回完全没动过的数据库。

## 安全措施

* 「扫描」是只读的，先把数字摊开给你看。它用 SQLite 的 `file:...?mode=ro` 只读 URI 打开，
  连 `-wal` 都不写 —— Nova 正在扫描时用外部 `sqlite3` 打开 media.db，有可能撞出**0 字节的库**。
  所有会写库的操作都会先 force-stop Nova，并等进程真的退出才动手。
* 「执行」要确认，然后：关掉 Nova → `wal_checkpoint` → 备份 → `REINDEX` →
  `quick_check` → **一个事务**内改（`.bail on` + `BEGIN IMMEDIATE` … `COMMIT`）→ 修属主
  （`chown`）和 SELinux 标签（`restorecon`）→ 复查。
* 备份在 `/sdcard/nova-db-backup/nova-media-日期-时间.db`，只留最近 10 份。
  「还原」任选一份盖回去，清理随时可以退。
* 每次清理都会先 `REINDEX`：Nova 的数据库经常带着损坏的本地化排序索引，`quick_check`
  说没事，但任何 `UPDATE` 都会报 *database disk image is malformed*。
* 任何一步失败就整体回滚并如实报错，不会假装成功。

## 环境要求

* 有 **root** 的电视盒子（Magisk 实测）——数据库在别的应用私有目录里。
* [Nova Video Player](https://github.com/nova-video-player)，并且已经扫过一次媒体库。
* 盒子上有 `sqlite3`。多数 ROM 自带 `/system/bin/sqlite3`；没有的话给 Magisk 装 sqlite3 模块。
* Magisk 用户如果看到「root 有了，但看不到 Nova 的数据目录」，把
  **Magisk → 设置 → Magisk → 挂载命名空间模式**改成**全局**。应用已经优先用 `su -M`
  （全局挂载命名空间），这一项是兜底。

## 怎么用

1. 安装 `nova-bdmv-cleaner-v1.1.1.apk`（`adb install -r nova-bdmv-cleaner-v1.1.1.apk`）。
2. 打开「Nova 碎片清理」。首屏会自动扫描，直接告诉你：找到多少碎片、其中多少小于
   200 MB、还有多少要处理，以及保护触发器装没装。
3. 点「执行」→ 看清楚确认框 → 「开始清理」，几秒钟完事；同时会装上保护触发器，
   以后 Nova 整库重扫也不会再冒出碎片。
4. 重新打开 Nova：碎片没了，正片还在。
5. 想反悔就点「还原」，选一份备份盖回去。
6. 点「语言」可切 跟随系统 / 简体中文 / 繁體中文 / English，选择会被记住。

纯遥控器操作：`←` `→` 选按钮，`OK` 确认。应用**没有任何权限**、不联网、不播声音。

## 自己编译

不用 Gradle，直接用 Android SDK build-tools 里的 `aapt2`、`javac`、`d8`、`zipalign`、
`apksigner`，外加 JDK 11+（`javac`、`jar`、`keytool`）。

```powershell
.\build.ps1                      # .\build.ps1 -SdkDir C:\Android\Sdk
```

```bash
./build.sh                       # SDK_DIR=/opt/android-sdk ./build.sh
```

产物：`dist/nova-bdmv-cleaner-v1.1.1.apk`。构建脚本会用 `keystore/nova-bdmv-cleaner.jks` 签名，
该密钥不存在时会在首次构建自动生成 —— 仓库里不附带任何签名密钥。因此你自己编译出来的包和
Release 里附的包签名不同，想覆盖安装请先卸载发布版（或者保留你首次构建生成的 keystore）。

设备端逻辑都在 [`app/src/main/assets/cleaner.sh`](app/src/main/assets/cleaner.sh) 里，也能手动跑：

```sh
adb push app/src/main/assets/cleaner.sh /data/local/tmp/
adb shell su -c 'sh /data/local/tmp/cleaner.sh info'
adb shell su -c 'sh /data/local/tmp/cleaner.sh scan'
```

模式：`info`、`scan`、`run`、`backups`、`restore <文件>`。输出是一行行 `KEY=value`，
失败只有一行 `ERROR=<代码>`。

## 加一门语言

| 文件 | 语言 |
| --- | --- |
| `app/src/main/res/values/strings.xml` | English（默认） |
| `app/src/main/res/values-zh-rCN/strings.xml` | 简体中文 |
| `app/src/main/res/values-zh-rTW/strings.xml` | 繁體中文 |

只补资源、不用动代码：

1. 把 `values/strings.xml` 复制成 `values-<tag>/strings.xml`（例如 `values-ja`）再翻译；
2. 在 `app/src/main/res/values/arrays.xml` 里加一行 `<item>ja</item>`；
3. 在 `values/strings.xml` 里加 `language_name_ja`，值写这门语言自己的名字
   （`<string name="language_name_ja">日本語</string>`）。

语言列表是从 `R.array.language_tags` 读的，加完自动出现在「语言」里。
宁可留空也别机翻：没有翻译的语言会退回英文。

## 实测环境

SK1 电视盒子，Android 14（SDK 34），Nova 6.6.13，6,664 个 BDMV 碎片 —— 其中 5,955 个
小于 200 MB，709 个正片。

* 扫描显示 6,664；清理删掉 49 条残留刮削记录、标记 6,664 个、隐藏 5,955 个，复查残留全为 0，
  709 个正片仍可见。
* 触发器在库的副本上实测：伪造一条 `BDMV/STREAM/88999.m2ts`（50 MB，带显式 `_id`），插入后
  直接是 `-1 / -1 / 隐藏 / 隐藏`；把标记改回 0 的 `UPDATE` 会被立刻压回去；而 500 MB 的分片、
  3 位文件名、带字母的文件名、普通 `.mkv` 都原样不动。
* 还原把两个触发器撤掉、标记回滚；再执行一次会重新装上；第三次执行直接回答「没有需要处理的
  碎片了」，不再写库。

`minSdk 23`、`targetSdk 34`、纯 Java（不限 ABI）、包名 `com.oldshanshi.nova.bdmvcleaner`。

## 版本记录

* **1.1.1** —— 「执行」装保护触发器、「还原」撤掉，首屏能看到触发器状态；扫描改为
  `file:...?mode=ro` 只读打开，避免在 Nova 扫描时撞出 0 字节的库。
* **1.1.0** —— 第一个 APK：扫描 / 执行 / 还原 / 语言，遥控器可用，规则与同版本脚本一致。

## 许可

MIT，见 [LICENSE](LICENSE)。
