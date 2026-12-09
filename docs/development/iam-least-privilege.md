# IAM least-privilege report

Every IAM policy statement the Terraform declares, classified against least
privilege. The tables at the end are generated from the source by
`scripts/iam-least-privilege-report.mjs`; the review notes above them are not.

```bash
node scripts/iam-least-privilege-report.mjs                    # Markdown on stdout
node scripts/iam-least-privilege-report.mjs --json             # every statement, as JSON
node scripts/iam-least-privilege-report.mjs --check            # exit 1 on a statement needing review
node scripts/iam-least-privilege-report.mjs --write docs/development/iam-least-privilege.md
```

## How statements are classified

The script reads `terraform/**/*.tf` (not `.terraform/` or `tests/`) and finds
each statement wherever it is written: `jsonencode({ Statement = [...] })`
documents, `aws_iam_policy_document` `statement {}` blocks and the
`policy_statements` maps passed to the Lambda module.

| Flag               | Meaning                                                                                                                                                                                                                |
| ------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `star-resource`    | An Allow with `Resource = "*"`                                                                                                                                                                                         |
| `wildcard-action`  | An action ending in `*` (`kms:GenerateDataKey*`), or `NotAction`                                                                                                                                                       |
| `unconditioned`    | One of the above with no `Condition` to narrow it                                                                                                                                                                      |
| `unscopable`       | Every action of a `star-resource` statement is one IAM cannot scope to a resource (the list is `UNSCOPABLE_ACTIONS` in the script, taken from the Service Authorization Reference). `"*"` is then the only valid value |
| `public-principal` | A resource-based policy statement that allows `Principal = "*"` with no Condition                                                                                                                                      |

A statement **needs review** when it is `unconditioned`, not `unscopable`, and
has no comment explaining it (a comment directly above the statement or on its
first lines). Statements with a `Principal` belong to resource-based policies
(key, bucket, queue, API policies): there `"*"` means the resource the policy is
attached to, so only an unconditioned `"*"` principal is flagged.

The source view does not resolve variables and cannot see what AWS managed
policies grant. For the rendered documents, validate a saved plan with IAM
Access Analyzer:

```bash
terraform -chdir=terraform plan -out=tfplan
terraform -chdir=terraform show -json tfplan |
  jq -c '[.planned_values.root_module | .. | objects | select(.type? and (.type | test("aws_iam_role_policy$|aws_iam_policy$")))
          | .values.policy | select(type == "string")] | .[]' |
  while read -r doc; do
    aws accessanalyzer validate-policy --policy-type IDENTITY_POLICY \
      --policy-document "$(jq -r . <<<"$doc")" --query 'findings[].[findingType,issueCode]' --output text
  done
```

## Review notes

Findings to act on, from the generated tables below.

1. **`sso_token_lambda` KMS statement** (`modules/auth/main.tf`). Scoped to the
   key, but with `kms:ReEncrypt*` and `kms:GenerateDataKey*` and no condition.
   The shared `security/dynamodb-kms-runtime-access` module grants the same
   actions with a `kms:ViaService` condition; reuse it, or list the exact actions
   the function calls.
2. **Managed-environment AgentCore statements** (`modules/compute/managed-environments/main.tf`,
   roles `status` and `status_instances`). `bedrock-agentcore:Create*` and `Get*`
   on `"*"`. Check each action's resource types in the Service Authorization
   Reference: scope the `Get*` actions to runtime and capacity-provider ARNs with
   the project's name prefix, and the `Create*` ones with an `aws:RequestTag`
   condition on the tag the platform sets.
3. **`AWSLambdaVPCAccessExecutionRole`** is attached to 32 roles; with
   `lambda_vpc_scope = "all"`, which the private profile requires, every function
   gets it. It grants the ENI actions on `"*"` because Lambda creates the
   function's network interfaces with the execution role. A customer managed
   policy that limits them to this VPC's subnets and security groups is possible
   but must be tested against function updates.
4. **Unscopable actions** (`ecr:GetAuthorizationToken`, `ssm:DescribeParameters`,
   `inspector2:List*`, `pricing:GetProducts`, `bedrock:ListInferenceProfiles`,
   `logs:DescribeLogGroups`) need `"*"`. They read metadata only. Nothing to do.

### For the private network profile

The [private profile](../getting-started/private-network.md) adds two
resource-based policies, both conditioned on the stack's own VPC endpoints:

- the REST API policy allows `execute-api:Invoke` only with `aws:SourceVpce` equal
  to the `execute-api` endpoint, and denies everything else;
- the frontend bucket policy allows `s3:GetObject` only through the S3 interface
  endpoint.

The interface endpoints keep the default full-access endpoint policy. Narrowing
them is the next step towards a data perimeter: allow only principals of this
account (`aws:PrincipalAccount`) and only resources of this account
(`aws:ResourceAccount`), except for the AWS-owned resources the platform reads
(the ECR layer bucket behind the S3 gateway endpoint, the Bedrock models). Do it
endpoint by endpoint, with the [connectivity checklist](../getting-started/private-network-checklist.md)
and an end-to-end intent after each one.

## Generated report

<!-- BEGIN GENERATED -->

<!-- Generated by scripts/iam-least-privilege-report.mjs. Do not edit by hand. -->

| Measure                                                            | Count |
| ------------------------------------------------------------------ | ----: |
| Policy statements found                                            |   293 |
| Identity-based Allow statements                                    |   261 |
| Allow statements with `Resource = "*"`                             |    11 |
| Allow statements with a wildcard action                            |     2 |
| ...of which only actions IAM cannot scope                          |     9 |
| Flagged Allow statements with no Condition                         |    12 |
| **Needing review** (scopable, unconditioned, no rationale comment) | **3** |
| Resource-based policy statements (key, bucket, queue policies)     |    26 |
| ...with a `"*"` principal and no Condition                         |     0 |
| Identity-based Deny guardrail statements                           |     6 |
| AWS managed policy attachments                                     |    63 |

### Flagged Allow statements

| Location                                                            | Owner                                                  | Actions                                                                                                                                                                                                   | Resource            | Flags                                    | Review  | Rationale in code                                                                                                                                                                                                                                                                                        |
| ------------------------------------------------------------------- | ------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------- | ---------------------------------------- | ------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `terraform/modules/api/lambda/main.tf:650`                          | `resource "aws_iam_role_policy" "agents_orchestrator"` | `bedrock:ListInferenceProfiles`                                                                                                                                                                           | `*`                 | star-resource, unconditioned, unscopable | no      | Model discovery for the project-settings picker (GET /agents/capabilities ?models=1): list the region's Bedrock inference profiles (claude/opencode models) and invoke the v2 runtime's `capabilities` command (Kiro's model list + per-CLI auth state). ListInferenceProfiles is not resource-scopable. |
| `terraform/modules/api/lambda/main.tf:659`                          | `resource "aws_iam_role_policy" "agents_orchestrator"` | `pricing:GetProducts`                                                                                                                                                                                     | `*`                 | star-resource, unconditioned, unscopable | no      | Token→USD pricing: read published Bedrock model prices from the AWS Price List API (hourly schedule and model discovery), to refresh the model-pricing SSM table. pricing:GetProducts is not resource-scopable.                                                                                          |
| `terraform/modules/api/lambda/main.tf:1507`                         | `resource "aws_iam_role_policy" "credential_broker"`   | `ssm:DescribeParameters`                                                                                                                                                                                  | `*`                 | star-resource, unconditioned, unscopable | no      | Names and set-state are returned only by the metadata broker.                                                                                                                                                                                                                                            |
| `terraform/modules/auth/main.tf:116`                                | `module "sso_token_lambda"`                            | `kms:DescribeKey`, `kms:Decrypt`, `kms:Encrypt`, `kms:ReEncrypt*`, `kms:GenerateDataKey*`                                                                                                                 | `[var.kms_key_arn]` | wildcard-action, unconditioned           | **yes** | —                                                                                                                                                                                                                                                                                                        |
| `terraform/modules/compute/agentcore/main.tf:466`                   | `resource "aws_iam_role_policy" "agentcore"`           | `ecr:GetAuthorizationToken`                                                                                                                                                                               | `*`                 | star-resource, unconditioned, unscopable | no      | —                                                                                                                                                                                                                                                                                                        |
| `terraform/modules/compute/managed-environments/main.tf:252`        | `resource "aws_iam_role_policy" "build"`               | `ecr:GetAuthorizationToken`                                                                                                                                                                               | `*`                 | star-resource, unconditioned, unscopable | no      | —                                                                                                                                                                                                                                                                                                        |
| `terraform/modules/compute/managed-environments/main.tf:406`        | `resource "aws_iam_role_policy" "control"`             | `inspector2:ListCoverage`, `inspector2:ListFindings`                                                                                                                                                      | `*`                 | star-resource, unconditioned, unscopable | no      | In accounts with ECR enhanced scanning, DescribeImageScanFindings is served by Amazon Inspector and the caller also needs inspector2 read access. Inspector2 does not support resource-level scoping for these list actions.                                                                             |
| `terraform/modules/compute/managed-environments/main.tf:538`        | `resource "aws_iam_role_policy" "status_instances"`    | `bedrock-agentcore:CreateCapacityProvider`, `bedrock-agentcore:GetCapacityProvider`, `bedrock-agentcore:ListCapacityProviders`                                                                            | `*`                 | star-resource, unconditioned             | **yes** | —                                                                                                                                                                                                                                                                                                        |
| `terraform/modules/compute/managed-environments/main.tf:655`        | `resource "aws_iam_role_policy" "status"`              | `inspector2:ListCoverage`, `inspector2:ListFindings`                                                                                                                                                      | `*`                 | star-resource, unconditioned, unscopable | no      | In accounts with ECR enhanced scanning, DescribeImageScanFindings is served by Amazon Inspector and the caller also needs inspector2 read access. Inspector2 does not support resource-level scoping for these list actions.                                                                             |
| `terraform/modules/compute/managed-environments/main.tf:667`        | `resource "aws_iam_role_policy" "status"`              | `bedrock-agentcore:CreateAgentRuntime`, `bedrock-agentcore:CreateAgentRuntimeEndpoint`, `bedrock-agentcore:GetAgentRuntime`, `bedrock-agentcore:GetAgentRuntimeEndpoint`, `bedrock-agentcore:TagResource` | `*`                 | star-resource, unconditioned             | **yes** | —                                                                                                                                                                                                                                                                                                        |
| `terraform/modules/compute/managed-environments/main.tf:877`        | `resource "aws_iam_role_policy" "tool_build"`          | `ecr:GetAuthorizationToken`                                                                                                                                                                               | `*`                 | star-resource, unconditioned, unscopable | no      | —                                                                                                                                                                                                                                                                                                        |
| `terraform/modules/compute/managed-environments/main.tf:1153`       | `resource "aws_iam_role_policy" "tool_status"`         | `inspector2:ListCoverage`, `inspector2:ListFindings`                                                                                                                                                      | `*`                 | star-resource, unconditioned, unscopable | no      | Same as the environment status role: with ECR enhanced scanning, DescribeImageScanFindings is served by Amazon Inspector and also needs inspector2 read access (no resource-level scoping available). Without it every tool image inspection fails in such accounts.                                     |
| `terraform/modules/security/dynamodb-kms-runtime-access/main.tf:10` | `resource "aws_iam_role_policy" "this"`                | `kms:DescribeKey`, `kms:Decrypt`, `kms:Encrypt`, `kms:ReEncrypt*`, `kms:GenerateDataKey*`                                                                                                                 | `var.kms_key_arn`   | wildcard-action                          | no      | —                                                                                                                                                                                                                                                                                                        |

### AWS managed policies

| Location                                                      | Policy                                               |
| ------------------------------------------------------------- | ---------------------------------------------------- |
| `terraform/main.tf:392`                                       | `service-role/AmazonAPIGatewayPushToCloudWatchLogs`  |
| `terraform/modules/api/lambda/main.tf:150`                    | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:155`                    | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:186`                    | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:191`                    | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:240`                    | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:245`                    | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:272`                    | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:279`                    | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:343`                    | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:348`                    | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:449`                    | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:456`                    | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:509`                    | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:514`                    | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:712`                    | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:717`                    | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:950`                    | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:955`                    | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:988`                    | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:995`                    | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:1061`                   | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:1068`                   | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:1121`                   | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:1126`                   | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:1165`                   | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:1172`                   | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:1243`                   | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:1248`                   | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:1491`                   | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:1498`                   | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:2362`                   | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:2369`                   | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:2477`                   | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:2484`                   | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:2583`                   | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:2590`                   | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:2695`                   | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:2702`                   | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:2947`                   | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:2952`                   | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:3598`                   | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:3603`                   | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/main.tf:4112`                   | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/main.tf:4119`                   | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/membership.tf:133`              | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/membership.tf:138`              | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/api/lambda/user-access-cleanup.tf:10`      | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/api/lambda/user-access-cleanup.tf:15`      | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/compute/agentcore/engine-data.tf:96`       | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/compute/agentcore/mcp-gateway.tf:156`      | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/compute/agentcore/mcp-gateway.tf:318`      | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/compute/managed-environments/main.tf:356`  | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/compute/managed-environments/main.tf:363`  | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/compute/managed-environments/main.tf:526`  | `BedrockAgentCoreRuntimeInstancesOperatorRolePolicy` |
| `terraform/modules/compute/managed-environments/main.tf:603`  | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/compute/managed-environments/main.tf:610`  | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/compute/managed-environments/main.tf:972`  | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/compute/managed-environments/main.tf:979`  | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/compute/managed-environments/main.tf:1101` | `service-role/AWSLambdaBasicExecutionRole`           |
| `terraform/modules/compute/managed-environments/main.tf:1108` | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/realtime/lambda.tf:87`                     | `service-role/AWSLambdaVPCAccessExecutionRole`       |
| `terraform/modules/realtime/yjs-server/main.tf:175`           | `service-role/AmazonECSTaskExecutionRolePolicy`      |

### Deny guardrails

| Location                                                         | Owner                                                                       | Actions                                                                           |
| ---------------------------------------------------------------- | --------------------------------------------------------------------------- | --------------------------------------------------------------------------------- |
| `terraform/modules/api/lambda/membership.tf:37`                  | `resource "aws_iam_role_policy" "membership_read"`                          | `dynamodb:GetItem`, `dynamodb:Query`                                              |
| `terraform/modules/compute/agentcore/grant-retirement.tf:63`     | `resource "aws_iam_role_policy" "agentcore_deny_gateway_grant_retirements"` | `dynamodb:*`                                                                      |
| `terraform/modules/compute/agentcore/main.tf:482`                | `resource "aws_iam_role_policy" "agentcore"`                                | `sts:AssumeRole`                                                                  |
| `terraform/modules/compute/agentcore/mcp-gateway-targets.tf:212` | `resource "aws_iam_role_policy" "agentcore_deny_custom_mcp_credentials"`    | `ssm:GetParameter`, `ssm:GetParameters`, `ssm:GetParametersByPath`                |
| `terraform/modules/compute/agentcore/mcp-gateway-targets.tf:221` | `resource "aws_iam_role_policy" "agentcore_deny_custom_mcp_credentials"`    | `bedrock-agentcore:GetResourceOauth2Token`, `bedrock-agentcore:GetResourceApiKey` |
| `terraform/modules/compute/agentcore/mcp-gateway-targets.tf:227` | `resource "aws_iam_role_policy" "agentcore_deny_custom_mcp_credentials"`    | `secretsmanager:GetSecretValue`                                                   |

<!-- END GENERATED -->
