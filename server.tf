locals {
  instance_tags = merge(
    var.additional_tags,
    {
      Hostname = var.hostname
    },
  )
  user_data = join("\n",
    [
      file("${path.module}/user_data_scripts/base.sh"),
      templatefile(
        "${path.module}/user_data_scripts/attach_eip.sh.tftpl",
        {
          eip_allocation_id = aws_eip.atlantis.allocation_id
        }
      ),
      templatefile(
        "${path.module}/user_data_scripts/atlantis_install.sh.tftpl",
        {
          hostname         = var.hostname,
          app_id           = var.github_app_id,
          app_key          = var.github_app_key,
          webhook_secret   = var.github_webhook_secret,
          web_username     = var.atlantis_web_username,
          web_password     = var.atlantis_web_password,
          repo_allowlist   = var.repo_allowlist,
          version          = var.atlantis_version,
          checksum         = var.atlantis_checksum,
          gh_org           = var.github_org,
          certbot_enabled  = var.certbot_enabled,
          certbot_email    = var.certbot_email,
          repo_config_json = var.repo_config_json,
          test_cert        = var.test_cert,
          azure_auth       = var.azure_auth,
        }
      ),
      var.extra_user_data,
      "reboot now",
    ]
  )
}

resource "aws_eip" "atlantis" {
  region = var.region
  domain = "vpc"

  tags = {
    Name = var.hostname
  }
}

# Lets the instance read its Hostname tag (base.sh), attach the EIP and mark itself unhealthy (attach_eip.sh.tftpl)
data "aws_iam_instance_profile" "atlantis" {
  name = var.iam_instance_profile
}

resource "aws_iam_role_policy" "boot" {
  name = "${var.hostname}-boot"
  role = data.aws_iam_instance_profile.atlantis.role_name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ec2:DescribeInstances"
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = "ec2:AssociateAddress"
        Resource = [aws_eip.atlantis.arn, "arn:aws:ec2:*:*:instance/*"]
      },
      {
        Effect   = "Allow"
        Action   = "autoscaling:SetInstanceHealth"
        Resource = "arn:aws:autoscaling:*:*:autoScalingGroup:*:autoScalingGroupName/${var.hostname}"
      },
    ]
  })
}

data "aws_ami" "atlantis" {
  region = var.region

  filter {
    name   = "image-id"
    values = [var.ami_id]
  }
}

# Each launch template version keeps a copy of user_data, secrets included.
# Replacing the template on user_data changes deletes the old copies.
resource "terraform_data" "user_data" {
  input = sha256(local.user_data)
}

resource "aws_launch_template" "atlantis" {
  region      = var.region
  name_prefix = "atlantis-"

  image_id  = var.ami_id
  key_name  = var.keypair_name
  user_data = base64encode(local.user_data)

  iam_instance_profile {
    name = var.iam_instance_profile
  }

  network_interfaces {
    associate_public_ip_address = var.associate_public_ip_address
    security_groups             = var.vpc_security_group_ids
  }

  block_device_mappings {
    device_name = data.aws_ami.atlantis.root_device_name

    ebs {
      volume_type = "gp3"
      volume_size = var.volume_size
    }
  }

  metadata_options {
    http_tokens = "required"
  }

  tag_specifications {
    resource_type = "instance"
    tags          = local.instance_tags
  }

  tag_specifications {
    resource_type = "volume"
    tags          = local.instance_tags
  }

  lifecycle {
    create_before_destroy = true
    replace_triggered_by  = [terraform_data.user_data]
  }
}

resource "aws_autoscaling_group" "atlantis" {
  region = var.region
  name   = var.hostname

  min_size            = 0
  max_size            = 1
  desired_capacity    = 1
  vpc_zone_identifier = var.subnet_ids

  mixed_instances_policy {
    instances_distribution {
      on_demand_base_capacity                  = var.spot_instance ? 0 : 1
      on_demand_percentage_above_base_capacity = 0
      spot_allocation_strategy                 = "capacity-optimized"
    }

    launch_template {
      launch_template_specification {
        launch_template_id = aws_launch_template.atlantis.id
        version            = aws_launch_template.atlantis.latest_version
      }

      dynamic "override" {
        for_each = var.instance_types
        content {
          instance_type = override.value
        }
      }
    }
  }

  # Replace the instance when the launch template changes, like user_data_replace_on_change did
  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 0
    }
  }

  # The instance needs the policy as soon as it boots
  depends_on = [aws_iam_role_policy.boot]

  lifecycle {
    # Lets the server be switched off by setting the desired capacity to 0
    ignore_changes = [desired_capacity]
  }
}
