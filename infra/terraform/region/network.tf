terraform {
  required_providers {
    aws = { source = "hashicorp/aws" }
  }
}

variable "name" { type = string }
variable "base" { type = number }
variable "size" {
  type = object({
    zones           = number
    control_type    = string
    nodes_per_zone  = number
    worker_type     = string
    worker_disk_gib = number
    pools_per_zone  = number
    workers_min     = number
    workers_peak    = number
    db_class        = string
    db_gib          = number
    backup_days     = number
  })
}

data "aws_availability_zones" "available" {
  state = "available"
  filter {
    name   = "zone-type"
    values = ["availability-zone"]
  }
}
data "aws_caller_identity" "current" {}
locals {
  prod = var.size.zones == 3
  # EKS control plane and RDS subnet group require two AZs even in dev.
  network_zones = { for i in range(max(2, var.size.zones)) : tostring(i) => data.aws_availability_zones.available.names[i] }
  zones         = { for i, az in local.network_zones : i => az if tonumber(i) < var.size.zones }
  pools = { for pair in setproduct(keys(local.zones), range(var.size.pools_per_zone)) :
  "${pair[0]}-${pair[1]}" => pair[0] }
}
resource "aws_vpc" "main" {
  cidr_block           = "10.${var.base}.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = var.name }
}
resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
}
resource "aws_subnet" "public" {
  for_each          = local.zones
  availability_zone = each.value
  vpc_id            = aws_vpc.main.id
  cidr_block        = cidrsubnet(aws_vpc.main.cidr_block, 8, 240 + tonumber(each.key))
}
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }
}
resource "aws_route_table_association" "public" {
  for_each       = local.zones
  subnet_id      = aws_subnet.public[each.key].id
  route_table_id = aws_route_table.public.id
}
resource "aws_eip" "nat" {
  for_each = local.zones
  domain   = "vpc"
}
resource "aws_nat_gateway" "az" {
  for_each      = local.zones
  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id
  depends_on    = [aws_internet_gateway.main]
}
resource "aws_subnet" "control" {
  for_each          = local.network_zones
  availability_zone = each.value
  vpc_id            = aws_vpc.main.id
  cidr_block        = cidrsubnet(aws_vpc.main.cidr_block, 4, tonumber(each.key))
}
resource "aws_vpc_ipv4_cidr_block_association" "workers" {
  for_each   = local.zones
  vpc_id     = aws_vpc.main.id
  cidr_block = "10.${var.base + 1 + tonumber(each.key)}.0.0/16"
}
resource "aws_subnet" "workers" {
  for_each          = local.zones
  availability_zone = each.value
  vpc_id            = aws_vpc.main.id
  cidr_block        = aws_vpc_ipv4_cidr_block_association.workers[each.key].cidr_block
}
resource "aws_route_table" "private" {
  for_each = local.network_zones
  vpc_id   = aws_vpc.main.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.az[local.prod ? each.key : "0"].id
  }
}
resource "aws_route_table_association" "control" {
  for_each       = local.network_zones
  subnet_id      = aws_subnet.control[each.key].id
  route_table_id = aws_route_table.private[each.key].id
}
resource "aws_route_table_association" "workers" {
  for_each       = local.zones
  subnet_id      = aws_subnet.workers[each.key].id
  route_table_id = aws_route_table.private[each.key].id
}
resource "aws_vpc_endpoint" "s3" {
  service_name    = "com.amazonaws.${data.aws_region.current.region}.s3"
  vpc_id          = aws_vpc.main.id
  route_table_ids = [for rt in aws_route_table.private : rt.id]
}
data "aws_region" "current" {}

resource "aws_vpc_endpoint" "registry" {
  for_each            = toset(["ecr.api", "ecr.dkr"])
  service_name        = "com.amazonaws.${data.aws_region.current.region}.${each.key}"
  vpc_endpoint_type   = "Interface"
  vpc_id              = aws_vpc.main.id
  private_dns_enabled = true
  subnet_ids          = [for id, az in local.zones : aws_subnet.control[id].id]
  security_group_ids  = [local.cluster_sg]
}

# Внешние балансировщики HTTPS и SSH
locals {
  entries = {
    https = { port = 443, node_port = 30443 }
    ssh   = { port = 22, node_port = 30022 }
  }
  targets = { for pair in setproduct(keys(local.entries), keys(local.zones)) :
  "${pair[0]}-${pair[1]}" => { entry = pair[0], zone = pair[1] } }
}
resource "aws_security_group" "edge" {
  for_each = local.entries
  vpc_id   = aws_vpc.main.id
  ingress {
    protocol    = "tcp"
    from_port   = each.value.port
    to_port     = each.value.port
    cidr_blocks = ["0.0.0.0/0"]
  }
  egress {
    protocol    = "tcp"
    from_port   = each.value.node_port
    to_port     = each.value.node_port
    cidr_blocks = [aws_vpc.main.cidr_block]
  }
}
resource "aws_vpc_security_group_ingress_rule" "nodeport" {
  for_each                     = local.entries
  security_group_id            = local.cluster_sg
  referenced_security_group_id = aws_security_group.edge[each.key].id
  ip_protocol                  = "tcp"
  from_port                    = each.value.node_port
  to_port                      = each.value.node_port
}
resource "aws_lb" "edge" {
  for_each                         = local.entries
  name                             = "${var.name}-${each.key}"
  load_balancer_type               = "network"
  internal                         = false
  enable_cross_zone_load_balancing = true
  subnets                          = [for s in aws_subnet.public : s.id]
  security_groups                  = [aws_security_group.edge[each.key].id]
  depends_on                       = [aws_route_table_association.public]
}
resource "aws_lb_target_group" "edge" {
  for_each    = local.entries
  vpc_id      = aws_vpc.main.id
  protocol    = "TCP"
  port        = each.value.node_port
  target_type = "instance"
  health_check { protocol = "TCP" }
}
resource "aws_lb_listener" "edge" {
  for_each          = local.entries
  load_balancer_arn = aws_lb.edge[each.key].arn
  protocol          = "TCP"
  port              = each.value.port
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.edge[each.key].arn
  }
}
resource "aws_autoscaling_attachment" "control" {
  for_each               = local.targets
  autoscaling_group_name = aws_eks_node_group.control[each.value.zone].resources[0].autoscaling_groups[0].name
  lb_target_group_arn    = aws_lb_target_group.edge[each.value.entry].arn
}
