terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

# ============================================
# 1. VPC (Networking)
# ============================================
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "5.5.1"

  name = "${var.cluster_name}-vpc"
  cidr = "10.0.0.0/16"

  azs             = ["${var.aws_region}a", "${var.aws_region}b"]
  private_subnets = ["10.0.1.0/24", "10.0.2.0/24"]
  public_subnets  = ["10.0.101.0/24", "10.0.102.0/24"]

  enable_nat_gateway   = true
  single_nat_gateway   = true # Cost saving for lab
  enable_dns_hostnames = true

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb"           = 1
    "kubernetes.io/cluster/${var.cluster_name}" = "owned"
  }

  public_subnet_tags = {
    "kubernetes.io/role/elb"                    = 1
    "kubernetes.io/cluster/${var.cluster_name}" = "owned"
  }
}

# ============================================
# 2. ECR (Container Registry)
# ============================================
resource "aws_ecr_repository" "app_repo" {
  name                 = "capstone-app"
  image_tag_mutability = "MUTABLE"
  force_delete         = true

  # Industry standard: Scan on push enabled
  image_scanning_configuration {
    scan_on_push = true
  }
}

# ============================================
# 3. EKS (Kubernetes Cluster)
# ============================================
module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "20.8.4"

  cluster_name    = var.cluster_name
  cluster_version = "1.34"

  vpc_id                         = module.vpc.vpc_id
  subnet_ids                     = module.vpc.private_subnets
  cluster_endpoint_public_access = true

  eks_managed_node_groups = {
    main = {
      min_size       = 1
      max_size       = 3
      desired_size   = 2
      instance_types = ["t3.small"]
      capacity_type  = "ON_DEMAND"
    }
  }

  # Grant the GitHub App Role access to this cluster
  access_entries = {
    #1. Give the App pipeline
    github_app = {
      principal_arn = var.app_role_arn
      policy_associations = {
        admin = {
          policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = {
            type = "cluster"
          }
        }
      }
    }

    # 2. Give the Infra pipeline access (NEW)
    github_infra = {
      principal_arn = var.infra_role_arn
      policy_associations = {
        admin = {
          policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = {
            type = "cluster"
          }
        }
      }
    }

    # 3.
    local_admin = {
      principal_arn = "arn:aws:iam::908252070469:user/admin-mohammad"
      policy_associations = {
        admin = {
          policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = {
            type = "cluster"
          }
        }
      }
    }
  }
}
# Get eror in kubectl server authentications
# ============================================
# 4. RDS (PostgreSQL Database)
# ============================================
resource "aws_db_subnet_group" "db_subnets" {
  name       = "capstone-db-subnets"
  subnet_ids = module.vpc.private_subnets
}

resource "aws_security_group" "rds_sg" {
  name        = "capstone-rds-sg"
  description = "Allow traffic from EKS worker nodes"
  vpc_id      = module.vpc.vpc_id

  ingress {
    from_port   = 5432
    to_port     = 5432
    protocol    = "tcp"
    cidr_blocks = ["10.0.0.0/16"] # Internal VPC traffic only
  }
}

resource "aws_db_instance" "postgres" {
  identifier             = "capstone-db"
  engine                 = "postgres"
  engine_version         = "15"
  instance_class         = "db.t3.micro"
  allocated_storage      = 20
  db_name                = "shortener"
  username               = "postgres"
  password               = var.db_password
  db_subnet_group_name   = aws_db_subnet_group.db_subnets.name
  vpc_security_group_ids = [aws_security_group.rds_sg.id]
  skip_final_snapshot    = true
}

# ============================================
# 5. SSM Parameters (The Decoupling Contract)
# ============================================
resource "aws_ssm_parameter" "ecr_url" {
  name  = "/capstone/ecr_url"
  type  = "String"
  value = aws_ecr_repository.app_repo.repository_url
}

resource "aws_ssm_parameter" "rds_endpoint" {
  name  = "/capstone/rds_endpoint"
  type  = "String"
  value = aws_db_instance.postgres.endpoint
}

resource "aws_ssm_parameter" "cluster_name" {
  name  = "/capstone/cluster_name"
  type  = "String"
  value = module.eks.cluster_name
}
