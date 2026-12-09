#!/usr/bin/env bash
# Publish the Cognito user pool's JWKS for network_profile = "private".
#
# The Yjs server and the WebSocket authorizer verify Cognito ID tokens inside
# the VPC. With no internet route they cannot download the pool's JWKS, so this
# script downloads it from a host that can reach it (the deployer, usually
# through the corporate proxy: curl honours HTTPS_PROXY), stores it in the SSM
# parameter Terraform created, and restarts the Yjs tasks so they read it. The
# WebSocket authorizer picks it up within a minute without a restart.
#
# Run it after the first apply, and again if Cognito ever rotates the pool's
# signing keys (tokens signed with an unknown key are rejected until then).
#
# Usage:
#   scripts/private-network-publish-jwks.sh
#
# Requires: AWS CLI v2, curl, jq, terraform (initialized in terraform/).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="$REPO_ROOT/terraform"

tf_output() { terraform -chdir="$TF_DIR" output -raw "$1"; }

parameter="$(terraform -chdir="$TF_DIR" output -json private_network | jq -r '.cognito_jwks_parameter // empty')"
if [[ -z "$parameter" ]]; then
  echo "private_network.cognito_jwks_parameter is empty: this deployment does not use network_profile = \"private\"." >&2
  exit 2
fi

user_pool_id="$(tf_output user_pool_id)"
region="${user_pool_id%%_*}"
url="https://cognito-idp.${region}.amazonaws.com/${user_pool_id}/.well-known/jwks.json"

jwks="$(curl --fail --silent --show-error --max-time 20 "$url")"
# Keep only the public key fields and refuse anything that is not an RSA JWKS.
jwks="$(jq -ce '
  if (.keys | type) == "array" and (.keys | length) > 0
     and all(.keys[]; .kty == "RSA" and (.kid | type) == "string" and (.n | type) == "string" and (.e | type) == "string")
  then {keys: [.keys[] | {kid, kty, alg, use, n, e}]}
  else error("not a Cognito JWKS")
  end' <<<"$jwks")"

aws ssm put-parameter --region "$region" --name "$parameter" --type String \
  --overwrite --value "$jwks" >/dev/null
echo "Published $(jq '.keys | length' <<<"$jwks") signing keys to $parameter"

cluster="$(tf_output ecs_cluster_name)"
service="$(tf_output yjs_ecs_service_name)"
aws ecs update-service --region "$region" --cluster "$cluster" --service "$service" \
  --force-new-deployment >/dev/null
echo "Restarting $service so the Yjs tasks read the published keys"
