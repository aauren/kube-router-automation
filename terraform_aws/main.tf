provider "aws" {
  region = var.region

  default_tags {
    tags = merge(local.deployment_tags, local.expiry_tags)
  }
}

# Recorded once when the cluster is created, so that later applies don't keep pushing the expiry further out
resource "time_static" "created" {
  count = var.ttl_days == null ? 0 : 1
}

locals {
  # kube-router-infra's extend-cluster finds a cluster's resources by this tag
  deployment_tags = { "DeploymentGroup" = var.name }

  # cloud-nuke-after keeps the sandbox reaper away from everything this creates until then, see
  # https://github.com/cloudnativelabs/kube-router-infra/blob/main/docs/reaper.md#extending-a-cluster
  expiry_tags = var.ttl_days == null ? {} : {
    "cloud-nuke-after" = timeadd(time_static.created[0].rfc3339, "${var.ttl_days * 24}h")
  }
}
provider "local" {}

locals {
  public_subnets = {
    for k, v in var.public_cidr_breakdowns :
    "${var.region}${k}" => v
  }
  private_subnets = {
    for k, v in var.private_cidr_breakdowns :
    "${var.region}${k}" => v
  }

  multiple_instances = {
    controller = {
      instance_type        = var.kube_worker_instance_size
      availability_zone    = element(keys(local.public_subnets), 0)
      subnet_id            = element(aws_subnet.public[*].id, 0)
      iam_instance_profile = aws_iam_instance_profile.control-plane-profile.id
      root_block_device = {
        encrypted   = true
        volume_type = "gp2"
        volume_size = var.kube_worker_disk_size
        tags = {
          Name = "controller-root-block"
        }
      }
      ssm_enabled = var.enable_ssm
      tags = {
        Name = "aws-controller"
        type = "controller"
      }
    }
    worker = {
      instance_type        = var.kube_worker_instance_size
      availability_zone    = element(keys(local.private_subnets), 0)
      subnet_id            = element(aws_subnet.public[*].id, 0)
      iam_instance_profile = aws_iam_instance_profile.worker-profile.id
      root_block_device = {
        encrypted   = true
        volume_type = "gp2"
        volume_size = var.kube_worker_disk_size
        tags = {
          Name = "worker-root-block"
        }
      }
      ssm_enabled = var.enable_ssm
      tags = {
        type = "worker"
      }
    }
    bgp = {
      instance_type        = var.bgp_receiver_instance_size
      availability_zone    = element(keys(local.public_subnets), 0)
      subnet_id            = element(aws_subnet.public[*].id, 0)
      iam_instance_profile = aws_iam_instance_profile.worker-profile.id
      root_block_device = {
        encrypted   = true
        volume_type = "gp2"
        volume_size = var.bgp_receiver_disk_size
        tags = {
          Name = "bgp-root-block"
        }
      }
      ssm_enabled = var.enable_ssm
      tags = {
        Name = "aws-bgp"
        type = "bgp"
      }
    }
  }
}

data "aws_ami" "amazon_linux" {
  most_recent = true
  owners      = var.ami_owners

  dynamic "filter" {
    for_each = var.ami_filter
    content {
      name   = filter.value["name"]
      values = [filter.value["value"]]
    }
  }

  tags = merge(
    { "Name" = var.name },
    var.tags
  )
}

resource "aws_security_group" "web-sg" {
  name   = "new-secgrp"
  vpc_id = aws_vpc.kube_router_main.id
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    from_port        = 22
    to_port          = 22
    protocol         = "tcp"
    ipv6_cidr_blocks = ["::/0"]
  }

  ingress {
    from_port   = 6443
    to_port     = 6443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    from_port        = 6443
    to_port          = 6443
    protocol         = "tcp"
    ipv6_cidr_blocks = ["::/0"]
  }

  ingress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [var.cidr_block]
  }

  ingress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [var.pod_net]
  }

  ingress {
    from_port        = 0
    to_port          = 0
    protocol         = "-1"
    ipv6_cidr_blocks = [aws_vpc.kube_router_main.ipv6_cidr_block]
  }

  ingress {
    from_port   = "-1"
    to_port     = "-1"
    protocol    = "icmp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    from_port        = "-1"
    to_port          = "-1"
    protocol         = "icmp"
    ipv6_cidr_blocks = ["::/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port        = 0
    to_port          = 0
    protocol         = "-1"
    ipv6_cidr_blocks = ["::/0"]
  }

  tags = merge(
    { "Name" = var.name },
    var.tags
  )
}

resource "aws_instance" "kube-controller" {
  depends_on = [
    aws_internet_gateway.gw,
    aws_iam_instance_profile.control-plane-profile
  ]

  ami                         = data.aws_ami.amazon_linux.id
  instance_type               = local.multiple_instances.controller.instance_type
  key_name                    = var.aws_key_name
  availability_zone           = local.multiple_instances.controller.availability_zone
  subnet_id                   = local.multiple_instances.controller.subnet_id
  iam_instance_profile        = local.multiple_instances.controller.iam_instance_profile
  vpc_security_group_ids      = [aws_security_group.web-sg.id]
  ipv6_address_count          = 1
  associate_public_ip_address = true
  user_data                   = templatefile("${path.module}/configs/cloud_init.cfg", { ami_type = var.ami_type, enable_ssm = var.enable_ssm, region = var.region, ssm_ssh_public_key = local.ansible_ssm_ssh_public_key })
  source_dest_check           = false

  root_block_device {
    encrypted   = local.multiple_instances.controller.root_block_device.encrypted
    volume_size = local.multiple_instances.controller.root_block_device.volume_size
    volume_type = local.multiple_instances.controller.root_block_device.volume_type
    tags        = merge(local.deployment_tags, local.multiple_instances.controller.root_block_device.tags)
  }
  tags = merge(
    { "DeploymentGroup" = var.name },
    { "kubernetes.io/cluster/${var.name}" = "owned" },
    var.tags,
    local.multiple_instances.controller.tags
  )
}

resource "aws_instance" "kube-worker" {
  depends_on = [
    aws_internet_gateway.gw,
    aws_iam_instance_profile.worker-profile
  ]

  count = var.kube_worker_count

  ami                         = data.aws_ami.amazon_linux.id
  instance_type               = local.multiple_instances.worker.instance_type
  key_name                    = var.aws_key_name
  availability_zone           = local.multiple_instances.worker.availability_zone
  subnet_id                   = local.multiple_instances.worker.subnet_id
  iam_instance_profile        = local.multiple_instances.worker.iam_instance_profile
  vpc_security_group_ids      = [aws_security_group.web-sg.id]
  ipv6_address_count          = 1
  associate_public_ip_address = true
  user_data                   = templatefile("${path.module}/configs/cloud_init.cfg", { ami_type = var.ami_type, enable_ssm = var.enable_ssm, region = var.region, ssm_ssh_public_key = local.ansible_ssm_ssh_public_key })
  source_dest_check           = false

  root_block_device {
    encrypted   = local.multiple_instances.worker.root_block_device.encrypted
    volume_size = local.multiple_instances.worker.root_block_device.volume_size
    volume_type = local.multiple_instances.worker.root_block_device.volume_type
    tags        = merge(local.deployment_tags, local.multiple_instances.worker.root_block_device.tags)
  }
  tags = merge(
    { "DeploymentGroup" = var.name },
    { "kubernetes.io/cluster/${var.name}" = "owned" },
    { "Name" = "aws-worker-${count.index}" },
    var.tags,
    local.multiple_instances.worker.tags
  )
}

resource "aws_instance" "bgp-receiver" {
  depends_on = [
    aws_internet_gateway.gw,
    aws_iam_instance_profile.worker-profile
  ]

  ami                         = data.aws_ami.amazon_linux.id
  instance_type               = local.multiple_instances.bgp.instance_type
  key_name                    = var.aws_key_name
  availability_zone           = local.multiple_instances.bgp.availability_zone
  subnet_id                   = local.multiple_instances.bgp.subnet_id
  iam_instance_profile        = local.multiple_instances.bgp.iam_instance_profile
  vpc_security_group_ids      = [aws_security_group.web-sg.id]
  ipv6_address_count          = 1
  associate_public_ip_address = true
  user_data                   = templatefile("${path.module}/configs/cloud_init.cfg", { ami_type = var.ami_type, enable_ssm = var.enable_ssm, region = var.region, ssm_ssh_public_key = local.ansible_ssm_ssh_public_key })
  source_dest_check           = false

  root_block_device {
    encrypted   = local.multiple_instances.bgp.root_block_device.encrypted
    volume_size = local.multiple_instances.bgp.root_block_device.volume_size
    volume_type = local.multiple_instances.bgp.root_block_device.volume_type
    tags        = merge(local.deployment_tags, local.multiple_instances.bgp.root_block_device.tags)
  }
  tags = merge(
    { "DeploymentGroup" = var.name },
    var.tags,
    local.multiple_instances.bgp.tags
  )
}

# aws_instance can't tag its primary network interface, and default_tags don't reach it from here either
resource "aws_ec2_tag" "primary_network_interface" {
  for_each = merge(
    {
      controller = aws_instance.kube-controller.primary_network_interface_id
      bgp        = aws_instance.bgp-receiver.primary_network_interface_id
    },
    { for i, worker in aws_instance.kube-worker : "worker-${i}" => worker.primary_network_interface_id }
  )

  resource_id = each.value
  key         = "DeploymentGroup"
  value       = var.name
}
