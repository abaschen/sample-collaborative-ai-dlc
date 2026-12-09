#!/usr/bin/env bash
# Connectivity checklist for network_profile = "private", run with VPC
# Reachability Analyzer and Network Access Analyzer against a deployed stack.
#
# Reads the `private_network` Terraform output, finds the network interfaces
# behind each component, creates one Network Insights path per checklist item,
# analyzes it, and prints PASS or FAIL against the expected result. Items that
# must be reachable and items that must NOT be (the internet) are both checked.
#
# Usage:
#   scripts/private-network-reachability.sh            # run the checklist
#   scripts/private-network-reachability.sh --keep     # keep the paths and
#                                                       # analyses for the console
#
# Requires: AWS CLI v2, jq, terraform (initialized in terraform/), and the
# permissions listed in docs/getting-started/private-network-checklist.md.
# Reachability Analyzer charges per analysis; this script runs about 20.
#
# Static analysis only: a PASS proves routes, security groups, NACLs and
# endpoint placement allow the packet. It does not prove DNS resolves to the
# endpoint, that TLS succeeds, or that the endpoint policy allows the call.
# The checklist covers those with manual checks.

set -euo pipefail

KEEP=false
[[ "${1:-}" == "--keep" ]] && KEEP=true

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="$REPO_ROOT/terraform"
TAG="aidlc-private-network-checklist"

out="$(terraform -chdir="$TF_DIR" output -json private_network)"
if [[ "$(jq -r '.enabled' <<<"$out")" != "true" ]]; then
  echo "private_network output is not enabled: this deployment does not use network_profile = \"private\"." >&2
  exit 2
fi

field() { jq -r "$1 // empty" <<<"$out"; }

ONPREM_GATEWAY="$(field '.onprem_gateway_id')" # vgw-... or tgw-attach-...
ALB_NAME="$(field '.private_ingress_alb_name')"
RESOLVER_IPS="$(field '.resolver_inbound_ips[]?')"
declare -A SG=(
  [lambda]="$(field '.security_group_ids.lambda')"
  [yjs]="$(field '.security_group_ids.yjs')"
  [neptune]="$(field '.security_group_ids.neptune')"
  [agentcore]="$(field '.security_group_ids.agentcore')"
)

# First network interface in a security group, or by description.
eni_by_sg() {
  aws ec2 describe-network-interfaces --filters "Name=group-id,Values=$1" \
    --query 'NetworkInterfaces[0].NetworkInterfaceId' --output text
}
eni_by_description() {
  aws ec2 describe-network-interfaces --filters "Name=description,Values=$1" \
    --query 'NetworkInterfaces[0].NetworkInterfaceId' --output text
}
eni_by_ip() {
  aws ec2 describe-network-interfaces --filters "Name=addresses.private-ip-address,Values=$1" \
    --query 'NetworkInterfaces[0].NetworkInterfaceId' --output text
}

results=()
paths=()
failures=0

# check <label> <expect:yes|no> <source> <destination|-> <protocol> <port> [destination-ip]
check() {
  local label="$1" expect="$2" source="$3" destination="$4" protocol="$5" port="$6" dest_ip="${7:-}"
  if [[ -z "$source" || "$source" == "None" || ( "$destination" != "-" && ( -z "$destination" || "$destination" == "None" ) ) ]]; then
    results+=("SKIP | $label | a component was not found (no running task or ENI yet?)")
    return
  fi
  local args=(--source "$source" --protocol "$protocol" --destination-port "$port"
    --tag-specifications "ResourceType=network-insights-path,Tags=[{Key=Name,Value=$TAG}]")
  [[ "$destination" != "-" ]] && args+=(--destination "$destination")
  [[ -n "$dest_ip" ]] && args+=(--destination-ip "$dest_ip")
  local path_id analysis_id status reachable explanation
  path_id="$(aws ec2 create-network-insights-path "${args[@]}" --query 'NetworkInsightsPath.NetworkInsightsPathId' --output text)"
  paths+=("$path_id")
  analysis_id="$(aws ec2 start-network-insights-analysis --network-insights-path-id "$path_id" \
    --query 'NetworkInsightsAnalysis.NetworkInsightsAnalysisId' --output text)"
  while :; do
    status="$(aws ec2 describe-network-insights-analyses --network-insights-analysis-ids "$analysis_id" \
      --query 'NetworkInsightsAnalyses[0].Status' --output text)"
    [[ "$status" != "running" ]] && break
    sleep 5
  done
  reachable="$(aws ec2 describe-network-insights-analyses --network-insights-analysis-ids "$analysis_id" \
    --query 'NetworkInsightsAnalyses[0].NetworkPathFound' --output text)"
  explanation="$(aws ec2 describe-network-insights-analyses --network-insights-analysis-ids "$analysis_id" \
    --query 'NetworkInsightsAnalyses[0].Explanations[0].ExplanationCode' --output text)"
  local got=no
  [[ "$reachable" == "True" ]] && got=yes
  if [[ "$status" != "succeeded" ]]; then
    results+=("FAIL | $label | analysis $status ($analysis_id)")
    failures=$((failures + 1))
  elif [[ "$got" == "$expect" ]]; then
    results+=("PASS | $label | expected reachable=$expect ($analysis_id)")
  else
    results+=("FAIL | $label | expected reachable=$expect, got $got: $explanation ($analysis_id)")
    failures=$((failures + 1))
  fi
}

ALB_ENI="$(eni_by_description "ELB app/$ALB_NAME/*")"
LAMBDA_ENI="$(eni_by_sg "${SG[lambda]}")"
YJS_ENI="$(eni_by_sg "${SG[yjs]}")"
NEPTUNE_ENI="$(eni_by_sg "${SG[neptune]}")"
AGENTCORE_ENI="$(eni_by_sg "${SG[agentcore]}")"

# 1. On premises -> application and DNS.
check "on-prem -> private ingress ALB :443" yes "$ONPREM_GATEWAY" "$ALB_ENI" tcp 443
for ip in $RESOLVER_IPS; do
  resolver_eni="$(eni_by_ip "$ip")"
  check "on-prem -> Resolver inbound $ip :53/udp" yes "$ONPREM_GATEWAY" "$resolver_eni" udp 53
  check "on-prem -> Resolver inbound $ip :53/tcp" yes "$ONPREM_GATEWAY" "$resolver_eni" tcp 53
done

# 2. Ingress ALB -> its three backends.
check "ALB -> S3 interface endpoint :443 (SPA)" yes "$ALB_ENI" "$(field '.interface_endpoint_ids.s3')" tcp 443
check "ALB -> execute-api endpoint :443 (REST)" yes "$ALB_ENI" "$(field '.interface_endpoint_ids["execute-api"]')" tcp 443
check "ALB -> Yjs task :1234" yes "$ALB_ENI" "$YJS_ENI" tcp 1234

# 3. Workloads -> AWS APIs through interface endpoints.
for service in $(jq -r '.interface_endpoint_ids | keys[]' <<<"$out"); do
  endpoint="$(jq -r --arg s "$service" '.interface_endpoint_ids[$s]' <<<"$out")"
  check "Lambda -> $service endpoint :443" yes "$LAMBDA_ENI" "$endpoint" tcp 443
done
for service in bedrock-agentcore bedrock-runtime logs ecr.api ecr.dkr sts lambda; do
  endpoint="$(jq -r --arg s "$service" '.interface_endpoint_ids[$s] // empty' <<<"$out")"
  [[ -n "$endpoint" ]] && check "AgentCore -> $service endpoint :443" yes "$AGENTCORE_ENI" "$endpoint" tcp 443
done
check "Lambda -> Neptune :8182" yes "$LAMBDA_ENI" "$NEPTUNE_ENI" tcp 8182
for service in ecr.api ecr.dkr logs ssm lambda; do
  endpoint="$(jq -r --arg s "$service" '.interface_endpoint_ids[$s] // empty' <<<"$out")"
  [[ -n "$endpoint" ]] && check "Yjs -> $service endpoint :443" yes "$YJS_ENI" "$endpoint" tcp 443
done

# 4. Negative checks: nothing reaches the internet.
check "Lambda -/-> internet 1.1.1.1:443" no "$LAMBDA_ENI" - tcp 443 1.1.1.1
check "AgentCore -/-> internet 1.1.1.1:443" no "$AGENTCORE_ENI" - tcp 443 1.1.1.1
check "Yjs -/-> internet 1.1.1.1:443" no "$YJS_ENI" - tcp 443 1.1.1.1

# 5. Network Access Analyzer: any path to or from an internet or NAT gateway.
scope_id="$(aws ec2 create-network-insights-access-scope \
  --match-paths '[{"Destination":{"ResourceStatement":{"ResourceTypes":["AWS::EC2::InternetGateway","AWS::EC2::NatGateway"]}}},{"Source":{"ResourceStatement":{"ResourceTypes":["AWS::EC2::InternetGateway"]}}}]' \
  --tag-specifications "ResourceType=network-insights-access-scope,Tags=[{Key=Name,Value=$TAG}]" \
  --query 'NetworkInsightsAccessScope.NetworkInsightsAccessScopeId' --output text)"
scope_analysis="$(aws ec2 start-network-insights-access-scope-analysis --network-insights-access-scope-id "$scope_id" \
  --query 'NetworkInsightsAccessScopeAnalysis.NetworkInsightsAccessScopeAnalysisId' --output text)"
while :; do
  status="$(aws ec2 describe-network-insights-access-scope-analyses --network-insights-access-scope-analysis-ids "$scope_analysis" \
    --query 'NetworkInsightsAccessScopeAnalyses[0].Status' --output text)"
  [[ "$status" != "running" ]] && break
  sleep 10
done
findings="$(aws ec2 describe-network-insights-access-scope-analyses --network-insights-access-scope-analysis-ids "$scope_analysis" \
  --query 'NetworkInsightsAccessScopeAnalyses[0].FindingsFound' --output text)"
if [[ "$status" == "succeeded" && "$findings" == "false" ]]; then
  results+=("PASS | Network Access Analyzer: no path to or from an internet or NAT gateway | $scope_analysis")
else
  results+=("FAIL | Network Access Analyzer: status=$status findings=$findings | $scope_analysis")
  failures=$((failures + 1))
fi

printf '\n%s\n' "Result | Check | Detail"
printf '%s\n' "${results[@]}"

if ! $KEEP; then
  for p in "${paths[@]}"; do
    for a in $(aws ec2 describe-network-insights-analyses --network-insights-path-id "$p" --query 'NetworkInsightsAnalyses[].NetworkInsightsAnalysisId' --output text); do
      aws ec2 delete-network-insights-analysis --network-insights-analysis-id "$a" >/dev/null
    done
    aws ec2 delete-network-insights-path --network-insights-path-id "$p" >/dev/null
  done
  aws ec2 delete-network-insights-access-scope-analysis --network-insights-access-scope-analysis-id "$scope_analysis" >/dev/null
  aws ec2 delete-network-insights-access-scope --network-insights-access-scope-id "$scope_id" >/dev/null
fi

exit $((failures > 0))
