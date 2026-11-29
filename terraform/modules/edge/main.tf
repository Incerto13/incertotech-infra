# edge — one environment's public entry point: ACM certificate + CloudFront
# distribution + Route53 alias records. Used by ../../staging and ../../production.
#
# This is the whole "never expires" design. ACM issues and renews the
# certificate; CloudFront serves it and redirects 80 -> 443; nothing inside the
# cluster holds a certificate. CloudFront reaches the k3s node over plain HTTP
# (the node's security group admits CloudFront's ranges only) and forwards the
# viewer's Host header so Traefik can route by hostname.
#
# DNS: every record goes into one zone, var.zone_id — the incertotech.com apex
# (../../dns). Each host gets an A record that points at the compose instance
# (var.legacy_ipv4) while cutover = false and at CloudFront once it is true;
# flipping it back is a real rollback. AAAA records exist only after cutover
# (the compose instances have no IPv6).

terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

locals {
  apex = var.hosts[0]
}

# ───────────────────────────── certificate ─────────────────────────────
# ACM for CloudFront must live in us-east-1, which is also our only region.
#
# Two names, whatever the number of hosts: the apex and a wildcard one level
# below it (*.incertotech.com, *.staging.incertotech.com). Listing every host
# ran into ACM's "Domain names per ACM certificate" quota (L-FB94F0B0, 10), and
# replaced the certificate each time an app was added. A wildcard's usual risk,
# one leaked key for every subdomain, doesn't apply: ACM never exports the key.
# Every host must be exactly one label below the apex (a wildcard covers one
# level only); the check below fails the plan if one isn't.

resource "aws_acm_certificate" "this" {
  domain_name               = local.apex
  subject_alternative_names = ["*.${local.apex}"]
  validation_method         = "DNS"

  lifecycle {
    create_before_destroy = true

    precondition {
      condition = alltrue([
        for h in slice(var.hosts, 1, length(var.hosts)) :
        endswith(h, ".${local.apex}") && !strcontains(trimsuffix(h, ".${local.apex}"), ".")
      ])
      error_message = "Every host after the first must be exactly one label below ${local.apex}, or the *.${local.apex} certificate won't cover it."
    }
  }

  tags = { Name = "incertotech-${var.env}" }
}

# ACM validates "x" and "*.x" with the same CNAME, so the wildcard's entry is
# skipped rather than written twice. Keyed by domain name, so the apex's record
# keeps its state address from when every host was on the certificate.
resource "aws_route53_record" "acm_validation" {
  for_each = {
    for dvo in aws_acm_certificate.this.domain_validation_options :
    dvo.domain_name => {
      name   = dvo.resource_record_name
      record = dvo.resource_record_value
      type   = dvo.resource_record_type
    } if !startswith(dvo.domain_name, "*.")
  }

  zone_id         = var.zone_id
  name            = each.value.name
  type            = each.value.type
  ttl             = 300
  records         = [each.value.record]
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "this" {
  certificate_arn         = aws_acm_certificate.this.arn
  validation_record_fqdns = [for r in aws_route53_record.acm_validation : r.fqdn]
}

# ───────────────────────────── CloudFront ─────────────────────────────

# AWS-managed policies: no caching at all (these are dynamic demo apps), and
# forward every viewer header/cookie/query string — including Host — to origin.
data "aws_cloudfront_cache_policy" "caching_disabled" {
  name = "Managed-CachingDisabled"
}

data "aws_cloudfront_origin_request_policy" "all_viewer" {
  # Everything the viewer sent, plus CloudFront's own headers. The agents
  # (golang-citibike-agent, fastapi-restaurant-agent) read
  # CloudFront-Viewer-Address to rate-limit by visitor IP.
  name = "Managed-AllViewerAndCloudFrontHeaders-2022-06"
}

resource "aws_cloudfront_distribution" "this" {
  enabled         = true
  comment         = "incertotech ${var.env}"
  aliases         = var.hosts
  price_class     = "PriceClass_100" # US/Canada/Europe edges — cheapest
  http_version    = "http2and3"
  is_ipv6_enabled = true

  origin {
    origin_id   = "k3s"
    domain_name = var.origin_dns_name

    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "http-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  default_cache_behavior {
    target_origin_id         = "k3s"
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods           = ["GET", "HEAD"]
    compress                 = true
    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer.id
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn      = aws_acm_certificate_validation.this.certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }

  tags = { Name = "incertotech-${var.env}" }
}

# ───────────────────────────── DNS ─────────────────────────────

resource "aws_route53_record" "a" {
  for_each = var.cutover || var.legacy_ipv4 != null ? toset(var.hosts) : toset([])

  zone_id = var.zone_id
  name    = each.value
  type    = "A"

  # before cutover (and on rollback): the docker-compose instance
  ttl     = var.cutover ? null : 300
  records = var.cutover ? null : [var.legacy_ipv4]

  dynamic "alias" {
    for_each = var.cutover ? [1] : []
    content {
      name                   = aws_cloudfront_distribution.this.domain_name
      zone_id                = aws_cloudfront_distribution.this.hosted_zone_id
      evaluate_target_health = false
    }
  }

  allow_overwrite = true
}

resource "aws_route53_record" "aaaa" {
  for_each = var.cutover ? toset(var.hosts) : toset([])

  zone_id = var.zone_id
  name    = each.value
  type    = "AAAA"

  alias {
    name                   = aws_cloudfront_distribution.this.domain_name
    zone_id                = aws_cloudfront_distribution.this.hosted_zone_id
    evaluate_target_health = false
  }

  allow_overwrite = true
}

# Before the 2026-10-07 DNS fold these records lived in one hosted zone per
# host. Forget them without deleting: the old zones keep answering for 48h
# after the fold (resolvers may cache their nameservers) and are then deleted
# whole by bin/dns-fold.sh --delete. The apex copies are imported by the
# calling root. No-ops for a root that never had them.
removed {
  from = aws_route53_record.alias
  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_route53_record.alias_ipv6
  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_route53_record.validation
  lifecycle {
    destroy = false
  }
}
