output "app_url" {
  value = "http://${aws_instance.app.public_ip}"
}

output "instance_id" {
  value = aws_instance.app.id
}

output "log_group" {
  value = aws_cloudwatch_log_group.app.name
}

output "github_setup_commands" {
  description = "Connects the pipeline to this environment."
  value       = <<-EOT
    gh api -X PUT repos/faiaz111/devops-task/environments/${var.environment}
    gh variable set AWS_ROLE_ARN --env ${var.environment} --body "${aws_iam_role.deploy.arn}"
    gh variable set AWS_REGION --env ${var.environment} --body "${var.region}"
  EOT
}
