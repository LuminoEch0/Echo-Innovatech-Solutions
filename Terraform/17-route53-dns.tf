
resource "aws_route53_zone" "internal" {
  name = "internal.domain"

  vpc {
    vpc_id = aws_vpc.main.id
  }

  tags = { Name = "internal-domain-phz" }
}

resource "aws_route53_record" "grafana" {
  zone_id = aws_route53_zone.internal.zone_id
  name    = "grafana.internal.domain"
  type    = "A"
  ttl     = 60
  records = [aws_instance.monitoring_server.private_ip]
}

resource "aws_route53_record" "prometheus" {
  zone_id = aws_route53_zone.internal.zone_id
  name    = "prometheus.internal.domain"
  type    = "A"
  ttl     = 60
  records = [aws_instance.monitoring_server.private_ip]
}

resource "aws_route53_record" "vpn" {
  zone_id = aws_route53_zone.internal.zone_id
  name    = "tunnel.internal.domain"
  type    = "A"
  ttl     = 60
  records = [aws_instance.tunnel.private_ip]
}

resource "aws_route53_record" "portal" {
  zone_id = aws_route53_zone.internal.zone_id
  name    = "portal.internal.domain"
  type    = "A"

  alias {
    name                   = aws_lb.cluster_nlb.dns_name
    zone_id                = aws_lb.cluster_nlb.zone_id
    evaluate_target_health = true
  }
}

resource "aws_route53_record" "keycloak" {
  zone_id = aws_route53_zone.internal.zone_id
  name    = "keycloak.internal.domain"
  type    = "A"
  ttl     = 60
  records = [var.keycloak_ip]
}

resource "aws_route53_record" "k3s_api" {
  zone_id = aws_route53_zone.internal.zone_id
  name    = "k3s.internal.domain"
  type    = "A"
  ttl     = 60
  records = [var.k3s_server_ip]
}