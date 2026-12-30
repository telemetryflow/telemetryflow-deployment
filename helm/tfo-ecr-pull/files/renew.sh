#!/bin/sh
# Assumes ROLE, gets an ECR pull token and stores it in every SECRETS entry (namespace/name).
set -eu
account="${REGISTRY%%.*}"
region="$(echo "$REGISTRY" | cut -d. -f4)"
export AWS_REGION="$region" AWS_DEFAULT_REGION="$region"

keys="$(aws sts assume-role --role-arn "arn:aws:iam::${account}:role/${ROLE}" --role-session-name tfo-ecr-pull \
  --duration-seconds 3600 --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)"
AWS_ACCESS_KEY_ID="$(echo "$keys" | cut -f1)"
AWS_SECRET_ACCESS_KEY="$(echo "$keys" | cut -f2)"
AWS_SESSION_TOKEN="$(echo "$keys" | cut -f3)"
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN

auth="$(aws ecr get-authorization-token --query 'authorizationData[0].authorizationToken' --output text)"
[ "${#auth}" -gt 500 ] || { echo "no ECR token" >&2; exit 1; }
config="$(printf '{"auths":{"%s":{"auth":"%s"}}}' "$REGISTRY" "$auth" | base64 | tr -d '\n')"

failed=0
for entry in $SECRETS; do
  namespace="${entry%%/*}"
  name="${entry##*/}"
  # Written in the name of helm with its own labels, so that the next `helm upgrade`
  # of the release finds no field owned by someone else.
  if current="$(kubectl get secret "$name" -n "$namespace" -o json)" &&
    echo "$current" | CONFIG="$config" jq '{apiVersion, kind, type,
      metadata: ({name: .metadata.name, namespace: .metadata.namespace, labels: .metadata.labels, annotations: .metadata.annotations} | with_entries(select(.value != null))),
      data: {".dockerconfigjson": env.CONFIG}}' |
    kubectl apply --server-side --force-conflicts --field-manager=helm -f - >/dev/null; then
    echo "renewed $entry"
  else
    echo "FAILED $entry" >&2
    failed=1
  fi
done
exit "$failed"
