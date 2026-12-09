variable "name_prefix" {
  description = "Prefix for resource names"
  type        = string
}

variable "region" {
  description = "Deployment Region, for the S3 and execute-api hostnames the rules rewrite to"
  type        = string
}

variable "vpc_id" {
  description = "VPC of the load balancer and the interface endpoints"
  type        = string
}

variable "vpc_cidr_blocks" {
  description = "IPv4 CIDR blocks of the VPC; the load balancer may reach the endpoints in them on 443"
  type        = list(string)
}

variable "subnet_ids" {
  description = "Private subnets of the internal load balancer, in at least two Availability Zones"
  type        = list(string)
}

variable "onprem_cidrs" {
  description = "On-premises client CIDRs allowed to reach the load balancer on 443"
  type        = list(string)

  validation {
    condition     = length(var.onprem_cidrs) > 0 && alltrue([for c in var.onprem_cidrs : can(cidrhost(c, 0)) && c != "0.0.0.0/0"])
    error_message = "onprem_cidrs must list at least one IPv4 CIDR, and not 0.0.0.0/0."
  }
}

variable "certificate_arn" {
  description = "ACM certificate in the deployment Region for hostname: public ACM, or issued by AWS Private CA and trusted by the clients"
  type        = string
}

variable "hostname" {
  description = "Application hostname users type, for example aidlc.internal.example.com"
  type        = string
}

variable "private_zone_name" {
  description = "Private hosted zone to create for hostname, for example internal.example.com. Empty creates none (DNS managed elsewhere: point hostname at the dns_name output)"
  type        = string
  default     = ""
}

variable "endpoint_subnet_count" {
  description = "Number of subnets the S3 and execute-api interface endpoints have a network interface in (one target per interface). Known at plan time, unlike the interface IDs"
  type        = number
}

variable "s3_endpoint_network_interface_ids" {
  description = "Network interfaces of the S3 interface endpoint"
  type        = list(string)
}

variable "execute_api_endpoint_network_interface_ids" {
  description = "Network interfaces of the execute-api interface endpoint"
  type        = list(string)
}

variable "frontend_bucket_name" {
  description = "Bucket holding the SPA bundle"
  type        = string
}

variable "rest_api_id" {
  description = "ID of the private REST API"
  type        = string
}

variable "rest_api_stage" {
  description = "Stage of the REST API that /api/* maps to"
  type        = string
}

variable "yjs_port" {
  description = "Container port of the Yjs server"
  type        = number
  default     = 1234
}

variable "access_logs_bucket_name" {
  description = "Bucket for load balancer access logs. Empty turns them off"
  type        = string
  default     = ""
}

variable "tags" {
  description = "Tags to apply to resources"
  type        = map(string)
  default     = {}
}
