# Without its secret, and without the data source that reads its token: neither
# may reach a state, this one included (ADR 0001).
resource "cloudflare_zero_trust_tunnel_cloudflared" "server" {
  account_id = var.account_id
  name       = "hardened-k8s-baseline"
  config_src = "cloudflare"
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "server" {
  account_id = var.account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.server.id

  config = {
    ingress = [
      { hostname = var.hostnames.ssh, service = "ssh://localhost:22" },
      { hostname = var.hostnames.api, service = "tcp://localhost:6443" },
      # Anything else. Cloudflare requires this last rule.
      { service = "http_status:404" },
    ]
  }
}
