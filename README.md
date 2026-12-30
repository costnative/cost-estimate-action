# Costnative Cost Estimate

A GitHub Action that posts each Terraform pull request's cost estimate from
[Infracost](https://github.com/infracost/infracost) to [Costnative](https://costnative.com), and
records when the change is applied, so Costnative can show the estimated monthly change beside the
cost your cloud then bills for those resources, per pull request and per resource.

Guide: <https://docs.costnative.com/developers/cost-estimate-action>.

It runs at two points of your workflows:

- **`submit`**, on the pull request: converts Infracost's JSON into Costnative's estimate document
  and posts it. A later run on the same pull request replaces it, until the change is applied.
- **`apply`**, after `terraform apply`: posts the ids Terraform gave the resources the plan created
  or replaced, addressed to the pull request's estimate.

The Action is a shell script over `curl` and `jq`, both on GitHub-hosted runners, with no container
and no runtime to install. A self-hosted runner needs Bash, `curl` 7.76 or later and `jq`, on Windows
Git Bash. These files are all it runs: `action.yml`, `post-estimate.sh`, `infracost-to-estimate.jq`,
`terraform-apply.jq` and `tag-policy.jq`.

## Install

There is nothing to install: your workflow names a release of the Action. It needs:

- A Costnative API token that may submit cost estimates, and nothing else, kept in a repository or
  organization secret. Listing savings findings also needs **View savings** (**Savings findings**
  below), and checking required tags **View tags** (**Required tags** below). The [guide](https://docs.costnative.com/developers/cost-estimate-action) says how to
  create one.
- The id of the Costnative workspace the estimates belong to, such as `wsp_8f3k2m`.
- An Infracost service account token or personal access token in the secret `INFRACOST_TOKEN`. The
  examples run Infracost v2; for v0.10 see **Infracost's JSON** below.
- The commit of the release to run. The notes of each
  [release](https://github.com/costnative/cost-estimate-action/releases) give the `uses:` line to copy
  over the one with `<full commit SHA>` in the examples.

The GitHub CLI stores the two secrets and asks for each value:

```bash
gh secret set COSTNATIVE_API_TOKEN
gh secret set INFRACOST_TOKEN
```

## Quick start

Save this as `.github/workflows/cost-estimate.yml`, with your workspace and the release's `uses:` line, and open a
pull request that changes Terraform:

```yaml
name: cost estimate
on: pull_request

concurrency:
  group: ${{ github.workflow_ref }}-${{ github.event.pull_request.number }}
  cancel-in-progress: true

permissions:
  contents: read

jobs:
  estimate:
    # A fork's or Dependabot's pull request gets no secrets, so the job would fail on an empty token.
    if: github.event.pull_request.head.repo.fork == false && github.event.pull_request.user.login != 'dependabot[bot]'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3
        with:
          ref: ${{ github.event.pull_request.base.sha }}
      - name: Price the base branch
        env:
          INFRACOST_CLI_AUTHENTICATION_TOKEN: ${{ secrets.INFRACOST_TOKEN }}
        run: |
          curl -fsSL -o /tmp/infracost.tar.gz https://github.com/infracost/cli/releases/download/v2.25.0/infracost-linux-amd64.tar.gz
          echo "a47bf946805274d27c87aa426d9586cc5c73db3f9b6ecd49b955dd5cb1351170  /tmp/infracost.tar.gz" | sha256sum --check
          sudo tar -xzf /tmp/infracost.tar.gz -C /usr/local/bin infracost
          infracost scan --json > /tmp/infracost-base.json
      - uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3
      - name: Price the change
        env:
          INFRACOST_CLI_AUTHENTICATION_TOKEN: ${{ secrets.INFRACOST_TOKEN }}
        run: infracost diff --compare-to /tmp/infracost-base.json --json > /tmp/infracost.json
      - uses: hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e # v4.0.1
        with:
          terraform_wrapper: false
      # Sign in to your cloud here if the plan needs it, with a role that can only read.
      - name: Plan
        run: |
          terraform init -input=false
          terraform plan -input=false -out=tfplan
          terraform show -json tfplan > /tmp/plan.json
      - uses: costnative/cost-estimate-action@<full commit SHA> # vX.Y.Z
        with:
          api-token: ${{ secrets.COSTNATIVE_API_TOKEN }}
          workspace-id: wsp_8f3k2m
          infracost-json: /tmp/infracost.json
          terraform-plan-json: /tmp/plan.json
```

The first checkout is the base branch, which Infracost prices to compare the change with.

GitHub gives a run no secrets when the pull request comes from a fork or from Dependabot, so the
`if:` skips the job for both.

A newer push cancels the older push's run of the same workflow through `concurrency`, so an older
push's estimate, or the comment below, never replaces a newer one's.

The plan is optional, and it is what lets Costnative measure each resource: from it the Action takes
each resource's change and, for those updated, replaced or deleted, the ids they have before the
change. Without it every line is posted without ids, and Costnative cannot tell which billed costs
belong to it.

## Comment on the pull request

With `comment: true`, the Action keeps one comment on the pull request with the planned monthly
change Costnative computed: the monthly cost before and after, the change, and how many resources
Infracost could not price, in the estimate's currency. Each push edits that comment rather than
adding one. With `fail-above`, the job fails when the planned monthly change is above that amount:

```yaml
name: cost estimate
on: pull_request

concurrency:
  group: ${{ github.workflow_ref }}-${{ github.event.pull_request.number }}
  cancel-in-progress: true

permissions:
  contents: read

jobs:
  estimate:
    # A fork's or Dependabot's pull request gets a token that cannot comment, and no secrets.
    if: github.event.pull_request.head.repo.fork == false && github.event.pull_request.user.login != 'dependabot[bot]'
    runs-on: ubuntu-latest
    permissions:
      contents: read
      pull-requests: write
    steps:
      - uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3
        with:
          ref: ${{ github.event.pull_request.base.sha }}
      - name: Price the base branch
        env:
          INFRACOST_CLI_AUTHENTICATION_TOKEN: ${{ secrets.INFRACOST_TOKEN }}
        run: |
          curl -fsSL -o /tmp/infracost.tar.gz https://github.com/infracost/cli/releases/download/v2.25.0/infracost-linux-amd64.tar.gz
          echo "a47bf946805274d27c87aa426d9586cc5c73db3f9b6ecd49b955dd5cb1351170  /tmp/infracost.tar.gz" | sha256sum --check
          sudo tar -xzf /tmp/infracost.tar.gz -C /usr/local/bin infracost
          infracost scan --json > /tmp/infracost-base.json
      - uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3
      - name: Price the change
        env:
          INFRACOST_CLI_AUTHENTICATION_TOKEN: ${{ secrets.INFRACOST_TOKEN }}
        run: infracost diff --compare-to /tmp/infracost-base.json --json > /tmp/infracost.json
      - uses: hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e # v4.0.1
        with:
          terraform_wrapper: false
      # Sign in to your cloud here if the plan needs it, with a role that can only read.
      - name: Plan
        run: |
          terraform init -input=false
          terraform plan -input=false -out=tfplan
          terraform show -json tfplan > /tmp/plan.json
      - uses: costnative/cost-estimate-action@<full commit SHA> # vX.Y.Z
        id: cost
        with:
          api-token: ${{ secrets.COSTNATIVE_API_TOKEN }}
          workspace-id: wsp_8f3k2m
          infracost-json: /tmp/infracost.json
          terraform-plan-json: /tmp/plan.json
          comment: true
          fail-above: 500
```

- The comment is written with the job's `GITHUB_TOKEN`, which needs `pull-requests: write`; give it
  to this job alone, keeping `contents: read`. The `if:` skips pull requests from forks and from
  Dependabot, whose tokens are read-only. Never use `pull_request_target` to get a writing token: it
  would run the pull request's Terraform with your secrets.
- Everyone who can read the pull request can read the comment, which in a public repository is
  everyone. It shows the planned costs and the estimate's, commit's and workspace's ids.
- The comment the Action keeps is the one a bot wrote that starts with a hidden marker naming the
  workspace, so two workspaces keep two comments, and a person's comment quoting the marker is
  never edited. It is looked for among the pull request's first 2,000 comments.
- A push that changes no priced resource posts nothing; it edits an existing comment to say so and
  creates none.
- The same Markdown is written to the job summary on every run, `comment` or not.
- `fail-above` is judged after the summary and the comment are written, so the failed job still
  shows them. It compares the exact decimals: a change equal to the amount passes, one above it fails
  the step with exit status 4. A negative change never fails it.
- An answer without the planned totals fails the step, because `fail-above` could not judge it.
- GitHub answering 403 fails the step with a message naming `pull-requests: write`; a 5xx is
  retried like the API's, and a comment GitHub fails to create is not sent again, because it may
  have been created.

The output `monthly-change` is the planned monthly change, such as `560.64` or `-120`, for a later
step to read as `steps.cost.outputs.monthly-change`.

## Savings findings

With `savings-findings: true`, the Action lists the open savings findings on the resources the pull request
changes, under the planned change in the summary and, with `comment: true`, in the comment. Each line
names the savings finding, its resource and its estimated monthly saving in the savings finding's own currency, the
largest first:

```yaml
- uses: costnative/cost-estimate-action@<full commit SHA> # vX.Y.Z
  with:
    api-token: ${{ secrets.COSTNATIVE_API_TOKEN }}
    workspace-id: wsp_8f3k2m
    infracost-json: /tmp/infracost.json
    terraform-plan-json: /tmp/plan.json
    comment: true
    savings-findings: true
```

- The API token needs **View savings** beside **Submit cost estimates**. Without it the step warns
  and writes the comment without savings findings.
- A savings finding is listed only when its resource id equals, ignoring case, an `id`, `arn` or `self_link`
  Terraform knows for a resource in the estimate, on Google Cloud also the full resource name the
  `self_link` gives. Those ids come from `terraform-plan-json`, so without it the step warns that
  nothing can match. A resource whose cost does not change is not in the estimate, a new one has no
  id yet, and a savings finding a person wrote carries none.
- At most ten show, ordered by the amount alone when currencies differ, and a line says when more are
  in Savings. Without a savings finding there is no heading.
  With the default `base-url` the heading links to Savings in the workspace.
- The job summary, not the comment, says how much was checked, such as "Checked 7 of 12 priced
  changes against open savings findings", because a change without an id cannot be checked.
- Everyone who can read the pull request can read the savings findings and their amounts, which in a public
  repository is everyone.
- A savings finding never fails the step, and neither does failing to read them: after the retries it is a
  warning.

## Required tags

With `tag-policy: warn`, the Action compares the resources the pull request creates with the
workspace's tag policy and names each one that misses a required tag, under the planned change in the
summary and the comment. With `fail` the step then also exits 5. The tags are read from
`terraform-plan-json` on the runner, and none of them is sent. It needs a token that may also view
tags.

```yaml
- uses: costnative/cost-estimate-action@<full commit SHA> # vX.Y.Z
  with:
    api-token: ${{ secrets.COSTNATIVE_API_TOKEN }}
    workspace-id: wsp_8f3k2m
    infracost-json: /tmp/infracost.json
    terraform-plan-json: /tmp/plan.json
    comment: true
    tag-policy: warn
```

- A created or replaced AWS resource is read by `tags_all`, a Google Cloud one by `effective_labels`,
  before that attribute by `labels` or `resource_labels`, or a Cloud SQL instance by its `user_labels`, and an Azure one by `tags`. A type without them is
  not checked, such as an AWS Auto Scaling group, which sets its tags in blocks of its own. A Google
  network tag is no tag.
- A key counts only with a value and in the policy's own case. One whose value Terraform knows only
  after the apply is counted as open, never as missing.
- Only a resource the estimate has a line for is named, and only that fails the step. The others are
  one count, a replacement at an unchanged price and a type Infracost does not price among them.
- A rule that names accounts applies when `account-ids` holds one of them, and is left out, and said to
  be, without it. So is a key that only a bill carries, such as `aws:payerAccountId`.
- Labels of a Google Cloud project and tags an Azure resource group passes on are not in the plan, so
  a team that tags that way keeps `warn`.
- At most ten resources show, with ten keys each. Everyone who can read the pull request can read
  their addresses and the policy's keys.
- A policy that cannot be read is a warning and never fails the step, also with `fail`, and the
  comment says that the tags were not checked.

## After the apply

On the push that applies the merged change, apply a saved plan and keep it and the state as JSON.
The pull request number is not in a push event, so look it up from the commit:

```yaml
name: apply
on:
  push:
    branches: [main]

permissions:
  contents: read
  pull-requests: read

jobs:
  apply:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3
      - uses: hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e # v4.0.1
        with:
          terraform_wrapper: false
      # Sign in to your cloud here, with the role that applies the change.
      - name: Apply
        run: |
          terraform init -input=false
          terraform plan -input=false -out=tfplan
          terraform show -json tfplan > /tmp/plan.json
          terraform apply -input=false tfplan
          terraform show -json > /tmp/state.json
      - name: Find pull request
        id: pull-request
        env:
          GH_TOKEN: ${{ github.token }}
        run: |
          number="$(gh api "repos/$GITHUB_REPOSITORY/commits/$GITHUB_SHA/pulls" --jq '.[0].number // empty')"
          echo "number=$number" >> "$GITHUB_OUTPUT"
      - if: steps.pull-request.outputs.number != ''
        uses: costnative/cost-estimate-action@<full commit SHA> # vX.Y.Z
        with:
          mode: apply
          api-token: ${{ secrets.COSTNATIVE_API_TOKEN }}
          workspace-id: wsp_8f3k2m
          terraform-plan-json: /tmp/plan.json
          terraform-state-json: /tmp/state.json
          pull-request: ${{ steps.pull-request.outputs.number }}
```

Costnative records the day of this call, in the workspace's time zone, as the apply date, which is
where it starts comparing the estimate with billed cost.

## Inputs

| Input | Mode | Default | What it is |
|---|---|---|---|
| `mode` | both | `submit` | `submit` or `apply` |
| `api-token` | both | | Costnative API token that may submit cost estimates, with `savings-findings` also view savings, and with `tag-policy` also view tags |
| `workspace-id` | both | | The workspace the estimate belongs to |
| `infracost-json` | submit | | Path to Infracost's JSON |
| `terraform-plan-json` | both | | Path to `terraform show -json` of the saved plan; optional for `submit`, required for `apply` |
| `terraform-state-json` | apply | | Path to `terraform show -json` after the apply |
| `repository` | both | `github.repository` | The pull request's repository |
| `pull-request` | both | the event's pull request | The pull request number |
| `commit` | submit | the pull request's head commit | Kept with the estimate |
| `url` | submit | the pull request's page | Kept with the estimate as a link; https only |
| `infracost-version` | submit | | The Infracost version that wrote the JSON, kept with the estimate |
| `base-url` | both | `https://api.costnative.com` | https only |
| `comment` | submit | `false` | `true` keeps one comment on the pull request with the planned change |
| `github-token` | submit | `github.token` | The GitHub token that writes the comment, with `pull-requests: write` |
| `fail-above` | submit | | Fails the step with exit status 4 when the planned monthly change is above this amount, such as `500` |
| `savings-findings` | submit | `false` | `true` lists the open savings findings on the changed resources in the summary and the comment |
| `tag-policy` | submit | `off` | `warn` names the new resources that miss a tag the workspace's tag policy requires; `fail` also fails the step with exit status 5 |
| `account-ids` | submit | | The accounts, subscriptions or projects the plan deploys to, separated by commas, for the policy's rules that name accounts |
| `fail-on-outage` | both | `false` | `true` fails the step when the estimate or the apply cannot be sent; `false` makes that a warning. Savings findings and a tag policy that cannot be read are a warning either way |

The output `cost-estimate-id` is the id of the estimate posted or applied, and `monthly-change` the
planned monthly change, empty when nothing was posted.
`tag-policy-misses` is how many new resources with a cost miss a required tag, empty when none was
checked.

## Infracost's JSON

The Action reads the two formats Infracost writes, and refuses any other document before it sends
anything, naming these two:

- **Infracost v0.10**, whose JSON carries `"version": "0.2"`: run
  `infracost breakdown --path . --format json --out-file /tmp/infracost-base.json` on the base
  branch, then `infracost diff --path . --compare-to /tmp/infracost-base.json --format json --out-file /tmp/infracost.json`
  on the pull request.
- **Infracost v2**, whose diff JSON carries no version: run `infracost scan --json > /tmp/infracost-base.json`
  on the base branch, then `infracost diff --compare-to /tmp/infracost-base.json --json > /tmp/infracost.json`
  on the pull request.

The examples above run Infracost v2. With v0.10, these steps take the place of the two checkouts and
the two Infracost steps, and need an API key in the secret `INFRACOST_API_KEY`:

```yaml
- uses: infracost/actions/setup@57439dfedd082925ec2ea437469312b772518f17 # v5.0.2
  with:
    api-key: ${{ secrets.INFRACOST_API_KEY }}
- uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3
  with:
    ref: ${{ github.event.pull_request.base.sha }}
- run: infracost breakdown --path . --format json --out-file /tmp/infracost-base.json
- uses: actions/checkout@df4cb1c069e1874edd31b4311f1884172cec0e10 # v6.0.3
- run: infracost diff --path . --compare-to /tmp/infracost-base.json --format json --out-file /tmp/infracost.json
```

## How it behaves

- Each resource whose monthly cost changes is one line: its Terraform address, its type, its change
  (`create`, `update`, `replace` or `delete`) and its monthly cost before and after. With a plan, the
  change is the plan's action; without one, or where the plan changes nothing, it is read from
  where Infracost priced the resource: only before is a delete, only after a create, both an update.
  With a plan, a resource a `moved` block renames is one line at its new address, its cost before
  priced at the old address and its cost after at the new one, and has no line when that cost does
  not change; without one, a move is a delete and a create.
- Costs are posted as decimal strings with at most 8 decimal places, rounded half away from zero.
  They are rewritten as text, never through floating point, so no digit is lost.
- A cost Infracost could not price is posted as unknown (`null`), never as zero. Infracost v2
  writes a resource whose whole cost depends on usage it was not given as `"0"`; the Action posts
  both of its costs as unknown, because v2 does not say which side is unknown.
- An estimate holds one Terraform root. A document with changes in more than one Infracost project,
  or with a project Infracost failed to price, is refused, because the one plan and state given
  could match the wrong root's resources, and an unpriced project would read as all its resources
  deleted.
- The ids are a resource's `id`, `arn` and `self_link`, without repeats, at most three. Costnative
  compares them with the resource ids in your billing data, ignoring case; a resource whose billed id
  is none of them shows as unmatched.
- Google's billing export names a resource by its global name, which the Action derives from the
  `self_link` and sends first, ahead of the raw `self_link`, which never matches:
  `https://www.googleapis.com/compute/v1/projects/p/zones/z/instances/vm` gives
  `//compute.googleapis.com/projects/p/zones/z/instances/vm`. A Google Cloud resource matches where
  the export's global name is that name. One the export names by number rather than by name, or
  whose `self_link` is outside `projects/`, such as a Cloud Storage bucket's, shows as unmatched.
- After the apply, every resource the plan created or replaced is sent with the ids the state gives
  it, addressed by workspace, repository and pull request. Costnative keeps those its estimate holds
  and ignores the rest, such as the free and unsupported ones Infracost leaves out. A resource the
  state holds no id for, such as one a targeted apply skipped, is named in a warning and left out,
  and a plan creating or replacing more than 2,000 resources is refused, the most one apply takes.
- When no resource's cost changes, nothing is posted. An estimate posted earlier on the same pull
  request stays as it was.
- Once the estimate is applied, posting it again is refused, and the run fails. Applying it again
  with the same resources changes nothing; with other resources it is refused. When the workspace
  holds no estimate for the pull request, the apply step does nothing.
- A request answered 429 or 5xx, or not answered at all, is retried three times, waiting as long as
  `Retry-After` asks, up to 120 seconds, and otherwise 2, 4 and 8 seconds. Both posts are safe to
  repeat. Any other failure stops the run at once with the API's reason, except on the savings findings
  and the tag policy, where it is a warning.
- An outage of Costnative does not fail your pull request or your deploy. When the fourth attempt to
  post still gets a 429, a 5xx or no answer, the step passes with a warning in the log and the summary,
  its outputs stay empty and a comment stays as the last run left it. `fail-above` and `tag-policy: fail` are then not applied, and the warning
  says so. With `fail-on-outage: true` the step fails instead. A refusal, such as an expired token,
  and an outage of GitHub always fail it.
- The token is masked in the log and handed to `curl` on its standard input, so it is never on a
  command line, and only over https. The GitHub token is handled the same way and sent only to
  GitHub's API, `GITHUB_API_URL`; neither token goes to the other's host. From the plan and the state only addresses, types and ids
  leave the runner, beside Infracost's costs and the pull request's repository, number, commit and
  link.

## Other CI systems

The `costnative` command line does the same outside GitHub Actions: `costnative cost-estimate submit` on
the pull request and `costnative cost-estimate apply` after the apply. The
[guide](https://docs.costnative.com/developers/cost-estimates-in-ci) sets it up in GitLab CI and
other systems.

## Versions

Versions are `v0.1.N`, and each release raises the last number. Where a release asks you to change something,
that line of its [release notes](https://github.com/costnative/cost-estimate-action/releases) starts with `Breaking:`.

Releases are tagged `vX.Y.Z`, with no moving major tag. Reference a release by its full commit SHA,
with the tag in a comment as above, so the code your workflow runs cannot change under it. The notes of
each release end with that line. The commit of a tag also comes from
`git ls-remote https://github.com/costnative/cost-estimate-action 'refs/tags/vX.Y.Z^{}'`. Without the
`^{}` Git prints the id of the tag itself, which is not the commit.

## Support

Questions, bugs, ideas and vulnerabilities all go to <https://costnative.com/contact>. Name the version you
use and the message you saw, and leave out tokens. [SECURITY.md](https://github.com/costnative/cost-estimate-action/blob/main/SECURITY.md)
says what else a vulnerability report needs.

## Documentation for AI agents

The documentation is Markdown too. The guide to this package is
<https://docs.costnative.com/developers/cost-estimate-action.md>, and <https://docs.costnative.com/llms.txt> is where an
agent starts. Every guide is Markdown at its address with `.md` at the end, and
<https://docs.costnative.com/llms-full.txt> holds them all in one file to search.

## License

Apache-2.0, see [LICENSE](LICENSE). The test fixtures from Infracost are Apache-2.0 too, as
`tests/fixtures/NOTICE.md` records.
