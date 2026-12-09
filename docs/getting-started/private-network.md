# Private network profile (preview)

`network_profile = "private"` deploys the platform with no path to or from the
internet. Users on premises reach it over AWS Direct Connect, every AWS API is
called through a VPC endpoint, and nothing in the stack has a route to an
internet or NAT gateway.

> **Status: preview, planned and tested offline, not deployed.** The Terraform
> plans with mock providers (`tests/private-network.tftest.hcl`). Two parts of
> the platform still need the internet ([Not private yet](#not-private-yet)), so
> the profile refuses to plan until you set `private_profile_acknowledge_gaps = true`.

## What "private" means here

| Rule                                     | How the profile enforces it                                                                                                                                                                                               |
| ---------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| No internet ingress                      | No internet gateway, no public subnet, no CloudFront distribution. The only entry point is an **internal** Application Load Balancer whose security group admits the on-premises CIDRs only.                              |
| No internet egress                       | No NAT gateway, no Elastic IP, no `0.0.0.0/0` route. Workload security groups allow egress to the VPC CIDRs and the S3 and DynamoDB gateway prefix lists only. Every Lambda function runs in the VPC.                     |
| AWS APIs over PrivateLink                | One interface endpoint per service the platform calls, private DNS on, plus the S3 and DynamoDB gateway endpoints.                                                                                                        |
| Users arrive from on premises            | A virtual private gateway, associated with your Direct Connect gateway, propagates on-premises routes. Or attach an existing transit gateway. A Route 53 Resolver inbound endpoint takes forwarded DNS queries.           |
| SaaS only where the network team says so | No path to SaaS from the VPC. SaaS that offers AWS PrivateLink (Snowflake) gets an endpoint; SaaS that does not (Microsoft Graph for Teams) goes through the corporate proxy on premises. See [SaaS](#saas-integrations). |

```mermaid
flowchart LR
  subgraph onprem[On premises]
    browser[Browser]
    dns[Corporate DNS]
    proxy[Corporate egress proxy]
  end
  subgraph vpc["VPC: private subnets only"]
    rin[Resolver inbound endpoint]
    alb["Internal ALB :443<br/>host and URL rewrite"]
    subgraph eps[Interface endpoints, private DNS]
      s3i[s3]
      api[execute-api]
      cog[cognito-idp]
      more["sts, logs, ecr, ssm, kms, lambda,<br/>bedrock-runtime, bedrock-agentcore, ..."]
    end
    gw[S3 and DynamoDB gateway endpoints]
    yjs[Yjs on ECS Fargate]
    lambdas[Lambda functions, all in the VPC]
    ac[AgentCore runtime, VPC mode]
    nep[(Neptune)]
  end
  browser -- "DX / TGW" --> alb
  dns -- "forward internal zone" --> rin
  alb -- "/ (SPA)" --> s3i
  alb -- "/api/*" --> api
  alb -- "/yjs" --> yjs
  api --> lambdas
  lambdas --> nep
  lambdas -.-> gw
  lambdas -.-> more
  ac -.-> more
  ac -. "optional, SaaS without PrivateLink" .-> proxy
```

## How the ingress works without CloudFront

CloudFront multiplexes `/`, `/api/*`, `/ws` and `/yjs/*` on one hostname today.
The private ingress ALB keeps that single origin, so the SPA's same-origin calls,
CORS allowlist and redirect URIs keep working:

| Path          | Target                                                     | Rewrite (ALB listener rule transforms)                                                       |
| ------------- | ---------------------------------------------------------- | -------------------------------------------------------------------------------------------- |
| `/api/*`      | IP addresses of the `execute-api` interface endpoint       | Host → `<api id>.execute-api.<region>.amazonaws.com`; `/api/x` → `/<stage>/api/x`            |
| `/yjs*`       | Yjs ECS tasks (a second target group of the same service)  | none                                                                                         |
| anything else | IP addresses of an S3 interface endpoint (private DNS off) | Host → `<bucket>.s3.<region>.amazonaws.com`; a path without a file extension → `/index.html` |

The REST API becomes a **private** API with a resource policy that admits only the
stack's `execute-api` endpoint. The methods keep their Cognito authorizer. The
frontend bucket admits `s3:GetObject` from the S3 interface endpoint only
(`aws:SourceVpce`), which S3 Block Public Access treats as non-public.

DNS: set `private_zone_name` to create a private hosted zone with an alias for
`app_domain`, then forward that zone from your resolvers to the
`private_network.resolver_inbound_ips` output. The ALB certificate
(`private_ingress_certificate_arn`) is a regional ACM certificate: public ACM (the
name must be validated in a public zone) or one issued by AWS Private CA that
your clients trust.

## Sign-in

The user pool keeps local accounts and SRP sign-in through Amplify, and loses its
managed-login domain. That is not a choice: the hosted UI and OAuth 2.0 endpoints
on the domain are not served over PrivateLink, and a user pool that has a domain
cannot be used through the `cognito-idp` interface endpoint at all. The profile
therefore requires `auth_mode = "local"` and no `auth_domain`;
[Enterprise SSO](enterprise-sso.md) is not available.

Browsers call `cognito-idp.<region>.amazonaws.com` directly for SRP. To keep that
call off the internet, forward `cognito-idp.<region>.amazonaws.com` from your
resolvers to the Resolver inbound endpoint as well: it answers with the interface
endpoint's private addresses.

### Token checks without internet

Nothing in the profile checks a token by calling out to an identity provider:

- **The ALB only routes.** Its `authenticate-cognito` and `authenticate-oidc`
  actions call the IdP's token and user-info endpoints, and its `jwt-validation`
  action downloads the JWKS. All three need a public DNS name and a route to the
  internet (a NAT gateway for an internal ALB). The listener rules use `forward`
  only, and a test fails if that changes.
- **The REST API** keeps its `COGNITO_USER_POOLS` authorizers. API Gateway checks
  those tokens itself, outside your VPC, so a `PRIVATE` endpoint changes nothing.
- **The Yjs server and the WebSocket authorizer** check ID tokens inside the VPC
  with `aws-jwt-verify`, which normally downloads the pool's JWKS from
  `https://cognito-idp.<region>.amazonaws.com/<pool id>/.well-known/jwks.json`.
  The Cognito PrivateLink documentation covers API operations only, so the profile
  does not rely on that path. Terraform creates an empty SSM parameter
  (`private_network.cognito_jwks_parameter`), and after the first apply you run:

  ```bash
  scripts/private-network-publish-jwks.sh
  ```

  from a host that can reach the JWKS (the deployer, through your proxy:
  `curl` honours `HTTPS_PROXY`). It stores the public keys in the parameter and
  restarts the Yjs tasks, which receive it as an ECS secret. The authorizer
  Lambda reads it within a minute. Both call `cacheJwks()` before they verify.
  Until the keys are published, or if Cognito rotates them, tokens signed with an
  unknown key are rejected: run the script again.

If you put your own Lambda authorizer in front of something else in this
network, follow the same rule: verify against keys you have published inside
the VPC, or call a Cognito API operation through the endpoint, never a public URL.

## Configuration

```hcl
network_profile                  = "private"
private_profile_acknowledge_gaps = true

app_domain                      = "aidlc.internal.example.com"
private_zone_name               = "internal.example.com"
private_ingress_certificate_arn = "arn:aws:acm:eu-west-1:111122223333:certificate/..."
onprem_cidrs                    = ["10.100.0.0/16"]

# One of:
dx_gateway_id      = "dxgw-..." # associate the new virtual private gateway
# transit_gateway_id = "tgw-..." # or attach an existing transit gateway

lambda_vpc_scope = "all" # required: a Lambda function outside the VPC has internet egress
auth_mode        = "local"
```

`existing_vpc_id` works with the profile: planning fails if a route table of the
given subnets routes to an internet or NAT gateway. `interface_endpoint_services`
replaces the default endpoint list (see `locals` in `terraform/main.tf`) when a
shared endpoint VPC already provides some of them.

Rough added cost in `eu-west-1`, before traffic: 21 interface endpoints plus the S3
one in two Availability Zones (~$350 a month), the Resolver inbound endpoint (~$180),
the internal ALB (~$18 plus LCUs). CloudFront and NAT gateway charges go away.
Share endpoints and the Resolver endpoint across VPCs when your organization already
has them.

## Not private yet

These need work beyond this profile. They are why it is a preview.

| Component                                    | Why it needs the internet                                                                                                                               | Direction                                                                                                                                                                                           |
| -------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Application WebSocket API (`/ws`)            | API Gateway WebSocket APIs have only a regional, internet-facing endpoint type. Lambdas in a VPC with no NAT cannot call its `@connections` API either. | Serve the application events from the Yjs ECS fabric (it already holds authenticated WebSockets behind the ALB), or from a private AWS AppSync API. Until then the profile routes nothing to `/ws`. |
| Git and tracker SaaS                         | GitHub.com, GitLab.com, Bitbucket Cloud, Azure DevOps and Jira Cloud are on the internet.                                                               | AWS CodeCommit works through its endpoints today. GitHub Enterprise Server or GitLab self-managed on premises can be reached over Direct Connect once their base URLs are configurable.             |
| Agent CLIs                                   | Kiro calls its own service. Codex reads the Bedrock Mantle catalog.                                                                                     | Claude Code and OpenCode in IAM mode use `bedrock-runtime` through its endpoint. Restrict the agent CLI list to those, or route the others through the corporate proxy.                             |
| Model price refresh (`pricing:GetProducts`)  | The Price List API is served from `us-east-1` and `ap-south-1` only.                                                                                    | Turn the hourly refresh off and load prices from a file, or call it through a cross-Region endpoint.                                                                                                |
| Container builds (CodeBuild, `docker_build`) | Base images come from ECR Public; npm and OS packages from their registries.                                                                            | Mirror base images into private ECR and packages into AWS CodeArtifact (both have endpoints), and pass the mirrors as `docker_build_args`.                                                          |

## SaaS integrations

"No egress to the internet" still allows SaaS the organization has approved, on
a path the network team controls. The profile never adds a NAT gateway for it.

- **With AWS PrivateLink (for example Snowflake):** create an interface endpoint to
  the provider's endpoint service in this VPC, a private hosted zone for the
  provider's private hostnames, and allow 443 to that endpoint from the workload
  security groups. Add the endpoint to the
  [customer MCP server](../using-the-platform/customer-mcp-servers.md) configuration
  as a VPC Lattice or private target where the integration is an MCP server.
- **Without PrivateLink (for example the Microsoft Graph API for Teams):** route
  the calls through the corporate egress proxy over Direct Connect, and set
  `HTTPS_PROXY` for the component that calls the API. The proxy's FQDN allowlist
  (`graph.microsoft.com`, `login.microsoftonline.com`) is the control point and
  its log is the audit trail. The calling component's security group then needs
  egress to the proxy's address and port only; the profile does not add that rule
  yet.

If your Direct Connect advertises a default route (`0.0.0.0/0`) to the VPC, the
VPC has internet egress through your corporate network. That may be what you
want for the proxy, but then the egress controls live on premises. The
[connectivity checklist](private-network-checklist.md) checks the propagated routes.

## Validate a deployment

- [Token checks](#token-checks-without-internet): run
  `scripts/private-network-publish-jwks.sh` after the first apply.
- [Connectivity checklist](private-network-checklist.md): Reachability Analyzer and
  Network Access Analyzer checks, run by `scripts/private-network-reachability.sh`.
- [IAM least-privilege report](../development/iam-least-privilege.md): every policy
  statement in the Terraform, generated by `scripts/iam-least-privilege-report.mjs`.
