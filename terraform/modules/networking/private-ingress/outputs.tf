output "alb_arn" {
  description = "ARN of the internal load balancer"
  value       = aws_lb.this.arn
}

output "dns_name" {
  description = "DNS name of the internal load balancer; point the application hostname at it when DNS is managed outside this module"
  value       = aws_lb.this.dns_name
}

output "zone_id" {
  description = "Hosted zone ID of the load balancer, for alias records"
  value       = aws_lb.this.zone_id
}

output "security_group_id" {
  description = "Security group of the load balancer"
  value       = aws_security_group.alb.id
}

output "yjs_target_group_arn" {
  description = "Target group the Yjs ECS service registers its tasks in"
  value       = aws_lb_target_group.yjs.arn
}

output "private_zone_id" {
  description = "ID of the private hosted zone, or null when none is created"
  value       = one(aws_route53_zone.private[*].zone_id)
}
