# Applies the stack without an account. scripts/test-terraform.py runs this and
# checks the state that comes out.
mock_provider "cloudflare" {}

run "apply" {
  variables {
    zone_id      = "invented-zone"
    tunnel_id    = "invented-tunnel"
    access_email = "maintainer@example.net"
    ssh_hostname = "ssh.example.net"
    api_hostname = "api.example.net"
  }
}
