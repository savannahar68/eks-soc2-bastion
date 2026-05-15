# -------------------------------------------------------
# CloudWatch Log Group for SSM session transcripts
# Every command typed in every session is streamed here
# -------------------------------------------------------

resource "aws_cloudwatch_log_group" "ssm_sessions" {
  name              = "/ssm/sessions/${var.environment}-bastion"
  retention_in_days = 365

  tags = local.tags
}

# -------------------------------------------------------
# IAM: allow the bastion role to write session logs
# -------------------------------------------------------

resource "aws_iam_role_policy" "ssm_session_logging" {
  name = "BastionSSMSessionLogging"
  role = aws_iam_role.bastion.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "CloudWatchSessionLogs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents",
          "logs:DescribeLogGroups",
          "logs:DescribeLogStreams"
        ]
        Resource = "${aws_cloudwatch_log_group.ssm_sessions.arn}:*"
      }
    ]
  })
}

# -------------------------------------------------------
# SSM Session Manager preferences
# Streams full session content (every command + output) to CloudWatch
# User on the bastion cannot disable or tamper with this
# -------------------------------------------------------

resource "aws_ssm_document" "session_preferences" {
  name          = "SSM-SessionManagerRunShell"
  document_type = "Session"

  content = jsonencode({
    schemaVersion = "1.0"
    description   = "Session Manager preferences — logs all session content to CloudWatch"
    sessionType   = "Standard_Stream"
    inputs = {
      cloudWatchLogGroupName      = aws_cloudwatch_log_group.ssm_sessions.name
      cloudWatchEncryptionEnabled = false
      cloudWatchStreamingEnabled  = true
      idleSessionTimeout          = "20"
      runAsEnabled                = false
      runAsDefaultUser            = ""
      shellProfile = {
        linux = ""
      }
    }
  })

  tags = local.tags
}
