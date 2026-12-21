terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
      # 6.70.0 is the first release that accepts Policy-Min-TLS-1-2-FIPS-PQ-2026-10
      version = ">= 6.70.0"
    }
  }
}
