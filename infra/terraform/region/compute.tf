locals {
  cluster_sg = aws_eks_cluster.main.vpc_config[0].cluster_security_group_id
  roles      = { workers = "ec2.amazonaws.com", cluster = "eks.amazonaws.com", nodes = "ec2.amazonaws.com", disks = "pods.eks.amazonaws.com", api = "pods.eks.amazonaws.com", agent = "pods.eks.amazonaws.com" }
  policies = {
    AmazonEKSClusterPolicy                  = "cluster"
    AmazonEKSWorkerNodePolicy               = "nodes"
    AmazonEKS_CNI_Policy                    = "nodes"
    AmazonEC2ContainerRegistryReadOnly      = "nodes"
    "service-role/AmazonEBSCSIDriverPolicy" = "disks"
  }
}
resource "aws_iam_role" "eks" {
  for_each = local.roles
  name     = "${var.name}-${each.key}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = each.value == "pods.eks.amazonaws.com" ? ["sts:AssumeRole", "sts:TagSession"] : ["sts:AssumeRole"]
      Principal = { Service = each.value }
    }]
  })
}
resource "aws_iam_role_policy_attachment" "eks" {
  for_each   = local.policies
  role       = aws_iam_role.eks[each.value].name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}
resource "aws_eks_cluster" "main" {
  name     = var.name
  version  = "1.35"
  role_arn = aws_iam_role.eks["cluster"].arn
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = true
  }
  vpc_config {
    subnet_ids              = [for s in aws_subnet.control : s.id]
    endpoint_private_access = true
    endpoint_public_access  = false
  }
  depends_on = [aws_iam_role_policy_attachment.eks, aws_route_table_association.control]
}
resource "aws_eks_addon" "cni" {
  cluster_name                = aws_eks_cluster.main.name
  addon_name                  = "vpc-cni"
  resolve_conflicts_on_create = "OVERWRITE"
  configuration_values        = jsonencode({ env = { WARM_IP_TARGET = "1", MINIMUM_IP_TARGET = "2" } })
}
resource "aws_eks_node_group" "control" {
  for_each        = local.zones
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "control-${each.key}"
  node_role_arn   = aws_iam_role.eks["nodes"].arn
  subnet_ids      = [aws_subnet.control[each.key].id]
  instance_types  = [var.size.control_type]
  disk_size       = 64
  labels          = { pool = "control" }
  scaling_config {
    desired_size = var.size.nodes_per_zone
    min_size     = var.size.nodes_per_zone
    max_size     = var.size.nodes_per_zone
  }
  depends_on = [aws_eks_addon.cni]
}
resource "aws_eks_addon" "support" {
  for_each     = toset(["eks-pod-identity-agent", "metrics-server"])
  cluster_name = aws_eks_cluster.main.name
  addon_name   = each.key
  depends_on   = [aws_eks_node_group.control]
}
resource "aws_eks_addon" "ebs" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "aws-ebs-csi-driver"
  pod_identity_association {
    role_arn        = aws_iam_role.eks["disks"].arn
    service_account = "ebs-csi-controller-sa"
  }
  depends_on = [aws_eks_addon.support]
}

# One EC2 group per pool. Only the scheduler changes desired capacity after bootstrap.
data "aws_ssm_parameter" "ami" {
  name = "/aws/service/eks/optimized-ami/1.35/amazon-linux-2023/x86_64/standard/recommended/image_id"
}
resource "aws_iam_instance_profile" "worker" {
  role = aws_iam_role.eks["workers"].name
}
resource "aws_eks_access_entry" "worker" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = aws_iam_role.eks["workers"].arn
  type          = "EC2_LINUX"
}
resource "aws_launch_template" "worker" {
  for_each               = local.pools
  name_prefix            = "${var.name}-worker-${each.key}-"
  image_id               = nonsensitive(data.aws_ssm_parameter.ami.value)
  instance_type          = var.size.worker_type
  vpc_security_group_ids = [local.cluster_sg]
  iam_instance_profile { name = aws_iam_instance_profile.worker.name }
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_type           = "gp3"
      volume_size           = var.size.worker_disk_gib
      encrypted             = "true"
      delete_on_termination = "true"
    }
  }
  user_data = base64encode(<<-MIME
    MIME-Version: 1.0
    Content-Type: multipart/mixed; boundary="CJ"

    --CJ
    Content-Type: application/node.eks.aws

    ---
    apiVersion: node.eks.aws/v1alpha1
    kind: NodeConfig
    spec:
      cluster:
        name: ${var.name}
        apiServerEndpoint: ${aws_eks_cluster.main.endpoint}
        certificateAuthority: ${aws_eks_cluster.main.certificate_authority[0].data}
        cidr: ${aws_eks_cluster.main.kubernetes_network_config[0].service_ipv4_cidr}
      kubelet:
        flags:
          - --node-labels=pool=worker,cj-pool=${each.key}
          - --register-with-taints=dedicated=trial:NoSchedule
    --CJ
    Content-Type: text/x-shellscript; charset="us-ascii"

    #!/bin/bash
    set -eu
    dnf install -y docker
    systemctl enable --now docker
    --CJ--
  MIME
  )
}
resource "aws_autoscaling_group" "workers" {
  for_each              = local.pools
  name                  = "${var.name}-worker-${each.key}"
  vpc_zone_identifier   = [aws_subnet.workers[each.value].id]
  min_size              = var.size.workers_min
  max_size              = var.size.workers_peak
  desired_capacity      = var.size.workers_min
  protect_from_scale_in = true
  launch_template {
    id      = aws_launch_template.worker[each.key].id
    version = tostring(aws_launch_template.worker[each.key].latest_version)
  }
  lifecycle { ignore_changes = [desired_capacity] }
  depends_on = [
    aws_eks_access_entry.worker,
    aws_iam_role_policy_attachment.workers,
    aws_eks_addon.support,
    aws_route_table_association.workers,
  ]
}
resource "aws_iam_role_policy" "scheduler" {
  role = aws_iam_role.eks["api"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["autoscaling:DescribeAutoScalingGroups", "autoscaling:DescribeAutoScalingInstances"], Resource = "*" },
      { Effect = "Allow", Action = ["autoscaling:SetDesiredCapacity", "autoscaling:TerminateInstanceInAutoScalingGroup", "autoscaling:SetInstanceProtection"], Resource = [for g in aws_autoscaling_group.workers : g.arn] },
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = [for b in aws_s3_bucket.data : "${b.arn}/*"] }
    ]
  })
}
resource "aws_eks_pod_identity_association" "api" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "cj"
  service_account = "control-api"
  role_arn        = aws_iam_role.eks["api"].arn
  depends_on      = [aws_eks_addon.support]
}
resource "aws_iam_role_policy_attachment" "workers" {
  for_each   = { for policy, role in local.policies : policy => role if role == "nodes" }
  role       = aws_iam_role.eks["workers"].name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}
