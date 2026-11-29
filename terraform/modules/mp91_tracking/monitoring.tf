##############################################################################
# Pipeline monitoring (Phase 2) — every alarm emails the edge-alarms SNS topic
#
#   no-data        no raw tracker file processed for 60 min. A parked MP91 sends a heartbeat
#                  every ~20 min, so silence this long = listener, network or device problem.
#   process-errors the processor Lambda failed (Errors > 0 in 5 min)
#   api-errors     the app's API Lambda failed
#   alert-errors   alert / email / sweep code logged an error (they are caught so the pipeline
#                  keeps running — this alarm makes sure they are not silently ignored)
#   api-5xx        API Gateway returned server errors to users
#
# COST: 5 alarms x ~$0.10 + 2 log metric filters (~$0.30 each) ≈ $1.10/month.
# Created only when alarm_topic_arn is set.
##############################################################################

locals {
  mon     = var.alarm_topic_arn != "" ? 1 : 0
  mon_ns  = "FleetPilot/${var.name_prefix}"
  actions = var.alarm_topic_arn != "" ? [var.alarm_topic_arn] : []
}

# Processor logs {"day": ..., "new_files": N, ...} whenever it ingests raw files.
resource "aws_cloudwatch_log_metric_filter" "files_processed" {
  count          = local.mon
  name           = "${local.fn_name}-files-processed"
  log_group_name = aws_cloudwatch_log_group.process.name
  pattern        = "{ $.new_files > 0 }"
  metric_transformation {
    name      = "RawFilesProcessed"
    namespace = local.mon_ns
    value     = "$.new_files"
    unit      = "Count"
  }
}

resource "aws_cloudwatch_log_metric_filter" "alert_errors" {
  count          = local.mon
  name           = "${local.fn_name}-alert-errors"
  log_group_name = aws_cloudwatch_log_group.process.name
  pattern        = "?alert_error ?email_error ?sweep_error"
  metric_transformation {
    name      = "AlertPathErrors"
    namespace = local.mon_ns
    value     = "1"
    unit      = "Count"
  }
}

resource "aws_cloudwatch_metric_alarm" "no_data" {
  count               = local.mon
  alarm_name          = "${var.name_prefix}-fleetpilot-no-tracker-data"
  alarm_description   = "No tracker data processed for 60 minutes. Check the edge listener (journalctl -u iap-edge), the tracker, and the processor Lambda."
  namespace           = local.mon_ns
  metric_name         = "RawFilesProcessed"
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching" # no log line at all = no data
  alarm_actions       = local.actions
  ok_actions          = local.actions
  tags                = var.tags
}

resource "aws_cloudwatch_metric_alarm" "alert_errors" {
  count               = local.mon
  alarm_name          = "${var.name_prefix}-fleetpilot-alert-path-errors"
  alarm_description   = "Alert rules, alert email or the offline sweep logged errors. See /aws/lambda/${local.fn_name}-process."
  namespace           = local.mon_ns
  metric_name         = "AlertPathErrors"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.actions
  tags                = var.tags
}

resource "aws_cloudwatch_metric_alarm" "lambda_errors" {
  for_each            = local.mon == 1 ? { process = aws_lambda_function.process.function_name, api = aws_lambda_function.api.function_name } : {}
  alarm_name          = "${var.name_prefix}-fleetpilot-${each.key}-lambda-errors"
  alarm_description   = "Lambda ${each.value} failed. See its CloudWatch logs."
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = each.value }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.actions
  tags                = var.tags
}

resource "aws_cloudwatch_metric_alarm" "api_5xx" {
  count               = local.mon
  alarm_name          = "${var.name_prefix}-fleetpilot-api-5xx"
  alarm_description   = "The FleetPilot API returned 5 or more server errors in 5 minutes."
  namespace           = "AWS/ApiGateway"
  metric_name         = "5xx"
  dimensions          = { ApiId = aws_apigatewayv2_api.track.id, Stage = "$default" }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 5
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.actions
  tags                = var.tags
}
