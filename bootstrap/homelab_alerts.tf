# ---------------------------------------------------------------------------
# The homelab's alerts, delivered from outside the house.
#
# 1. A topic. The cluster's Alertmanager (homelab repository,
#    k8s/apps/monitoring) publishes to it with its service-account token,
#    and the topic mails each address in var.cost_alert_emails: two
#    mailboxes at two providers, for the reason given there.
#
# 2. A heartbeat. A job in the cluster puts one data point every five
#    minutes. When none has come for 15 minutes (power, the internet, the
#    cluster), CloudWatch raises the alarm on the same topic, and clears it
#    when they come again. An alert from inside the house cannot say that
#    the house is down; this one can.
#
# Each address gets a one-time confirmation mail from SNS; nothing reaches it
# until the link in it is clicked.
# ---------------------------------------------------------------------------

locals {
  homelab_alertmanager_sub = "system:serviceaccount:monitoring:alertmanager"
  homelab_heartbeat_sub    = "system:serviceaccount:monitoring:heartbeat"
  homelab_heartbeat_ns     = "Homelab"
}

resource "aws_sns_topic" "homelab_alerts" {
  name = "${var.project}-homelab-alerts"
}

resource "aws_sns_topic_subscription" "homelab_alerts_email" {
  for_each = toset(var.cost_alert_emails)

  topic_arn = aws_sns_topic.homelab_alerts.arn
  protocol  = "email"
  endpoint  = each.value
}

# --- Alertmanager: publish to the topic, nothing else -----------------------

data "aws_iam_policy_document" "homelab_alertmanager_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.homelab.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.homelab_issuer_host}:sub"
      values   = [local.homelab_alertmanager_sub]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.homelab_issuer_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "homelab_alertmanager" {
  statement {
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.homelab_alerts.arn]
  }
}

resource "aws_iam_role" "homelab_alertmanager" {
  name                 = "homelab-alertmanager"
  path                 = "/homelab/"
  description          = "The home cluster's Alertmanager: publishes to the homelab alerts topic."
  assume_role_policy   = data.aws_iam_policy_document.homelab_alertmanager_trust.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "homelab_alertmanager" {
  name   = "publish"
  role   = aws_iam_role.homelab_alertmanager.id
  policy = data.aws_iam_policy_document.homelab_alertmanager.json
}

# --- Heartbeat: one metric in one namespace ---------------------------------

data "aws_iam_policy_document" "homelab_heartbeat_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.homelab.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.homelab_issuer_host}:sub"
      values   = [local.homelab_heartbeat_sub]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.homelab_issuer_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "homelab_heartbeat" {
  statement {
    actions = ["cloudwatch:PutMetricData"]
    # PutMetricData has no resource ARN; the namespace is the limit.
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = [local.homelab_heartbeat_ns]
    }
  }
}

resource "aws_iam_role" "homelab_heartbeat" {
  name                 = "homelab-heartbeat"
  path                 = "/homelab/"
  description          = "The home cluster's heartbeat job: one CloudWatch metric."
  assume_role_policy   = data.aws_iam_policy_document.homelab_heartbeat_trust.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "homelab_heartbeat" {
  name   = "heartbeat"
  role   = aws_iam_role.homelab_heartbeat.id
  policy = data.aws_iam_policy_document.homelab_heartbeat.json
}

resource "aws_cloudwatch_metric_alarm" "homelab_heartbeat" {
  alarm_name        = "homelab-down"
  alarm_description = "No heartbeat from the home cluster for 15 minutes: power, the internet or the cluster is down. The heartbeat is a job in the homelab repository (k8s/apps/monitoring-config/heartbeat.yaml)."

  namespace   = local.homelab_heartbeat_ns
  metric_name = "Heartbeat"
  statistic   = "SampleCount"
  period      = 300

  evaluation_periods  = 3
  datapoints_to_alarm = 3
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = "breaching"

  alarm_actions = [aws_sns_topic.homelab_alerts.arn]
  ok_actions    = [aws_sns_topic.homelab_alerts.arn]
}

output "homelab_alerts_topic_arn" {
  description = "The topic that the homelab's Alertmanager publishes to."
  value       = aws_sns_topic.homelab_alerts.arn
}

output "homelab_alertmanager_role_arn" {
  description = "Role that the homelab's Alertmanager assumes with its service-account token."
  value       = aws_iam_role.homelab_alertmanager.arn
}

output "homelab_heartbeat_role_arn" {
  description = "Role that the homelab's heartbeat job assumes with its service-account token."
  value       = aws_iam_role.homelab_heartbeat.arn
}
