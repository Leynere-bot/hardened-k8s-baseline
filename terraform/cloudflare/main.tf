# The key is the name itself. A new name then gets a new application and a new
# record, and the old record goes before the old application. With another key,
# Terraform would move the application to the new name while the old one is still
# published, without Access.
resource "cloudflare_zero_trust_access_application" "server" {
  for_each = toset([var.ssh_hostname, var.api_hostname])

  zone_id          = var.zone_id
  name             = each.key
  type             = "self_hosted"
  domain           = each.key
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
