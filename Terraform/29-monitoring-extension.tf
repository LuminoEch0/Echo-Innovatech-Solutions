# ============================================================
# CS3 M2 — Variables + monitoring extension:
#   · new variables (node IPs, portal hostname constant)
#   · monitoring SG: Prometheus scrape of the NLB entry path
#   · note the new Alloy agents need no SG change — they push TO the
#     existing 9090/3100 rules which already allow the VPC CIDR
# ============================================================

variable "k3s_server_ip" {
  type        = string
  description = "Fixed private IP of the k3s server node"
  default     = "10.0.50.10"
}

variable "k3s_agent_ip" {
  type        = string
  description = "Fixed private IP of the k3s agent node"
  default     = "10.0.51.10"
}

variable "keycloak_ip" {
  type        = string
  description = "Fixed private IP of the Keycloak host"
  default     = "10.0.50.20"
}

variable "portal_hostname" {
  type        = string
  description = "Public-zone hostname for the recorded demo"
  default     = "portal.echo-innovatech.link"
}

# The monitoring SG already lets the VPC (10.0.0.0/16) push metrics
# and logs to 9090/3100 — the cluster and Keycloak Alloy agents ride
# that existing rule. The ONE new inbound is Prometheus scraping the
# Traefik ingress through the NLB (health of the entry path itself):
resource "aws_security_group_rule" "monitoring_scrape_nlb" {
  type              = "ingress"
  description       = "NLB health-check responses to Prometheus scrape"
  security_group_id = aws_security_group.monitoring_sg.id
  from_port         = 0
  to_port           = 0
  protocol          = "-1"
  cidr_blocks       = ["10.0.50.0/24", "10.0.51.0/24"]
}

# Public hosted zone: portal hostname -> NLB for the recorded demo.
# If you already own a public zone in this account, set the variable
# below; otherwise delete this block and add the record manually in
# Route53 after the first apply (Build Notes documents both paths).
variable "public_zone_id" {
  type        = string
  default     = ""
  description = "Existing public hosted zone ID for the demo A record (optional)"
}

locals {
  has_public_zone = var.public_zone_id != ""
}

resource "aws_route53_record" "portal_public" {
  count   = local.has_public_zone ? 1 : 0
  zone_id = var.public_zone_id
  name    = var.portal_hostname
  type    = "A"
  ttl     = 60
  records = [aws_lb.cluster_nlb.dns_name]
}

# Prometheus scrape of the entry path — appended config goes to the
# monitoring server on build (see 13-vpn-monitoring.tf: the
# prometheus.yml heredoc gains one more job). Because that heredoc is
# inline in the existing file, the CS3 job block is delivered by the
# pipeline's tfvars file and the note in Build Notes says to append
# this exact block to the prometheus.yml heredoc in 13-vpn-monitoring.tf:
#
#   - job_name: 'k3s-cluster'
#     static_configs:
#       - targets: ['k3s.internal.domain:9100', 'keycloak.internal.domain:9100']
#
# (Both targets are Node Exporter endpoints of the new hosts; the
#  existing 'web-servers' job's ec2_sd pattern is unchanged because
#  the new nodes carry the same Alloy push path instead.)
