# Private ingress for network_profile = "private": one internal Application
# Load Balancer that on-premises browsers reach over Direct Connect (or a
# Transit Gateway), in place of the CloudFront distribution.
#
# It keeps the same single-origin layout the SPA expects:
#
#   https://<hostname>/        -> S3 interface endpoint (SPA bundle)
#   https://<hostname>/api/*   -> execute-api interface endpoint (private REST API)
#   https://<hostname>/yjs*    -> Yjs ECS tasks (target group shared with the
#                                 yjs-server module)
#
# Both endpoint target groups register the endpoints' own private IPs. ALB rule
# transforms rewrite the Host header and the path, so the bucket needs no
# special name and the API keeps its default execute-api hostname:
#
#   - SPA:  Host -> <bucket>.s3.<region>.amazonaws.com; any path without a file
#           extension -> /index.html (the CloudFront Function's job today).
#   - API:  Host -> <api id>.execute-api.<region>.amazonaws.com;
#           /api/<rest> -> /<stage>/api/<rest> (the CloudFront origin path).
#
# Nothing here is reachable from the internet: the load balancer is internal,
# the VPC has no internet gateway, and the security group admits only the
# on-premises CIDRs.

data "aws_network_interface" "s3" {
  count = var.endpoint_subnet_count
  id    = sort(var.s3_endpoint_network_interface_ids)[count.index]
}

data "aws_network_interface" "execute_api" {
  count = var.endpoint_subnet_count
  id    = sort(var.execute_api_endpoint_network_interface_ids)[count.index]
}

resource "aws_security_group" "alb" {
  name_prefix = "${var.name_prefix}-private-ingress"
  description = "Internal ALB for the private profile; HTTPS from on-premises CIDRs only"
  vpc_id      = var.vpc_id

  tags = merge(var.tags, { Name = "${var.name_prefix}-private-ingress" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "https_from_onprem" {
  for_each = toset(var.onprem_cidrs)

  security_group_id = aws_security_group.alb.id
  description       = "HTTPS from on premises"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = each.value
}

# Egress stays inside the VPC: the endpoint ENIs (443) and the Yjs tasks.
resource "aws_vpc_security_group_egress_rule" "endpoints" {
  for_each = toset(var.vpc_cidr_blocks)

  security_group_id = aws_security_group.alb.id
  description       = "HTTPS to the S3 and execute-api interface endpoints"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = each.value
}

# The Yjs tasks admit this group on their side (yjs-server
# ingress_security_group_ids); a reference from here would make the two
# modules depend on each other.
resource "aws_vpc_security_group_egress_rule" "yjs" {
  for_each = toset(var.vpc_cidr_blocks)

  security_group_id = aws_security_group.alb.id
  description       = "Yjs collaboration server"
  ip_protocol       = "tcp"
  from_port         = var.yjs_port
  to_port           = var.yjs_port
  cidr_ipv4         = each.value
}

resource "aws_lb" "this" {
  name                       = substr("${var.name_prefix}-private", 0, 32)
  internal                   = true
  load_balancer_type         = "application"
  security_groups            = [aws_security_group.alb.id]
  subnets                    = var.subnet_ids
  drop_invalid_header_fields = true

  dynamic "access_logs" {
    for_each = var.access_logs_bucket_name == "" ? [] : [1]
    content {
      bucket  = var.access_logs_bucket_name
      prefix  = "private-ingress"
      enabled = true
    }
  }

  tags = var.tags
}

resource "aws_lb_target_group" "s3" {
  name        = substr("${var.name_prefix}-spa", 0, 32)
  port        = 443
  protocol    = "HTTPS"
  target_type = "ip"
  vpc_id      = var.vpc_id

  # S3 answers an unauthenticated probe of the endpoint with 307 or 405.
  health_check {
    protocol = "HTTPS"
    path     = "/"
    matcher  = "200,307,403,405"
  }

  tags = var.tags
}

resource "aws_lb_target_group" "execute_api" {
  name        = substr("${var.name_prefix}-api", 0, 32)
  port        = 443
  protocol    = "HTTPS"
  target_type = "ip"
  vpc_id      = var.vpc_id

  # API Gateway answers a probe with no API ID with 403.
  health_check {
    protocol = "HTTPS"
    path     = "/"
    matcher  = "200,403"
  }

  tags = var.tags
}

resource "aws_lb_target_group_attachment" "s3" {
  count = var.endpoint_subnet_count

  target_group_arn = aws_lb_target_group.s3.arn
  target_id        = data.aws_network_interface.s3[count.index].private_ip
  port             = 443
}

resource "aws_lb_target_group_attachment" "execute_api" {
  count = var.endpoint_subnet_count

  target_group_arn = aws_lb_target_group.execute_api.arn
  target_id        = data.aws_network_interface.execute_api[count.index].private_ip
  port             = 443
}

# The Yjs ECS service registers its tasks here (yjs-server ingress_target_group_arns).
resource "aws_lb_target_group" "yjs" {
  name                 = substr("${var.name_prefix}-yjs-pv", 0, 32)
  port                 = var.yjs_port
  protocol             = "HTTP"
  target_type          = "ip"
  vpc_id               = var.vpc_id
  deregistration_delay = 30

  health_check {
    path    = "/healthz"
    matcher = "200"
  }

  tags = var.tags
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.certificate_arn

  default_action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      message_body = "Not found"
      status_code  = "404"
    }
  }

  tags = var.tags
}

resource "aws_lb_listener_rule" "api" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 10

  condition {
    path_pattern {
      values = ["/api/*"]
    }
  }

  transform {
    type = "host-header-rewrite"
    host_header_rewrite_config {
      rewrite {
        regex   = "^.*$"
        replace = "${var.rest_api_id}.execute-api.${var.region}.amazonaws.com"
      }
    }
  }

  transform {
    type = "url-rewrite"
    url_rewrite_config {
      rewrite {
        regex   = "^/api/(.*)$"
        replace = "/${var.rest_api_stage}/api/$1"
      }
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.execute_api.arn
  }

  tags = var.tags
}

resource "aws_lb_listener_rule" "yjs" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 20

  condition {
    path_pattern {
      values = ["/yjs", "/yjs/*"]
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.yjs.arn
  }

  tags = var.tags
}

resource "aws_lb_listener_rule" "spa" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 100

  condition {
    path_pattern {
      values = ["/*"]
    }
  }

  transform {
    type = "host-header-rewrite"
    host_header_rewrite_config {
      rewrite {
        regex   = "^.*$"
        replace = "${var.frontend_bucket_name}.s3.${var.region}.amazonaws.com"
      }
    }
  }

  # Client-side routes have no file extension: serve the SPA shell for them.
  transform {
    type = "url-rewrite"
    url_rewrite_config {
      rewrite {
        regex   = "^/[^.]*$"
        replace = "/index.html"
      }
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.s3.arn
  }

  tags = var.tags
}

# Private hosted zone for the application hostname, associated with the VPC.
# On-premises resolvers forward the zone to the Resolver inbound endpoint
# created by the networking module.
resource "aws_route53_zone" "private" {
  count = var.private_zone_name == "" ? 0 : 1

  name = var.private_zone_name

  vpc {
    vpc_id = var.vpc_id
  }

  tags = var.tags
}

resource "aws_route53_record" "app" {
  count = var.private_zone_name == "" ? 0 : 1

  zone_id = aws_route53_zone.private[0].zone_id
  name    = var.hostname
  type    = "A"

  alias {
    name                   = aws_lb.this.dns_name
    zone_id                = aws_lb.this.zone_id
    evaluate_target_health = true
  }
}
