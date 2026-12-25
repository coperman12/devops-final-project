output "node_private_ip" {
  value = aws_instance.node.private_ip
}

output "node_public_ip" {
  value = aws_eip.node.public_ip
}

output "engine_url" {
  description = "Engine API from the admin workstation"
  value       = "http://${aws_eip.node.public_ip}:${var.engine_node_port}"
}

output "engine_internal_url" {
  description = "Engine API from Jenkins (private network)"
  value       = "http://${aws_instance.node.private_ip}:${var.engine_node_port}"
}

output "prometheus_url" {
  description = "Prometheus from the admin workstation"
  value       = "http://${aws_eip.node.public_ip}:${var.prometheus_node_port}"
}

output "grafana_url" {
  description = "Grafana from the admin workstation (read-only without login)"
  value       = "http://${aws_eip.node.public_ip}:${var.grafana_node_port}"
}

output "grafana_internal_url" {
  description = "Grafana from Jenkins (private network)"
  value       = "http://${aws_instance.node.private_ip}:${var.grafana_node_port}"
}

output "prometheus_internal_url" {
  description = "Prometheus from Jenkins (private network)"
  value       = "http://${aws_instance.node.private_ip}:${var.prometheus_node_port}"
}

output "rag_url" {
  description = "RAG assistant chat page from the admin workstation"
  value       = "http://${aws_eip.node.public_ip}:${var.rag_node_port}"
}

output "rag_internal_url" {
  description = "RAG assistant from Jenkins (private network)"
  value       = "http://${aws_instance.node.private_ip}:${var.rag_node_port}"
}
