resource "aws_ebs_encryption_by_default" "this" {
  enabled = true
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name               = var.cluster_name
  kubernetes_version = var.cluster_version

  vpc_id     = var.vpc_id
  subnet_ids = var.private_subnets

  endpoint_private_access      = var.cluster_endpoint_private_access
  endpoint_public_access       = var.cluster_endpoint_public_access
  endpoint_public_access_cidrs = var.cluster_endpoint_public_access_cidrs
  enable_irsa                  = false # Using Pod Identity instead
  create_iam_role              = var.create_iam_role
  iam_role_arn                 = var.cluster_iam_role_arn

  # Control-plane logs only exist through EKS control-plane logging; the
  # fluentd DaemonSet tails worker-node container logs and never sees them.
  # Upstream enables only three of the five types, which fails SOC 2
  # (Vanta: "EKS audit logs enabled"). Retention stays at the upstream 90 days.
  enabled_log_types = var.cluster_enabled_log_types
  # Node AMI upgrades are opt-in, not automatic. Upstream defaults
  # use_latest_ami_release_version to true, which re-resolves the AMI from SSM
  # on every plan, so any apply rolls every node group as soon as AWS publishes
  # a new release. With it false and ami_release_version null the module sends
  # release_version = null and AWS keeps the running AMI
  # (eks-managed-node-group/main.tf:480), so nodes only move when asked.
  # Merged per-group because terraform-aws-eks v21 dropped
  # eks_managed_node_group_defaults. Per-group values still win.
  eks_managed_node_groups = {
    for k, v in var.eks_managed_node_groups : k => merge({
      use_latest_ami_release_version = var.use_latest_ami_release_version
      ami_release_version            = var.ami_release_version
    }, v)
  }

  enable_cluster_creator_admin_permissions = var.enable_cluster_creator_admin_permissions

  addons = merge(
    {
      coredns = merge(
        { before_compute = true, addon_version = lookup(var.addon_versions, "coredns", null) },
        var.coredns_configuration_values != null ? { configuration_values = var.coredns_configuration_values } : {}
      )
      eks-pod-identity-agent = { before_compute = true, addon_version = lookup(var.addon_versions, "eks-pod-identity-agent", null) }
      kube-proxy             = { before_compute = true, addon_version = lookup(var.addon_versions, "kube-proxy", null) }
      vpc-cni                = { before_compute = true, addon_version = lookup(var.addon_versions, "vpc-cni", null) }
      aws-ebs-csi-driver = merge(
        {
          addon_version = lookup(var.addon_versions, "aws-ebs-csi-driver", null)
          # Use Pod Identity instead of IRSA for EBS CSI
          # This replaces the old service_account_role_arn approach
          pod_identity_association = [{
            role_arn        = var.ebs_csi_role_arn
            service_account = "ebs-csi-controller-sa"
          }]
        },
        # Tags the driver adds to every EBS volume / snapshot it provisions
        # (PVs). Provider default_tags never reach these: Kubernetes creates them.
        length(var.ebs_csi_extra_volume_tags) > 0 ? {
          configuration_values = jsonencode({
            controller = { extraVolumeTags = var.ebs_csi_extra_volume_tags }
          })
        } : {}
      )
    },
    var.enable_efs ? {
      aws-efs-csi-driver = {
        addon_version = lookup(var.addon_versions, "aws-efs-csi-driver", null)
        pod_identity_association = [{
          role_arn        = var.efs_csi_role_arn
          service_account = "efs-csi-controller-sa"
        }]
      }
    } : {},
    {
      # Disable Application Signals auto-monitoring to prevent OTEL injection
      # (stops auto-instrumentation of Java, Python, Node, .NET).
      #
      # containerLogs is separately toggleable because it is the expensive half:
      # the fluent-bit log shipper drives CloudWatch DataProcessing-Bytes, while
      # containerInsights metrics are what the EKS node alarms read. Turning
      # logs off keeps the alarms working. See var.enable_container_insights_logs.
      amazon-cloudwatch-observability = {
        addon_version = lookup(var.addon_versions, "amazon-cloudwatch-observability", null)
        configuration_values = jsonencode({
          manager = {
            applicationSignals = {
              autoMonitor = {
                monitorAllServices = false
              }
            }
          }
          containerLogs = {
            enabled = var.enable_container_insights_logs
          }
        })
      }
    }
  )

  tags = var.tags
}

resource "aws_security_group_rule" "eks_control_plane_ingress" {
  type              = "ingress"
  from_port         = 443
  to_port           = 443
  protocol          = "tcp"
  security_group_id = module.eks.cluster_security_group_id # EKS control plane security group
  cidr_blocks       = [var.vpc_cidr_block]
  description       = "Allow API (443) from VPC"
}

# Allow all traffic within VPC for pod-to-pod & node-to-node communication
resource "aws_security_group_rule" "eks_nodes_all_vpc_ingress" {
  type              = "ingress"
  from_port         = 0
  to_port           = 65535
  protocol          = "-1"
  security_group_id = module.eks.node_security_group_id
  cidr_blocks       = [var.vpc_cidr_block]
  description       = "Allow all traffic from within VPC for node-to-node/pod-to-pod communication"
}

resource "aws_eks_access_entry" "access" {
  for_each      = var.eks_access_principal_arn
  cluster_name  = module.eks.cluster_name
  principal_arn = each.value
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "access_policy" {
  for_each      = var.eks_access_principal_arn
  cluster_name  = module.eks.cluster_name
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
  principal_arn = each.value

  access_scope {
    type = "cluster"
  }
}

# Separate map so read-only principals do not inherit cluster-admin from the
# association above.
resource "aws_eks_access_entry" "view_access" {
  for_each      = var.eks_view_principal_arn
  cluster_name  = module.eks.cluster_name
  principal_arn = each.value
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "view_access_policy" {
  for_each      = var.eks_view_principal_arn
  cluster_name  = module.eks.cluster_name
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy"
  principal_arn = each.value

  access_scope {
    type = "cluster"
  }
}

locals {
  pg_host     = var.enable_postgres ? module.postgresql[0].db_instance_address : null
  pg_username = var.enable_postgres ? var.username : null

  os_host     = var.enable_opensearch ? module.opensearch[0].domain_endpoint : null
  os_username = var.enable_opensearch ? var.master_user_name : null

  neptune_host = var.enable_neptune ? aws_neptune_cluster.this[0].endpoint : null
  neptune_port = var.enable_neptune ? tostring(aws_neptune_cluster.this[0].port) : null

  s3_vectors_bucket = var.enable_s3_vectors ? aws_s3vectors_vector_bucket.this[0].vector_bucket_name : null

  # Which backend knowledge-hub should use. Derived from what is actually
  # provisioned so the chart reads it from infra-config instead of each env
  # repeating the choice in its values.
  graph_store_backend  = var.enable_neptune ? "neptune" : null
  vector_store_backend = var.enable_s3_vectors ? "s3vectors" : null
}


resource "kubernetes_config_map_v1" "infra_config" {
  metadata {
    name      = "infra-config"
    namespace = "default"
  }

  data = merge(
    {
      S3_BUCKET                     = aws_s3_bucket.nvisionx_buckets["logs"].bucket
      MINIO_BUCKET                  = aws_s3_bucket.nvisionx_buckets["minio"].bucket
      MINIO_LOGO_BUCKET             = aws_s3_bucket.nvisionx_buckets["companylogo"].bucket
      MINIO_CSV_BUCKET              = aws_s3_bucket.nvisionx_buckets["csvfiles"].bucket
      MINIO_APPLICATION_LOGO_BUCKET = aws_s3_bucket.nvisionx_buckets["applogo"].bucket
      S3_DOWNLOAD_BUCKET            = aws_s3_bucket.nvisionx_buckets["downloads"].bucket
      S3_POSTGRES_BACKUP_BUCKET     = aws_s3_bucket.nvisionx_buckets["postgres-backup"].bucket
      S3_OPENSEARCH_BACKUP_BUCKET   = aws_s3_bucket.nvisionx_buckets["os-backup"].bucket
      S3_RAW_CONTENT_CACHE_BUCKET   = aws_s3_bucket.nvisionx_buckets["raw-content-cache"].bucket
      S3_TEXT_CONTENT_CACHE_BUCKET  = aws_s3_bucket.nvisionx_buckets["text-content-cache"].bucket
      S3_LEXICON_INSIGHTS_BUCKET    = aws_s3_bucket.nvisionx_buckets["lexicon-insights"].bucket
      APPCUES_ACCOUNT_ID            = var.appcues_account_id
      APPCUES_BUNDLE_DOMAIN         = var.appcues_bundle_domain
      APPCUES_API_HOSTNAME          = var.appcues_api_hostname
    },

    // Add PG, OS, Neptune, S3 Vectors only when enabled
    { for k, v in {
      POSTGRES_HOST        = local.pg_host
      POSTGRES_USERNAME    = local.pg_username
      OPENSEARCH_HOST      = local.os_host
      OPENSEARCH_USERNAME  = local.os_username
      NEPTUNE_HOST         = local.neptune_host
      NEPTUNE_PORT         = local.neptune_port
      GRAPH_STORE_BACKEND  = local.graph_store_backend
      S3_VECTORS_BUCKET    = local.s3_vectors_bucket
      VECTOR_STORE_BACKEND = local.vector_store_backend
    } : k => v if v != null },

    var.ingress_internet_facing != null ? { ingress-internet-facing = var.ingress_internet_facing } : {},
    var.ingress_certificate_arn != null ? { ingress-certificate-arn = var.ingress_certificate_arn } : {},
    var.ingress_wafv2_acl_arn != null ? { ingress-wafv2-acl-arn = var.ingress_wafv2_acl_arn } : {},
    var.ingress_host != null ? { ingress-host = var.ingress_host } : {},
    { snapshot-repository-name = var.snapshot_repository_name },
    # aws-region kept for backward compat; AWS_REGION added so envFrom works
    # (envFrom silently skips keys that aren't valid env var names, e.g. hyphenated)
    { aws-region = var.region },
    { AWS_REGION = var.region }
  )
}


resource "kubernetes_secret_v1" "infra_secrets" {
  count = var.enable_postgres && var.enable_opensearch ? 1 : 0

  metadata {
    name      = "infra-secrets"
    namespace = "default"
  }
  data = {
    POSTGRES_PASSWORD   = jsondecode(data.aws_secretsmanager_secret_version.postgres[0].secret_string).password
    OPENSEARCH_PASSWORD = jsondecode(data.aws_secretsmanager_secret_version.opensearch[0].secret_string).password
  }
  type = "Opaque"
}

locals {
  docker_auth_b64    = base64encode("${trimspace(var.docker_hub_username)}:${trimspace(var.docker_hub_token)}")
  github_cr_auth_b64 = base64encode("${trimspace(var.github_cr_username)}:${trimspace(var.github_cr_token)}")

  # PLAIN JSON (not base64)
  dockerconfigjson = jsonencode({
    auths = {
      "https://index.docker.io/v1/" = {
        auth     = local.docker_auth_b64
        username = trimspace(var.docker_hub_username) # optional
        password = trimspace(var.docker_hub_token)    # optional
      }
    }
  })

  # PLAIN JSON for GitHub Container Registry (not base64)
  githubcrconfigjson = jsonencode({
    auths = {
      "ghcr.io" = {
        auth     = local.github_cr_auth_b64
        username = trimspace(var.github_cr_username) # optional
        password = trimspace(var.github_cr_token)    # optional
      }
    }
  })
}

resource "kubernetes_secret_v1" "docker_hub" {
  count = length(trimspace(var.docker_hub_username)) > 0 && length(trimspace(var.docker_hub_token)) > 0 ? 1 : 0

  metadata {
    name      = "docker-hub-secret"
    namespace = "default"
  }

  type = "kubernetes.io/dockerconfigjson"

  # DO NOT base64 here; provider will do it.
  data = {
    ".dockerconfigjson" = local.dockerconfigjson
  }
}

resource "kubernetes_secret_v1" "github_cr" {
  count = length(trimspace(var.github_cr_username)) > 0 && length(trimspace(var.github_cr_token)) > 0 ? 1 : 0

  metadata {
    name      = "github-cr-secret"
    namespace = "default"
  }

  type = "kubernetes.io/dockerconfigjson"

  # DO NOT base64 here; provider will do it.
  data = {
    ".dockerconfigjson" = local.githubcrconfigjson
  }
}

# Requires terraform-provider-kubernetes >= 2.x
resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name = "gp3"
    annotations = {
      "storageclass.kubernetes.io/is-default-class" = "true"
    }
  }

  storage_provisioner    = "ebs.csi.aws.com"
  reclaim_policy         = "Delete"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true

  parameters = {
    type      = "gp3"
    fsType    = "ext4"
    encrypted = "true"
  }
}



