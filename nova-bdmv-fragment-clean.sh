#!/system/bin/sh
# =====================================================================
# nova-bdmv-fragment-clean.sh                                   v1.1.1
#
# Stops Nova Video Player from scraping Blu-ray disc fragments
# (BDMV/STREAM/00000.m2ts, 00001.m2ts, ...) into bogus movie posters.
#
# Matching rule (all must hold):
#   1. _data contains /BDMV/STREAM/ or /STREAM/
#   2. extension is .mts / .m2ts
#   3. file name is 4 to 6 digits
#   4. _size < --size-max (default 200 MB, i.e. 209715200 bytes)
#
# What it does (device side, must run as root):
#   1. force-stop Nova so nothing holds media.db
#   2. back up media.db to <backup-dir>/nova-media-<timestamp>.db, verify the
#      row counts, and keep only the newest N backups
#   3. REINDEX the database when its indexes are damaged and refuse to write
#      unless PRAGMA quick_check comes back "ok"
#   4. delete the scraped MOVIE rows of the fragments below --size-max, which
#      is what removes the wrong posters
#   5. set ArchosMediaScraper_id / ArchosMediaScraper_type = -1 on every match,
#      Nova's "user gave up scraping" marker, so its silent scraper skips them
#   6. set Archos_hideFile = 1 and Archos_hiddenByUser = 1 on the fragments
#      below --size-max so they disappear from the library list; fragments at
#      or above the threshold are the real feature and stay visible
#   7. install two triggers inside the database (nova_frag_hide_insert and
#      nova_frag_hide_update): a later INSERT or UPDATE that brings a matching
#      small fragment back is forced to skipped + hidden by SQLite itself, so
#      a full rescan in Nova can no longer undo the cleanup. Skip this with
#      --no-triggers.
#   8. restore owner / SELinux label, verify, optionally relaunch Nova
#
# No media file is ever modified. Only Nova's media.db is touched.
#
# Note: never open media.db with an external sqlite3 while Nova is scanning,
# that can leave a zero byte database behind. This script force-stops Nova
# first and waits for the process to be gone.
#
# Usage:
#   su -c 'sh nova-bdmv-fragment-clean.sh [options]'
#   sh nova-bdmv-fragment-clean.sh --help
#
# Typical:
#   su -c 'sh /data/local/tmp/nova-bdmv-fragment-clean.sh --dry-run'
#   su -c 'sh /data/local/tmp/nova-bdmv-fragment-clean.sh --size-max 52428800'
# =====================================================================

set -u

VERSION=1.1.1

# ---------------------------------------------------------------- defaults
PKG=""
DBPATH=""
BKDIR=""
KEEP=10
DRY=0
RESCAN=0
REINDEX_MODE="auto"
MEDIA_TYPE=3
EXTS="m2ts,mts"
PATH_RE="/(BDMV/)?STREAM/"
NAME_RE=""
MAXDEPTH=0
SIZE_MAX=209715200
TRIGGERS=1
NAME_DEFAULT=1
PATH_DEFAULT=1
DEPTH_DEFAULT=1

TAB=$(printf '\t')
TMPBASE=/data/local/tmp
if [ ! -d "$TMPBASE" ] || [ ! -w "$TMPBASE" ]; then
	TMPBASE=${TMPDIR:-/tmp}
fi
TMPSQL="$TMPBASE/nova-bdmv-fix.$$"
TMP_ALL="$TMPBASE/nova-bdmv-ids.$$"
TMP_SMALL="$TMPBASE/nova-bdmv-small.$$"

usage() {
	cat <<'EOF'
nova-bdmv-fragment-clean.sh - clean bogus scraped metadata for Blu-ray
BDMV/STREAM fragments in Nova Video Player's media.db

Options:
  --dry-run, -n          scan and report only, never write the database
  --rescan               relaunch Nova afterwards to trigger a rescan
  --size-max BYTES       fragments smaller than this are hidden from the
                         library (default: 209715200 = 200 MB)
  --no-triggers          do not install the two rescan guard triggers
                         (nova_frag_hide_insert / nova_frag_hide_update)
  --pkg NAME             Nova package name (default: auto-detect)
  --db PATH              media.db path (default: /data/data/<pkg>/databases/media.db)
  --backup-dir DIR       where backups are written (default: /sdcard/nova-db-backup)
  --keep N               keep the newest N backups (default: 10)
  --media-type N|any     files.media_type to consider (default: 3)
  --ext LIST             comma separated extensions (default: m2ts,mts, "" = any)
  --name-regex ERE       rule applied to the file name (default: 4-6 digits
                         followed by one of --ext, e.g. 00012.m2ts)
  --path-regex ERE       rule applied to the full path
                         (default: /(BDMV/)?STREAM/)
  --depth N              how many directory levels are allowed below the
                         STREAM directory, -1 = ignore (default: 0)
  --reindex MODE         auto | always | never (default: auto: only when
                         quick_check reports damage)
  --help, -h             this text

Notes:
  * must run as root; sqlite3 must exist on the device
  * compared to Nova's own listing, a full manual rescan rebuilds the files
    table and clears every mark, so re-run this script after rescraping
  * patterns are POSIX ERE evaluated by awk, so write [.] instead of \. and
    avoid {n,m} intervals on ROMs whose regex engine does not support them
  * dry-run is fully read-only: no backup, no REINDEX, no writes
EOF
}

die() {
	echo "error: $*" >&2
	exit 1
}

need_val() {
	[ $# -ge 2 ] || die "missing value for $1"
}

cleanup() {
	rm -f "$TMPSQL" "$TMP_ALL" "$TMP_SMALL" 2>/dev/null
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM

# ------------------------------------------------------------ arg parsing
while [ $# -gt 0 ]; do
	case "$1" in
	--dry-run | -n) DRY=1; shift ;;
	--rescan) RESCAN=1; shift ;;
	--size-max) need_val "$@"; SIZE_MAX=$2; shift 2 ;;
	--size-max=*) SIZE_MAX=${1#--size-max=}; shift ;;
	--no-triggers) TRIGGERS=0; shift ;;
	--pkg) need_val "$@"; PKG=$2; shift 2 ;;
	--db) need_val "$@"; DBPATH=$2; shift 2 ;;
	--backup-dir) need_val "$@"; BKDIR=$2; shift 2 ;;
	--keep) need_val "$@"; KEEP=$2; shift 2 ;;
	--media-type) need_val "$@"; MEDIA_TYPE=$2; shift 2 ;;
	--ext) need_val "$@"; EXTS=$2; shift 2 ;;
	--name-regex) need_val "$@"; NAME_RE=$2; NAME_DEFAULT=0; shift 2 ;;
	--path-regex) need_val "$@"; PATH_RE=$2; PATH_DEFAULT=0; shift 2 ;;
	--depth) need_val "$@"; MAXDEPTH=$2; DEPTH_DEFAULT=0; shift 2 ;;
	--reindex) need_val "$@"; REINDEX_MODE=$2; shift 2 ;;
	--help | -h) usage; exit 0 ;;
	*) echo "unknown option: $1" >&2; echo "try --help" >&2; exit 2 ;;
	esac
done

case "$REINDEX_MODE" in
auto | always | never) ;;
*) die "--reindex takes auto, always or never" ;;
esac

case "$SIZE_MAX" in
'' | *[!0-9]*) die "--size-max takes a byte count, e.g. --size-max 209715200" ;;
esac

# ---------------------------------------------------------------- preflight
[ "$(id -u)" = "0" ] || die "root is required, run: su -c 'sh $0 ...'"

SQLITE=""
for c in sqlite3 /system/xbin/sqlite3 /system/bin/sqlite3 /data/adb/magisk/sqlite3; do
	if command -v "$c" >/dev/null 2>&1; then
		SQLITE=$c
		break
	fi
done
[ -n "$SQLITE" ] || die "sqlite3 not found on the device (install one, e.g. a Magisk sqlite3 module)"

if [ -z "$PKG" ]; then
	if [ -d /data/data/org.courville.nova ]; then
		PKG=org.courville.nova
	else
		PKG=$(pm list packages 2>/dev/null | sed -n 's/^package://p' | grep -i nova | head -n 1)
	fi
fi
[ -n "$PKG" ] || die "cannot detect the Nova package, pass --pkg NAME"
[ -d "/data/data/$PKG" ] || die "no data directory for package $PKG"

[ -n "$DBPATH" ] || DBPATH="/data/data/$PKG/databases/media.db"
[ -f "$DBPATH" ] || die "database not found: $DBPATH"

if [ -z "$BKDIR" ]; then
	if [ -d /sdcard ]; then
		BKDIR=/sdcard/nova-db-backup
	else
		BKDIR=/data/local/tmp/nova-db-backup
	fi
fi

if [ -z "$NAME_RE" ]; then
	[ -n "$EXTS" ] || die "set --name-regex when --ext is empty"
	ALT=$(printf '%s' "$EXTS" | tr ',' '|')
	# [0-9] instead of {n,m}: some Android regex engines reject intervals
	NAME_RE="^[0-9][0-9][0-9][0-9][0-9]?[0-9]?[.]($ALT)\$"
fi

TABLES=$("$SQLITE" "$DBPATH" "select group_concat(name) from sqlite_master where type='table';" 2>&1) ||
	die "cannot read $DBPATH: $TABLES"
case ",$TABLES," in *,files,*) ;; *) die "table 'files' not found, unsupported database" ;; esac
case ",$TABLES," in *,MOVIE,*) ;; *) die "table 'MOVIE' not found, unsupported database" ;; esac

FILE_COLS=$("$SQLITE" "$DBPATH" "pragma table_info(files);" | cut -d'|' -f2)
for col in _id _data _display_name _size media_type \
	ArchosMediaScraper_id ArchosMediaScraper_type \
	Archos_hideFile Archos_hiddenByUser; do
	printf '%s\n' "$FILE_COLS" | grep -qx "$col" ||
		die "column files.$col is missing: this Nova version uses a different schema (report it with your Nova version)"
done
MOVIE_COLS=$("$SQLITE" "$DBPATH" "pragma table_info(MOVIE);" | cut -d'|' -f2)
printf '%s\n' "$MOVIE_COLS" | grep -qx "video_id" ||
	die "column MOVIE.video_id is missing: unsupported database schema"

# Triggers are plain SQL, so they can only mirror the built-in rule set. With a
# custom regex, depth, extension list or media type they are skipped instead of
# silently guarding the wrong rows.
TRIGGER_OK=1
[ "$TRIGGERS" = 1 ] || TRIGGER_OK=0
[ "$NAME_DEFAULT" = 1 ] || TRIGGER_OK=0
[ "$PATH_DEFAULT" = 1 ] || TRIGGER_OK=0
[ "$DEPTH_DEFAULT" = 1 ] || TRIGGER_OK=0
[ "$EXTS" = "m2ts,mts" ] || TRIGGER_OK=0
[ "$MEDIA_TYPE" = 3 ] || TRIGGER_OK=0

echo "nova-bdmv-fragment-clean v$VERSION (size-max=$SIZE_MAX bytes)"
echo "package       : $PKG"
echo "database      : $DBPATH"
echo "backup dir    : $BKDIR (keep $KEEP)"
echo "name rule     : $NAME_RE"
echo "path rule     : $PATH_RE"
echo "media_type    : $MEDIA_TYPE"
if [ "$TRIGGER_OK" = 1 ]; then
	echo "rescan guards : yes (two triggers inside media.db)"
else
	echo "rescan guards : no (rules are not expressible in SQL, or --no-triggers)"
fi
echo

# ------------------------------------------------------------------- scan
# Writes the matching ids to TMP_ALL (all matches) and TMP_SMALL (matches
# below --size-max) and sets SCAN_HITS, SCAN_UNMARKED, SCAN_SMALL,
# SCAN_TOHIDE and SCAN_BIGHIDDEN.
scan_matches() {
	: >"$TMP_ALL"
	: >"$TMP_SMALL"
	WHERE="1=1"
	if [ -n "$EXTS" ]; then
		EXTSQL=""
		OLDIFS=$IFS
		IFS=,
		for e in $EXTS; do
			EXTSQL="$EXTSQL${EXTSQL:+ OR }lower(f._display_name) LIKE '%.$e'"
		done
		IFS=$OLDIFS
		WHERE="$WHERE AND ($EXTSQL)"
	fi
	if [ "$MEDIA_TYPE" != "any" ]; then
		WHERE="$WHERE AND f.media_type = $MEDIA_TYPE"
	fi

	SUM=$("$SQLITE" -noheader -separator "$TAB" "$DBPATH" \
		"SELECT f._id, ifnull(f._size,0), ifnull(f.ArchosMediaScraper_id,0), ifnull(f.ArchosMediaScraper_type,0), ifnull(f.Archos_hideFile,0), ifnull(f.Archos_hiddenByUser,0), f._data, f._display_name FROM files f WHERE $WHERE;" 2>/dev/null |
		awk -v sep="$TAB" -v allfile="$TMP_ALL" -v smallfile="$TMP_SMALL" \
			-v name_re="$NAME_RE" -v path_re="$PATH_RE" -v exts="$EXTS" \
			-v maxdepth="$MAXDEPTH" -v sizemax="$SIZE_MAX" '
		BEGIN { FS = sep; hits = 0; unmarked = 0; small = 0; tohide = 0; bighidden = 0 }

		function slash_count(s,   i, n) {
			n = 0
			for (i = 1; i <= length(s); i++)
				if (substr(s, i, 1) == "/") n++
			return n
		}
		function after_stream(p,   rest, i, seen) {
			rest = p; seen = 0
			while ((i = index(rest, "/STREAM/")) > 0) {
				rest = substr(rest, i + 8)
				seen = 1
			}
			return seen ? rest : ""
		}
		function has_ext(nm,   i, n, arr, e, low) {
			if (exts == "") return 1
			n = split(exts, arr, ",")
			low = tolower(nm)
			for (i = 1; i <= n; i++) {
				e = "." tolower(arr[i])
				if (length(low) > length(e) &&
					substr(low, length(low) - length(e) + 1) == e) return 1
			}
			return 0
		}

		{
			id = $1; name = $8; path = $7
			if (id == "" || name == "" || path == "") next
			if (!has_ext(name)) next
			# the rule is also tried on the lowercased name so .M2TS matches
			if (name !~ name_re && tolower(name) !~ name_re) next
			if (path !~ path_re) next
			if (maxdepth >= 0) {
				rest = after_stream(path)
				if (rest == "" || slash_count(rest) > maxdepth) next
			}
			hits++
			print id > allfile
			if ($3 != "-1" || $4 != "-1") unmarked++
			if ($2 + 0 < sizemax) {
				small++
				print id > smallfile
				if ($5 != "1" || $6 != "1") tohide++
			} else if ($5 != "0" || $6 != "0") {
				bighidden++
			}
		}

		END { printf "%d %d %d %d %d\n", hits, unmarked, small, tohide, bighidden }
	') || die "scan failed, sqlite3 could not read $DBPATH"

	[ -n "$SUM" ] || die "scan produced no result"
	set -- $SUM
	SCAN_HITS=$1
	SCAN_UNMARKED=$2
	SCAN_SMALL=$3
	SCAN_TOHIDE=$4
	SCAN_BIGHIDDEN=$5
}

# Chunked SQL over an id file: "count" prints one MOVIE count per chunk,
# "delete" drops the scraped rows, "update" runs the given set clause.
emit_sql() {
	_mode=$1
	_file=$2
	_set=$3
	_cond=$4
	_marker=$5
	awk -v mode="$_mode" -v setc="$_set" -v cond="$_cond" -v marker="$_marker" -v q="'" '
		function flush() {
			if (buf == "") return
			if (mode == "count") {
				printf "SELECT count(*) FROM MOVIE WHERE video_id IN (%s);\n", buf
			} else if (mode == "delete") {
				printf "DELETE FROM MOVIE WHERE video_id IN (%s);\n", buf
				printf "SELECT %smovie_rows_deleted=%s||changes();\n", q, q
			} else {
				printf "UPDATE files SET %s WHERE _id IN (%s) AND (%s);\n", setc, buf, cond
				printf "SELECT %s%s=%s||changes();\n", q, marker, q
			}
			buf = ""
		}
		NF { buf = (buf == "") ? $1 : buf "," $1; n++; if (n % 400 == 0) flush() }
		END { flush() }
	' "$_file"
}

sum_column() {
	awk '{ s += $1 } END { printf "%d", s + 0 }'
}

# --------------------------------------------------------------- triggers
# WHEN clause shared by both rescan guards, spelled in plain SQL for the
# built-in rules (@X@ is the row alias, @SIZE@ the size threshold).
trigger_when() {
	sed -e "s|@X@|$1|g" -e "s|@SIZE@|$SIZE_MAX|g" <<'EOF'
ifnull(@X@.media_type,0)=3
 AND (upper(@X@._data) LIKE '%/BDMV/STREAM/%' OR upper(@X@._data) LIKE '%/STREAM/%')
 AND (lower(@X@._display_name) LIKE '%.m2ts' OR lower(@X@._display_name) LIKE '%.mts')
 AND instr(@X@._display_name,'.')>1
 AND substr(@X@._display_name,1,instr(@X@._display_name,'.')-1) NOT GLOB '*[^0-9]*'
 AND length(substr(@X@._display_name,1,instr(@X@._display_name,'.')-1)) BETWEEN 4 AND 6
 AND ifnull(@X@._size,0) < @SIZE@
EOF
}

emit_triggers() {
	WHEN=$(trigger_when NEW)
	printf 'DROP TRIGGER IF EXISTS nova_frag_hide_insert;\n'
	printf 'DROP TRIGGER IF EXISTS nova_frag_hide_update;\n'
	printf 'CREATE TRIGGER nova_frag_hide_insert AFTER INSERT ON files\nWHEN %s\nBEGIN\n  UPDATE files SET ArchosMediaScraper_id=-1, ArchosMediaScraper_type=-1, Archos_hideFile=1, Archos_hiddenByUser=1 WHERE _id=NEW._id;\nEND;\n' "$WHEN"
	printf 'CREATE TRIGGER nova_frag_hide_update AFTER UPDATE ON files\nWHEN %s\n AND (ifnull(NEW.ArchosMediaScraper_id,0)<>-1 OR ifnull(NEW.ArchosMediaScraper_type,0)<>-1 OR ifnull(NEW.Archos_hideFile,0)<>1 OR ifnull(NEW.Archos_hiddenByUser,0)<>1)\nBEGIN\n  UPDATE files SET ArchosMediaScraper_id=-1, ArchosMediaScraper_type=-1, Archos_hideFile=1, Archos_hiddenByUser=1 WHERE _id=NEW._id;\nEND;\n' "$WHEN"
}

# --------------------------------------------------------------- 1/7 stop
echo "== 1/7 stop Nova =="
am force-stop "$PKG"
i=0
while pidof "$PKG" >/dev/null 2>&1 && [ $i -lt 20 ]; do
	sleep 0.5
	i=$((i + 1))
done
pidof "$PKG" >/dev/null 2>&1 && die "Nova is still running, aborting without changes"
echo "Nova stopped"

OWNER=$(stat -c '%u:%g' "$DBPATH")
echo "database owner: $OWNER"

fixperm() {
	chown "$OWNER" "$DBPATH" 2>/dev/null
	for w in "$DBPATH-wal" "$DBPATH-shm"; do
		[ -f "$w" ] && chown "$OWNER" "$w" 2>/dev/null
	done
	command -v restorecon >/dev/null 2>&1 &&
		restorecon "$DBPATH" "$DBPATH-wal" "$DBPATH-shm" >/dev/null 2>&1
	return 0
}

"$SQLITE" "$DBPATH" "PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null 2>&1

# --------------------------------------------------------------- 2/7 scan
echo "== 2/7 scan =="
scan_matches
[ "$SCAN_HITS" = 0 ] && echo "no BDMV/STREAM fragments matched the current rules"
echo "matching fragments          : $SCAN_HITS"
echo "  below size-max (to hide)  : $SCAN_SMALL"
echo "  at or above size-max      : $((SCAN_HITS - SCAN_SMALL)) (kept visible)"
echo "without skip marker         : $SCAN_UNMARKED"
echo "below size-max still visible: $SCAN_TOHIDE"
echo "at or above size-max hidden : $SCAN_BIGHIDDEN (expected 0)"

MOVIE_BEFORE=$("$SQLITE" "$DBPATH" "select count(*) from MOVIE;")
QC_BEFORE=$("$SQLITE" "$DBPATH" "PRAGMA quick_check;" 2>&1 | sed 's/^row [0-9]* //' | sort -u | head -n 3 | tr '\n' ';')
echo "MOVIE rows (before)         : $MOVIE_BEFORE"
echo "quick_check (before)        : $QC_BEFORE"

if [ "$DRY" = 1 ]; then
	if [ "$SCAN_SMALL" != 0 ]; then
		emit_sql count "$TMP_SMALL" "" "" "" >"$TMPSQL"
		PENDING=$("$SQLITE" "$DBPATH" <"$TMPSQL" | sum_column)
		rm -f "$TMPSQL"
		echo "scraped MOVIE rows to drop  : $PENDING"
	fi
	echo
	echo "== dry run: nothing was written =="
	[ "$QC_BEFORE" = "ok;" ] || echo "note: the index set is damaged, a real run will REINDEX first"
	exit 0
fi

if [ "$SCAN_HITS" = 0 ]; then
	echo
	echo "nothing to do, exiting"
	exit 0
fi

# ------------------------------------------------------------- 3/7 backup
echo "== 3/7 backup =="
mkdir -p "$BKDIR" || die "cannot create $BKDIR"
TS=$(date +%Y%m%d-%H%M%S)
BK="$BKDIR/nova-media-$TS.db"
"$SQLITE" "$DBPATH" ".backup '$BK'" || die "backup failed: $BK"
[ -s "$BK" ] || die "backup is empty: $BK"

CNT_SQL="select (select count(*) from files)||'/'||(select count(*) from MOVIE);"
CNT_SRC=$("$SQLITE" "$DBPATH" "$CNT_SQL")
CNT_BK=$("$SQLITE" "$BK" "$CNT_SQL")
[ "$CNT_SRC" = "$CNT_BK" ] || die "backup row counts differ ($CNT_BK != $CNT_SRC), keeping the original database"
echo "backup: $BK ($(stat -c %s "$BK") bytes, files/MOVIE=$CNT_BK)"

ls -1t "$BKDIR"/nova-media-*.db 2>/dev/null | tail -n +$(($KEEP + 1)) | while read -r f; do
	rm -f "$f"
done

# --------------------------------------------------- 4/7 reindex + check
echo "== 4/7 check indexes =="
if [ "$QC_BEFORE" = "ok;" ]; then
	if [ "$REINDEX_MODE" = "always" ]; then
		echo "indexes are fine, REINDEX forced"
		"$SQLITE" "$DBPATH" "REINDEX;" 2>&1 | sed 's/^/  /'
		fixperm
	else
		echo "indexes are fine, skipping REINDEX"
	fi
elif [ "$REINDEX_MODE" = "never" ]; then
	die "indexes are damaged and --reindex never was given, aborting before any write"
else
	echo "damaged indexes reported, running REINDEX"
	"$SQLITE" "$DBPATH" "REINDEX;" 2>&1 | sed 's/^/  /'
	fixperm
fi

QC_AFTER=$("$SQLITE" "$DBPATH" "PRAGMA quick_check;" 2>&1 | sed 's/^row [0-9]* //' | sort -u | head -n 3 | tr '\n' ';')
echo "quick_check now             : $QC_AFTER"
[ "$QC_AFTER" = "ok;" ] || die "quick_check is not ok, refusing to modify (backup: $BK)"

# --------------------------------------------------------------- 5/7 write
echo "== 5/7 clean scraped metadata =="
{
	echo ".bail on"
	echo "BEGIN IMMEDIATE;"
	emit_sql delete "$TMP_SMALL" "" "" ""
	emit_sql update "$TMP_ALL" "ArchosMediaScraper_id=-1, ArchosMediaScraper_type=-1" \
		"ifnull(ArchosMediaScraper_id,0)<>-1 OR ifnull(ArchosMediaScraper_type,0)<>-1" \
		"files_rows_marked"
	emit_sql update "$TMP_SMALL" "Archos_hideFile=1, Archos_hiddenByUser=1" \
		"ifnull(Archos_hideFile,0)<>1 OR ifnull(Archos_hiddenByUser,0)<>1" \
		"files_rows_hidden"
	if [ "$TRIGGER_OK" = 1 ]; then
		emit_triggers
	fi
	echo "COMMIT;"
} >"$TMPSQL"

RES=$("$SQLITE" "$DBPATH" <"$TMPSQL" 2>&1)
RC=$?
rm -f "$TMPSQL"
case "$RES" in
*[Ee]rror*) RC=1 ;;
esac
if [ $RC -ne 0 ]; then
	fixperm
	die "write failed, transaction rolled back. output:
$RES
restore with: $BK"
fi

DEL=$(printf '%s\n' "$RES" | sed -n 's/^movie_rows_deleted=//p' | sum_column)
MRK=$(printf '%s\n' "$RES" | sed -n 's/^files_rows_marked=//p' | sum_column)
HID=$(printf '%s\n' "$RES" | sed -n 's/^files_rows_hidden=//p' | sum_column)
echo "scraped MOVIE rows deleted  : $DEL"
echo "files marked as skipped     : $MRK"
echo "fragments hidden from list  : $HID"
fixperm

# ------------------------------------------------------------ 6/7 verify
echo "== 6/7 verify =="
scan_matches
emit_sql count "$TMP_SMALL" "" "" "" >"$TMPSQL"
LEFT=$("$SQLITE" "$DBPATH" <"$TMPSQL" | sum_column)
HIDE_TOTAL=$("$SQLITE" "$DBPATH" "select count(*) from files where Archos_hideFile=1 and Archos_hiddenByUser=1;")
MOVIE_AFTER=$("$SQLITE" "$DBPATH" "select count(*) from MOVIE;")
NORMAL=$("$SQLITE" "$DBPATH" "select count(*) from MOVIE m join files f on m.video_id=f._id where not (upper(f._data) LIKE '%/BDMV/STREAM/%' OR upper(f._data) LIKE '%/STREAM/%');")
rm -f "$TMPSQL"
echo "fragments matching          : $SCAN_HITS"
echo "  hidden in the list        : $HIDE_TOTAL"
echo "  below size-max still shown: $SCAN_TOHIDE (expected 0)"
echo "  at or above size-max hidden: $SCAN_BIGHIDDEN (expected 0)"
echo "without skip marker         : $SCAN_UNMARKED (expected 0)"
echo "scraped rows left for them  : $LEFT (expected 0)"
echo "MOVIE rows (before/after)   : $MOVIE_BEFORE / $MOVIE_AFTER"
echo "normal movie rows untouched : $NORMAL"
echo "rescan guards installed     : $("$SQLITE" "$DBPATH" "select count(*) from sqlite_master where type='trigger' and name like 'nova_frag_hide%';") of 2"
echo "quick_check                 : $("$SQLITE" "$DBPATH" "PRAGMA quick_check;" 2>&1 | head -n 1)"
echo "database owner              : $(stat -c '%u:%g' "$DBPATH")"
[ "$SCAN_TOHIDE" = 0 ] && [ "$SCAN_BIGHIDDEN" = 0 ] && [ "$SCAN_UNMARKED" = 0 ] && [ "$LEFT" = 0 ] ||
	echo "warning: some fragments are still not clean, see the numbers above"

# ------------------------------------------------------------ 7/7 rescan
echo "== 7/7 done =="
if [ "$RESCAN" = 1 ]; then
	monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 ||
		am start -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -p "$PKG" >/dev/null 2>&1
	echo "Nova relaunched, a library rescan was requested"
	echo "check the library afterwards: fragments should be gone from the movie grid"
else
	echo "restart Nova (or add --rescan) to refresh the library"
fi

echo
echo "a manual full rescan in Nova rebuilds the files table, but the two"
echo "installed triggers push every matching small fragment straight back to"
echo "skipped + hidden. To stop that, drop the triggers:"
echo "  su -c 'sqlite3 $DBPATH \"drop trigger nova_frag_hide_insert; drop trigger nova_frag_hide_update;\"'"
echo
echo "rollback everything:"
echo "  su -c 'am force-stop $PKG; cp $BK $DBPATH; rm -f $DBPATH-wal $DBPATH-shm; chown $OWNER $DBPATH; restorecon $DBPATH'"
echo "only unhide (keep the other marks):"
echo "  su -c 'sqlite3 $DBPATH \"update files set Archos_hideFile=0, Archos_hiddenByUser=0 where _size < $SIZE_MAX and _display_name like '%.m2ts';\"'"
