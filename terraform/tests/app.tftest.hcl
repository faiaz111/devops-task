# Checks the security rules of this configuration without an AWS account.
# Run with: terraform init -backend=false && terraform test

mock_provider "aws" {
  mock_data "aws_subnets" {
    defaults = { ids = ["subnet-11111111", "subnet-22222222"] }
  }
  mock_data "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:ap-southeast-1:123456789012:log-group:test" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/test" }
  }
}

variables {
  environment        = "staging"
  instance_type      = "t4g.micro"
  log_retention_days = 7
  initial_image_tag  = "1.0.1"
  github_sub_prefix  = "repo:example@1/devops-task@2"
}

run "network_is_closed_except_http" {
  assert {
    condition     = alltrue([for rule in aws_vpc_security_group_ingress_rule.http : rule.from_port == 80 && rule.to_port == 80])
    error_message = "Only port 80 may be open."
  }
  assert {
    condition     = aws_vpc_security_group_egress_rule.https.to_port == 443
    error_message = "Only HTTPS may leave the server."
  }
}

run "server_is_hardened" {
  assert {
    condition     = aws_instance.app.metadata_options[0].http_tokens == "required"
    error_message = "IMDSv2 must be required."
  }
  assert {
    condition     = aws_instance.app.root_block_device[0].encrypted
    error_message = "The disk must be encrypted."
  }
  assert {
    condition     = length(local.user_data) < 16384
    error_message = "User data is larger than the 16 KB that EC2 accepts."
  }
}

run "permissions_are_minimal" {
  assert {
    condition     = !strcontains(aws_iam_role_policy.instance.policy, "ssm:GetParameter")
    error_message = "The server must not read SSM parameters."
  }
  assert {
    condition = (
      jsondecode(aws_iam_role.deploy.assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"]
      == "repo:example@1/devops-task@2:environment:staging"
    )
    error_message = "Only the staging environment of this repository may assume the role."
  }
  assert {
    condition     = !strcontains(aws_iam_role_policy.deploy.policy, "AWS-RunShellScript")
    error_message = "The pipeline must not run arbitrary commands."
  }
}

run "environments_differ_by_variables_only" {
  variables {
    environment        = "production"
    log_retention_days = 30
  }
  assert {
    condition     = aws_cloudwatch_log_group.app.name == "/hello-devops/production" && aws_cloudwatch_log_group.app.retention_in_days == 30
    error_message = "Production must have its own log group and retention."
  }
}

run "x86_instance_types_are_rejected" {
  command = plan
  variables {
    instance_type = "t3.micro"
  }
  expect_failures = [var.instance_type]
}
