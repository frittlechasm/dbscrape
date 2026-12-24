#!/bin/bash

# Keep inherited shell options and this runner's nounset out of the CLI and fakes.
export -n SHELLOPTS
set -u

unset PGPASSWORD PGSSLMODE PGPASSFILE PGSERVICE PGSERVICEFILE

repoDir="$(cd "$(dirname "$0")/.." && pwd)"
fakeBin="$repoDir/tests/fake-bin"
TEST_REAL_MKTEMP="$(command -v mktemp)"
TEST_REAL_PERL="$(command -v perl)"
export TEST_REAL_MKTEMP TEST_REAL_PERL
testRoot="$(mktemp -d /tmp/dbscrape-tests.XXXXXX)" || exit 1
tables="$testRoot/runtime/tables"
testCli="$testRoot/dbscrape"
passed=0
failed=0

function cleanupTests() {
  find "$testRoot" -depth -delete
}
trap cleanupTests EXIT
mkdir "$testRoot/runtime" || exit 1
chmod 1777 "$testRoot/runtime" || exit 1
TEST_OUTPUT_TARGET="$tables"
export TEST_OUTPUT_TARGET
sed "s|/tmp/|$testRoot/runtime/|g" "$repoDir/dbscrape" > "$testCli" || exit 1
chmod 0755 "$testCli" || exit 1

function beginCase() {
  local name="$1"

  unset TEST_EXPECTED_SSLMODE TEST_EXPECTED_PASSFILE TEST_EXPECTED_PASSFILE_LINE
  unset TEST_PUBLISH_RACE TEST_UPDATE_SCENARIO
  TEST_STATE_DIR="$testRoot/$name"
  mkdir -p "$TEST_STATE_DIR"
  : > "$TEST_STATE_DIR/invocations"
  TEST_EXPECTED_PASSWORD="p@ ss/word" # pragma: allowlist secret - synthetic credential fixture
  TEST_EXPECTED_HOST="localhost"
  TEST_EXPECTED_PORT=""
  export TEST_STATE_DIR TEST_EXPECTED_PASSWORD TEST_EXPECTED_HOST TEST_EXPECTED_PORT
}

function runCli() {
  TEST_SCENARIO="$1"
  shift
  export TEST_SCENARIO

  if PGPASSWORD="$TEST_EXPECTED_PASSWORD" PATH="$fakeBin:$PATH" "$testCli" "$@" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi
}

function assertEqual() {
  local expected="$1"
  local actual="$2"
  local message="$3"

  if [ "$expected" != "$actual" ]; then
    echo "    $message: expected '$expected', got '$actual'" >&2
    return 1
  fi
}

function assertNoFile() {
  if [ -e "$1" ]; then
    echo "    unexpected file: $1" >&2
    return 1
  fi
}

function assertContains() {
  if ! grep -Fq "$1" "$2"; then
    echo "    '$1' not found in $2" >&2
    return 1
  fi
}

function assertFilesEqual() {
  if ! cmp -s "$1" "$2"; then
    echo "    files differ: $1 and $2" >&2
    return 1
  fi
}

function assertCredentialsCleaned() {
  local passfile
  while IFS= read -r passfile; do
    assertNoFile "$passfile" || return 1
  done < "$TEST_STATE_DIR/passfiles"
}

function seedSnapshot() {
  if [ -e "$tables" ] || [ -L "$tables" ]; then
    find -P "$tables" -depth -delete || return 1
  fi
  mkdir -p "$tables/retired" || return 1
  printf 'public.retired\n' > "$tables/tables.txt" || return 1
  printf 'retired_id\n' > "$tables/retired/columns.txt"
}

function assertPreviousSnapshot() {
  assertEqual public.retired "$(cat "$1/tables.txt")" "previous table list" || return 1
  assertEqual retired_id "$(cat "$1/retired/columns.txt")" "previous columns"
}

function testConnectionSettings() {
  local passfile passwordState
  beginCase native-passfile
  passfile="$TEST_STATE_DIR/native-passfile"
  (umask 077; printf '*:*:*:*:fixture\n' > "$passfile") || return 1
  TEST_EXPECTED_HOST='::1'
  TEST_EXPECTED_PORT=5433
  for passwordState in unset empty; do
    (
      [ "$passwordState" != "empty" ] || export PGPASSWORD="" # pragma: allowlist secret - synthetic credential fixture
      TEST_SCENARIO=native-passfile TEST_EXPECTED_PASSFILE="$passfile" PGPASSFILE="$passfile" \
        PATH="$fakeBin:$PATH" "$testCli" user '[::1]:5433' app
    ) < /dev/null > /dev/null || return 1
    [ -f "$passfile" ] || return 1
  done

  beginCase explicit-tls
  TEST_EXPECTED_SSLMODE=disable PGSSLMODE=disable runCli explicit-tls user localhost app
  assertEqual 0 "$CLI_STATUS" "explicit TLS mode status"
}

function testPasswordLineBreaks() {
  local lineBreak
  beginCase password-line-breaks
  for lineBreak in $'\n' $'\r'; do
    TEST_EXPECTED_PASSWORD="fixture${lineBreak}injected" # pragma: allowlist secret - synthetic credential fixture
    export TEST_EXPECTED_PASSWORD
    runCli happy user localhost app
    [ "$CLI_STATUS" -ne 0 ] || return 1
    assertContains "Password must not contain line breaks" "$TEST_STATE_DIR/stderr" || return 1
  done
  assertFilesEqual /dev/null "$TEST_STATE_DIR/invocations"
}

function testStructuredMetadata() {
  beginCase metadata
  seedSnapshot || return 1
  TEST_EXPECTED_PASSWORD='fixture:with\slashes\:and space' # pragma: allowlist secret - synthetic credential fixture
  TEST_EXPECTED_PASSFILE_LINE='*:*:*:*:fixture\:with\\slashes\\\:and space'
  export TEST_EXPECTED_PASSWORD TEST_EXPECTED_PASSFILE_LINE
  TEST_EXPECTED_PORT=5433
  runCli happy user localhost:5433 app
  if [ -e "$TEST_STATE_DIR/timeout" ]; then
    echo "    timed out waiting for five concurrent workers (a worker may have exited early)" >&2
    return 1
  fi
  assertEqual 0 "$CLI_STATUS" "metadata status" || return 1
  assertNoFile "$tables/retired" || return 1
  assertCredentialsCleaned || return 1
  assertEqual 6 "$(wc -l < "$TEST_STATE_DIR/invocations" | tr -d ' ')" "discovery plus five shared sessions" || return 1
  assertContains 'Table 7075626c6963.7573657273' "$tables/users/full-details.txt" || return 1
  assertEqual $'column_id\nname' "$(cat "$tables/audit.100%-cafe/columns.txt")" "column order" || return 1
  assertContains 'Table 7075626c6963.4f72646572204974656d73' "$tables/order-items--03000deb/full-details.txt" || return 1
  assertContains 'Table 7075626c6963.4f726465722d4974656d73' "$tables/order-items--62b48187/full-details.txt" || return 1
  assertContains '"sales data"."path/table"' "$tables/tables.txt" || return 1
  assertContains '"table" : "say\"hi\nthere"' "$tables/table-paths.jsonl" || return 1
  assertContains 'audit."100% Café"' "$tables/tables.txt" || return 1
  assertContains '"directory" : "audit.100%-cafe", "schema" : "audit", "table" : "100% Café"' "$tables/table-paths.jsonl"
}

function testEmptyReplacement() {
  beginCase empty
  seedSnapshot || return 1
  TEST_EXPECTED_HOST=/synthetic/socket
  runCli empty user /synthetic/socket app
  assertEqual 0 "$CLI_STATUS" "empty database status" || return 1
  assertNoFile "$tables/retired" || return 1
  assertFilesEqual /dev/null "$tables/tables.txt" || return 1
  assertFilesEqual /dev/null "$tables/table-paths.jsonl"
}

function testScrapeFailures() {
  local scenario
  seedSnapshot || return 1
  # In directory-failure, psql exits 0 after the commands it received, so only the
  # shard's pipeline status reports the failed mkdir.
  for scenario in list-failure columns-failure directory-failure; do
    beginCase "$scenario"
    runCli "$scenario" user localhost app
    [ "$CLI_STATUS" -ne 0 ] || return 1
    if [ "$scenario" != list-failure ]; then
      assertContains "Database scrape failed" "$TEST_STATE_DIR/stderr" || return 1
    fi
    assertPreviousSnapshot "$tables" || return 1
    assertNoFile "$tables/users" || return 1
    assertCredentialsCleaned || return 1
  done
}

function testPublicationInterference() {
  local race
  local recovery
  beginCase publication-interference
  for race in directory symlink fail-restore fail-backup-verification; do
    seedSnapshot || return 1
    TEST_PUBLISH_RACE="$race" runCli empty user localhost app
    [ "$CLI_STATUS" -ne 0 ] || return 1
    recovery="$(sed -n 's/^Previous snapshot retained at: //p' "$TEST_STATE_DIR/stderr")"
    [ -n "$recovery" ] || return 1
    assertPreviousSnapshot "$recovery" || return 1
    assertNoFile "$recovery/tables" || return 1
    assertCredentialsCleaned || return 1
  done
}

function testPublicationRollback() {
  beginCase publication-rollback
  seedSnapshot || return 1
  TEST_PUBLISH_RACE=fail-final runCli empty user localhost app
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertPreviousSnapshot "$tables" || return 1
  assertCredentialsCleaned
}

function testUpdate() {
  local installed="$testRoot/install/dbscrape"
  local linked="$testRoot/bin/dbscrape"
  local release="$testRoot/release"

  beginCase update
  mkdir -p "${installed%/*}" "${linked%/*}" || return 1
  cp "$repoDir/dbscrape" "$installed" || return 1
  ln -s ../install/dbscrape "$linked" || return 1
  cp "$installed" "$release" || return 1
  printf "\n# newer release fixture\n" >> "$release"

  (cd "$testRoot" && CDPATH="$testRoot" TEST_UPDATE_SOURCE="$release" PATH="$fakeBin:$PATH" bin/dbscrape update) \
    > "$TEST_STATE_DIR/stdout" || return 1
  [ -L "$linked" ] && [ -x "$linked" ] || return 1
  assertFilesEqual "$release" "$installed" || return 1

  TEST_UPDATE_SOURCE="$release" PATH="$fakeBin:$PATH" "$installed" update > "$TEST_STATE_DIR/stdout" || return 1
  assertContains "dbscrape is already up to date" "$TEST_STATE_DIR/stdout" || return 1

  printf "not a Bash script\n" > "$testRoot/invalid-update"
  if TEST_UPDATE_SOURCE="$testRoot/invalid-update" PATH="$fakeBin:$PATH" "$installed" update 2> "$TEST_STATE_DIR/stderr"; then
    return 1
  fi
  assertContains "Downloaded dbscrape release failed validation" "$TEST_STATE_DIR/stderr" || return 1
  [ -x "$installed" ] || return 1
  assertFilesEqual "$release" "$installed" || return 1

  if TEST_UPDATE_SCENARIO=failure TEST_UPDATE_SOURCE="$repoDir/dbscrape" PATH="$fakeBin:$PATH" \
    "$installed" update 2> "$TEST_STATE_DIR/stderr"; then
    return 1
  fi
  assertContains "Unable to download the latest dbscrape release" "$TEST_STATE_DIR/stderr" || return 1
  [ -x "$installed" ] || return 1
  assertFilesEqual "$release" "$installed"
}

function runTest() {
  local name="$1"
  local testFunction="$2"

  if "$testFunction"; then
    passed=$((passed + 1))
    echo "PASS $name"
  else
    failed=$((failed + 1))
    echo "FAIL $name"
  fi
}

runTest "native passfile, explicit TLS and IPv6" testConnectionSettings
runTest "reject password line breaks before connecting" testPasswordLineBreaks
runTest "escaped credentials and metadata across shared sessions" testStructuredMetadata
runTest "empty scrape replaces the previous snapshot" testEmptyReplacement
runTest "discovery and worker failures preserve the snapshot" testScrapeFailures
runTest "publication interference preserves a private recovery snapshot" testPublicationInterference
runTest "failed publication restores the previous snapshot when safe" testPublicationRollback
runTest "self-update preserves symlinks and keeps the executable on failure" testUpdate

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
