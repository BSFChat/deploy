#!/bin/sh
# Exercises backup.sh against a fake deployment in a temporary directory:
#
#   sh tests/test-backup.sh
#
# Needs sqlite3, like backup.sh itself. Touches nothing outside its mktemp
# directory, and no Docker or running service is involved.
set -eu

HERE=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT INT TERM

failures=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$(( failures + 1 )); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

# A deployment with both databases, the signing key, .env and some media.
# PATH is passed in so a test can put a fake cp first.
new_deploy() {
    d="$WORK/$1"
    mkdir -p "$d/data/server/media/ab" "$d/data/identity/keys"
    cp "$HERE/backup.sh" "$d/backup.sh"
    sqlite3 "$d/data/server/bsfchat.db" 'PRAGMA journal_mode=WAL; CREATE TABLE t(x); INSERT INTO t VALUES (1);' >/dev/null
    sqlite3 "$d/data/identity/identity.db" 'CREATE TABLE accounts(id);'
    printf 'key\n' > "$d/data/identity/keys/private.pem"
    printf 'TURN_SECRET=x\n' > "$d/.env"
    printf 'blob\n' > "$d/data/server/media/ab/one"
    printf '%s\n' "$d"
}

run() { "$@" > "$WORK/out" 2>&1; }

# Backs up and verifies.
d=$(new_deploy plain)
check "backup of a complete deployment succeeds" "run sh '$d/backup.sh' '$d/out'"
archive=$(ls "$d"/out/bsfchat-*.tar.gz 2>/dev/null | head -n 1)
check "and --verify accepts it" "[ -n '$archive' ] && run sh '$d/backup.sh' --verify '$archive'"

# A missing identity database fails the backup, unless --no-identity.
d=$(new_deploy no-identity)
rm -rf "$d/data/identity"
check "missing identity database fails the backup" "! run sh '$d/backup.sh' '$d/out'"
check "--no-identity backs up without it" "run sh '$d/backup.sh' --no-identity '$d/out'"
archive=$(ls "$d"/out/bsfchat-*.tar.gz 2>/dev/null | head -n 1)
check "and --verify accepts that archive" "[ -n '$archive' ] && run sh '$d/backup.sh' --verify '$archive'"
d=$(new_deploy no-key)
rm -f "$d/data/identity/keys/private.pem"
check "missing signing key fails the backup" "! run sh '$d/backup.sh' '$d/out'"

# A file the server deletes while cp runs is left out; other errors still fail.
d=$(new_deploy vanished)
mkdir -p "$WORK/fakebin-vanish" "$WORK/fakebin-broken"
real_cp=$(command -v cp)
cat > "$WORK/fakebin-vanish/cp" <<EOF
#!/bin/sh
"$real_cp" "\$@" || exit
case "\$*" in *media*) echo "cp: cannot stat 'data/server/media/ab/two': No such file or directory" >&2; exit 1 ;; esac
EOF
cat > "$WORK/fakebin-broken/cp" <<EOF
#!/bin/sh
"$real_cp" "\$@" || exit
case "\$*" in *media*) echo "cp: error writing 'x': No space left on device" >&2; exit 1 ;; esac
EOF
chmod +x "$WORK/fakebin-vanish/cp" "$WORK/fakebin-broken/cp"
check "media deleted mid-copy does not fail the backup" \
    "PATH='$WORK/fakebin-vanish':\$PATH run sh '$d/backup.sh' '$d/out'"
check "and says so" "grep -q 'deleted by the server while being copied' '$WORK/out'"
check "any other media copy error still fails it" \
    "! PATH='$WORK/fakebin-broken':\$PATH run sh '$d/backup.sh' '$d/out2'"

# Retention in a destination whose path has a space in it.
d=$(new_deploy spaced)
dest="$d/my backups"
mkdir -p "$dest"
chmod 700 "$dest"
touch -d '40 days ago' "$dest/bsfchat-20260101T000000Z.tar.gz" "$dest/bsfchat-20260102T000000Z.tar.gz"
touch "$dest/bsfchat-20261201T000000Z.tar.gz"
check "retention runs in a destination with a space" \
    "run sh '$d/backup.sh' --prune-only --prune-older-than 30 '$dest'"
check "and deletes exactly the aged archives" \
    "[ ! -e '$dest/bsfchat-20260101T000000Z.tar.gz' ] && [ ! -e '$dest/bsfchat-20260102T000000Z.tar.gz' ] && [ -e '$dest/bsfchat-20261201T000000Z.tar.gz' ]"
check "and counts them right" "grep -q 'deleted 2 archive(s)' '$WORK/out'"

# A symlinked destination: its real mode is checked and retention reaches in.
d=$(new_deploy linked)
mkdir -p "$d/real"
chmod 700 "$d/real"
ln -s "$d/real" "$d/link"
touch -d '40 days ago' "$d/real/bsfchat-20260101T000000Z.tar.gz"
check "--require-private-dest accepts a symlink to a 0700 directory" \
    "run sh '$d/backup.sh' --prune-only --prune-older-than 30 --require-private-dest '$d/link'"
check "and retention deletes through it" "[ ! -e '$d/real/bsfchat-20260101T000000Z.tar.gz' ]"

# Leftovers of an interrupted run go once a day old; fresh ones stay.
d=$(new_deploy stale)
dest="$d/out"
mkdir -p "$dest/.bsfchat-20260101T000000Z.partial/data" "$dest/bsfchat-20260101T000000Z/data" \
         "$dest/.bsfchat-20261217T000000Z.partial"
touch "$dest/.bsfchat-20260101T000000Z.tar.gz.partial"
touch -d '2 days ago' "$dest/.bsfchat-20260101T000000Z.partial" "$dest/bsfchat-20260101T000000Z" \
      "$dest/.bsfchat-20260101T000000Z.tar.gz.partial"
chmod 700 "$dest"
check "dry run reports stale staging" \
    "run sh '$d/backup.sh' --prune-only --prune-older-than 30 --dry-run '$dest' && grep -q 'would delete leftover' '$WORK/out' && [ -e '$dest/bsfchat-20260101T000000Z' ]"
check "retention removes stale staging" \
    "run sh '$d/backup.sh' --prune-only --prune-older-than 30 '$dest'"
check "all three kinds of it" \
    "[ ! -e '$dest/.bsfchat-20260101T000000Z.partial' ] && [ ! -e '$dest/bsfchat-20260101T000000Z' ] && [ ! -e '$dest/.bsfchat-20260101T000000Z.tar.gz.partial' ]"
check "but not a fresh one" "[ -e '$dest/.bsfchat-20261217T000000Z.partial' ]"

if [ "$failures" -gt 0 ]; then
    printf '\n%s failed. Last output:\n' "$failures"
    cat "$WORK/out"
    exit 1
fi
printf '\nall passed\n'
