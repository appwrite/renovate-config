#!/usr/bin/env bash
# Merges a Renovate PR once CI passed on its head commit and someone approved that commit.
#
#   automerge.sh org <owner>                 every open Renovate PR in one org; GH_TOKEN is that org's app token
#   automerge.sh pr <owner/name> <number>    one PR
#
# DRY_RUN=true logs what would merge and merges nothing. REPOSITORIES, a comma-separated
# owner/name list, limits an org run to those repositories.
set -euo pipefail

# The Renovate app, as a PR's author login and as a search qualifier.
AUTHOR='renovate-appwrite[bot]'
SEARCH_AUTHOR='app/renovate-appwrite'
# The review bot. Its GitHub App was renamed from hansi-codes to appwrite, and its check run from Hansi to Appwrite.
BOTS='appwrite[bot] hansi-codes[bot]'
BOT_APPS='appwrite hansi-codes'
BOT_CHECKS='Appwrite Hansi'
# Review apps whose check runs are verdicts, not CI: a maintainer's approval stands even when one of them fails.
REVIEW_APPS='appwrite hansi-codes tenki-reviewer'
# The verify workflow's detection job: it passes even when it finds nothing to build.
VERIFY_DETECT='detect projects'
# Renovate titles a major update "to v7" and a group of them "(major)"; other updates name a full version.
MAJOR_TITLE=' to v[0-9]+( \[[Ss][Ee][Cc][Uu][Rr][Ii][Tt][Yy]\])?$|\(major\)'

here=$(dirname "$0")
dry=${DRY_RUN:-false}

contains() {
  case " $1 " in
    *" $2 "*) return 0 ;;
    *) return 1 ;;
  esac
}

org() {
  local owner=$1 covered prs repository number

  covered=$("$here/repositories.sh" list | tr '\n' ' ')
  prs=$(gh search prs --owner "$owner" --author "$SEARCH_AUTHOR" --state open --limit 1000 \
    --json repository,number --jq '.[] | "\(.repository.nameWithOwner) \(.number)"')

  while read -r repository number; do
    [ -n "$repository" ] || continue
    if [ -n "${REPOSITORIES:-}" ] && ! contains "$(tr ',' ' ' <<< "$REPOSITORIES")" "$repository"; then
      continue
    fi
    if ! contains "$covered" "$repository"; then
      echo "$repository#$number: skip, repository is not covered by Renovate (excluded, archived, fork or split mirror)"
      continue
    fi
    # A separate process, so set -e still applies inside and one broken PR does not stop the rest.
    if ! "$0" pr "$repository" "$number"; then
      echo "::warning::$repository#$number: could not be evaluated"
    fi
  done <<< "$prs"
}

pr() {
  local repository=$1 number=$2 log="$1#$2"
  local pull sha runs checks statuses ci pending unsuccessful status contexts reviews blocked approver login permission verdict method major=false

  pull=$(gh api "repos/$repository/pulls/$number")
  sha=$(jq -r '.head.sha' <<< "$pull")

  if [ "$(jq -r '.user.login' <<< "$pull")" != "$AUTHOR" ]; then
    echo "$log: skip, not authored by $AUTHOR"; return
  fi
  if [ "$(jq -r '.state' <<< "$pull")" != 'open' ]; then
    echo "$log: skip, not open"; return
  fi
  if [ "$(jq -r '.draft' <<< "$pull")" = 'true' ]; then
    echo "$log: skip, draft"; return
  fi
  case "$(jq -r '.mergeable' <<< "$pull")" in
    true) ;;
    false) echo "$log: skip, has conflicts"; return ;;
    *) echo "$log: skip, mergeability not computed yet"; return ;;
  esac

  runs=$(gh api --paginate --slurp "repos/$repository/commits/$sha/check-runs?per_page=100" | jq '[.[].check_runs[]]')
  statuses=$(gh api "repos/$repository/commits/$sha/status")
  checks=$(jq --arg apps "$REVIEW_APPS" '[.[] | select(.app.slug as $slug | $apps | split(" ") | index($slug) | not)]' <<< "$runs")
  # Skipped checks and verify's detection ran nothing, so they do not show that CI exists.
  ci=$(($(jq --arg detect "$VERIFY_DETECT" '[.[] | select(.conclusion != "skipped" and .name != $detect and (.name | endswith(" / " + $detect) | not))] | length' <<< "$checks") + $(jq '.total_count' <<< "$statuses")))
  pending=$(jq -r '[.[] | select(.status != "completed") | .name] | if length > 3 then "\(length) checks, including \(.[:3] | join(", "))" else join(", ") end' <<< "$checks")
  unsuccessful=$(jq -r '[.[] | select(.status == "completed" and (.conclusion as $c | ["success", "skipped", "neutral"] | index($c) | not)) | "\(.name) (\(.conclusion))"] | join(", ")' <<< "$checks")
  status=$(jq -r 'if .total_count == 0 then "success" else .state end' <<< "$statuses")

  if [ "$ci" -eq 0 ]; then
    echo "$log: skip, repository has no CI on ${sha:0:7}"; return
  fi
  if [ -n "$pending" ]; then
    echo "$log: skip, checks pending: $pending"; return
  fi
  if [ -n "$unsuccessful" ]; then
    echo "$log: skip, checks failed: $unsuccessful"; return
  fi
  if [ "$status" != 'success' ]; then
    contexts=$(jq -r --arg state "$status" '[.statuses[] | select(.state == $state or ($state == "failure" and .state == "error")) | .context] | unique | join(", ")' <<< "$statuses")
    echo "$log: skip, ${contexts:-commit} status is $status"; return
  fi

  reviews=$(gh api --paginate --slurp "repos/$repository/pulls/$number/reviews?per_page=100" | jq '[.[][]]')
  # A reviewer's standing verdict is their latest approval, change request or dismissal; comments do not change it.
  # The review bot's logins are one reviewer, and every review of its is a verdict, so its latest one stands.
  blocked=$(jq -r --arg bots "$BOTS" '($bots | split(" ")) as $bots
    | [.[] | (.user.login as $login | $bots | index($login) != null) as $bot
      | select(.state == "APPROVED" or .state == "CHANGES_REQUESTED" or .state == "DISMISSED" or ($bot and .state == "COMMENTED"))
      | .reviewer = (if $bot then $bots[0] else .user.login end)]
    | group_by(.reviewer) | map(last | select(.state == "CHANGES_REQUESTED") | .reviewer) | join(", ")' <<< "$reviews")
  if [ -n "$blocked" ]; then
    echo "$log: skip, changes requested by $blocked"; return
  fi

  # Green CI doesn't show a major upgrade is safe to ship, so the bot's verdict isn't enough.
  if [[ "$(jq -r '.title' <<< "$pull")" =~ $MAJOR_TITLE ]]; then
    major=true
  fi
  approver=''
  if [ "$major" = 'false' ]; then
    approver=$(jq -r --arg sha "$sha" --arg bots "$BOTS" '[.[] | select(.state == "APPROVED" and .commit_id == $sha and (.user.login as $login | $bots | split(" ") | index($login)))] | first | .user.login // ""' <<< "$reviews")
  fi
  if [ -z "$approver" ]; then
    for login in $(jq -r --arg sha "$sha" '[.[] | select(.state == "APPROVED" and .commit_id == $sha and .user.type == "User") | .user.login] | unique | .[]' <<< "$reviews"); do
      permission=$(gh api "repos/$repository/collaborators/$login/permission" --jq '.permission' || echo 'none')
      if [ "$permission" = 'admin' ] || [ "$permission" = 'write' ]; then
        approver=$login
        break
      fi
    done
  fi
  if [ -z "$approver" ] && [ "$major" = 'true' ]; then
    echo "$log: skip, major update needs a maintainer's approval on ${sha:0:7}"; return
  fi
  if [ -z "$approver" ]; then
    # GitHub lists the newest check run first, and a commit can carry one under each name, so the newest id wins.
    verdict=$(jq -r --arg apps "$BOT_APPS" --arg names "$BOT_CHECKS" '[.[] | select((.name as $name | $names | split(" ") | index($name)) and .status == "completed" and (.app.slug as $slug | $apps | split(" ") | index($slug)))] | sort_by(.id) | last | .output.title // ""' <<< "$runs")
    if [[ "$verdict" == 'Tier S'* ]]; then
      approver="review bot Tier S"
    fi
  fi
  if [ -z "$approver" ]; then
    echo "$log: skip, ${sha:0:7} is not approved by the review bot or a maintainer${verdict:+ (review bot: $verdict)}"; return
  fi

  method=$(merge_method "$repository" "$(jq -r '.base.ref' <<< "$pull")")
  if [ -z "$method" ]; then
    echo "::warning::$log: no merge method is allowed"; return
  fi

  if [ "$dry" = 'true' ]; then
    echo "$log: would merge ${sha:0:7} ($method), CI green ($ci checks), approved by $approver"; return
  fi
  if gh pr merge "$number" --repo "$repository" "--$method" --match-head-commit "$sha"; then
    echo "$log: merged ${sha:0:7} ($method), CI green ($ci checks), approved by $approver"
  else
    echo "::warning::$log: merge of ${sha:0:7} ($method) was refused"
  fi
}

# Squash if allowed, else merge, else rebase, honouring both repository settings and branch rulesets.
merge_method() {
  local repository=$1 branch=$2 settings rules method
  # GraphQL, because the REST repository omits the allow_*_merge settings for tokens without admin access.
  settings=$(gh repo view "$repository" --json squashMergeAllowed,mergeCommitAllowed,rebaseMergeAllowed --jq '[
    (select(.squashMergeAllowed) | "squash"),
    (select(.mergeCommitAllowed) | "merge"),
    (select(.rebaseMergeAllowed) | "rebase")
  ] | join(" ")')
  if ! rules=$(gh api "repos/$repository/rules/branches/$branch" --jq '[.[] | select(.type == "pull_request") | .parameters.allowed_merge_methods // empty]'); then
    # A private repository on a plan without rulesets has no rules to honour; anything else fails the PR's evaluation.
    [[ "$rules" == *'Upgrade to GitHub Pro'* ]] || return 1
    rules='[]'
  fi
  for method in squash merge rebase; do
    if contains "$settings" "$method" && jq -e --arg method "$method" 'all(.[]; index($method))' <<< "$rules" > /dev/null; then
      echo "$method"
      return
    fi
  done
}

case "${1:-}" in
  org) org "$2" ;;
  pr) pr "$2" "$3" ;;
  *) echo "usage: $0 org <owner> | pr <owner/name> <number>" >&2; exit 2 ;;
esac
