terraform {
  required_version = ">= 1.11, < 2"
  backend "s3" {}
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.28.0"
    }
  }
}

variable "environment" {
  type = string
  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Choose dev or prod."
  }
}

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

provider "aws" {
  region = "eu-central-1"
}
provider "aws" {
  alias  = "asia"
  region = "ap-northeast-1"
}
provider "aws" {
  alias  = "america"
  region = "us-east-1"
}

module "europe" {
  source = "./region"
  name   = "cj-${var.environment}-eu"
  base   = 0
  size   = var.size
}
module "asia" {
  count     = var.environment == "prod" ? 1 : 0
  source    = "./region"
  providers = { aws = aws.asia }
  name      = "cj-prod-ap"
  base      = 4
  size      = var.size
}
module "america" {
  count     = var.environment == "prod" ? 1 : 0
  source    = "./region"
  providers = { aws = aws.america }
  name      = "cj-prod-us"
  base      = 8
  size      = var.size
}

output "regional_endpoints" {
  value = concat([module.europe.endpoints], module.asia[*].endpoints, module.america[*].endpoints)
}
