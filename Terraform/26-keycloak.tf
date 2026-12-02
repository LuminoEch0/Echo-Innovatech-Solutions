# ============================================================
# CS3 M1 — Keycloak identity host: dedicated small EC2 beside
# (not inside) the cluster it authenticates for. Container on
# Amazon Linux, same pattern as the tunnel instance. Postgres
# storage is the HRM RDS (dedicated schema "keycloak") so the IdP
# survives cluster rebuilds without a second database instance.
# ============================================================

resource "random_password" "keycloak_db" {
  length  = 24
  special = false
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

resource "aws_instance" "keycloak" {
  ami                         = data.aws_ami.amazon_linux_2023.id
  instance_type               = "t3.medium"
  subnet_id                   = aws_subnet.cluster_1a.id
  private_ip                  = var.keycloak_ip
  vpc_security_group_ids      = [aws_security_group.keycloak_sg.id]
  associate_public_ip_address = false
  key_name                    = aws_key_pair.management_key.key_name

  iam_instance_profile = aws_iam_instance_profile.keycloak_profile.name

  user_data = base64encode(<<-EOF
#!/bin/bash
set -x

if ! swapon --show | grep -q /swapfile; then
  fallocate -l 1024M /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

dnf install -y docker
systemctl start docker
systemctl enable docker

# ── Node Exporter + Alloy (new-host pattern, monitoring extends
#    to the new tier automatically) ──
dnf install -y rsyslog
systemctl enable --now rsyslog

cat > /etc/yum.repos.d/grafana.repo <<'REPO'
[grafana]
name=grafana
baseurl=https://rpm.grafana.com
repo_gpgcheck=1
enabled=1
gpgcheck=1
gpgkey=https://rpm.grafana.com/gpg.key
exclude=*beta*
REPO
dnf install -y alloy

cat > /etc/alloy/config.alloy <<'ALLOYCONFIG'
prometheus.exporter.unix "local" { }

prometheus.scrape "unix" {
  targets    = prometheus.exporter.unix.local.targets
  forward_to = [prometheus.remote_write.monitoring.receiver]
}

prometheus.remote_write "monitoring" {
  endpoint {
    url = "http://${aws_instance.monitoring_server.private_ip}:9090/api/v1/write"
  }
}

local.file_match "keycloak_logs" {
  path_targets = [
    { "__path__" = "/var/log/secure",  "job" = "keycloak-auth", "host" = "keycloak" },
    { "__path__" = "/var/log/messages", "job" = "keycloak-sys",  "host" = "keycloak" },
  ]
}

loki.source.file "keycloak_logs" {
  targets    = local.file_match.keycloak_logs.targets
  forward_to = [loki.write.monitoring.receiver]
}

loki.write "monitoring" {
  endpoint { url = "http://${aws_instance.monitoring_server.private_ip}:3100/loki/api/v1/push" }
}
ALLOYCONFIG

mkdir -p /etc/systemd/system/alloy.service.d
printf '[Service]\nUser=root\n' > /etc/systemd/system/alloy.service.d/override.conf
systemctl daemon-reload
systemctl enable --now alloy

# ── Keycloak: latest stable, HTTPS on 8443 with a Terraform-issued
#    self-signed cert (fresh each rebuild — same trade as the ALB) ──
# Certs live on the host filesystem and are bind-mounted read-only
# into the container (simpler than a docker volume for file certs):
mkdir -p /opt/kc

# Self-signed cert for the container's TLS (the CN/SAN the realm URL
# uses; browsers self-signed-warn once, then it works for the demo)
openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
  -keyout /opt/kc/tls.key -out /opt/kc/tls.crt \
  -subj "/CN=keycloak.internal.domain" \
  -addext "subjectAltName=DNS:keycloak.internal.domain"

docker run -d --name keycloak --restart always \
  -p 8443:8443 \
  -v /opt/kc:/certs:ro \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=kcadmin \
  -e KC_BOOTSTRAP_ADMIN_PASSWORD='${random_password.keycloak_admin.result}' \
  -e KC_DB=postgres \
  -e KC_DB_URL=jdbc:postgresql://${aws_db_instance.hrm_db.address}:5432/keycloak \
  -e KC_DB_URL_DATABASE=keycloak \
  -e KC_DB_USERNAME=kcdbadmin \
  -e KC_DB_PASSWORD='${random_password.keycloak_db.result}' \
  -e KC_HOSTNAME=keycloak.internal.domain \
  -e KC_HTTP_ENABLED=false \
  -e KC_PROXY=edge \
  quay.io/keycloak/keycloak:26.0.8 \
  start --https-port=8443 \
        --https-certificate-file=/certs/tls.crt \
        --https-certificate-key-file=/certs/tls.key
  EOF
  )

  tags = { Name = "keycloak-idp" }
}

# Admin password for the first login (stored in SSM Parameter Store —
# the same secret-handling class as the SOAR webhook token)
resource "random_password" "keycloak_admin" {
  length  = 20
  special = false
}

resource "aws_ssm_parameter" "keycloak_admin" {
  name        = "/cs3/keycloak/admin-password"
  description = "Keycloak bootstrap admin password (rotatable)"
  type        = "SecureString"
  value       = random_password.keycloak_admin.result

  tags = { Name = "cs3-keycloak-admin-secret" }
}
