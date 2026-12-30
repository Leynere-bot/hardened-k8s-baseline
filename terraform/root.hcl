# What every stack shares. A stack includes this file from its terragrunt.hcl.

terraform_binary = "terraform"

locals {
  # The stacks that CI reads from S7 (#7). Every other one, a stack that nobody
  # listed included, keeps its state in the bucket that no CI key opens.
  ci_stacks = ["vps-config", "cloudflare"]
  stack     = path_relative_to_include()
  bucket    = contains(local.ci_stacks, local.stack) ? "state" : "state-local"
}

# The bucket's address holds the account ID: Terraform reads it from
# AWS_ENDPOINT_URL_S3, never from a file. The skip_* settings turn off calls to
# AWS that R2 does not answer.
generate "backend" {
  path      = "backend.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<-EOF
    terraform {
      backend "s3" {
        bucket       = "${local.bucket}"
        key          = "${local.stack}/terraform.tfstate"
        region       = "auto"
        use_lockfile = true

        use_path_style              = true
        skip_credentials_validation = true
        skip_metadata_api_check     = true
        skip_region_validation      = true
        skip_requesting_account_id  = true
        skip_s3_checksum            = true
      }
    }
  EOF
}

# The names that reach the server. The tunnel stack routes them, and the
# cloudflare stack puts Access in front of them, so both read them here.
inputs = {
  hostnames = {
    ssh = "ssh.example.com"
    api = "k8s-api.example.com"
  }
}
