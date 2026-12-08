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

resource "aws_instance" "keycloak" {
  ami                         = data.aws_ami.amazon_linux_2023.id
  instance_type               = "t3.medium"
  subnet_id                   = aws_subnet.cluster_1a.id
  private_ip                  = var.keycloak_ip
  vpc_security_group_ids      = [aws_security_group.keycloak_sg.id]
  associate_public_ip_address = false
  key_name                    = aws_key_pair.management_key.key_name

  iam_instance_profile        = aws_iam_instance_profile.keycloak_profile.name
  user_data_replace_on_change = true

  credit_specification {
    cpu_credits = "standard"
  }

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
  forward_to = [prometheus.relabel.clean_host.receiver]
}

prometheus.relabel "clean_host" {
  forward_to = [prometheus.remote_write.monitoring.receiver]
  rule {
    target_label = "instance"
    replacement  = "keycloak (${var.keycloak_ip})"
  }
}

prometheus.remote_write "monitoring" {
  endpoint {
    url = "http://${aws_instance.monitoring_server.private_ip}:9090/api/v1/write"
  }
}

local.file_match "keycloak_logs" {
  path_targets = [
    { "__path__" = "/var/log/secure",   "job" = "keycloak-auth", "host" = "keycloak" },
    { "__path__" = "/var/log/messages", "job" = "keycloak-sys",  "host" = "keycloak" },
  ]
}

loki.source.file "keycloak_logs" {
  targets    = local.file_match.keycloak_logs.targets
  forward_to = [loki.write.monitoring.receiver]
}

// Logs: Keycloak IdP container logs (OIDC logins & admin events) -> Loki
local.file_match "keycloak_container" {
  path_targets = [
    { "__path__" = "/var/lib/docker/containers/*/*-json.log", "job" = "keycloak-app", "host" = "keycloak" },
  ]
}

loki.process "docker_json" {
  stage.docker {}
  forward_to = [loki.write.monitoring.receiver]
}

loki.source.file "keycloak_app_scrape" {
  targets    = local.file_match.keycloak_container.targets
  forward_to = [loki.process.docker_json.receiver]
}

loki.write "monitoring" {
  endpoint { url = "http://${aws_instance.monitoring_server.private_ip}:3100/loki/api/v1/push" }
}
ALLOYCONFIG

mkdir -p /etc/systemd/system/alloy.service.d
printf '[Service]\nUser=root\n' > /etc/systemd/system/alloy.service.d/override.conf
systemctl daemon-reload
systemctl enable --now alloy

dnf install -y postgresql15
until pg_isready -h ${aws_db_instance.hrm_db.address} -p 5432 -U hrmadmin; do sleep 10; done
PGPASSWORD='${random_password.hrm_db.result}' psql -h ${aws_db_instance.hrm_db.address} -U hrmadmin -d hrm <<SQL
SELECT 'CREATE ROLE kcdbadmin LOGIN PASSWORD ''${random_password.keycloak_db.result}''' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname='kcdbadmin')\gexec
CREATE ROLE kcdbadmin LOGIN PASSWORD '${random_password.keycloak_db.result}';
GRANT kcdbadmin TO hrmadmin;
CREATE DATABASE keycloak OWNER kcdbadmin;
SELECT 'CREATE DATABASE keycloak OWNER kcdbadmin' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname='keycloak')\gexec
SQL

# ── Keycloak: latest stable, HTTPS on 8443 with a Terraform-issued
#    self-signed cert (fresh each rebuild — same trade as the ALB) ──
mkdir -p /opt/kc

openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
  -keyout /opt/kc/tls.key -out /opt/kc/tls.crt \
  -subj "/CN=keycloak.internal.domain" \
  -addext "subjectAltName=DNS:keycloak.internal.domain"

chown -R 1000:1000 /opt/kc
chmod 644 /opt/kc/tls.crt
chmod 600 /opt/kc/tls.key

docker run -d --name node-exporter --restart always --pid host \
  --network host prom/node-exporter:v1.8.2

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
  -e KC_PROXY_HEADERS=xforwarded \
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