variable "project" {
  description = "Prefix for resource names."
  type        = string
  default     = "hello-devops"
}

variable "environment" {
  description = "staging or production. Also the name of the GitHub environment that may deploy."
  type        = string
  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}

variable "region" {
  type    = string
  default = "ap-southeast-1"
}

variable "instance_type" {
  description = "Must be a Graviton (arm64) type, to match the AMI."
  type        = string
  validation {
    condition     = can(regex("^[a-z]+[0-9]+g[a-z]*\\.", var.instance_type))
    error_message = "Use a Graviton type, such as t4g.micro."
  }
}

variable "root_volume_gb" {
  type    = number
  default = 10
}

variable "log_retention_days" {
  type = number
}

variable "log_level" {
  type    = string
  default = "INFO"
}

variable "allowed_cidrs" {
  description = "Who may reach the app on port 80."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "image_repository" {
  description = "The only repository that deployments may pull from."
  type        = string
  default     = "ghcr.io/faiaz111/devops-task"
}

variable "initial_image_tag" {
  description = "Version started at first boot. Later versions come from the pipeline."
  type        = string
}

variable "github_sub_prefix" {
  description = <<-EOT
    Start of the "sub" claim in this repository's GitHub OIDC tokens. Find it with:
    gh api repos/faiaz111/devops-task/actions/oidc/customization/sub --jq .sub_claim_prefix
  EOT
  type        = string
  validation {
    condition     = can(regex("^repo:[^*]+/[^*]+$", var.github_sub_prefix))
    error_message = "Expected repo:<owner>/<repository> without wildcards."
  }
}
