# Applies the stack without an account. scripts/test-terraform.py runs this and
# checks the state that comes out.
mock_provider "cloudflare" {}

run "apply" {
  variables {
    account_id   = "invented-account"
    ssh_hostname = "ssh.example.net"
    api_hostname = "api.example.net"
  }
}
