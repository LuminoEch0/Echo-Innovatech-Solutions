# ============================================================
# CS3 M1 — Storage + DNS + IAM for the new tier:
#   · etcd snapshot bucket (dedicated blast radius)
#   · Route53 records for portal/keycloak/cluster entry
#   · instance profile for cluster nodes (snapshot upload + ECR pull)
#   · Keycloak host profile (SSM read for its own secrets)
#   · monitoring-sg extension so the new tier is observable
# ============================================================

# ── Etcd snapshot bucket ─────────────────────────────────────────
resource "aws_s3_bucket" "etcd_snapshots" {
  bucket        = "cs3-etcd-snapshots-${data.aws_caller_identity.current.account_id}"
  force_destroy = true
  tags = { Name = "cs3-etcd-snapshots" }
}

resource "aws_s3_bucket_public_access_block" "etcd_snapshots" {
  bucket                  = aws_s3_bucket.etcd_snapshots.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "etcd_snapshots" {
  bucket = aws_s3_bucket.etcd_snapshots.id
  rule {
    id     = "prune-old-snapshots-30d"
    status = "Enabled"
    filter {}
    expiration { days = 30 }
  }
}

# ── Route53: the new names in the private zone ───────────────────
resource "aws_route53_record" "portal" {
  zone_id = aws_route53_zone.internal.zone_id
  name    = "portal.internal.domain"
  type    = "A"
  ttl     = 60
  records = [aws_lb.cluster_nlb.dns_name]
}

resource "aws_route53_record" "keycloak" {
  zone_id = aws_route53_zone.internal.zone_id
  name    = "keycloak.internal.domain"
  type    = "A"
  ttl     = 60
  records = [var.keycloak_ip]
}

# The cluster API name — the runner uses this for kubectl/apply targets
resource "aws_route53_record" "k3s_api" {
  zone_id = aws_route53_zone.internal.zone_id
  name    = "k3s.internal.domain"
  type    = "A"
  ttl     = 60
  records = [var.k3s_server_ip]
}

# ── IAM: node profile (snapshot upload; ECR pull happens through
#    the deploy pipeline's docker push + a nodePull through NAT) ──
resource "aws_iam_role" "cluster_node_role" {
  name = "cs3-cluster-node-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "ec2.amazonaws.com" }
        Action    = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy" "cluster_node_snapshots" {
  name = "cs3-cluster-node-etcd-snapshots"
  role = aws_iam_role.cluster_node_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "s3:PutObject", "s3:GetObject", "s3:ListBucket"
        ]
        Resource = [
          aws_s3_bucket.etcd_snapshots.arn,
          "${aws_s3_bucket.etcd_snapshots.arn}/*"
        ]
      }
    ]
  })
}

resource "aws_iam_instance_profile" "cluster_node_profile" {
  name = "cs3-cluster-node-profile"
  role = aws_iam_role.cluster_node_role.name
}

# Attach to BOTH nodes (the role resource sits here so both nodes
# reference one source of truth)
resource "aws_iam_role_policy_attachment" "cluster_node_ecr" {
  role       = aws_iam_role.cluster_node_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

# ── IAM: Keycloak host reads its SSM parameters ──────────────────
resource "aws_iam_role" "keycloak_role" {
  name = "cs3-keycloak-host-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "ec2.amazonaws.com" }
        Action    = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy" "keycloak_ssm" {
  name = "cs3-keycloak-ssm-read"
  role = aws_iam_role.keycloak_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = ["ssm:GetParameter", "ssm:GetParameters"]
        Resource = [
          aws_ssm_parameter.keycloak_admin.arn,
          aws_ssm_parameter.keycloak_db_password.arn
        ]
      }
    ]
  })
}

resource "aws_iam_instance_profile" "keycloak_profile" {
  name = "cs3-keycloak-host-profile"
  role = aws_iam_role.keycloak_role.name
}
