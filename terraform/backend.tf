terraform {
  backend "s3" {
    bucket         = "capstone-tfstate-908252070469" # bucket provision in bootstrap
    key            = "capstone/terraform.tfstate"
    region         = "ap-south-1"
    dynamodb_table = "capstone-tfstate-lock"
    encrypt        = true
  }
}
