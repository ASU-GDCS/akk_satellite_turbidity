#!/usr/bin/env bash
# Post a message to Slack with a link to this CircleCI workflow.
# Needs SLACK_WEBHOOK_URL. A missing webhook or failed post never fails the job.
set -uo pipefail

if [[ -z "${SLACK_WEBHOOK_URL:-}" ]]; then
  echo "SLACK_WEBHOOK_URL is not set; no alert sent."
  exit 0
fi
link="https://app.circleci.com/pipelines/workflows/${CIRCLE_WORKFLOW_ID:-}"
# curl's own errors are hidden because they can contain the webhook address, and logs are public
if jq -n --arg text "$1 ${link}" '{text: $text}' |
  curl -fsS -m 20 -o /dev/null -H 'Content-Type: application/json' -d @- "${SLACK_WEBHOOK_URL}" 2>/dev/null; then
  echo "Slack alert sent."
else
  echo "Slack alert failed; this does not affect the update."
fi
exit 0
