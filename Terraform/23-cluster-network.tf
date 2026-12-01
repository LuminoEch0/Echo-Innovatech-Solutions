# ============================================================
# CS3 M1 — Container platform network: two new private subnets
# for the k3s cluster (one per AZ), attached to the existing
# private route table so nodes reach AWS + registry via NAT.
# ============================================================

resource "aws_subnet" "cluster_1a" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.50.0/24"
  availability_zone = "eu-central-1a"
  tags              = { Name = "private-cluster-subnet-1a" }
}

resource "aws_subnet" "cluster_1b" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.51.0/24"
  availability_zone = "eu-central-1b"
  tags              = { Name = "private-cluster-subnet-1b" }
}

resource "aws_route_table_association" "cluster_1a" {
  subnet_id      = aws_subnet.cluster_1a.id
  route_table_id = aws_route_table.private_rt.id
}

resource "aws_route_table_association" "cluster_1b" {
  subnet_id      = aws_subnet.cluster_1b.id
  route_table_id = aws_route_table.private_rt.id
}

# On-prem workspace segment reaches the cluster entry (NLB) through
# the IPsec tunnel — the private route table learns it like the lab:
# one route via the tunnel instance ENI (172.16.20.0/24).
resource "aws_route" "to_workspaces" {
  route_table_id         = aws_route_table.private_rt.id
  destination_cidr_block = "172.16.20.0/24"
  network_interface_id   = aws_instance.tunnel.primary_network_interface_id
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
