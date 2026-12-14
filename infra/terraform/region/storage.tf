resource "aws_db_subnet_group" "db" {
  # A lost worker zone must not trigger failover of the shard recording the loss.
  for_each = local.zones
  name     = "${var.name}-pg-for-${each.key}"
  subnet_ids = [
    for zone, subnet in aws_subnet.control : subnet.id
    if !local.prod || zone != each.key
  ]
}
resource "aws_security_group" "db" {
  vpc_id = aws_vpc.main.id
  ingress {
    protocol    = "tcp"
    from_port   = 5432
    to_port     = 5432
    cidr_blocks = [for s in aws_subnet.control : s.cidr_block]
  }
}
resource "aws_db_instance" "shard" {
  for_each                    = local.pools
  identifier                  = "${var.name}-pg-${each.key}"
  engine                      = "postgres"
  engine_version              = "17"
  instance_class              = var.size.db_class
  allocated_storage           = var.size.db_gib
  storage_type                = "gp3"
  storage_encrypted           = true
  db_name                     = "judging"
  username                    = "cjadmin"
  manage_master_user_password = true
  publicly_accessible         = false
  db_subnet_group_name        = aws_db_subnet_group.db[each.value].name
  vpc_security_group_ids      = [aws_security_group.db.id]
  availability_zone           = local.prod ? null : local.zones["0"]
  multi_az                    = local.prod
  backup_retention_period     = var.size.backup_days
  deletion_protection         = local.prod
  skip_final_snapshot         = !local.prod
  final_snapshot_identifier   = "${var.name}-${each.key}-retired"
}
resource "aws_s3_bucket" "data" {
  for_each = toset(["sources", "bundles", "snapshots"])
  bucket   = "${var.name}-${data.aws_caller_identity.current.account_id}-${each.key}"
}
resource "aws_s3_bucket_public_access_block" "private" {
  for_each                = aws_s3_bucket.data
  bucket                  = each.value.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}
resource "aws_s3_bucket_lifecycle_configuration" "snapshots" {
  bucket = aws_s3_bucket.data["snapshots"].id
  rule {
    id     = "expire-week"
    status = "Enabled"
    filter { prefix = "" }
    expiration { days = 7 }
  }
}
resource "aws_ecr_repository" "images" {
  name                 = "${var.name}/tasks"
  image_tag_mutability = "IMMUTABLE"
}
output "endpoints" {
  value = {
    cluster  = aws_eks_cluster.main.name
    entry    = { for key, lb in aws_lb.edge : key => lb.dns_name }
    shards   = { for key, db in aws_db_instance.shard : key => db.endpoint }
    buckets  = { for key, bucket in aws_s3_bucket.data : key => bucket.id }
    registry = aws_ecr_repository.images.repository_url
  }
}

resource "aws_eks_pod_identity_association" "agent" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "execution"
  service_account = "worker-agent"
  role_arn        = aws_iam_role.eks["agent"].arn
  depends_on      = [aws_eks_addon.support]
}
resource "aws_iam_role_policy" "agent" {
  role = aws_iam_role.eks["agent"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = "*" },
      { Effect = "Allow", Action = ["ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload", "ecr:PutImage"], Resource = aws_ecr_repository.images.arn },
      { Effect = "Allow", Action = ["s3:GetObject"], Resource = [for b in aws_s3_bucket.data : "${b.arn}/*"] },
      { Effect = "Allow", Action = ["s3:PutObject", "s3:DeleteObject"], Resource = [for key in ["bundles", "snapshots"] : "${aws_s3_bucket.data[key].arn}/*"] }
    ]
  })
}
