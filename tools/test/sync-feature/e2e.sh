#!/bin/bash
# Full feature exercise of `hkm sync`. Every step is captured for the report.
set -u
# Where this run keeps its realms, captures and logs. Override with HKMTEST_DIR.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
W="${HKMTEST_DIR:-$HERE/work}"
mkdir -p "$W/bin"
for f in harness.sh e2e.sh e2e2.sh e2e3.sh leakrun.sh macleaks.sh serveleak.sh ansi2html.py report.py; do
  [ -e "$W/bin/$f" ] || ln -sf "$HERE/$f" "$W/bin/$f" 2>/dev/null || true
done
HKM="${HKM:-$HERE/../../zig-out/bin/hkm}"
export CAP="${CAP:-$W/cap}"
rm -rf "$CAP"; mkdir -p "$CAP"
source "$HERE/harness.sh"

R="$W/e2e"
rm -rf "$R"; mkdir -p "$R"
A="$R/laptop"    # device A
B="$R/phone"     # device B
S="$R/server"    # the served realm
PORT=19777
SRVLOG="$R/serve.log"

trap 'kill %1 2>/dev/null; kill %2 2>/dev/null' EXIT

# ─────────────────────────────── A. Discovery ───────────────────────────────
sec "Help and discovery"
step "the verb list"                       0 -- "$HKM" sync help
step "an unknown verb is refused"          1 -- "$HKM" sync bogusverb
step "no verb prints the help"             0 -- "$HKM" sync
step "an unknown option is refused"        1 -- "$HKM" sync stat --dir "$A" --nonsense

# ─────────────────────────────── B. Realm lifecycle ─────────────────────────
sec "Realm lifecycle"
step "create a realm"                      0 -- "$HKM" sync init --dir "$A" --name laptop
step "the realm's identity and counters"   0 -- "$HKM" sync stat --dir "$A"
step "a second init refuses to clobber"    1 -- "$HKM" sync init --dir "$A" --name laptop
step "every checksum and the hash chain"   0 -- "$HKM" sync verify --dir "$A"
shell_step "what a realm is on disk"       0 "ls -la '$A'"

# ─────────────────────────────── C. Writing ─────────────────────────────────
sec "Writing"
step "set a last-write-wins field"         0 -- "$HKM" sync set app settings theme dark --dir "$A"
step "set a JSON object"                   0 -- "$HKM" sync set app settings window '{"w":1280,"h":800}' --dir "$A"
step "set a nested path"                   0 -- "$HKM" sync set app settings window.w 1440 --dir "$A"
step "increment a counter"                 0 -- "$HKM" sync inc app settings visits 3 --dir "$A"
step "increment it again"                  0 -- "$HKM" sync inc app settings visits 4 --dir "$A"
step "decrement with a negative"           0 -- "$HKM" sync inc app settings visits -2 --dir "$A"
step "add a set member"                    0 -- "$HKM" sync add app settings tags blue --dir "$A"
step "add another"                         0 -- "$HKM" sync add app settings tags green --dir "$A"
step "remove a set member"                 0 -- "$HKM" sync rm app settings tags blue --dir "$A"
step "delete one field"                    0 -- "$HKM" sync set app settings scratch temp --dir "$A"
step "...and it is gone"                   0 -- "$HKM" sync del app settings scratch --dir "$A"
step "write into a room scope"             0 -- "$HKM" sync set notes draft body hello --dir "$A" --scope acme.web.lobby
# Deliberate, and documented in value.zig: anything that is not JSON is taken
# as a plain string, so `set ... name Ada` does what it reads like.
step "a non-JSON value becomes a string"   0 -- "$HKM" sync set app settings broken '{"unterminated":' --dir "$A"
step "a bad collection name is refused"    1 -- "$HKM" sync set 'bad name' doc k v --dir "$A"

# ─────────────────────────────── D. Reading ─────────────────────────────────
sec "Reading"
step "the merged document"                 0 -- "$HKM" sync get app settings --dir "$A"
step "a document in a room"                0 -- "$HKM" sync get notes draft --dir "$A" --scope acme.web.lobby
# Deliberate: "it is not there" is a legitimate answer, and a whole document
# can never itself be `null`, so the reply is unambiguous.
step "a document that does not exist"      0 -- "$HKM" sync get app nothing --dir "$A"
step "the collections"                     0 -- "$HKM" sync ls --dir "$A"
step "one collection's documents"          0 -- "$HKM" sync ls app --dir "$A"
step "the op history"                      0 -- "$HKM" sync log --dir "$A"
step "one op per line, machine-readable"   0 -- "$HKM" sync log --json --limit 4 --dir "$A"
step "a window over the history"           0 -- "$HKM" sync log --since 8 --dir "$A"
step "every device and its cursor"         0 -- "$HKM" sync devices --dir "$A"
step "scopes that hold data"               0 -- "$HKM" sync rooms --dir "$A"

# ─────────────────────────────── E. Directory ───────────────────────────────
sec "Rooms and project groups"
step "declare a group"                     0 -- "$HKM" sync group create acme --dir "$A"
step "declare a project in it"             0 -- "$HKM" sync project create acme.web --dir "$A"
step "declare a room in the project"       0 -- "$HKM" sync room create acme.web.lobby --dir "$A"
step "a second room"                       0 -- "$HKM" sync room create acme.web.standup --dir "$A"
step "what the directory declares"         0 -- "$HKM" sync group ls --dir "$A"
step "...its projects"                     0 -- "$HKM" sync project ls --dir "$A"
step "...its rooms"                        0 -- "$HKM" sync room ls --dir "$A"
step "who may enter the room"              0 -- "$HKM" sync members acme.web.lobby --dir "$A"
step "let a device in as editor"           0 -- "$HKM" sync grant acme.web.lobby abc123abc123abc1 --role editor --dir "$A"
step "...and a viewer"                     0 -- "$HKM" sync grant acme.web.lobby def456def456def4 --role viewer --dir "$A"
step "the member list now"                 0 -- "$HKM" sync members acme.web.lobby --dir "$A"
step "take the grant away"                 0 -- "$HKM" sync revoke acme.web.lobby def456def456def4 --dir "$A"
step "...the history still records it"     0 -- "$HKM" sync members acme.web.lobby --dir "$A"
step "a malformed scope is refused"        1 -- "$HKM" sync room create 'acme..lobby' --dir "$A"

# ─────────────────────────────── F. Credentials ─────────────────────────────
sec "Device credentials"
step "no credentials yet"                  0 -- "$HKM" sync cred ls --dir "$A"
step "mint one for a device"               0 -- "$HKM" sync cred issue phone --dir "$A"
step "a read-only credential"              0 -- "$HKM" sync cred issue viewer --read-only --dir "$A"
step "one that expires"                    0 -- "$HKM" sync cred issue temp --expires-in 30d --dir "$A"
step "one a relay may forward with"        0 -- "$HKM" sync cred issue relay --may-forward --dir "$A"
step "scoped to one room"                  0 -- "$HKM" sync cred issue kiosk --scope acme.web.lobby --dir "$A"
step "every credential and its remainder"  0 -- "$HKM" sync cred ls --dir "$A"
step "a new secret for the same id"        0 -- "$HKM" sync cred rotate phone --dir "$A"
step "push the expiry out"                 0 -- "$HKM" sync cred renew temp --expires-in 90d --dir "$A"
step "lock one out"                        0 -- "$HKM" sync cred revoke viewer --dir "$A"
step "the revoked one still shows"         0 -- "$HKM" sync cred ls --dir "$A"
step "issuing a duplicate id is refused"   1 -- "$HKM" sync cred issue phone --dir "$A"
step "rotating an unknown id is refused"   1 -- "$HKM" sync cred rotate ghost --dir "$A"

# ─────────────────────────────── G. Maintenance ─────────────────────────────
sec "Maintenance"
step "counters before compaction"          0 -- "$HKM" sync stat --dir "$A"
step "rewrite the log, keeping every op"   0 -- "$HKM" sync compact --dir "$A"
step "the documents are unchanged"         0 -- "$HKM" sync get app settings --dir "$A"
step "and the chain still verifies"        0 -- "$HKM" sync verify --dir "$A"
step "drop ops no document still needs"    0 -- "$HKM" sync compact --prune --keep 0 --dir "$A"
step "...documents still unchanged"        0 -- "$HKM" sync get app settings --dir "$A"
step "...and still verifies"               0 -- "$HKM" sync verify --dir "$A"
step "counters after a prune"              0 -- "$HKM" sync stat --dir "$A"
step "forgetting an unknown device"        1 -- "$HKM" sync forget 0000000000000000 --dir "$A"

echo "---- e2e part 1 finished, mismatches: $FAILED"
echo "$STEP" > "$CAP/.steps"
echo "$FAILED" > "$CAP/.failed"
