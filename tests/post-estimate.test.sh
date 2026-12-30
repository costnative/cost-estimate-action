#!/usr/bin/env bash
# Tests infracost-to-estimate.jq, terraform-apply.jq, tag-policy.jq and post-estimate.sh on Infracost's own output
# in tests/fixtures and a stub curl and sleep on PATH, which record what they were asked to do and
# answer from a queue. Nothing here reaches the network. Every body posted is held to its request
# schema in the Public API contract with openapi-shape.py, so a change on either side fails here.
# The contract is the OpenAPI document of the Costnative Public API, passed as the one argument.
#
#   bash tests/post-estimate.test.sh <public.v1.json>
#   WRITE_EXPECTED=1 bash tests/post-estimate.test.sh <public.v1.json>   # rewrites tests/fixtures/expected/ first
set -euo pipefail

contract="${1:?usage: bash tests/post-estimate.test.sh <public.v1.json>, the Public API contract every posted body is held to}"
[[ -f "$contract" ]] || { echo "error: $contract is not the Public API contract file" >&2; exit 2; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
action="$(dirname "$here")"
fixtures="$here/fixtures"
filter="$action/infracost-to-estimate.jq"
apply_program="$action/terraform-apply.jq"
tag_program="$action/tag-policy.jq"
script="$action/post-estimate.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0

pass() { printf 'ok   %s\n' "$1"; }
fail() {
  printf 'FAIL %s\n' "$1"
  [[ $# -lt 2 ]] || printf '     %s\n' "$2"
  failures=$((failures + 1))
}
# check <name> <command...>: passes when the command succeeds.
check() {
  local name="$1"
  shift
  if "$@" >/dev/null; then pass "$name"; else fail "$name"; fi
}
# same_json <name> <actual file> <expected JSON>: compares with sorted keys.
same_json() {
  local name="$1" actual="$2" expected="$3"
  if diff <(jq -S . "$actual") <(jq -S . <<<"$expected") >"$work/diff" 2>&1; then
    pass "$name"
  else
    fail "$name" "$(head -40 "$work/diff")"
  fi
}

stub_bin="$work/bin"
mkdir -p "$stub_bin"
# curl: records argv and stdin (the config) per call, copies the posted body, and answers from
# response-<n>.{status,headers,body} in STUB_DIR, or response-default.*, keeping the status and
# body it answered with as call-<n>.{status,answer}. A status of 000 stands for
# a request that got no answer, and curl exits with response-<n>.exit, or 28, a timeout.
cat >"$stub_bin/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
n=$(( $(cat "$STUB_DIR/count" 2>/dev/null || echo 0) + 1 ))
echo "$n" >"$STUB_DIR/count"
printf '%s\n' "$@" >"$STUB_DIR/call-$n.argv"
cat >"$STUB_DIR/call-$n.stdin"
out="" headers="" body=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) out="$2"; shift ;;
    --dump-header) headers="$2"; shift ;;
    --data-binary) body="${2#@}"; shift ;;
  esac
  shift
done
[[ -z "$body" ]] || cp "$body" "$STUB_DIR/call-$n.body"
response="$STUB_DIR/response-$n"
[[ -f "$response.status" ]] || response="$STUB_DIR/response-default"
status="$(cat "$response.status")"
printf '%s' "$status" >"$STUB_DIR/call-$n.status"
[[ ! -f "$response.body" ]] || cp "$response.body" "$STUB_DIR/call-$n.answer"
if [[ "$status" == 000 ]]; then
  printf '000'
  exit "$(cat "$response.exit" 2>/dev/null || echo 28)"
fi
{ printf 'HTTP/2 %s\r\n' "$status"; [[ ! -f "$response.headers" ]] || cat "$response.headers"; printf '\r\n'; } >"$headers"
if [[ -f "$response.body" ]]; then cp "$response.body" "$out"; else : >"$out"; fi
printf '%s' "$status"
[[ "$status" -lt 400 ]] || exit 22
STUB
cat >"$stub_bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "$1" >>"$STUB_DIR/sleeps"
STUB
chmod +x "$stub_bin/curl" "$stub_bin/sleep"

token="test-token-for-the-stub-only"
case_number=0

# new_case: a fresh stub directory and the environment of a pull request run.
new_case() {
  case_number=$((case_number + 1))
  export STUB_DIR="$work/case-$case_number"
  mkdir -p "$STUB_DIR"
  printf '201' >"$STUB_DIR/response-default.status"
  printf '{"id":"est_01J9Z3Q4XKWD7VB2MF8N6Y","status":"proposed","planned":{"monthlyCostBefore":"742.64","monthlyCostAfter":"1303.28","monthlyChange":"560.64","unpricedResourceCount":1}}' >"$STUB_DIR/response-default.body"
  # A CI runner sets the GITHUB_ variables, which would send the script's summary to the real job.
  unset GITHUB_ACTIONS GITHUB_OUTPUT GITHUB_STEP_SUMMARY GITHUB_API_URL COSTNATIVE_TERRAFORM_PLAN_JSON \
    COSTNATIVE_TERRAFORM_STATE_JSON COSTNATIVE_BASE_URL COSTNATIVE_COMMENT COSTNATIVE_GITHUB_TOKEN COSTNATIVE_FAIL_ABOVE \
    COSTNATIVE_SAVINGS_FINDINGS COSTNATIVE_TAG_POLICY COSTNATIVE_ACCOUNT_IDS COSTNATIVE_ACTION_REF COSTNATIVE_FAIL_ON_OUTAGE RUNNER_OS
  export COSTNATIVE_MODE=submit
  export COSTNATIVE_API_TOKEN="$token"
  export COSTNATIVE_WORKSPACE_ID=wsp_8f3k2m4n5p6q7r8s9t0v1w
  export COSTNATIVE_REPOSITORY=acme/infra
  export COSTNATIVE_PULL_REQUEST=42
  export COSTNATIVE_COMMIT=9fceb02d0ae598e95dc970b74767f19372d61af8
  export COSTNATIVE_URL=https://github.com/acme/infra/pull/42
  export COSTNATIVE_INFRACOST_VERSION=0.10.41
  export COSTNATIVE_INFRACOST_JSON="$fixtures/infracost-v0.10-diff.json"
}
# respond <call> <status> [body] [headers] [curl exit]: queues one answer.
respond() {
  printf '%s' "$2" >"$STUB_DIR/response-$1.status"
  [[ -z "${3:-}" ]] || printf '%s' "$3" >"$STUB_DIR/response-$1.body"
  [[ -z "${4:-}" ]] || printf '%s\r\n' "$4" >"$STUB_DIR/response-$1.headers"
  [[ -z "${5:-}" ]] || printf '%s' "$5" >"$STUB_DIR/response-$1.exit"
}
calls() { cat "$STUB_DIR/count" 2>/dev/null || echo 0; }
# off_contract: the case answers with a receipt or a refusal outside the contract on purpose, so the
# contract checks below leave its answers out.
off_contract() { : >"$STUB_DIR/off-contract"; }
# run_script: runs post-estimate.sh with the stubs first on PATH; its output lands in
# $STUB_DIR/output and its exit status in $status.
run_script() {
  status=0
  PATH="$stub_bin:$PATH" bash "$script" >"$STUB_DIR/output" 2>&1 || status=$?
}
convert() { jq -f "$filter" --arg workspaceId wsp_8f3k2m4n5p6q7r8s9t0v1w --arg repository acme/infra --arg pullRequest 42 "$@"; }

# --- conversion: both formats, one document -------------------------------------------------

# The same change, web_app resized and web_app2 removed, as Infracost v0.10 wrote it and as
# Infracost v2's diff writes it.
same_change='{
  "workspaceId": "wsp_8f3k2m4n5p6q7r8s9t0v1w", "repository": "acme/infra", "pullRequest": 42,
  "source": "infracost", "currency": "USD",
  "resources": [
    {"address": "aws_instance.web_app", "type": "aws_instance", "change": "update",
     "monthlyCostBefore": "742.64", "monthlyCostAfter": "1303.28", "resourceIds": []},
    {"address": "aws_instance.web_app2", "type": "aws_instance", "change": "delete",
     "monthlyCostBefore": "1303.28", "monthlyCostAfter": null, "resourceIds": []}
  ]
}'
if convert "$fixtures/infracost-v0.10-diff.json" >"$work/v010.json" 2>"$work/err"; then
  same_json "v0.10 0.2 diff converts to the estimate document" "$work/v010.json" "$same_change"
else
  fail "v0.10 0.2 diff converts to the estimate document" "$(cat "$work/err")"
fi
if convert "$fixtures/infracost-v2-diff.json" >"$work/v2.json" 2>"$work/err"; then
  same_json "v2 diff of the same change converts to the same document" "$work/v2.json" "$same_change"
else
  fail "v2 diff of the same change converts to the same document" "$(cat "$work/err")"
fi
# Infracost writes its warnings to metadata.warnings: the project converts as if it had none.
jq '.projects[0].metadata.warnings = [{"code": 105, "message": "Missing Terraform vars", "data": ["variable.x"], "isError": false}]' \
  "$fixtures/infracost-v0.10-diff.json" >"$work/v010-warning.json"
if convert "$work/v010-warning.json" >"$work/v010-warning-out.json" 2>"$work/err"; then
  same_json "a v0.10 project carrying only an Infracost warning converts" "$work/v010-warning-out.json" "$same_change"
else
  fail "a v0.10 project carrying only an Infracost warning converts" "$(cat "$work/err")"
fi

# The amounts are in the currency the document's root names, so the estimate carries that one; a
# document that names none is USD, Infracost's default.
for format in v0.10:infracost-v0.10-diff v2:infracost-v2-diff; do
  name="${format%%:*}" document="$fixtures/${format#*:}.json"
  jq '.currency = "EUR"' "$document" >"$work/$name-eur.json"
  if convert "$work/$name-eur.json" >"$work/$name-eur-out.json" 2>"$work/err"; then
    same_json "a $name diff in EUR converts to the same change in EUR" "$work/$name-eur-out.json" \
      "$(jq '.currency = "EUR"' <<<"$same_change")"
  else
    fail "a $name diff in EUR converts to the same change in EUR" "$(cat "$work/err")"
  fi
  jq 'del(.currency)' "$document" >"$work/$name-no-currency.json"
  if convert "$work/$name-no-currency.json" >"$work/$name-no-currency-out.json" 2>"$work/err"; then
    same_json "a $name diff naming no currency converts in USD" "$work/$name-no-currency-out.json" "$same_change"
  else
    fail "a $name diff naming no currency converts in USD" "$(cat "$work/err")"
  fi
done

# v2: a resized instance, a removed database, a usage-priced bucket and a function whose whole
# cost depends on usage, which v2 writes as "0" beside cost_depends_on_usage: unknown, not free.
if convert "$fixtures/infracost-v2-diff-usage.json" >"$work/v2-usage.json" 2>"$work/err"; then
  same_json "v2 usage-dependent cost stays null, never zero" "$work/v2-usage.json" '{
    "workspaceId": "wsp_8f3k2m4n5p6q7r8s9t0v1w", "repository": "acme/infra", "pullRequest": 42,
    "source": "infracost", "currency": "USD",
    "resources": [
      {"address": "aws_db_instance.old", "type": "aws_db_instance", "change": "delete",
       "monthlyCostBefore": "120", "monthlyCostAfter": null, "resourceIds": []},
      {"address": "aws_instance.web_app", "type": "aws_instance", "change": "update",
       "monthlyCostBefore": "70", "monthlyCostAfter": "566", "resourceIds": []},
      {"address": "aws_lambda_function.hello", "type": "aws_lambda_function", "change": "create",
       "monthlyCostBefore": null, "monthlyCostAfter": null, "resourceIds": []},
      {"address": "aws_s3_bucket.data", "type": "aws_s3_bucket", "change": "update",
       "monthlyCostBefore": "23", "monthlyCostAfter": "46", "resourceIds": []}
    ]
  }'
else
  fail "v2 usage-dependent cost stays null, never zero" "$(cat "$work/err")"
fi

# v0.10 with no baseline: a module's indexed resource whose price Infracost could not find.
if convert "$fixtures/infracost-v0.10-new-module.json" >"$work/module.json" 2>"$work/err"; then
  same_json "v0.10 null cost stays null on a new module resource" "$work/module.json" '{
    "workspaceId": "wsp_8f3k2m4n5p6q7r8s9t0v1w", "repository": "acme/infra", "pullRequest": 42,
    "source": "infracost", "currency": "USD",
    "resources": [
      {"address": "module.ecr.aws_ecr_repository.this[0]", "type": "aws_ecr_repository",
       "change": "create", "monthlyCostBefore": null, "monthlyCostAfter": null, "resourceIds": []}
    ]
  }'
else
  fail "v0.10 null cost stays null on a new module resource" "$(cat "$work/err")"
fi

# A line Infracost wrote without a type takes it from the address, a for_each key with dots
# included.
jq '.projects[0].breakdown.resources[0] |= (.name = "module.ecr.aws_ecr_repository.this[\"a.b\"]" | .resourceType = null)' \
  "$fixtures/infracost-v0.10-new-module.json" >"$work/untyped.json"
convert "$work/untyped.json" >"$work/untyped-out.json"
check "a missing type is read from the address" \
  jq -e '[.resources[] | [.address, .type]] == [["module.ecr.aws_ecr_repository.this[\"a.b\"]", "aws_ecr_repository"]]' "$work/untyped-out.json"

# Unchanged resources, priced or null on both sides, in two projects: no line.
if convert "$fixtures/infracost-v0.10-unchanged.json" >"$work/unchanged.json" 2>"$work/err"; then
  check "unchanged resources give no line" jq -e '.resources == []' "$work/unchanged.json"
else
  fail "unchanged resources give no line" "$(cat "$work/err")"
fi

# A config-file run over a repository of several Terraform roots writes every root as a project; a
# pull request that changes only one root, first or later, posts that root's lines, never another
# root's or none.
one_root_created='{
  "workspaceId": "wsp_8f3k2m4n5p6q7r8s9t0v1w", "repository": "acme/infra", "pullRequest": 42,
  "source": "infracost", "currency": "USD",
  "resources": [
    {"address": "aws_instance.web_app3", "type": "aws_instance", "change": "create",
     "monthlyCostBefore": null, "monthlyCostAfter": "70", "resourceIds": []}
  ]
}'
jq '.projects[1].breakdown.resources += [{"name": "aws_instance.web_app3", "resourceType": "aws_instance", "monthlyCost": "70"}]' \
  "$fixtures/infracost-v0.10-unchanged.json" >"$work/second-root.json"
if convert "$work/second-root.json" >"$work/second-root-out.json" 2>"$work/err"; then
  same_json "v0.10: of two projects, only the second changed, its line is posted" "$work/second-root-out.json" "$one_root_created"
else
  fail "v0.10: of two projects, only the second changed, its line is posted" "$(cat "$work/err")"
fi
cat >"$work/second-root-v2.json" <<'EOF'
{"currency": "USD", "past_total_monthly_cost": "10", "total_monthly_cost": "80", "diff_total_monthly_cost": "70",
 "projects": [
   {"project_name": "dev", "op": "unchanged", "resources": []},
   {"project_name": "prod", "op": "changed", "resources": [
     {"name": "aws_instance.web_app3", "type": "aws_instance", "op": "added", "past_monthly_cost": "0", "monthly_cost": "70"}]}]}
EOF
if convert "$work/second-root-v2.json" >"$work/second-root-v2-out.json" 2>"$work/err"; then
  same_json "v2: of two projects, only the second changed, its line is posted" "$work/second-root-v2-out.json" "$one_root_created"
else
  fail "v2: of two projects, only the second changed, its line is posted" "$(cat "$work/err")"
fi
jq '.projects[0].breakdown.resources += [{"name": "aws_instance.web_app3", "resourceType": "aws_instance", "monthlyCost": "70"}]' \
  "$fixtures/infracost-v0.10-unchanged.json" >"$work/first-root.json"
if convert "$work/first-root.json" >"$work/first-root-out.json" 2>"$work/err"; then
  same_json "v0.10: of two projects, only the first changed, its line is posted" "$work/first-root-out.json" "$one_root_created"
else
  fail "v0.10: of two projects, only the first changed, its line is posted" "$(cat "$work/err")"
fi
cat >"$work/first-root-v2.json" <<'EOF'
{"currency": "USD", "past_total_monthly_cost": "10", "total_monthly_cost": "80", "diff_total_monthly_cost": "70",
 "projects": [
   {"project_name": "prod", "op": "changed", "resources": [
     {"name": "aws_instance.web_app3", "type": "aws_instance", "op": "added", "past_monthly_cost": "0", "monthly_cost": "70"}]},
   {"project_name": "dev", "op": "unchanged", "resources": []}]}
EOF
if convert "$work/first-root-v2.json" >"$work/first-root-v2-out.json" 2>"$work/err"; then
  same_json "v2: of two projects, only the first changed, its line is posted" "$work/first-root-v2-out.json" "$one_root_created"
else
  fail "v2: of two projects, only the first changed, its line is posted" "$(cat "$work/err")"
fi

# Optional fields travel when given and are left out when empty.
convert --arg commit 9fceb02d --arg url https://github.com/acme/infra/pull/42 --arg sourceVersion 0.10.41 \
  "$fixtures/infracost-v0.10-diff.json" >"$work/optional.json"
check "commit, url and source version travel when given" \
  jq -e '.commit == "9fceb02d" and .url == "https://github.com/acme/infra/pull/42" and .sourceVersion == "0.10.41"' "$work/optional.json"
check "empty optional fields are left out" \
  jq -e '(has("commit") or has("url") or has("sourceVersion") or has("plan") or has("tag")) | not' "$work/v010.json"

# Decimal strings are rewritten as text, never through floating point: at most 8 places, rounded
# half away from zero, no exponent, and digits a double cannot hold kept.
jq '.projects[0].breakdown.resources[0].monthlyCost = "12345678901234567.123456785"
  | .projects[0].pastBreakdown.resources[1].monthlyCost = "7.4264E+2"' \
  "$fixtures/infracost-v0.10-diff.json" >"$work/precise.json"
convert "$work/precise.json" >"$work/precise-out.json"
check "decimals keep every digit and round to 8 places" \
  jq -e '(.resources[] | select(.address == "aws_instance.web_app") | [.monthlyCostBefore, .monthlyCostAfter])
    == ["742.64", "12345678901234567.12345679"]' "$work/precise-out.json"
check "every decimal matches the contract's pattern" \
  jq -e '[.resources[] | .monthlyCostBefore, .monthlyCostAfter | select(. != null)]
    | length > 0 and all(test("^-?[0-9]+(\\.[0-9]{1,8})?$"))' "$work/precise-out.json"
jq '.projects[0].breakdown.resources[0].monthlyCost = "999.999999995"
  | .projects[0].pastBreakdown.resources[1].monthlyCost = "-0.000000001"' \
  "$fixtures/infracost-v0.10-diff.json" >"$work/carry.json"
convert "$work/carry.json" >"$work/carry-out.json"
check "rounding carries into the integer part and a vanishing negative is zero" \
  jq -e '(.resources[] | select(.address == "aws_instance.web_app") | [.monthlyCostBefore, .monthlyCostAfter])
    == ["0", "1000"]' "$work/carry-out.json"
jq '.projects[0].breakdown.resources[0].monthlyCost = "12,50"' "$fixtures/infracost-v0.10-diff.json" >"$work/comma.json"
if convert "$work/comma.json" >/dev/null 2>"$work/err"; then
  fail "a cost that is not a decimal is refused"
else
  check "a cost that is not a decimal is refused" grep -q 'aws_instance.web_app' "$work/err"
fi

# Leading zeros go but the one before the point, trailing ones after it go, and zero is never
# negative.
zeros_wrong=""
while read -r cost want; do
  jq --arg cost "$cost" '.projects[0].breakdown.resources[0].monthlyCost = $cost' \
    "$fixtures/infracost-v0.10-diff.json" >"$work/zeros.json"
  got="$(convert "$work/zeros.json" | jq -r '.resources[] | select(.address == "aws_instance.web_app") | .monthlyCostAfter')" \
    || got="a refusal"
  [[ "$got" == "$want" ]] || zeros_wrong+="$cost gave $got, not $want; "
done <<'COSTS'
007 7
0 0
00 0
000.000 0
0.50 0.5
-0.0 0
-0 0
000.1 0.1
0010.0100 10.01
-007.50 -7.5
.5 0.5
0.000000005 0.00000001
0e5 0
1.5E-3 0.0015
5e-9 0.00000001
-2.5e-2 -0.025
.5e-1 0.05
1e-9 0
COSTS
if [[ -z "$zeros_wrong" ]]; then
  pass "leading and trailing zeros are stripped, keeping one before the point"
else
  fail "leading and trailing zeros are stripped, keeping one before the point" "$zeros_wrong"
fi

# A cost Infracost wrote as a JSON number converts through its text, which jq may give with a
# negative exponent (-4.9E-9), so a small number reaches the same padding as an exponent string.
numbers_wrong=""
while read -r cost want; do
  jq --argjson cost "$cost" '.projects[0].breakdown.resources[0].monthlyCost = $cost' \
    "$fixtures/infracost-v0.10-diff.json" >"$work/number.json"
  got="$(convert "$work/number.json" | jq -r '.resources[] | select(.address == "aws_instance.web_app") | .monthlyCostAfter')" \
    || got="a refusal"
  [[ "$got" == "$want" ]] || numbers_wrong+="$cost gave $got, not $want; "
done <<'COSTS'
12.5 12.5
0.00001 0.00001
1e-5 0.00001
-0.0000000049 0
COSTS
if [[ -z "$numbers_wrong" ]]; then
  pass "a cost written as a JSON number converts as its decimal text"
else
  fail "a cost written as a JSON number converts as its decimal text" "$numbers_wrong"
fi

# --- refusals, before any request -----------------------------------------------------------

# ended <success|failure> <requests> [text]: how the last run ended, how many requests it made,
# and a text its output holds.
ended() {
  if [[ "$1" == success ]]; then [[ "$status" -eq 0 ]] || return 1; else [[ "$status" -ne 0 ]] || return 1; fi
  [[ "$(calls)" -eq "$2" ]] || return 1
  [[ -z "${3:-}" ]] || grep -qF -- "$3" "$STUB_DIR/output"
}
# argv_has <call> <argument>...: each argument is one of that curl call's arguments.
argv_has() {
  local call="$1" argument
  shift
  for argument in "$@"; do grep -qxF -- "$argument" "$STUB_DIR/call-$call.argv" || return 1; done
}
# lacks <text> <file>...: no file holds the text.
lacks() { ! grep -qF -- "$1" "${@:2}"; }
# lacks_tokens <file>...: no file holds the API token or the GitHub token.
lacks_tokens() { lacks "$token" "$@" && lacks "$github_token" "$@"; }
slept() { [[ "$(tr '\n' ' ' <"$STUB_DIR/sleeps")" == "$1" ]]; }
masked_once() {
  [[ "$(grep -cF -- "$token" "$STUB_DIR/output")" -eq 1 && "$(head -1 "$STUB_DIR/output")" == "::add-mask::$token" ]]
}

refused_before_request() {
  local name="$1" document="$2" expect="$3"
  new_case
  export COSTNATIVE_INFRACOST_JSON="$document"
  run_script
  if ended failure 0 "$expect"; then
    pass "$name"
  else
    fail "$name" "status $status, $(calls) requests: $(head -5 "$STUB_DIR/output")"
  fi
}
refused_before_request "v2 summary JSON is refused, naming the formats read" \
  "$fixtures/infracost-v2-summary.json" 'Infracost v0.10 JSON'
refused_before_request "a Terraform plan given as Infracost JSON is refused" \
  "$fixtures/terraform-plan.json" 'infracost diff --json'
refused_before_request "a v0.10 document with a failed project is refused" \
  "$fixtures/infracost-v0.10-project-error.json" 'failed in Infracost'
jq '.projects[0].metadata.errors = [{"message": "failed"}]' \
  "$fixtures/infracost-v0.10-diff.json" >"$work/no-flag-error.json"
refused_before_request "a v0.10 project error without an isError flag is refused" \
  "$work/no-flag-error.json" 'failed in Infracost'
# A project Infracost could not price on either side has both sides emptied, so read as anything but
# a failure it says that nothing changed. Plain errors carry "isError": false, and so does an error
# of the --compare-to baseline that was written without the flag.
failed_project() {
  jq --argjson errors "$1" '.projects[0].pastBreakdown = null | .projects[0].breakdown.resources = []
    | .projects[0].metadata.errors = $errors
    | if ($errors[0].message | startswith("Diff baseline error")) then .projects[0].metadata.pastErrors = $errors else . end' \
    "$fixtures/infracost-v0.10-diff.json"
}
failed_project '[{"message": "Error generating usage file", "isError": false}]' >"$work/plain-error.json"
refused_before_request "a v0.10 project error marked isError false is refused" \
  "$work/plain-error.json" 'failed in Infracost'
for flag in false true; do
  failed_project '[{"code": 102, "message": "Diff baseline error: Error loading Terraform modules", "data": null, "isError": '"$flag"'}]' \
    >"$work/baseline-error.json"
  refused_before_request "a v0.10 baseline error from --compare-to marked isError $flag is refused" \
    "$work/baseline-error.json" 'failed in Infracost'
done
refused_before_request "changes in several Terraform roots are refused" \
  "$fixtures/infracost-v0.10-projects.json" 'more than one Infracost project'
printf 'not json' >"$work/not-json"
refused_before_request "a file that is not JSON is refused" "$work/not-json" 'not JSON'
for format in v0.10:infracost-v0.10-diff v2:infracost-v2-diff; do
  for currency in '"eur"' '"EURO"' 123 null false; do
    jq --argjson currency "$currency" '.currency = $currency' "$fixtures/${format#*:}.json" >"$work/currency.json"
    refused_before_request "a ${format%%:*} diff in currency $currency is refused" \
      "$work/currency.json" "the currency $currency is not an ISO 4217 code"
  done
done

new_case
export COSTNATIVE_TERRAFORM_PLAN_JSON="$fixtures/terraform-state.json"
run_script
check "a state given as the plan is refused before any request" ended failure 0 'terraform show -json'

new_case
export COSTNATIVE_BASE_URL=http://api.costnative.com
run_script
check "a base URL that is not https is refused before any request" ended failure 0 'https URL'

new_case
export COSTNATIVE_PULL_REQUEST=abc
run_script
check "a pull request that is not a number is refused before any request" ended failure 0 'pull request number'

new_case
export COSTNATIVE_PULL_REQUEST=""
run_script
check "an event without a pull request says to pass its number" \
  ended failure 0 'pull-request is empty: this event carries no pull request, so pass its number'

new_case
export COSTNATIVE_API_TOKEN=""
run_script
check "an empty token names the fork and Dependabot runs that get no secrets" ended failure 0 \
  'api-token is empty: set it from a secret. A pull request from a fork or from Dependabot gets no secrets, so skip the job for those'

new_case
export COSTNATIVE_INFRACOST_JSON="$fixtures/infracost-v0.10-unchanged.json"
run_script
check "no changed resource posts nothing and succeeds" ended success 0 'nothing to post'

# --- estimate: the post ---------------------------------------------------------------------

new_case
export COSTNATIVE_INFRACOST_JSON="$fixtures/infracost-v2-diff-usage.json"
export COSTNATIVE_TERRAFORM_PLAN_JSON="$fixtures/terraform-plan.json"
export GITHUB_OUTPUT="$STUB_DIR/github-output"
: >"$GITHUB_OUTPUT"
run_script
check "estimate posts once and succeeds" ended success 1
check "estimate posts to /v1/cost-estimates" \
  argv_has 1 --request POST https://api.costnative.com/v1/cost-estimates
check "estimate is bounded, https only and fails with the body" \
  argv_has 1 --fail-with-body --max-time 60 --proto =https --config -
same_json "the post carries the pull request reference, the plan's changes and the ids before" \
  "$STUB_DIR/call-1.body" '{
    "workspaceId": "wsp_8f3k2m4n5p6q7r8s9t0v1w", "repository": "acme/infra", "pullRequest": 42,
    "source": "infracost", "sourceVersion": "0.10.41",
    "commit": "9fceb02d0ae598e95dc970b74767f19372d61af8",
    "url": "https://github.com/acme/infra/pull/42", "currency": "USD",
    "resources": [
      {"address": "aws_db_instance.old", "type": "aws_db_instance", "change": "delete",
       "monthlyCostBefore": "120", "monthlyCostAfter": null,
       "resourceIds": ["db-7KQ2XWLNB4HFTZJ5O3M6PDRVYE", "arn:aws:rds:us-east-1:111111111111:db:old"]},
      {"address": "aws_instance.web_app", "type": "aws_instance", "change": "replace",
       "monthlyCostBefore": "70", "monthlyCostAfter": "566",
       "resourceIds": ["i-0d1e2f3a4b5c6d7e8", "arn:aws:ec2:us-east-1:111111111111:instance/i-0d1e2f3a4b5c6d7e8"]},
      {"address": "aws_lambda_function.hello", "type": "aws_lambda_function", "change": "create",
       "monthlyCostBefore": null, "monthlyCostAfter": null, "resourceIds": []},
      {"address": "aws_s3_bucket.data", "type": "aws_s3_bucket", "change": "update",
       "monthlyCostBefore": "23", "monthlyCostAfter": "46",
       "resourceIds": ["acme-data", "arn:aws:s3:::acme-data"]}
    ]
  }'
check "the estimate id is a step output" grep -qx 'cost-estimate-id=est_01J9Z3Q4XKWD7VB2MF8N6Y' "$GITHUB_OUTPUT"

# Ids are deduplicated in order and capped at three: an aws_lb's id is its ARN, and a GCP
# resource carries a self_link.
jq '(.resource_changes[] | select(.address == "aws_s3_bucket.data" and .deposed == null) | .change.before)
      |= (.id = .arn | .self_link = "https://www.googleapis.com/storage/v1/b/acme-data")
  | (.resource_changes[] | select(.address == "aws_db_instance.old") | .change.before)
      |= (.self_link = "https://example.test/old")' \
  "$fixtures/terraform-plan.json" >"$work/plan-dedupe.json"
convert --slurpfile terraformPlan "$work/plan-dedupe.json" "$fixtures/infracost-v2-diff-usage.json" >"$work/dedupe.json"
check "ids are deduplicated in order and at most three" \
  jq -e '[.resources[] | select(.address == "aws_s3_bucket.data" or .address == "aws_db_instance.old") | .resourceIds]
    == [["db-7KQ2XWLNB4HFTZJ5O3M6PDRVYE", "arn:aws:rds:us-east-1:111111111111:db:old", "https://example.test/old"],
        ["arn:aws:s3:::acme-data", "https://www.googleapis.com/storage/v1/b/acme-data"]]' "$work/dedupe.json"

# Terraform orders a create_before_destroy replacement create first. It is a replace all the same,
# so the API takes the apply's new ids for it, with the same ids and costs as the delete-first order.
jq '(.resource_changes[] | select(.address == "aws_instance.web_app" and .deposed == null) | .change.actions)
      = ["create", "delete"]' "$fixtures/terraform-plan.json" >"$work/plan-create-first.json"
convert --slurpfile terraformPlan "$work/plan-create-first.json" "$fixtures/infracost-v2-diff-usage.json" \
  | jq .resources >"$work/create-first-resources.json"
same_json "a create_before_destroy replacement is a replace" "$work/create-first-resources.json" \
  "$(jq .resources "$fixtures/expected/infracost-v2-diff-usage+terraform-plan.json")"

# The API refuses an id over 512 characters: it is left out before the cap of three, so the next id
# takes its place, and one of exactly 512 is kept.
id_513="arn:$(printf 'x%.0s' {1..509})"
id_512="arn:$(printf 'x%.0s' {1..508})"
jq --arg arn "$id_513" --arg self_link https://www.googleapis.com/compute/v1/projects/acme/zones/us-east1-b/instances/old \
  '(.resource_changes[] | select(.address == "aws_db_instance.old") | .change.before) |= (.arn = $arn | .self_link = $self_link)' \
  "$fixtures/terraform-plan.json" >"$work/plan-long-id.json"
convert --slurpfile terraformPlan "$work/plan-long-id.json" "$fixtures/infracost-v2-diff-usage.json" >"$work/long-id.json"
check "an id over 512 characters is left out and the next takes its place" \
  jq -e '.resources[] | select(.address == "aws_db_instance.old") | .resourceIds
    == ["//compute.googleapis.com/projects/acme/zones/us-east1-b/instances/old", "db-7KQ2XWLNB4HFTZJ5O3M6PDRVYE",
        "https://www.googleapis.com/compute/v1/projects/acme/zones/us-east1-b/instances/old"]' "$work/long-id.json"
jq --arg arn "$id_512" \
  '(.resource_changes[] | select(.address == "aws_db_instance.old") | .change.before) |= (.arn = $arn | .self_link = "https://example.test/old")' \
  "$fixtures/terraform-plan.json" >"$work/plan-512-id.json"
convert --slurpfile terraformPlan "$work/plan-512-id.json" "$fixtures/infracost-v2-diff-usage.json" \
  | jq '.resources[] | select(.address == "aws_db_instance.old") | .resourceIds' >"$work/512-ids.json"
same_json "an id of exactly 512 characters is kept" "$work/512-ids.json" \
  "[\"db-7KQ2XWLNB4HFTZJ5O3M6PDRVYE\", \"$id_512\", \"https://example.test/old\"]"

# Google Cloud: its billing data names a resource by its global name, which the conversion builds
# from the self_link, so that comes first and the raw self_link, which never matches, last. A
# self_link outside projects/, such as a bucket's above, gives none.
jq '(.projects[0].pastBreakdown.resources[], .projects[0].breakdown.resources[])
      |= (if .name == "aws_instance.web_app" then .name = "google_compute_instance.default" | .resourceType = "google_compute_instance" else . end)' \
  "$fixtures/infracost-v0.10-diff.json" >"$work/gcp-estimate.json"
convert --slurpfile terraformPlan "$fixtures/terraform-gcp-plan.json" "$work/gcp-estimate.json" >"$work/gcp-out.json"
check "a GCP resource's global name is derived from its self_link and comes first" \
  jq -e '(.resources[] | select(.address == "google_compute_instance.default") | [.change, .resourceIds])
    == ["update", ["//compute.googleapis.com/projects/google.com:stschmidt/zones/us-central1-a/instances/test", "test",
                   "https://www.googleapis.com/compute/v1/projects/google.com:stschmidt/zones/us-central1-a/instances/test"]]' \
  "$work/gcp-out.json"
jq '.resource_changes[0].change.before.self_link = "https://container.googleapis.com/v1/projects/acme/locations/europe-west3/clusters/main"' \
  "$fixtures/terraform-gcp-plan.json" >"$work/gke-plan.json"
convert --slurpfile terraformPlan "$work/gke-plan.json" "$work/gcp-estimate.json" >"$work/gke-out.json"
check "a self_link on the service's own host gives its global name too" \
  jq -e '(.resources[] | select(.address == "google_compute_instance.default") | .resourceIds[0])
    == "//container.googleapis.com/projects/acme/locations/europe-west3/clusters/main"' "$work/gke-out.json"
# Cloud SQL's API is sqladmin and its path starts with sql, but Google names an instance under cloudsql.
for host in sqladmin www; do
  jq --arg link "https://$host.googleapis.com/sql/v1beta4/projects/acme/instances/orders" \
    '.resource_changes[0].change.before.self_link = $link' "$fixtures/terraform-gcp-plan.json" >"$work/sql-plan.json"
  convert --slurpfile terraformPlan "$work/sql-plan.json" "$work/gcp-estimate.json" >"$work/sql-out.json"
  check "a Cloud SQL self_link on $host gives the name Google knows the instance by" \
    jq -e '(.resources[] | select(.address == "google_compute_instance.default") | .resourceIds[0])
      == "//cloudsql.googleapis.com/projects/acme/instances/orders"' "$work/sql-out.json"
done

# Without a plan the change comes from presence in the two breakdowns, and no line has ids.
check "without a plan, presence decides the change and no line has ids" \
  jq -e '[.resources[] | [.change, (.resourceIds | length)]] == [["update", 0], ["delete", 0]]' "$work/v010.json"

# A `moved` block renames aws_instance.old to aws_instance.new. Infracost prices the base under the
# old address and the pull request under the new one; the plan names the old one previous_address.
# moved_lines <name> <infracost> <plan, or - for none> <expected resources>
moved_lines() {
  local name="$1" plan_args=()
  [[ "$3" == - ]] || plan_args=(--slurpfile terraformPlan "$3")
  if convert ${plan_args[@]+"${plan_args[@]}"} "$2" >"$work/moved-out.json" 2>"$work/err"; then
    jq .resources "$work/moved-out.json" >"$work/moved-lines.json"
    same_json "$name" "$work/moved-lines.json" "$4"
  else
    fail "$name" "$(cat "$work/err")"
  fi
}
cat >"$work/moved-v010.json" <<'EOF'
{"version": "0.2", "currency": "USD", "projects": [{"name": "main", "metadata": {},
  "pastBreakdown": {"resources": [{"name": "aws_instance.old", "resourceType": "aws_instance", "monthlyCost": "10"}]},
  "breakdown": {"resources": [{"name": "aws_instance.new", "resourceType": "aws_instance", "monthlyCost": "10"}]}}]}
EOF
cat >"$work/moved-v2.json" <<'EOF'
{"currency": "USD", "past_total_monthly_cost": "10", "total_monthly_cost": "10", "diff_total_monthly_cost": "0",
 "projects": [{"project_name": "main", "op": "changed", "resources": [
   {"name": "aws_instance.old", "op": "removed", "past_monthly_cost": "10", "monthly_cost": "0"},
   {"name": "aws_instance.new", "op": "added", "past_monthly_cost": "0", "monthly_cost": "10"}]}]}
EOF
cat >"$work/moved-plan.json" <<'EOF'
{"format_version": "1.2", "resource_changes": [
  {"address": "aws_instance.new", "previous_address": "aws_instance.old", "mode": "managed", "type": "aws_instance",
   "name": "new", "change": {"actions": ["no-op"], "before": {"id": "i-123"}, "after": {"id": "i-123"}}}]}
EOF
jq '.projects[0].breakdown.resources[0].monthlyCost = "20"' "$work/moved-v010.json" >"$work/moved-v010-resized.json"
jq '.projects[0].resources[1].monthly_cost = "20"' "$work/moved-v2.json" >"$work/moved-v2-resized.json"
jq '.resource_changes[0].change.actions = ["update"]' "$work/moved-plan.json" >"$work/moved-plan-update.json"
jq '.resource_changes[0].change.actions = ["delete", "create"]' "$work/moved-plan.json" >"$work/moved-plan-replace.json"
moved_update='[{"address": "aws_instance.new", "type": "aws_instance", "change": "update",
  "monthlyCostBefore": "10", "monthlyCostAfter": "20", "resourceIds": ["i-123"]}]'
moved_replace='[{"address": "aws_instance.new", "type": "aws_instance", "change": "replace",
  "monthlyCostBefore": "10", "monthlyCostAfter": "20", "resourceIds": ["i-123"]}]'
moved_lines "a moved resource with an unchanged cost posts no line" \
  "$work/moved-v010.json" "$work/moved-plan.json" '[]'
moved_lines "a moved and updated resource is one update with its ids" \
  "$work/moved-v010-resized.json" "$work/moved-plan-update.json" "$moved_update"
moved_lines "a moved and replaced resource is one replace" \
  "$work/moved-v010-resized.json" "$work/moved-plan-replace.json" "$moved_replace"
moved_lines "v2: a moved resource with an unchanged cost posts no line" \
  "$work/moved-v2.json" "$work/moved-plan.json" '[]'
moved_lines "v2: a moved and updated resource is one update with its ids" \
  "$work/moved-v2-resized.json" "$work/moved-plan-update.json" "$moved_update"
moved_lines "v2: a moved and replaced resource is one replace" \
  "$work/moved-v2-resized.json" "$work/moved-plan-replace.json" "$moved_replace"

# An update at an unchanged cost has no line without a move (v0.10 drops it, v2 does not list it),
# so it has none with one either, whatever the plan does to the resource.
moved_lines "a moved and updated resource with an unchanged cost posts no line" \
  "$work/moved-v010.json" "$work/moved-plan-update.json" '[]'
moved_lines "a moved and replaced resource with an unchanged cost posts no line" \
  "$work/moved-v010.json" "$work/moved-plan-replace.json" '[]'
moved_lines "v2: a moved and updated resource with an unchanged cost posts no line" \
  "$work/moved-v2.json" "$work/moved-plan-update.json" '[]'
# Infracost could price neither address: both costs are unknown, which counts as unchanged.
jq '.projects[0].pastBreakdown.resources[0].monthlyCost = null | .projects[0].breakdown.resources[0].monthlyCost = null' \
  "$work/moved-v010.json" >"$work/moved-unknown.json"
jq '.projects[0].resources[] |= . + {cost_depends_on_usage: true, past_monthly_cost: "0", monthly_cost: "0"}' \
  "$work/moved-v2.json" >"$work/moved-v2-unknown.json"
moved_lines "a moved and updated resource Infracost could not price posts no line" \
  "$work/moved-unknown.json" "$work/moved-plan-update.json" '[]'
moved_lines "v2: a moved and updated resource Infracost could not price posts no line" \
  "$work/moved-v2-unknown.json" "$work/moved-plan-update.json" '[]'

# Infracost priced the old address but not the new one: the line still belongs to the resource the
# plan moved, so it is at the new address, with the plan's ids and an unknown cost after.
jq '.projects[0].breakdown.resources = []' "$work/moved-v010.json" >"$work/moved-to-unpriced.json"
jq 'del(.projects[0].resources[1])' "$work/moved-v2.json" >"$work/moved-v2-to-unpriced.json"
moved_to_unpriced='[{"address": "aws_instance.new", "type": "aws_instance", "change": "update",
  "monthlyCostBefore": "10", "monthlyCostAfter": null, "resourceIds": ["i-123"]}]'
moved_lines "a move to an address Infracost did not price is one update at the new address" \
  "$work/moved-to-unpriced.json" "$work/moved-plan.json" "$moved_to_unpriced"
moved_lines "v2: a move to an address Infracost did not price is one update at the new address" \
  "$work/moved-v2-to-unpriced.json" "$work/moved-plan.json" "$moved_to_unpriced"
cp "$work/moved-out.json" "$work/moved-to-unpriced-out.json"

# Infracost priced the new address but not the old one: the cost before is unknown, not the "0"
# v2 writes as an added resource's past cost.
jq '.projects[0].pastBreakdown.resources = []' "$work/moved-v010.json" >"$work/moved-unpriced.json"
jq 'del(.projects[0].resources[0])' "$work/moved-v2.json" >"$work/moved-v2-unpriced.json"
moved_from_unpriced='[{"address": "aws_instance.new", "type": "aws_instance", "change": "update",
  "monthlyCostBefore": null, "monthlyCostAfter": "10", "resourceIds": ["i-123"]}]'
moved_lines "an updated move from an address Infracost did not price has an unknown cost before" \
  "$work/moved-unpriced.json" "$work/moved-plan-update.json" "$moved_from_unpriced"
moved_lines "v2: an updated move from an address Infracost did not price has an unknown cost before" \
  "$work/moved-v2-unpriced.json" "$work/moved-plan-update.json" "$moved_from_unpriced"

# Beside the move, a plain create and a plain delete keep their own lines.
jq '.projects[0].pastBreakdown.resources += [{"name": "aws_db_instance.gone", "resourceType": "aws_db_instance", "monthlyCost": "120"}]
  | .projects[0].breakdown.resources += [{"name": "aws_instance.added", "resourceType": "aws_instance", "monthlyCost": "30"}]' \
  "$work/moved-v010.json" >"$work/moved-beside.json"
jq '.resource_changes += [
    {"address": "aws_instance.added", "mode": "managed", "type": "aws_instance", "name": "added",
     "change": {"actions": ["create"], "before": null, "after": {}}},
    {"address": "aws_db_instance.gone", "mode": "managed", "type": "aws_db_instance", "name": "gone",
     "change": {"actions": ["delete"], "before": {"id": "db-1"}, "after": null}}]' \
  "$work/moved-plan.json" >"$work/moved-beside-plan.json"
moved_lines "a create and a delete beside a move keep their lines" \
  "$work/moved-beside.json" "$work/moved-beside-plan.json" '[
    {"address": "aws_db_instance.gone", "type": "aws_db_instance", "change": "delete",
     "monthlyCostBefore": "120", "monthlyCostAfter": null, "resourceIds": ["db-1"]},
    {"address": "aws_instance.added", "type": "aws_instance", "change": "create",
     "monthlyCostBefore": null, "monthlyCostAfter": "30", "resourceIds": []}]'

# A module moved as a whole moves each of its resources; one of them is also resized.
cat >"$work/moved-module.json" <<'EOF'
{"version": "0.2", "currency": "USD", "projects": [{"name": "main", "metadata": {},
  "pastBreakdown": {"resources": [
    {"name": "module.a.aws_instance.x[0]", "resourceType": "aws_instance", "monthlyCost": "5"},
    {"name": "module.a.aws_instance.x[1]", "resourceType": "aws_instance", "monthlyCost": "5"}]},
  "breakdown": {"resources": [
    {"name": "module.b.aws_instance.x[0]", "resourceType": "aws_instance", "monthlyCost": "5"},
    {"name": "module.b.aws_instance.x[1]", "resourceType": "aws_instance", "monthlyCost": "7"}]}}]}
EOF
cat >"$work/moved-module-plan.json" <<'EOF'
{"format_version": "1.2", "resource_changes": [
  {"address": "module.b.aws_instance.x[0]", "previous_address": "module.a.aws_instance.x[0]", "module_address": "module.b",
   "mode": "managed", "type": "aws_instance", "name": "x", "index": 0,
   "change": {"actions": ["no-op"], "before": {"id": "i-0"}, "after": {"id": "i-0"}}},
  {"address": "module.b.aws_instance.x[1]", "previous_address": "module.a.aws_instance.x[1]", "module_address": "module.b",
   "mode": "managed", "type": "aws_instance", "name": "x", "index": 1,
   "change": {"actions": ["update"], "before": {"id": "i-1"}, "after": {"id": "i-1"}}}]}
EOF
moved_lines "a module moved as a whole pairs each of its resources" \
  "$work/moved-module.json" "$work/moved-module-plan.json" '[
    {"address": "module.b.aws_instance.x[1]", "type": "aws_instance", "change": "update",
     "monthlyCostBefore": "5", "monthlyCostAfter": "7", "resourceIds": ["i-1"]}]'
cp "$work/moved-out.json" "$work/moved-module-out.json"

# A move from count to for_each renames aws_instance.x[0] to aws_instance.x["a"].
jq '.projects[0].pastBreakdown.resources[0].name = "aws_instance.x[0]"
  | .projects[0].breakdown.resources[0].name = "aws_instance.x[\"a\"]"' \
  "$work/moved-v010-resized.json" >"$work/moved-for-each.json"
jq '.resource_changes[0] += {address: "aws_instance.x[\"a\"]", previous_address: "aws_instance.x[0]", name: "x", index: "a"}' \
  "$work/moved-plan-update.json" >"$work/moved-for-each-plan.json"
moved_lines "a count instance moved to a for_each key is one update with its ids" \
  "$work/moved-for-each.json" "$work/moved-for-each-plan.json" '[
    {"address": "aws_instance.x[\"a\"]", "type": "aws_instance", "change": "update",
     "monthlyCostBefore": "10", "monthlyCostAfter": "20", "resourceIds": ["i-123"]}]'

# Neighbours that stay as they were: an old address Infracost did not price leaves the line at the
# new one alone, and without a plan nothing says the two addresses are one resource.
moved_lines "a move from an address Infracost did not price is one line at the new address" \
  "$work/moved-unpriced.json" "$work/moved-plan.json" '[
    {"address": "aws_instance.new", "type": "aws_instance", "change": "create",
     "monthlyCostBefore": null, "monthlyCostAfter": "10", "resourceIds": []}]'
moved_lines "without a plan, a move is still a delete and a create" \
  "$work/moved-v010.json" - '[
    {"address": "aws_instance.new", "type": "aws_instance", "change": "create",
     "monthlyCostBefore": null, "monthlyCostAfter": "10", "resourceIds": []},
    {"address": "aws_instance.old", "type": "aws_instance", "change": "delete",
     "monthlyCostBefore": "10", "monthlyCostAfter": null, "resourceIds": []}]'

new_case
export COSTNATIVE_INFRACOST_JSON="$work/moved-v010.json"
export COSTNATIVE_TERRAFORM_PLAN_JSON="$work/moved-plan.json"
run_script
check "a pull request that only moves a resource posts nothing and succeeds" ended success 0 'nothing to post'

# --- the token ------------------------------------------------------------------------------

new_case
run_script
check "the token is never on curl's command line" lacks "$token" "$STUB_DIR"/call-*.argv
check "the token reaches curl only as the header in its config on stdin" \
  grep -qxF "header = \"Authorization: Bearer $token\"" "$STUB_DIR/call-1.stdin"
check "the token is not in the output" lacks "$token" "$STUB_DIR/output"

new_case
export GITHUB_ACTIONS=true
run_script
check "in GitHub Actions the token is masked first and appears nowhere else" masked_once

# A line break would split the mask command and end the curl config line, so a token holding any
# control character is refused before either, and the run prints none of it.
for breaker in $'\n' $'\r' $'\t'; do
  new_case
  export GITHUB_ACTIONS=true
  export COSTNATIVE_API_TOKEN="$token${breaker}url = \"https://attacker.test\""
  run_script
  if ended failure 0 'api-token holds a control character' && lacks "$token" "$STUB_DIR/output"; then
    pass "a token holding $(printf '%q' "$breaker") is refused before the mask and any request"
  else
    fail "a token holding $(printf '%q' "$breaker") is refused before the mask and any request" \
      "status $status, $(calls) requests: $(head -3 "$STUB_DIR/output")"
  fi
done

# --- retries --------------------------------------------------------------------------------

new_case
respond 1 429 '{"type":"about:blank","title":"Rate Limit Exceeded","status":429,"code":"rate_limit_exceeded","isRetryable":true}' 'Retry-After: 7'
respond 2 503 '{"type":"about:blank","title":"Service Unavailable","status":503,"code":"service_unavailable","isRetryable":true}'
respond 3 000
respond 4 200 '{"id":"est_01J9Z3Q4XKWD7VB2MF8N6Y","status":"proposed","planned":{"monthlyCostBefore":"742.64","monthlyCostAfter":"1303.28","monthlyChange":"560.64","unpricedResourceCount":1}}'
run_script
check "429, 5xx and no answer are retried and the fourth attempt succeeds" ended success 4
check "Retry-After is honoured, otherwise the wait doubles" slept '7 4 8 '
check "every attempt posts the same body" \
  cmp -s "$STUB_DIR/call-1.body" "$STUB_DIR/call-4.body"

new_case
respond 1 502 '' 'Retry-After: 1'
respond 2 502 '' 'retry-after: 2'
respond 3 500
respond 4 503
run_script
check "after three retries the post gives up without failing the job" ended success 4 'answered 503 after 4 attempts'
check "a lower-case Retry-After is honoured too" slept '1 2 8 '

new_case
respond 1 429 '' 'Retry-After: 86400'
respond 2 201 '{"id":"est_01J9Z3Q4XKWD7VB2MF8N6Y","status":"proposed","planned":{"monthlyCostBefore":"742.64","monthlyCostAfter":"1303.28","monthlyChange":"560.64","unpricedResourceCount":1}}'
run_script
check "a Retry-After beyond the job's patience is capped" slept '120 '

# A curl failure other than no address, no connection, a timeout or a dropped answer is local,
# so a retry would repeat it; the retried ones are retried whatever the code.
for code in 60 3 26; do
  new_case
  respond 1 000 '' '' "$code"
  run_script
  if ended failure 1 && [[ ! -f "$STUB_DIR/sleeps" ]]; then
    pass "curl exit $code fails at once"
  else
    fail "curl exit $code fails at once" "status $status, $(calls) requests"
  fi
done
for code in 5 6 7 35 52 55 56; do
  new_case
  respond 1 000 '' '' "$code"
  run_script
  check "curl exit $code is retried" ended success 2
done

# The API's code, title and isRetryable for each refused status, as its ApiError carries them. A
# 408 is retryable to the API, yet the Action fails on it at once, which this loop pins.
declare -A api_code=([400]=validation_failed [401]=unauthorized [403]=forbidden [404]=not_found
  [408]=request_timeout [409]=conflict [413]=payload_too_large)
declare -A api_title=([400]="Validation Failed" [401]="Authentication Error" [403]="Authentication Error"
  [404]="Resource Not Found" [408]="Request Timeout" [409]="Resource Conflict" [413]="Payload Too Large")
declare -A api_retryable=([400]=false [401]=false [403]=false [404]=false [408]=true [409]=false [413]=false)
for code in 400 401 403 404 408 409 413; do
  new_case
  respond 1 "$code" "$(jq -nc --argjson status "$code" --arg code "${api_code[$code]}" --arg title "${api_title[$code]}" \
    --argjson isRetryable "${api_retryable[$code]}" \
    '{type: "about:blank", title: $title, status: $status, detail: "Detail for \($status)", code: $code,
      isRetryable: $isRetryable}')"
  run_script
  if ended failure 1 "Detail for $code" && [[ ! -f "$STUB_DIR/sleeps" ]]; then
    pass "$code fails at once with the problem's detail"
  else
    fail "$code fails at once with the problem's detail" "status $status, $(calls) requests"
  fi
done

# The API refuses with an ApiError, whose field errors are a list of {field, reason}. Two failures
# of the request's validator carry no detail, so their reasons are the customer's only clue.
new_case
respond 1 400 "$(jq -nc '{type: "about:blank", title: "Validation Failed", status: 400, code: "validation_failed",
  isRetryable: false, traceId: "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
  errors: [{field: "source", reason: "\u0027Source\u0027 must not be empty."},
           {field: "currency", reason: "\u0027Currency\u0027 must not be empty."}]}')"
run_script
if ended failure 1 "Validation Failed: source: 'Source' must not be empty.: currency: 'Currency' must not be empty." \
  && lacks '{"field"' "$STUB_DIR/output"; then
  pass "a 400 prints each refused field and its reason"
else
  fail "a 400 prints each refused field and its reason" "$(head -5 "$STUB_DIR/output")"
fi
# names_the_capability <entry> <case>: a 403 with the entry says which capability to grant.
names_the_capability() {
  new_case
  respond 1 403 "$(jq -nc --argjson entry "$1" '{type: "about:blank", title: "Authentication Error", status: 403,
    detail: "The API token is refused.", code: "forbidden", isRetryable: false,
    traceId: "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01", errors: [$entry]}')"
  run_script
  if ended failure 1 'refused.: capability: submitCostEstimates' && lacks 'missing_capability' "$STUB_DIR/output"; then
    pass "a 403 for a missing capability names the capability to grant, $2"
  else
    fail "a 403 for a missing capability names the capability to grant, $2" "$(head -5 "$STUB_DIR/output")"
  fi
}
names_the_capability '{"field":null,"reason":"A right is missing.","code":"missing_capability","params":{"capability":"submitCostEstimates"}}' \
  "read from params"
names_the_capability '{"field":null,"reason":"submitCostEstimates","code":"missing_capability"}' \
  "read from the reason of an API older than the params"

# In GitHub Actions a line that starts with :: is a workflow command, so a value from the pull
# request or the API holding a line break must stay inside the one ::error:: line.
# one_error <text>: exactly one ::error:: line, holding the text, and no ::warning:: line.
one_error() {
  [[ "$(grep -c '^::error::' "$STUB_DIR/output")" -eq 1 ]] \
    && grep -qF -- "$1" < <(grep '^::error::' "$STUB_DIR/output") \
    && ! grep -q '^::warning::' "$STUB_DIR/output"
}
new_case
export GITHUB_ACTIONS=true
respond 1 400 '{"type":"about:blank","title":"Validation Failed","status":400,"detail":"Detail\n::warning::x","code":"validation_failed","isRetryable":false}'
run_script
check "a problem detail holding a line break stays in one escaped ::error:: line" one_error 'Detail%0A::warning::x'

jq '.projects[0].breakdown.resources[0] |= (.name = "aws_instance.web_app\n::warning::x" | .monthlyCost = "12,50")' \
  "$fixtures/infracost-v0.10-diff.json" >"$work/address-break.json"
jq '.projects[0].metadata.errors = [{"message": "Failed\n::warning::x", "isError": true}]' \
  "$fixtures/infracost-v0.10-diff.json" >"$work/message-break.json"
new_case
export GITHUB_ACTIONS=true COSTNATIVE_INFRACOST_JSON="$work/address-break.json"
run_script
if ended failure 0 && one_error 'aws_instance.web_app%0A::warning::x'; then
  pass "a refused address holding a line break stays in one escaped ::error:: line"
else
  fail "a refused address holding a line break stays in one escaped ::error:: line" "$(head -5 "$STUB_DIR/output")"
fi
new_case
export GITHUB_ACTIONS=true COSTNATIVE_INFRACOST_JSON="$work/message-break.json"
run_script
if ended failure 0 && one_error 'Failed%0A::warning::x'; then
  pass "an Infracost error holding a line break stays in one escaped ::error:: line"
else
  fail "an Infracost error holding a line break stays in one escaped ::error:: line" "$(head -5 "$STUB_DIR/output")"
fi

# --- apply ----------------------------------------------------------------------------------

# new_apply_case: apply mode with Infracost's own pair, a plan made before a deploy and the state
# the deploy left.
new_apply_case() {
  new_case
  unset COSTNATIVE_INFRACOST_JSON
  export COSTNATIVE_MODE=apply
  export COSTNATIVE_TERRAFORM_PLAN_JSON="$fixtures/terraform-apply-plan.json"
  export COSTNATIVE_TERRAFORM_STATE_JSON="$fixtures/terraform-apply-state.json"
  printf '200' >"$STUB_DIR/response-default.status"
  printf '{"id":"est_01J9Z3Q4XKWD7VB2MF8N6Y","status":"applied","appliedDate":"2026-10-26"}' >"$STUB_DIR/response-default.body"
}

new_apply_case
export GITHUB_OUTPUT="$STUB_DIR/github-output"
: >"$GITHUB_OUTPUT"
run_script
check "apply posts once, without looking the estimate up" ended success 1
check "apply posts to /v1/cost-estimates/apply" \
  argv_has 1 --request POST https://api.costnative.com/v1/cost-estimates/apply
same_json "apply posts the reference and the created resources' ids from the state" "$STUB_DIR/call-1.body" '{
  "workspaceId": "wsp_8f3k2m4n5p6q7r8s9t0v1w", "repository": "acme/infra", "pullRequest": 42,
  "resources": [
    {"address": "aws_default_subnet.default",
     "resourceIds": ["subnet-d4d0998b", "arn:aws:ec2:us-east-1:111111111111:subnet/subnet-d4d0998b"]},
    {"address": "aws_instance.ec2",
     "resourceIds": ["i-07c5f80a7588ec957", "arn:aws:ec2:us-east-1:111111111111:instance/i-07c5f80a7588ec957"]},
    {"address": "aws_volume_attachment.storage_attachment", "resourceIds": ["vai-1043230385"]}
  ]
}'
check "the applied estimate's id is a step output" grep -qx 'cost-estimate-id=est_01J9Z3Q4XKWD7VB2MF8N6Y' "$GITHUB_OUTPUT"
check "apply keeps the token off curl's command line" lacks "$token" "$STUB_DIR"/call-*.argv
check "apply sends the token in the config" grep -qxF "header = \"Authorization: Bearer $token\"" "$STUB_DIR/call-1.stdin"

# The apply leaves out an id over 512 characters before the cap of three, as the estimate does, and
# keeps one of exactly 512.
jq --arg long "$id_513" --arg exact "$id_512" \
  '(.values.root_module.resources[] | select(.address == "aws_instance.ec2") | .values)
      |= (.arn = $long | .self_link = "https://www.googleapis.com/compute/v1/projects/acme/zones/us-east1-b/instances/ec2")
  | (.values.root_module.resources[] | select(.address == "aws_default_subnet.default") | .values) |= (.arn = $exact)' \
  "$fixtures/terraform-apply-state.json" >"$work/apply-long-id-state.json"
new_apply_case
export COSTNATIVE_TERRAFORM_STATE_JSON="$work/apply-long-id-state.json"
run_script
check "apply with an id over 512 characters succeeds" ended success 1
same_json "apply leaves out an id over 512 characters" "$STUB_DIR/call-1.body" '{
  "workspaceId": "wsp_8f3k2m4n5p6q7r8s9t0v1w", "repository": "acme/infra", "pullRequest": 42,
  "resources": [
    {"address": "aws_default_subnet.default", "resourceIds": ["subnet-d4d0998b", "'"$id_512"'"]},
    {"address": "aws_instance.ec2",
     "resourceIds": ["//compute.googleapis.com/projects/acme/zones/us-east1-b/instances/ec2", "i-07c5f80a7588ec957",
                     "https://www.googleapis.com/compute/v1/projects/acme/zones/us-east1-b/instances/ec2"]},
    {"address": "aws_volume_attachment.storage_attachment", "resourceIds": ["vai-1043230385"]}
  ]
}'

# Replaces in either order, a module's keyed address, a deposed object and a create the state does
# not hold: the authored plan, two of its addresses moved to resources the Terraform 0.14 state holds.
jq '(.resource_changes[] | select(.address == "aws_instance.web_app" and .deposed == null))
      |= (.address = "module.instances.aws_instance.module_instance_named[\"test.1\"]" | .change.actions = ["create", "delete"])
  | (.resource_changes[] | select(.address == "aws_s3_bucket.data"))
      |= (.address = "module.db.module.db_1.module.db_instance.aws_db_instance.this[0]" | .change.actions = ["delete", "create"])' \
  "$fixtures/terraform-plan.json" >"$work/apply-modules-plan.json"
new_apply_case
export COSTNATIVE_TERRAFORM_PLAN_JSON="$work/apply-modules-plan.json"
export COSTNATIVE_TERRAFORM_STATE_JSON="$fixtures/terraform-state.json"
run_script
check "apply with replaces and modules succeeds" ended success 1
same_json "apply sends replaced resources and module addresses, not deletes, updates or deposed objects" \
  "$STUB_DIR/call-1.body" '{
  "workspaceId": "wsp_8f3k2m4n5p6q7r8s9t0v1w", "repository": "acme/infra", "pullRequest": 42,
  "resources": [
    {"address": "module.instances.aws_instance.module_instance_named[\"test.1\"]",
     "resourceIds": ["i-0aeeec88544779865", "arn:aws:ec2:us-east-1:123123123123:instance/i-0aeeec88544779865"]},
    {"address": "module.db.module.db_1.module.db_instance.aws_db_instance.this[0]",
     "resourceIds": ["demodb", "arn:aws:rds:us-east-1:123123123123:db:demodb"]}
  ]
}'
check "apply names a created resource the state does not hold" grep -q 'aws_lambda_function.hello' "$STUB_DIR/output"
check "apply names only that one" lacks 'aws_db_instance.old' "$STUB_DIR/output"

# A replaced GCP resource carries the global name its new self_link gives, first.
jq '.resource_changes[0].change.actions = ["create", "delete"]' "$fixtures/terraform-gcp-plan.json" >"$work/gcp-replace-plan.json"
new_apply_case
export COSTNATIVE_TERRAFORM_PLAN_JSON="$work/gcp-replace-plan.json"
export COSTNATIVE_TERRAFORM_STATE_JSON="$fixtures/terraform-gcp-state.json"
run_script
same_json "apply sends a replaced GCP resource with its global name first" "$STUB_DIR/call-1.body" '{
  "workspaceId": "wsp_8f3k2m4n5p6q7r8s9t0v1w", "repository": "acme/infra", "pullRequest": 42,
  "resources": [
    {"address": "google_compute_instance.default",
     "resourceIds": ["//compute.googleapis.com/projects/google.com:stschmidt/zones/us-central1-a/instances/test", "test",
                     "https://www.googleapis.com/compute/v1/projects/google.com:stschmidt/zones/us-central1-a/instances/test"]}
  ]
}'

jq '(.. | objects | select(has("self_link")) | .self_link) = "https://sqladmin.googleapis.com/sql/v1beta4/projects/acme/instances/orders"' \
  "$fixtures/terraform-gcp-state.json" >"$work/sql-state.json"
new_apply_case
export COSTNATIVE_TERRAFORM_PLAN_JSON="$work/gcp-replace-plan.json" COSTNATIVE_TERRAFORM_STATE_JSON="$work/sql-state.json"
run_script
check "apply sends a Cloud SQL instance with the name Google knows it by" \
  jq -e '.resources[0].resourceIds[0] == "//cloudsql.googleapis.com/projects/acme/instances/orders"' "$STUB_DIR/call-1.body"

new_apply_case
respond 1 404 '{"type":"about:blank","title":"Resource Not Found","status":404,"detail":"No cost estimate for this reference.","code":"not_found","isRetryable":false}'
run_script
check "apply without an estimate posts once and succeeds" ended success 1 'No cost estimate'

new_apply_case
respond 1 404 '{"type":"about:blank","title":"Resource Not Found","status":404,"detail":"workspace '"'"'wsp_typo'"'"' not found","code":"not_found","isRetryable":false}'
run_script
check "apply names the API's reason for a 404, so a wrong workspace shows" ended success 1 "workspace 'wsp_typo' not found"

new_apply_case
respond 1 503 '' 'Retry-After: 3'
respond 2 409 '{"type":"about:blank","title":"Resource Conflict","status":409,"detail":"The estimate was applied with other ids.","code":"conflict","isRetryable":false}'
run_script
check "apply retries a 5xx and fails at once on a conflict" ended failure 2 'applied with other ids'
check "apply waited as Retry-After asked" slept '3 '

new_apply_case
export COSTNATIVE_TERRAFORM_STATE_JSON="$fixtures/terraform-plan.json"
run_script
check "a plan given as the state is refused before any request" ended failure 0 'of the state'

new_apply_case
export COSTNATIVE_TERRAFORM_PLAN_JSON="$fixtures/terraform-apply-state.json"
run_script
check "a state given as the plan is refused before any request" ended failure 0 'of a saved plan'

new_apply_case
unset COSTNATIVE_TERRAFORM_PLAN_JSON
run_script
check "apply without the plan is refused before any request" ended failure 0 'terraform-plan-json is required'

# new_large_apply_case <count>: apply mode with a plan creating <count> instances and the state
# holding an id for each, the API's limit of 2,000 per apply probed from both sides.
new_large_apply_case() {
  jq -n --argjson n "$1" '{format_version: "1.2", planned_values: {}, resource_changes: [range($n)
    | {address: "aws_instance.i\(.)", mode: "managed", type: "aws_instance", change: {actions: ["create"], before: null}}]}' \
    >"$work/large-plan.json"
  jq -n --argjson n "$1" '{format_version: "1.0", values: {root_module: {resources: [range($n)
    | {address: "aws_instance.i\(.)", mode: "managed", type: "aws_instance", values: {id: "i-\(.)"}}]}}}' \
    >"$work/large-state.json"
  new_apply_case
  export COSTNATIVE_TERRAFORM_PLAN_JSON="$work/large-plan.json"
  export COSTNATIVE_TERRAFORM_STATE_JSON="$work/large-state.json"
}

new_large_apply_case 2001
run_script
check "more created resources than one apply takes are refused before any request" ended failure 0 '2,000'

new_large_apply_case 2000
run_script
check "an apply of exactly 2,000 created resources is posted once" ended success 1
check "the apply of 2,000 posts every one of them" jq -e '.resources | length == 2000' "$STUB_DIR/call-1.body"

# --- an outage of Costnative -----------------------------------------------------------------

# outage_case <submit|apply> <status> [curl exit]: every request ends in that failure.
outage_case() {
  if [[ "$1" == apply ]]; then new_apply_case; else new_case; fi
  export GITHUB_STEP_SUMMARY="$STUB_DIR/summary" GITHUB_OUTPUT="$STUB_DIR/github-output"
  : >"$GITHUB_STEP_SUMMARY"
  : >"$GITHUB_OUTPUT"
  rm "$STUB_DIR/response-default.body"
  printf '%s' "$2" >"$STUB_DIR/response-default.status"
  [[ -z "${3:-}" ]] || printf '%s' "$3" >"$STUB_DIR/response-default.exit"
}
# passed_unreached <line>: after four attempts the run succeeded, warned, wrote the line to the
# summary and set no output.
passed_unreached() {
  ended success 4 "warning: $1" && grep -qF -- "$1" "$GITHUB_STEP_SUMMARY" && [[ ! -s "$GITHUB_OUTPUT" ]]
}
for outage in 429 500 503 000:7 000:28; do
  for mode in submit:'the estimate was not posted' apply:'the apply was not recorded'; do
    said="Costnative could not be reached, so ${mode#*:}"
    code=""
    [[ "$outage" != *:* ]] || code="${outage#*:}"
    outage_case "${mode%%:*}" "${outage%%:*}" "$code"
    run_script
    check "$outage on every attempt of ${mode%%:*} is a warning" passed_unreached "$said"
    outage_case "${mode%%:*}" "${outage%%:*}" "$code"
    export COSTNATIVE_FAIL_ON_OUTAGE=true
    run_script
    check "$outage on every attempt of ${mode%%:*} fails with fail-on-outage" ended failure 4 'after 4 attempts'
  done
done

outage_case submit 503
export COSTNATIVE_FAIL_ABOVE=500 COSTNATIVE_TAG_POLICY=fail COSTNATIVE_TERRAFORM_PLAN_JSON="$fixtures/terraform-plan.json"
run_script
check "an outage says which gates it left open" \
  passed_unreached 'Costnative could not be reached, so the estimate was not posted, fail-above was not applied and the required tags were not checked.'

outage_case submit 503
export GITHUB_ACTIONS=true
run_script
# shellcheck disable=SC2016 # the $ names are the inner bash's arguments
check "in GitHub Actions an outage is a warning annotation, never an error" \
  bash -c '[[ "$2" -eq 0 ]] && grep -q "^::warning::Costnative could not be reached" "$1/output" && ! grep -q "^::error::" "$1/output"' _ "$STUB_DIR" "$status"

for mode in submit apply; do
  outage_case "$mode" 401
  run_script
  check "a refused token still fails $mode" ended failure 1 'answered 401'
  outage_case "$mode" 000 60
  run_script
  check "a certificate curl refuses still fails $mode" ended failure 1 'failed'
done

new_case
export COSTNATIVE_FAIL_ON_OUTAGE=yes
run_script
check "fail-on-outage other than true or false is refused before any request" \
  ended failure 0 'fail-on-outage is true or false, not yes'

# --- a Windows runner -------------------------------------------------------------------------

# A native jq.exe under Git Bash ends each line with CR LF unless it gets --binary. The stub takes that
# option itself, because a jq before 1.8 refuses it on any other system.
windows_bin="$work/windows-bin"
mkdir -p "$windows_bin"
cat >"$windows_bin/jq" <<STUB
#!/usr/bin/env bash
set -o pipefail
if [[ "\${1:-}" == --binary ]]; then shift; exec "$(command -v jq)" "\$@"; fi
"$(command -v jq)" "\$@" | sed 's/\$/\r/'
STUB
chmod +x "$windows_bin/jq"
# run_on_windows: run_script with that jq in front of the real one.
run_on_windows() {
  export RUNNER_OS=Windows
  status=0
  PATH="$windows_bin:$stub_bin:$PATH" bash "$script" >"$STUB_DIR/output" 2>&1 || status=$?
}
no_carriage_return() { ! grep -q $'\r' "$@" && lacks 'syntax error' "$STUB_DIR/output"; }

new_case
export GITHUB_OUTPUT="$STUB_DIR/github-output"
: >"$GITHUB_OUTPUT"
run_on_windows
check "on Windows an estimate is posted" ended success 1 'Posted the cost estimate est_01J9Z3Q4XKWD7VB2MF8N6Y'
check "on Windows the estimate's body, outputs and log hold no carriage return" \
  no_carriage_return "$STUB_DIR/call-1.body" "$GITHUB_OUTPUT" "$STUB_DIR/output"
check "on Windows the planned change is an output" grep -qxF 'monthly-change=560.64' "$GITHUB_OUTPUT"

new_case
export COSTNATIVE_INFRACOST_JSON="$fixtures/infracost-v0.10-unchanged.json"
run_on_windows
check "on Windows no changed resource posts nothing" ended success 0 'nothing to post'

new_apply_case
run_on_windows
check "on Windows an apply is recorded" ended success 1 'Recorded the apply'
check "on Windows the apply's body and log hold no carriage return" no_carriage_return "$STUB_DIR/call-1.body" "$STUB_DIR/output"

new_case
export COSTNATIVE_MODE=plan
run_script
check "an unknown mode is refused before any request" ended failure 0 'submit or apply'

# --- estimate: the summary, the comment and fail-above ------------------------------------------

github_token="ghs_test-github-token-for-the-stub-only"
github=https://api.github.com/repos/acme/infra
marker='<!-- costnative-cost-estimate workspace=wsp_8f3k2m4n5p6q7r8s9t0v1w -->'
receipt='{"id":"est_01J9Z3Q4XKWD7VB2MF8N6Y","status":"proposed","planned":{"monthlyCostBefore":"742.64","monthlyCostAfter":"1303.28","monthlyChange":"560.64","unpricedResourceCount":1}}'
# receipt_with <monthly change>: the receipt with that planned change.
receipt_with() { jq -c --arg change "$1" '.planned.monthlyChange = $change' <<<"$receipt"; }
# comment_page <count> [id body]: a page of count comments people wrote, then, with an id, the
# estimate's comment a bot wrote with that body.
comment_page() {
  jq -cn --argjson count "$1" --arg id "${2:-}" --arg body "${3:-}" '
    [range($count) | {id: (1000 + .), user: {login: "octocat", type: "User"}, body: "Looks fine"}]
    + if $id == "" then [] else [{id: ($id | tonumber), user: {login: "github-actions[bot]", type: "Bot"}, body: $body}] end'
}
# new_comment_case: an estimate run with comment on, a step summary and outputs, and the receipt
# carrying planned totals.
new_comment_case() {
  new_case
  export COSTNATIVE_COMMENT=true COSTNATIVE_GITHUB_TOKEN="$github_token" GITHUB_API_URL=https://api.github.com
  export GITHUB_STEP_SUMMARY="$STUB_DIR/summary" GITHUB_OUTPUT="$STUB_DIR/github-output"
  : >"$GITHUB_STEP_SUMMARY"
  : >"$GITHUB_OUTPUT"
  printf '%s' "$receipt" >"$STUB_DIR/response-default.body"
}
# comment_of <call>: the comment body that call sent.
comment_of() { jq -j .body "$STUB_DIR/call-$1.body"; }
# comments_created: how many calls created a comment.
comments_created() { grep -lx -- "$github/issues/42/comments" "$STUB_DIR"/call-*.argv 2>/dev/null | wc -l; }

expected_comment="$marker
### Costnative cost estimate

| Planned monthly cost | |
|---|---|
| Before | \`742.64 USD\` |
| After | \`1303.28 USD\` |
| Change | \`+560.64 USD\` |
| Resources without a price | \`1\` |

Estimate \`est_01J9Z3Q4XKWD7VB2MF8N6Y\`, commit \`9fceb02d0ae598e95dc970b74767f19372d61af8\`, workspace \`wsp_8f3k2m4n5p6q7r8s9t0v1w\`."

new_comment_case
respond 2 200 '[]'
respond 3 201 '{"id":9001}'
run_script
first_status=$status
respond 5 200 "$(comment_page 2 9001 "$(comment_of 3)")"
respond 6 200 '{"id":9001}'
run_script
created_then_updated() {
  [[ "$first_status" -eq 0 && "$status" -eq 0 && "$(calls)" -eq 6 && "$(comments_created)" -eq 1 ]] \
    && argv_has 2 --request GET "$github/issues/42/comments?per_page=100&page=1" \
    && argv_has 3 --request POST "$github/issues/42/comments" \
    && argv_has 5 --request GET "$github/issues/42/comments?per_page=100&page=1" \
    && argv_has 6 --request PATCH "$github/issues/comments/9001" \
    && [[ "$(comment_of 3)" == "$expected_comment" && "$(comment_of 6)" == "$expected_comment" ]]
}
if created_then_updated; then
  pass "the comment is created once and then updated in place"
else
  fail "the comment is created once and then updated in place" "statuses $first_status $status, $(calls) requests: $(comment_of 3 2>&1 | head -12)"
fi
check "the job summary holds the comment's body on every run" \
  [ "$(cat "$GITHUB_STEP_SUMMARY")" == "$expected_comment"$'\n'"$expected_comment" ]
check "the planned monthly change is a step output" grep -qx 'monthly-change=560.64' "$GITHUB_OUTPUT"

new_comment_case
export COSTNATIVE_FAIL_ABOVE=500
respond 2 200 '[]'
respond 3 201 '{"id":9001}'
run_script
failed_after_commenting() {
  [[ "$status" -eq 4 && "$(calls)" -eq 3 ]] \
    && argv_has 3 --request POST "$github/issues/42/comments" \
    && [[ "$(comment_of 3)" == "$expected_comment" ]] \
    && grep -qF "\`+560.64 USD\`" "$GITHUB_STEP_SUMMARY" \
    && grep -qx 'monthly-change=560.64' "$GITHUB_OUTPUT" \
    && grep -qF 'the planned monthly change, 560.64 USD, is above fail-above, 500 USD' "$STUB_DIR/output"
}
if failed_after_commenting; then
  pass "a planned change above fail-above fails the job after commenting"
else
  fail "a planned change above fail-above fails the job after commenting" "status $status, $(calls) requests: $(tail -3 "$STUB_DIR/output")"
fi

new_comment_case
export COSTNATIVE_INFRACOST_JSON="$work/v0.10-eur.json" COSTNATIVE_FAIL_ABOVE=500
respond 2 200 '[]'
respond 3 201 '{"id":9001}'
run_script
judged_in_eur() {
  [[ "$status" -eq 4 && "$(calls)" -eq 3 ]] \
    && jq -e '.currency == "EUR"' "$STUB_DIR/call-1.body" >/dev/null \
    && [[ "$(comment_of 3)" == "${expected_comment//USD/EUR}" ]] \
    && grep -qF "\`+560.64 EUR\`" "$GITHUB_STEP_SUMMARY" \
    && grep -qF 'the planned monthly change, 560.64 EUR, is above fail-above, 500 EUR' "$STUB_DIR/output"
}
if judged_in_eur; then
  pass "an EUR estimate is posted, commented and judged against fail-above in EUR"
else
  fail "an EUR estimate is posted, commented and judged against fail-above in EUR" "status $status, $(calls) requests: $(tail -3 "$STUB_DIR/output")"
fi

new_comment_case
respond 2 200 "$(jq -c --arg body "$marker"$'\nI copied this from the bot.' \
  '. + [{id: 5, user: {login: "octocat", type: "User"}, body: $body}]' <<<"$(comment_page 1)")"
respond 3 201 '{"id":9001}'
run_script
person_untouched() {
  ended success 3 && argv_has 3 --request POST "$github/issues/42/comments" \
    && lacks /issues/comments/ "$STUB_DIR"/call-*.argv
}
check "a person's comment carrying the marker is never edited; the bot's own is created" person_untouched

new_comment_case
respond 2 200 "$(comment_page 100)"
respond 3 200 "$(comment_page 3 77 "$marker"$'\nOld body')"
respond 4 200 '{"id":77}'
run_script
paged_to_the_second() {
  ended success 4 \
    && argv_has 2 --request GET "$github/issues/42/comments?per_page=100&page=1" \
    && argv_has 3 --request GET "$github/issues/42/comments?per_page=100&page=2" \
    && argv_has 4 --request PATCH "$github/issues/comments/77" \
    && [[ "$(comments_created)" -eq 0 ]]
}
check "comments are listed 100 a page, and the estimate's on the second page is edited" paged_to_the_second

new_comment_case
for page in $(seq 2 21); do respond "$page" 200 "$(comment_page 100)"; done
respond 22 201 '{"id":9001}'
run_script
check "listing stops after 20 pages of comments, then creates one" ended success 22 'first 2000 comments'
check "the last page listed is the twentieth" argv_has 21 --request GET "$github/issues/42/comments?per_page=100&page=20"

new_comment_case
export COSTNATIVE_INFRACOST_JSON="$fixtures/infracost-v0.10-unchanged.json"
respond 1 200 "$(comment_page 1 7 "$marker"$'\nOld body')"
respond 2 200 '{"id":7}'
run_script
check "a push with no priced change edits the stale comment to say so" ended success 2 'nothing to post'
check "a push with no priced change: the edit goes to the bot's comment" argv_has 2 --request PATCH "$github/issues/comments/7"
check "a push with no priced change: the comment says nothing was posted" \
  [ "$(comment_of 2 | sed -n 4p)" == "This push changes no priced resource, so nothing was posted to Costnative, which keeps the estimate posted before." ]
check "a push with no priced change sets no monthly-change output" lacks monthly-change "$GITHUB_OUTPUT"

new_comment_case
export COSTNATIVE_INFRACOST_JSON="$fixtures/infracost-v0.10-unchanged.json"
respond 1 200 '[]'
run_script
check "a push with no priced change creates no comment" ended success 1
check "a push with no priced change still writes the summary" grep -qF 'changes no priced resource' "$GITHUB_STEP_SUMMARY"

new_case
export GITHUB_STEP_SUMMARY="$STUB_DIR/summary"
: >"$GITHUB_STEP_SUMMARY"
printf '%s' "$receipt" >"$STUB_DIR/response-default.body"
run_script
check "without comment, nothing calls GitHub" ended success 1
check "without comment, the summary still shows the planned change, without the marker" \
  [ "$(cat "$GITHUB_STEP_SUMMARY")" == "${expected_comment#"$marker"$'\n'}" ]

# The Change row carries a plus only before a positive change: a decrease keeps its own minus and a
# zero carries no plus.
while read -r change shown reading; do
  new_case
  export GITHUB_STEP_SUMMARY="$STUB_DIR/summary"
  : >"$GITHUB_STEP_SUMMARY"
  receipt_with "$change" >"$STUB_DIR/response-default.body"
  run_script
  name="a planned change of $change is $reading: the Change row reads $shown"
  if ended success 1 && grep -qxF "| Change | \`$shown USD\` |" "$GITHUB_STEP_SUMMARY" && lacks '+-' "$GITHUB_STEP_SUMMARY"; then
    pass "$name"
  else
    fail "$name" "$(grep -F '| Change |' "$GITHUB_STEP_SUMMARY")"
  fi
done <<'CHANGES'
-900.5 -900.5 a decrease, without a plus
0 0 no change, without a plus
0.00 0.00 no change, without a plus
0.5 +0.5 an increase below one, with a plus
560.64 +560.64 an increase, with a plus
CHANGES

new_apply_case
export COSTNATIVE_COMMENT=true COSTNATIVE_FAIL_ABOVE=0
run_script
check "apply mode neither comments nor judges fail-above" ended success 1

# fail-above against the change, as exact decimals: equal passes, above fails with status 4.
# Pairs marked float are equal as doubles, so a floating-point comparison would pass them.
while read -r change limit expected kind; do
  new_case
  export COSTNATIVE_FAIL_ABOVE="$limit"
  respond 1 201 "$(receipt_with "$change")"
  run_script
  name="a planned change of $change against fail-above $limit exits $expected"
  [[ "$kind" != float ]] || name="$name, though floating point would round them equal"
  if [[ "$status" -eq "$expected" && "$(calls)" -eq 1 ]]; then pass "$name"; else fail "$name" "status $status: $(tail -1 "$STUB_DIR/output")"; fi
done <<'PAIRS'
560.64 560.640 0 equal
560.64 560.64 0 equal
1000000000000000.00000001 1000000000000000 4 float
0.3 0.29999999999999999 4 float
100000000000000000000.00000001 100000000000000000000 4 float
500.00000001 0500 4 -
12 9.99999999 4 -
9.5 10 0 -
0.00000001 0 4 -
0 0 0 -
-900.5 0 0 -
-0 0 0 -
PAIRS

for limit in -1 1e3 1,000 abc ' 5' 5. .5 0x10 $'5\n6'; do
  new_case
  export COSTNATIVE_FAIL_ABOVE="$limit"
  run_script
  if ended failure 0 'fail-above must be a non-negative amount' && [[ "$status" -eq 1 ]]; then
    pass "a malformed fail-above $(printf '%q' "$limit") is refused before any request"
  else
    fail "a malformed fail-above $(printf '%q' "$limit") is refused before any request" "status $status, $(calls) requests"
  fi
done

# An answer without the planned totals, or with totals that are not the contract's decimals, fails the
# step: a pass would read as a change below fail-above.
for answer in '{"id":"est_01J9Z3Q4XKWD7VB2MF8N6Y","status":"proposed"}' \
  '{"id":"est_01J9Z3Q4XKWD7VB2MF8N6Y","status":"proposed","planned":null}' \
  "$(receipt_with 1e3)"; do
  for limit in "" 100000; do
    new_comment_case
    off_contract
    [[ -z "$limit" ]] || export COSTNATIVE_FAIL_ABOVE="$limit"
    respond 1 201 "$answer"
    run_script
    name="a receipt without planned totals ($(jq -c .planned <<<"$answer")) fails the step with fail-above '$limit', and comments nothing"
    if ended failure 1 'answered without the planned totals' \
      && lacks monthly-change "$GITHUB_OUTPUT" && grep -qx 'cost-estimate-id=est_01J9Z3Q4XKWD7VB2MF8N6Y' "$GITHUB_OUTPUT"; then
      pass "$name"
    else
      fail "$name" "status $status, $(calls) requests: $(tail -2 "$STUB_DIR/output")"
    fi
  done
done

for ref in v0.1.0 9fceb02d0ae598e95dc970b74767f19372d61af8; do
  new_case
  export COSTNATIVE_ACTION_REF="$ref"
  run_script
  check "a request names the Action and the release $ref" grep -qxF "User-Agent: costnative-cost-estimate-action/$ref" "$STUB_DIR/call-1.argv"
done
new_case
export COSTNATIVE_ACTION_REF=$'main\r\nX-Forged: 1'
run_script
check "a reference that is no tag or commit is left out of the request" grep -qxF 'User-Agent: costnative-cost-estimate-action' "$STUB_DIR/call-1.argv"

new_comment_case
respond 2 403 '{"message":"Resource not accessible by integration","documentation_url":"https://docs.github.com/rest"}'
run_script
check "a GitHub 403 fails at once, naming pull-requests: write and GitHub's reason" \
  ended failure 2 'Resource not accessible by integration): commenting needs the job'"'"'s token to hold the pull-requests: write permission'
check "a GitHub 403 is not retried" [ ! -f "$STUB_DIR/sleeps" ]
check "a GitHub 403 prints neither token" lacks_tokens "$STUB_DIR/output"
check "a GitHub 403 still leaves the summary written" grep -qF "\`+560.64 USD\`" "$GITHUB_STEP_SUMMARY"

new_comment_case
for call in 2 3 4 5; do respond "$call" 502 '{"message":"Server Error"}'; done
run_script
check "a GitHub 5xx is retried, then fails naming the status" ended failure 5 'answered 502 after 4 attempts: Server Error'
check "a GitHub 5xx prints neither token" lacks_tokens "$STUB_DIR/output"

new_comment_case
respond 2 200 '[]'
respond 3 503 '{"message":"Service Unavailable"}'
run_script
check "a comment GitHub fails to create is not sent again, since it may have landed" \
  ended failure 3 "POST $github/issues/42/comments answered 503: Service Unavailable"

# GitHub's field errors are not the API's {field, reason}: each is printed whole, so its message shows.
new_comment_case
respond 2 200 '[]'
respond 3 422 '{"message":"Validation Failed","errors":[{"resource":"IssueComment","code":"unprocessable","field":"data","message":"Body is too long (maximum is 65536 characters)"}],"documentation_url":"https://docs.github.com/rest/issues/comments#create-an-issue-comment","status":"422"}'
run_script
check "a GitHub 422 names GitHub's field error" ended failure 3 \
  'answered 422: Validation Failed: {"resource":"IssueComment","code":"unprocessable","field":"data","message":"Body is too long (maximum is 65536 characters)"}'

# The commit comes from the pull request: Markdown, HTML, a mention and a line break in it stay
# inside one code span, and a long one is cut inside it.
new_comment_case
export COSTNATIVE_COMMIT=$'`@acme/admins` [x](https://evil.example) <img src=x>\n@acme/owners'
respond 2 200 '[]'
respond 3 201 '{"id":9001}'
run_script
check "a value from the pull request lands in one code span, so no Markdown, HTML or mention works" \
  [ "$(comment_of 3 | tail -1)" == "Estimate \`est_01J9Z3Q4XKWD7VB2MF8N6Y\`, commit \`\` \`@acme/admins\` [x](https://evil.example) <img src=x> @acme/owners \`\`, workspace \`wsp_8f3k2m4n5p6q7r8s9t0v1w\`." ]

# The API refuses a commit over 64 characters, so this request is none the contract check at the end may hold.
mv "$STUB_DIR/call-1.body" "$STUB_DIR/refused.body"
new_comment_case
COSTNATIVE_COMMIT="$(printf '@acme/admins %.0s' $(seq 6000))"
export COSTNATIVE_COMMIT
respond 2 200 '[]'
respond 3 201 '{"id":9001}'
run_script
long_value_cut() {
  local last
  last="$(comment_of 3 | tail -1)"
  [[ "$last" == "Estimate \`est_01J9Z3Q4XKWD7VB2MF8N6Y\`, commit \`$(printf '%s' "$COSTNATIVE_COMMIT" | head -c 253)...\`, workspace \`wsp_8f3k2m4n5p6q7r8s9t0v1w\`." ]] \
    && [[ "$(comment_of 3 | wc -c)" -lt 1000 ]]
}
check "a 78,000-character value is cut inside its code span, keeping the comment short" long_value_cut
mv "$STUB_DIR/call-1.body" "$STUB_DIR/refused.body"

# The GitHub token: masked, on curl's stdin only, and only in requests to GitHub; the API token only
# in requests to Costnative.
new_comment_case
export GITHUB_ACTIONS=true
respond 2 200 '[]'
respond 3 201 '{"id":9001}'
run_script
check "the GitHub token is never on curl's command line" lacks "$github_token" "$STUB_DIR"/call-*.argv
check "the GitHub token reaches curl only in its config on stdin, for GitHub alone" \
  grep -qxF "header = \"Authorization: Bearer $github_token\"" "$STUB_DIR/call-2.stdin" "$STUB_DIR/call-3.stdin"
check "the GitHub token never goes to Costnative" lacks "$github_token" "$STUB_DIR/call-1.stdin"
check "the API token never goes to GitHub" lacks "$token" "$STUB_DIR/call-2.stdin" "$STUB_DIR/call-3.stdin"
check "in GitHub Actions the GitHub token is masked and appears nowhere else" \
  [ "$(grep -cF -- "$github_token" "$STUB_DIR/output")" -eq 1 -a "$(sed -n 2p "$STUB_DIR/output")" == "::add-mask::$github_token" ]
check "neither token reaches the summary or the outputs" lacks_tokens "$GITHUB_STEP_SUMMARY" "$GITHUB_OUTPUT"

# refused_to_comment <name> <text> <variable=value>...: with comment on, the run stops before any
# request.
refused_to_comment() {
  local name="$1" text="$2"
  shift 2
  new_comment_case
  declare -gx "$@"
  run_script
  if ended failure 0 "$text" && lacks "$github_token" "$STUB_DIR/output"; then pass "$name"; else fail "$name" "status $status, $(calls) requests: $(head -2 "$STUB_DIR/output")"; fi
}
refused_to_comment "comment other than true or false is refused before any request" 'true or false' COSTNATIVE_COMMENT=yes
refused_to_comment "comment without a GitHub token is refused before any request" 'github-token is required' COSTNATIVE_GITHUB_TOKEN=
refused_to_comment "a GitHub token holding a line break is refused before any request" 'holds a control character' \
  COSTNATIVE_GITHUB_TOKEN="$github_token"$'\nurl = "https://attacker.test"'
refused_to_comment "comment without GITHUB_API_URL is refused before any request" 'GITHUB_API_URL' GITHUB_API_URL=
refused_to_comment "a GITHUB_API_URL that is not https is refused before any request" 'GITHUB_API_URL' GITHUB_API_URL=http://api.github.com
refused_to_comment "a repository that is not owner/name is refused before any request" 'owner/name' COSTNATIVE_REPOSITORY=acme/infra/../x
refused_to_comment "a workspace id that would end the marker is refused before any request" 'workspace id' COSTNATIVE_WORKSPACE_ID='wsp_x -->'

# --- estimate: the open savings findings on the changed resources --------------------------------

# savings_finding <number> <title> <resource> <estimated monthly saving> [currency]: one savings finding as the API lists it.
savings_finding() {
  jq -cn --arg id "$(printf 'sav_%022d' "$1")" --arg title "$2" --arg resource "$3" --arg saving "$4" --arg currency "${5:-USD}" '
    ({ownerSegmentId, ownerSegmentName, declineReason, verifiedMonthlySaving, type, resourceId, accountId, region, filterQuery, lastSeenAt,
      lastMeasurement, acceptedAt, implementedAt, implementedDate,
      verifiedAt, declinedAt, updatedAt} | map_values(null)) +
    {id: $id, workspaceId: "wsp_8f3k2m4n5p6q7r8s9t0v1w", title: $title, evidence: "Average CPU 3% over 14 days", savingsDeclineRuleId: null, recommendationType: "Rightsize/Ec2Instance", estimatedMonthlySaving: $saving, currency: $currency,
     estimateBasis: "effective", ownerName: "platform", confidence: "high", risk: "low", effort: "low", status: "open",
     source: "awsCostOptimizationHub", type: "rightsizing", resourceId: $resource, accountId: "111111111111", region: "us-east-1",
     createdAt: "2026-12-01T08:00:00Z"}'
}
# savings_findings_page [savings finding]...: the API's answer listing them.
savings_findings_page() { printf '%s\n' "$@" | jq -cs '{links: {self: "https://api.costnative.com/v1/savings-findings", first: null, prev: null, next: null, last: null}, data: .}'; }
savings_findings_url='https://api.costnative.com/v1/savings-findings?workspaceId=wsp_8f3k2m4n5p6q7r8s9t0v1w&costEstimateId=est_01J9Z3Q4XKWD7VB2MF8N6Y&stages=toReview&sort=largestSaving&limit=11'
# new_savings_findings_case: a comment run with savings findings on and a plan, whose estimate has four priced
# changes, three with ids. Call 1 posts it, call 2 reads the savings findings, calls 3 and 4 comment.
new_savings_findings_case() {
  new_comment_case
  export COSTNATIVE_SAVINGS_FINDINGS=true COSTNATIVE_INFRACOST_JSON="$fixtures/infracost-v2-diff-usage.json"
  export COSTNATIVE_TERRAFORM_PLAN_JSON="$fixtures/terraform-plan.json"
  respond 3 200 '[]'
  respond 4 201 '{"id":9001}'
}
planned_part="${expected_comment%%$'\n\n'Estimate*}"
footer_part="Estimate${expected_comment#*$'\n\n'Estimate}"
savings_findings_heading='### [Open savings findings on the changed resources](https://app.costnative.com/savings?ws=wsp_8f3k2m4n5p6q7r8s9t0v1w)'
checked_line='Checked 3 of 4 priced changes against open savings findings.'
# comment_with <savings findings part>: the expected comment with that part under the planned change.
comment_with() { printf '%s\n\n%s\n\n%s' "$planned_part" "$1" "$footer_part"; }
# comment_shows <call> <text>: a line of the comment that call sent holds the text.
comment_shows() { grep -qF -- "$2" <<<"$(comment_of "$1")"; }
# reads_savings_findings: how many calls asked for savings findings.
reads_savings_findings() { grep -lF -- /v1/savings-findings "$STUB_DIR"/call-*.argv 2>/dev/null | wc -l; }

new_savings_findings_case
respond 2 200 "$(savings_findings_page \
  "$(savings_finding 1 'Resize to t4g.medium' i-0d1e2f3a4b5c6d7e8 41.5)" \
  "$(savings_finding 2 'Move to Intelligent-Tiering' arn:aws:s3:::acme-data 7.25)")"
run_script
listed_under_the_change() {
  ended success 4 && [[ "$(comment_of 4)" == "$(comment_with "$savings_findings_heading

- \`Resize to t4g.medium\` on \`i-0d1e2f3a4b5c6d7e8\`: estimated monthly saving \`41.5 USD\`
- \`Move to Intelligent-Tiering\` on \`arn:aws:s3:::acme-data\`: estimated monthly saving \`7.25 USD\`")" ]]
}
if listed_under_the_change; then
  pass "savings findings on the estimate's resources are listed under the planned change"
else
  fail "savings findings on the estimate's resources are listed under the planned change" \
    "status $status, $(calls) requests, $(reads_savings_findings) for savings findings: $(tail -2 "$STUB_DIR/output")"
fi

check "the savings findings are asked for once, after the estimate, with exactly the documented query" \
  argv_has 2 --request GET "$savings_findings_url"
check "the savings findings request carries no body" [ ! -f "$STUB_DIR/call-2.body" ]
check "the summary holds the comment and then how much was checked; the comment does not say it" \
  [ "$(cat "$GITHUB_STEP_SUMMARY")" == "$(comment_of 4)"$'\n\n'"$checked_line" ]

# Without the input, or with it off, the run is the one it was before the input existed: the same
# requests in the same order, the same comment and the same summary.
for savings_findings in "" false; do
  new_savings_findings_case
  if [[ -n "$savings_findings" ]]; then export COSTNATIVE_SAVINGS_FINDINGS="$savings_findings"; else unset COSTNATIVE_SAVINGS_FINDINGS; fi
  respond 2 200 '[]'
  respond 3 201 '{"id":9001}'
  run_script
  unchanged_run() {
    ended success 3 \
      && argv_has 1 --request POST https://api.costnative.com/v1/cost-estimates \
      && argv_has 2 --request GET "$github/issues/42/comments?per_page=100&page=1" \
      && argv_has 3 --request POST "$github/issues/42/comments" \
      && [[ "$(comment_of 3)" == "$expected_comment" && "$(cat "$GITHUB_STEP_SUMMARY")" == "$expected_comment" ]] \
      && lacks "savings finding" "$STUB_DIR/output"
  }
  check "with savings findings ${savings_findings:-unset}, the requests, the comment and the summary are as before" unchanged_run
done

for count in 10 11; do
  new_savings_findings_case
  many=()
  for number in $(seq "$count"); do many+=("$(savings_finding "$number" "Savings finding $number" "i-$number" "$((100 - number))")"); done
  respond 2 200 "$(savings_findings_page "${many[@]}")"
  run_script
  ten_listed() {
    local after="$footer_part"
    [[ "$count" -eq 10 ]] || after='More savings findings on these resources are in **Savings**.'
    ended success 4 && [[ "$(comment_of 4 | grep -c '^- ')" -eq 10 ]] \
      && [[ "$(comment_of 4 | grep -A2 -F "\`Savings finding 10\`" | tail -1)" == "$after" ]]
  }
  check "of $count savings findings, ten are listed$([[ "$count" -eq 10 ]] || echo ' and a line says more are in Savings')" ten_listed
done

new_savings_findings_case
respond 2 200 "$(savings_findings_page)"
run_script
no_heading() {
  ended success 4 && [[ "$(comment_of 4)" == "$expected_comment" && "$(tail -1 "$GITHUB_STEP_SUMMARY")" == "$checked_line" ]]
}
check "without a savings finding there is no heading, and the summary still says how much was checked" no_heading

new_savings_findings_case
respond 2 200 "$(savings_findings_page \
  "$(savings_finding 1 $'`@acme/admins` [x](https://evil.example) <img src=x>\n### @acme/owners' $'i-1`\n@acme/owners <b>' 5)")"
run_script
check "a savings finding's Markdown, HTML, mention and line break stay inside its code spans" \
  [ "$(comment_of 4 | grep '^- ')" == "- \`\` \`@acme/admins\` [x](https://evil.example) <img src=x> ### @acme/owners \`\` on \`\`i-1\` @acme/owners <b>\`\`: estimated monthly saving \`5 USD\`" ]
check "no line of the comment starts with a savings finding's text" [ "$(comment_of 4 | grep -c '^###')" -eq 2 ]

new_savings_findings_case
respond 2 200 "$(savings_findings_page "$(savings_finding 1 'Delete the idle volume' vol-1 12.5 EUR)" "$(savings_finding 2 'Resize the VM' vm-1 9 CHF)")"
run_script
own_currencies() {
  ended success 4 && [[ "$(comment_of 4 | grep '^- ' | sed 's/.*saving //')" == "\`12.5 EUR\`"$'\n'"\`9 CHF\`" ]] \
    && comment_shows 4 "\`+560.64 USD\`"
}
check "each saving is in its savings finding's own currency, beside a change in the estimate's" own_currencies

new_savings_findings_case
respond 2 200 "$(savings_findings_page "$(savings_finding 1 'A savings finding with no resource' '' 3 | jq -c '.resourceId = null')")"
run_script
check "a savings finding without a resource is listed by its title" \
  [ "$(comment_of 4 | grep '^- ')" == "- \`A savings finding with no resource\`: estimated monthly saving \`3 USD\`" ]

# left_out <requests> <warning>: the run succeeded, warned, commented without savings findings and said in
# the summary that nothing was checked.
left_out() {
  ended success "$1" "$2" \
    && [[ "$(comment_of "$1")" == "$expected_comment" ]] \
    && [[ "$(tail -1 "$GITHUB_STEP_SUMMARY")" == 'Checked 0 of 4 priced changes against open savings findings: they could not be read.' ]] \
    && lacks '::error::' "$STUB_DIR/output" && lacks 'error: ' "$STUB_DIR/output"
}
missing_right='{"type":"about:blank","title":"Forbidden","status":403,"detail":"The API token lacks a capability.","code":"forbidden","isRetryable":false,"errors":[{"field":null,"reason":"viewSavingsFindings","code":"missing_capability"}]}'
new_savings_findings_case
respond 2 403 "$missing_right"
run_script
check "a 403 on the savings findings warns naming View savings, and the comment is written without them" \
  left_out 4 'warning: the open savings findings are left out: the API token needs the View savings capability'
# shellcheck disable=SC2016 # the $ names are the inner bash's arguments
check "a 403 on the savings findings gives the API's reason and is not retried" \
  bash -c 'grep -qF "capability: viewSavingsFindings" "$1/output" && [[ ! -f "$1/sleeps" ]]' _ "$STUB_DIR"

new_savings_findings_case
export GITHUB_ACTIONS=true
respond 2 403 "$missing_right"
run_script
# shellcheck disable=SC2016 # the $ names are the inner bash's arguments
check "in GitHub Actions a 403 on the savings findings is a warning annotation, never an error" \
  bash -c '[[ "$2" -eq 0 ]] && grep -q "^::warning::the open savings findings are left out" "$1/output" && ! grep -q "^::error::" "$1/output"' _ "$STUB_DIR" "$status"

unavailable='{"type":"about:blank","title":"Service Unavailable","status":503,"code":"service_unavailable","isRetryable":true}'
new_savings_findings_case
for call in 2 3 4 5; do respond "$call" 503 "$unavailable"; done
respond 6 200 '[]'
respond 7 201 '{"id":9001}'
run_script
check "a 5xx on the savings findings is retried, then a warning, and the comment is written without them" \
  left_out 7 'answered 503 after 4 attempts: Service Unavailable'
check "a 5xx on the savings findings waits between its attempts" slept '2 4 8 '

new_savings_findings_case
respond 2 503 "$unavailable"
respond 3 200 "$(savings_findings_page "$(savings_finding 1 'Resize to t4g.medium' i-0d1e2f3a4b5c6d7e8 41.5)")"
respond 4 200 '[]'
respond 5 201 '{"id":9001}'
run_script
listed_after_a_retry() { ended success 5 && comment_shows 5 "\`Resize to t4g.medium\`"; }
check "savings findings that answer on a retry are listed" listed_after_a_retry

new_savings_findings_case
for call in 2 3 4 5; do respond "$call" 000; done
respond 6 200 '[]'
respond 7 201 '{"id":9001}'
run_script
check "savings findings that never answer are a warning after the retries" left_out 7 'failed after 4 attempts'

new_savings_findings_case
respond 2 400 '{"type":"about:blank","title":"Bad Request","status":400,"code":"validation_failed","isRetryable":false}'
run_script
check "any other refusal of the savings findings is a warning, not retried" left_out 4 'answered 400: Bad Request'

# An answer that is not the contract's list is never shown in part.
for answer in 'not json' '{"data":null}' '[]' '{"links":{"self":"x"},"data":[{"title":"No amount"}]}' \
  "$(savings_findings_page "$(savings_finding 1 Resize i-1 1e3)")" \
  "$(savings_findings_page "$(savings_finding 1 Resize i-1 5 | jq -c '.resourceId = {"id": "i-1"}')")"; do
  new_savings_findings_case
  off_contract
  respond 2 200 "$answer"
  run_script
  check "savings findings answered as $(head -c 60 <<<"$answer") are a warning" left_out 4 'answered no list of savings findings'
done

new_savings_findings_case
off_contract
export COSTNATIVE_FAIL_ABOVE=500
respond 2 403 "$missing_right"
run_script
check "fail-above still judges the change when the savings findings are left out" [ "$status" -eq 4 -a "$(calls)" -eq 4 ]

new_savings_findings_case
off_contract
respond 1 201 "$(jq -c 'del(.id)' <<<"$receipt")"
respond 2 200 '[]'
respond 3 201 '{"id":9001}'
run_script
no_id_no_request() { ended success 3 "Costnative answered without the estimate's id" && [[ "$(reads_savings_findings)" -eq 0 ]]; }
check "a receipt without an id is a warning and asks for no savings findings" no_id_no_request

new_savings_findings_case
unset COSTNATIVE_COMMENT COSTNATIVE_GITHUB_TOKEN GITHUB_API_URL
respond 2 200 "$(savings_findings_page "$(savings_finding 1 'Resize to t4g.medium' i-0d1e2f3a4b5c6d7e8 41.5)")"
run_script
summary_only() {
  ended success 2 && argv_has 2 --request GET "$savings_findings_url" && lacks api.github.com "$STUB_DIR"/call-*.argv \
    && grep -qxF -- "$savings_findings_heading" "$GITHUB_STEP_SUMMARY" && grep -qF "\`Resize to t4g.medium\`" "$GITHUB_STEP_SUMMARY" \
    && [[ "$(tail -1 "$GITHUB_STEP_SUMMARY")" == "$checked_line" ]]
}
check "savings findings without comment go to the summary alone" summary_only

new_savings_findings_case
unset COSTNATIVE_TERRAFORM_PLAN_JSON
respond 2 200 "$(savings_findings_page)"
run_script
warned_without_plan() {
  ended success 4 'warning: savings-findings needs terraform-plan-json' \
    && [[ "$(tail -1 "$GITHUB_STEP_SUMMARY")" == 'Checked 0 of 4 priced changes against open savings findings.' ]]
}
check "savings findings without the Terraform plan warns that nothing can match" warned_without_plan

new_savings_findings_case
export COSTNATIVE_BASE_URL=https://api.costnative.com/
respond 2 200 "$(savings_findings_page "$(savings_finding 1 Resize i-1 5)")"
run_script
check "the default API address with a trailing slash still links the heading" [ "$(comment_of 4 | grep '^### \[')" == "$savings_findings_heading" ]

new_savings_findings_case
export COSTNATIVE_BASE_URL=https://api.costnative.test
respond 2 200 "$(savings_findings_page "$(savings_finding 1 Resize i-1 5)")"
run_script
unlinked_heading() {
  ended success 4 && [[ "$(comment_of 4 | grep '^### .*savings findings')" == '### Open savings findings on the changed resources' ]] \
    && lacks app.costnative.com "$STUB_DIR/call-4.body" "$GITHUB_STEP_SUMMARY"
}
check "with another API address the heading links nowhere" unlinked_heading

new_savings_findings_case
export COSTNATIVE_INFRACOST_JSON="$fixtures/infracost-v0.10-unchanged.json"
respond 1 200 "$(comment_page 0 7 "$marker"$'\nOld body')"
respond 2 200 '{"id":7}'
run_script
nothing_priced() {
  ended success 2 && [[ "$(reads_savings_findings)" -eq 0 && "$(tail -1 "$GITHUB_STEP_SUMMARY")" == 'Checked 0 of 0 priced changes against open savings findings.' ]] \
    && lacks "savings finding" "$STUB_DIR/call-2.body"
}
check "a push with no priced change asks for no savings findings" nothing_priced

new_apply_case
export COSTNATIVE_SAVINGS_FINDINGS=true
run_script
apply_reads_nothing() { ended success 1 && [[ "$(reads_savings_findings)" -eq 0 ]] && lacks "savings finding" "$STUB_DIR/output"; }
check "apply mode asks for no savings findings" apply_reads_nothing

# The savings findings' query is why the workspace id is judged, so a run without them sends it as it is. The
# API gives no such id, so these two bodies are taken out of what the contract checks below read.
new_apply_case
export COSTNATIVE_SAVINGS_FINDINGS=true COSTNATIVE_WORKSPACE_ID=wsp.x
run_script
check "apply mode does not judge the workspace id for savings findings" ended success 1
rm -f "$STUB_DIR/call-1.body"

new_case
export COSTNATIVE_WORKSPACE_ID=wsp.x
run_script
check "without savings findings the workspace id is not judged for them" ended success 1
rm -f "$STUB_DIR/call-1.body"

new_case
export COSTNATIVE_SAVINGS_FINDINGS=yes
run_script
check "savings-findings other than true or false is refused before any request" ended failure 0 'savings-findings is true or false, not yes'

new_case
export COSTNATIVE_SAVINGS_FINDINGS=true COSTNATIVE_WORKSPACE_ID='wsp_x&stages=closed'
run_script
check "a workspace id that would change the savings findings query is refused before any request" ended failure 0 'workspace id'

new_savings_findings_case
export GITHUB_ACTIONS=true
respond 2 200 "$(savings_findings_page "$(savings_finding 1 Resize i-1 5)")"
run_script
check "the token is never on the command line of the savings findings request" lacks "$token" "$STUB_DIR/call-2.argv"
# shellcheck disable=SC2016 # the $ names are the inner bash's arguments
check "the savings findings request sends the API token on stdin, and not GitHub's" \
  bash -c 'grep -qxF "header = \"Authorization: Bearer $2\"" "$1" && ! grep -qF "$3" "$1"' _ "$STUB_DIR/call-2.stdin" "$token" "$github_token"
check "neither token reaches the summary or the comment that lists savings findings" \
  lacks_tokens "$GITHUB_STEP_SUMMARY" "$STUB_DIR/call-4.body"

# --- estimate: the tag policy on the new resources ----------------------------------------------

# rule <keys> [provider] [account ids]: one rule of a policy, keys and ids separated by commas.
rule() {
  jq -cn --arg keys "$1" --arg provider "${2:-}" --arg ids "${3:-}" '
    {provider: (if $provider == "" then null else $provider end),
     accountIds: (if $ids == "" then null else $ids | split(",") end), requiredTagKeys: ($keys | split(",")),
     allowedTagValues: []}'
}
# policy [rule]...: the API's answer holding them.
policy() {
  { [[ $# -eq 0 ]] || printf '%s\n' "$@"; } | jq -cs '{rules: ., costReportId: null, updatedAt: (if . == [] then null else "2026-12-01T08:00:00Z" end)}'
}
aws_plan="$fixtures/tag-policy-aws-plan.json"
gcp_plan="$fixtures/tag-policy-gcp-plan.json"
azure_plan="$fixtures/tag-policy-azure-plan.json"
bare_plan="$fixtures/terraform-apply-plan.json"
# judges <name> <plan> <policy> <jq condition> [account ids] [priced addresses]: tag-policy.jq's
# answer meets the condition. Without a list of its own, every address of the plan has a price.
judges() {
  local priced="${6:-}"
  [[ -n "$priced" ]] || priced="$(jq -c '[.resource_changes[].address]' "$2")"
  if ! jq -f "$tag_program" --slurpfile policy <(printf '%s' "$3") --slurpfile priced <(printf '%s' "$priced") \
    --argjson accountIds "${5:-[]}" "$2" >"$work/tags.json" 2>"$work/err"; then
    fail "$1" "$(cat "$work/err")"
  elif jq -e "$4" "$work/tags.json" >/dev/null; then
    pass "$1"
  else
    fail "$1" "$(jq -c . "$work/tags.json")"
  fi
}
# edited <plan> <jq edit>: a copy of the plan with that edit, by its path.
edited() {
  local copy
  copy="$(mktemp "$work/plan.XXXXXX")"
  jq "$2" "$1" >"$copy"
  printf '%s' "$copy"
}
# one_new <tags of after> [after_unknown] [actions] [type] [provider]: a plan with one resource.
one_new() {
  local file
  file="$(mktemp "$work/plan.XXXXXX")"
  jq -n --argjson after "$1" --argjson unknown "${2:-"{}"}" --argjson actions "${3:-[\"create\"]}" \
    --arg type "${4:-aws_db_instance}" --arg provider "${5:-aws}" '
    {format_version: "1.2", configuration: {provider_config: {($provider): {name: $provider}}},
     resource_changes: [{address: "\($type).orders", mode: "managed", type: $type, name: "orders",
       provider_name: "registry.terraform.io/hashicorp/\($provider)",
       change: {actions: $actions, after: $after, after_unknown: $unknown}}]}' >"$file"
  printf '%s' "$file"
}
team="$(policy "$(rule team)")"
missed='(.misses | map([.address, .key]))'
nothing='.misses == [] and .withoutCost == 0 and .unknown == 0'

judges "a new AWS resource without any tag misses the key, though its tags_all is known only after the apply" \
  "$bare_plan" "$team" "$missed == [[\"aws_instance.ec2\", \"team\"]] and .withoutCost == 1 and .unknown == 0" '[]' '["aws_instance.ec2"]'
with_defaults="$(edited "$bare_plan" '.configuration.provider_config.aws.expressions.default_tags = [{tags: {references: ["var.tags"]}}]')"
judges "the same resource is open while the provider sets default tags" \
  "$with_defaults" "$team" '.misses == [] and .unknown == 2 and .checked == 0'
judges "the same resource is open where the plan holds no configuration" \
  "$(edited "$bare_plan" 'del(.configuration)')" "$team" '.misses == [] and .unknown == 2'
judges "default tags alone carry the key, and a tags attribute known only after the apply leaves its resource open" \
  "$aws_plan" "$team" '.misses == [] and .created == 6 and .checked == 5 and .unknown == 1'
judges "a for_each module's resources are named by address; a tag of the resource itself counts; an auto scaling group is not checked" \
  "$aws_plan" "$(policy "$(rule environment)")" \
  "$missed == [[\"aws_ebs_volume.defaults\", \"environment\"], [\"module.disks[\\\"eu-central-1a\\\"].aws_ebs_volume.this\", \"environment\"], [\"module.disks[\\\"eu-central-1b\\\"].aws_ebs_volume.this\", \"environment\"]]"
judges "a key only the resource's tags carry is there while tags_all is open" \
  "$(one_new '{"tags": {"team": "web"}}' '{"tags_all": true}')" "$team" "$nothing"
judges "a key the resource's tags carry empty is missing while tags_all is open" \
  "$(one_new '{"tags": {"team": ""}}' '{"tags_all": true}')" "$team" '(.misses | length) == 1'
judges "a key is case-sensitive" "$(one_new '{"tags_all": {"Team": "web"}}')" "$team" '(.misses | length) == 1'
judges "an empty value is no value" "$(one_new '{"tags_all": {"team": ""}}')" "$team" '(.misses | length) == 1'
judges "a null value is no value" "$(one_new '{"tags_all": {"team": null}}')" "$team" '(.misses | length) == 1'
judges "a value known only after the apply is open, and another key of the map is still judged" \
  "$(one_new '{"tags_all": {}}' '{"tags_all": {"team": true}}')" "$(policy "$(rule team,environment)")" \
  "$missed == [[\"aws_db_instance.orders\", \"environment\"]] and .unknown == 1 and .checked == 0"
judges "a type without tags is not counted" "$(one_new '{"name": "orders"}')" "$team" '.created == 0'
judges "a replacement is checked" "$(one_new '{"tags_all": {}}' '{}' '["delete", "create"]')" "$team" '(.misses | length) == 1'
judges "an update is not checked" "$(one_new '{"tags_all": {}}' '{}' '["update"]')" "$team" '.created == 0'
judges "a delete is not checked" "$(one_new null '{}' '["delete"]')" "$team" '.created == 0'
judges "a provider the policy knows no cloud for is not counted" \
  "$(one_new '{"tags": {}}' '{}' '["create"]' datadog_monitor datadog)" "$team" '.created == 0'

judges "Google resources without the key are named, a network tag of that name does not count, and labels are read per type" \
  "$gcp_plan" "$team" "$missed == [[\"google_compute_disk.unlabelled\", \"team\"], [\"google_compute_instance.tagged\", \"team\"], [\"google_container_cluster.none\", \"team\"], [\"google_sql_database_instance.unlabelled\", \"team\"]] and .google and .checked == 7"
judges "a Cloud SQL instance whose code sets user_labels to a value not known yet is open" \
  "$(edited "$gcp_plan" '(.configuration.root_module.resources[] | select(.address == "google_sql_database_instance.unlabelled") | .expressions.settings[0].user_labels) = {references: ["var.labels"]}')" \
  "$team" '.unknown == 1 and all(.misses[]; .address != "google_sql_database_instance.unlabelled")'
judges "a Cloud SQL instance in a module is read from that module's code" \
  "$(edited "$gcp_plan" '(.resource_changes[] | select(.address == "google_sql_database_instance.unlabelled")) |= (.module_address = "module.db[\"a.b\"]" | .address = .module_address + "." + .address)
    | .configuration.root_module |= {module_calls: {db: {module: .}}}')" \
  "$team" 'any(.misses[]; .address == "module.db[\"a.b\"].google_sql_database_instance.unlabelled") and .unknown == 0'
judges "a Google provider older than effective_labels is read by its labels" \
  "$(one_new '{"labels": {"team": "web"}}' '{}' '["create"]' google_compute_disk google-beta)" "$team" "$nothing and .checked == 1"
judges "a GKE cluster whose labels are known only after the apply is open" \
  "$(one_new '{"name": "main"}' '{"resource_labels": true, "effective_labels": true}' '["create"]' google_container_cluster google)" "$team" \
  '.misses == [] and .unknown == 1'
judges "a GKE cluster's own labels carry the key while effective_labels is open" \
  "$(one_new '{"resource_labels": {"team": "web"}}' '{"effective_labels": true}' '["create"]' google_container_cluster google)" "$team" \
  "$nothing and .checked == 1"
judges "a GKE cluster of a provider older than effective_labels is read by its resource_labels" \
  "$(one_new '{"resource_labels": {"team": "web"}}' '{}' '["create"]' google_container_cluster google)" "$team" "$nothing and .checked == 1"
google_open="$(one_new '{"labels": {}}' '{"effective_labels": true}' '["create"]' google_compute_disk google)"
judges "a Google resource without the label misses it while effective_labels is open" \
  "$(edited "$google_open" '.configuration = {}')" "$team" '(.misses | length) == 1'
judges "the same Google resource is open while the provider sets default labels" \
  "$(edited "$google_open" '.configuration = {provider_config: {google: {name: "google", expressions: {default_labels: {references: ["var.labels"]}}}}}')" \
  "$team" '.misses == [] and .unknown == 1'
judges "an Azure resource whose tags are null misses the key, a tagged one does not, and one without tags is not counted" \
  "$azure_plan" "$team" "$missed == [[\"azurerm_managed_disk.untagged\", \"team\"]] and .created == 2 and (.google | not)"

judges "a rule for another provider does not apply" "$azure_plan" "$(policy "$(rule team aws)")" "$nothing and .judged == 0"
judges "rules add up" "$azure_plan" "$(policy "$(rule team)" "$(rule environment azure)")" \
  "$missed == [[\"azurerm_managed_disk.tagged\", \"environment\"], [\"azurerm_managed_disk.untagged\", \"environment\"], [\"azurerm_managed_disk.untagged\", \"team\"]]"
judges "a rule that names accounts is skipped and counted without an account id" \
  "$azure_plan" "$(policy "$(rule team azure '0AB1-C')")" "$nothing and .skippedRules == 1 and .judged == 0"
judges "a skipped rule leaves the others in force" \
  "$azure_plan" "$(policy "$(rule environment azure '0AB1-C')" "$(rule team)")" '(.misses | length) == 1 and .skippedRules == 1'
judges "a rule that names the account applies, whatever the case of its id" \
  "$azure_plan" "$(policy "$(rule team azure ' 0AB1-C ')")" '(.misses | length) == 1 and .skippedRules == 0' '["111111111111", "0ab1-c"]'
judges "a rule that names another account does not apply, and is not counted as skipped" \
  "$azure_plan" "$(policy "$(rule team azure '0AB1-C')")" "$nothing and .judged == 0 and .skippedRules == 0" '["111111111111"]'
judges "keys only a bill carries are left out and counted" \
  "$azure_plan" "$(policy "$(rule team,aws:payerAccountId,iamPrincipal/team)")" '(.misses | length) == 1 and .uncheckedKeys == 2'
judges "a policy of such keys alone judges nothing" \
  "$azure_plan" "$(policy "$(rule aws:payerAccountId)")" "$nothing and .judged == 0 and .uncheckedKeys == 1"
judges "a resource the estimate has no line for is counted, not named" \
  "$gcp_plan" "$team" "$missed == [[\"google_compute_disk.unlabelled\", \"team\"]] and .withoutCost == 3" '[]' '["google_compute_disk.unlabelled"]'
judges "an empty policy misses nothing" "$azure_plan" "$(policy)" "$nothing and .rules == 0"
# shellcheck disable=SC2016 # the $ names are jq's
judges "500 new resources are judged" \
  "$(edited "$azure_plan" '.resource_changes |= [.[1] as $one | range(500) as $n | $one | .address = "azurerm_managed_disk.untagged[\($n)]"]')" \
  "$team" '(.misses | length) == 500'

policy_url=https://api.costnative.com/v1/workspaces/wsp_8f3k2m4n5p6q7r8s9t0v1w/tag-policy
# estimate_of <address>...: Infracost v2's diff adding those resources, by its path.
estimate_of() {
  local file
  file="$(mktemp "$work/infracost.XXXXXX")"
  printf '%s\n' "$@" | jq -Rs '{currency: "USD", past_total_monthly_cost: "0", total_monthly_cost: "560.64", diff_total_monthly_cost: "560.64",
    projects: [{project_name: "main", op: "changed", resources: (split("\n") | map(select(. != "")
      | {name: ., type: "aws_instance", op: "added", past_monthly_cost: "0", monthly_cost: "10"}))}]}' >"$file"
  printf '%s' "$file"
}
# new_tags_case <warn|fail> [policy]: a comment run whose plan creates aws_instance.ec2 without a tag.
# Call 1 posts the estimate, call 2 reads the policy, calls 3 and 4 comment.
new_tags_case() {
  new_comment_case
  COSTNATIVE_INFRACOST_JSON="$(estimate_of aws_instance.ec2)"
  export COSTNATIVE_INFRACOST_JSON COSTNATIVE_TAG_POLICY="$1" COSTNATIVE_TERRAFORM_PLAN_JSON="$bare_plan"
  respond 2 200 "${2:-$team}"
  respond 3 200 '[]'
  respond 4 201 '{"id":9001}'
}
# reads_policy: how many calls asked for the tag policy.
reads_policy() { grep -lxF -- "$policy_url" "$STUB_DIR"/call-*.argv 2>/dev/null | wc -l; }
# misses_output <count>: the step output says so many.
misses_output() { grep -qxF "tag-policy-misses=$1" "$GITHUB_OUTPUT"; }
untagged_part="### New resources that miss a required tag

- \`aws_instance.ec2\` misses \`team\`

1 new resource the estimate gives no cost for misses a required tag too."

new_tags_case warn
run_script
named_in_the_comment() {
  ended success 4 'aws_instance.ec2 (team)' && [[ "$(comment_of 4)" == "$(comment_with "$untagged_part")" ]] \
    && [[ "$(cat "$GITHUB_STEP_SUMMARY")" == "$(comment_of 4)" ]] && misses_output 1
}
check "a created resource without a required tag is named in the comment, and the job passes" named_in_the_comment
check "the policy is asked for once, after the estimate" argv_has 2 --request GET "$policy_url"
check "the token is never on the command line of the policy's request" lacks "$token" "$STUB_DIR/call-2.argv"
check "the token reaches no output of the tag check" lacks "$token" "$STUB_DIR/output" "$GITHUB_STEP_SUMMARY" "$STUB_DIR/call-4.body"

new_tags_case fail
run_script
fails_with_five() {
  [[ "$status" -eq 5 && "$(calls)" -eq 4 && "$(comment_of 4)" == "$(comment_with "$untagged_part")" ]] && misses_output 1 \
    && grep -qF '1 new resource misses a tag the workspace requires: aws_instance.ec2 (team)' "$STUB_DIR/output"
}
check "with tag-policy: fail the job exits 5 after the comment is written" fails_with_five

new_tags_case fail
export COSTNATIVE_FAIL_ABOVE=500
run_script
both_limits() { [[ "$status" -eq 4 && "$(calls)" -eq 4 ]] && grep -qF 'is above fail-above, 500 USD. Also, 1 new resource misses' "$STUB_DIR/output"; }
check "above fail-above and with a missing tag the job exits 4 and names both" both_limits

new_tags_case warn
export COSTNATIVE_FAIL_ABOVE=500
run_script
above_alone() { [[ "$status" -eq 4 ]] && ! grep -qF 'Also,' "$STUB_DIR/output"; }
check "with tag-policy: warn the message of fail-above names no tag" above_alone

new_tags_case fail
export COSTNATIVE_FAIL_ABOVE=1000
run_script
check "below fail-above a missing tag still exits 5" [ "$status" -eq 5 ]

new_tags_case fail
COSTNATIVE_INFRACOST_JSON="$(estimate_of azurerm_managed_disk.tagged)"
COSTNATIVE_TERRAFORM_PLAN_JSON="$(edited "$azure_plan" '.resource_changes |= map(select(.address != "azurerm_managed_disk.untagged"))')"
run_script
all_carry() {
  ended success 4 && [[ "$(comment_of 4)" == "$(comment_with 'Every new resource carries the required tags.')" ]] && misses_output 0
}
check "with tag-policy: fail and every tag there, the job passes and the comment says so" all_carry

for policy_off in "" off; do
  new_tags_case warn
  if [[ -n "$policy_off" ]]; then export COSTNATIVE_TAG_POLICY="$policy_off"; else unset COSTNATIVE_TAG_POLICY; fi
  respond 2 200 '[]'
  respond 3 201 '{"id":9001}'
  run_script
  no_policy_read() {
    ended success 3 && [[ "$(reads_policy)" -eq 0 && "$(comment_of 3)" == "$expected_comment" ]] && lacks tag-policy "$GITHUB_OUTPUT"
  }
  check "with tag-policy ${policy_off:-unset}, no policy is read and the comment is as before" no_policy_read
done

# unchecked <requests> <warning>: the run succeeded, warned and commented that nothing was checked.
unchecked() {
  ended success "$1" "$2" \
    && [[ "$(comment_of "$1")" == "$(comment_with 'The required tags were not checked. The log of the job says why.')" ]] \
    && lacks tag-policy-misses "$GITHUB_OUTPUT" && lacks 'error: ' "$STUB_DIR/output"
}
new_tags_case fail
respond 2 403 '{"type":"about:blank","title":"Forbidden","status":403,"detail":"The API token lacks a capability.","code":"forbidden","isRetryable":false,"errors":[{"field":null,"reason":"viewTags","code":"missing_capability"}]}'
run_script
check "a 403 on the policy warns naming View tags, and tag-policy: fail does not fail the job" \
  unchecked 4 'warning: the required tags are not checked: the API token needs the View tags capability'
new_tags_case fail
respond 2 404 '{"type":"about:blank","title":"Not Found","status":404,"code":"not_found","isRetryable":false}'
run_script
check "a 404 on the policy is a warning" unchecked 4 'answered 404: Not Found'
new_tags_case fail
for call in 2 3 4 5; do respond "$call" 503 "$unavailable"; done
respond 6 200 '[]'
respond 7 201 '{"id":9001}'
run_script
check "a policy that never answers is a warning after the retries" unchecked 7 'answered 503 after 4 attempts'
new_tags_case warn
respond 2 429 '{"type":"about:blank","title":"Too Many Requests","status":429,"code":"rate_limit_exceeded","isRetryable":true}'
respond 3 200 "$team"
respond 4 200 '[]'
respond 5 201 '{"id":9001}'
run_script
named_after_a_retry() { ended success 5 && comment_shows 5 "\`aws_instance.ec2\` misses \`team\`"; }
check "a policy that answers on a retry is checked" named_after_a_retry
for answer in 'not json' '[]' '{"rules":null}' '{"rules":[{"provider":null,"accountIds":null}]}' '{"rules":[{"provider":1,"accountIds":null,"requiredTagKeys":[]}]}' \
  '{"rules":[{"provider":null,"accountIds":"1","requiredTagKeys":[]}]}'; do
  new_tags_case fail "$answer"
  off_contract
  run_script
  check "the policy answer $answer is a warning" unchecked 4 'answered no tag policy'
done
new_tags_case fail
unset COSTNATIVE_TERRAFORM_PLAN_JSON
respond 2 200 '[]'
respond 3 201 '{"id":9001}'
run_script
without_a_plan() { unchecked 3 'tag-policy needs terraform-plan-json' && [[ "$(reads_policy)" -eq 0 ]]; }
check "without a plan the check warns and asks for no policy" without_a_plan

# says <name> <line> <policy>: the comment holds the line under the planned change.
says() {
  new_tags_case fail "$3"
  run_script
  line_said() { ended success 4 && [[ "$(comment_of 4)" == "$(comment_with "$2")" ]]; }
  check "$1" line_said "$1" "$2"
}
says "a workspace without a policy is said to have none" 'This workspace has no tag policy.' "$(policy)"
says "a policy for another cloud is said not to apply" 'No rule of the tag policy applies to the new resources.' "$(policy "$(rule team gcp)")"
says "a rule for accounts without account-ids is said to be left out" \
  "Checked 0 of 2 new resources. 1 rule names accounts, and \`account-ids\` is not set." "$(policy "$(rule team aws 111111111111)")"
says "keys that cannot stand in a plan are counted" \
  'Checked 0 of 2 new resources. 6 required keys cannot stand in a plan.' \
  "$(policy "$(rule aws:payerAccountId,ai:user,azure:team,k8s:namespace,iamPrincipal/team,userAttribute/team)")"

new_tags_case warn
export COSTNATIVE_TERRAFORM_PLAN_JSON="$with_defaults"
run_script
open_tags() {
  ended success 4 && [[ "$(comment_of 4)" == "$(comment_with 'Checked 0 of 2 new resources. 2 have tags known only after the apply.')" ]] \
    && lacks tag-policy-misses "$GITHUB_OUTPUT"
}
check "tags known only after the apply are counted, not called missing" open_tags

new_tags_case warn "$(policy "$(rule team)" "$(rule environment aws 111111111111)")"
run_script
beside_a_miss() {
  ended success 4 'aws_instance.ec2 (team)' && [[ "$(comment_of 4)" == "$(comment_with "$untagged_part Checked 2 of 2 new resources. 1 rule names accounts, and \`account-ids\` is not set.")" ]]
}
check "what was not checked is said beside a missing tag" beside_a_miss

new_tags_case fail "$(policy "$(rule team,environment)")"
COSTNATIVE_TERRAFORM_PLAN_JSON="$(edited "$bare_plan" '.resource_changes |= map(select(.address == "aws_instance.ec2")
  | .change.after.tags_all = {} | .change.after_unknown.tags_all = {team: true})')"
export COSTNATIVE_TERRAFORM_PLAN_JSON
run_script
half_open() { [[ "$status" -eq 5 && "$(comment_of 4)" == *"\`aws_instance.ec2\` misses \`environment\`"* ]] && misses_output 1; }
check "a missing key fails the job beside another key known only after the apply" half_open

new_tags_case warn "$(policy "$(rule team aws 111111111111)")"
export COSTNATIVE_ACCOUNT_IDS=' 222222222222, 111111111111 ,'
run_script
check "account-ids takes several ids, and their rule applies" comment_shows 4 "\`aws_instance.ec2\` misses \`team\`"

new_tags_case warn
COSTNATIVE_INFRACOST_JSON="$(estimate_of google_compute_disk.unlabelled)"
export COSTNATIVE_TERRAFORM_PLAN_JSON="$gcp_plan"
run_script
check "a miss on a Google resource says that the project's labels are not in the plan" \
  comment_shows 4 'Labels of the project are not in the plan. 3 new resources the estimate gives no cost for miss a required tag too.'

new_tags_case warn
new_only="$(edited "$bare_plan" '.resource_changes |= map(select(.change.actions != ["create"]))')"
COSTNATIVE_INFRACOST_JSON="$(estimate_of aws_instance.ec2)"
export COSTNATIVE_TERRAFORM_PLAN_JSON="$new_only"
run_script
nothing_new() { ended success 4 && [[ "$(comment_of 4)" == "$expected_comment" ]] && lacks tag-policy-misses "$GITHUB_OUTPUT"; }
check "a plan that creates nothing adds no line" nothing_new

# Eleven priced resources that each miss twelve keys of 142 characters, the longest the API takes.
long_keys="$(jq -rn '[range(12) | "k\(.)" + ("x" * 139)] | join(",")')"
new_tags_case fail "$(policy "$(rule "$long_keys")")"
long="$(jq -rn '"y" * 300')"
COSTNATIVE_TERRAFORM_PLAN_JSON="$(edited "$bare_plan" ".resource_changes |= [.[] | select(.address == \"aws_instance.ec2\") | range(11) as \$n | .address = \"aws_instance.\\(\$n)$long\"]")"
mapfile -t addresses < <(jq -r '.resource_changes[].address' "$COSTNATIVE_TERRAFORM_PLAN_JSON")
COSTNATIVE_INFRACOST_JSON="$(estimate_of "${addresses[@]}")"
run_script
bounded() {
  [[ "$status" -eq 5 && "$(comment_of 4 | grep -c '^- .* and 2 more$')" -eq 10 ]] && comment_shows 4 '- and 1 more resource' \
    && [[ "$(comment_of 4 | jq -Rs length)" -lt 65536 ]] && misses_output 11
}
check "ten resources and ten keys of each are listed, and the comment stays under GitHub's limit" bounded

new_tags_case warn "$(policy "$(rule $'a`b')")"
# shellcheck disable=SC2016 # the backticks are the address's own
odd='aws_instance.ec2["`@acme/admins`"]'
# shellcheck disable=SC2016
COSTNATIVE_TERRAFORM_PLAN_JSON="$(edited "$bare_plan" '(.resource_changes[] | select(.address == "aws_instance.ec2") | .address) = "aws_instance.ec2[\"`@acme/admins`\"]"')"
COSTNATIVE_INFRACOST_JSON="$(estimate_of "$odd")"
run_script
check "a backtick and a mention in an address or a key stay inside code spans" \
  comment_shows 4 "- \`\`$odd\`\` misses \`\`a\`b\`\`"

new_tags_case fail
export COSTNATIVE_INFRACOST_JSON="$fixtures/infracost-v0.10-unchanged.json"
respond 1 200 "$team"
respond 2 200 '[]'
run_script
unpriced_push() {
  ended success 2 && [[ "$(comments_created)" -eq 0 ]] && misses_output 0 \
    && grep -qxF '2 new resources the estimate gives no cost for miss a required tag.' "$GITHUB_STEP_SUMMARY"
}
check "a push with no priced change counts the untagged resources, creates no comment and passes with fail" unpriced_push

new_apply_case
export COSTNATIVE_TAG_POLICY=fail
run_script
apply_reads_no_policy() { ended success 1 && [[ "$(reads_policy)" -eq 0 ]]; }
check "apply mode checks no tags" apply_reads_no_policy

new_case
export COSTNATIVE_TAG_POLICY=true
run_script
check "tag-policy other than off, warn or fail is refused before any request" ended failure 0 'tag-policy is off, warn or fail, not true'
new_case
export COSTNATIVE_TAG_POLICY=warn COSTNATIVE_WORKSPACE_ID=wsp_x/../y
run_script
check "a workspace id that would change the policy's path is refused before any request" ended failure 0 'workspace id'

# --- both modes: required inputs and step outputs ----------------------------------------------

for mode in submit apply; do
  for input in api-token workspace-id repository; do
    said="$input is required"
    [[ "$input" != api-token ]] || said="api-token is empty"
    variable="COSTNATIVE_$(tr 'a-z-' 'A-Z_' <<<"$input")"
    if [[ "$mode" == apply ]]; then new_apply_case; else new_case; fi
    export "$variable="
    run_script
    check "$mode: an empty $input is refused before any request" ended failure 0 "$said"
  done
done

# An id holding a line break would write a second step output of the API's choosing.
for mode in submit apply; do
  if [[ "$mode" == apply ]]; then new_apply_case; else new_case; fi
  export GITHUB_OUTPUT="$STUB_DIR/github-output"
  : >"$GITHUB_OUTPUT"
  respond 1 200 "$(jq -c '.id += "\nforged=yes"' <<<"$receipt")"
  off_contract
  run_script
  if ended success 1 && ! grep -q -e forged -e cost-estimate-id "$GITHUB_OUTPUT"; then
    pass "$mode: an estimate id holding a line break is no step output"
  else
    fail "$mode: an estimate id holding a line break is no step output" "status $status, outputs: $(head -3 "$GITHUB_OUTPUT")"
  fi
done

# --- expected outputs: both programs on every fixture -------------------------------------------

# fixtures/expected/<input>.json is each program's output on that fixture, pretty-printed with
# sorted keys: an estimate document per Infracost fixture, one with its Terraform plan, and the
# apply output per plan with its state. The CLI runs the same programs under gojq against these
# files, so the Action and the CLI cannot drift apart. A refused input pins its message as
# {"error": ...}. WRITE_EXPECTED=1 rewrites them.
expected="$fixtures/expected"
expected_args=(--arg workspaceId wsp_8f3k2m4n5p6q7r8s9t0v1w --arg repository acme/infra --arg pullRequest 42
  --arg commit 9fceb02d0ae598e95dc970b74767f19372d61af8 --arg url https://github.com/acme/infra/pull/42
  --arg sourceVersion 0.10.41)
expected_names=()
# matches_expected <name>: $work/output.json against fixtures/expected/<name>.
matches_expected() {
  local file="$expected/$1"
  expected_names+=("$1")
  if [[ "${WRITE_EXPECTED:-}" == 1 ]]; then
    mkdir -p "$expected"
    jq -S . "$work/output.json" >"$file"
  fi
  if [[ ! -f "$file" ]]; then
    fail "$1 matches its expected output" "no $file; WRITE_EXPECTED=1 writes it"
  elif diff -u "$file" <(jq -S . "$work/output.json") >"$work/diff" 2>&1; then
    pass "$1 matches its expected output"
  else
    fail "$1 matches its expected output" "$(head -40 "$work/diff")"
  fi
}
# expect_estimate <name> <Infracost fixture> [Terraform plan fixture]
expect_estimate() {
  local plan_args=()
  [[ -z "${3:-}" ]] || plan_args=(--slurpfile terraformPlan "$fixtures/$3")
  if ! jq -f "$filter" "${expected_args[@]}" ${plan_args[@]+"${plan_args[@]}"} "$fixtures/$2" \
    >"$work/output.json" 2>"$work/err"; then
    sed 's/^jq: error (at [^)]*): //' "$work/err" | jq -Rs '{error: rtrimstr("\n")}' >"$work/output.json"
  fi
  matches_expected "$1"
}
for input in "$fixtures"/infracost-*.json; do
  expect_estimate "${input##*/}" "${input##*/}"
done
expect_estimate infracost-v2-diff-usage+terraform-plan.json infracost-v2-diff-usage.json terraform-plan.json
for plan in "$fixtures"/terraform*-plan.json; do
  jq -n -f "$apply_program" --slurpfile plan "$plan" --slurpfile state "${plan%-plan.json}-state.json" \
    --arg workspaceId wsp_8f3k2m4n5p6q7r8s9t0v1w --arg repository acme/infra --argjson pullRequest 42 \
    >"$work/output.json"
  matches_expected "${plan##*/}"
done
stale=""
for file in "$expected"/*.json; do
  [[ " ${expected_names[*]} " == *" ${file##*/} "* ]] || stale+="${file##*/} "
done
if [[ -z "$stale" ]]; then pass "every expected output has its input"; else fail "every expected output has its input" "$stale"; fi

# --- the Public API contract ------------------------------------------------------------------

# Each side's tests write their own bodies, so only this holds the action's two bodies to the
# schemas the API deserializes them with, and the receipts the stub answers with to the schema the
# API answers with: a rename on either side would otherwise pass both.
shape="$here/openapi-shape.py"
# holds_contract <name> <schema> <body>...: every body is a valid <schema>, and there is one.
holds_contract() {
  local name="$1" schema="$2" body broken=""
  shift 2
  [[ $# -gt 0 ]] || { fail "$name" "no body to check"; return; }
  for body in "$@"; do
    python3 "$shape" "$contract" "$schema" "$body" 2>>"$work/shape" || broken=yes
  done
  if [[ -z "$broken" ]]; then pass "$name"; else fail "$name" "$(head -10 "$work/shape")"; fi
  : >"$work/shape"
}
estimate_bodies=() apply_bodies=()
for body in "$work"/case-*/call-*.body; do
  if grep -qx 'https://api.costnative.com/v1/cost-estimates/apply' "${body%.body}.argv"; then
    apply_bodies+=("$body")
  elif grep -qx 'https://api.costnative.com/v1/cost-estimates' "${body%.body}.argv"; then
    estimate_bodies+=("$body")
  fi
done
holds_contract "every estimate posted is a SubmitCostEstimateRequest" SubmitCostEstimateRequest "${estimate_bodies[@]}"
holds_contract "every apply posted is an ApplyCostEstimateRequest" ApplyCostEstimateRequest "${apply_bodies[@]}"
# A stubbed receipt outside the contract would let the script read a field the API never sends.
receipts=()
for answer in "$work"/case-*/call-*.answer; do
  [[ ! -f "$(dirname "$answer")/off-contract" && "$(cat "${answer%.answer}.status")" == 2?? ]] || continue
  grep -qx 'https://api.costnative.com/v1/cost-estimates\(/apply\)\{0,1\}' "${answer%.answer}.argv" || continue
  receipts+=("$answer")
done
# openapi-shape.py reads no date-time, which no body the Action sends or reads needs, so the answers
# that hold one are checked with it as a plain string.
jq 'walk(if type == "object" and .format? == "date-time" then del(.format) else . end)' "$contract" >"$work/contract-dates.json"
# The script reads an estimate's id and planned totals, so the stub answers with those alone.
jq '.components.schemas.CostEstimate.required = ["id", "status"]' "$work/contract-dates.json" >"$work/contract-receipt.json"
contract="$work/contract-receipt.json" holds_contract "every receipt the stub answers with holds only what a CostEstimate does" \
  CostEstimate "${receipts[@]}"
# A stubbed refusal outside the contract would let the script read a field the API never sends.
refusals=()
for answer in "$work"/case-*/call-*.answer; do
  [[ ! -f "$(dirname "$answer")/off-contract" && "$(cat "${answer%.answer}.status")" == [45]?? ]] || continue
  grep -qx 'https://api.costnative.com/v1/cost-estimates\(/apply\)\{0,1\}' "${answer%.answer}.argv" || continue
  refusals+=("$answer")
done
holds_contract "every refusal the stub answers with is an ApiError" ApiError "${refusals[@]}"
check "the refusals checked include field errors" grep -lq '"errors":\[{"field":"' "${refusals[@]}"
# The savings findings the stub answers with, their refusals and the query.
lists=() list_refusals=() list_urls=()
for answer in "$work"/case-*/call-*.answer; do
  url="$(grep -x 'https://api.costnative.com/v1/savings-findings?.*' "${answer%.answer}.argv")" || continue
  list_urls+=("$url")
  [[ ! -f "$(dirname "$answer")/off-contract" ]] || continue
  case "$(cat "${answer%.answer}.status")" in
    2??) lists+=("$answer") ;;
    [45]??) list_refusals+=("$answer") ;;
  esac
done
contract="$work/contract-dates.json" holds_contract "every list of savings findings the stub answers with is the contract's" \
  SavingsFindingPage "${lists[@]}"
holds_contract "every refusal of the savings findings the stub answers with is an ApiError" ApiError "${list_refusals[@]}"
policies=() policy_refusals=()
for answer in "$work"/case-*/call-*.answer; do
  grep -qxF -- "$policy_url" "${answer%.answer}.argv" || continue
  [[ ! -f "$(dirname "$answer")/off-contract" ]] || continue
  case "$(cat "${answer%.answer}.status")" in
    2??) policies+=("$answer") ;;
    [45]??) policy_refusals+=("$answer") ;;
  esac
done
contract="$work/contract-dates.json" holds_contract "every tag policy the stub answers with is a TagPolicy" TagPolicy "${policies[@]}"
holds_contract "every refusal of the policy the stub answers with is an ApiError" ApiError "${policy_refusals[@]}"
check "the contract serves the tag policy at the address the script reads" \
  jq -e 'any(.paths | to_entries[]; (.key | test("^/v1/workspaces/[{][^/]+[}]/tag-policy$")) and .value.get != null)' "$contract"
# query_in_contract: each parameter of the savings findings query is one the operation declares, and each
# value of an enum is one it lists.
query_in_contract() {
  jq -e --arg url "$savings_findings_url" '. as $document
    | (.paths["/v1/savings-findings"].get.parameters | map({key: .name, value: .schema}) | from_entries) as $declared
    | $url | split("?")[1] | split("&") | map(split("=")) | all(.[]; . as [$name, $value]
        | $declared[$name] as $schema
        | $schema != null and (($schema["$ref"] // ($schema | .allOf // .oneOf // [{}])[0]["$ref"]) as $ref
          | $ref == null or ($document.components.schemas[$ref | split("/")[-1]]
            | (.enum // .["x-extensible-enum"]) as $values
            | ($values == null or ($values | index([$value]) != null))
              and (.pattern as $pattern | $pattern == null or ($value | test($pattern))))))' "$contract"
}
check "the savings findings query names only parameters and values the contract declares" query_in_contract
check "every savings findings request sent that query" \
  [ "$(printf '%s\n' "${list_urls[@]}" | sort -u)" == "$savings_findings_url" ]
# An entry's params is a map whose values the contract types as strings, and the check reads them.
# No refusal on these routes carries params today, so this is the open-cap refusal with a param added.
jq -nc --arg reason "A workspace holds at most 1,000 proposed or applied cost estimates; an estimate closes once reconciled, inconclusive or expired." \
  '{type: "about:blank", title: "Business Rule Violation", status: 422, detail: $reason, code: "limit_exceeded",
    isRetryable: false, errors: [{field: "workspaceId", reason: $reason, params: {limit: "1000"}}]}' \
  >"$work/params.json"
jq -c '.errors[0].params.limit = 1000' "$work/params.json" >"$work/params-number.json"
holds_contract "a refusal whose params are strings is an ApiError" ApiError "$work/params.json"
code=0
python3 "$shape" "$contract" ApiError "$work/params-number.json" 2>"$work/shape" || code=$?
if [[ "$code" -eq 1 ]] && grep -qF 'params.limit is not a string' "$work/shape"; then
  pass "a param that is not a string fails the check"
else
  fail "a param that is not a string fails the check" "exit $code: $(head -3 "$work/shape")"
fi
check "the receipts checked include planned totals and an apply date" \
  bash -c 'grep -lq "\"planned\":{" "$@" && grep -lq "\"appliedDate\":\"" "$@"' _ "${receipts[@]}"
check "the applies posted include the AWS fixtures" grep -lq 'arn:aws:' "${apply_bodies[@]}"
check "the applies posted include the GCP fixture" grep -lq '//compute.googleapis.com/' "${apply_bodies[@]}"
holds_contract "every conversion, v0.10 and v2, with and without a plan, is a SubmitCostEstimateRequest" \
  SubmitCostEstimateRequest "$work/v010.json" "$work/v2.json" "$work/v2-usage.json" "$work/module.json" \
  "$work/optional.json" "$work/dedupe.json" "$work/gcp-out.json" "$work/precise-out.json" "$work/moved-module-out.json" \
  "$work/moved-to-unpriced-out.json"

# The check itself: the contract changing under an unchanged body fails it, naming the field
# (exit 1), and a schema it cannot read fully fails it too (exit 2), whatever the body carries.
# refuses_on <name> <jq edit of the contract> <exit> <text> [body, the v0.10 conversion by default]
refuses_on() {
  jq "$2" "$contract" >"$work/contract-edited.json"
  local code=0
  python3 "$shape" "$work/contract-edited.json" SubmitCostEstimateRequest "${5:-$work/v010.json}" 2>"$work/shape" || code=$?
  if [[ "$code" -eq "$3" ]] && grep -qF -- "$4" "$work/shape"; then pass "$1"; else fail "$1" "exit $code: $(head -3 "$work/shape")"; fi
}
jq '.tag = {key: "team", value: "web"}' "$work/v010.json" >"$work/tagged.json"
jq '.url = "/acme/shop/pull/42"' "$work/v010.json" >"$work/relative-url.json"
jq '.resources[0].change = "updated"' "$work/v010.json" >"$work/updated.json"
schemas=.components.schemas
refuses_on "a property the contract newly requires fails the check" \
  "$schemas.SubmitCostEstimateRequest.required += [\"costCenter\"]" 1 'lacks required costCenter'
refuses_on "a property the contract renames fails the check" \
  "$schemas.SubmitCostEstimateRequest.properties |= with_entries(if .key == \"pullRequest\" then .key = \"pullRequestNumber\" else . end)" \
  1 'pullRequest is sent but not in the contract'
refuses_on "a change value the contract renames fails the check" \
  "$schemas.CostEstimateChange[\"x-extensible-enum\"] |= map(if . == \"update\" then \"modify\" else . end)" \
  1 '"update" is not one of'
refuses_on "a change value outside the contract's list fails the check" . 1 '"updated" is not one of' "$work/updated.json"
refuses_on "an address that is not absolute fails the check" . 1 '"/acme/shop/pull/42" is not an absolute address' "$work/relative-url.json"
refuses_on "a pattern beside a \$ref is checked" \
  "$schemas.SubmitCostEstimateRequest.properties.workspaceId.pattern = \"^nope\$\"" 1 'workspaceId "wsp_8f3k2m4n5p6q7r8s9t0v1w" does not match ^nope$'
refuses_on "a length beside a \$ref is checked" \
  "$schemas.SubmitCostEstimateRequest.properties.workspaceId.maxLength = 3" 1 'workspaceId is longer than 3'
refuses_on "an enum on an integer is checked" \
  "$schemas.SubmitCostEstimateRequest.properties.pullRequest.enum = [1]" 1 'pullRequest 42 is not one of [1]'
refuses_on "object keywords on a schema with no object type are not read past" \
  "$schemas.SubmitCostEstimateRequest.properties.tag.required = [\"x\"]" 2 'tag: required' "$work/tagged.json"
refuses_on "a format the check does not read is not read past" \
  "$schemas.SubmitCostEstimateRequest.properties.commit.format = \"date-time\"" 2 'format date-time' "$work/optional.json"
refuses_on "a decimal with no pattern beside it is not read past" \
  "$schemas.CostEstimateResourceRequest.properties.monthlyCostAfter |= del(.pattern)" 2 'format decimal'

if [[ "$failures" -gt 0 ]]; then
  echo "$failures failed"
  exit 1
fi
echo "all passed"
