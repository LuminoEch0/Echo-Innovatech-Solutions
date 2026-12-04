# 1. Application Load Balancer Security Group
resource "aws_security_group" "alb_sg" {
  name        = "alb-security-group"
  description = "Allow public HTTP/HTTPS traffic to the ALB"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "HTTP from Internet"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTPS from Internet"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "Allow all outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "alb-sg"
  }
}

# 2. OpenVPN Server Security Group
resource "aws_security_group" "vpn_sg" {
  name        = "vpn-security-group"
  description = "Allow VPN connection from management network"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "OpenVPN UDP"
    from_port   = 1194
    to_port     = 1194
    protocol    = "udp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "SSH Access"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "Allow all outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "vpn-sg"
  }
}

# 3. Web Servers Security Group
resource "aws_security_group" "web_sg" {
  name        = "web-servers-security-group"
  description = "Allow HTTP from ALB and SSH/Monitoring internally"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "HTTP traffic from ALB only"
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.alb_sg.id]
  }

  ingress {
    description     = "SSH management from VPN server"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.vpn_sg.id]
  }

    ingress {
    description     = "Node Exporter metrics from Monitoring"
    from_port       = 9100
    to_port         = 9100
    protocol        = "tcp"
    security_groups = [aws_security_group.monitoring_sg.id]
  }

  egress {
    description = "Allow outbound to pull updates via NAT Gateway"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "web-sg"
  }
}

# 4. Monitoring Server Security Group
resource "aws_security_group" "monitoring_sg" {
  name        = "monitoring-security-group"
  description = "Allow Grafana/Prometheus dashboard access via VPN"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "Prometheus/Grafana web UI from VPN"
    from_port       = 3000
    to_port         = 3000
    protocol        = "tcp"
    security_groups = [aws_security_group.tunnel_sg.id]
  }

  ingress {
    description     = "SSH from VPN"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.vpn_sg.id]
  }

    ingress {
    description     = "Prometheus remote-write from tunnel (Alloy push)"
    from_port       = 9090
    to_port         = 9090
    protocol        = "tcp"
    security_groups = [aws_security_group.tunnel_sg.id]
  }

  ingress {
    description     = "Prometheus remote-write from on-prem runner via tunnel"
    from_port       = 9090
    to_port         = 9090
    protocol        = "tcp"
    cidr_blocks     = [var.onprem_cidr]
  }
    ingress {
    description = "Grafana 3000 from on-prem lab via IPsec"
    from_port   = 3000
    to_port     = 3000
    protocol    = "tcp"
    cidr_blocks = [var.onprem_cidr]
  }

  ingress {
    description = "Loki push API from VPC (Alloy agent)"
    from_port   = 3100
    to_port     = 3100
    protocol    = "tcp"
    cidr_blocks = ["10.0.0.0/16"]
  }
  ingress {
    description = "pfSense syslog UDP 514"
    from_port   = 514
    to_port     = 514
    protocol    = "udp"
    cidr_blocks = [var.onprem_cidr]
  }
  ingress {
    description = "pfSense syslog TCP 514"
    from_port   = 514
    to_port     = 514
    protocol    = "tcp"
    cidr_blocks = [var.onprem_cidr]
  }

  egress {
    description = "Allow all outbound traffic to scrape targets"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "monitoring-sg"
  }
}

# Standalone rule to break circular dependency between web_sg and monitoring_sg
# resource "aws_security_group_rule" "web_node_exporter_from_monitoring" {
#   type                     = "ingress"
#   description              = "Node Exporter metrics for Monitoring server"
#   from_port                = 9100
#   to_port                  = 9100
#   protocol                 = "tcp"
#   security_group_id        = aws_security_group.web_sg.id
#   source_security_group_id = aws_security_group.monitoring_sg.id
# }

# 5. PostgreSQL RDS Database Security Group
resource "aws_security_group" "db_sg" {
  name        = "db-security-group"
  description = "Allow PostgreSQL access strictly from Web and VPN"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "PostgreSQL from Web instances"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.web_sg.id]
  }

  ingress {
    description     = "PostgreSQL management from VPN"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.vpn_sg.id]
  }

  tags = {
    Name = "db-sg"
  }
}

# 6. SG: IPsec from any peer (auth is the PSK), admin via OpenVPN only
resource "aws_security_group" "tunnel_sg" {
  name        = "tunnel-security-group"
  description = "SOAR tunnel: IPsec responder + DNS bridge"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "IKEv2 key exchange (PSK-protected)"
    from_port   = 500
    to_port     = 500
    protocol    = "udp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "IPsec NAT-T - pfSense peer is behind NAT"
    from_port   = 4500
    to_port     = 4500
    protocol    = "udp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "All traffic from the lab via IPsec (transit + DNS to dnsmasq)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [var.onprem_cidr]
  }

  ingress {
    description = "All traffic from the VPC (transit + DNS to dnsmasq)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["10.0.0.0/16"]
  }

  ingress {
    description     = "SSH via OpenVPN management plane only"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.vpn_sg.id]
  }

  egress {
    description = "Allow all outbound"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "tunnel-sg" }
}

resource "aws_security_group_rule" "monitoring_ingest_from_cluster" {
  type              = "ingress"
  description       = "Prometheus remote-write + Loki push from CS3 cluster tier"
  security_group_id = aws_security_group.monitoring_sg.id
  from_port         = 9090
  to_port           = 3100
  protocol          = "tcp"
  cidr_blocks       = ["10.0.50.0/24", "10.0.51.0/24"]
}

# IPsec Phase 2: the tunnel's rightsubnet must ALSO carry the
# workspace segment. Libreswan supports multiple traffic selectors
# via leftsubnet=10.0.0.0/16 unchanged; the pfSense side adds the
# second local network 172.16.20.0/24 (manual step, see Build Notes).
# Security-group side of the same requirement happens here:
resource "aws_security_group" "cluster_sg" {
  name        = "cluster-security-group"
  description = "k3s nodes: NLB health+ingress, Keycloak, HRM, node-to-node"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "Traefik ingress NodePort from the NLB"
    from_port   = 30080
    to_port     = 30080
    protocol    = "tcp"
    security_groups = [aws_security_group.nlb_sg.id]
  }

  ingress {
    description = "SSH management via OpenVPN bastion"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    security_groups = [aws_security_group.vpn_sg.id]
  }

  ingress {
    description = "Flannel VXLAN + all node traffic inside the cluster SG"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    self        = true
  }

  ingress {
    description = "Node metrics from monitoring (Alloy/Node-Exporter)"
    from_port   = 9100
    to_port     = 9100
    protocol    = "tcp"
    security_groups = [aws_security_group.monitoring_sg.id]
  }

  ingress {
    description = "k3s API from the on-prem runner via the IPsec tunnel"
    from_port   = 6443
    to_port     = 6443
    protocol    = "tcp"
    cidr_blocks = [var.onprem_cidr]
  }

  egress {
    description = "Registry, ECR, Keycloak, HRM RDS, S3, internet via NAT"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "cluster-sg" }
}

# NLB security group — the cluster's single entry door:
# HTTPS from the on-prem networks via the tunnel, and from the VPC
# (Grafana/monitoring reach portal; AWS-side humans too).
resource "aws_security_group" "nlb_sg" {
  name        = "cluster-nlb-security-group"
  description = "Internal NLB in front of the k3s Traefik ingress"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "Portal HTTPS from the on-prem lab via IPsec"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [var.onprem_cidr, "172.16.20.0/24"]
  }

  ingress {
    description = "Portal HTTPS from the VPC"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["10.0.0.0/16"]
  }

  egress {
    description = "Forward to Traefik NodePort on the nodes"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "cluster-nlb-sg" }
}


resource "aws_security_group" "keycloak_sg" {
  name        = "keycloak-security-group"
  description = "Keycloak IdP: HTTPS from NLB + cluster nodes, SSH via bastion"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "HTTPS from the cluster nodes (token validation)"
    from_port       = 8443
    to_port         = 8443
    protocol        = "tcp"
    security_groups = [aws_security_group.cluster_sg.id]
  }

  ingress {
    description     = "HTTPS from the NLB (login redirects)"
    from_port       = 8443
    to_port         = 8443
    protocol        = "tcp"
    security_groups = [aws_security_group.nlb_sg.id]
  }

  ingress {
    description     = "HTTPS from on-prem HR users via IPsec (direct login flow)"
    from_port       = 8443
    to_port         = 8443
    protocol        = "tcp"
    cidr_blocks     = [var.onprem_cidr, "172.16.20.0/24"]
  }

  ingress {
    description     = "SSH management via OpenVPN bastion"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.vpn_sg.id]
  }

  ingress {
    description = "Node metrics from monitoring"
    from_port   = 9100
    to_port     = 9100
    protocol    = "tcp"
    security_groups = [aws_security_group.monitoring_sg.id]
  }

  egress {
    description = "HRM RDS, internet (image pulls), DNS"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "keycloak-sg" }
}