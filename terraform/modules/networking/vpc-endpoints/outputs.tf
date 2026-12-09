output "s3_endpoint_id" {
  description = "S3 VPC endpoint ID"
  value       = aws_vpc_endpoint.s3.id
}

output "dynamodb_endpoint_id" {
  description = "DynamoDB VPC endpoint ID"
  value       = aws_vpc_endpoint.dynamodb.id
}

output "interface_endpoint_ids" {
  description = "Interface endpoint IDs by service suffix, the S3 interface endpoint included as \"s3\""
  value = merge(
    { for service, endpoint in aws_vpc_endpoint.interface : service => endpoint.id },
    { for endpoint in aws_vpc_endpoint.s3_interface : "s3" => endpoint.id },
  )
}

output "interface_network_interface_ids" {
  description = "Network interfaces of each interface endpoint, by service suffix"
  value = merge(
    { for service, endpoint in aws_vpc_endpoint.interface : service => endpoint.network_interface_ids },
    { for endpoint in aws_vpc_endpoint.s3_interface : "s3" => endpoint.network_interface_ids },
  )
}

output "gateway_prefix_list_ids" {
  description = "Prefix lists of the S3 and DynamoDB gateway endpoints, for security group egress"
  value       = [aws_vpc_endpoint.s3.prefix_list_id, aws_vpc_endpoint.dynamodb.prefix_list_id]
}
