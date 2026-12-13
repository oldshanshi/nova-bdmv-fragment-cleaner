#!/system/bin/sh
# =====================================================================
# nova-bdmv-cleaner  ·  device side helper  (v1.1.1)
#
# Runs on the TV box itself, invoked by the Android app as
#
#     su -c "sh /data/user/0/com.oldshanshi.nova.bdmvcleaner/files/cleaner.sh <mode> [pkg] [arg]"
#
# Modes
#   info                report root / package / database / backups / triggers
#   scan                read-only count of the fragments (single snapshot)
#   run                 stop Nova, backup, REINDEX if needed, clean, install
#                       the rescan guard triggers, verify
#   backups             list the backups found in the backup directory
#   restore <file>      copy one backup back over media.db and drop the triggers
#
# The two triggers (nova_frag_hide_insert / nova_frag_hide_update) are the
# reason a full rescan cannot bring the fragments back: whenever Nova inserts
# or updates a files row that matches the fragment rule, the row is forced to
# the hidden/unscraped state inside the database itself.
#
# Output: machine readable "KEY=value" lines on stdout.  On failure a
# single "ERROR=<code>" line (plus an optional "DETAIL=<raw text>") is
# printed and the script stops; the app turns the code into a readable
# message.  Nothing is written to the database in info/scan/backups.
#
# Only Nova's media.db is ever touched, never a media file.  The database is
# never opened while Nova is running: Nova keeps a live connection, and an
# external sqlite3 on the same file can end up with a zero byte database.
# =====================================================================

MODE=${1:-info}
PKG=${2:-}
ARG=${3:-}

VERSION=1.1.1
SIZE_MAX=209715200          # 200 MB, fragments below this are hidden
BKDIR=/sdcard/nova-db-backup
KEEP=10
TRG_NAMES="nova_frag_hide_insert nova_frag_hide_update"

kv()  { echo "$1=$2"; }
err() {
	code=$1
	shift
	echo "ERROR=$code"
	[ $# -gt 0 ] && echo "DETAIL=$*"
	exit 0
}

# ---------------------------------------------------------------- helpers
find_sqlite() {
	for c in /system/bin/sqlite3 /system/xbin/sqlite3 /data/adb/magisk/sqlite3 \
		/data/adb/modules/sqlite3/system/bin/sqlite3 /data/local/tmp/sqlite3; do
		[ -x "$c" ] && { echo "$c"; return 0; }
	done
	c=$(command -v sqlite3 2>/dev/null)
	[ -n "$c" ] && { echo "$c"; return 0; }
	return 1
}

detect_pkg() {
	if [ -d /data/data/org.courville.nova ]; then
		echo org.courville.nova
		return 0
	fi
	pm list packages 2>/dev/null | sed -n 's/^package://p' |
		grep -iv 'bdmvcleaner' | grep -i 'nova' | head -n 1
}

nova_pid() {
	pidof "$PKG" 2>/dev/null | head -n 1
}

stop_nova() {
	am force-stop "$PKG" >/dev/null 2>&1
	i=0
	while [ -n "$(nova_pid)" ]; do
		[ $i -ge 20 ] && return 1
		sleep 0.5
		i=$((i + 1))
	done
	return 0
}

db_owner() { stat -c '%u:%g' "$DB" 2>/dev/null; }

fix_perm() {
	[ -n "$OWNER" ] && chown "$OWNER" "$DB" 2>/dev/null
	for w in "$DB-wal" "$DB-shm"; do
		[ -f "$w" ] && [ -n "$OWNER" ] && chown "$OWNER" "$w" 2>/dev/null
	done
	command -v restorecon >/dev/null 2>&1 &&
		restorecon "$DB" "$DB-wal" "$DB-shm" >/dev/null 2>&1
	return 0
}

row_counts() {
	"$SQLITE" "$1" "select (select count(*) from files)||'/'||(select count(*) from MOVIE)||'/'||(select count(*) from movie_posters);" 2>/dev/null
}

quick_check() {
	echo "PRAGMA quick_check;" | "$SQLITE" "$OPEN" 2>&1 |
		sed 's/^row [0-9]* //' | sort -u | head -n 1
}

list_backups() { ls -1t "$BKDIR"/nova-media-*.db 2>/dev/null; }

# --------------------------------------------------------------- triggers
# Guard triggers live inside media.db, so they survive a full rescan.
trig_count() {
	"$SQLITE" "$OPEN" "select count(*) from sqlite_master where type='trigger' and name like 'nova_frag_hide%';" 2>/dev/null |
		tr -d ' \r\n'
}

trig_when() {
	cat <<EOF
NEW.media_type=3
 AND (upper(NEW._data) LIKE '%/BDMV/STREAM/%' OR upper(NEW._data) LIKE '%/STREAM/%')
 AND (lower(NEW._display_name) LIKE '%.mts' OR lower(NEW._display_name) LIKE '%.m2ts')
 AND instr(NEW._display_name,'.') > 1
 AND substr(NEW._display_name,1,instr(NEW._display_name,'.')-1) NOT GLOB '*[^0-9]*'
 AND length(substr(NEW._display_name,1,instr(NEW._display_name,'.')-1)) BETWEEN 4 AND 6
 AND ifnull(NEW._size,0) < $SIZE_MAX
EOF
}

# Writes the trigger DDL into $1.  The UPDATE trigger only fires when the row
# is not already in the hidden state, so it never loops on itself.
trig_sql() {
	{
		echo ".bail on"
		echo "BEGIN IMMEDIATE;"
		echo "DROP TRIGGER IF EXISTS nova_frag_hide_insert;"
		echo "DROP TRIGGER IF EXISTS nova_frag_hide_update;"
		echo "CREATE TRIGGER nova_frag_hide_insert AFTER INSERT ON files"
		echo "WHEN"
		trig_when
		echo "BEGIN"
		echo "  UPDATE files SET ArchosMediaScraper_id=-1, ArchosMediaScraper_type=-1,"
		echo "                   Archos_hideFile=1, Archos_hiddenByUser=1"
		echo "   WHERE _id=NEW._id;"
		echo "END;"
		echo "CREATE TRIGGER nova_frag_hide_update AFTER UPDATE ON files"
		echo "WHEN"
		trig_when
		echo " AND (ifnull(NEW.ArchosMediaScraper_id,0)<>-1 OR ifnull(NEW.ArchosMediaScraper_type,0)<>-1"
		echo "      OR ifnull(NEW.Archos_hideFile,0)<>1 OR ifnull(NEW.Archos_hiddenByUser,0)<>1)"
		echo "BEGIN"
		echo "  UPDATE files SET ArchosMediaScraper_id=-1, ArchosMediaScraper_type=-1,"
		echo "                   Archos_hideFile=1, Archos_hiddenByUser=1"
		echo "   WHERE _id=NEW._id;"
		echo "END;"
		echo "COMMIT;"
	} >"$1"
}

trig_drop() {
	"$SQLITE" "$DB" "DROP TRIGGER IF EXISTS nova_frag_hide_insert;
DROP TRIGGER IF EXISTS nova_frag_hide_update;" >/dev/null 2>&1
}

# --------------------------------------------------------------- the rule
# A fragment is: media_type 3, path inside BDMV/STREAM (or STREAM),
# .mts/.m2ts, 4-6 digit numeric file name.  Small ones (< SIZE_MAX) are
# hidden and unscraped, big ones stay visible and only get the skip mark.
PRED="f.media_type=3
  AND (upper(f._data) LIKE '%/BDMV/STREAM/%' OR upper(f._data) LIKE '%/STREAM/%')
  AND (lower(f._display_name) LIKE '%.mts' OR lower(f._display_name) LIKE '%.m2ts')
  AND instr(f._display_name,'.') > 1
  AND substr(f._display_name,1,instr(f._display_name,'.')-1) NOT GLOB '*[^0-9]*'
  AND length(substr(f._display_name,1,instr(f._display_name,'.')-1)) BETWEEN 4 AND 6"
PRED_SMALL="$PRED
  AND ifnull(f._size,0) < $SIZE_MAX"
PRED_BIG="$PRED
  AND ifnull(f._size,0) >= $SIZE_MAX"

# One BEGIN/COMMIT keeps every count on the same snapshot, so the numbers
# always belong together even while Nova is writing to the database.
scan_sql() {
	cat <<EOF
BEGIN;
select 'FRAG_TOTAL='||count(*) from files f where $PRED;
select 'FRAG_SMALL='||count(*) from files f where $PRED_SMALL;
select 'FRAG_BIG='||count(*) from files f where $PRED_BIG;
select 'TO_DELETE='||count(*) from MOVIE m join files f on m.video_id=f._id where $PRED_SMALL;
select 'TO_HIDE='||count(*) from files f where $PRED_SMALL and (ifnull(f.Archos_hideFile,0)<>1 or ifnull(f.Archos_hiddenByUser,0)<>1);
select 'TO_MARK='||count(*) from files f where $PRED and (ifnull(f.ArchosMediaScraper_id,0)<>-1 or ifnull(f.ArchosMediaScraper_type,0)<>-1);
select 'MOVIE_TOTAL='||count(*) from MOVIE;
select 'FILES_TOTAL='||count(*) from files;
select 'SCAN_TRIGGERS='||(select count(*) from sqlite_master where type='trigger' and name like 'nova_frag_hide%');
COMMIT;
EOF
}

# Read only queries go through the URI form when the shell supports it: then
# nothing is written (not even a -wal) while Nova still has the file open,
# which is the state that used to leave a zero byte database behind.
open_ro() {
	OPEN="$DB"
	if [ -n "$SQLITE" ] && [ "$("$SQLITE" "file:$DB?mode=ro" "select 1;" 2>/dev/null)" = "1" ]; then
		OPEN="file:$DB?mode=ro"
	fi
}

# Prints "FRAG_TOTAL=.." style lines, or "ERROR=.." (never exits the caller).
do_scan() {
	open_ro
	out=$( { echo ".timeout 5000"; scan_sql; } | "$SQLITE" "$OPEN" 2>&1 )
	case "$out" in
	*"database is locked"*) echo "ERROR=E_LOCKED"; return 0 ;;
	*"unable to open"*) echo "ERROR=E_NO_DB"; return 0 ;;
	*"malformed"* | *"file is not a database"*) echo "ERROR=E_CORRUPT"; return 0 ;;
	esac
	case "$out" in
	*FRAG_TOTAL=*) echo "$out" | grep -E '^[A-Z][A-Z0-9_]*=' ;;
	*) echo "ERROR=E_SCAN"; echo "DETAIL=$out" ;;
	esac
}

# ------------------------------------------------------------ environment
[ "$(id -u 2>/dev/null)" = "0" ] || err E_ROOT
case "$MODE" in
info | scan | run | backups | restore) ;;
*) err E_ARGS "unknown mode: $MODE" ;;
esac

[ -n "$PKG" ] || PKG=$(detect_pkg)
if [ -z "$PKG" ]; then
	kv PROBE_ID "$(id 2>&1)"
	kv PROBE_DATADIR "$(ls -ld /data/data/org.courville.nova 2>&1)"
	kv PROBE_PM "$(pm list packages 2>&1 | head -n 2 | tr '\n' ' ')"
	kv PROBE_LS "$(ls -d /data/data/*nova* 2>&1 | tr '\n' ' ')"
	err E_NO_NOVA "no Nova package found"
fi
[ -d "/data/data/$PKG" ] || {
	kv PROBE_ID "$(id 2>&1)"
	kv PROBE_SELINUX "$(cat /proc/self/attr/current 2>&1)"
	kv PROBE_DATADIR "$(ls -ld /data/data 2>&1)"
	kv PROBE_LS "$(ls /data/data 2>&1 | head -n 5 | tr '\n' ' ')"
	err E_MASKED "cannot see /data/data/$PKG"
}
DB="/data/data/$PKG/databases/media.db"

if [ "$MODE" = info ]; then
	SQLITE=$(find_sqlite)
	[ -f "$DB" ] && open_ro
	kv MODE info
	kv ROOT 1
	kv PKG "$PKG"
	kv DB "$DB"
	kv DB_EXISTS $([ -f "$DB" ] && echo 1 || echo 0)
	kv DB_SIZE $([ -f "$DB" ] && stat -c %s "$DB" || echo 0)
	kv DB_OWNER "$(db_owner)"
	kv SQLITE "${SQLITE:-none}"
	kv NOVA_PID "$(nova_pid)"
	kv NOVA_VERSION "$(dumpsys package "$PKG" 2>/dev/null |
		sed -n 's/^ *versionName=//p' | head -n 1)"
	kv SIZE_MAX "$SIZE_MAX"
	kv BACKUP_DIR "$BKDIR"
	kv BACKUP_COUNT "$(list_backups | wc -l | tr -d ' ')"
	kv BACKUP_LATEST "$(list_backups | head -n 1)"
	kv BACKUP_KEEP "$KEEP"
	TRG_NOW=0
	TRG_OK=0
	if [ -f "$DB" ] && [ -n "$SQLITE" ]; then
		TRG_NOW=$(trig_count)
		[ "$TRG_NOW" = "2" ] && TRG_OK=1
	fi
	kv TRIGGERS "$TRG_NOW"
	kv TRIGGERS_OK "$TRG_OK"
	kv HELPER_VERSION "$VERSION"
	exit 0
fi

if [ "$MODE" = backups ]; then
	n=0
	for f in $(list_backups); do
		[ -f "$f" ] || continue
		n=$((n + 1))
		kv BACKUP "$f|$(stat -c %s "$f")|$(date -r "$f" '+%Y-%m-%d %H:%M' 2>/dev/null)"
	done
	kv BACKUP_COUNT "$n"
	kv BACKUP_DIR "$BKDIR"
	exit 0
fi

[ -f "$DB" ] || err E_NO_DB
SQLITE=$(find_sqlite)
[ -n "$SQLITE" ] || err E_SQLITE
open_ro

kv MODE "$MODE"
kv PKG "$PKG"
kv DB "$DB"

# ----------------------------------------------------------------- restore
if [ "$MODE" = restore ]; then
	BK=$ARG
	[ -n "$BK" ] && [ -f "$BK" ] || err E_NO_BACKUP "$BK"
	[ -n "$(nova_pid)" ] && { stop_nova || err E_STOP_NOVA; }
	kv NOVA_STOPPED 1
	OWNER=$(db_owner)
	kv DB_OWNER "$OWNER"
	"$SQLITE" "$DB" "PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null 2>&1
	rm -f "$DB-wal" "$DB-shm"
	cp -f "$BK" "$DB" || err E_RESTORE "$BK"
	fix_perm
	# a restored database goes back to the plain, unguarded state
	TRG_BEFORE=$(trig_count)
	trig_drop
	fix_perm
	kv RESTORED_FROM "$BK"
	kv TRIGGERS_REMOVED "$TRG_BEFORE"
	kv TRIGGERS "$(trig_count)"
	kv COUNTS "$(row_counts "$DB")"
	kv QC "$(quick_check)"
	exit 0
fi

# ------------------------------------------------------------ schema check
TABLES=$("$SQLITE" "$DB" "select group_concat(name) from sqlite_master where type='table';" 2>&1)
case "$TABLES" in
*"unable to open"* | *"not a database"*) err E_NO_DB "$TABLES" ;;
*[Ee]rror* | *"malformed"*) err E_CORRUPT "$TABLES" ;;
esac
case ",$TABLES," in *,files,*) ;; *) err E_SCHEMA "table files missing" ;; esac
case ",$TABLES," in *,MOVIE,*) ;; *) err E_SCHEMA "table MOVIE missing" ;; esac
case ",$TABLES," in *,movie_posters,*) ;; *) err E_SCHEMA "table movie_posters missing" ;; esac

FILE_COLS=$("$SQLITE" "$DB" "pragma table_info(files);" | cut -d'|' -f2)
for col in _id _data _display_name _size media_type \
	ArchosMediaScraper_id ArchosMediaScraper_type Archos_hideFile Archos_hiddenByUser; do
	echo "$FILE_COLS" | grep -qx "$col" || err E_SCHEMA "files.$col missing"
done
MOVIE_COLS=$("$SQLITE" "$DB" "pragma table_info(MOVIE);" | cut -d'|' -f2)
echo "$MOVIE_COLS" | grep -qx video_id || err E_SCHEMA "MOVIE.video_id missing"

kv NOVA_RUNNING $([ -n "$(nova_pid)" ] && echo 1 || echo 0)
kv SIZE_MAX "$SIZE_MAX"
kv BACKUP_DIR "$BKDIR"
kv BACKUP_COUNT "$(list_backups | wc -l | tr -d ' ')"

# ------------------------------------------------------------------- scan
if [ "$MODE" = scan ]; then
	do_scan
	TRG_NOW=$(trig_count)
	kv TRIGGERS "$TRG_NOW"
	kv TRIGGERS_OK "$([ "$TRG_NOW" = "2" ] && echo 1 || echo 0)"
	kv QC "$(quick_check)"
	exit 0
fi

# -------------------------------------------------------------------- run
if [ -n "$(nova_pid)" ]; then
	stop_nova || err E_STOP_NOVA
fi
kv NOVA_STOPPED 1

OWNER=$(db_owner)
kv DB_OWNER "$OWNER"
"$SQLITE" "$DB" "PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null 2>&1

# 1. count first: a clean library stops here without writing anything
SCAN=$(do_scan)
echo "$SCAN" | grep -E '^[A-Z][A-Z0-9_]*='
case "$SCAN" in
*ERROR=E_LOCKED*) err E_LOCKED ;;
*ERROR=E_CORRUPT*) err E_CORRUPT ;;
*ERROR=*)
	err E_SCAN "$(echo "$SCAN" | sed -n 's/^DETAIL=//p')"
	;;
esac
FRAG_SMALL=$(echo "$SCAN" | sed -n 's/^FRAG_SMALL=//p')
FRAG_TOTAL=$(echo "$SCAN" | sed -n 's/^FRAG_TOTAL=//p')
FRAG_BIG=$(echo "$SCAN" | sed -n 's/^FRAG_BIG=//p')

if [ "${FRAG_SMALL:-0}" = "0" ] && [ "${FRAG_BIG:-0}" = "0" ] &&
	[ "$(trig_count)" = "2" ]; then
	kv TRIGGERS "$(trig_count)"
	kv NOTHING_TO_DO 1
	exit 0
fi

# 2. backup before anything is written
mkdir -p "$BKDIR" 2>/dev/null
[ -d "$BKDIR" ] || err E_BACKUP "cannot create $BKDIR"
TS=$(date +%Y%m%d-%H%M%S)
BK="$BKDIR/nova-media-$TS.db"
"$SQLITE" "$DB" ".backup '$BK'" >/dev/null 2>&1
[ -s "$BK" ] || err E_BACKUP "$BK"
CNT_SRC=$(row_counts "$DB")
CNT_BK=$(row_counts "$BK")
[ -n "$CNT_BK" ] && [ "$CNT_SRC" = "$CNT_BK" ] ||
	err E_BACKUP_VERIFY "$CNT_BK != $CNT_SRC"
kv BACKUP "$BK"
kv BACKUP_BYTES "$(stat -c %s "$BK")"
kv BACKUP_COUNTS "$CNT_BK"
list_backups | tail -n +$((KEEP + 1)) | while read -r f; do rm -f "$f"; done

# 3. rebuild the index set first.  Nova databases regularly carry damaged
#    localized sort indexes that quick_check does not report but that make
#    every UPDATE/DELETE fail with "database disk image is malformed".
QC=$(quick_check)
kv QC_BEFORE "$QC"
"$SQLITE" "$DB" "REINDEX;" >/dev/null 2>&1
fix_perm
QC=$(quick_check)
kv QC_AFTER_REINDEX "$QC"
[ "$QC" = "ok" ] || err E_QC "$QC"

# 4. one transaction, .bail on: all of it or none of it
TMP="$BKDIR/.clean-v$VERSION-$$.sql"
{
	echo ".bail on"
	echo "BEGIN IMMEDIATE;"
	echo "DELETE FROM MOVIE WHERE video_id IN (SELECT f._id FROM files f WHERE $PRED_SMALL);"
	echo "select 'DELETED='||changes();"
	echo "UPDATE files SET ArchosMediaScraper_id=-1, ArchosMediaScraper_type=-1 WHERE _id IN (SELECT f._id FROM files f WHERE $PRED) AND (ifnull(ArchosMediaScraper_id,0)<>-1 OR ifnull(ArchosMediaScraper_type,0)<>-1);"
	echo "select 'MARKED='||changes();"
	echo "UPDATE files SET Archos_hideFile=1, Archos_hiddenByUser=1 WHERE _id IN (SELECT f._id FROM files f WHERE $PRED_SMALL) AND (ifnull(Archos_hideFile,0)<>1 OR ifnull(Archos_hiddenByUser,0)<>1);"
	echo "select 'HIDDEN='||changes();"
	echo "COMMIT;"
} >"$TMP" 2>/dev/null || err E_WRITE "cannot write $TMP"

OUT=$("$SQLITE" "$DB" <"$TMP" 2>&1)
rm -f "$TMP"
case "$OUT" in
*[Ee]rror* | *malformed*)
	fix_perm
	err E_WRITE "$OUT"
	;;
esac
echo "$OUT" | grep -E '^(DELETED|MARKED|HIDDEN)='
fix_perm

# 5. rescan guard triggers: after this, Nova inserting or updating one of
#    these rows hides it inside the database itself, so a full rescan cannot
#    bring the fragments back.
TRG_NOW=$(trig_count)
kv TRIGGERS_BEFORE "$TRG_NOW"
if [ "$TRG_NOW" = "2" ]; then
	kv TRIGGERS_ACTION present
else
	TRGSQL="$BKDIR/.trig-v$VERSION-$$.sql"
	trig_sql "$TRGSQL" || err E_WRITE "cannot write $TRGSQL"
	TRGOUT=$("$SQLITE" "$DB" <"$TRGSQL" 2>&1)
	rm -f "$TRGSQL"
	case "$TRGOUT" in
	*[Ee]rror* | *malformed*)
		fix_perm
		err E_TRIGGER "$TRGOUT"
		;;
	esac
	fix_perm
	kv TRIGGERS_ACTION installed
fi
kv TRIGGERS "$(trig_count)"

# 6. verify
kv LEFT "$("$SQLITE" "$DB" "select count(*) from MOVIE m join files f on m.video_id=f._id where $PRED_SMALL;")"
kv UNMARK "$("$SQLITE" "$DB" "select count(*) from files f where $PRED and (ifnull(f.ArchosMediaScraper_id,0)<>-1 or ifnull(f.ArchosMediaScraper_type,0)<>-1);")"
kv UNHIDE "$("$SQLITE" "$DB" "select count(*) from files f where $PRED_SMALL and (ifnull(f.Archos_hideFile,0)<>1 or ifnull(f.Archos_hiddenByUser,0)<>1);")"
kv BIG_HIDDEN "$("$SQLITE" "$DB" "select count(*) from files f where $PRED_BIG and f.Archos_hideFile=1;")"
kv MOVIE_TOTAL "$("$SQLITE" "$DB" 'select count(*) from MOVIE;')"
kv QC "$(quick_check)"
kv DB_OWNER_AFTER "$(db_owner)"
exit 0
