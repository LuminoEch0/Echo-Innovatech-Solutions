# ============================================================
# CS2 M1 — SOAR tunnel: strongSwan site-to-site + dnsmasq DNS
# bridge + Alloy (new-host pattern). pfSense initiates to us.
# On-prem: pfSense 192.168.121.120, lab net 192.168.121.0/24
# ============================================================

# 1. Stable public address for the pfSense peer config
data "aws_eip" "tunnel" {
  id = var.tunnel_eip_allocation_id
}

# 2. Tunnel instance: Libreswan (IKEv2/PSK responder) + dnsmasq DNS bridge + Alloy
resource "aws_instance" "tunnel" {
  ami                         = data.aws_ami.amazon_linux_2023.id
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.public_vpn.id
  private_ip                  = var.tunnel_private_ip
  vpc_security_group_ids      = [aws_security_group.tunnel_sg.id]
  associate_public_ip_address = true
  key_name                    = aws_key_pair.management_key.key_name

  # Required: this box forwards between the VPC and the IPsec SA
  source_dest_check = false
  user_data_replace_on_change = true

  user_data = base64encode(<<-EOF
#!/bin/bash
set -x
dnf install -y libreswan dnsmasq
dnf install -y rsyslog
systemctl enable --now rsyslog

cat <<'SYSCTL' > /etc/sysctl.d/99-ipsec.conf
net.ipv4.ip_forward = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
net.ipv4.conf.ens5.rp_filter = 0
SYSCTL
sysctl --system
for f in /run/systemd/network/*.network /usr/lib/systemd/network/*.network; do
  [ -e "$f" ] || continue
  d="/etc/systemd/network/$(basename "$f").d"
  mkdir -p "$d"
  printf '[Network]\nIPForward=ipv4\n' > "$d/99-ipforward.conf"
done
systemctl reload systemd-networkd
sysctl -w net.ipv4.ip_forward=1

cat <<'FWDUNIT' > /etc/systemd/system/enable-ip-forward.service
[Unit]
Description=Ensure IPv4 forwarding stays enabled after networkd
After=systemd-networkd.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/sysctl -w net.ipv4.ip_forward=1
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
FWDUNIT

systemctl daemon-reload
systemctl enable --now enable-ip-forward.service
systemctl reload systemd-networkd
iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360

mkdir -p /etc/ipsec.d
grep -q 'ipsec.d/\*.conf' /etc/ipsec.conf || echo 'include /etc/ipsec.d/*.conf' >> /etc/ipsec.conf
grep -q 'ipsec.d/\*.secrets' /etc/ipsec.secrets || echo 'include /etc/ipsec.d/*.secrets' >> /etc/ipsec.secrets
cat > /etc/ipsec.d/onprem.conf <<'IPSEC_EOF'
conn onprem-base
    type=tunnel
    authby=secret
    left=%defaultroute
    leftid=${data.aws_eip.tunnel.public_ip}
    leftsubnet=10.0.0.0/16
    right=%any
    rightid=%any
    ikev2=insist
    ike=aes256-sha2_256;dh14
    esp=aes256-sha2_256;dh14
    ikelifetime=8h
    salifetime=1h
    dpddelay=30
    dpdtimeout=120
    dpdaction=clear
    encapsulation=yes
    fragmentation=yes

conn onprem-lab
    also=onprem-base
    auto=add
    rightsubnets={ 172.16.2.0/24 172.16.20.0/24 }
IPSEC_EOF
cat > /etc/ipsec.d/onprem.secrets <<PSK_EOF
%any %any : PSK "${var.tunnel_psk}"
PSK_EOF
chmod 600 /etc/ipsec.d/onprem.secrets
systemctl enable --now ipsec

cat <<'DNSMASQ' > /etc/dnsmasq.conf
no-resolv
server=10.0.0.2
server=/${var.onprem_domain}/${var.onprem_dns}
server=/2.16.172.in-addr.arpa/${var.onprem_dns}
domain-needed
cache-size=1000
DNSMASQ
systemctl enable --now dnsmasq
systemctl restart dnsmasq

# ── Grafana Alloy: ONE install, ONE config shipping BOTH metrics and logs ──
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
// Metrics: node metrics of this instance -> Prometheus remote-write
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

// Logs: auth + system logs -> Loki
local.file_match "tunnel_logs" {
  path_targets = [
    { "__path__" = "/var/log/secure",   "job" = "tunnel-auth", "host" = "tunnel" },
    { "__path__" = "/var/log/messages", "job" = "tunnel-sys",  "host" = "tunnel" },
  ]
}

loki.source.file "tunnel_logs" {
  targets    = local.file_match.tunnel_logs.targets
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
  tags = { Name = "soar-tunnel" }
}

resource "aws_eip_association" "tunnel" {
  instance_id   = aws_instance.tunnel.id
  allocation_id = data.aws_eip.tunnel.id
}

# 4. Route: monitoring/web subnets reach the lab via the tunnel
resource "aws_route" "to_onprem" {
  route_table_id         = aws_route_table.private_rt.id
  destination_cidr_block = var.onprem_cidr
  network_interface_id   = aws_instance.tunnel.primary_network_interface_id
}

# 5. VPC DNS goes through dnsmasq first (on-prem zone), Amazon
#    resolver as fallback so a down tunnel never breaks VPC DNS
resource "aws_vpc_dhcp_options" "main" {
  domain_name         = "${var.aws_region}.compute.internal"
  domain_name_servers = [aws_instance.tunnel.private_ip, "AmazonProvidedDNS"]
  tags                = { Name = "main-dhcp-options" }
}

resource "aws_vpc_dhcp_options_association" "main" {
  vpc_id          = aws_vpc.main.id
  dhcp_options_id = aws_vpc_dhcp_options.main.id
}