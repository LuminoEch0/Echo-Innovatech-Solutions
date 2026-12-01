# ============================================================
# CS3 M1 — HRM database: dedicated RDS PostgreSQL pair (Multi-AZ),
# own subnet group over the existing isolated DB subnets, own
# credentials, own SG. System of record for the lifecycle; the
# Keycloak schema on the same instance is the only co-tenant.
# ============================================================

resource "random_password" "hrm_db" {
  length  = 24
  special = false
}

resource "aws_db_subnet_group" "hrm_subnet_group" {
  name       = "cs3-hrm-db-subnet-group"
  subnet_ids = [
    aws_subnet.private_db_1a.id,
    aws_subnet.private_db_1b.id
  ]

  tags = { Name = "cs3-hrm-db-subnet-group" }
}

# The keycloak tenant DB user (granted on the HRM instance — separate
# password from the HRM master; least separation the design keeps)
resource "aws_db_instance" "hrm_db" {
  identifier              = "cs3-hrm"
  allocated_storage       = 20
  max_allocated_storage   = 50
  storage_type            = "gp2"
  db_name                 = "hrm"
  engine                  = "postgres"
  engine_version          = "17"
  instance_class          = "db.t3.micro"
  username                = "hrmadmin"
  password                = random_password.hrm_db.result

  # Second database for Keycloak on the same instance (created by user_data
  # on the Keycloak host via a one-shot psql — see Build Notes; simpler than
  # a second instance at lab scale, documented in the Architecture Doc §6).

  db_subnet_group_name   = aws_db_subnet_group.hrm_subnet_group.name
  vpc_security_group_ids = [aws_security_group.hrm_db_sg.id]

  multi_az                = true
  publicly_accessible     = false
  skip_final_snapshot     = true

  tags = { Name = "cs3-hrm-db" }
}

resource "aws_security_group" "hrm_db_sg" {
  name        = "hrm-db-security-group"
  description = "HRM RDS: PostgreSQL from cluster nodes and Keycloak host only"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "PostgreSQL from the portal backend pods"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.cluster_sg.id]
  }

  ingress {
    description     = "PostgreSQL from the Keycloak host"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.keycloak_sg.id]
  }

  ingress {
    description     = "PostgreSQL management from the bastion (schema seeds)"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.vpn_sg.id]
  }

  tags = { Name = "hrm-db-sg" }
}

# Secrets to SSM: the portal backend reads its DB password from here at
# boot (injected as env in the pod manifest) — same handling class as
# the Keycloak admin password above.
resource "aws_ssm_parameter" "hrm_db_password" {
  name        = "/cs3/hrm/db-password"
  type        = "SecureString"
  value       = random_password.hrm_db.result
  tags = { Name = "cs3-hrm-db-secret" }
}

resource "aws_ssm_parameter" "keycloak_db_password" {
  name        = "/cs3/keycloak/db-password"
  type        = "SecureString"
  value       = random_password.keycloak_db.result
  tags = { Name = "cs3-keycloak-db-secret" }
}
