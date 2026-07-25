terraform {
  required_version = ">= 1.10.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"
}

# ------------------------------------------------------------------
# Variables
# ------------------------------------------------------------------
variable "aws_region" {
  type        = string
  default     = "us-east-1"
  description = "AWS Region to deploy resources"
}

variable "app_name" {
  type        = string
  default     = "vaultwarden-serverless"
  description = "Application name prefix"
}

variable "pg_database_url" {
  type        = string
  description = "PostgreSQL Connection String"
  sensitive   = true
  nullable    = false
}

variable "admin_token" {
  type        = string
  description = "Admin token"
  sensitive   = true
  nullable    = false
}

variable "domain_name" {
  type        = string
  default     = "vw.control-alt-del.org"
  description = "Custom domain name for Vaultwarden"
}


# ------------------------------------------------------------------
# Secrets Manager (Ephemeral Storage)
# ------------------------------------------------------------------
resource "aws_secretsmanager_secret" "db_credentials" {
  name                    = "${var.app_name}-db-credentials"
  description             = "PostgreSQL connection string for ${var.app_name}"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "db_credentials_version" {
  secret_id = aws_secretsmanager_secret.db_credentials.id
  secret_string_wo = jsonencode({
    DATABASE_URL  = var.pg_database_url
    ADMIN_TOKEN   = var.admin_token
    SMTP_USERNAME = aws_iam_access_key.ses_smtp_key.id
    SMTP_PASSWORD = aws_iam_access_key.ses_smtp_key.ses_smtp_password_v4
  })
  secret_string_wo_version = 4
}

# ------------------------------------------------------------------
# 1. ECR Repository
# ------------------------------------------------------------------
resource "aws_ecr_repository" "vaultwarden" {
  name                 = "${var.app_name}-repo"
  image_tag_mutability = "MUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }
}

# ------------------------------------------------------------------
# 2. IAM Execution Role & Policies
# ------------------------------------------------------------------
resource "aws_iam_role" "lambda_role" {
  name = "${var.app_name}-execution-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "basic_execution" {
  role       = aws_iam_role.lambda_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# IAM Policy for Lambda to Read Secrets
resource "aws_iam_policy" "lambda_secrets_access" {
  name        = "${var.app_name}-lambda-secrets-policy"
  description = "Allows Lambdas to retrieve DB credentials from Secrets Manager"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = aws_secretsmanager_secret.db_credentials.arn
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_secrets_attach" {
  role       = aws_iam_role.lambda_role.name
  policy_arn = aws_iam_policy.lambda_secrets_access.arn
}

data "aws_ecr_image" "vaultwarden_latest" {
  repository_name = aws_ecr_repository.vaultwarden.name
  image_tag       = "latest"

  depends_on = [
    aws_ecr_repository.vaultwarden
  ]
}

# ------------------------------------------------------------------
# 3. Optimized AWS Lambda Function (ARM64 / Postgres)
# ------------------------------------------------------------------
resource "aws_lambda_function" "vaultwarden" {
  function_name = var.app_name
  role          = aws_iam_role.lambda_role.arn
  package_type  = "Image"
  image_uri     = "${aws_ecr_repository.vaultwarden.repository_url}@${data.aws_ecr_image.vaultwarden_latest.image_digest}"
  architectures = ["arm64"]
  memory_size   = 512
  timeout       = 30

  environment {
    variables = {
      DOMAIN                       = "https://${var.domain_name}"
      SIGNUPS_ALLOWED              = "false"
      DATABASE_MAX_CONNS           = "10"
      DATABASE_MIN_CONNS           = "1"
      DATABASE_TIMEOUT             = "60"
      DATA_FOLDER                  = "/tmp/data"
      SECRET_ARN                   = aws_secretsmanager_secret.db_credentials.arn
      ROCKET_PORT                  = "8080"
      AWS_LWA_PORT                 = "8080"
      AWS_LWA_BINARY_CONTENT_TYPES = "application/wasm,application/octet-stream,image/*,font/*"
      AWS_LWA_ENABLE_COMPRESSION   = "true"
      SMTP_FROM                    = "vaultwarden@control-alt-del.org"
      SMTP_FROM_NAME               = "Vaultwarden"
      SMTP_HOST                    = "email-smtp.${var.aws_region}.amazonaws.com"
      SMTP_PORT                    = "587"
      SMTP_SECURITY                = "starttls"
    }
  }

  depends_on = [
    aws_iam_role_policy_attachment.basic_execution,
    aws_iam_role_policy_attachment.lambda_secrets_attach
  ]
}

# ------------------------------------------------------------------
# 4. API Gateway (HTTP API v2)
# ------------------------------------------------------------------
resource "aws_apigatewayv2_api" "vaultwarden_api" {
  name          = "${var.app_name}-api"
  protocol_type = "HTTP"

  cors_configuration {
    allow_origins = ["*"]
    allow_methods = ["*"]
    allow_headers = ["*"]
  }
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.vaultwarden_api.id
  name        = "$default"
  auto_deploy = true
}

resource "aws_apigatewayv2_integration" "lambda_integration" {
  api_id                 = aws_apigatewayv2_api.vaultwarden_api.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.vaultwarden.invoke_arn
  payload_format_version = "2.0"
}

resource "aws_apigatewayv2_route" "default_route" {
  api_id    = aws_apigatewayv2_api.vaultwarden_api.id
  route_key = "$default"
  target    = "integrations/${aws_apigatewayv2_integration.lambda_integration.id}"
}

resource "aws_lambda_permission" "allow_apigateway_invoke" {
  statement_id  = "AllowExecutionFromAPIGateway"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.vaultwarden.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.vaultwarden_api.execution_arn}/*/*"
}

# ------------------------------------------------------------------
# 5. CloudFront Distribution Data Sources & Locals
# ------------------------------------------------------------------
locals {
  api_gw_domain = replace(aws_apigatewayv2_api.vaultwarden_api.api_endpoint, "https://", "")
}

data "aws_cloudfront_origin_request_policy" "all_viewer_except_host" {
  name = "Managed-AllViewerExceptHostHeader"
}

data "aws_cloudfront_cache_policy" "caching_optimized" {
  name = "Managed-CachingOptimized"
}

data "aws_cloudfront_cache_policy" "caching_disabled" {
  name = "Managed-CachingDisabled"
}

# ------------------------------------------------------------------
# 6. CloudFront Distribution
# ------------------------------------------------------------------
resource "aws_cloudfront_distribution" "vaultwarden_cdn" {
  enabled         = true
  is_ipv6_enabled = true
  comment         = "CloudFront distribution for ${var.app_name}"
  price_class     = "PriceClass_100"
  aliases         = [var.domain_name]
  origin {
    domain_name = local.api_gw_domain
    origin_id   = "VaultwardenApiGwOrigin"

    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "https-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  default_cache_behavior {
    target_origin_id       = "VaultwardenApiGwOrigin"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods         = ["GET", "HEAD"]

    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_optimized.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
  }

  ordered_cache_behavior {
    path_pattern           = "/admin/*"
    target_origin_id       = "VaultwardenApiGwOrigin"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods         = ["GET", "HEAD"]

    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
  }

  ordered_cache_behavior {
    path_pattern           = "/api/*"
    target_origin_id       = "VaultwardenApiGwOrigin"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods         = ["GET", "HEAD"]

    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
  }

  ordered_cache_behavior {
    path_pattern           = "/identity/*"
    target_origin_id       = "VaultwardenApiGwOrigin"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods         = ["GET", "HEAD"]

    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
  }

  ordered_cache_behavior {
    path_pattern           = "/notifications/*"
    target_origin_id       = "VaultwardenApiGwOrigin"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods         = ["GET", "HEAD"]

    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
  }

  ordered_cache_behavior {
    path_pattern           = "*.wasm"
    target_origin_id       = "VaultwardenApiGwOrigin"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]

    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_optimized.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id

    compress = true
  }

  restrictions {
    geo_restriction {
      restriction_type = "whitelist"
      locations        = ["US", "CA"]
    }
  }

  viewer_certificate {
    acm_certificate_arn      = aws_acm_certificate.vaultwarden_cert.arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }
}

# ------------------------------------------------------------------
# 7. S3 Bucket for Database Backups
# ------------------------------------------------------------------
resource "aws_s3_bucket" "db_backups" {
  bucket        = "${var.app_name}-pg-backups"
  force_destroy = false
}

resource "aws_s3_bucket_public_access_block" "db_backups_privacy" {
  bucket                  = aws_s3_bucket.db_backups.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "db_backups_crypto" {
  bucket = aws_s3_bucket.db_backups.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "db_backups_lifecycle" {
  bucket = aws_s3_bucket.db_backups.id

  rule {
    id     = "expire-old-backups"
    status = "Enabled"

    filter {}

    expiration {
      days = 30
    }
  }
}

# ------------------------------------------------------------------
# 8. IAM Role & Handler for Backup Lambda
# ------------------------------------------------------------------
resource "aws_iam_role" "backup_lambda_role" {
  name = "${var.app_name}-backup-lambda-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

resource "null_resource" "install_backup_deps" {
  triggers = {
    handler_hash = sha256(local.backup_handler_code)
  }

  provisioner "local-exec" {
    command = <<EOT
      mkdir -p ${path.module}/backup_pkg
      pip install pg8000 -t ${path.module}/backup_pkg --upgrade
    EOT
  }
}

locals {
  backup_handler_code = <<EOF
import os
import json
import gzip
import datetime
import urllib.parse
import pg8000.native
import boto3

s3_client = boto3.client('s3')
secrets_client = boto3.client('secretsmanager')

def get_db_url():
    secret_arn = os.environ['SECRET_ARN']
    response = secrets_client.get_secret_value(SecretId=secret_arn)
    secret_data = json.loads(response['SecretString'])
    return secret_data['DATABASE_URL']

def lambda_handler(event, context):
    db_url = get_db_url()
    bucket_name = os.environ['S3_BUCKET_NAME']
    
    parsed = urllib.parse.urlparse(db_url)
    dbname = parsed.path.lstrip('/')
    
    timestamp = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%d_%H-%M-%S')
    file_key = f"backups/{dbname}_{timestamp}.sql.gz"
    local_path = f"/tmp/backup_{timestamp}.sql.gz"
    
    print(f"Connecting to database '{dbname}' on {parsed.hostname}:{parsed.port or 5432}...")
    
    conn = pg8000.native.Connection(
        user=parsed.username,
        password=parsed.password,
        host=parsed.hostname,
        port=parsed.port or 5432,
        database=dbname,
        ssl_context=True
    )
    
    tables_res = conn.run("SELECT table_name FROM information_schema.tables WHERE table_schema = 'public';")
    tables = [row[0] for row in tables_res]
    
    with gzip.open(local_path, 'wt', encoding='utf-8') as f:
        f.write(f"-- Postgres Backup for {dbname} at {timestamp}\n\n")
        for table in tables:
            f.write(f"\n-- Table: {table}\n")
            
            cols_res = conn.run(f"SELECT column_name FROM information_schema.columns WHERE table_name = '{table}';")
            cols = [f'"{c[0]}"' for c in cols_res]
            
            rows = conn.run(f"SELECT * FROM \"{table}\";")
            for row in rows:
                vals = []
                for val in row:
                    if val is None:
                        vals.append("NULL")
                    elif isinstance(val, (int, float)):
                        vals.append(str(val))
                    else:
                        vals.append("'" + str(val).replace("'", "''") + "'")
                f.write(f"INSERT INTO \"{table}\" ({', '.join(cols)}) VALUES ({', '.join(vals)});\n")

    conn.close()
    
    print(f"Uploading compressed backup to s3://{bucket_name}/{file_key}")
    s3_client.upload_file(local_path, bucket_name, file_key)
    
    if os.path.exists(local_path):
        os.remove(local_path)
        
    return {
        "statusCode": 200,
        "body": f"Successfully backed up {dbname} to {file_key}"
    }
EOF
}

resource "local_file" "backup_handler" {
  content  = local.backup_handler_code
  filename = "${path.module}/backup_pkg/handler.py"

  depends_on = [null_resource.install_backup_deps]
}

data "archive_file" "backup_lambda_zip" {
  type        = "zip"
  output_path = "${path.module}/backup_lambda.zip"
  source_dir  = "${path.module}/backup_pkg"

  depends_on = [local_file.backup_handler]
}

# ------------------------------------------------------------------
# 9. Backup Lambda Function
# ------------------------------------------------------------------
resource "aws_lambda_function" "pg_backup" {
  function_name    = "${var.app_name}-pg-backup"
  role             = aws_iam_role.backup_lambda_role.arn
  runtime          = "python3.12"
  handler          = "handler.lambda_handler"
  filename         = data.archive_file.backup_lambda_zip.output_path
  source_code_hash = data.archive_file.backup_lambda_zip.output_base64sha256

  architectures = ["arm64"]
  memory_size   = 512
  timeout       = 300

  layers = []

  environment {
    variables = {
      SECRET_ARN     = aws_secretsmanager_secret.db_credentials.arn
      S3_BUCKET_NAME = aws_s3_bucket.db_backups.id
    }
  }
}

resource "aws_iam_policy" "backup_lambda_policy" {
  name        = "${var.app_name}-backup-policy"
  description = "Allows backup Lambda to write to S3 backup bucket, fetch Secrets, and CloudWatch logs"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:PutObjectAcl"]
        Resource = "${aws_s3_bucket.db_backups.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = aws_secretsmanager_secret.db_credentials.arn
      },
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "arn:aws:logs:*:*:*"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "backup_attach" {
  role       = aws_iam_role.backup_lambda_role.name
  policy_arn = aws_iam_policy.backup_lambda_policy.arn
}

# ------------------------------------------------------------------
# 10. Scheduled Trigger (EventBridge)
# ------------------------------------------------------------------
resource "aws_cloudwatch_event_rule" "daily_backup_schedule" {
  name                = "${var.app_name}-daily-backup-rule"
  description         = "Triggers PostgreSQL backup Lambda daily at 02:00 AM UTC"
  schedule_expression = "cron(0 2 * * ? *)"
}

resource "aws_cloudwatch_event_target" "trigger_pg_backup" {
  rule      = aws_cloudwatch_event_rule.daily_backup_schedule.name
  target_id = "TriggerPGBackupLambda"
  arn       = aws_lambda_function.pg_backup.arn
}

resource "aws_lambda_permission" "allow_eventbridge_to_invoke_backup" {
  statement_id  = "AllowExecutionFromEventBridge"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.pg_backup.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.daily_backup_schedule.arn
}

# ------------------------------------------------------------------
# ACM Certificate for Custom Domain
# ------------------------------------------------------------------
resource "aws_acm_certificate" "vaultwarden_cert" {
  provider          = aws.us_east_1
  domain_name       = var.domain_name
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }

  tags = {
    Name = "${var.app_name}-cert"
  }
}

# ------------------------------------------------------------------
# IAM User & Credentials for SES SMTP Sending
# ------------------------------------------------------------------

# 1. Create a dedicated IAM user for Vaultwarden
resource "aws_iam_user" "ses_smtp_user" {
  name = "${var.app_name}-ses-smtp-user"
}

# 2. Generate Access Key pair (Access Key ID = SMTP Username)
resource "aws_iam_access_key" "ses_smtp_key" {
  user = aws_iam_user.ses_smtp_user.name
}

# 3. Attach minimal policy allowing raw email sending via SES
resource "aws_iam_user_policy" "ses_smtp_policy" {
  name = "${var.app_name}-ses-send-policy"
  user = aws_iam_user.ses_smtp_user.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["ses:SendEmail", "ses:SendRawEmail"]
        Resource = "*"
      }
    ]
  })
}

# ------------------------------------------------------------------
# Outputs
# ------------------------------------------------------------------
output "ecr_repository_url" {
  value       = aws_ecr_repository.vaultwarden.repository_url
  description = "Target ECR repository URI for docker push"
}

output "api_gateway_url" {
  value       = aws_apigatewayv2_stage.default.invoke_url
  description = "API Gateway HTTP API Invoke URL"
}

output "cloudfront_url" {
  value       = "https://${aws_cloudfront_distribution.vaultwarden_cdn.domain_name}"
  description = "Access Vaultwarden using this CloudFront URL"
}

output "backup_s3_bucket" {
  value       = aws_s3_bucket.db_backups.id
  description = "S3 Bucket storing database SQL backups"
}

output "backup_lambda_function_name" {
  value       = aws_lambda_function.pg_backup.function_name
  description = "Name of the Postgres backup Lambda function"
}

output "db_secret_arn" {
  value       = aws_secretsmanager_secret.db_credentials.arn
  description = "ARN of Secrets Manager secret storing DB connection string"
}

output "acm_validation_record" {
  value = {
    for dvo in aws_acm_certificate.vaultwarden_cert.domain_validation_options : dvo.domain_name => {
      name  = dvo.resource_record_name
      type  = dvo.resource_record_type
      value = dvo.resource_record_value
    }
  }
  description = "DNS CNAME validation record required for ACM certificate issuance"
}
