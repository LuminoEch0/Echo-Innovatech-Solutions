# 1. AWS Key Pair for Secure SSH Access to Management/VPN Host
resource "aws_key_pair" "management_key" {
  key_name   = "management-ssh-key"
  public_key = var.ssh_public_key
}

# 2. OpenVPN / Bastion Gateway in Dedicated Public VPN Subnet
resource "aws_instance" "vpn_server" {
  ami                         = data.aws_ami.amazon_linux_2023.id
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.public_vpn.id
  vpc_security_group_ids      = [aws_security_group.vpn_sg.id]
  associate_public_ip_address = true
  key_name                    = aws_key_pair.management_key.key_name

  user_data = base64encode(<<-EOF
#!/bin/bash
# ── 1 GB swap: OpenVPN PKI init + dnf on a 1 GB instance need
#    headroom (same pattern as the monitoring server) ──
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

# Fetch public IP via IMDSv2 (token required on AL2023)
TOKEN=$(curl -sX PUT "http://169.254.169.254/latest/api/token" \
  -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
PUBLIC_IP=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" \
  http://169.254.169.254/latest/meta-data/public-ipv4)
OVPN_DATA="ovpn-data"

# Create volume and initialize OpenVPN container automatically
docker volume create $OVPN_DATA
docker run -v $OVPN_DATA:/etc/openvpn --rm kylemanna/openvpn ovpn_genconfig -u udp://$PUBLIC_IP
docker run -v $OVPN_DATA:/etc/openvpn --rm -e "EASYRSA_BATCH=1" kylemanna/openvpn ovpn_initpki nopass

# Run OpenVPN server container on UDP 1194
docker run -v $OVPN_DATA:/etc/openvpn -d \
  --name openvpn \
  -p 1194:1194/udp \
  --cap-add=NET_ADMIN \
  --restart always \
  kylemanna/openvpn

# ── CS2 M2: host log shipping (same new-host pattern as tunnel) ──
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

mkdir -p /etc/alloy
cat > /etc/alloy/config.alloy <<'ALLOYCONFIG'
// Logs: the internet-exposed SSH surface -> Loki
local.file_match "vpn_logs" {
  path_targets = [
    { "__path__" = "/var/log/secure",   "job" = "vpn-auth", "host" = "vpn" },
    { "__path__" = "/var/log/messages", "job" = "vpn-sys",  "host" = "vpn" },
  ]
}

loki.source.file "vpn_logs" {
  targets    = local.file_match.vpn_logs.targets
  forward_to = [loki.write.monitoring.receiver]
}

loki.write "monitoring" {
  endpoint { url = "http://${aws_instance.monitoring_server.private_ip}:3100/loki/api/v1/push" }
}
ALLOYCONFIG

# Alloy runs as user "alloy" by default; /var/log/secure is root-only.
mkdir -p /etc/systemd/system/alloy.service.d
printf '[Service]\nUser=root\n' > /etc/systemd/system/alloy.service.d/override.conf
systemctl daemon-reload
systemctl enable --now alloy
  EOF
  )

  tags = {
    Name = "vpn-management-server"
  }
}

# 3. Persistent Monitoring Server (Prometheus + Grafana) in Private Monitoring Subnet
resource "aws_instance" "monitoring_server" {
  ami                         = data.aws_ami.amazon_linux_2023.id
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.private_monitoring.id
  private_ip                  = var.monitoring_private_ip
  vpc_security_group_ids      = [aws_security_group.monitoring_sg.id]
  associate_public_ip_address = false

  # Required for Prometheus EC2 service discovery (DescribeInstances API calls)
  iam_instance_profile = aws_iam_instance_profile.monitoring_profile.name
  key_name             = aws_key_pair.management_key.key_name

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  user_data_base64 = base64gzip(<<-EOF
#!/bin/bash
set -x
dnf install -y docker

dnf install -y rsyslog
systemctl enable --now rsyslog

sudo mkdir -p /usr/local/lib/docker/cli-plugins
sudo curl -SL https://github.com/docker/compose/releases/download/v2.29.7/docker-compose-linux-x86_64 -o /usr/local/lib/docker/cli-plugins/docker-compose
sudo chmod +x /usr/local/lib/docker/cli-plugins/docker-compose

systemctl start docker
systemctl enable docker

# ── 1 GB swap: 4 containers on a 1 GB instance need headroom ──
if ! swapon --show | grep -q /swapfile; then
  fallocate -l 1024M /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

mkdir -p /opt/monitoring

cat <<'PROMCONFIG' > /opt/monitoring/prometheus.yml
global:
  scrape_interval: 15s

scrape_configs:
  - job_name: 'prometheus'
    static_configs:
      - targets: ['localhost:9090']

  - job_name: 'loki'
    static_configs:
      - targets: ['loki:3100']

  - job_name: 'alloy'
    static_configs:
      - targets: ['alloy:12345']

  - job_name: 'k3s-cluster'
    static_configs:
      - targets: ['k3s.internal.domain:9100', 'keycloak.internal.domain:9100']
    relabel_configs:
      - source_labels: [__address__]
        regex: 'k3s\.internal\.domain:9100'
        target_label: instance
        replacement: 'k3s-server (10.0.50.10)'
      - source_labels: [__address__]
        regex: 'keycloak\.internal\.domain:9100'
        target_label: instance
        replacement: 'keycloak (10.0.50.20)'

  # Dynamic discovery of web servers via the EC2 API.
  - job_name: 'web-servers'
    ec2_sd_configs:
      - region: '${var.aws_region}'
        port: 9100
        filters:
          - name: subnet-id
            values:
              - '${aws_subnet.private_web_1a.id}'
              - '${aws_subnet.private_web_1b.id}'
    relabel_configs:
      # Label instances by their Name tag + AZ so dashboards can tell replicas apart
      - source_labels: [__meta_ec2_tag_Name, __meta_ec2_availability_zone]
        separator: '-'
        target_label: instance
PROMCONFIG

# Grafana provisioning from repo — restored on every build
mkdir -p /opt/grafana/provisioning/datasources \
        /opt/grafana/provisioning/dashboards \
        /opt/grafana/provisioning/alerting \
        /opt/grafana/provisioning/plugins \
        /opt/grafana/provisioning/notifiers \
        /var/lib/grafana/dashboards

cat <<'DS' > /opt/grafana/provisioning/datasources/prometheus.yml
apiVersion: 1
datasources:
  - name: Prometheus
    type: prometheus
    uid: efzp33czx74lce
    access: proxy
    url: http://prometheus:9090
    isDefault: true
DS

cat <<'CWDS' > /opt/grafana/provisioning/datasources/cloudwatch.yml
apiVersion: 1
datasources:
  - name: CloudWatch
    uid: cloudwatch-soar
    type: cloudwatch
    access: proxy
    jsonData:
      authType: default
      defaultRegion: eu-central-1
      customMetricsNamespaces: 'CS2/SOAR'
CWDS

cat <<'DBPROV' > /opt/grafana/provisioning/dashboards/provider.yml
apiVersion: 1
providers:
  - name: default
    type: file
    updateIntervalSeconds: 30
    options:
      path: /var/lib/grafana/dashboards
DBPROV

cat > /opt/grafana/provisioning/alerting/contactPoints.yml <<CP_EOF
apiVersion: 1
contactPoints:
  - orgId: 1
    name: Discord-alerts
    receivers:
      - uid: discord-alerts-001
        type: discord
        disableResolveMessage: false
        settings:
          url: "${var.discord_webhook_url}"

  - orgId: 1
    name: SOAR-webhook
    receivers:
      - uid: soar-webhook-001
        type: webhook
        disableResolveMessage: false
        settings:
          url: "http://soar.soar.internal.domain:8080/webhook"
          httpMethod: POST
          authorization_scheme: "Token"
          authorization_credentials: "${random_password.soar_token.result}"
CP_EOF

cat > /opt/grafana/provisioning/alerting/policies.yml <<POLICIES_EOF
apiVersion: 1
policies:
  - orgId: 1
    receiver: Discord-alerts
    group_by: ['alertname']
    routes:
      - receiver: SOAR-webhook
        object_matchers:
          - ['soar', '=', 'true']
POLICIES_EOF

# Loki datasource — provisioned from repo file Grafana/loki.yml
echo '${base64gzip(file("${path.module}/Grafana/loki.yml"))}' | base64 -d | gunzip \
  > /opt/grafana/provisioning/datasources/loki.yml

echo '${base64gzip(file("${path.module}/Grafana/soar-rules.yaml"))}' | base64 -d | gunzip \
  > /opt/grafana/provisioning/alerting/soar-rules.yaml

echo '${base64gzip(file("${path.module}/Grafana/soar-overview.json"))}' | base64 -d | gunzip \
  > /var/lib/grafana/dashboards/soar-overview.json

echo '${base64gzip(replace(file("${path.module}/Grafana/legacy-dashboard.json"), "$${DS_PROMETHEUS}", "efzp33czx74lce"))}' | base64 -d | gunzip \
  > /var/lib/grafana/dashboards/legacy-dashboard.json

echo '${base64gzip(file("${path.module}/Grafana/legacy-rules.yaml"))}' | base64 -d | gunzip \
  > /opt/grafana/provisioning/alerting/legacy-rules.yaml

# ── Cost Governance Dashboard & Alerting ──
echo '${base64gzip(file("${path.module}/Grafana/cost-governance.json"))}' | base64 -d | gunzip \
  > /var/lib/grafana/dashboards/cost-governance.json

echo '${base64gzip(file("${path.module}/Grafana/cost-rules.yaml"))}' | base64 -d | gunzip \
  > /opt/grafana/provisioning/alerting/cost-rules.yaml

# ── Loki: S3 object store + 30-day retention via compactor ──
cat <<'LOKICONF' > /opt/monitoring/loki-config.yml
auth_enabled: false

server:
  http_listen_port: 3100

common:
  path_prefix: /loki
  replication_factor: 1
  ring:
    kvstore:
      store: inmemory

schema_config:
  configs:
    - from: 2024-01-01
      store: tsdb
      object_store: s3
      schema: v13
      index:
        prefix: index_
        period: 24h

storage_config:
  aws:
    bucketnames: ${aws_s3_bucket.loki.id}
    endpoint: https://s3.${var.aws_region}.amazonaws.com
    region: ${var.aws_region}
    s3forcepathstyle: false
    insecure: false
  tsdb_shipper:
    active_index_directory: /loki/tsdb-index
    cache_location: /loki/tsdb-cache

compactor:
  working_directory: /loki/compactor
  retention_enabled: true
  delete_request_store: s3

limits_config:
  retention_period: 744h
  reject_old_samples: true
  reject_old_samples_max_age: 168h
LOKICONF

# ── pfSense syslog receiver (REQ-07 source type 2): rsyslog UDP 514 -> file ──
cat <<'RSYSLOG' >> /etc/rsyslog.conf

# CS2 M2 - pfSense remote syslog (UDP 514) -> dedicated file for Alloy
module(load="imudp")
input(type="imudp" port="514")
if $fromhost-ip startswith '172.16.' then /var/log/pfsense.log
RSYSLOG
touch /var/log/pfsense.log
chmod 644 /var/log/pfsense.log
systemctl enable --now rsyslog
systemctl restart rsyslog

cat <<'LOGROTATE' > /etc/logrotate.d/pfsense-syslog
/var/log/pfsense.log {
    daily
    rotate 7
    missingok
    notifempty
    copytruncate
}
LOGROTATE

# ── Alloy (monitoring): tail the relayed pfSense log -> Loki ──
cat <<'ALLOYCONF' > /opt/monitoring/alloy-config.alloy
local.file_match "pfsense_logs" {
  path_targets = [
    { "__path__" = "/var/log/pfsense.log", "job" = "pfsense", "host" = "pfsense" },
  ]
}

loki.source.file "pfsense_logs" {
  targets    = local.file_match.pfsense_logs.targets
  forward_to = [loki.write.loki.receiver]
}

loki.write "loki" {
  endpoint { url = "http://loki:3100/loki/api/v1/push" }
}
ALLOYCONF

# ── Docker Compose stack: Prometheus + Grafana + Loki + Alloy ──
cat <<'DOCKERCOMPOSE' > /opt/monitoring/docker-compose.yml
version: '3.8'

services:
  prometheus:
    image: prom/prometheus:v2.54.0
    container_name: prometheus
    restart: always
    ports:
      - "9090:9090"
    volumes:
      - /opt/monitoring/prometheus.yml:/etc/prometheus/prometheus.yml:ro
      - prometheus_data:/prometheus
    command:
      - '--config.file=/etc/prometheus/prometheus.yml'
      - '--web.enable-remote-write-receiver'

  grafana:
    image: grafana/grafana:11.1.0
    container_name: grafana
    restart: always
    ports:
      - "3000:3000"
    environment:
      - GF_SECURITY_ADMIN_PASSWORD=admin
    volumes:
      - grafana_data:/var/lib/grafana
      - /opt/grafana/provisioning:/etc/grafana/provisioning:ro
      - /var/lib/grafana/dashboards:/var/lib/grafana/dashboards:ro

  loki:
    image: grafana/loki:3.1.1
    container_name: loki
    restart: always
    ports:
      - "3100:3100"
    volumes:
      - /opt/monitoring/loki-config.yml:/etc/loki/local-config.yaml:ro
      - loki_data:/loki
    command:
      - -config.file=/etc/loki/local-config.yaml

  alloy:
    image: grafana/alloy:v1.21.3
    container_name: alloy
    restart: always
    command:
      - run
      - /etc/alloy/config.alloy
      - --server.http.listen-addr=0.0.0.0:12345
    volumes:
      - /opt/monitoring/alloy-config.alloy:/etc/alloy/config.alloy:ro
      - /var/log/pfsense.log:/var/log/pfsense.log:ro

volumes:
  prometheus_data:
  grafana_data:
  loki_data:
DOCKERCOMPOSE

docker compose -f /opt/monitoring/docker-compose.yml up -d
  EOF
  )

  tags = {
    Name = "private-monitoring-server"
  }
}