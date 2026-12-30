#!/usr/bin/env bash
#
# DO NOT EDIT!!!
# Managed by GitHub Actions
#
# Finds vulnerabilities in 'trivy-results.json' (produced by a prior 'trivy' composite action
# run against this repo, without an ignorefile-suppressed CVE re-appearing -- see the header
# comment in 'action.yaml' for why "present in the scan" already means "new"), builds the Jira
# Jira payload + Slack message, and appends '.trivyignore.yaml' entries so the same
# CVE is not re-notified on the next scheduled run.
#
set -euo pipefail
shopt -s inherit_errexit # command substitutions (e.g. 'notify_value' calls below) keep '-e'

# env vars provided by the caller ('trivy-notify/action.yaml'), not by this script
: "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
: "${RUN_URL:?RUN_URL is required}"
: "${RUN_ID:?RUN_ID is required}"
: "${REPO:?REPO is required}"
: "${DEFAULT_SLACK_CHANNEL:?DEFAULT_SLACK_CHANNEL is required}"
: "${DEFAULT_SLACK_MENTION:?DEFAULT_SLACK_MENTION is required}"
: "${DEFAULT_JIRA_PROJECT:?DEFAULT_JIRA_PROJECT is required}"
: "${DEFAULT_JIRA_TEAM:?DEFAULT_JIRA_TEAM is required}"
: "${DEFAULT_JIRA_LABELS:?DEFAULT_JIRA_LABELS is required}"
: "${EVENT_NAME:?EVENT_NAME is required}"
: "${GIT_REF:?GIT_REF is required}"
: "${REPO_PRIVATE:?REPO_PRIVATE is required}"

# ---- Default branch only: 'schedule' always runs on it; anything else (PRs, feature-branch
#      pushes, tags/releases) must target it explicitly, otherwise skip all notifications ----
if [[ "${EVENT_NAME}" != "schedule" && "${GIT_REF}" != "refs/heads/${DEFAULT_BRANCH:-}" ]]; then
    echo "skipping notifications: '${EVENT_NAME}' on '${GIT_REF}' is not the default branch ('${DEFAULT_BRANCH:-unknown}')"
    echo "new_count=0" >>"${GITHUB_OUTPUT}"
    exit 0
fi

if [[ ! -f trivy-results.json ]]; then
    echo "error: trivy-results.json not found -- run the 'trivy' composite action first" >&2
    exit 1
fi

# ---- Collect distinct CVEs across all scanned targets/packages ----
jq -c '
  [ .Results[]?
    | .Target as $target
    | (.Vulnerabilities // [])[]
    | { id: .VulnerabilityID, severity: (.Severity // "UNKNOWN"), pkg_name: .PkgName,
                installed_version: (.InstalledVersion // "unknown"), fixed_version: (.FixedVersion // "n/a"),
                title: (.Title // .VulnerabilityID), target: $target }
  ]
  | group_by(.id)
  | map({
      id: .[0].id,
      severity: .[0].severity,
      title: .[0].title,
      fixed_version: .[0].fixed_version,
      packages: ([.[].pkg_name] | unique),
        package_versions: (map(.pkg_name + " v" + (.installed_version | ltrimstr("v"))) | unique),
      targets: ([.[].target] | unique)
    })
  | sort_by(. as $item | ["CRITICAL", "HIGH", "MEDIUM", "LOW", "UNKNOWN"] | index($item.severity))
' trivy-results.json >new-cves.json

NEW_COUNT="$(jq 'length' new-cves.json)"
echo "new_count=${NEW_COUNT}" >>"${GITHUB_OUTPUT}"

if [[ "${NEW_COUNT}" -eq 0 ]]; then
    echo "no new (non-ignored) vulnerabilities found"
    exit 0
fi

echo "found ${NEW_COUNT} new vulnerability/vulnerabilities"

# ---- Ignore file path: whatever the repo's own '.trivy.yaml' configures (trivy itself reads
#      the same key at scan time), falling back to trivy's own default when unset. The entries
#      themselves are written later, by 'apply-ignorefile.sh', after the Jira API call --
#      so a returned issue key (if any) can be included in the statement. ----
IGNOREFILE=".trivyignore.yaml"
if [[ -f .trivy.yaml ]]; then
    CONFIGURED_IGNOREFILE="$(yq eval '.ignorefile // ""' .trivy.yaml)"
    [[ -n "${CONFIGURED_IGNOREFILE}" ]] && IGNOREFILE="${CONFIGURED_IGNOREFILE}"
fi
echo "ignorefile=${IGNOREFILE}" >>"${GITHUB_OUTPUT}"

# ---- Per-repo notify config, falling back to org-wide defaults ----
notify_value() {
    local yq_path="$1" default_value="$2"
    local value=""
    if [[ -f .trivy.yaml ]]; then
        value="$(yq eval "${yq_path} // \"\"" .trivy.yaml 2>/dev/null || true)"
    fi
    if [[ -z "${value}" || "${value}" == "null" ]]; then
        value="${default_value}"
    fi
    echo "${value}"
}

SLACK_CHANNEL="$(notify_value '.notify.slack.channel' "${DEFAULT_SLACK_CHANNEL}")"
SLACK_MENTION="$(notify_value '.notify.slack.mention' "${DEFAULT_SLACK_MENTION}")"
JIRA_PROJECT="$(notify_value '.notify.jira.project' "${DEFAULT_JIRA_PROJECT}")"
JIRA_TEAM="$(notify_value '.notify.jira.team' "${DEFAULT_JIRA_TEAM}")"

# ---- ignore-file tracking reference: which reference(s) 'apply-ignorefile.sh' writes into each
#      suppression entry's statement. 'jira' preserves the historical behavior (Jira ticket,
#      falling back to the workflow run when no ticket was created); 'run' always uses the
#      workflow run only, even if a ticket exists; 'both' includes both when a ticket exists.
#      The default (when the repo sets no 'notify.ignorefile.reference' override) depends on the
#      calling repo's visibility: private repos default to 'jira' (there's no reason to omit a
#      direct ticket link internally); public repos default to 'run', so a public ignore file
#      never exposes an internal Jira ticket reference unless the repo explicitly opts in. ----
if [[ "${REPO_PRIVATE}" == "true" ]]; then
    IGNOREFILE_REFERENCE_DEFAULT='jira'
else
    IGNOREFILE_REFERENCE_DEFAULT='run'
fi
IGNOREFILE_REFERENCE="$(notify_value '.notify.ignorefile.reference' "${IGNOREFILE_REFERENCE_DEFAULT}")"
case "${IGNOREFILE_REFERENCE}" in
jira | run | both) ;;
*)
    echo "::warning::Invalid notify.ignorefile.reference '${IGNOREFILE_REFERENCE}' in .trivy.yaml (expected jira, run, or both); falling back to '${IGNOREFILE_REFERENCE_DEFAULT}'"
    IGNOREFILE_REFERENCE="${IGNOREFILE_REFERENCE_DEFAULT}"
    ;;
esac

JIRA_LABELS_JSON="[]"
if [[ -f .trivy.yaml ]]; then
    JIRA_LABELS_JSON="$(yq eval -o=json '.notify.jira.labels // []' .trivy.yaml 2>/dev/null || echo '[]')"
fi
if [[ "${JIRA_LABELS_JSON}" == "[]" || "${JIRA_LABELS_JSON}" == "null" ]]; then
    JIRA_LABELS_JSON="$(jq -cn --arg labels "${DEFAULT_JIRA_LABELS}" '$labels | split(",")')"
fi

PACKAGE_SUMMARY="$(jq -r '[.[].package_versions[]] | unique | join(", ")' new-cves.json)"
REPO_NAME="${REPO##*/}"
SECURITY_TITLE="[SECURITY] ${REPO_NAME}, ${PACKAGE_SUMMARY} ${NEW_COUNT} CVE(s)"
SLACK_TITLE="[SECURITY] \`${REPO_NAME}\`, \`${PACKAGE_SUMMARY}\` ${NEW_COUNT} CVE(s)"

{
    echo "slack_channel=${SLACK_CHANNEL}"
    echo "jira_project=${JIRA_PROJECT}"
    echo "ignorefile_reference=${IGNOREFILE_REFERENCE}"
    echo "jira_team=${JIRA_TEAM}"
    echo "security_title=${SECURITY_TITLE}"
    echo "slack_title=${SLACK_TITLE}"
} >>"${GITHUB_OUTPUT}"

# ---- Jira payload; 'fields' follows Jira REST v3 Create issue. The description carries run
#      metadata and CVE details. ----
JIRA_PAYLOAD="$(
    jq -cn \
        --slurpfile findings new-cves.json \
        --arg repo "${REPO}" \
        --arg run_id "${RUN_ID}" \
        --arg run_url "${RUN_URL}" \
        --arg project "${JIRA_PROJECT}" \
        --arg team "${JIRA_TEAM}" \
        --arg summary "${SECURITY_TITLE}" \
        --argjson labels "${JIRA_LABELS_JSON}" \
        'def text($value): {type: "text", text: $value};
                 ($findings[0] | map({
                     type: "listItem",
                     content: [{
                         type: "paragraph",
                         content: [text((.id + " (" + .severity + ") - " + (.packages | join(", ")) +
                             "; installed: " + (.package_versions | join(", ")) +
                             "; fixed: " + .fixed_version))]
                     }]
                 })) as $finding_items
                 | {
                         kind: "trivy-cve-batch",
                         findings: $findings[0],
                         fields: {
                             project: {key: $project},
                             issuetype: {name: "Vulnerability"},
                             parent: {key: "ENG-7620"},
                             priority: {id: "2"},
                             customfield_10034: 1,
                             summary: $summary,
                             labels: $labels,
                             customfield_10041: {value: $team},
                             description: {
                                 type: "doc",
                                 version: 1,
                                 content: [
                                     {type: "paragraph", content: [text("Repository: " + $repo)]},
                                     {type: "paragraph", content: [text("Run ID: " + $run_id)]},
                                     {type: "paragraph", content: [text("Run URL: " + $run_url)]},
                                     {type: "paragraph", content: [text("Team: " + $team)]},
                                     {type: "paragraph", content: [text("CVE count: " + (($findings[0] | length) | tostring))]},
                                     {type: "paragraph", content: [text("Findings:")]},
                                     {type: "bulletList", content: $finding_items},
                                     {
                                         type: "panel",
                                         attrs: {panelType: "warning"},
                                         content: [{
                                             type: "paragraph",
                                             content: [
                                                 {type: "text", text: "Remove the temporary Trivy exception after remediation. ",
                                                     marks: [{type: "strong"}]},
                                                 text("Remove the corresponding entry from the repository Trivy ignore file, " +
                                                     "then rerun Trivy to verify that the vulnerability is resolved without suppression.")
                                             ]
                                         }]
                                     }
                                 ]
                             }
                         }
                     }'
)"
echo "jira_payload=${JIRA_PAYLOAD}" >>"${GITHUB_OUTPUT}"

# ---- Slack summary ----
TOP_FINDINGS="$(jq -r '.[:20][] | "- \(.id) (\(.severity)) - \(.packages | join(", "))"' new-cves.json)"

{
    echo "slack_text<<TRIVY_NOTIFY_EOF"
    printf ':rotating_light: %s %s\n' "${SLACK_TITLE}" "${SLACK_MENTION}"
    printf '%s\n' "${TOP_FINDINGS}"
    echo "TRIVY_NOTIFY_EOF"
} >>"${GITHUB_OUTPUT}"
