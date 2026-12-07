# ============================================================
# CS3 M1 — Internal NLB: single entry point to the k3s cluster.
# Target group = Traefik ingress NodePort 30080 on both nodes.
# Internal-only: on-prem users reach portal.internal.domain via the
# IPsec tunnel; the public-zone A record (28 file) resolves the
# same name for the demo, sessions stay Keycloak-gated.
# ============================================================

resource "aws_lb" "cluster_nlb" {
  name               = "k3s-cluster-nlb"
  internal           = true
  load_balancer_type = "network"
  security_groups    = [aws_security_group.nlb_sg.id]

  subnets = [
    aws_subnet.cluster_1a.id,
    aws_subnet.cluster_1b.id
  ]

  tags = { Name = "k3s-cluster-nlb" }
}

resource "aws_lb_target_group" "traefik_ingress" {
  name     = "k3s-traefik-ingress-tg"
  port     = 30080
  protocol = "TCP"
  vpc_id   = aws_vpc.main.id

  health_check {
    protocol            = "TCP"
    port                = "30080"
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }

  tags = { Name = "k3s-traefik-tg" }
}

resource "aws_lb_target_group_attachment" "traefik_nodes" {
  target_group_arn = aws_lb_target_group.traefik_ingress.arn
  target_id        = aws_instance.k3s_server.id
  port             = 30080
}

# readable — server first, agent second, one list, both nodes.
resource "aws_lb_target_group_attachment" "traefik_agent" {
  target_group_arn = aws_lb_target_group.traefik_ingress.arn
  target_id        = aws_instance.k3s_agent.id
  port             = 30080
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.cluster_nlb.arn
  port              = "443"
  protocol          = "TLS"
  certificate_arn   = aws_acm_certificate.web.arn # the same as cs2
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.traefik_ingress.arn
  }
}

# Plain HTTP listener too: the demo recording opens the portal by name
# and browsers try https first, but redirect logic lives at Traefik —
# one line, saves a "why is my page blank" moment during the demo.
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.cluster_nlb.arn
  port              = "80"
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.traefik_ingress.arn
  }
}
