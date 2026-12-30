#!/usr/bin/env bash
# Posts a Terraform pull request's cost estimate to Costnative, and records when it was applied.
#
#   COSTNATIVE_MODE=submit    converts Infracost's JSON with infracost-to-estimate.jq and posts it to
#                             POST /v1/cost-estimates, which creates the pull request's estimate or
#                             replaces it while it is not applied yet.
#   COSTNATIVE_MODE=apply     posts the ids Terraform's state gives the resources the plan created
#                             or replaced, collected by terraform-apply.jq, to
#                             POST /v1/cost-estimates/apply, which records the estimate of the same
#                             workspace, repository and pull request as applied.
#
# action.yml sets every COSTNATIVE_ variable from an input of the same meaning, and its descriptions
# are the reference: the variables are internal to the Action, and another CI system runs the
# `costnative cost-estimate` command instead. GITHUB_STEP_SUMMARY, when set, takes the comment's Markdown,
# and with COSTNATIVE_SAVINGS_FINDINGS how many changes were checked.
#
# Exits 0 on success, and with a warning when Costnative cannot be reached, unless
# COSTNATIVE_FAIL_ON_OUTAGE is true: an outage of Costnative is no reason to hold a merge or to
# report an apply as failed that Terraform has finished. Exits 4 when the planned monthly change is
# above COSTNATIVE_FAIL_ABOVE, which is judged only after the summary and the comment are written,
# then 5 when COSTNATIVE_TAG_POLICY is fail and a new resource misses a required tag, and 1 on any
# other failure, an outage of GitHub among them. Savings findings or a tag policy that cannot be read are a
# warning, never a failure, because the estimate is posted by then.
#
# Each token reaches curl only on stdin, as a config line, and only in requests to its own host,
# so it is never on a command line, and nothing here prints it. Both posts are safe to repeat, both
# being keyed by workspace, repository and pull request and a repeated apply with the same body
# changing nothing, and the savings findings and the policy are only read, so a 429, a 5xx or no answer is retried three
# times, honouring Retry-After; any other failure stops at once.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
max_attempts=4
# Retry-After is honoured up to this many seconds, so a server asking for hours cannot hold the
# job for them.
max_wait=120
# Comments are listed 100 a page, up to this many pages.
max_comment_pages=20
# Savings findings listed; one more is asked for, which tells whether there are more.
max_savings_findings=10
# New resources without a required tag listed, and required keys listed for one of them, so that
# neither can take the comment past the length GitHub accepts.
max_untagged=10
max_missing_keys=10
default_base_url=https://api.costnative.com
# The release a workflow pinned, as the tag or commit it names; anything else is left out.
user_agent=costnative-cost-estimate-action
[[ ! "${COSTNATIVE_ACTION_REF:-}" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || user_agent+="/$COSTNATIVE_ACTION_REF"
# The console beside the default API. Another API address has a console this script does not know.
console_url=https://app.costnative.com
# The contract's pattern for a decimal amount.
decimal='^-?[0-9]+(\.[0-9]{1,8})?$'
# The characters of an API id, all safe in a URL.
id_pattern='^[A-Za-z0-9_-]+$'

in_actions() { [[ "${GITHUB_ACTIONS:-}" == true ]]; }
# Values in these messages come from the pull request (addresses) and the API (problem details), so
# each message is one line: in GitHub Actions a line that starts with :: is a workflow command.
one_line() { local text="${1//$'\r'/ }"; printf '%s' "${text//$'\n'/ }"; }
escape() { local text="${1//%/%25}"; text="${text//$'\r'/%0D}"; printf '%s' "${text//$'\n'/%0A}"; }
say() { printf '%s\n' "$(one_line "$1")"; }
warn() { if in_actions; then printf '::warning::%s\n' "$(escape "$1")"; else say "warning: $1"; fi >&2; }
die() { if in_actions; then printf '::error::%s\n' "$(escape "$1")"; else say "error: $1"; fi >&2; exit "${2:-1}"; }

token="${COSTNATIVE_API_TOKEN:-}"
[[ -n "$token" ]] \
  || die "api-token is empty: set it from a secret. A pull request from a fork or from Dependabot gets no secrets, so skip the job for those"
# Checked before the mask, because a line break would split the mask command and end the curl
# config line, where the rest would be read as curl options.
[[ ! "$token" =~ [[:cntrl:]] ]] || die "api-token holds a control character"
if in_actions; then printf '::add-mask::%s\n' "$token"; fi

for tool in curl jq; do
  command -v "$tool" >/dev/null || die "$tool is required on PATH"
done
# A native jq.exe writes CR LF under Git Bash, and the CR would stay in every value read from it.
# Defined after the check above, which would find the function and miss an absent jq.
if [[ "${RUNNER_OS:-}" == Windows ]]; then
  jq() { command jq --binary "$@"; }
fi

mode="${COSTNATIVE_MODE:-submit}"
base_url="${COSTNATIVE_BASE_URL:-$default_base_url}"
base_url="${base_url%/}"
workspace="${COSTNATIVE_WORKSPACE_ID:-}"
repository="${COSTNATIVE_REPOSITORY:-}"
pull_request="${COSTNATIVE_PULL_REQUEST:-}"

[[ "$mode" == submit || "$mode" == apply ]] || die "mode is submit or apply, not $mode"
[[ "$base_url" =~ ^https://[^[:space:]]+$ ]] || die "base-url must be an https URL, so the token never travels in clear"
[[ -n "$workspace" ]] || die "workspace-id is required"
[[ -n "$repository" ]] || die "repository is required"
[[ -n "$pull_request" ]] || die "pull-request is empty: this event carries no pull request, so pass its number"
[[ "$pull_request" =~ ^[1-9][0-9]{0,9}$ ]] || die "pull-request must be a pull request number, not '$pull_request'"

comment="${COSTNATIVE_COMMENT:-false}"
fail_above="${COSTNATIVE_FAIL_ABOVE:-}"
savings_findings="${COSTNATIVE_SAVINGS_FINDINGS:-false}"
tag_policy="${COSTNATIVE_TAG_POLICY:-off}"
fail_on_outage="${COSTNATIVE_FAIL_ON_OUTAGE:-false}"
[[ "$comment" == true || "$comment" == false ]] || die "comment is true or false, not $comment"
[[ "$savings_findings" == true || "$savings_findings" == false ]] || die "savings-findings is true or false, not $savings_findings"
[[ "$fail_on_outage" == true || "$fail_on_outage" == false ]] || die "fail-on-outage is true or false, not $fail_on_outage"
[[ "$tag_policy" == off || "$tag_policy" == warn || "$tag_policy" == fail ]] \
  || die "tag-policy is off, warn or fail, not $tag_policy"
[[ -z "$fail_above" || "$fail_above" =~ ^[0-9]+(\.[0-9]+)?$ ]] \
  || die "fail-above must be a non-negative amount such as 500 or 99.50, not '$fail_above'"
[[ "$mode" == submit ]] || { comment=false; savings_findings=false; tag_policy=off; }
github_token=""
marker=""
if [[ "$comment" == true ]]; then
  github_token="${COSTNATIVE_GITHUB_TOKEN:-}"
  [[ -n "$github_token" ]] || die "github-token is required to comment"
  [[ ! "$github_token" =~ [[:cntrl:]] ]] || die "github-token holds a control character"
  if in_actions; then printf '::add-mask::%s\n' "$github_token"; fi
  github_url="${GITHUB_API_URL:-}"
  github_url="${github_url%/}"
  [[ "$github_url" =~ ^https://[^[:space:]]+$ ]] \
    || die "GITHUB_API_URL must be GitHub's https API URL to comment, as GitHub Actions sets it"
  # Both go into the comment's address and its hidden marker, which a quote or a > would break out of.
  [[ "$repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "repository must be owner/name to comment, not $repository"
  [[ "$workspace" =~ $id_pattern ]] || die "workspace-id must be a workspace id such as wsp_... to comment"
  marker="<!-- costnative-cost-estimate workspace=$workspace -->"
fi

# It goes into the savings findings' query, the heading's link and the tag policy's path, which an &, a ) or a
# slash would change.
[[ "$savings_findings" == false || "$workspace" =~ $id_pattern ]] \
  || die "workspace-id must be a workspace id such as wsp_... to list savings findings"
[[ "$tag_policy" == off || "$workspace" =~ $id_pattern ]] \
  || die "workspace-id must be a workspace id such as wsp_... to check its tag policy"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# auth_config <token>: the curl config line that sends the token as a bearer, quoted for curl.
auth_config() { local value="${1//\\/\\\\}"; printf 'header = "Authorization: Bearer %s"' "${value//\"/\\\"}"; }
costnative_config="$(auth_config "$token")"
github_config="$(auth_config "$github_token")"$'\n''header = "X-GitHub-Api-Version: 2022-11-28"'
unset token github_token

# json_file <input> <path>: refuses a missing file or one that is not a JSON object.
json_file() {
  [[ -n "$2" ]] || die "$1 is required in $mode mode"
  [[ -f "$2" ]] || die "$1 ($2) is not a file"
  jq -e 'type == "object"' "$2" >/dev/null 2>&1 || die "$1 ($2) is not JSON"
}

# The problem document's title, detail and field errors, or the body itself, on one line. The
# Costnative API's field errors are a list of {field, reason}, with a null field for the whole request.
# A missing capability is named in params, or in the reason alone by an API older than the params.
# GitHub's entries have a message and no reason, so an entry of any other shape is printed whole
# rather than dropped.
problem() {
  jq -r '[.title, .detail, .message,
          (.errors[]? | if type == "object" and has("field") and (.reason | type) == "string"
                        then if .code == "missing_capability"
                             then "capability: \(.params.capability? // .reason)"
                             else (if .field == null then "" else "\(.field): " end) + .reason end
                        else tojson end)]
         | map(select(type == "string" and . != "")) | join(": ")' "$1" 2>/dev/null \
    || head -c 2000 "$1"
}

# request <method> <url> [body] [status]: sends the curl config in $auth and leaves the answer in
# $tmp/response and its status in $http_status, or stops with the reason; a failure status given
# as the fourth argument is returned to the caller instead. Call it through costnative_request,
# costnative_post or github_request, so each token goes only to its own host.
request() {
  local method="$1" url="$2" body="${3:-}" accepted="${4:-}" attempt=1 code wait retry_after reason
  local args=(--silent --show-error --fail-with-body --max-time 60 --proto "=https" --config -
    --request "$method" --header "Accept: application/json" --header "User-Agent: $user_agent"
    --output "$tmp/response" --dump-header "$tmp/headers" --write-out '%{http_code}')
  [[ -z "$body" ]] || args+=(--header "Content-Type: application/json" --data-binary "@$body")
  while :; do
    : >"$tmp/response"
    : >"$tmp/headers"
    code=0
    http_status="$(printf '%s\n' "$auth" | curl "${args[@]}" "$url" 2>"$tmp/curl-error")" || code=$?
    case "$http_status" in
      2??) return 0 ;;
      429 | 5??) ;;
      000)
        # Only a request that may not have arrived is retried: no address, no connection, a
        # timeout or a dropped answer. Any other curl failure is a local problem a retry repeats.
        case "$code" in
          5 | 6 | 7 | 28 | 35 | 52 | 55 | 56) ;;
          *) die "$method $url failed: $(head -c 500 "$tmp/curl-error")" ;;
        esac
        ;;
      *)
        [[ -z "$accepted" || "$http_status" != "$accepted" ]] || return 0
        die "$method $url answered $http_status: $(problem "$tmp/response")"
        ;;
    esac
    if [[ "$attempt" -ge "$max_attempts" ]]; then
      reason=""
      [[ "$max_attempts" -eq 1 ]] || reason=" after $max_attempts attempts"
      if [[ "$http_status" == 000 ]]; then
        reason="$method $url failed$reason: $(head -c 500 "$tmp/curl-error")"
      else
        reason="$method $url answered $http_status$reason: $(problem "$tmp/response")"
      fi
      [[ "$returns_outage" == true ]] || die "$reason"
      outage="$reason"
      return 0
    fi
    retry_after="$(sed -n 's/^[Rr][Ee][Tt][Rr][Yy]-[Aa][Ff][Tt][Ee][Rr]:[[:space:]]*\([0-9]\{1,9\}\)[[:space:]]*$/\1/p' "$tmp/headers" | tr -d '\r' | tail -1)"
    if [[ -n "$retry_after" ]]; then
      wait=$((10#$retry_after > max_wait ? max_wait : 10#$retry_after))
    else
      wait=$((2 ** attempt))
    fi
    say "$method $url answered ${http_status}; retrying in ${wait}s (attempt $((attempt + 1)) of $max_attempts)"
    sleep "$wait"
    attempt=$((attempt + 1))
  done
}

costnative_request() { local auth="$costnative_config" returns_outage=false; request "$@"; }
# costnative_post <url> <body> [status]: costnative_request, but when the last attempt still got a
# 429, a 5xx or no answer it returns with the reason in $outage, which is empty otherwise.
costnative_post() { local auth="$costnative_config" returns_outage=true; outage=""; request POST "$@"; }
github_request() {
  local auth="$github_config" returns_outage=false
  request "$1" "$2" "${3:-}" 403
  [[ "$http_status" != 403 ]] \
    || die "$1 $2 answered 403 ($(problem "$tmp/response")): commenting needs the job's token to hold the pull-requests: write permission, which a pull request from a fork or from Dependabot never gets"
}

# unreached <what was not done>: ends the run after an outage of Costnative, which fails the
# job only with fail-on-outage. Only the two posts come here: savings findings and the tag policy have their
# own warning, and an outage of GitHub is not Costnative's.
unreached() {
  local line="Costnative could not be reached, so $1."
  [[ "$fail_on_outage" == false ]] || die "$line $outage"
  warn "$line $outage"
  [[ -z "${GITHUB_STEP_SUMMARY:-}" ]] || printf '%s\n' "$line" >>"$GITHUB_STEP_SUMMARY"
  exit 0
}

# write_output <name> <value>: a step output, when there is a step to give it to.
write_output() {
  [[ -n "${GITHUB_OUTPUT:-}" && -n "$2" && "$2" != *[[:cntrl:]]* ]] || return 0
  printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"
}

# read_savings_findings <estimate id>: the open savings findings on the estimate's resources, the largest saving
# first and at most one more than are listed, into $tmp/savings-findings.json. It runs in a subshell where
# die warns and only the subshell ends, because the estimate is already posted: whatever stops the
# read costs the savings findings, not the job.
read_savings_findings() (
  die() { warn "the open savings findings are left out: $1"; exit 1; }
  [[ "$1" =~ $id_pattern ]] || die "Costnative answered without the estimate's id"
  url="$base_url/v1/savings-findings?workspaceId=$workspace&costEstimateId=$1&stages=toReview&sort=largestSaving&limit=$((max_savings_findings + 1))"
  costnative_request GET "$url" "" 403
  [[ "$http_status" != 403 ]] \
    || die "the API token needs the View savings capability beside Submit cost estimates (GET $url answered 403: $(problem "$tmp/response"))"
  jq -e --arg decimal "$decimal" 'if type == "object" and (.data | type) == "array" and all(.data[]; type == "object"
      and (.title | type) == "string" and (.currency | type) == "string"
      and (.resourceId | type == "string" or . == null)
      and (.estimatedMonthlySaving | type == "string" and test($decimal)))
    then .data else empty end' "$tmp/response" >"$tmp/savings-findings.json" 2>/dev/null \
    || die "GET $url answered no list of savings findings"
)

# read_tag_policy <plan>: what tag-policy.jq finds in the plan, into $tmp/tags.json. A subshell in
# which die warns, as in read_savings_findings: a check that could not run is not a broken rule.
read_tag_policy() (
  die() { warn "the required tags are not checked: $1"; exit 1; }
  [[ -n "$1" ]] || die "tag-policy needs terraform-plan-json, the plan that holds the new resources' tags"
  url="$base_url/v1/workspaces/$workspace/tag-policy"
  costnative_request GET "$url" "" 403
  [[ "$http_status" != 403 ]] \
    || die "the API token needs the View tags capability beside Submit cost estimates (GET $url answered 403: $(problem "$tmp/response"))"
  jq -e 'type == "object" and (.rules | type) == "array" and all(.rules[]; type == "object"
      and (.provider | type == "string" or . == null)
      and (.accountIds | . == null or (type == "array" and all(.[]; type == "string")))
      and (.requiredTagKeys | type == "array" and all(.[]; type == "string")))' \
    "$tmp/response" >/dev/null 2>&1 || die "GET $url answered no tag policy"
  jq '[.resources[].address]' "$tmp/estimate.json" >"$tmp/priced.json"
  accounts="$(jq -n --arg ids "${COSTNATIVE_ACCOUNT_IDS:-}" \
    '$ids | split(",") | map(gsub("^\\s+|\\s+$"; "") | ascii_downcase | select(. != ""))')"
  jq -f "$here/tag-policy.jq" --slurpfile policy "$tmp/response" --slurpfile priced "$tmp/priced.json" \
    --argjson accountIds "$accounts" "$1" >"$tmp/tags.json" 2>"$tmp/jq-error" \
    || die "$(sed 's/^jq: error (at [^)]*): //' "$tmp/jq-error")"
)

# render <posted|unchanged> <currency> <estimate id>: the comment's Markdown, from the planned
# totals in $tmp/planned.json (null when nothing was posted), the savings findings in
# $tmp/savings-findings.json (empty when none were read) and the tag check in $tmp/tags.json (null when it is
# off, "unchecked" when it could not run).
render() {
  local savings_url=""
  [[ "$base_url" != "$default_base_url" ]] || savings_url="$console_url/savings?ws=$workspace"
  jq -n -r --arg marker "$marker" --arg state "$1" --slurpfile planned "$tmp/planned.json" \
    --slurpfile savingsFindings "$tmp/savings-findings.json" --argjson maxSavingsFindings "$max_savings_findings" --arg savingsUrl "$savings_url" \
    --slurpfile tags "$tmp/tags.json" --argjson maxUntagged "$max_untagged" --argjson maxKeys "$max_missing_keys" \
    --arg currency "$2" --arg id "$3" --arg commit "${COSTNATIVE_COMMIT:-}" --arg workspace "$workspace" '
    # A value from the pull request, the cloud or the API goes into a code span, where no Markdown,
    # link, HTML or @-mention works. The fence is a backtick longer than any run in the value, with
    # a space inside it when the value starts or ends with a backtick or a space, which CommonMark
    # strips, and a long value is cut first, so a cut never leaves a span open.
    def code: gsub("[[:cntrl:]]"; " ") | (if length > 256 then .[:253] + "..." else . end)
      | ("`" * ([scan("`+") | length] + [0] | max + 1)) as $fence
      | (if test("^[` ]|[` ]$") then " " else "" end) as $pad
      | "\($fence)\($pad)\(.)\($pad)\($fence)";
    def money($currency): "\(.) \($currency)" | code;
    def money: money($currency);
    def signed: if startswith("-") or test("^[0.]+$") then . else "+" + . end;
    def count($one; $many): "\(.) \(if . == 1 then $one else $many end)";
    # What the tag check says. A resource without a line in the estimate is counted, never named.
    def tags:
      if . == null then []
      elif . == "unchecked" then ["", "The required tags were not checked. The log of the job says why."]
      elif .created == 0 then []
      elif .rules == 0 then ["", "This workspace has no tag policy."]
      elif .judged == 0 and .skippedRules == 0 and .uncheckedKeys == 0 then
        ["", "No rule of the tag policy applies to the new resources."]
      else
        (.misses | group_by(.address)) as $named
        | (if $named == [] then [] else
             ["", "### New resources that miss a required tag", ""]
             + [$named[:$maxUntagged][]
                | "- " + (.[0].address | code) + " misses "
                  + ([.[:$maxKeys][].key | code] | join(", "))
                  + (if length > $maxKeys then " and \(length - $maxKeys) more" else "" end)]
             + if ($named | length) > $maxUntagged
               then ["- and " + (($named | length) - $maxUntagged | count("more resource"; "more resources"))] else [] end
           end)
        + ([ (if .google then "Labels of the project are not in the plan." else empty end),
             (if .withoutCost > 0 then
                (.withoutCost | count("new resource"; "new resources")) + " the estimate gives no cost for "
                + (if .withoutCost == 1 then "misses" else "miss" end) + " a required tag"
                + (if $named == [] then "." else " too." end)
              else empty end),
             (if .unknown > 0 or .skippedRules > 0 or .uncheckedKeys > 0 then
                "Checked \(.checked) of " + (.created | count("new resource"; "new resources")) + ". "
                + ([ (if .unknown > 0 then (.unknown | count("has"; "have")) + " tags known only after the apply" else empty end),
                     (if .skippedRules > 0 then
                        (.skippedRules | count("rule names"; "rules name")) + " accounts, and `account-ids` is not set" else empty end),
                     (if .uncheckedKeys > 0 then
                        (.uncheckedKeys | count("required key"; "required keys")) + " cannot stand in a plan" else empty end) ]
                   | join(". ")) + "."
              elif $named == [] and .withoutCost == 0 then "Every new resource carries the required tags."
              else empty end) ]
           | if . == [] then [] else ["", join(" ")] end)
      end;
    $planned[0] as $planned
    | ($savingsFindings[0] // []) as $savingsFindings
    | [if $marker != "" then $marker else empty end, "### Costnative cost estimate", ""]
      + if $state == "unchanged" then
          ["This push changes no priced resource, so nothing was posted to Costnative, which keeps the estimate posted before."]
        else
          ["| Planned monthly cost | |", "|---|---|",
           "| Before | \($planned.monthlyCostBefore | money) |",
           "| After | \($planned.monthlyCostAfter | money) |",
           "| Change | \($planned.monthlyChange | signed | money) |",
           "| Resources without a price | \($planned.unpricedResourceCount | tostring | code) |"]
        end
      + if $savingsFindings == [] then [] else
          ["", "### " + ("Open savings findings on the changed resources"
             | if $savingsUrl == "" then . else "[\(.)](\($savingsUrl))" end), ""]
          + [$savingsFindings[:$maxSavingsFindings][] | .currency as $own
             | "- " + (.title | code)
               + (if (.resourceId // "") == "" then "" else " on " + (.resourceId | code) end)
               + ": estimated monthly saving " + (.estimatedMonthlySaving | money($own))]
          + if ($savingsFindings | length) > $maxSavingsFindings then ["", "More savings findings on these resources are in **Savings**."] else [] end
        end
      + ($tags[0] | tags)
      + ["", ([if $id != "" then "estimate \($id | code)" else empty end,
               if $commit != "" then "commit \($commit | code)" else empty end,
               "workspace \($workspace | code)"]
              | join(", ") | (.[:1] | ascii_upcase) + .[1:] + ".")]
    | join("\n")'
}

# report <posted|unchanged> <currency> <estimate id> [checked]: appends the comment's Markdown to the
# job summary, there with the line saying how much was checked against the savings findings, and, with
# COSTNATIVE_COMMENT, edits the pull request's comment or creates it. A push with no priced change
# only edits one, so a pull request that never had a cost gets no comment.
report() {
  local comment_id=""
  render "$@" >"$tmp/comment.md"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    cat "$tmp/comment.md" >>"$GITHUB_STEP_SUMMARY"
    [[ -z "${4:-}" ]] || printf '\n%s\n' "$4" >>"$GITHUB_STEP_SUMMARY"
  fi
  [[ "$comment" == true ]] || return 0
  [[ "$(jq -Rs length "$tmp/comment.md")" -lt 65536 ]] || die "the comment is longer than the 65,536 characters GitHub takes"
  jq -n --rawfile body "$tmp/comment.md" '{body: $body}' >"$tmp/comment.json"
  find_comment
  if [[ -n "$comment_id" ]]; then
    github_request PATCH "$github_url/repos/$repository/issues/comments/$comment_id" "$tmp/comment.json"
    say "Updated the cost estimate comment on $repository#$pull_request."
  elif [[ "$1" == posted ]]; then
    # A create that failed may still have landed, so it is sent once: a second comment would never
    # be edited again.
    local max_attempts=1
    github_request POST "$github_url/repos/$repository/issues/$pull_request/comments" "$tmp/comment.json"
    say "Commented the cost estimate on $repository#$pull_request."
  fi
}

# find_comment: sets comment_id to the first comment on the pull request that a bot wrote and that
# starts with the marker. A person's comment quoting the marker is never taken, so never edited.
find_comment() {
  local page=1 url
  while [[ "$page" -le "$max_comment_pages" ]]; do
    url="$github_url/repos/$repository/issues/$pull_request/comments?per_page=100&page=$page"
    github_request GET "$url"
    jq -e 'type == "array"' "$tmp/response" >/dev/null 2>&1 || die "GET $url answered no list of comments"
    comment_id="$(jq -r --arg marker "$marker" 'first(.[] | select(.user.type? == "Bot"
        and (.body? | type == "string" and startswith($marker + "\n"))) | .id | numbers) // empty' "$tmp/response")"
    [[ -z "$comment_id" ]] || { [[ "$comment_id" =~ ^[0-9]+$ ]] || die "GitHub gave the comment the id $comment_id"; return 0; }
    [[ "$(jq length "$tmp/response")" -eq 100 ]] || return 0
    page=$((page + 1))
  done
  warn "the estimate's comment is not among the pull request's first $((max_comment_pages * 100)) comments"
}

# above <change> <limit>: whether the decimal change is greater than the non-negative decimal limit,
# compared as digits: a double rounds amounts with more than 15 or so significant digits, and the
# API's carry up to 8 decimal places beside any number of whole ones.
above() {
  local change="$1" limit="$2" whole limit_whole fraction limit_fraction i
  [[ "$change" != -* ]] || return 1
  whole="${change%%.*}"
  limit_whole="${limit%%.*}"
  fraction="${change#"$whole"}"
  limit_fraction="${limit#"$limit_whole"}"
  fraction="${fraction#.}"
  limit_fraction="${limit_fraction#.}"
  whole="${whole#"${whole%%[!0]*}"}"
  limit_whole="${limit_whole#"${limit_whole%%[!0]*}"}"
  [[ "${#whole}" -eq "${#limit_whole}" ]] || { [[ "${#whole}" -gt "${#limit_whole}" ]]; return; }
  while [[ "${#fraction}" -lt "${#limit_fraction}" ]]; do fraction+="0"; done
  while [[ "${#limit_fraction}" -lt "${#fraction}" ]]; do limit_fraction+="0"; done
  change="$whole$fraction"
  limit="$limit_whole$limit_fraction"
  for ((i = 0; i < ${#change}; i++)); do
    [[ "${change:i:1}" == "${limit:i:1}" ]] || { [[ "${change:i:1}" > "${limit:i:1}" ]]; return; }
  done
  return 1
}

# untagged_count: how many resources the tag check names, or nothing when it could check none.
untagged_count() {
  jq -r 'if type == "object" and (.checked > 0 or .misses != []) then [.misses[].address] | unique | length else empty end' "$tmp/tags.json"
}

# untagged_line: those resources with their keys on one line, for the log, which is all that a run
# without a comment and outside GitHub Actions has.
untagged_line() {
  jq -r --argjson maxUntagged "$max_untagged" --argjson maxKeys "$max_missing_keys" '
    .misses | group_by(.address)
    | "\(length) new \(if length == 1 then "resource misses" else "resources miss" end) a tag the workspace requires: "
      + ([.[:$maxUntagged][] | "\(.[0].address) (\([.[:$maxKeys][].key] | join(", "))\(if length > $maxKeys then ", ..." else "" end))"] | join("; "))
      + (if length > $maxUntagged then "; and \(length - $maxUntagged) more" else "" end)' "$tmp/tags.json"
}

submit() {
  local infracost="${COSTNATIVE_INFRACOST_JSON:-}" plan="${COSTNATIVE_TERRAFORM_PLAN_JSON:-}" plan_args=() count id
  local currency change checked="" untagged="" undone="the estimate was not posted"
  json_file infracost-json "$infracost"
  if [[ -n "$plan" ]]; then
    json_file terraform-plan-json "$plan"
    plan_args=(--slurpfile terraformPlan "$plan")
  elif [[ "$savings_findings" == true ]]; then
    warn "savings-findings needs terraform-plan-json: without the plan no change carries a resource id, so no savings finding can match"
  fi
  : >"$tmp/savings-findings.json"
  echo null >"$tmp/tags.json"
  if ! jq -f "$here/infracost-to-estimate.jq" \
    --arg workspaceId "$workspace" --arg repository "$repository" --arg pullRequest "$pull_request" \
    --arg commit "${COSTNATIVE_COMMIT:-}" --arg url "${COSTNATIVE_URL:-}" \
    --arg sourceVersion "${COSTNATIVE_INFRACOST_VERSION:-}" \
    ${plan_args[@]+"${plan_args[@]}"} "$infracost" >"$tmp/estimate.json" 2>"$tmp/jq-error"; then
    die "$(sed 's/^jq: error (at [^)]*): //' "$tmp/jq-error")"
  fi
  count="$(jq '.resources | length' "$tmp/estimate.json")"
  currency="$(jq -r '.currency' "$tmp/estimate.json")"
  if [[ "$count" -eq 0 ]]; then
    say "No resource's cost changes in $infracost: nothing to post."
    echo null >"$tmp/planned.json"
    [[ "$tag_policy" == off ]] || read_tag_policy "$plan" || echo '"unchecked"' >"$tmp/tags.json"
    write_output tag-policy-misses "$(untagged_count)"
    [[ "$savings_findings" == false ]] || checked="Checked 0 of 0 priced changes against open savings findings."
    report unchanged "$currency" "" "$checked"
    return 0
  fi
  costnative_post "$base_url/v1/cost-estimates" "$tmp/estimate.json"
  if [[ -n "$outage" ]]; then
    # A gate that did not run is named, or the green job would read as a change that passed it.
    case "${fail_above:+above}-$tag_policy" in
      above-off) undone+=" and fail-above was not applied" ;;
      above-*) undone+=", fail-above was not applied and the required tags were not checked" ;;
      -off) ;;
      *) undone+=" and the required tags were not checked" ;;
    esac
    unreached "$undone"
  fi
  id="$(jq -r '.id // empty | strings' "$tmp/response")"
  say "Posted the cost estimate ${id:-(no id)} for $repository#$pull_request: $count resources, $([[ "$http_status" == 201 ]] && echo created || echo updated)."
  write_output cost-estimate-id "$id"

  # The server's own totals, so nothing here adds decimals. An answer without them, or with totals
  # that are not the contract's decimals, fails the step: fail-above could not judge it, and a step
  # that passed would read as a change below the limit.
  jq --arg decimal "$decimal" '.planned | if type == "object"
      and all(.monthlyCostBefore, .monthlyCostAfter, .monthlyChange; type == "string" and test($decimal))
      and (.unpricedResourceCount | type == "number" and . >= 0 and . == floor)
    then . else null end' "$tmp/response" >"$tmp/planned.json"
  jq -e '. != null' "$tmp/planned.json" >/dev/null \
    || die "POST $base_url/v1/cost-estimates answered without the planned totals, so the planned change cannot be shown or judged"
  change="$(jq -r '.monthlyChange' "$tmp/planned.json")"
  write_output monthly-change "$change"
  if [[ "$savings_findings" == true ]]; then
    # A change without an id cannot be checked, and silence about it would read as no waste.
    if read_savings_findings "$id"; then
      checked="Checked $(jq '[.resources[] | select(.resourceIds != [])] | length' "$tmp/estimate.json") of $count priced changes against open savings findings."
    else
      checked="Checked 0 of $count priced changes against open savings findings: they could not be read."
    fi
  fi
  [[ "$tag_policy" == off ]] || read_tag_policy "$plan" || echo '"unchecked"' >"$tmp/tags.json"
  untagged="$(untagged_count)"
  write_output tag-policy-misses "$untagged"
  report posted "$currency" "$id" "$checked"

  # From here on, the line that fails the job, or nothing.
  if [[ "${untagged:-0}" -eq 0 ]]; then
    untagged=""
  else
    untagged="$(untagged_line)"
    [[ "$tag_policy" == fail ]] || { say "$untagged"; untagged=""; }
  fi
  if [[ -z "$fail_above" ]]; then
    :
  elif above "$change" "$fail_above"; then
    die "the planned monthly change, $change $currency, is above fail-above, $fail_above $currency${untagged:+. Also, $untagged}" 4
  else
    say "The planned monthly change, $change $currency, is not above fail-above, $fail_above $currency."
  fi
  [[ -z "$untagged" ]] || die "$untagged" 5
}

apply() {
  local plan="${COSTNATIVE_TERRAFORM_PLAN_JSON:-}" state="${COSTNATIVE_TERRAFORM_STATE_JSON:-}" count id missing
  json_file terraform-plan-json "$plan"
  json_file terraform-state-json "$state"
  jq -e 'has("resource_changes") or has("planned_values")' "$plan" >/dev/null \
    || die "terraform-plan-json ($plan) is not \`terraform show -json\` of a saved plan"
  jq -e '(has("resource_changes") or has("planned_values") | not) and has("format_version")' "$state" >/dev/null \
    || die "terraform-state-json ($state) is not \`terraform show -json\` of the state"

  # The plan's whole set of creates and replaces, not guessed down to the estimate's lines;
  # terraform-apply.jq says why. One the state holds no id for is named and left out.
  jq -n -f "$here/terraform-apply.jq" --slurpfile plan "$plan" --slurpfile state "$state" \
    --arg workspaceId "$workspace" --arg repository "$repository" --argjson pullRequest "$pull_request" \
    >"$tmp/apply.json"
  while IFS= read -r missing; do
    warn "$missing is created or replaced by the plan, but the state holds no id for it; it is left out"
  done < <(jq -r '.missing[]' "$tmp/apply.json")
  jq '.body' "$tmp/apply.json" >"$tmp/apply-body.json"
  count="$(jq '.resources | length' "$tmp/apply-body.json")"
  [[ "$count" -le 2000 ]] || die "the plan creates or replaces $count resources with ids, more than the 2,000 one apply takes"

  costnative_post "$base_url/v1/cost-estimates/apply" "$tmp/apply-body.json" 404
  [[ -z "$outage" ]] || unreached "the apply was not recorded"
  if [[ "$http_status" == 404 ]]; then
    # A pull request whose plan changed no priced resource posted no estimate, so this is no failure.
    # The API's reason is printed: a mistyped workspace answers 404 too, and would otherwise pass
    # unseen here, though the estimate post on the pull request already failed on it.
    say "No cost estimate for $repository#$pull_request in this workspace: nothing to apply ($(problem "$tmp/response"))."
    return 0
  fi
  id="$(jq -r '.id // empty | strings' "$tmp/response")"
  say "Recorded the apply of the cost estimate ${id:-(no id)} for $repository#$pull_request: $count created or replaced resources with ids."
  write_output cost-estimate-id "$id"
}

"$mode"
