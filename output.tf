output "hostname" {
  value = var.hostname
}

output "public_ip" {
  value = aws_eip.atlantis.public_ip
}

output "eip_arn" {
  value = aws_eip.atlantis.arn
}

output "autoscaling_group_arn" {
  value = aws_autoscaling_group.atlantis.arn
}
