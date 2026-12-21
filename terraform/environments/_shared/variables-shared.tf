variable "aws_region" {
  description = "AWS region for resources"
  type        = string
  default     = "ap-southeast-2"
}

variable "environment" {
  description = "Environment name (test, prod)"
  type        = string

  validation {
    condition     = contains(["test", "prod"], var.environment)
    error_message = "Environment must be either 'test' or 'prod'"
  }
}

variable "log_retention_days" {
  description = "CloudWatch log retention in days"
  type        = number
  default     = 30
}

variable "lambda_memory_size" {
  description = "Lambda memory size in MB"
  type        = number
  default     = 256
}

variable "lambda_timeout" {
  description = "Lambda timeout in seconds"
  type        = number
  default     = 30
}

variable "domain_name" {
  description = "FQDN for the API (e.g., api.example.com)"
  type        = string
}

variable "signed_url_expiry_seconds" {
  description = "Expiry time in seconds for CloudFront signed URLs"
  type        = number
  default     = 300
}

variable "cloudfront_signing_key_rotation_phase" {
  description = "CloudFront signing key rotation phase: 'normal', 'rotating', or 'complete'"
  type        = string
  default     = "normal"

  validation {
    condition     = contains(["normal", "rotating", "complete"], var.cloudfront_signing_key_rotation_phase)
    error_message = "Must be 'normal', 'rotating', or 'complete'"
  }
}

variable "cloudfront_signing_key_max_age_days" {
  description = "Days before CloudFront signing key age alarm triggers"
  type        = number
  default     = 180
}

variable "monitoring_enabled" {
  description = "Create the dashboard, S3 request metrics, log anomaly detectors and non-essential alarms. API 5XX and DLQ alarms are always created."
  type        = bool
}

variable "alarm_sns_topic_arn" {
  description = "SNS topic ARN for alarm notifications"
  type        = string
}

variable "test_user_emails" {
  description = "List of email addresses for test users to create"
  type        = list(string)
  default     = []
}
