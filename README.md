# Nova BDMV Fragment Cleaner

简体中文 · [English](#what-this-solves) · [项目介绍页](https://oldshanshi.github.io/nova-bdmv-fragment-cleaner/)

## 这个工具解决什么问题

用 [Nova Video Player](https://github.com/nova-video-player/aos-AVP)（`org.courville.nova`）在电视盒子或安卓播放器上看蓝光原盘（BDMV），多半会撞上一件事：`BDMV/STREAM/` 下的 `00000.m2ts`、`00001.m2ts`、`00012.mts` 这些分片文件，被 Nova 当成一部部独立的电影去刮削 —— 资料库凭空多出几十上百个条目，海报、片名、年份全错，常见的是把某个分片识别成写真、纪录片或者毫不相干的老片。

本工具只改 Nova 自己的数据库 `media.db`：删掉这些错误的刮削条目（错误海报随之消失），把碎片文件标成"用户主动跳过刮削"，体积小的碎片再从资料库里隐藏。**不碰任何媒体文件，也不改 Nova 的代码。** 两种用法：装一个 APK 在盒子上点两下，或者在电脑上通过 ADB + root 跑脚本。

* 蓝光原盘 / BDMV / STREAM 目录被拆成一堆"电影"
* `00003.m2ts` 这类文件被识别成写真、演唱会、老电影
* 满屏重复错乱的海报，正常影片混在里面找不着
* 手动删了、或者 Nova 全量重扫之后，错误海报又全部回来

## What this solves

If you play Blu-ray disc images (BDMV) with Nova Video Player (`org.courville.nova`) on an Android TV box, you have probably hit this: the numbered stream files under `BDMV/STREAM/` — `00000.m2ts`, `00001.m2ts`, `00012.mts` — are treated as separate movies, so scraping invents a poster, title and year for each one. The library fills up with dozens of wrong entries and the real movies get lost between them.

This tool edits only Nova's own `media.db`: it removes the wrong scraped rows and marks the fragments as *user-skipped* so Nova's silent scraper leaves them alone. No media file is ever touched.

Since v1.1.0 fragments below a size threshold (200 MB by default) are also hidden from the library list, so they no longer show up as movies at all, while the real feature files above that threshold stay visible and playable.

```
                                  before                after
BDMV/STREAM/00000.m2ts  (48 MB)   wrong poster          hidden, metadata dropped
BDMV/STREAM/00001.m2ts  (61 MB)   wrong poster          hidden, metadata dropped
BDMV/STREAM/00002.m2ts  (12 GB)   wrong poster          visible, no rescrape
Movies/Interstellar.mkv          correct poster         correct poster
```

## Option 1 — Android app (recommended)

Download **[nova-bdmv-cleaner-v1.1.1.apk](https://github.com/oldshanshi/nova-bdmv-fragment-cleaner/releases/latest)** from the releases page and install it on the box itself. No PC, no IP address, no adb.

1. open **Nova Fragment Cleaner** — it scans right away and shows how many fragments exist
2. **Clean up** → read the confirmation → **Start**: it backs up `media.db`, cleans it and installs the rescan guards
3. open Nova again: the fragments are gone and the feature files are still there
4. **Restore** brings back any of the last ten backups if you ever want the old state

The app requests no permissions and has no network access; every privileged step runs through `su`. Root and a `sqlite3` binary are still required, because the database lives in another app's private directory. App details, UI, and how to rebuild it: [android/README.md](android/README.md).

## Option 2 — command line script

Everything below describes the standalone shell script, for headless boxes, for automation, or if you prefer to see exactly what runs on the device.

## Requirements for the script

* Rooted Android device or TV box running Nova Video Player, reachable over `adb` (USB or `adb connect`). You need a working `su` — the database lives in another app's private directory, which a normal app or non-root shell can never modify.
* A `sqlite3` binary on the device. Most ROMs ship one; if not, install one (for example a Magisk `sqlite3` module) and re-run.
* `adb` (platform-tools) on the host.

Tested with **Nova Video Player 6.6.13**. Other versions use the same schema in practice, but the script checks the tables and columns first and refuses to touch anything it does not recognize.

Measured on a real library: 5,955 fragments below the 200 MB threshold hidden, 709 fragments at or above it kept visible, and the metadata of 346 normal movies untouched.

## How it works

Nova stores scraped metadata in the `MOVIE` table and keeps the scraper state for every file in `files.ArchosMediaScraper_id` / `ArchosMediaScraper_type`.

`-1` in those two columns is Nova's *"the user gave up on scraping this one"* marker. Entries carrying it are skipped by the silent scraper — no lookup, no poster, no retry. `Archos_hideFile` and `Archos_hiddenByUser` set to `1` additionally take a file out of the library list, which is how Nova itself stores "hidden by the user".

So the fix is:

1. find the files that match the fragment rules (`files._data` contains `/BDMV/STREAM/` or `/STREAM/`, the file name is 4–6 digits plus `.mts`/`.m2ts`, and `_size` is below `--size-max`),
2. delete their rows from `MOVIE` (this removes the wrong poster),
3. set `ArchosMediaScraper_id = ArchosMediaScraper_type = -1` on every match, small or large,
4. set `Archos_hideFile = Archos_hiddenByUser = 1` on the matches below `--size-max`, so the fragments disappear from the list. Matches at or above the threshold are the real feature, they keep their visibility and playability and only get the skip marker.

Around that, the script is careful with the database:

* `am force-stop` Nova and wait until the process is really gone, so nothing holds the file,
* checkpoint the WAL, then copy `media.db` into a timestamped backup and **verify the backup by comparing row counts**,
* `PRAGMA quick_check` before writing; if the index set is damaged (some Nova databases end up with broken localized sort indexes, where every `DELETE`/`UPDATE` fails with `database disk image is malformed`), run `REINDEX` first — and abort if `quick_check` is still not `ok`,
* wrap all writes in one `BEGIN IMMEDIATE … COMMIT` with `.bail on`, so a failure rolls everything back,
* restore the original owner (uid:gid) and SELinux label on `media.db`, `-wal` and `-shm`,
* verify afterwards that zero fragment rows are left, and print the exact rollback command.

After the writes, two triggers are installed **inside** `media.db`:

* `nova_frag_hide_insert` / `nova_frag_hide_update` — whenever Nova inserts or updates a `files` row that matches the rule and is under `--size-max`, SQLite itself forces that row back to `-1 / -1 / hidden`. A manual full rescan rebuilds the `files` table, and the triggers re-hide every fragment it brings back, so the cleanup survives it.
* They live in the database, not in this script, so they also run when Nova rescrapes without you. Drop them again any time (the script prints the exact command) or skip installing them with `--no-triggers`.

## Usage

### Quick start

```bash
# 1. dry run: shows what would be removed, writes nothing
./run-nova-bdmv-clean.sh --serial 192.168.1.50:5555 --dry-run     # Linux / macOS
.\run-nova-bdmv-clean.ps1 -Serial 192.168.1.50:5555 -DryRun        # Windows

# 2. real run
./run-nova-bdmv-clean.sh --serial 192.168.1.50:5555
.\run-nova-bdmv-clean.ps1 -Serial 192.168.1.50:5555

# 3. same, and relaunch Nova to refresh the library
./run-nova-bdmv-clean.sh --serial 192.168.1.50:5555 --rescan
.\run-nova-bdmv-clean.ps1 -Serial 192.168.1.50:5555 -Rescan
```

Without `--serial` / `-Serial` the wrapper uses the only attached device.

### Without the wrappers

Push the script yourself and run it under `su`:

```bash
adb push nova-bdmv-fragment-clean.sh /data/local/tmp/
adb shell "su -c 'sh /data/local/tmp/nova-bdmv-fragment-clean.sh --dry-run'"
```

### Scheduling

```bash
# cron on Linux / macOS, every day at 04:00
0 4 * * * cd /path/to/repo && ./run-nova-bdmv-clean.sh --serial 192.168.1.50:5555 >>/tmp/nova-bdmv.log 2>&1
```

```powershell
# Windows Task Scheduler, every day at 04:00
schtasks /Create /SC DAILY /TN "Nova BDMV Clean" /ST 04:00 `
  /TR "powershell -NoProfile -ExecutionPolicy Bypass -File C:\path\to\run-nova-bdmv-clean.ps1 -Serial 192.168.1.50:5555"
```

The script is idempotent: a second run only touches fragments that appeared since the last one, and exits quickly when there is nothing to do.

### Options

Every option is forwarded to the device-side script, so both wrappers accept `--` / `-ExtraArgs` pass-through.

| Option | Default | Meaning |
| --- | --- | --- |
| `--dry-run`, `-n` | off | scan and report only, fully read-only |
| `--rescan` | off | relaunch Nova after the run |
| `--size-max BYTES` | `209715200` (200 MB) | fragments smaller than this are hidden; larger ones only get the skip marker |
| `--no-triggers` | off | do not install / refresh the two rescan guard triggers |
| `--pkg NAME` | auto-detect | Nova package name |
| `--db PATH` | `/data/data/<pkg>/databases/media.db` | database to edit |
| `--backup-dir DIR` | `/sdcard/nova-db-backup` | where backups go |
| `--keep N` | `10` | how many backups to keep |
| `--media-type N\|any` | `3` | restrict `files.media_type` |
| `--ext LIST` | `m2ts,mts` | candidate extensions, empty = any |
| `--name-regex ERE` | 4–6 digits + extension | rule applied to `_display_name` |
| `--path-regex ERE` | `/(BDMV/)?STREAM/` | rule applied to `_data` |
| `--depth N` | `0` | directory levels allowed below `STREAM`, `-1` = ignore |
| `--reindex auto\|always\|never` | `auto` | rebuild indexes before writing |

Patterns are POSIX ERE evaluated by `awk` on the device, so write `[.]` instead of `\.` and avoid `{n,m}` intervals (some Android regex engines do not implement them; the default rule spells the digits out for that reason). The `--name-regex` rule is also tried against the lowercased file name, so a `.M2TS` fragment matches the default rule.

Example — also catch fragments that sit in a sub-directory, and restrict to 5-digit names:

```bash
./run-nova-bdmv-clean.sh --serial 192.168.1.50:5555 -- \
  --depth 1 --name-regex '^[0-9][0-9][0-9][0-9][0-9][.](m2ts|mts)$'
```

## Backup and rollback

Each run writes `<backup-dir>/nova-media-<YYYYmmdd-HHMMSS>.db` before any change, verifies it by comparing `files` / `MOVIE` row counts, and keeps the newest `--keep` copies. The script prints the matching rollback command at the end, for example:

```bash
su -c 'am force-stop org.courville.nova;
       cp /sdcard/nova-db-backup/nova-media-20260101-040000.db \
          /data/data/org.courville.nova/databases/media.db;
       rm -f /data/data/org.courville.nova/databases/media.db-wal \
             /data/data/org.courville.nova/databases/media.db-shm;
       chown <uid>:<gid> /data/data/org.courville.nova/databases/media.db;
       restorecon /data/data/org.courville.nova/databases/media.db'
```

The pre-change owner is printed by the script (`database owner: …`) — use that uid:gid, or look it up on the device.

Uninstalling Nova, or wiping app data, also restores a clean library, at the cost of all your other metadata.

## Known limitations

* **Schema drift.** Nova's tables are internal details and may change. The script checks for `files`, `MOVIE`, and the nine columns it needs, and aborts with a message instead of guessing. If a future version renames something, the script needs an update — please open an issue with your Nova version and the offending table/column.
* **Manual unhide gets pushed back.** Hiding a fragment by hand in Nova only clears `Archos_hideFile`, and the guard trigger immediately writes it hidden again. That is intended behaviour: drop the triggers first if you really want to unhide (the script prints the exact command).
* **Never open `media.db` with an external `sqlite3` while Nova is scanning.** The two writers can collide and leave a **zero byte database** behind. The script always force-stops Nova and waits for the process to disappear; do the same before poking the database by hand, and restore from `/sdcard/nova-db-backup/` if it ever happens.
* **Rescan guards need the built-in rules.** The triggers are plain SQL, so they are only installed when the rule set is the default one (`m2ts,mts`, `/(BDMV/)?STREAM/`, 4–6 digits, depth 0, media_type 3). With `--name-regex`, `--path-regex`, `--depth`, `--ext` or `--media-type` they are skipped, and the header line says `rescan guards : no`.
* **Wrong posters already cached in the UI.** Deleting the `MOVIE` rows removes the entries, but Nova may show the old grid until the library is refreshed or Nova is restarted (`--rescan` helps).
* **Metadata comes back if you rescrape deliberately.** `-1` means "user skipped". Choosing *Scrape* manually on one of those files in Nova will overwrite the marker and the poster returns. Fragment files should not be scraped at all, so this is intended behaviour.
* **Fragments only.** The rules target `BDMV/STREAM` style disc dumps. A directory of `00001.mkv` files somewhere else is not touched unless you loosen `--path-regex` / `--ext`.
* **User data.** This is a root-level database edit. Read the dry-run output, keep the backup, and do not run it against a database you cannot restore.
* **Verify after rescraping.** After a library rescan, check the movie grid once: fragments should be gone and real movies should keep their posters.

## Disclaimer

Provided as is, without warranty. You are editing another application's private database with root privileges. The script backs up first and refuses to continue on unexpected schemas, but the responsibility for running it is yours.

## License

[MIT](LICENSE)

---

# 中文详细说明

上面已经讲清了它解决什么问题，这里是完整的中文文档。从 v1.1.0 起，小于阈值（默认 200MB）的分片还会从资料库列表里隐藏，阈值以上的正片保持可见、可播放。

**注意**：在 Nova 里手动执行“全量重扫”会删除并重建 `files` 行，所有这些行级标记都会被重置、碎片会被重新刮削，重扫后需要再跑一次本脚本（幂等，约 20 秒）。

全程不碰任何媒体文件，只改 Nova 自己的数据库。

## 方式一：Android APP（推荐）

从 Releases 下载 **[nova-bdmv-cleaner-v1.1.1.apk](https://gitee.com/oldshanshi/nova-bdmv-fragment-cleaner/releases)**，直接装到盒子上。不需要电脑、不需要填 IP、不需要 adb。

1. 打开 **Nova 碎片清理**，它会立刻扫描并显示找到多少碎片；
2. 点 **执行**，看确认框后 **开始**：自动备份 `media.db`、清理、并装上重扫保护；
3. 再开 Nova：碎片没了，正片还在；
4. **还原** 可以随时挑最近十份备份里的任意一份恢复。

APP 不申请任何权限、不联网，所有特权操作都走 `su`。仍然需要 root 和 `sqlite3` —— 数据库在别的应用私有目录里。APP 细节、界面和重新构建方法见 [android/README.md](android/README.md)。

## 方式二：命令行脚本

下面讲的是独立的 shell 脚本，适合无头盒子、做自动化，或者你想逐条看清设备上到底跑了什么。

## 前提条件（脚本）

* 已 root 的 Android 设备 / 电视盒子，运行 Nova Video Player，并且能通过 `adb`（USB 或 `adb connect`）访问。必须能用 `su` —— 数据库在别的应用私有目录里，普通应用或无 root 的 shell 完全改不了。
* 设备上有 `sqlite3`。多数 ROM 自带；没有的话装一个（例如 Magisk 的 `sqlite3` 模块）后重跑。
* 电脑上装了 `adb`（platform-tools）。

已在 **Nova Video Player 6.6.13** 上验证。其它版本实际结构通常一致，但脚本会先检测表和列，遇到不认识的库会直接退出，不会盲改。

实测规模：200MB 阈值以下 5955 个分片被隐藏、709 个阈值以上分片保留可见，346 部正常影片的元数据未受影响。

## 原理

Nova 把刮削结果存在 `MOVIE` 表里，并在 `files.ArchosMediaScraper_id` / `ArchosMediaScraper_type` 两列记录每个文件的刮削状态。

这两列取 `-1` 就是 Nova 内部的 *“用户主动放弃刮削”* 标记：带这个标记的条目会被静默刮削直接跳过，不再请求、不再生成海报、不再重试。`Archos_hideFile` / `Archos_hiddenByUser` 置 `1` 则是 Nova 自己“用户隐藏”的表示，文件不会出现在资料库列表里。所以处理方式是：

1. 找出命中规则的碎片文件（`files._data` 含 `/BDMV/STREAM/` 或 `/STREAM/`，文件名是 4–6 位数字加 `.mts`/`.m2ts`，且 `_size` 小于 `--size-max`）；
2. 删除它们在 `MOVIE` 表里的行（错误海报随之消失）；
3. 所有命中条目（不分大小）打上 `ArchosMediaScraper_id`、`ArchosMediaScraper_type = -1`；
4. 阈值以下的小分片再加 `Archos_hideFile = 1`、`Archos_hiddenByUser = 1`，从列表里隐藏；阈值以上的正片不加隐藏，保持可见可播，只打跳过标记。

围绕这个核心，脚本对数据库做了几层保护：

* 先 `am force-stop` 并等到进程真正退出，确保没有进程占用数据库；
* checkpoint WAL，然后把 `media.db` 复制成带时间戳的备份，并用 **行数比对** 校验备份可用；
* 写库前跑 `PRAGMA quick_check`：如果索引已经损坏（某些库里本地化排序索引会坏掉，此时任何 `DELETE`/`UPDATE` 都报 `database disk image is malformed`），先 `REINDEX`，重建后仍不是 `ok` 就直接中止；
* 所有写操作放在一个 `BEGIN IMMEDIATE … COMMIT` 里并开 `.bail on`，出错整笔回滚；
* 改完把 `media.db`、`-wal`、`-shm` 的属主（uid:gid）和 SELinux 标签恢复回去；
* 改完复查：命中条数必须为 0，并打印精确的回滚命令。

写完数据之后，会在 `media.db` **内部**装两个触发器：

* `nova_frag_hide_insert` / `nova_frag_hide_update` —— Nova 之后任何一次 `INSERT` 或 `UPDATE` 只要写回一条符合规则、且小于 `--size-max` 的 `files` 行，SQLite 自己就会把它压回 `-1 / -1 / 隐藏`。手动全量重扫会重建 `files` 表，触发器会把重扫带回来的碎片重新隐藏，清理结果因此不会被冲掉。
* 触发器跟着库走、不依赖本脚本，所以 Nova 自己重扫时同样生效。想移除随时可删（脚本会打印命令），也可以用 `--no-triggers` 跳过安装。

## 用法

### 最快上手

```bash
# 1. 干跑：只统计会改什么，完全不写库
./run-nova-bdmv-clean.sh --serial 192.168.1.50:5555 --dry-run     # Linux / macOS
.\run-nova-bdmv-clean.ps1 -Serial 192.168.1.50:5555 -DryRun        # Windows

# 2. 正式执行
./run-nova-bdmv-clean.sh --serial 192.168.1.50:5555
.\run-nova-bdmv-clean.ps1 -Serial 192.168.1.50:5555

# 3. 执行后拉起 Nova 触发重扫
./run-nova-bdmv-clean.sh --serial 192.168.1.50:5555 --rescan
.\run-nova-bdmv-clean.ps1 -Serial 192.168.1.50:5555 -Rescan
```

不给 `--serial` / `-Serial` 时，封装脚本会用当前唯一连接的设备。

### 不用封装脚本

自己推上去，用 `su` 跑：

```bash
adb push nova-bdmv-fragment-clean.sh /data/local/tmp/
adb shell "su -c 'sh /data/local/tmp/nova-bdmv-fragment-clean.sh --dry-run'"
```

### 定时执行

```bash
# Linux / macOS 的 cron，每天 04:00
0 4 * * * cd /path/to/repo && ./run-nova-bdmv-clean.sh --serial 192.168.1.50:5555 >>/tmp/nova-bdmv.log 2>&1
```

```powershell
# Windows 计划任务，每天 04:00
schtasks /Create /SC DAILY /TN "Nova BDMV Clean" /ST 04:00 `
  /TR "powershell -NoProfile -ExecutionPolicy Bypass -File C:\path\to\run-nova-bdmv-clean.ps1 -Serial 192.168.1.50:5555"
```

脚本是幂等的：第二次运行只会补标上次之后新进库的碎片，没有可改的东西时立刻退出。

### 参数

所有参数都会透传给设备端脚本，两个封装脚本都支持 `--` / `-ExtraArgs` 透传。

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `--dry-run`, `-n` | 关 | 只扫描统计，完全只读 |
| `--rescan` | 关 | 执行完拉起 Nova |
| `--size-max BYTES` | `209715200`（200MB） | 小于该值的分片会被隐藏，大于等于该值的只打跳过标记 |
| `--no-triggers` | 关 | 不安装/不刷新那两个重扫保护触发器 |
| `--pkg NAME` | 自动探测 | Nova 包名 |
| `--db PATH` | `/data/data/<pkg>/databases/media.db` | 要改的数据库 |
| `--backup-dir DIR` | `/sdcard/nova-db-backup` | 备份目录 |
| `--keep N` | `10` | 保留多少份备份 |
| `--media-type N\|any` | `3` | 限定 `files.media_type` |
| `--ext LIST` | `m2ts,mts` | 候选扩展名，留空表示不限 |
| `--name-regex ERE` | 4–6 位数字 + 扩展名 | 作用于 `_display_name` 的规则 |
| `--path-regex ERE` | `/(BDMV/)?STREAM/` | 作用于 `_data` 的规则 |
| `--depth N` | `0` | 允许在 `STREAM` 目录下几层，`-1` 表示不限 |
| `--reindex auto\|always\|never` | `auto` | 写库前是否重建索引 |

规则是在设备端用 `awk` 执行的正则（POSIX ERE），所以请写 `[.]` 而不是 `\.`，并避免 `{n,m}` 区间（部分 Android 正则引擎不支持，默认规则就是因此把位数写开）。`--name-regex` 会额外对转成小写的文件名再匹配一次，因此大写的 `.M2TS` 也能命中默认规则。

例子：连 `STREAM` 下一层子目录里的碎片一起处理，并且只认 5 位数字：

```bash
./run-nova-bdmv-clean.sh --serial 192.168.1.50:5555 -- \
  --depth 1 --name-regex '^[0-9][0-9][0-9][0-9][0-9][.](m2ts|mts)$'
```

## 备份与回滚

每次运行都会在改动之前写出 `<备份目录>/nova-media-<YYYYmmdd-HHMMSS>.db`，用 `files`/`MOVIE` 行数比对确认备份完好，并只保留最新 `--keep` 份。脚本结束时打印对应的回滚命令，形如：

```bash
su -c 'am force-stop org.courville.nova;
       cp /sdcard/nova-db-backup/nova-media-20260101-040000.db \
          /data/data/org.courville.nova/databases/media.db;
       rm -f /data/data/org.courville.nova/databases/media.db-wal \
             /data/data/org.courville.nova/databases/media.db-shm;
       chown <uid>:<gid> /data/data/org.courville.nova/databases/media.db;
       restorecon /data/data/org.courville.nova/databases/media.db'
```

改动前的属主脚本会打印出来（`database owner: …`），照着用即可，也可以在设备上自行查。

卸载 Nova 或清空应用数据同样能恢复干净的资料库，代价是丢掉其它所有元数据。

## 已知限制

* **表结构可能变。** Nova 的库表是内部实现，版本升级可能调整。脚本会检测 `files`、`MOVIE` 和它需要的九列，遇到不认识的库直接报错退出而不猜。若某个版本改了名字，需要更新脚本 —— 欢迎带上 Nova 版本和具体表/列开 issue。
* **手动取消隐藏会被压回。** 在 Nova 里手动把某个碎片取消隐藏，只会改掉 `Archos_hideFile`，保护触发器会立刻再把它写成隐藏状态 —— 这是预期行为。真要取消，先删触发器（脚本会打印命令）。
* **Nova 扫描期间不要用外部 `sqlite3` 打开 `media.db`。** 两个写者撞在一起可能留下一个 **0 字节的库**。脚本每次都会先 force-stop Nova 并等进程真正退出；手动操作数据库时也请先退出 Nova，万一中招就用 `/sdcard/nova-db-backup/` 里的备份恢复。
* **保护触发器只覆盖内置规则。** 触发器是纯 SQL，所以只有规则为默认值（`m2ts,mts`、`/(BDMV/)?STREAM/`、4–6 位数字、深度 0、media_type 3）时才会安装；一旦用了 `--name-regex`、`--path-regex`、`--depth`、`--ext` 或 `--media-type`，就不装触发器，脚本头部会显示 `rescan guards : no`。
* **界面上可能还留着旧海报。** 删掉 `MOVIE` 行后，Nova 的影片网格可能要等资料库刷新或重启才更新（`--rescan` 有帮助）。
* **手动刮削会让它回来。** `-1` 的语义是“用户主动跳过”。在 Nova 里对这类文件手动点 *刮削* 会覆盖标记，海报就又回来了 —— 碎片文件本来就不该刮削，这是预期行为。
* **只针对原盘碎片。** 规则面向 `BDMV/STREAM` 这类结构；放在别处的 `00001.mkv` 不会被处理，除非你放宽 `--path-regex` / `--ext`。
* **这是 root 级改库操作。** 先看干跑结果，留好备份，不要在无法恢复的库上运行。
* **重扫后请核对。** 触发重扫之后看一眼影片列表：碎片应该消失，正常影片的海报应该还在。

## 免责声明

按原样提供，不附带任何担保。你正在以 root 身份修改其它应用的私有数据库。脚本会先备份、遇到意外结构会中止，但是否运行由你决定。

## 许可证

[MIT](LICENSE)
