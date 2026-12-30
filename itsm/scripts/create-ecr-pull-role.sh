#!/usr/bin/env bash
# Creates (or updates) the IAM role that the demo reset assumes to pull the ITSM
# images: read-only, the two ITSM repositories only. The role of the cluster nodes
# may assume it; that role itself is not changed.
# Usage: AWS_PROFILE=... bash itsm/scripts/create-ecr-pull-role.sh [--dry-run]
set -euo pipefail

export AWS_REGION="${AWS_REGION:-ap-southeast-1}"
ROLE="${ROLE:-tfo-itsm-ecr-pull}" # dbFresh.ecrRole in helm/tfo-itsm
NODE_ROLE="${NODE_ROLE:-tfo-ec2-role}"

NODE_ROLE_ARN="$(aws iam get-role --role-name "${NODE_ROLE}" --query Role.Arn --output text)"
ACCOUNT="$(cut -d: -f5 <<<"${NODE_ROLE_ARN}")"
REPOSITORY="arn:aws:ecr:${AWS_REGION}:${ACCOUNT}:repository/telemetryflow"

TRUST="$(cat <<JSON
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"${NODE_ROLE_ARN}"},"Action":"sts:AssumeRole"}]}
JSON
)"
POLICY="$(cat <<JSON
{"Version":"2012-10-17","Statement":[
  {"Effect":"Allow","Action":"ecr:GetAuthorizationToken","Resource":"*"},
  {"Effect":"Allow","Action":["ecr:BatchGetImage","ecr:GetDownloadUrlForLayer","ecr:BatchCheckLayerAvailability"],
   "Resource":["${REPOSITORY}/telemetryflow-itsm","${REPOSITORY}/telemetryflow-itsm-viz"]}
]}
JSON
)"

if [[ "${1:-}" == "--dry-run" ]]; then
  printf 'role %s\ntrust %s\npolicy %s\n' "${ROLE}" "${TRUST}" "${POLICY}"
  exit 0
fi

if aws iam get-role --role-name "${ROLE}" >/dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "${ROLE}" --policy-document "${TRUST}"
else
  aws iam create-role --role-name "${ROLE}" --assume-role-policy-document "${TRUST}" \
    --description "Pull the TelemetryFlow ITSM images (demo reset)" >/dev/null
fi
aws iam put-role-policy --role-name "${ROLE}" --policy-name ecr-pull --policy-document "${POLICY}"
echo "Ready: $(aws iam get-role --role-name "${ROLE}" --query Role.Arn --output text), assumed by ${NODE_ROLE}."
