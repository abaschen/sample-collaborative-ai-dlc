# Private network connectivity checklist

Run this after every apply of a [private profile](private-network.md) deployment
and after any change on the network team's side (Direct Connect, transit gateway
route tables, DNS forwarding). Items marked **RA** are checked by
[VPC Reachability Analyzer](https://docs.aws.amazon.com/vpc/latest/reachability/what-is-reachability-analyzer.html),
**NAA** by [Network Access Analyzer](https://docs.aws.amazon.com/vpc/latest/network-access-analyzer/what-is-network-access-analyzer.html),
both run by the script below. Items marked **manual** are not network paths:
Reachability Analyzer reads routes, security groups, network ACLs and endpoint
placement, not DNS answers, TLS or endpoint policies.

```bash
scripts/private-network-reachability.sh          # prints PASS / FAIL / SKIP per item, cleans up
scripts/private-network-reachability.sh --keep   # keeps the paths to inspect hops in the console
```

The script reads the `private_network` Terraform output and needs `ec2:CreateNetworkInsightsPath`,
`ec2:StartNetworkInsightsAnalysis`, `ec2:CreateNetworkInsightsAccessScope`,
`ec2:StartNetworkInsightsAccessScopeAnalysis`, the matching `Describe*` and `Delete*`
actions, and the read permissions Reachability Analyzer itself needs
([required API permissions](https://docs.aws.amazon.com/vpc/latest/reachability/security_iam_required-API-permissions.html)).
Each analysis is billed; a full run is about 40 for the default endpoint list.
A component with no network interface yet (no Yjs task running, AgentCore runtime
never invoked) is reported as SKIP: start one and run again.

## 1. Nothing reaches the internet

| #   | Check                                                                                                                                        | Expected                        | How                                                                                                                                                                    |
| --- | -------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1.1 | Any path from a VPC resource to an internet or NAT gateway, or from an internet gateway into the VPC                                         | no finding                      | NAA scope, by the script                                                                                                                                               |
| 1.2 | Lambda ENI → `1.1.1.1:443`                                                                                                                   | not reachable                   | RA, by the script                                                                                                                                                      |
| 1.3 | AgentCore runtime ENI → `1.1.1.1:443`                                                                                                        | not reachable                   | RA, by the script                                                                                                                                                      |
| 1.4 | Yjs task ENI → `1.1.1.1:443`                                                                                                                 | not reachable                   | RA, by the script                                                                                                                                                      |
| 1.5 | Routes propagated from on premises contain no `0.0.0.0/0` (or it is the sanctioned proxy path, documented)                                   | as agreed with the network team | manual: `aws ec2 describe-route-tables --filters Name=vpc-id,Values=<vpc>` and look at `Origin = EnableVgwRoutePropagation` routes, or the transit gateway route table |
| 1.6 | `terraform plan` shows no `aws_internet_gateway`, `aws_nat_gateway`, `aws_eip`, CloudFront distribution or `0.0.0.0/0` security group egress | none                            | `terraform test -filter=tests/private-network.tftest.hcl`, and read the plan                                                                                           |

Network Access Analyzer stops at the VPC boundary. If on premises advertises a
default route, 1.2 to 1.4 can still pass while traffic leaves through the
corporate network: that is why 1.5 is a separate item.

## 2. On premises reaches the application

| #   | Check                                                                                                                                        | Expected           | How                                                                                                     |
| --- | -------------------------------------------------------------------------------------------------------------------------------------------- | ------------------ | ------------------------------------------------------------------------------------------------------- |
| 2.1 | Virtual private gateway (or transit gateway attachment) → private ingress ALB ENI `:443/tcp`                                                 | reachable          | RA, by the script                                                                                       |
| 2.2 | Gateway → each Resolver inbound endpoint IP `:53/udp` and `:53/tcp`                                                                          | reachable          | RA, by the script                                                                                       |
| 2.3 | Direct Connect gateway association advertises the VPC CIDR; BGP session up                                                                   | `associated`, `up` | manual: `aws directconnect describe-direct-connect-gateway-associations`, `describe-virtual-interfaces` |
| 2.4 | From an on-premises host, `app_domain` resolves to the ALB's private IPs                                                                     | private IPs only   | manual: `nslookup <app_domain>`                                                                         |
| 2.5 | From an on-premises host, `cognito-idp.<region>.amazonaws.com` resolves to the `cognito-idp` endpoint's private IPs                          | private IPs only   | manual: forward the name to the Resolver inbound endpoint, then `nslookup`                              |
| 2.6 | `https://<app_domain>/` returns the SPA, a deep link (`/projects/x`) returns it too, `/api/...` without a token returns 401 from API Gateway | 200, 200, 401      | manual: `curl` from on premises                                                                         |
| 2.7 | The certificate presented is the one in `private_ingress_certificate_arn` and the client trusts it                                           | valid chain        | manual: `openssl s_client -connect <app_domain>:443`                                                    |

## 3. The ingress ALB reaches its backends

| #   | Check                                               | Expected                      | How                                                  |
| --- | --------------------------------------------------- | ----------------------------- | ---------------------------------------------------- |
| 3.1 | ALB ENI → S3 interface endpoint `:443`              | reachable                     | RA, by the script                                    |
| 3.2 | ALB ENI → `execute-api` interface endpoint `:443`   | reachable                     | RA, by the script                                    |
| 3.3 | ALB ENI → Yjs task `:1234`                          | reachable                     | RA, by the script                                    |
| 3.4 | All three target groups healthy                     | `healthy`                     | manual: `aws elbv2 describe-target-health`           |
| 3.5 | The REST API resource policy denies other endpoints | 403 from another VPC endpoint | manual: call through a second `execute-api` endpoint |

## 4. Workloads reach AWS APIs through endpoints

| #   | Check                                                                                                                | Expected                                                                | How                                                                                                                                                       |
| --- | -------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 4.1 | Lambda ENI → every interface endpoint `:443`                                                                         | reachable                                                               | RA, by the script (one path per endpoint)                                                                                                                 |
| 4.2 | AgentCore runtime ENI → `bedrock-agentcore`, `bedrock-runtime`, `logs`, `ecr.api`, `ecr.dkr`, `sts`, `lambda` `:443` | reachable                                                               | RA, by the script                                                                                                                                         |
| 4.3 | Yjs task ENI → `ecr.api`, `ecr.dkr`, `logs`, `ssm`, `lambda` `:443`                                                  | reachable                                                               | RA, by the script                                                                                                                                         |
| 4.4 | Lambda ENI → Neptune `:8182`                                                                                         | reachable                                                               | RA, by the script                                                                                                                                         |
| 4.5 | S3 and DynamoDB traffic uses the gateway endpoints                                                                   | `vpce-` route with the service prefix list in every private route table | manual: `describe-route-tables`                                                                                                                           |
| 4.6 | Inside the VPC, each service name resolves to its endpoint                                                           | private IPs                                                             | manual: `dig` from a task, or a Lambda test event that resolves names                                                                                     |
| 4.7 | The Cognito JWKS is published: `aws ssm get-parameter --name <private_network.cognito_jwks_parameter>`               | two RSA keys; Yjs logs "Preloaded the published Cognito JWKS"           | manual, run [`scripts/private-network-publish-jwks.sh`](private-network.md#token-checks-without-internet) first; without it every Yjs upgrade returns 401 |
| 4.8 | An intent runs end to end with Claude Code in IAM mode                                                               | completes                                                               | manual, the [first intent](first-intent.md) walkthrough                                                                                                   |

## 5. SaaS paths, if any

| #   | Check                                                                                                   | Expected            | How                                                                                                                  |
| --- | ------------------------------------------------------------------------------------------------------- | ------------------- | -------------------------------------------------------------------------------------------------------------------- |
| 5.1 | Workload ENI → the provider's PrivateLink endpoint (for example Snowflake) `:443`                       | reachable           | RA: `aws ec2 create-network-insights-path --source <eni> --destination <vpce> --protocol tcp --destination-port 443` |
| 5.2 | Workload ENI → corporate proxy IP:port                                                                  | reachable           | RA with `--destination-ip <proxy ip>` and the gateway as the last hop                                                |
| 5.3 | The proxy allows only the approved FQDNs (`graph.microsoft.com`, `login.microsoftonline.com` for Teams) | other hosts refused | manual, on the proxy                                                                                                 |
