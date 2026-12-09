# network_profile = "private": the platform with no internet path in or out.
#
# Browsers on premises reach one internal ALB over Direct Connect (or a transit
# gateway); every AWS API is reached through a VPC endpoint; nothing has a
# route to an internet or NAT gateway. See docs/getting-started/private-network.md
# for the design, what is not private yet, and the connectivity checklist.

module "private_ingress" {
  source = "./modules/networking/private-ingress"
  count  = local.private_profile ? 1 : 0

  name_prefix     = "${var.project_name}-${var.environment}"
  region          = var.aws_region
  vpc_id          = module.networking.vpc_id
  vpc_cidr_blocks = module.networking.vpc_cidr_blocks
  subnet_ids      = module.networking.private_subnet_ids
  onprem_cidrs    = var.onprem_cidrs
  certificate_arn = var.private_ingress_certificate_arn
  hostname        = var.app_domain

  private_zone_name                          = var.private_zone_name
  endpoint_subnet_count                      = length(module.networking.private_subnet_ids)
  s3_endpoint_network_interface_ids          = module.vpc_endpoints[0].interface_network_interface_ids["s3"]
  execute_api_endpoint_network_interface_ids = module.vpc_endpoints[0].interface_network_interface_ids["execute-api"]

  frontend_bucket_name    = module.frontend.s3_bucket_name
  rest_api_id             = module.api.api_gateway_id
  rest_api_stage          = module.api.stage_name
  access_logs_bucket_name = module.s3.access_logs_bucket_name

  tags = {
    Environment = var.environment
    Project     = var.project_name
  }
}

# Token verification without internet access. The Yjs server and the WebSocket
# authorizer verify Cognito ID tokens inside the VPC, and aws-jwt-verify would
# download the pool's JWKS from a public URL that the profile has no route to.
# ALB authenticate-oidc/-cognito and jwt-validation actions are not an option
# either: they call the IdP or JWKS endpoint over the internet. Terraform
# creates the parameter empty; scripts/private-network-publish-jwks.sh fills it
# from a host that can reach the JWKS (the deployer, through the corporate
# proxy), and the verifiers preload it.
resource "aws_ssm_parameter" "cognito_jwks" {
  count = local.private_profile ? 1 : 0

  name        = "/${var.project_name}/${var.environment}/private-network/cognito-jwks"
  description = "Cognito user pool JWKS, published by scripts/private-network-publish-jwks.sh"
  type        = "String"
  value       = jsonencode({ keys = [] })

  lifecycle {
    ignore_changes = [value]
  }
}

# Every requirement of the profile is checked at plan time, so a wrong
# combination fails before anything is created.
resource "terraform_data" "private_profile_preconditions" {
  count = local.private_profile ? 1 : 0

  lifecycle {
    precondition {
      condition     = var.private_profile_acknowledge_gaps
      error_message = <<-EOT
        network_profile = "private" is a preview. Two parts of the platform still need the internet:
          - the application WebSocket API (API Gateway WebSocket APIs have no private endpoint type), and
          - the agent CLIs' and integrations' SaaS endpoints (GitHub.com, GitLab.com, Jira Cloud, Kiro, Price List).
        Read docs/getting-started/private-network.md#not-private-yet, then set private_profile_acknowledge_gaps = true.
      EOT
    }
    precondition {
      condition     = var.app_domain != "" && var.private_ingress_certificate_arn != ""
      error_message = "network_profile = \"private\" needs app_domain (the internal hostname) and private_ingress_certificate_arn (an ACM certificate for it in the deployment Region)."
    }
    precondition {
      condition     = length(var.onprem_cidrs) > 0
      error_message = "network_profile = \"private\" needs onprem_cidrs: the on-premises client ranges."
    }
    precondition {
      condition     = var.lambda_vpc_scope == "all"
      error_message = "network_profile = \"private\" needs lambda_vpc_scope = \"all\": a Lambda function outside the VPC has internet egress."
    }
    precondition {
      condition     = var.enable_vpc_gateway_endpoints
      error_message = "network_profile = \"private\" needs enable_vpc_gateway_endpoints: the S3 and DynamoDB gateway endpoints are the only path to those services."
    }
    precondition {
      condition     = var.auth_mode == "local" && var.auth_domain == ""
      error_message = "network_profile = \"private\" needs auth_mode = \"local\" and no auth_domain: federation goes through the Cognito managed-login domain, which PrivateLink does not serve, and a user pool with a domain cannot be used through the cognito-idp endpoint."
    }
    precondition {
      condition     = var.route53_zone_id == "" && length(var.app_domain_aliases) == 0
      error_message = "network_profile = \"private\" publishes app_domain in a private hosted zone (private_zone_name): leave route53_zone_id and app_domain_aliases empty."
    }
    precondition {
      condition     = !var.enable_waf && !var.vpc_block_public_access_exclusion
      error_message = "network_profile = \"private\" has no CloudFront distribution or internet-facing subnet: turn off enable_waf and vpc_block_public_access_exclusion."
    }
  }
}
