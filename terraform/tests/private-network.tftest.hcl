# network_profile = "private": no internet path in or out. Mock providers, no
# AWS calls. The module runs apply against mocks so counts and routes are
# concrete; the root runs plan.
mock_provider "aws" {
  mock_data "aws_partition" { defaults = { partition = "aws", dns_suffix = "amazonaws.com" } }
  mock_data "aws_region" { defaults = { region = "eu-west-1", name = "eu-west-1" } }
  mock_data "aws_availability_zones" {
    defaults = {
      names    = ["eu-west-1a", "eu-west-1b", "eu-west-1c"]
      zone_ids = ["euw1-az1", "euw1-az2", "euw1-az3"]
    }
  }
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_network_interface" { defaults = { private_ip = "10.0.10.10" } }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/test" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:eu-west-1:123456789012:log-group:test" }
  }
  mock_resource "aws_lb_target_group" {
    defaults = { arn = "arn:aws:elasticloadbalancing:eu-west-1:123456789012:targetgroup/test/0123456789abcdef" }
  }
  mock_resource "aws_lb_listener" {
    defaults = { arn = "arn:aws:elasticloadbalancing:eu-west-1:123456789012:listener/app/test-test-private/0123456789abcdef/0123456789abcdef" }
  }
  mock_resource "aws_lb" {
    defaults = { arn = "arn:aws:elasticloadbalancing:eu-west-1:123456789012:loadbalancer/app/test-test-private/0123456789abcdef" }
  }
}
mock_provider "aws" { alias = "us_east_1" }
mock_provider "aws" { alias = "dns" }
mock_provider "awscc" {}
mock_provider "random" {}
mock_provider "time" {}
mock_provider "docker" {}

variables {
  project_name = "test"
  environment  = "test"
}

run "public_profile_is_unchanged" {
  command = apply
  module {
    source = "./modules/networking"
  }

  assert {
    condition     = length(aws_internet_gateway.main) == 1 && length(aws_nat_gateway.main) == 1 && length(aws_subnet.public) == 2
    error_message = "The default profile must keep its internet gateway, NAT gateway and public subnets."
  }
  assert {
    condition     = length(aws_vpn_gateway.onprem) == 0 && length(aws_route53_resolver_endpoint.inbound) == 0
    error_message = "The default profile must not create private-profile connectivity."
  }
}

# Separate state: switching an existing public VPC to private is not supported
# (inline route table routes would persist), so each profile starts fresh.
run "private_profile_has_no_internet_path" {
  command   = apply
  state_key = "private_vgw"
  module {
    source = "./modules/networking"
  }
  variables {
    network_profile = "private"
    onprem_cidrs    = ["192.168.0.0/16"]
    dx_gateway_id   = "dxgw-0123456789abcdef0"
  }

  assert {
    condition = (
      length(aws_internet_gateway.main) == 0 &&
      length(aws_nat_gateway.main) == 0 &&
      length(aws_eip.nat) == 0 &&
      length(aws_subnet.public) == 0 &&
      length(aws_route_table.public) == 0
    )
    error_message = "The private profile must create no internet gateway, NAT gateway, Elastic IP or public subnet."
  }
  assert {
    condition     = alltrue([for table in aws_route_table.private : length(table.route) == 0])
    error_message = "Private route tables must carry no static route: on-premises routes are propagated."
  }
  assert {
    condition     = length(aws_route_table.private) == 2 && length(aws_route_table_association.private) == 2
    error_message = "Each private subnet must have its own route table."
  }
  assert {
    condition     = !contains(flatten([for rule in aws_security_group.default.egress : rule.cidr_blocks]), "0.0.0.0/0")
    error_message = "The default security group must not allow egress to 0.0.0.0/0."
  }
  assert {
    condition     = length(aws_vpn_gateway.onprem) == 1 && length(aws_vpn_gateway_route_propagation.private) == 2
    error_message = "The virtual private gateway must propagate on-premises routes into every private route table."
  }
  assert {
    condition     = aws_dx_gateway_association.onprem[0].allowed_prefixes == toset(["10.0.0.0/16"])
    error_message = "The Direct Connect gateway association must advertise the VPC CIDR only."
  }
  assert {
    condition = (
      length(aws_route53_resolver_endpoint.inbound) == 1 &&
      aws_route53_resolver_endpoint.inbound[0].direction == "INBOUND" &&
      alltrue([for rule in aws_security_group.resolver_inbound[0].ingress : toset(rule.cidr_blocks) == toset(["192.168.0.0/16"]) && rule.from_port == 53])
    )
    error_message = "The Resolver inbound endpoint must answer DNS from the on-premises CIDRs only."
  }
  assert {
    condition     = length(aws_vpc_block_public_access_exclusion.private) == 0 && length(aws_vpc_block_public_access_exclusion.nat) == 0
    error_message = "The private profile must not exclude any subnet from VPC Block Public Access."
  }
}

run "private_profile_through_transit_gateway" {
  command   = apply
  state_key = "private_tgw"
  module {
    source = "./modules/networking"
  }
  variables {
    network_profile    = "private"
    onprem_cidrs       = ["192.168.0.0/16", "172.16.0.0/12"]
    transit_gateway_id = "tgw-0123456789abcdef0"
  }

  assert {
    condition     = length(aws_vpn_gateway.onprem) == 0 && length(aws_ec2_transit_gateway_vpc_attachment.onprem) == 1
    error_message = "With transit_gateway_id the VPC must attach to it instead of creating a virtual private gateway."
  }
  assert {
    condition = (
      length(aws_route.onprem_via_tgw) == 4 &&
      alltrue([for route in aws_route.onprem_via_tgw : route.transit_gateway_id == "tgw-0123456789abcdef0" && route.destination_cidr_block != "0.0.0.0/0"])
    )
    error_message = "Each private route table must route each on-premises CIDR, and only those, to the transit gateway."
  }
}

run "private_profile_rejects_default_route_cidr" {
  command = plan
  module {
    source = "./modules/networking"
  }
  variables {
    network_profile = "private"
    onprem_cidrs    = ["0.0.0.0/0"]
  }

  expect_failures = [var.onprem_cidrs]
}

run "interface_endpoints_are_private" {
  command = apply
  module {
    source = "./modules/networking/vpc-endpoints"
  }
  variables {
    name_prefix                  = "test-test"
    vpc_id                       = "vpc-0123456789abcdef0"
    region                       = "eu-west-1"
    route_table_ids              = ["rtb-1", "rtb-2"]
    subnet_ids                   = ["subnet-1", "subnet-2"]
    vpc_cidr_blocks              = ["10.0.0.0/16"]
    interface_services           = ["sts", "execute-api"]
    enable_s3_interface_endpoint = true
  }

  assert {
    condition     = alltrue([for endpoint in aws_vpc_endpoint.interface : endpoint.private_dns_enabled && endpoint.vpc_endpoint_type == "Interface"])
    error_message = "Interface endpoints must use private DNS so SDK defaults resolve to them."
  }
  assert {
    condition     = !aws_vpc_endpoint.s3_interface[0].private_dns_enabled
    error_message = "The S3 interface endpoint must leave private DNS off so workloads keep the gateway endpoint."
  }
  assert {
    condition     = toset(one(aws_security_group.interface[0].ingress).cidr_blocks) == toset(["10.0.0.0/16"]) && one(aws_security_group.interface[0].ingress).from_port == 443
    error_message = "Interface endpoints must admit HTTPS from the VPC only."
  }
}

# Root plan with every private-profile requirement met.
run "root_private_profile" {
  command = plan

  variables {
    aws_region                       = "eu-west-1"
    network_profile                  = "private"
    private_profile_acknowledge_gaps = true
    onprem_cidrs                     = ["192.168.0.0/16"]
    app_domain                       = "aidlc.internal.example.com"
    private_zone_name                = "internal.example.com"
    private_ingress_certificate_arn  = "arn:aws:acm:eu-west-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"
    lambda_vpc_scope                 = "all"
  }

  # Root tests see module outputs, not the resources inside the modules; the
  # module runs above and below assert the resources themselves.
  assert {
    condition     = module.frontend.cloudfront_distribution_id == null && module.frontend.cloudfront_domain_name == null
    error_message = "The private profile must not create a CloudFront distribution."
  }
  assert {
    condition     = tolist(module.api.endpoint_types) == tolist(["PRIVATE"])
    error_message = "The REST API must be a private API."
  }
  assert {
    condition     = module.auth.user_pool_domain == null && module.auth.hosted_ui_domain == ""
    error_message = "The user pool must have no domain, or it cannot be used through the cognito-idp endpoint."
  }
  assert {
    condition     = !contains(local.workload_egress_cidr_blocks, "0.0.0.0/0")
    error_message = "Workload security groups must not allow egress to 0.0.0.0/0 in the private profile."
  }
  assert {
    condition     = local.app_url == "https://aidlc.internal.example.com" && local.cors_origin_list[0] == "https://aidlc.internal.example.com"
    error_message = "The internal hostname must be the application URL and the first CORS origin."
  }
  assert {
    condition     = length(module.private_ingress) == 1 && output.private_network.enabled
    error_message = "The private profile must create the private ingress."
  }
  assert {
    condition     = contains(local.interface_endpoint_services, "cognito-idp") && contains(local.interface_endpoint_services, "execute-api")
    error_message = "The default interface endpoint list must cover Cognito and API Gateway."
  }
  assert {
    condition = (
      length(aws_ssm_parameter.cognito_jwks) == 1 &&
      aws_ssm_parameter.cognito_jwks[0].value == jsonencode({ keys = [] }) &&
      output.private_network.cognito_jwks_parameter == "/test/test/private-network/cognito-jwks"
    )
    error_message = "The private profile must create the empty JWKS parameter the in-VPC token verifiers preload."
  }
}

run "private_ingress_routes_and_rewrites" {
  command = apply
  module {
    source = "./modules/networking/private-ingress"
  }
  variables {
    name_prefix                                = "test-test"
    region                                     = "eu-west-1"
    vpc_id                                     = "vpc-0123456789abcdef0"
    vpc_cidr_blocks                            = ["10.0.0.0/16"]
    subnet_ids                                 = ["subnet-1", "subnet-2"]
    onprem_cidrs                               = ["192.168.0.0/16"]
    certificate_arn                            = "arn:aws:acm:eu-west-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"
    hostname                                   = "aidlc.internal.example.com"
    private_zone_name                          = "internal.example.com"
    endpoint_subnet_count                      = 2
    s3_endpoint_network_interface_ids          = ["eni-s3a", "eni-s3b"]
    execute_api_endpoint_network_interface_ids = ["eni-apia", "eni-apib"]
    frontend_bucket_name                       = "test-frontend"
    rest_api_id                                = "abc123"
    rest_api_stage                             = "test"
  }

  assert {
    condition     = aws_lb.this.internal && aws_lb.this.drop_invalid_header_fields
    error_message = "The ingress load balancer must be internal and drop invalid headers."
  }
  assert {
    condition = (
      length(aws_vpc_security_group_ingress_rule.https_from_onprem) == 1 &&
      aws_vpc_security_group_ingress_rule.https_from_onprem["192.168.0.0/16"].from_port == 443
    )
    error_message = "Only the on-premises CIDRs may reach the load balancer, on 443."
  }
  assert {
    condition     = alltrue([for rule in aws_vpc_security_group_egress_rule.endpoints : rule.cidr_ipv4 == "10.0.0.0/16"])
    error_message = "The load balancer may only send traffic inside the VPC."
  }
  assert {
    condition = (
      one([for t in aws_lb_listener_rule.api.transform : one(one(t.host_header_rewrite_config).rewrite).replace if t.type == "host-header-rewrite"]) == "abc123.execute-api.eu-west-1.amazonaws.com" &&
      one([for t in aws_lb_listener_rule.api.transform : one(one(t.url_rewrite_config).rewrite).replace if t.type == "url-rewrite"]) == "/test/api/$1"
    )
    error_message = "/api/* must be rewritten to the private API's host and stage path."
  }
  assert {
    condition = (
      one([for t in aws_lb_listener_rule.spa.transform : one(one(t.host_header_rewrite_config).rewrite).replace if t.type == "host-header-rewrite"]) == "test-frontend.s3.eu-west-1.amazonaws.com" &&
      one([for t in aws_lb_listener_rule.spa.transform : one(one(t.url_rewrite_config).rewrite).replace if t.type == "url-rewrite"]) == "/index.html"
    )
    error_message = "SPA routes must be rewritten to the bundle's index.html in the bucket."
  }
  assert {
    condition     = aws_lb_listener.https.ssl_policy == "ELBSecurityPolicy-TLS13-1-2-2021-06" && length(aws_lb_target_group_attachment.s3) == 2
    error_message = "The listener must use the TLS 1.3 policy and register one S3 endpoint address per subnet."
  }
  # authenticate-oidc, authenticate-cognito and jwt-validation all call the IdP
  # or its JWKS over the internet, which this profile has no route to. The ALB
  # only routes; tokens are checked by API Gateway and the in-VPC verifiers.
  assert {
    condition = alltrue([
      for rule in [aws_lb_listener_rule.api, aws_lb_listener_rule.yjs, aws_lb_listener_rule.spa] :
      alltrue([for action in rule.action : action.type == "forward"])
    ]) && alltrue([for action in aws_lb_listener.https.default_action : action.type == "fixed-response"])
    error_message = "The private ingress must not use ALB authentication or JWT validation actions: they need internet access to the IdP."
  }
}

run "root_private_profile_requires_acknowledgement" {
  command = plan

  variables {
    aws_region                      = "eu-west-1"
    network_profile                 = "private"
    onprem_cidrs                    = ["192.168.0.0/16"]
    app_domain                      = "aidlc.internal.example.com"
    private_ingress_certificate_arn = "arn:aws:acm:eu-west-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"
    lambda_vpc_scope                = "all"
  }

  expect_failures = [terraform_data.private_profile_preconditions]
}

run "root_private_profile_requires_all_lambdas_in_vpc" {
  command = plan

  variables {
    aws_region                       = "eu-west-1"
    network_profile                  = "private"
    private_profile_acknowledge_gaps = true
    onprem_cidrs                     = ["192.168.0.0/16"]
    app_domain                       = "aidlc.internal.example.com"
    private_ingress_certificate_arn  = "arn:aws:acm:eu-west-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"
  }

  expect_failures = [terraform_data.private_profile_preconditions]
}
