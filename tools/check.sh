set -eu
export LC_ALL=C
test -s test/oracle/bits.zig
test -s test/consumer/main.zig
test -s test/fixtures/boolean-v1.jsonl
for suite in test/cases/*.zig; do
  for registered do
    if test "$suite" = "$registered"; then continue 2; fi
  done
  echo "Unregistered test suite $suite" >&2
  exit 1
done
find src test -name '*.zig' -exec awk '
/@embedFile|@cImport|@import[[:space:]]+\(/ { print FILENAME ":" FNR ": forbidden import form"; failed=1 }
{
 line=$0
 while (match(line,/@import\("[^"]*"\)/)) {
    name=substr(line,RSTART+9,RLENGTH-11)
    line=substr(line,RSTART+RLENGTH)
    if (name == "std" || name == "builtin" || name ~ /^[a-z_]+\.zig$/) continue
    if (FILENAME ~ /^test\/(cases|consumer)\//) continue
    if (FILENAME == "src/praxis.zig") continue
    if (FILENAME ~ /^src\/(law|derive|language|check|run|host)\// && name=="praxis_data") continue
    if (FILENAME ~ /^src\/(derive|language|check|run)\// && name=="law") continue
    if (FILENAME ~ /^src\/(run|host)\// && name=="check") continue
    if (FILENAME ~ /^src\/host\// && name=="run") continue
    print FILENAME ":" FNR ": disallowed dependency " name; failed=1
 }
}
END {exit failed}' {} +
