variable "account_id" {
  description = "Cloudflare account ID"
  type        = string
}

variable "ssh_hostname" {
  description = "Name of the server's SSH, never in clear in the repository"
  type        = string
}

variable "api_hostname" {
  description = "Name of the Kubernetes API, never in clear in the repository"
  type        = string
}
