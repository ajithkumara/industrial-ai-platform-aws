# =============================================================================
# Stage 1 — Minimum Viable Ingestion (cost-safe, ephemeral)
# =============================================================================
# Creates ONLY: Kinesis + S3 + DynamoDB + IAM.
# Intentionally skips: KMS CMKs, VPC endpoints, CloudTrail, Secrets Manager,
# ECR, CloudWatch alarms. See COST_WARNING.md.
#
# COST: ~$0.015 for a 1-hour Kinesis shard. S3 + DynamoDB within Free Tier.
# Run `terraform destroy` immediately after testing.
# =============================================================================

locals {
  prefix = "${var.project_prefix}-${var.environment}"

  # Kinesis name/ARN are constructed (not read from the resource) so IAM
  # policies stay valid whether or not the stream exists (enable_kinesis).
  kinesis_stream_name = "${local.prefix}-telemetryhub"
  kinesis_stream_arn  = "arn:aws:kinesis:${var.aws_region}:${data.aws_caller_identity.current.account_id}:stream/${local.prefix}-telemetryhub"
}

# ---------------------------------------------------------------------------
# Data
# ---------------------------------------------------------------------------
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# ---------------------------------------------------------------------------
# S3 — Bronze lake bucket (AWS-managed SSE, no CMK, no access-logging bucket)
# ---------------------------------------------------------------------------
resource "aws_s3_bucket" "lake" {
  # Bucket names must be globally unique. Using account ID + region scopes it.
  bucket        = "${local.prefix}-lake-${data.aws_caller_identity.current.account_id}"
  force_destroy = true # Stage 1: allow destroy even with objects

  lifecycle {
    # Stage 1: force_destroy = true so `terraform destroy` works cleanly.
    # In production (full dev / prod env), set force_destroy = false and
    # add prevent_destroy = true.
  }
}

resource "aws_s3_bucket_versioning" "lake" {
  bucket = aws_s3_bucket.lake.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "lake" {
  bucket = aws_s3_bucket.lake.id
  rule {
    apply_server_side_encryption_by_default {
      # AWS-managed key (free). Upgrade to aws:kms + CMK in full dev env.
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = false
  }
}

resource "aws_s3_bucket_public_access_block" "lake" {
  bucket                  = aws_s3_bucket.lake.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# TLS-only bucket policy
resource "aws_s3_bucket_policy" "lake_tls" {
  bucket = aws_s3_bucket.lake.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyNonTLS"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource = [
        aws_s3_bucket.lake.arn,
        "${aws_s3_bucket.lake.arn}/*",
      ]
      Condition = {
        Bool = { "aws:SecureTransport" = "false" }
      }
    }]
  })
}

# ---------------------------------------------------------------------------
# Kinesis Data Stream — 1 shard, 24h retention, AWS-managed KMS
# 24h retention (default) to avoid the $0.023/shard-hr extended-retention fee.
# Use the full dev env (168h) when you need replay across days.
# ---------------------------------------------------------------------------
# COST: 1 provisioned shard ~ $12/month even when idle. Off by default;
# set enable_kinesis = true only while running the streaming demo.
resource "aws_kinesis_stream" "telemetry" {
  count            = var.enable_kinesis ? 1 : 0
  name             = local.kinesis_stream_name
  shard_count      = 1
  retention_period = 24 # hours — free tier; 168h costs extra

  stream_mode_details {
    stream_mode = "PROVISIONED"
  }

  encryption_type = "KMS"
  kms_key_id      = "alias/aws/kinesis" # AWS-managed, no charge for the key itself
}

# ---------------------------------------------------------------------------
# DynamoDB — checkpoint table (on-demand, AWS-managed encryption)
# ---------------------------------------------------------------------------
resource "aws_dynamodb_table" "checkpoints" {
  name         = "${local.prefix}-checkpoints"
  billing_mode = "PAY_PER_REQUEST" # on-demand; Free Tier covers tiny checkpoint volume

  hash_key  = "shard_id"
  range_key = "stream_name"

  attribute {
    name = "shard_id"
    type = "S"
  }

  attribute {
    name = "stream_name"
    type = "S"
  }

  # AWS-managed encryption (free). Use CMK in full dev env for CKV2_AWS_119 compliance.
  server_side_encryption {
    enabled = true
    # kms_key_arn not set → AWS-managed key
  }

  point_in_time_recovery {
    enabled = true
  }
}

# ---------------------------------------------------------------------------
# IAM — consumer role
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "consumer_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "consumer" {
  name               = "${local.prefix}-consumer"
  assume_role_policy = data.aws_iam_policy_document.consumer_assume.json
}

data "aws_iam_policy_document" "consumer_policy" {
  # Kinesis — read from the stream
  statement {
    sid    = "KinesisRead"
    effect = "Allow"
    actions = [
      "kinesis:GetRecords",
      "kinesis:GetShardIterator",
      "kinesis:DescribeStream",
      "kinesis:DescribeStreamSummary",
      "kinesis:ListShards",
      "kinesis:ListStreams",
    ]
    resources = [local.kinesis_stream_arn]
  }

  # Kinesis KMS — decrypt records
  statement {
    sid    = "KinesisKMS"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey",
    ]
    resources = ["*"] # AWS-managed key ARN is account-specific; * is safe with condition
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["kinesis.${data.aws_region.current.name}.amazonaws.com"]
    }
  }

  # S3 — write raw bronze + DLQ
  statement {
    sid    = "S3Write"
    effect = "Allow"
    actions = [
      "s3:PutObject",
      "s3:GetObject",
      "s3:ListBucket",
    ]
    resources = [
      aws_s3_bucket.lake.arn,
      "${aws_s3_bucket.lake.arn}/*",
    ]
  }

  # DynamoDB — checkpoint read/write
  statement {
    sid    = "DynamoDBCheckpoint"
    effect = "Allow"
    actions = [
      "dynamodb:GetItem",
      "dynamodb:PutItem",
      "dynamodb:UpdateItem",
      "dynamodb:DeleteItem",
      "dynamodb:Scan",
      "dynamodb:Query",
    ]
    resources = [aws_dynamodb_table.checkpoints.arn]
  }
}

resource "aws_iam_role_policy" "consumer" {
  name   = "${local.prefix}-consumer-policy"
  role   = aws_iam_role.consumer.id
  policy = data.aws_iam_policy_document.consumer_policy.json
}

# ---------------------------------------------------------------------------
# IAM — producer role
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "producer_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "producer" {
  name               = "${local.prefix}-producer"
  assume_role_policy = data.aws_iam_policy_document.producer_assume.json
}

data "aws_iam_policy_document" "producer_policy" {
  statement {
    sid    = "KinesisWrite"
    effect = "Allow"
    actions = [
      "kinesis:PutRecord",
      "kinesis:PutRecords",
      "kinesis:DescribeStream",
      "kinesis:DescribeStreamSummary",
    ]
    resources = [local.kinesis_stream_arn]
  }

  statement {
    sid    = "KinesisKMS"
    effect = "Allow"
    actions = [
      "kms:GenerateDataKey",
      "kms:Decrypt",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["kinesis.${data.aws_region.current.name}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "producer" {
  name   = "${local.prefix}-producer-policy"
  role   = aws_iam_role.producer.id
  policy = data.aws_iam_policy_document.producer_policy.json
}

# ---------------------------------------------------------------------------
# CloudWatch — dashboards, alarms, SNS alerting
# ---------------------------------------------------------------------------
# Gated with Kinesis: its alarms watch Kinesis metrics, and the
# no-incoming-records alarm treats missing data as breaching (would spam).
module "monitoring" {
  count  = var.enable_kinesis ? 1 : 0
  source = "../../modules/cloudwatch"

  name_prefix         = local.prefix
  environment         = var.environment
  kinesis_stream_name = local.kinesis_stream_name
  alarm_email         = "aakumara@gmail.com"

  # Stage 1: no CMK — use AWS-managed keys (free)
  log_kms_key_arn = null
  sns_kms_key_id  = null
  log_retention_days = 7  # keep costs near $0 in dev

  tags = {
    Project     = "industrial-ai-platform"
    Environment = "dev-stage1"
    ManagedBy   = "terraform"
    CostStage   = "stage1-ephemeral"
  }
}

# ---------------------------------------------------------------------------
# GitHub OIDC CI role (optional — only created when github_org is set)
# ---------------------------------------------------------------------------
resource "aws_iam_openid_connect_provider" "github" {
  count = var.github_org != "" ? 1 : 0

  url = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
  # GitHub's OIDC thumbprint (stable; last verified 2024)
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1"]
}

data "aws_iam_policy_document" "github_oidc_assume" {
  count = var.github_org != "" ? 1 : 0

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github[0].arn]
    }
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_org}/${var.github_repo}:*"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "github_ci" {
  count = var.github_org != "" ? 1 : 0

  name               = "${local.prefix}-github-ci"
  assume_role_policy = data.aws_iam_policy_document.github_oidc_assume[0].json
}

# CI role needs S3 + Kinesis + DynamoDB read for tests
data "aws_iam_policy_document" "github_ci_policy" {
  count = var.github_org != "" ? 1 : 0

  statement {
    sid    = "TerraformState"
    effect = "Allow"
    actions = [
      "s3:GetObject", "s3:PutObject", "s3:ListBucket",
      "s3:DeleteObject",
    ]
    resources = [
      # Replace with your bootstrap state bucket ARN after running bootstrap
      "arn:aws:s3:::${var.project_prefix}-tf-state-*",
      "arn:aws:s3:::${var.project_prefix}-tf-state-*/*",
    ]
  }

  statement {
    sid    = "TerraformStateLock"
    effect = "Allow"
    actions = [
      "dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:DeleteItem",
    ]
    resources = ["arn:aws:dynamodb:*:${data.aws_caller_identity.current.account_id}:table/${var.project_prefix}-tf-lock"]
  }

  statement {
    sid    = "CoreResourcesReadWrite"
    effect = "Allow"
    actions = [
      "kinesis:*", "s3:*", "dynamodb:*",
      "iam:GetRole", "iam:ListRoles",
    ]
    resources = ["*"]
    # Note: tighten to specific ARNs before production use (R1 risk)
  }
}

resource "aws_iam_role_policy" "github_ci" {
  count = var.github_org != "" ? 1 : 0

  name   = "${local.prefix}-github-ci-policy"
  role   = aws_iam_role.github_ci[0].id
  policy = data.aws_iam_policy_document.github_ci_policy[0].json
}

# ---------------------------------------------------------------------------
# Athena — Glue catalog + telemetry table + workgroup + results bucket
# ---------------------------------------------------------------------------
module "athena" {
  source = "../../modules/athena"

  name_prefix     = local.prefix
  environment     = var.environment
  region          = data.aws_region.current.name
  lake_bucket     = aws_s3_bucket.lake.id
  lake_bucket_arn = aws_s3_bucket.lake.arn

  tags = {
    Project     = "industrial-ai-platform"
    Environment = "dev-stage1"
    ManagedBy   = "terraform"
    CostStage   = "stage1-ephemeral"
  }
}

# ---------------------------------------------------------------------------
# Fleet API — Lambda + API Gateway HTTP API (dynamic dashboard backend)
# ---------------------------------------------------------------------------
module "fleet_api" {
  source = "../../modules/fleet_api"

  name_prefix               = local.prefix
  environment               = var.environment
  region                    = data.aws_region.current.name
  lake_bucket               = aws_s3_bucket.lake.id
  lake_bucket_arn           = aws_s3_bucket.lake.arn
  athena_results_bucket     = module.athena.results_bucket
  athena_results_bucket_arn = module.athena.results_bucket_arn
  athena_database           = module.athena.database_name
  athena_table              = module.athena.table_name
  athena_workgroup          = module.athena.workgroup_name

  lambda_timeout = 60
  lambda_memory  = 256

  tags = {
    Project     = "industrial-ai-platform"
    Environment = "dev-stage1"
    ManagedBy   = "terraform"
    CostStage   = "stage1-ephemeral"
  }

  depends_on = [module.athena]
}

# ── Edge Server (EC2 t3.micro — MP91 TCP listener) ───────────────────────────
#
# Uses the default VPC / public subnets that exist in every AWS account.
# No new VPC needed for dev. Elastic IP gives a stable public IP that
# won't change when the instance is stopped or restarted.
#
# COST WARNING: ~$8.50 USD/month (t3.micro) while running.
#               Stop with: aws ec2 stop-instances --instance-ids <id>
#               Destroy with: terraform destroy -target=module.edge_server

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default_public" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "map-public-ip-on-launch"
    values = ["true"]
  }
}

module "edge_server" {
  source = "../../modules/edge_server"

  name_prefix     = local.prefix
  region          = data.aws_region.current.name
  vpc_id          = data.aws_vpc.default.id
  subnet_id       = tolist(data.aws_subnets.default_public.ids)[0]
  lake_bucket     = aws_s3_bucket.lake.id
  lake_bucket_arn = aws_s3_bucket.lake.arn

  # SSH disabled by default — open only if you need to debug the instance.
  # To enable: set ssh_allowed_cidrs = ["<your-ip>/32"] and key_pair_name
  ssh_allowed_cidrs = []
  key_pair_name     = ""

  # Edge alarm notifications (recover/reboot events). Set alarm_email in terraform.tfvars.
  alarm_email = var.alarm_email

  tags = {
    Project     = "industrial-ai-platform"
    Environment = "dev-stage1"
    ManagedBy   = "terraform"
    CostStage   = "stage1-ephemeral"
  }
}

# ── MP91 tracking dashboard (login + live data) ──────────────────────────────
# Hot path: the edge server may read the "someone is watching" flag and write the latest live position,
# only for DEVICE#* items in the fleet table. No other table access. Attached in place: no instance change.
resource "aws_iam_role_policy" "edge_live" {
  name = "${local.prefix}-edge-live-position"
  role = module.edge_server.role_name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = ["dynamodb:GetItem", "dynamodb:PutItem"]
      Resource  = module.mp91_tracking.fleet_table_arn
      Condition = { "ForAllValues:StringLike" = { "dynamodb:LeadingKeys" = ["DEVICE#*"] } }
    }]
  })
}

module "mp91_tracking" {
  source = "../../modules/mp91_tracking"
  providers = {
    aws           = aws
    aws.us_east_1 = aws.us_east_1
  }

  name_prefix         = local.prefix
  region              = data.aws_region.current.name
  lake_bucket         = aws_s3_bucket.lake.id
  lake_bucket_arn     = aws_s3_bucket.lake.arn
  admin_email         = var.tracking_admin_email
  custom_domain       = var.tracking_domain
  custom_domain_ready = var.tracking_domain_ready
  use_fleetpilot_web  = var.use_fleetpilot_web

  # Alert email (SES). Blank domain = off. Recipients listed here get an AWS verification email (sandbox).
  email_domain          = var.alert_email_domain
  email_test_recipients = var.alert_email_test_recipients

  # Pipeline alarms go to the same confirmed SNS topic as the edge-server alarms.
  alarm_topic_arn = module.edge_server.alarm_topic_arn

  tags = {
    Project     = "industrial-ai-platform"
    Environment = "dev-stage1"
    ManagedBy   = "terraform"
    CostStage   = "stage1-ephemeral"
  }
}
