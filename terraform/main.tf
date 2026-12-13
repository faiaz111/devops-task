locals {
  name = "${var.project}-${var.environment}"
}

# ---- Network: the default VPC, with a security group that opens one port ----

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

resource "aws_security_group" "app" {
  name        = local.name
  description = "HTTP in, HTTPS out"
  vpc_id      = data.aws_vpc.default.id
}

# No SSH rule: administrators and the pipeline connect through SSM, which needs no
# inbound port.
resource "aws_vpc_security_group_ingress_rule" "http" {
  for_each          = toset(var.allowed_cidrs)
  security_group_id = aws_security_group.app.id
  description       = "App"
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

# Needed for the container registry, package updates, SSM and CloudWatch. Their IP
# addresses change, so the rule limits the port and not the destination.
#trivy:ignore:AWS-0104
resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.app.id
  description       = "HTTPS to AWS APIs, GHCR and package repositories"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# ---- Logs ----

resource "aws_cloudwatch_log_group" "app" {
  name              = "/${var.project}/${var.environment}"
  retention_in_days = var.log_retention_days
}

# ---- Server ----

# AWS publishes the ID of the newest Amazon Linux 2023 image under this name.
data "aws_ssm_parameter" "ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

locals {
  # cloud-init writes these files at first boot. gzip keeps the total below the 16 KB
  # limit of user data.
  boot_files = {
    "/usr/local/bin/bootstrap.sh"               = { mode = "0755", content = file("${path.module}/files/bootstrap.sh") }
    "/usr/local/bin/deploy.sh"                  = { mode = "0755", content = file("${path.module}/../scripts/deploy.sh") }
    "/usr/local/bin/system_health.sh"           = { mode = "0755", content = file("${path.module}/../scripts/system_health.sh") }
    "/etc/systemd/system/system-health.service" = { mode = "0644", content = file("${path.module}/../scripts/systemd/system-health.service") }
    "/etc/systemd/system/system-health.timer"   = { mode = "0644", content = file("${path.module}/../scripts/systemd/system-health.timer") }
    "/etc/hello-devops/deploy.env" = {
      mode    = "0644"
      content = <<-EOT
        HOST_PORT=80
        LOG_GROUP=${aws_cloudwatch_log_group.app.name}
        AWS_REGION=${var.region}
      EOT
    }
  }

  user_data = join("\n", ["#cloud-config", yamlencode({
    write_files = [for path, file in local.boot_files : {
      path        = path
      permissions = file.mode
      encoding    = "gz+b64"
      content     = base64gzip(file.content)
    }]
    runcmd = [
      ["/usr/local/bin/bootstrap.sh", var.environment, var.log_level, "${var.image_repository}:${var.initial_image_tag}"],
    ]
  })])
}

resource "aws_instance" "app" {
  ami                         = data.aws_ssm_parameter.ami.value
  instance_type               = var.instance_type
  subnet_id                   = sort(data.aws_subnets.default.ids)[0]
  vpc_security_group_ids      = [aws_security_group.app.id]
  iam_instance_profile        = aws_iam_instance_profile.app.name
  associate_public_ip_address = true

  user_data                   = local.user_data
  user_data_replace_on_change = true # the server is replaced, never edited by hand

  metadata_options {
    http_tokens                 = "required" # IMDSv2 only, which blocks simple SSRF attacks
    http_put_response_hop_limit = 1          # containers cannot reach the instance's credentials
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = var.root_volume_gb
    encrypted   = true
  }

  tags = { Name = local.name }

  lifecycle {
    # A newly published AMI must not replace the server during an unrelated apply.
    # To update the AMI on purpose: terraform apply -replace=aws_instance.app
    ignore_changes = [ami]
  }

  # At first boot the server needs its permissions to exist already.
  depends_on = [aws_iam_role_policy.instance]
}

# ---- Deployment command ----

# The pipeline can run this document and nothing else. With the standard
# AWS-RunShellScript document, it could run any command as root.
resource "aws_ssm_document" "deploy" {
  name            = "${local.name}-deploy"
  document_type   = "Command"
  document_format = "JSON"
  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Deploy an image of ${var.project}, or go back to the previous one"
    parameters = {
      Image = {
        type           = "String"
        description    = "Image digest, or the word previous"
        allowedPattern = "^(previous|${replace(var.image_repository, ".", "\\.")}@sha256:[a-f0-9]{64})$"
      }
    }
    mainSteps = [{
      action = "aws:runShellScript"
      name   = "deploy"
      inputs = {
        timeoutSeconds = "300"
        runCommand     = ["/usr/local/bin/deploy.sh '{{ Image }}'"]
      }
    }]
  })
}
