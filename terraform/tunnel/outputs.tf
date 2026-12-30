output "tunnel_id" {
  description = "Input of the cloudflare stack (TF_VAR_tunnel_id)"
  value       = cloudflare_zero_trust_tunnel_cloudflared.server.id
}
