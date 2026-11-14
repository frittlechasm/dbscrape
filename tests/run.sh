#!/bin/bash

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

  unset TEST_EXPECTED_SSLMODE TEST_EXPECTED_PASSFILE_LINE TEST_PUBLISH_RACE
  TEST_STATE_DIR="$testRoot/$name"
  mkdir -p "$TEST_STATE_DIR"
  : > "$TEST_STATE_DIR/invocations"
  if [ "$name" = "concurrency" ]; then
    mkdir "$TEST_STATE_DIR/active"
    printf "0\n" > "$TEST_STATE_DIR/max-active"
  fi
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

function testNativePassfile() {
  beginCase native-passfile
  TEST_SCENARIO=happy
  TEST_EXPECTED_PASSFILE="$TEST_STATE_DIR/native-passfile"
  export TEST_SCENARIO TEST_EXPECTED_PASSFILE
  (umask 077; printf '*:*:*:*:fixture\n' > "$TEST_EXPECTED_PASSFILE") || return 1
  local passwordState
  local status=0
  for passwordState in unset empty; do
    if (
      unset PGPASSWORD
      [ "$passwordState" != "empty" ] || export PGPASSWORD="" # pragma: allowlist secret - synthetic credential fixture
      PGPASSFILE="$TEST_EXPECTED_PASSFILE" PATH="$fakeBin:$PATH" "$testCli" user localhost app
    ) < /dev/null > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
      CLI_STATUS=0
    else
      CLI_STATUS=$?
    fi
    assertEqual 0 "$CLI_STATUS" "native passfile status with $passwordState password" || status=1
    assertFile "$TEST_EXPECTED_PASSFILE" || status=1
  done
  unset TEST_EXPECTED_PASSFILE
  return "$status"

}

function assertCredentialsCleaned() {
  local passfile
  while IFS= read -r passfile; do
    assertNoFile "$passfile" || return 1
  done < "$TEST_STATE_DIR/passfiles"
}

function testPasswordEscapingAndCleanup() {
  beginCase password-escaping
  TEST_EXPECTED_PASSWORD='fixture:with\slashes\:and space' # pragma: allowlist secret - synthetic credential fixture
  TEST_EXPECTED_PASSFILE_LINE='*:*:*:*:fixture\:with\\slashes\\\:and space'
  export TEST_EXPECTED_PASSWORD TEST_EXPECTED_PASSFILE_LINE
  runCli happy user localhost app
  assertEqual 0 "$CLI_STATUS" "escaped password status" || return 1
  assertCredentialsCleaned || return 1

  runCli list-failure user localhost app
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertCredentialsCleaned || return 1
  runCli detail-failure user localhost app
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertCredentialsCleaned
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
  assertEqual 0 "$(wc -l < "$TEST_STATE_DIR/invocations" | tr -d ' ')" "rejected credential invocations"
}

function testExplicitTlsAndSocketHosts() {
  beginCase explicit-tls
  TEST_EXPECTED_SSLMODE=disable
  export TEST_EXPECTED_SSLMODE
  PGSSLMODE=disable runCli happy user localhost app
  assertEqual 0 "$CLI_STATUS" "explicit TLS mode status" || return 1

  unset TEST_EXPECTED_SSLMODE
  TEST_EXPECTED_HOST='::1'
  TEST_EXPECTED_PORT=5433
  export TEST_EXPECTED_HOST TEST_EXPECTED_PORT
  runCli happy user '[::1]:5433' app
  assertEqual 0 "$CLI_STATUS" "IPv6 host status" || return 1

  TEST_EXPECTED_HOST='/synthetic/socket'
  TEST_EXPECTED_PORT=''
  export TEST_EXPECTED_HOST TEST_EXPECTED_PORT
  runCli happy user /synthetic/socket app
  assertEqual 0 "$CLI_STATUS" "Unix-domain socket host status"
}

function testStructuredMetadata() {
  beginCase metadata
  TEST_EXPECTED_PORT="5433"
  export TEST_EXPECTED_PORT
  runCli happy user localhost:5433 app
  assertEqual 0 "$CLI_STATUS" "metadata status" || return 1
  assertFile "$tables"/users/full-details.txt || return 1
  assertFile "$tables"/audit.events/columns.txt || return 1
  assertEqual "column_id" "$(sed -n '1p' "$tables"/users/columns.txt)" "first column" || return 1
  assertEqual 3 "$(wc -l < "$TEST_STATE_DIR/invocations" | tr -d ' ')" "psql invocations" || return 1
  assertContains 'audit."Events"' "$tables"/tables.txt || return 1
  assertContains "DB Scraped!!" "$TEST_STATE_DIR/stdout"
}

function testSnapshotsAndFailures() {
  beginCase snapshots
  runCli happy user localhost app
  assertEqual 0 "$CLI_STATUS" "initial snapshot status" || return 1

  runCli detail-failure user localhost app
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertFile "$tables"/users/columns.txt || return 1

  runCli columns-failure user localhost app
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertFile "$tables"/users/columns.txt || return 1

  runCli replacement user localhost app
  assertEqual 0 "$CLI_STATUS" "replacement status" || return 1
  assertFile "$tables"/orders/columns.txt || return 1
  assertNoFile "$tables"/users || return 1

  runCli list-failure user localhost app
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertFile "$tables"/orders/columns.txt
}

function testPublicationInterference() {
  local race
  local recovery
  beginCase publication-interference
  for race in directory symlink fail-restore fail-backup-verification; do
    unset TEST_PUBLISH_RACE
    [ ! -e "$tables" ] && [ ! -L "$tables" ] || find -P "$tables" -depth -delete
    runCli happy user localhost app
    assertEqual 0 "$CLI_STATUS" "setup snapshot status" || return 1
    printf 'previous snapshot\n' > "$tables/old-marker"
    TEST_PUBLISH_RACE="$race"
    export TEST_PUBLISH_RACE
    runCli replacement user localhost app
    [ "$CLI_STATUS" -ne 0 ] || return 1
    if grep -Fq 'DB Scraped!!' "$TEST_STATE_DIR/stdout"; then
      echo "    publication interference reported success" >&2
      return 1
    fi
    recovery="$(sed -n 's/^Previous snapshot retained at: //p' "$TEST_STATE_DIR/stderr")"
    assertFile "$recovery/old-marker" || return 1
    assertFile "$recovery/users/columns.txt" || return 1
    assertContains 'previous snapshot' "$recovery/old-marker" || return 1
    assertNoFile "$recovery/tables" || return 1
    assertCredentialsCleaned || return 1
  done
  unset TEST_PUBLISH_RACE
}

function testPublicationRollback() {
  beginCase publication-rollback
  runCli happy user localhost app
  assertEqual 0 "$CLI_STATUS" "setup snapshot status" || return 1
  printf 'previous snapshot\n' > "$tables/old-marker"
  TEST_PUBLISH_RACE=fail-final
  export TEST_PUBLISH_RACE
  runCli replacement user localhost app
  [ "$CLI_STATUS" -ne 0 ] || return 1
  assertFile "$tables/old-marker" || return 1
  assertFile "$tables/users/columns.txt" || return 1
  assertNoFile "$tables/orders" || return 1
  assertCredentialsCleaned
}

function testLegalIdentifiers() {
  beginCase identifiers
  runCli identifiers user localhost app
  assertEqual 0 "$CLI_STATUS" "legal identifier status" || return 1
  assertFile "$tables"/order-items--03000deb/columns.txt || return 1
  assertFile "$tables"/order-items--62b48187/columns.txt || return 1
  assertFile "$tables"/sales-data.path-table/columns.txt || return 1
  assertFile "$tables"/table/columns.txt || return 1
  assertFile "$tables"/cafe/columns.txt || return 1
  assertFile "$tables"/100%-done/columns.txt || return 1
  assertFile "$tables"/line-break/columns.txt || return 1
  assertFile "$tables"/say-hi/columns.txt || return 1
  assertContains 'public."Order Items"' "$tables"/tables.txt || return 1
  assertContains '"sales data"."path/table"' "$tables"/tables.txt || return 1
  assertContains '"directory" : "order-items--03000deb"' "$tables"/table-paths.jsonl || return 1
  assertContains '"table" : "café"' "$tables"/table-paths.jsonl
}

function testConcurrencyLimit() {
  beginCase concurrency
  runCli concurrency user localhost app
  assertEqual 0 "$CLI_STATUS" "concurrency status" || return 1
  assertEqual 5 "$(sed -n '1p' "$TEST_STATE_DIR/max-active")" "maximum concurrent jobs" || return 1
  assertFile "$tables"/table6/columns.txt
}

function testEmptyDatabase() {
  beginCase empty
  runCli empty user localhost app
  assertEqual 0 "$CLI_STATUS" "empty database status" || return 1
  assertFile "$tables"/tables.txt || return 1
  assertEqual 0 "$(wc -l < "$tables"/tables.txt | tr -d ' ')" "empty table list" || return 1
  assertEqual 0 "$(wc -l < "$tables"/table-paths.jsonl | tr -d ' ')" "empty path manifest"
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
runTest "native libpq passfile" testNativePassfile
runTest "password escaping, permissions, inheritance and cleanup" testPasswordEscapingAndCleanup
runTest "reject password line breaks" testPasswordLineBreaks
runTest "explicit TLS mode, IPv6 and socket hosts" testExplicitTlsAndSocketHosts
runTest "structured metadata" testStructuredMetadata
runTest "snapshots and failures" testSnapshotsAndFailures
runTest "publication interference preserves a private recovery snapshot" testPublicationInterference
runTest "failed publication restores the previous snapshot when safe" testPublicationRollback
runTest "legal PostgreSQL identifiers" testLegalIdentifiers
runTest "five-job concurrency limit" testConcurrencyLimit
runTest "empty database" testEmptyDatabase
runTest "self-update and current-version check" testUpdate
runTest "failed and invalid updates preserve executable" testFailedUpdatePreservesExecutable
runTest "self-update preserves executable symlink" testUpdatePreservesSymlink

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
