output "jenkins_url" {
  value = "http://${aws_eip.jenkins.public_ip}:8080"
}

output "jenkins_public_ip" {
  value = aws_eip.jenkins.public_ip
}

output "state_bucket" {
  value = aws_s3_bucket.tfstate.bucket
}

output "aws_region" {
  value = var.aws_region
}

output "admin_cidr" {
  value = local.admin_cidr
}

output "admin_password_parameter" {
  value = aws_ssm_parameter.jenkins_admin.name
}
