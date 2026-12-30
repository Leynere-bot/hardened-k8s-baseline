resource "cloudflare_zero_trust_access_application" "server" {
  for_each = var.hostnames

  zone_id          = var.zone_id
  name             = each.value
  type             = "self_hosted"
  domain           = each.value
  session_duration = "24h"

  policies = [{
    name       = "maintainer"
    decision   = "allow"
    precedence = 1
    include    = [{ email = { email = var.access_email } }]
  }]
}

# The name comes from the application, so it is only published once Access is in
# front of it.
resource "cloudflare_dns_record" "server" {
  for_each = cloudflare_zero_trust_access_application.server

  zone_id = var.zone_id
  name    = each.value.domain
  type    = "CNAME"
  content = "${var.tunnel_id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
}
