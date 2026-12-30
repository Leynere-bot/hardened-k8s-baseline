variable "zone_id" {
  description = "Cloudflare zone ID of the domain"
  type        = string
}

variable "tunnel_id" {
  description = "ID of the tunnel, from the output of the tunnel stack"
  type        = string
}

# Not marked sensitive: Terraform would then hide the whole include rule of the
# policy, so a plan would not show someone else being let in.
variable "access_email" {
  description = "The only email that Access lets in"
  type        = string
}

variable "hostnames" {
  description = "Names that reach the server, from root.hcl"
  type        = object({ ssh = string, api = string })
}
