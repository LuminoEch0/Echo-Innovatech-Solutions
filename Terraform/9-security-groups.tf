# ============================================================
# 1. Application Load Balancer Security Group
# ============================================================
resource "aws_security_group" "alb_sg" {
  name        = "alb-security-group"
  description = "Allow public HTTP/HTTPS traffic to the ALB"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "alb-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "alb_http_in" {
  security_group_id = aws_security_group.alb_sg.id
  description       = "HTTP from Internet"
  from_port         = 80
  to_port           = 80
  ip_protocol       = "tcp"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "alb_https_in" {
  security_group_id = aws_security_group.alb_sg.id
  description       = "HTTPS from Internet"
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "alb_all_out" {
  security_group_id = aws_security_group.alb_sg.id
  description       = "Allow all outbound traffic"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# ============================================================
# 2. OpenVPN Server Security Group
# ============================================================
resource "aws_security_group" "vpn_sg" {
  name        = "vpn-security-group"
  description = "Allow VPN connection from management network"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "vpn-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "vpn_openvpn_in" {
  security_group_id = aws_security_group.vpn_sg.id
  description       = "OpenVPN UDP"
  from_port         = 1194
  to_port           = 1194
  ip_protocol       = "udp"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "vpn_ssh_in" {
  security_group_id = aws_security_group.vpn_sg.id
  description       = "SSH Access"
  from_port         = 22
  to_port           = 22
  ip_protocol       = "tcp"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "vpn_all_out" {
  security_group_id = aws_security_group.vpn_sg.id
  description       = "Allow all outbound traffic"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# ============================================================
# 3. Web Servers Security Group
# ============================================================
resource "aws_security_group" "web_sg" {
  name        = "web-servers-security-group"
  description = "Allow HTTP from ALB and SSH/Monitoring internally"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "web-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "web_http_from_alb" {
  security_group_id            = aws_security_group.web_sg.id
  description                  = "HTTP traffic from ALB only"
  from_port                    = 80
  to_port                      = 80
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.alb_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "web_ssh_from_vpn" {
  security_group_id            = aws_security_group.web_sg.id
  description                  = "SSH management from VPN server"
  from_port                    = 22
  to_port                      = 22
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.vpn_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "web_node_exporter_from_monitoring" {
  security_group_id            = aws_security_group.web_sg.id
  description                  = "Node Exporter metrics from Monitoring"
  from_port                    = 9100
  to_port                      = 9100
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.monitoring_sg.id
}

resource "aws_vpc_security_group_egress_rule" "web_all_out" {
  security_group_id = aws_security_group.web_sg.id
  description       = "Allow outbound to pull updates via NAT Gateway"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# ============================================================
# 4. Monitoring Server Security Group
# ============================================================
resource "aws_security_group" "monitoring_sg" {
  name        = "monitoring-security-group"
  description = "Allow Grafana/Prometheus dashboard access via VPN"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "monitoring-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "monitoring_ui_from_tunnel" {
  security_group_id            = aws_security_group.monitoring_sg.id
  description                  = "Prometheus/Grafana web UI from tunnel"
  from_port                    = 3000
  to_port                      = 3000
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.tunnel_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "monitoring_ui_from_onprem" {
  security_group_id = aws_security_group.monitoring_sg.id
  description       = "Grafana 3000 from on-prem lab via IPsec"
  from_port         = 3000
  to_port           = 3000
  ip_protocol       = "tcp"
  cidr_ipv4         = var.onprem_cidr
}

resource "aws_vpc_security_group_ingress_rule" "monitoring_ssh_from_vpn" {
  security_group_id            = aws_security_group.monitoring_sg.id
  description                  = "SSH from VPN"
  from_port                    = 22
  to_port                      = 22
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.vpn_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "monitoring_prom_from_tunnel" {
  security_group_id            = aws_security_group.monitoring_sg.id
  description                  = "Prometheus remote-write from tunnel (Alloy push)"
  from_port                    = 9090
  to_port                      = 9090
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.tunnel_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "monitoring_prom_from_cidrs" {
  for_each          = toset([var.onprem_cidr, "10.0.50.0/24", "10.0.51.0/24"])
  security_group_id = aws_security_group.monitoring_sg.id
  description       = "Prometheus remote-write from on-prem runner and CS3 cluster tier (${each.key})"
  from_port         = 9090
  to_port           = 9090
  ip_protocol       = "tcp"
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_ingress_rule" "monitoring_loki_from_vpc" {
  security_group_id = aws_security_group.monitoring_sg.id
  description       = "Loki push API from VPC (includes CS3 cluster tier)"
  from_port         = 3100
  to_port           = 3100
  ip_protocol       = "tcp"
  cidr_ipv4         = "10.0.0.0/16"
}

resource "aws_vpc_security_group_ingress_rule" "monitoring_syslog_udp_from_onprem" {
  security_group_id = aws_security_group.monitoring_sg.id
  description       = "pfSense syslog UDP 514"
  from_port         = 514
  to_port           = 514
  ip_protocol       = "udp"
  cidr_ipv4         = var.onprem_cidr
}

resource "aws_vpc_security_group_ingress_rule" "monitoring_syslog_tcp_from_onprem" {
  security_group_id = aws_security_group.monitoring_sg.id
  description       = "pfSense syslog TCP 514"
  from_port         = 514
  to_port           = 514
  ip_protocol       = "tcp"
  cidr_ipv4         = var.onprem_cidr
}

resource "aws_vpc_security_group_egress_rule" "monitoring_all_out" {
  security_group_id = aws_security_group.monitoring_sg.id
  description       = "Allow all outbound traffic to scrape targets"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# ============================================================
# 5. PostgreSQL RDS Database Security Group
# ============================================================
resource "aws_security_group" "db_sg" {
  name        = "db-security-group"
  description = "Allow PostgreSQL access strictly from Web and VPN"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "db-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "db_pg_from_web" {
  security_group_id            = aws_security_group.db_sg.id
  description                  = "PostgreSQL from Web instances"
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.web_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "db_pg_from_vpn" {
  security_group_id            = aws_security_group.db_sg.id
  description                  = "PostgreSQL management from VPN"
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.vpn_sg.id
}

# ============================================================
# 6. SOAR Tunnel Security Group
# ============================================================
resource "aws_security_group" "tunnel_sg" {
  name        = "tunnel-security-group"
  description = "SOAR tunnel: IPsec responder + DNS bridge"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "tunnel-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "tunnel_ikev2_in" {
  security_group_id = aws_security_group.tunnel_sg.id
  description       = "IKEv2 key exchange (PSK-protected)"
  from_port         = 500
  to_port           = 500
  ip_protocol       = "udp"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "tunnel_natt_in" {
  security_group_id = aws_security_group.tunnel_sg.id
  description       = "IPsec NAT-T - pfSense peer is behind NAT"
  from_port         = 4500
  to_port           = 4500
  ip_protocol       = "udp"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "tunnel_all_from_onprem" {
  for_each          = toset([var.onprem_cidr, "172.16.20.0/24"])
  security_group_id = aws_security_group.tunnel_sg.id
  description       = "All traffic from the lab via IPsec (${each.key})"
  ip_protocol       = "-1"
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_ingress_rule" "tunnel_all_from_vpc" {
  security_group_id = aws_security_group.tunnel_sg.id
  description       = "All traffic from the VPC (transit + DNS to dnsmasq)"
  ip_protocol       = "-1"
  cidr_ipv4         = "10.0.0.0/16"
}

resource "aws_vpc_security_group_ingress_rule" "tunnel_ssh_from_vpn" {
  security_group_id            = aws_security_group.tunnel_sg.id
  description                  = "SSH via OpenVPN management plane only"
  from_port                    = 22
  to_port                      = 22
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.vpn_sg.id
}

resource "aws_vpc_security_group_egress_rule" "tunnel_all_out" {
  security_group_id = aws_security_group.tunnel_sg.id
  description       = "Allow all outbound"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# ============================================================
# 7. k3s Cluster Security Group
# ============================================================
resource "aws_security_group" "cluster_sg" {
  name        = "cluster-security-group"
  description = "k3s nodes: NLB health+ingress, Keycloak, HRM, node-to-node"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "cluster-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "cluster_traefik_from_nlb" {
  security_group_id            = aws_security_group.cluster_sg.id
  description                  = "Traefik ingress NodePort from the NLB"
  from_port                    = 30080
  to_port                      = 30080
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.nlb_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "cluster_ssh_from_vpn" {
  security_group_id            = aws_security_group.cluster_sg.id
  description                  = "SSH management via OpenVPN bastion"
  from_port                    = 22
  to_port                      = 22
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.vpn_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "cluster_self_all" {
  security_group_id            = aws_security_group.cluster_sg.id
  description                  = "Flannel VXLAN + all node traffic inside the cluster SG"
  ip_protocol                  = "-1"
  referenced_security_group_id = aws_security_group.cluster_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "cluster_metrics_from_monitoring" {
  security_group_id            = aws_security_group.cluster_sg.id
  description                  = "Node metrics from monitoring (Alloy/Node-Exporter)"
  from_port                    = 9100
  to_port                      = 9100
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.monitoring_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "cluster_api_from_onprem" {
  security_group_id = aws_security_group.cluster_sg.id
  description       = "k3s API from the on-prem runner via the IPsec tunnel"
  from_port         = 6443
  to_port           = 6443
  ip_protocol       = "tcp"
  cidr_ipv4         = var.onprem_cidr
}

resource "aws_vpc_security_group_egress_rule" "cluster_all_out" {
  security_group_id = aws_security_group.cluster_sg.id
  description       = "Registry, ECR, Keycloak, HRM RDS, S3, internet via NAT"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# ============================================================
# 8. Internal NLB Security Group
# ============================================================
resource "aws_security_group" "nlb_sg" {
  name        = "cluster-nlb-security-group"
  description = "Internal NLB in front of the k3s Traefik ingress"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "cluster-nlb-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "nlb_https_from_onprem" {
  for_each          = toset([var.onprem_cidr, "172.16.20.0/24"])
  security_group_id = aws_security_group.nlb_sg.id
  description       = "Portal HTTPS from the on-prem lab via IPsec (${each.key})"
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_ingress_rule" "nlb_https_from_vpc" {
  security_group_id = aws_security_group.nlb_sg.id
  description       = "Portal HTTPS from the VPC"
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
  cidr_ipv4         = "10.0.0.0/16"
}

resource "aws_vpc_security_group_ingress_rule" "nlb_http_from_onprem" {
  for_each          = toset([var.onprem_cidr, "172.16.20.0/24"])
  security_group_id = aws_security_group.nlb_sg.id
  description       = "Portal HTTP callback from the on-prem lab via IPsec (${each.key})"
  from_port         = 80
  to_port           = 80
  ip_protocol       = "tcp"
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_ingress_rule" "nlb_http_from_vpc" {
  security_group_id = aws_security_group.nlb_sg.id
  description       = "Portal HTTP callback from the VPC"
  from_port         = 80
  to_port           = 80
  ip_protocol       = "tcp"
  cidr_ipv4         = "10.0.0.0/16"
}

resource "aws_vpc_security_group_egress_rule" "nlb_all_out" {
  security_group_id = aws_security_group.nlb_sg.id
  description       = "Forward to Traefik NodePort on the nodes"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# ============================================================
# 9. Keycloak IdP Security Group
# ============================================================
resource "aws_security_group" "keycloak_sg" {
  name        = "keycloak-security-group"
  description = "Keycloak IdP: HTTPS from NLB + cluster nodes, SSH via bastion"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "keycloak-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "keycloak_https_from_cluster" {
  security_group_id            = aws_security_group.keycloak_sg.id
  description                  = "HTTPS from the cluster nodes (token validation)"
  from_port                    = 8443
  to_port                      = 8443
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.cluster_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "keycloak_https_from_nlb" {
  security_group_id            = aws_security_group.keycloak_sg.id
  description                  = "HTTPS from the NLB (login redirects)"
  from_port                    = 8443
  to_port                      = 8443
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.nlb_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "keycloak_https_from_onprem" {
  for_each          = toset([var.onprem_cidr, "172.16.20.0/24"])
  security_group_id = aws_security_group.keycloak_sg.id
  description       = "HTTPS from on-prem HR users via IPsec (${each.key})"
  from_port         = 8443
  to_port           = 8443
  ip_protocol       = "tcp"
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_ingress_rule" "keycloak_ssh_from_vpn" {
  security_group_id            = aws_security_group.keycloak_sg.id
  description                  = "SSH management via OpenVPN bastion"
  from_port                    = 22
  to_port                      = 22
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.vpn_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "keycloak_metrics_from_monitoring" {
  security_group_id            = aws_security_group.keycloak_sg.id
  description                  = "Node metrics from monitoring"
  from_port                    = 9100
  to_port                      = 9100
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.monitoring_sg.id
}

resource "aws_vpc_security_group_egress_rule" "keycloak_all_out" {
  security_group_id = aws_security_group.keycloak_sg.id
  description       = "HRM RDS, internet (image pulls), DNS"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# ============================================================
# 10. SOAR Webhook Task Security Group
# ============================================================
resource "aws_security_group" "soar_sg" {
  name        = "soar-task-security-group"
  description = "SOAR webhook listener: ingress only from monitoring (Grafana)"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "soar-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "soar_webhook_from_monitoring" {
  security_group_id            = aws_security_group.soar_sg.id
  description                  = "Alert webhook from Grafana"
  from_port                    = 8080
  to_port                      = 8080
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.monitoring_sg.id
}

resource "aws_vpc_security_group_egress_rule" "soar_all_out" {
  security_group_id = aws_security_group.soar_sg.id
  description       = "Discord / DDB / CloudWatch / SQS via NAT + endpoints"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# ============================================================
# 11. HRM PostgreSQL RDS Security Group
# ============================================================
resource "aws_security_group" "hrm_db_sg" {
  name        = "hrm-db-security-group"
  description = "HRM RDS: PostgreSQL from cluster nodes and Keycloak host only"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "hrm-db-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "hrm_db_pg_from_cluster" {
  security_group_id            = aws_security_group.hrm_db_sg.id
  description                  = "PostgreSQL from the portal backend pods"
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.cluster_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "hrm_db_pg_from_keycloak" {
  security_group_id            = aws_security_group.hrm_db_sg.id
  description                  = "PostgreSQL from the Keycloak host"
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.keycloak_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "hrm_db_pg_from_vpn" {
  security_group_id            = aws_security_group.hrm_db_sg.id
  description                  = "PostgreSQL management from the bastion (schema seeds)"
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.vpn_sg.id
}