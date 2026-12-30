variable "account_id" {
  description = "Cloudflare account ID"
  type        = string
}

variable "hostnames" {
  description = "Names that reach the server, from root.hcl"
  type        = object({ ssh = string, api = string })
}
