terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  backend "s3" {
    key          = "dev/terraform.tfstate"
    region       = "eu-north-1"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = "eu-north-1"
  default_tags {
    tags = { Project = "ai-sre", Environment = "dev", ManagedBy = "terraform" }
  }
}

variable "image_tag" {
  type = string
}

locals {
  name = "ai-sre-dev"
}

data "aws_ecr_repository" "app" {
  name = "ai-sre-app"
}

module "network" {
  source = "../../modules/network"
  name   = local.name
  azs    = ["eu-north-1a", "eu-north-1b", "eu-north-1c"]
}

module "app" {
  source           = "../../modules/app"
  name             = local.name
  vpc_id           = module.network.vpc_id
  subnet_ids       = module.network.subnet_ids
  image_repository = data.aws_ecr_repository.app.repository_url
  image_tag        = var.image_tag
  instance_profile = "ai-sre-instance"
}

output "url" {
  value = module.app.url
}