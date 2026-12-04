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
