# Compares the resources a Terraform plan creates with the workspace's tag policy, on the runner, so
# no tag leaves it.
#
#   jq -f tag-policy.jq --slurpfile policy policy.json --slurpfile priced addresses.json \
#     --argjson accountIds '["111111111111"]' plan.json
#
# The input is `terraform show -json` of the saved plan, policy.json the answer of
# GET /v1/workspaces/{id}/tag-policy, addresses.json the addresses of the estimate's lines, and
# accountIds the accounts, subscriptions or projects the workflow deploys to, trimmed, in lower case.
#
# Writes one object:
#   rules          the policy's rules, 0 where the workspace has none
#   created        resources the plan creates or replaces that can carry tags
#   judged         of those, the ones a required key applies to
#   checked        of those, the ones whose every required key the plan could tell
#   unknown        of those, the ones with a required key Terraform knows only after the apply
#   misses         [{address, key, reason}], on the resources the estimate has a line for
#   withoutCost    how many others miss a required key: they are counted, never named
#   uncheckedKeys  required keys no plan can carry
#   skippedRules   rules that name accounts, left out because accountIds is empty
#   google         whether a miss is on a Google resource, whose project's labels no plan holds

# Keys that AWS, Azure or Costnative writes on the bill, so every new resource would miss them.
def on_the_bill_only: test("^(iamPrincipal/|userAttribute/|aws:|azure:|ai:|k8s:)");

def cloud: (.provider_name // "" | split("/") | last)
  | {"aws": "aws", "google": "gcp", "google-beta": "gcp", "azurerm": "azure"}[. // ""];

def object: if type == "object" then . else {} end;

# The attribute that holds a resource's tags, as {known, unknown, own, ownUnknown}: known is its map,
# unknown what `after_unknown` says of it, and own the map the resource itself sets, where the
# provider adds its default tags to it. Null for a resource that cannot carry tags. On Google, `tags`
# are network tags, which reach no bill.
def attribute($name; $own):
  (.after | object) as $after
  | (.after_unknown | object) as $unknown
  | if ($after | has($name)) or ($unknown | has($name)) then
      { known: ($after[$name] | object), unknown: $unknown[$name],
        own: (if $own == null then null else $after[$own] | object end),
        ownUnknown: (if $own == null then null else $unknown[$own] end) }
    else null end;

def tags($cloud):
  if $cloud == "aws" then attribute("tags_all"; "tags")
  elif $cloud == "azure" then attribute("tags"; null)
  else
    # A map Terraform knows nothing of yet stands in after_unknown alone.
    attribute("effective_labels";
      if (.after | object | has("resource_labels")) or (.after_unknown | object | has("resource_labels"))
      then "resource_labels" else "labels" end)
    // attribute("labels"; null) // attribute("resource_labels"; null)
    // ({after: (.after | object | .settings | if type == "array" then .[0] else null end),
         after_unknown: (.after_unknown | object | .settings | if type == "array" then .[0] else null end)}
        | attribute("user_labels"; null))
  end;

# Whether the code itself leaves user_labels out of a Cloud SQL instance's settings. The provider then
# calls them "known after apply", which on a new instance means none.
def unset_user_labels($configuration):
  . as $resource
  | [.module_address // "" | scan("module\\.([^.\\[]+)(?:\\[(?:\"(?:[^\"\\\\]|\\\\.)*\"|[0-9]+)\\])?") | .[0]] as $modules
  | reduce $modules[] as $name ($configuration.root_module; .module_calls[$name].module)
  | any(.resources // [] | .[]; .mode == "managed" and .type == $resource.type and .name == $resource.name
      and (.expressions.settings | type == "array" and (.[0] | type) == "object" and (.[0] | has("user_labels") | not)));

def value_of($key): .[$key] | type == "string" and . != "";
def is_unknown($key): . == true or (type == "object" and .[$key] == true);

# A new AWS resource without any tag can have its whole tags_all "known after apply", though nothing
# about it is open: only the provider's default tags could add a key the resource does not set.
def judge($key; $defaults):
  if .unknown == true and .own != null then
    if .ownUnknown | is_unknown($key) then "unknown"
    elif .own | value_of($key) then "present"
    elif (.own | has($key)) or ($defaults | not) then "missing"
    else "unknown" end
  elif .unknown | is_unknown($key) then "unknown"
  elif .known | value_of($key) then "present"
  else "missing" end;

# Whether a provider block of the cloud sets default tags. A plan without its configuration cannot
# say, so its answer is yes, which leaves the key open rather than missing.
def default_tags($cloud):
  if (.configuration | type) != "object" then true
  else any(.configuration.provider_config // {} | .[];
    ({provider_name: (.full_name // .name)} | cloud) == $cloud
    and (.expressions | object | has("default_tags") or has("default_labels")))
  end;

if type != "object" or (has("resource_changes") or has("planned_values") | not) then
  error("tag-policy: the plan is not `terraform show -json` of a saved plan")
else . end
| {aws: default_tags("aws"), gcp: default_tags("gcp"), azure: false} as $defaults
| (reduce $priced[0][] as $address ({}; .[$address] = true)) as $priced
| $policy[0].rules as $rules
| (.configuration | object) as $configuration
| [ .resource_changes // [] | .[]
    | select((.mode // "managed") == "managed" and .deposed == null and (.change.actions | index("create")) != null)
    | .address as $address | cloud as $cloud | select($cloud != null)
    | (.change | tags($cloud)) as $tags | select($tags != null)
    | (if .type == "google_sql_database_instance" and $tags.unknown == true and unset_user_labels($configuration)
       then $tags | .unknown = null else $tags end) as $tags
    | {address: $address, cloud: $cloud, tags: $tags} ] as $created
| ([$created[].cloud] | unique) as $clouds
| [ $rules[]
    | select(.provider == null or (.provider as $provider | $clouds | index($provider)) != null)
    | .open = ((.accountIds | length) > 0 and ($accountIds | length) == 0)
    | select(.open or (.accountIds | length) == 0
        or any(.accountIds[]; (gsub("^\\s+|\\s+$"; "") | ascii_downcase) as $id | $accountIds | index($id) != null)) ] as $applying
| ($applying | map(select(.open | not))) as $kept
| (reduce $clouds[] as $cloud ({}; .[$cloud] =
    ([$kept[] | select(.provider == null or .provider == $cloud) | .requiredTagKeys[]] | unique))) as $keys
| [ $created[]
    | .cloud as $cloud | .tags as $tags
    | [$keys[$cloud][] | select(on_the_bill_only | not)] as $required
    | select($required != [])
    | {address, cloud, judged: [$required[] | . as $key | {key: $key, is: ($tags | judge($key; $defaults[$cloud]))}]} ] as $judged
| [$judged[] | select(any(.judged[]; .is == "missing"))] as $missing
| [$missing[] | select($priced[.address])] as $named
| { rules: ($rules | length),
    created: ($created | length),
    judged: ($judged | length),
    checked: ([$judged[] | select(all(.judged[]; .is != "unknown"))] | length),
    unknown: ([$judged[] | select(any(.judged[]; .is == "unknown"))] | length),
    misses: [$named[] | .address as $address | .judged[] | select(.is == "missing") | {address: $address, key, reason: "missing"}],
    withoutCost: (($missing | length) - ($named | length)),
    uncheckedKeys: ([$keys[][] | select(on_the_bill_only)] | unique | length),
    skippedRules: ([$applying[] | select(.open)] | length),
    google: any($named[]; .cloud == "gcp") }
