#!/bin/bash

set -u

repoDir="$(cd "$(dirname "$0")/.." && pwd)"
fakeBin="$repoDir/tests/fake-bin"
testRoot="$(mktemp -d /tmp/dbscrape-tests.XXXXXX)" || exit 1
originalTables="$testRoot/original-tables"
passed=0
failed=0

function cleanupTests() {
  if [ -e /tmp/tables ]; then
    find /tmp/tables -depth -delete
  fi
  if [ -e "$originalTables" ]; then
    mv "$originalTables" /tmp/tables
  fi
  find "$testRoot" -depth -delete
}

if [ -L /tmp/tables ] || { [ -e /tmp/tables ] && { [ ! -d /tmp/tables ] || [ ! -O /tmp/tables ]; }; }; then
  echo "Cannot safely preserve existing /tmp/tables" >&2
  exit 1
fi
if [ -e /tmp/tables ]; then
  mv /tmp/tables "$originalTables" || exit 1
fi
trap cleanupTests EXIT

function beginCase() {
  local name="$1"

  TEST_STATE_DIR="$testRoot/$name"
  mkdir -p "$TEST_STATE_DIR"
  : > "$TEST_STATE_DIR/invocations"
  if [ "$name" = "concurrency" ]; then
    mkdir "$TEST_STATE_DIR/active"
    printf "0\n" > "$TEST_STATE_DIR/max-active"
  fi
  TEST_EXPECTED_PASSWORD="p@ ss/word"
  TEST_EXPECTED_HOST="localhost"
  TEST_EXPECTED_PORT=""
  export TEST_STATE_DIR TEST_EXPECTED_PASSWORD TEST_EXPECTED_HOST TEST_EXPECTED_PORT
}

function runCli() {
  TEST_SCENARIO="$1"
  shift
  export TEST_SCENARIO

  if PGPASSWORD="$TEST_EXPECTED_PASSWORD" PATH="$fakeBin:$PATH" "$repoDir/dbscrape" "$@" \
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

function assertFile() {
  if [ ! -f "$1" ]; then
    echo "    missing file: $1" >&2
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

function testMissingArguments() {
  beginCase missing-arguments
  runCli happy
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertContains "Usage: dbscrape" "$TEST_STATE_DIR/stderr"
}

function testNonInteractivePassword() {
  beginCase non-interactive-password
  TEST_SCENARIO=happy
  export TEST_SCENARIO
  if env -u PGPASSWORD PATH="$fakeBin:$PATH" "$repoDir/dbscrape" user localhost app \
    < /dev/null > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertContains "Password required: set PGPASSWORD" "$TEST_STATE_DIR/stderr"
}

function testStructuredMetadata() {
  beginCase metadata
  TEST_EXPECTED_PORT="5433"
  export TEST_EXPECTED_PORT
  runCli happy user localhost:5433 app
  assertEqual 0 "$CLI_STATUS" "metadata status" || return 1
  assertFile /tmp/tables/users/full-details.txt || return 1
  assertFile /tmp/tables/audit.events/columns.txt || return 1
  assertEqual "column_id" "$(sed -n '1p' /tmp/tables/users/columns.txt)" "first column" || return 1
  assertEqual 3 "$(wc -l < "$TEST_STATE_DIR/invocations" | tr -d ' ')" "psql invocations" || return 1
  assertContains 'audit."Events"' /tmp/tables/tables.txt || return 1
  assertContains "DB Scraped!!" "$TEST_STATE_DIR/stdout"
}

function testSnapshotsAndFailures() {
  beginCase snapshots
  runCli happy user localhost app
  assertEqual 0 "$CLI_STATUS" "initial snapshot status" || return 1

  runCli detail-failure user localhost app
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertFile /tmp/tables/users/columns.txt || return 1

  runCli columns-failure user localhost app
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertFile /tmp/tables/users/columns.txt || return 1

  runCli replacement user localhost app
  assertEqual 0 "$CLI_STATUS" "replacement status" || return 1
  assertFile /tmp/tables/orders/columns.txt || return 1
  assertNoFile /tmp/tables/users || return 1

  runCli list-failure user localhost app
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertFile /tmp/tables/orders/columns.txt
}

function testLegalIdentifiers() {
  beginCase identifiers
  runCli identifiers user localhost app
  assertEqual 0 "$CLI_STATUS" "legal identifier status" || return 1
  assertFile /tmp/tables/order-items--03000deb/columns.txt || return 1
  assertFile /tmp/tables/order-items--62b48187/columns.txt || return 1
  assertFile /tmp/tables/sales-data.path-table/columns.txt || return 1
  assertFile /tmp/tables/table/columns.txt || return 1
  assertFile /tmp/tables/cafe/columns.txt || return 1
  assertFile /tmp/tables/100%-done/columns.txt || return 1
  assertFile /tmp/tables/line-break/columns.txt || return 1
  assertFile /tmp/tables/say-hi/columns.txt || return 1
  assertContains 'public."Order Items"' /tmp/tables/tables.txt || return 1
  assertContains '"sales data"."path/table"' /tmp/tables/tables.txt || return 1
  assertContains '"directory" : "order-items--03000deb"' /tmp/tables/table-paths.jsonl || return 1
  assertContains '"table" : "café"' /tmp/tables/table-paths.jsonl
}

function testConcurrencyLimit() {
  beginCase concurrency
  runCli concurrency user localhost app
  assertEqual 0 "$CLI_STATUS" "concurrency status" || return 1
  assertEqual 5 "$(sed -n '1p' "$TEST_STATE_DIR/max-active")" "maximum concurrent jobs" || return 1
  assertFile /tmp/tables/table6/columns.txt
}

function testEmptyDatabase() {
  beginCase empty
  runCli empty user localhost app
  assertEqual 0 "$CLI_STATUS" "empty database status" || return 1
  assertFile /tmp/tables/tables.txt || return 1
  assertEqual 0 "$(wc -l < /tmp/tables/tables.txt | tr -d ' ')" "empty table list" || return 1
  assertEqual 0 "$(wc -l < /tmp/tables/table-paths.jsonl | tr -d ' ')" "empty path manifest"
}

function testUpdate() {
  local installed="$testRoot/update-bin/dbscrape"
  local updateSource="$testRoot/update-source"

  beginCase update
  mkdir -p "${installed%/*}"
  cp "$repoDir/dbscrape" "$installed" || return 1
  chmod 0755 "$installed" || return 1
  cp "$repoDir/dbscrape" "$updateSource" || return 1
  printf "\n# newer release fixture\n" >> "$updateSource"
  TEST_UPDATE_SOURCE="$updateSource"
  TEST_UPDATE_SCENARIO=success
  export TEST_UPDATE_SOURCE TEST_UPDATE_SCENARIO

  if (cd "$testRoot" && CDPATH="$testRoot" PATH="$fakeBin:$PATH" update-bin/dbscrape update) \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi
  assertEqual 0 "$CLI_STATUS" "update status" || return 1
  assertFilesEqual "$updateSource" "$installed" || return 1
  assertContains "Updated dbscrape at:" "$TEST_STATE_DIR/stdout" || return 1

  if PATH="$fakeBin:$PATH" "$installed" update \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi
  assertEqual 0 "$CLI_STATUS" "up-to-date status" || return 1
  assertContains "dbscrape is already up to date" "$TEST_STATE_DIR/stdout"
}

function testFailedUpdatePreservesExecutable() {
  local installed="$testRoot/failed-update-bin/dbscrape"
  local original="$testRoot/failed-update-original"

  beginCase failed-update
  mkdir -p "${installed%/*}"
  cp "$repoDir/dbscrape" "$installed" || return 1
  chmod 0755 "$installed" || return 1
  cp "$installed" "$original" || return 1
  printf "not a Bash script\n" > "$testRoot/invalid-update"
  TEST_UPDATE_SOURCE="$testRoot/invalid-update"
  TEST_UPDATE_SCENARIO=success
  export TEST_UPDATE_SOURCE TEST_UPDATE_SCENARIO

  if PATH="$fakeBin:$PATH" "$installed" update \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertFilesEqual "$original" "$installed" || return 1
  assertContains "Downloaded dbscrape release failed validation" "$TEST_STATE_DIR/stderr" || return 1

  TEST_UPDATE_SOURCE="$repoDir/dbscrape"
  TEST_UPDATE_SCENARIO=failure
  export TEST_UPDATE_SOURCE TEST_UPDATE_SCENARIO
  if PATH="$fakeBin:$PATH" "$installed" update \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertFilesEqual "$original" "$installed" || return 1
  assertContains "Unable to download the latest dbscrape release" "$TEST_STATE_DIR/stderr"
}

function testUpdatePreservesSymlink() {
  local actual="$testRoot/symlink-actual/dbscrape"
  local linked="$testRoot/symlink-bin/dbscrape"
  local updateSource="$testRoot/symlink-update-source"

  beginCase symlink-update
  mkdir -p "${actual%/*}" "${linked%/*}"
  cp "$repoDir/dbscrape" "$actual" || return 1
  chmod 0755 "$actual" || return 1
  ln -s "../symlink-actual/dbscrape" "$linked" || return 1
  cp "$repoDir/dbscrape" "$updateSource" || return 1
  printf "\n# symlink update fixture\n" >> "$updateSource"
  TEST_UPDATE_SOURCE="$updateSource"
  TEST_UPDATE_SCENARIO=success
  export TEST_UPDATE_SOURCE TEST_UPDATE_SCENARIO

  if PATH="$fakeBin:$PATH" "$linked" update \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi
  assertEqual 0 "$CLI_STATUS" "symlink update status" || return 1
  [ -L "$linked" ] || {
    echo "    update replaced executable symlink: $linked" >&2
    return 1
  }
  assertFilesEqual "$updateSource" "$actual"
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

runTest "missing arguments" testMissingArguments
runTest "non-interactive password requirement" testNonInteractivePassword
runTest "structured metadata" testStructuredMetadata
runTest "snapshots and failures" testSnapshotsAndFailures
runTest "legal PostgreSQL identifiers" testLegalIdentifiers
runTest "five-job concurrency limit" testConcurrencyLimit
runTest "empty database" testEmptyDatabase
runTest "self-update and current-version check" testUpdate
runTest "failed and invalid updates preserve executable" testFailedUpdatePreservesExecutable
runTest "self-update preserves executable symlink" testUpdatePreservesSymlink

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
