output "node_public_ip" {
  value = aws_instance.node.public_ip
}

output "engine_url" {
  value = "http://${aws_instance.node.public_ip}:${var.engine_node_port}"
}

output "allowed_cidr" {
  value = local.allowed_cidr
}

output "ssh_command" {
  value = "ssh -i ${local_sensitive_file.ssh_key.filename} ubuntu@${aws_instance.node.public_ip}"
}
