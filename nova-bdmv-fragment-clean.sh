#!/system/bin/sh
# =====================================================================
# nova-bdmv-fragment-clean.sh
#
# Stops Nova Video Player from scraping Blu-ray disc fragments
# (BDMV/STREAM/00000.m2ts, 00001.m2ts, ...) into bogus movie posters.
#
# What it does (device side, must run as root):
#   1. force-stop Nova so nothing holds media.db
#   2. back up media.db to <backup-dir>/nova-media-<timestamp>.db, verify the
#      row counts, and keep only the newest N backups
#   3. REINDEX the database when its indexes are damaged and refuse to write
#      unless PRAGMA quick_check comes back "ok"
#   4. delete the scraped MOVIE rows of the matching fragment files
#   5. set ArchosMediaScraper_id / ArchosMediaScraper_type = -1 on them, which
#      is Nova's "user gave up scraping" marker; the silent scraper then skips
#      those files instead of fetching random posters for them
#   6. restore owner / SELinux label, verify, optionally relaunch Nova
#
# No media file is ever modified. Only Nova's media.db is touched.
#
# Usage:
#   su -c 'sh nova-bdmv-fragment-clean.sh [options]'
#   sh nova-bdmv-fragment-clean.sh --help
#
# Typical:
#   su -c 'sh /data/local/tmp/nova-bdmv-fragment-clean.sh --dry-run'
#   su -c 'sh /data/local/tmp/nova-bdmv-fragment-clean.sh --rescan'
# =====================================================================

set -u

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

TAB=$(printf '\t')
TMPBASE=/data/local/tmp
if [ ! -d "$TMPBASE" ] || [ ! -w "$TMPBASE" ]; then
	TMPBASE=${TMPDIR:-/tmp}
fi
TMPSQL="$TMPBASE/nova-bdmv-fix.$$"
TMPIDS="$TMPBASE/nova-bdmv-ids.$$"

usage() {
	cat <<'EOF'
nova-bdmv-fragment-clean.sh - clean bogus scraped metadata for Blu-ray
BDMV/STREAM fragments in Nova Video Player's media.db

Options:
  --dry-run, -n          scan and report only, never write the database
  --rescan               relaunch Nova afterwards to trigger a rescan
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
	rm -f "$TMPSQL" "$TMPIDS" 2>/dev/null
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM

# ------------------------------------------------------------ arg parsing
while [ $# -gt 0 ]; do
	case "$1" in
	--dry-run | -n) DRY=1; shift ;;
	--rescan) RESCAN=1; shift ;;
	--pkg) need_val "$@"; PKG=$2; shift 2 ;;
	--db) need_val "$@"; DBPATH=$2; shift 2 ;;
	--backup-dir) need_val "$@"; BKDIR=$2; shift 2 ;;
	--keep) need_val "$@"; KEEP=$2; shift 2 ;;
	--media-type) need_val "$@"; MEDIA_TYPE=$2; shift 2 ;;
	--ext) need_val "$@"; EXTS=$2; shift 2 ;;
	--name-regex) need_val "$@"; NAME_RE=$2; shift 2 ;;
	--path-regex) need_val "$@"; PATH_RE=$2; shift 2 ;;
	--depth) need_val "$@"; MAXDEPTH=$2; shift 2 ;;
	--reindex) need_val "$@"; REINDEX_MODE=$2; shift 2 ;;
	--help | -h) usage; exit 0 ;;
	*) echo "unknown option: $1" >&2; echo "try --help" >&2; exit 2 ;;
	esac
done

case "$REINDEX_MODE" in
auto | always | never) ;;
*) die "--reindex takes auto, always or never" ;;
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
for col in _id _data _display_name media_type ArchosMediaScraper_id ArchosMediaScraper_type; do
	printf '%s\n' "$FILE_COLS" | grep -qx "$col" ||
		die "column files.$col is missing: this Nova version uses a different schema (report it with your Nova version)"
done
MOVIE_COLS=$("$SQLITE" "$DBPATH" "pragma table_info(MOVIE);" | cut -d'|' -f2)
printf '%s\n' "$MOVIE_COLS" | grep -qx "video_id" ||
	die "column MOVIE.video_id is missing: unsupported database schema"

echo "package       : $PKG"
echo "database      : $DBPATH"
echo "backup dir    : $BKDIR (keep $KEEP)"
echo "name rule     : $NAME_RE"
echo "path rule     : $PATH_RE"
echo "media_type    : $MEDIA_TYPE"
echo

# ------------------------------------------------------------------- scan
# Fills TMPIDS with the matching file ids and sets SCAN_HITS / SCAN_UNMARKED.
scan_matches() {
	: >"$TMPIDS"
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
		"SELECT f._id, ifnull(f.ArchosMediaScraper_id,0), ifnull(f.ArchosMediaScraper_type,0), f._data, f._display_name FROM files f WHERE $WHERE;" 2>/dev/null |
		awk -v sep="$TAB" -v idfile="$TMPIDS" -v name_re="$NAME_RE" \
			-v path_re="$PATH_RE" -v exts="$EXTS" -v maxdepth="$MAXDEPTH" '
		BEGIN { FS = sep; hits = 0; unmarked = 0 }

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
			id = $1; name = $5; path = $4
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
			print id > idfile
			if ($2 != "-1" || $3 != "-1") unmarked++
		}

		END { printf "%d %d\n", hits, unmarked }
	') || die "scan failed, sqlite3 could not read $DBPATH"

	SCAN_HITS=${SUM%% *}
	SCAN_UNMARKED=${SUM##* }
	[ -n "$SCAN_HITS" ] || SCAN_HITS=0
	[ -n "$SCAN_UNMARKED" ] || SCAN_UNMARKED=0
}

# Emits chunked SQL over TMPIDS on stdout: "count" mode prints one count per
# chunk, "fix" mode prints per-chunk statements with result markers.
emit_chunked_sql() {
	awk -v mode="$1" -v q="'" '
		function flush(   s) {
			if (buf == "") return
			if (mode == "count") {
				printf "SELECT count(*) FROM MOVIE WHERE video_id IN (%s);\n", buf
			} else {
				printf "DELETE FROM MOVIE WHERE video_id IN (%s);\n", buf
				printf "SELECT %smovie_rows_deleted=%s||changes();\n", q, q
				printf "UPDATE files SET ArchosMediaScraper_id=-1, ArchosMediaScraper_type=-1 WHERE _id IN (%s) AND (ifnull(ArchosMediaScraper_id,0)<>-1 OR ifnull(ArchosMediaScraper_type,0)<>-1);\n", buf
				printf "SELECT %sfiles_rows_marked=%s||changes();\n", q, q
			}
			buf = ""
		}
		NF { buf = (buf == "") ? $1 : buf "," $1; n++; if (n % 400 == 0) flush() }
		END { flush() }
	' "$TMPIDS"
}

sum_column() {
	awk '{ s += $1 } END { printf "%d", s + 0 }'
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
echo "matching fragments        : $SCAN_HITS"
echo "still without skip marker : $SCAN_UNMARKED"

MOVIE_BEFORE=$("$SQLITE" "$DBPATH" "select count(*) from MOVIE;")
QC_BEFORE=$("$SQLITE" "$DBPATH" "PRAGMA quick_check;" 2>&1 | sed 's/^row [0-9]* //' | sort -u | head -n 3 | tr '\n' ';')
echo "MOVIE rows (before)       : $MOVIE_BEFORE"
echo "quick_check (before)      : $QC_BEFORE"

if [ "$DRY" = 1 ]; then
	if [ "$SCAN_HITS" != 0 ]; then
		emit_chunked_sql count >"$TMPSQL"
		PENDING=$("$SQLITE" "$DBPATH" <"$TMPSQL" | sum_column)
		rm -f "$TMPSQL"
		echo "scraped MOVIE rows to drop: $PENDING"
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
echo "quick_check now           : $QC_AFTER"
[ "$QC_AFTER" = "ok;" ] || die "quick_check is not ok, refusing to modify (backup: $BK)"

# --------------------------------------------------------------- 5/7 write
echo "== 5/7 clean scraped metadata =="
{
	echo ".bail on"
	echo "BEGIN IMMEDIATE;"
	emit_chunked_sql fix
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
echo "scraped MOVIE rows deleted : $DEL"
echo "files marked as skipped    : $MRK"
fixperm

# ------------------------------------------------------------ 6/7 verify
echo "== 6/7 verify =="
scan_matches
emit_chunked_sql count >"$TMPSQL"
LEFT=$("$SQLITE" "$DBPATH" <"$TMPSQL" | sum_column)
rm -f "$TMPSQL"
MOVIE_AFTER=$("$SQLITE" "$DBPATH" "select count(*) from MOVIE;")
echo "fragments in the library   : $SCAN_HITS (kept, only their metadata is gone)"
echo "without skip marker        : $SCAN_UNMARKED (expected 0)"
echo "scraped rows left for them : $LEFT (expected 0)"
echo "MOVIE rows (before/after)  : $MOVIE_BEFORE / $MOVIE_AFTER"
echo "quick_check                : $("$SQLITE" "$DBPATH" "PRAGMA quick_check;" 2>&1 | head -n 1)"
echo "database owner             : $(stat -c '%u:%g' "$DBPATH")"
[ "$SCAN_UNMARKED" = 0 ] && [ "$LEFT" = 0 ] ||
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
echo "rollback:"
echo "  su -c 'am force-stop $PKG; cp $BK $DBPATH; rm -f $DBPATH-wal $DBPATH-shm; chown $OWNER $DBPATH; restorecon $DBPATH'"
