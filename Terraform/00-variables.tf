variable "ssh_public_key" {
  type        = string
  description = "Public SSH key string for administrative SSH access to the VPN host"
}

variable "aws_region" {
  type    = string
  default = "eu-central-1"
}

variable "tunnel_psk" {
  type        = string
  sensitive   = true
  description = "IPsec PSK - injected by pipeline from GitHub secret TUNNEL_PSK"
}

variable "onprem_cidr" {
  type    = string
  default = "172.16.2.0/24"
}

variable "onprem_dns" {
  type    = string
  default = "172.16.2.1"
}

variable "onprem_domain" {
  type    = string
  default = "localnetlab"
}

variable "tunnel_eip_allocation_id" {
  type        = string
  description = "Allocation ID of the manually created Elastic IP for the tunnel"
}

variable "tunnel_private_ip" {
  type        = string
  description = "Allocation of the private IP address for the tunnel and dnsmasq server"
}

variable "monitoring_private_ip" {
  type        = string
  description = "Fixed private IP address for the monitoring server"
}

variable "discord_webhook_url" {
  type      = string
  sensitive = true
}

# variable "VPN_BASTION_HOST" {
#   type        = string
#   description = "Public IP address of the VPN bastion host"
# }

variable "k3s_server_ip" {
  type        = string
  description = "Fixed private IP of the k3s server node"
  default     = "10.0.50.10"
}

variable "k3s_agent_ip" {
  type        = string
  description = "Fixed private IP of the k3s agent node"
  default     = "10.0.51.10"
}

variable "keycloak_ip" {
  type        = string
  description = "Fixed private IP of the Keycloak host"
  default     = "10.0.50.20"
}
